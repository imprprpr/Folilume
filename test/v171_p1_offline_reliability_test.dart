import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/manga.dart';
import 'package:lumina_read/core/offline/offline_download.dart';
import 'package:lumina_read/core/parsers/media_format_utils.dart';
import 'package:lumina_read/core/sources/manga_source_engine.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/library/widgets/book_cover_art.dart';
import 'package:lumina_read/features/manga/offline_download_provider.dart';
import 'package:lumina_read/features/reader/online_manga_reader_screen.dart';
import 'package:lumina_read/features/reader/reader_session.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// Builds a structurally valid PNG (~4 KB by default) with a unique tEXt tag
/// so every page has a unique SHA-256 and supports genuine multi-chunk streaming.
Uint8List _makeValidPng(String tag, {int extraPayloadBytes = 4096}) {
  final base = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
  );
  final pad = List<int>.generate(
    extraPayloadBytes,
    (i) => ((tag.hashCode + i * 31) % 26) + 65,
  );
  final textData = Uint8List.fromList([...utf8.encode('Tag\x00$tag:'), ...pad]);
  final chunkType = utf8.encode('tEXt');
  final lenBytes = ByteData(4)..setUint32(0, textData.length);
  final crcInput = Uint8List(4 + textData.length)
    ..setRange(0, 4, chunkType)
    ..setRange(4, 4 + textData.length, textData);
  final crcBytes = ByteData(4)..setUint32(0, _crc32(crcInput));

  final out = BytesBuilder();
  out.add(base.sublist(0, base.length - 12));
  out.add(lenBytes.buffer.asUint8List());
  out.add(chunkType);
  out.add(textData);
  out.add(crcBytes.buffer.asUint8List());
  out.add(base.sublist(base.length - 12));
  return out.toBytes();
}

int _crc32(Uint8List bytes) {
  var crc = 0xFFFFFFFF;
  for (final b in bytes) {
    crc ^= b;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (crc >>> 1) ^ 0xEDB88320 : crc >>> 1;
    }
  }
  return crc ^ 0xFFFFFFFF;
}

class _SpyMangaSourceEngine extends MangaSourceEngine {
  _SpyMangaSourceEngine({
    required this.chaptersHandler,
    required this.pagesHandler,
  });

  List<MangaChapter> Function(BookSource s, String url) chaptersHandler;
  MangaPageBundle Function(BookSource s, String chUrl) pagesHandler;

  int bookInfoCalls = 0;
  int chaptersCalls = 0;
  int pagesCalls = 0;

  void resetCounts() {
    bookInfoCalls = 0;
    chaptersCalls = 0;
    pagesCalls = 0;
  }

  @override
  Future<MangaBookInfo> bookInfo(
    BookSource source,
    String bookUrl, {
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    bookInfoCalls++;
    return MangaBookInfo(
      title: 'Offline Manga',
      author: 'Author',
      bookUrl: bookUrl,
      tocUrl: bookUrl,
    );
  }

  @override
  Future<List<MangaChapter>> chapters(
    BookSource source,
    String bookUrl, {
    Map<String, dynamic> book = const {},
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    chaptersCalls++;
    return chaptersHandler(source, bookUrl);
  }

  @override
  Future<MangaPageBundle> pages(
    BookSource source,
    String chapterUrl, {
    Map<String, dynamic> book = const {},
    Map<String, dynamic> chapter = const {},
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    pagesCalls++;
    return pagesHandler(source, chapterUrl);
  }

  @override
  Future<void> clearSession(String sourceId) async {}

  @override
  Future<void> cancelGroup(String groupId) async {}
}

class _SpySession extends ReaderSession {
  _SpySession(super.book, {super.target, super.library});
  final List<({int chapter, int page, double? fraction, String? key})>
  checkpoints = [];
  bool done = false;

  @override
  void checkpoint({
    required ReadingLocation? location,
    required double progress,
    required int currentPage,
    required String chapterTitle,
    int currentChapterIndex = 0,
    double? scrollFraction,
  }) {
    checkpoints.add((
      chapter: currentChapterIndex,
      page: currentPage,
      fraction: location?.fraction,
      key: location?.chapterKey,
    ));
    library
        ?.updateBookProgress(
          bookId: book.id,
          location: location,
          progress: progress,
          currentPage: currentPage,
          currentChapterIndex: currentChapterIndex,
          chapterTitle: chapterTitle,
          scrollFraction: scrollFraction,
        )
        .then((_) => done = true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // =========================================================================
  // H05: Per-page verification, decodability, partial-damage recovery & UI repair
  // =========================================================================
  group('H05: Strict per-page integrity, fake PNG rejection & UI repair', () {
    test(
      'Missing 1 page, same-length tampered page, header-only fake PNG, and all-deleted NEVER show complete; repair fetches ONLY damaged page and offline mode blocks repair',
      () async {
        final prevOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevOverrides);
        SharedPreferences.setMockInitialValues({});
        final root = await Directory.systemTemp.createTemp('lumina_h05_');
        addTearDown(() => root.delete(recursive: true));
        final store = LibraryStore(directory: root);

        final validPages = [
          for (var i = 0; i < 12; i++) _makeValidPng('h05_p$i', extraPayloadBytes: 512),
        ];
        // Header-only fake PNG: 8-byte PNG signature + 32 zero bytes (40 bytes total)
        final fakeHeaderOnlyPng = Uint8List.fromList([
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
          ...List<int>.filled(32, 0),
        ]);
        expect(MediaFormatUtils.isLikelyImageBytes(fakeHeaderOnlyPng), isTrue);
        expect(
          MediaFormatUtils.isStructurallyValidImageBytes(fakeHeaderOnlyPng),
          isFalse,
        );

        final hits = <String, int>{};
        var serveFakeOnCh2P0 = true;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          final path = req.uri.path;
          hits[path] = (hits[path] ?? 0) + 1;
          if (path == '/ch2/p0.png' && serveFakeOnCh2P0) {
            req.response
              ..statusCode = 200
              ..headers.contentType = ContentType('image', 'png')
              ..contentLength = fakeHeaderOnlyPng.length
              ..add(fakeHeaderOnlyPng);
            await req.response.close();
            return;
          }
          final m = RegExp(r'^/ch1/p(\d+)\.png$').firstMatch(path);
          if (m != null) {
            final idx = int.parse(m.group(1)!);
            final body = validPages[idx];
            req.response
              ..statusCode = 200
              ..headers.contentType = ContentType('image', 'png')
              ..contentLength = body.length
              ..add(body);
            await req.response.close();
            return;
          }
          req.response.statusCode = 404;
          await req.response.close();
        });

        final baseUrl = 'http://127.0.0.1:${server.port}';
        final src = BookSource(
          id: 'src_h05',
          name: 'H05 Source',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: baseUrl,
          searchUrlTemplate: '$baseUrl/s?q={query}',
        );
        await store.saveBookSources([src]);

        final mgr = OfflineDownloadManager(
          store: store,
          httpClient: http.Client(),
          sourceLookup: (id) => id == src.id ? src : null,
          pageListResolver: (task, _) async => [
            for (var i = 0; i < (task.chapterId == 'ch_fake' ? 1 : 12); i++)
              MangaImage(
                url: task.chapterId == 'ch_fake'
                    ? '$baseUrl/ch2/p0.png'
                    : '$baseUrl/ch1/p$i.png',
              ),
          ],
        );

        // 1. Header-only fake PNG MUST be rejected during download!
        final fakeTask = await mgr.enqueueChapter(
          bookId: 'b_h05',
          bookTitle: 'H05',
          sourceId: src.id,
          chapterId: 'ch_fake',
          chapterTitle: '假图章',
          chapterUrl: '$baseUrl/ch/fake',
        );
        final fakeDone = await mgr.runTask(fakeTask.taskKey);
        expect(fakeDone.status, OfflineTaskStatus.failed);
        expect((await mgr.manifestStore.load()).find('b_h05', 'ch_fake'), isNull);

        // 2. Download valid 12-page chapter
        final t1 = await mgr.enqueueChapter(
          bookId: 'b_h05',
          bookTitle: 'H05',
          sourceId: src.id,
          chapterId: 'ch_1',
          chapterTitle: '第 1 话',
          chapterUrl: '$baseUrl/ch/1',
        );
        final done1 = await mgr.runTask(t1.taskKey);
        expect(done1.status, OfflineTaskStatus.completed);

        // 3. Delete 1 page (index 5) -> cold restart recoverOnStartup MUST NOT stay completed!
        final m1 = (await mgr.manifestStore.load()).find('b_h05', 'ch_1')!;
        final p5File = File(p.join(root.path, m1.pages[5].relativePath));
        await p5File.delete();

        var repairFreeBytes = 128 * 1024 * 1024;
        final mgrRestart1 = OfflineDownloadManager(
          availableSpaceProvider: () async => repairFreeBytes,
          store: store,
          httpClient: http.Client(),
          sourceLookup: (id) => id == src.id ? src : null,
          pageListResolver: (task, _) async => [
            for (var i = 0; i < 12; i++) MangaImage(url: '$baseUrl/ch1/p$i.png'),
          ],
        );
        await mgrRestart1.recoverOnStartup();

        final mAfterDel = (await mgrRestart1.manifestStore.load()).find(
          'b_h05',
          'ch_1',
        )!;
        final tAfterDel = (await mgrRestart1.queueStore.load()).tasks[t1.taskKey]!;
        expect(mAfterDel.completed, isFalse);
        expect(mAfterDel.integrityState, OfflineIntegrityState.partial);
        expect(tAfterDel.status, OfflineTaskStatus.failed);

        // Other 11 pages are still readable!
        final resolver = OfflineReaderResolver(store);
        for (var i = 0; i < 12; i++) {
          final r = await resolver.readOfflinePage(mAfterDel, i);
          if (i == 5) {
            expect(r.status, OfflinePageReadStatus.missing);
          } else {
            expect(r.isReadable, isTrue);
          }
        }

        // 4. Same-length tamper on page 3 (flip 1 byte preserving exact file size!)
        final p3File = File(p.join(root.path, mAfterDel.pages[3].relativePath));
        final p3Bytes = Uint8List.fromList(await p3File.readAsBytes());
        p3Bytes[p3Bytes.length - 20] ^= 0xFF;
        await p3File.writeAsBytes(p3Bytes, flush: true);
        expect(await p3File.length(), mAfterDel.pages[3].sizeBytes);
        final r3 = await resolver.readOfflinePage(mAfterDel, 3);
        expect(r3.status, OfflinePageReadStatus.corrupted);

        // 5. Repair requests ONLY pages 3 & 5 (NOT the other 10 healthy pages!)
        hits.clear();
        repairFreeBytes = 1024;
        final blockedRepair = await mgrRestart1.repairChapter(
          bookId: 'b_h05',
          chapterId: 'ch_1',
        );
        expect(blockedRepair.repairedPages, isEmpty);
        expect(blockedRepair.failedPages.keys, unorderedEquals([3, 5]));
        expect(hits, isEmpty);
        repairFreeBytes = 128 * 1024 * 1024;

        final rep = await mgrRestart1.repairChapter(
          bookId: 'b_h05',
          chapterId: 'ch_1',
        );
        expect(rep.repairedPages, [3, 5]);
        expect(hits.keys.toSet(), {'/ch1/p3.png', '/ch1/p5.png'});
        expect(hits['/ch1/p3.png'], 1);
        expect(hits['/ch1/p5.png'], 1);

        final mRepaired = (await mgrRestart1.manifestStore.load()).find(
          'b_h05',
          'ch_1',
        )!;
        final tRepaired =
            (await mgrRestart1.queueStore.load()).tasks[t1.taskKey]!;
        expect(mRepaired.completed, isTrue);
        expect(mRepaired.integrityState, OfflineIntegrityState.complete);
        expect(tRepaired.status, OfflineTaskStatus.completed);

        // 6. Explicit offline mode blocks OfflineDownloadNotifier.repairChapter with 0 HTTP requests!
        await p3File.delete();
        hits.clear();
        final container = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);
        await container.read(offlineDownloadProvider.notifier).ready;
        await container
            .read(offlineDownloadProvider.notifier)
            .setOfflineModeOnly(true);
        await expectLater(
          container
              .read(offlineDownloadProvider.notifier)
              .repairChapter(bookId: 'b_h05', chapterId: 'ch_1'),
          throwsA(isA<StateError>()),
        );
        expect(hits, isEmpty);

        // 7. Delete ALL 12 files -> recoverOnStartup drops ghost manifest & marks task failed!
        for (final pg in mRepaired.pages) {
          final f = File(p.join(root.path, pg.relativePath));
          if (await f.exists()) await f.delete();
        }
        await mgrRestart1.recoverOnStartup();
        expect(
          (await mgrRestart1.manifestStore.load()).find('b_h05', 'ch_1'),
          isNull,
        );
        expect(
          (await mgrRestart1.queueStore.load()).tasks[t1.taskKey]!.status,
          OfflineTaskStatus.failed,
        );
      },
    );
  });

  // =========================================================================
  // H07: REAL HTTP mid-stream TCP truncation & strict conditional Range resume
  // =========================================================================
  group('H07: Real mid-stream socket truncation & strict conditional Range resume', () {
    test(
      '2 chapters x 12 pages with REAL TCP abort on ch1 page 5: pages 0..4 have 0 extra GETs; validates ETag change, no-validator, bad Content-Range, 200, and 416',
      () async {
        final prevOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevOverrides);
        SharedPreferences.setMockInitialValues({});
        final root = await Directory.systemTemp.createTemp('lumina_h07_');
        addTearDown(() => root.delete(recursive: true));
        final store = LibraryStore(directory: root);

        // 2 chapters × 12 valid PNGs (~4.5 KB each)
        final ch1Pages = [
          for (var i = 0; i < 12; i++) _makeValidPng('h07_c1_p$i', extraPayloadBytes: 4096),
        ];
        final ch2Pages = [
          for (var i = 0; i < 12; i++) _makeValidPng('h07_c2_p$i', extraPayloadBytes: 4096),
        ];
        final updatedV2Page = _makeValidPng('h07_etag_v2', extraPayloadBytes: 4200);

        final getCounts = <String, int>{};
        final rangeHeadersSeen = <String, List<String>>{};

        // Configurable failure modes per path:
        var truncateC1P5 = true;
        var etagChangedMode = false;
        var noValidatorTruncateOnce = true;
        var badContentRangeOnce = true;
        var truncatedBadEnd = false;
        var malformedEndOnce = true;
        var return416Once = true;

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          final path = req.uri.path;
          getCounts[path] = (getCounts[path] ?? 0) + 1;
          final rangeHdr = req.headers.value(HttpHeaders.rangeHeader);
          if (rangeHdr != null) {
            rangeHeadersSeen.putIfAbsent(path, () => []).add(rangeHdr);
          }

          Future<void> abortMidStream(
            Uint8List fullBody, {
            String? etag,
          }) async {
            final half = fullBody.length ~/ 2;
            final socket = await req.response.detachSocket(writeHeaders: false);
            final headerBuf = StringBuffer()
              ..write('HTTP/1.1 200 OK\r\n')
              ..write('Content-Type: image/png\r\n')
              ..write('Content-Length: ${fullBody.length}\r\n')
              ..write('Accept-Ranges: bytes\r\n');
            if (etag != null) headerBuf.write('ETag: $etag\r\n');
            headerBuf.write('Connection: close\r\n\r\n');
            socket.add(utf8.encode(headerBuf.toString()));
            socket.add(fullBody.sublist(0, half));
            await socket.flush();
            await Future<void>.delayed(const Duration(milliseconds: 15));
            socket.destroy(); // REAL abrupt mid-stream TCP drop!
          }

          Future<void> serveWithRange(
            Uint8List fullBody, {
            required String? etag,
            bool forceBadRange = false,
            bool forceBadEnd = false,
            bool force416 = false,
          }) async {
            if (force416 && rangeHdr != null) {
              req.response
                ..statusCode = 416
                ..headers.set('Content-Range', 'bytes */${fullBody.length}');
              await req.response.close();
              return;
            }
            if (rangeHdr != null) {
              final ifRange = req.headers.value('if-range');
              // ETag mismatch -> HTTP 200 full fresh body!
              if (ifRange != null && etag != null && ifRange != etag) {
                req.response
                  ..statusCode = 200
                  ..headers.contentType = ContentType('image', 'png')
                  ..headers.set('ETag', etag)
                  ..contentLength = fullBody.length
                  ..add(fullBody);
                await req.response.close();
                return;
              }
              final m = RegExp(r'^bytes=(\d+)-$').firstMatch(rangeHdr);
              final start = m != null ? int.parse(m.group(1)!) : 0;
              final slice = fullBody.sublist(start);
              final advertisedStart = forceBadRange ? (start + 7) : start;
              final advertisedEnd = forceBadEnd ? start : fullBody.length - 1;
              if (forceBadEnd) slice[slice.length - 105] ^= 1;
              req.response
                ..statusCode = 206
                ..headers.contentType = ContentType('image', 'png')
                ..headers.set(
                  'Content-Range',
                  'bytes $advertisedStart-$advertisedEnd/${fullBody.length}',
                )
                ..contentLength = slice.length;
              if (etag != null) req.response.headers.set('ETag', etag);
              req.response.add(slice);
              await req.response.close();
              return;
            }
            req.response
              ..statusCode = 200
              ..headers.contentType = ContentType('image', 'png')
              ..contentLength = fullBody.length;
            if (etag != null) req.response.headers.set('ETag', etag);
            req.response.add(fullBody);
            await req.response.close();
          }

          // Special test routes:
          if (path == '/edge/etag-change.png') {
            if (!etagChangedMode) {
              await abortMidStream(ch1Pages[0], etag: '"v1-etag"');
            } else {
              await serveWithRange(updatedV2Page, etag: '"v2-etag"');
            }
            return;
          }
          if (path == '/edge/no-validator.png') {
            if (noValidatorTruncateOnce) {
              noValidatorTruncateOnce = false;
              await abortMidStream(ch1Pages[1], etag: null);
            } else {
              await serveWithRange(ch1Pages[1], etag: null);
            }
            return;
          }
          if (path == '/edge/bad-end.png') {
            if (!truncatedBadEnd) {
              truncatedBadEnd = true;
              await abortMidStream(ch1Pages[2], etag: '"bad-end-v1"');
            } else {
              await serveWithRange(
                ch1Pages[2],
                etag: '"bad-end-v1"',
                forceBadEnd: malformedEndOnce && rangeHdr != null,
              );
              malformedEndOnce = false;
            }
            return;
          }
          if (path == '/edge/bad-range.png') {
            if (getCounts[path] == 1) {
              await abortMidStream(ch1Pages[2], etag: '"br-v1"');
            } else if (badContentRangeOnce) {
              badContentRangeOnce = false;
              await serveWithRange(
                ch1Pages[2],
                etag: '"br-v1"',
                forceBadRange: true,
              );
            } else {
              await serveWithRange(ch1Pages[2], etag: '"br-v1"');
            }
            return;
          }
          if (path == '/edge/416.png') {
            if (getCounts[path] == 1) {
              await abortMidStream(ch1Pages[3], etag: '"e416-v1"');
            } else if (return416Once) {
              return416Once = false;
              await serveWithRange(
                ch1Pages[3],
                etag: '"e416-v1"',
                force416: true,
              );
            } else {
              await serveWithRange(ch1Pages[3], etag: '"e416-v1"');
            }
            return;
          }

          final m1 = RegExp(r'^/ch1/p(\d+)\.png$').firstMatch(path);
          if (m1 != null) {
            final idx = int.parse(m1.group(1)!);
            final body = ch1Pages[idx];
            if (idx == 5 && truncateC1P5) {
              await abortMidStream(body, etag: '"c1p5-v1"');
              return;
            }
            await serveWithRange(body, etag: '"c1p$idx-v1"');
            return;
          }

          final m2 = RegExp(r'^/ch2/p(\d+)\.png$').firstMatch(path);
          if (m2 != null) {
            final idx = int.parse(m2.group(1)!);
            await serveWithRange(ch2Pages[idx], etag: '"c2p$idx-v1"');
            return;
          }

          req.response.statusCode = 404;
          await req.response.close();
        });

        final baseUrl = 'http://127.0.0.1:${server.port}';
        final src = BookSource(
          id: 'src_h07',
          name: 'H07 Source',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: baseUrl,
          searchUrlTemplate: '$baseUrl/s?q={query}',
        );

        // Phase 1: Real TCP drop on ch1 page 5 (NO synthetic crash hook!)
        // maxRetriesPerPage: 0 so first real drop surfaces cleanly for restart test.
        final mgr1 = OfflineDownloadManager(
          store: store,
          httpClient: http.Client(),
          sourceLookup: (_) => src,
          maxRetriesPerPage: 0,
          pageListResolver: (task, _) async {
            if (task.chapterId == 'ch_1') {
              return [for (var i = 0; i < 12; i++) MangaImage(url: '$baseUrl/ch1/p$i.png')];
            }
            if (task.chapterId == 'ch_2') {
              return [for (var i = 0; i < 12; i++) MangaImage(url: '$baseUrl/ch2/p$i.png')];
            }
            return [MangaImage(url: '$baseUrl${task.chapterUrl}')];
          },
        );

        final t1 = await mgr1.enqueueChapter(
          bookId: 'b_h07',
          bookTitle: 'H07',
          sourceId: src.id,
          chapterId: 'ch_1',
          chapterTitle: '第 1 话',
          chapterUrl: '$baseUrl/ch/1',
          orderIndex: 0,
        );
        final t2 = await mgr1.enqueueChapter(
          bookId: 'b_h07',
          bookTitle: 'H07',
          sourceId: src.id,
          chapterId: 'ch_2',
          chapterTitle: '第 2 话',
          chapterUrl: '$baseUrl/ch/2',
          orderIndex: 1,
        );

        // Pause right after ch1 page 5 drops by failing once and checking real partial file on disk!
        final afterDrop = await mgr1.runTask(t1.taskKey);
        expect(afterDrop.status, OfflineTaskStatus.failed);
        expect(afterDrop.verifiedPages.length, 11); // pages 0..4 and 6..11 succeeded; page 5 dropped!
        // Wait: specifically pages 0..4 MUST each have been fetched ONCE, and page 5 left real .part + .meta.json!
        for (var i = 0; i < 5; i++) {
          expect(getCounts['/ch1/p$i.png'], 1);
        }
        final tmpPart5 = File(
          p.join(root.path, 'offline', '.tmp-${t1.taskKey}', 'p0005.part'),
        );
        final tmpMeta5 = File('${tmpPart5.path}.meta.json');
        expect(await tmpPart5.exists(), isTrue, reason: 'Real TCP drop MUST leave partial bytes on disk');
        expect(await tmpPart5.length(), greaterThan(0));
        expect(await tmpPart5.length(), lessThan(ch1Pages[5].length));
        expect(await tmpMeta5.exists(), isTrue, reason: 'Real headers MUST persist validator .meta.json BEFORE body completes');

        // Phase 2: Cold restart fresh manager, stop truncating, resume ch1 + download ch2!
        truncateC1P5 = false;
        final mgr2 = OfflineDownloadManager(
          store: store,
          httpClient: http.Client(),
          sourceLookup: (_) => src,
          maxRetriesPerPage: 2,
          pageListResolver: (task, _) async {
            if (task.chapterId == 'ch_1') {
              return [for (var i = 0; i < 12; i++) MangaImage(url: '$baseUrl/ch1/p$i.png')];
            }
            if (task.chapterId == 'ch_2') {
              return [for (var i = 0; i < 12; i++) MangaImage(url: '$baseUrl/ch2/p$i.png')];
            }
            return [MangaImage(url: '$baseUrl${task.chapterUrl}')];
          },
        );
        await mgr2.recoverOnStartup();
        await mgr2.resumeTask(t1.taskKey);
        final resumed1 = await mgr2.runTask(t1.taskKey);
        final done2 = await mgr2.runTask(t2.taskKey);

        expect(resumed1.status, OfflineTaskStatus.completed);
        expect(done2.status, OfflineTaskStatus.completed);

        // Pages 0..4 had ZERO extra GETs after restart!
        for (var i = 0; i < 5; i++) {
          expect(getCounts['/ch1/p$i.png'], 1);
        }
        // Page 5 genuinely resumed with Range!
        expect(rangeHeadersSeen['/ch1/p5.png'], isNotEmpty);

        // Verify final SHA-256 of EVERY page in both chapters!
        final mSnap = await mgr2.manifestStore.load();
        final m1 = mSnap.find('b_h07', 'ch_1')!;
        final m2 = mSnap.find('b_h07', 'ch_2')!;
        for (var i = 0; i < 12; i++) {
          expect(m1.pages[i].sha256Hex, sha256.convert(ch1Pages[i]).toString());
          expect(m2.pages[i].sha256Hex, sha256.convert(ch2Pages[i]).toString());
        }

        // Phase 3: Edge Case A — ETag changed (server sends 200 OK full v2 body -> clean overwrite!)
        final tEtag = await mgr1.enqueueChapter(
          bookId: 'b_edge',
          bookTitle: 'Edge',
          sourceId: src.id,
          chapterId: 'ch_etag',
          chapterTitle: 'ETag Change',
          chapterUrl: '/edge/etag-change.png',
        );
        final dropEtag = await mgr1.runTask(tEtag.taskKey);
        expect(dropEtag.status, OfflineTaskStatus.failed);
        etagChangedMode = true;
        await mgr2.resumeTask(tEtag.taskKey);
        final okEtag = await mgr2.runTask(tEtag.taskKey);
        expect(okEtag.status, OfflineTaskStatus.completed);
        expect(rangeHeadersSeen['/edge/etag-change.png'], isNotEmpty);
        final mEtag = (await mgr2.manifestStore.load()).find('b_edge', 'ch_etag')!;
        expect(
          mEtag.pages.single.sha256Hex,
          sha256.convert(updatedV2Page).toString(),
        );

        // Phase 4: Edge Case B — No validator (NO ETag, NO Last-Modified) -> MUST NOT send Range!
        final tNoVal = await mgr1.enqueueChapter(
          bookId: 'b_edge',
          bookTitle: 'Edge',
          sourceId: src.id,
          chapterId: 'ch_noval',
          chapterTitle: 'No Validator',
          chapterUrl: '/edge/no-validator.png',
        );
        final dropNoVal = await mgr1.runTask(tNoVal.taskKey);
        expect(dropNoVal.status, OfflineTaskStatus.failed);
        await mgr2.resumeTask(tNoVal.taskKey);
        final okNoVal = await mgr2.runTask(tNoVal.taskKey);
        expect(okNoVal.status, OfflineTaskStatus.completed);
        expect(
          rangeHeadersSeen['/edge/no-validator.png'] ?? const [],
          isEmpty,
          reason: 'Must NEVER send Range without a reliable strong validator!',
        );
        final mNoVal = (await mgr2.manifestStore.load()).find('b_edge', 'ch_noval')!;
        expect(
          mNoVal.pages.single.sha256Hex,
          sha256.convert(ch1Pages[1]).toString(),
        );

        // Phase 5: Edge Case C — Broken server returns 206 with WRONG Content-Range start!
        final tBadCr = await mgr1.enqueueChapter(
          bookId: 'b_edge',
          bookTitle: 'Edge',
          sourceId: src.id,
          chapterId: 'ch_badcr',
          chapterTitle: 'Bad Content-Range',
          chapterUrl: '/edge/bad-range.png',
        );
        await mgr1.runTask(tBadCr.taskKey);
        await mgr2.resumeTask(tBadCr.taskKey);
        final okBadCr = await mgr2.runTask(tBadCr.taskKey);
        expect(okBadCr.status, OfflineTaskStatus.completed);
        final mBadCr = (await mgr2.manifestStore.load()).find('b_edge', 'ch_badcr')!;
        expect(
          mBadCr.pages.single.sha256Hex,
          sha256.convert(ch1Pages[2]).toString(),
        );

        final tBadEnd = await mgr1.enqueueChapter(
          bookId: 'b_edge',
          bookTitle: 'Edge',
          sourceId: src.id,
          chapterId: 'ch_badend',
          chapterTitle: 'Bad Content-Range end',
          chapterUrl: '/edge/bad-end.png',
        );
        expect((await mgr1.runTask(tBadEnd.taskKey)).status, OfflineTaskStatus.failed);
        await mgr2.resumeTask(tBadEnd.taskKey);
        expect((await mgr2.runTask(tBadEnd.taskKey)).status, OfflineTaskStatus.completed);
        expect(rangeHeadersSeen['/edge/bad-end.png'], hasLength(1));
        final fixedEnd = (await mgr2.manifestStore.load()).find('b_edge', 'ch_badend')!;
        expect(fixedEnd.pages.single.sha256Hex, sha256.convert(ch1Pages[2]).toString());

        // Phase 6: Edge Case D — HTTP 416 Range Not Satisfiable -> discards partial and downloads cleanly!
        final t416 = await mgr1.enqueueChapter(
          bookId: 'b_edge',
          bookTitle: 'Edge',
          sourceId: src.id,
          chapterId: 'ch_416',
          chapterTitle: 'HTTP 416',
          chapterUrl: '/edge/416.png',
        );
        await mgr1.runTask(t416.taskKey);
        await mgr2.resumeTask(t416.taskKey);
        final ok416 = await mgr2.runTask(t416.taskKey);
        expect(ok416.status, OfflineTaskStatus.completed);
        final m416 = (await mgr2.manifestStore.load()).find('b_edge', 'ch_416')!;
        expect(
          m416.pages.single.sha256Hex,
          sha256.convert(ch1Pages[3]).toString(),
        );
      },
    );
  });

  // =========================================================================
  // H08: Error classification, space budget, stream limits, rename failure & queue runner
  // =========================================================================
  group('H08: Failure transitions, stream caps, rename failures & queue runner', () {
    test(
      'Resolver errors never stick in running; 401/429/offline/space/oversized/slow/rename-fail/pause-restart/foreground-priority',
      () async {
        final prevOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevOverrides);
        SharedPreferences.setMockInitialValues({});
        final root = await Directory.systemTemp.createTemp('lumina_h08_');
        addTearDown(() => root.delete(recursive: true));
        final store = LibraryStore(directory: root);

        final validPng = _makeValidPng('h08_ok', extraPayloadBytes: 512);
        final oversizedPng = _makeValidPng('h08_big', extraPayloadBytes: 4096);

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          switch (req.uri.path) {
            case '/ok.png':
              req.response
                ..statusCode = 200
                ..headers.contentType = ContentType('image', 'png')
                ..contentLength = validPng.length
                ..add(validPng);
              await req.response.close();
            case '/401.png':
              req.response.statusCode = 401;
              await req.response.close();
            case '/429.png':
              req.response.statusCode = 429;
              await req.response.close();
            case '/big.png':
              req.response
                ..statusCode = 200
                ..headers.contentType = ContentType('image', 'png')
                ..add(oversizedPng);
              await req.response.close();
            case '/slow.png':
              req.response.statusCode = 200;
              req.response.headers.contentType = ContentType('image', 'png');
              req.response.add(validPng.sublist(0, 16));
              await req.response.flush();
              await Future<void>.delayed(const Duration(seconds: 2));
              try {
                await req.response.close();
              } catch (_) {}
            default:
              req.response.statusCode = 404;
              await req.response.close();
          }
        });

        final baseUrl = 'http://127.0.0.1:${server.port}';
        final src = BookSource(
          id: 'src_h08',
          name: 'H08 Source',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: baseUrl,
          searchUrlTemplate: '$baseUrl/s?q={query}',
        );

        // 1. pageListResolver throws auth, SocketException, and generic error -> NEVER stuck in running!
        Future<List<MangaImage>> Function(OfflineDownloadTask, RequestToken)
        resolverFn = (_, _) async => [MangaImage(url: '$baseUrl/ok.png')];

        final mgr = OfflineDownloadManager(
          store: store,
          httpClient: http.Client(),
          sourceLookup: (_) => src,
          maxRetriesPerPage: 1,
          maxPageBytes: 2048, // caps /big.png (>4KB)
          chunkIdleTimeout: const Duration(milliseconds: 250),
          pageListResolver: (t, tok) => resolverFn(t, tok),
        );

        // 1a. Resolver 401 -> waitingAuth
        resolverFn = (_, _) async => throw StateError('HTTP 401 授权过期');
        final tResAuth = await mgr.enqueueChapter(
          bookId: 'b_h08',
          bookTitle: 'H08',
          sourceId: src.id,
          chapterId: 'ch_rauth',
          chapterTitle: 'Resolver Auth',
          chapterUrl: '$baseUrl/c/1',
        );
        final rAuth = await mgr.runTask(tResAuth.taskKey);
        expect(rAuth.status, OfflineTaskStatus.waitingAuth);
        expect(
          (await mgr.queueStore.load()).tasks[tResAuth.taskKey]!.status,
          OfflineTaskStatus.waitingAuth,
        );

        // 1b. Resolver SocketException -> waitingNetwork
        resolverFn = (_, _) async =>
            throw const SocketException('Failed host lookup: offline');
        final tResNet = await mgr.enqueueChapter(
          bookId: 'b_h08',
          bookTitle: 'H08',
          sourceId: src.id,
          chapterId: 'ch_rnet',
          chapterTitle: 'Resolver Net',
          chapterUrl: '$baseUrl/c/2',
        );
        final rNet = await mgr.runTask(tResNet.taskKey);
        expect(rNet.status, OfflineTaskStatus.waitingNetwork);

        // 1c. Resolver generic error -> failed (NOT running!)
        resolverFn = (_, _) async => throw StateError('解析规则报错');
        final tResFail = await mgr.enqueueChapter(
          bookId: 'b_h08',
          bookTitle: 'H08',
          sourceId: src.id,
          chapterId: 'ch_rfail',
          chapterTitle: 'Resolver Fail',
          chapterUrl: '$baseUrl/c/3',
        );
        final rFail = await mgr.runTask(tResFail.taskKey);
        expect(rFail.status, OfflineTaskStatus.failed);

        // 2. Page HTTP 401 -> waitingAuth; HTTP 429 -> failed; Oversized -> failed; Slow -> failed!
        resolverFn = (t, _) async => [MangaImage(url: '$baseUrl${t.chapterUrl}')];
        final cases = <(String, String, OfflineTaskStatus)>[
          ('ch_401', '/401.png', OfflineTaskStatus.waitingAuth),
          ('ch_429', '/429.png', OfflineTaskStatus.failed),
          ('ch_big', '/big.png', OfflineTaskStatus.failed),
          ('ch_slow', '/slow.png', OfflineTaskStatus.failed),
        ];
        for (final (cid, path, expectedStatus) in cases) {
          final t = await mgr.enqueueChapter(
            bookId: 'b_h08',
            bookTitle: 'H08',
            sourceId: src.id,
            chapterId: cid,
            chapterTitle: cid,
            chapterUrl: path,
          );
          final out = await mgr.runTask(t.taskKey);
          expect(out.status, expectedStatus, reason: 'Failed case $cid ($path)');
        }

        // 3. Page download to closed port -> waitingNetwork!
        final closedServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final closedPort = closedServer.port;
        await closedServer.close(force: true);
        resolverFn = (_, _) async => [
          MangaImage(url: 'http://127.0.0.1:$closedPort/offline.png'),
        ];
        final tOffline = await mgr.enqueueChapter(
          bookId: 'b_h08',
          bookTitle: 'H08',
          sourceId: src.id,
          chapterId: 'ch_offline',
          chapterTitle: 'Offline Port',
          chapterUrl: '/offline',
        );
        final rOffline = await mgr.runTask(tOffline.taskKey);
        expect(rOffline.status, OfflineTaskStatus.waitingNetwork);

        // 4. Disk full space budget -> waitingSpace with 0 pageListResolver calls!
        var lowSpaceResolverCalls = 0;
        resolverFn = (_, _) async {
          lowSpaceResolverCalls++;
          return [MangaImage(url: '$baseUrl/ok.png')];
        };
        final tightMgr = OfflineDownloadManager(
          store: store,
          httpClient: http.Client(),
          sourceLookup: (_) => src,
          availableSpaceProvider: () async => 1024, // < 64 KiB margin
          pageListResolver: (t, tok) => resolverFn(t, tok),
        );
        final tSpace = await tightMgr.enqueueChapter(
          bookId: 'b_h08',
          bookTitle: 'H08',
          sourceId: src.id,
          chapterId: 'ch_space',
          chapterTitle: 'Space',
          chapterUrl: '/ok.png',
        );
        expect(
          (await tightMgr.runTask(tSpace.taskKey)).status,
          OfflineTaskStatus.waitingSpace,
        );
        expect(lowSpaceResolverCalls, 0);

        // 5. Rename failure -> failed, NOT running, NO published manifest!
        final badRenameMgr = OfflineDownloadManager(
          store: store,
          httpClient: http.Client(),
          sourceLookup: (_) => src,
          fileRenamer: (_, _) async =>
              throw const FileSystemException('Simulated rename EACCES'),
          pageListResolver: (_, _) async => [MangaImage(url: '$baseUrl/ok.png')],
        );
        final tRename = await badRenameMgr.enqueueChapter(
          bookId: 'b_h08',
          bookTitle: 'H08',
          sourceId: src.id,
          chapterId: 'ch_rename',
          chapterTitle: 'Rename Fail',
          chapterUrl: '/ok.png',
        );
        final rRename = await badRenameMgr.runTask(tRename.taskKey);
        expect(rRename.status, OfflineTaskStatus.failed);
        expect(
          (await badRenameMgr.manifestStore.load()).find('b_h08', 'ch_rename'),
          isNull,
        );

        // 6. Pause persists across restart; interrupted running task becomes queued & completes via runPendingQueue!
        final tPaused = await mgr.enqueueChapter(
          bookId: 'b_q',
          bookTitle: 'Queue',
          sourceId: src.id,
          chapterId: 'ch_paused',
          chapterTitle: 'Paused',
          chapterUrl: '/ok.png',
        );
        await mgr.pauseTask(tPaused.taskKey);

        final tInterrupted = await mgr.enqueueChapter(
          bookId: 'b_q',
          bookTitle: 'Queue',
          sourceId: src.id,
          chapterId: 'ch_interrupted',
          chapterTitle: 'Interrupted',
          chapterUrl: '/ok.png',
        );
        // Simulate abrupt shutdown while tInterrupted was running
        final qBefore = await mgr.queueStore.load();
        await mgr.queueStore.save(
          OfflineQueueSnapshot(
            tasks: {
              ...qBefore.tasks,
              tInterrupted.taskKey: qBefore.tasks[tInterrupted.taskKey]!
                  .copyWith(status: OfflineTaskStatus.running),
            },
          ),
        );

        await mgr.recoverOnStartup();
        final qRecovered = await mgr.queueStore.load();
        expect(qRecovered.tasks[tPaused.taskKey]!.status, OfflineTaskStatus.pausedByUser);
        expect(qRecovered.tasks[tInterrupted.taskKey]!.status, OfflineTaskStatus.queued);

        // Offline mode runs 0 queued tasks; online mode runs ONLY queued (NOT paused!)
        expect(await mgr.runPendingQueue(offlineModeOnly: true), isEmpty);
        final ran = await mgr.runPendingQueue(offlineModeOnly: false);
        expect(ran.any((t) => t.taskKey == tInterrupted.taskKey && t.status == OfflineTaskStatus.completed), isTrue);
        expect(
          (await mgr.queueStore.load()).tasks[tPaused.taskKey]!.status,
          OfflineTaskStatus.pausedByUser,
        );

        // 7. Foreground interactive priority preempts queued background download!
        final scheduler = SourceRequestScheduler(perSourceMaxConcurrency: 1);
        final order = <String>[];
        final blocker = Completer<void>();
        final f0 = scheduler.run<void>(
          sourceId: src.id,
          priority: RequestPriority.background,
          action: () async {
            order.add('bg_inflight');
            await blocker.future;
          },
        );
        final fBg = scheduler.run<void>(
          sourceId: src.id,
          priority: RequestPriority.background,
          action: () async => order.add('bg_queued'),
        );
        final fFg = scheduler.run<void>(
          sourceId: src.id,
          priority: RequestPriority.interactive,
          action: () async => order.add('fg_interactive'),
        );
        blocker.complete();
        await Future.wait([f0, fBg, fFg]);
        expect(order, ['bg_inflight', 'fg_interactive', 'bg_queued']);
      },
    );
  });

  // =========================================================================
  // H09: Persisted explicit offline mode & real Reader/Cover zero-network test
  // =========================================================================
  group('H09: Persisted offline mode, signed URL parity & real zero-network reader', () {
    testWidgets(
      '12-chapter manga with only Ch3 & Ch9 downloaded (signed URLs + remote cover): cold start in persisted offline mode from download sheet, bookmark, and bookshelf emits 0 HTTP/native calls and preserves full-book index',
      (tester) async {
        final prevOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevOverrides);
        SharedPreferences.setMockInitialValues({});
        final root = await tester.runAsync(
          () => Directory.systemTemp.createTemp('lumina_h09_'),
        );
        addTearDown(() async {
          try {
            await root!.delete(recursive: true);
          } catch (_) {}
        });

        final validPage = _makeValidPng('h09_page', extraPayloadBytes: 512);
        var totalHttpRequests = 0;
        var coverHttpRequests = 0;

        final server = await tester.runAsync(() async {
          final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          s.listen((req) async {
            totalHttpRequests++;
            if (req.uri.path.contains('cover')) coverHttpRequests++;
            req.response
              ..statusCode = 200
              ..headers.contentType = ContentType('image', 'png')
              ..contentLength = validPage.length
              ..add(validPage);
            await req.response.close();
          });
          return s;
        });
        addTearDown(() => server!.close(force: true));

        final baseUrl = 'http://127.0.0.1:${server!.port}';
        final all12Chapters = [
          for (var i = 1; i <= 12; i++)
            MangaChapter(
              id: 'src_ch_$i',
              title: '第 $i 话',
              // Signed ephemeral query tokens on EVERY chapter!
              url: '$baseUrl/manga/1/ch/$i?token=SIGNED_TOKEN_$i&expires=999999999',
            ),
        ];

        final src = BookSource(
          id: 'src_h09',
          name: 'H09 Source',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: baseUrl,
          searchUrlTemplate: '$baseUrl/s?q={query}',
        );

        final ch3 = all12Chapters[2]; // 3rd chapter, full-book index 2
        final ch9 = all12Chapters[8]; // 9th chapter, full-book index 8
        final ch3SignedKey = ReaderSession.key(ch3.url);
        final ch9SignedKey = ReaderSession.key(ch9.url);

        final bookmarkCh9 = BookmarkEntry(
          id: 'bm_ch9',
          chapterIndex: 8,
          pageIndex: 4,
          scrollFraction: 0.35,
          location: ReadingLocation(
            kind: LocationKind.comic,
            revision: 'hash_h09',
            chapterKey: ch9SignedKey,
            page: 4,
            fraction: 0.35,
          ),
          label: '第 9 话 · 第 5 页',
          excerpt: '离线书签',
          createdAt: DateTime(2026, 12, 27),
        );
        final book = BookItem(
          id: 'book_h09',
          fileHash: 'hash_h09',
          title: '十二话测试漫画',
          author: '测试作者',
          format: BookFormat.onlineManga,
          filePath: '',
          fileSize: 0,
          accentColorValue: 0xFF274060,
          addedAt: DateTime(2026, 12, 27),
          sourceId: src.id,
          sourceName: src.name,
          remoteBookUrl: '$baseUrl/manga/1',
          remoteCoverUrl: '$baseUrl/cover.png?token=COVER_TOK',
          currentChapterIndex: 2,
          currentPage: 3,
          scrollFraction: 0.25,
          location: ReadingLocation(
            kind: LocationKind.comic,
            revision: 'hash_h09',
            chapterKey: ch3SignedKey,
            page: 2,
            fraction: 0.25,
          ),
          bookmarks: [bookmarkCh9],
        );

        // ---- Phase 1 (Online): Download ONLY Ch3 (index 2) & Ch9 (index 8) of 12, then turn ON offline mode ----
        late String ch9DownloadedId;
        await tester.runAsync(() async {
          final onlineStore = LibraryStore(directory: root!);
          await onlineStore.saveBookSources([src]);
          await onlineStore.saveBooks([book]);

          final onlineEngine = _SpyMangaSourceEngine(
            chaptersHandler: (_, _) => all12Chapters,
            pagesHandler: (_, chUrl) => MangaPageBundle(
              chapterTitle: 'Ch',
              images: [
                for (var p = 0; p < 6; p++)
                  MangaImage(url: '$baseUrl/img/${chUrl.hashCode}/p$p.png'),
              ],
            ),
          );
          final onlineContainer = ProviderContainer(
            overrides: [
              libraryStoreProvider.overrideWithValue(onlineStore),
              mangaSourceEngineProvider.overrideWithValue(onlineEngine),
            ],
          );
          await onlineContainer.read(bookSourcesProvider.notifier).ready;
          await onlineContainer.read(libraryProvider.notifier).ready;
          await onlineContainer.read(offlineDownloadProvider.notifier).ready;

          final dl = onlineContainer.read(offlineDownloadProvider.notifier);
          final res3 = await dl.downloadChapter(
            book: book,
            chapter: ch3,
            orderIndex: 2,
            totalBookChapters: 12,
            chapterKey: ch3SignedKey,
          );
          final res9 = await dl.downloadChapter(
            book: book,
            chapter: ch9,
            orderIndex: 8,
            totalBookChapters: 12,
            chapterKey: ch9SignedKey,
          );
          expect(res3.status, OfflineTaskStatus.completed);
          expect(res9.status, OfflineTaskStatus.completed);
          ch9DownloadedId = res9.chapterId;

          // Turn ON persisted explicit offline mode!
          await dl.setOfflineModeOnly(true);
          onlineContainer.dispose();
        });

        // ---- Phase 2 (Cold Start in Explicit Offline Mode): Reset ALL counters to 0! ----
        totalHttpRequests = 0;
        coverHttpRequests = 0;

        final coldStore = LibraryStore(directory: root!);
        final spyEngine = _SpyMangaSourceEngine(
          chaptersHandler: (_, _) => all12Chapters,
          pagesHandler: (_, chUrl) => MangaPageBundle(
            chapterTitle: 'Online',
            images: [MangaImage(url: '$baseUrl/online_only.png')],
          ),
        );
        final coldContainer = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(coldStore),
            mangaSourceEngineProvider.overrideWithValue(spyEngine),
          ],
        );
        addTearDown(coldContainer.dispose);

        await tester.runAsync(() async {
          await coldContainer.read(bookSourcesProvider.notifier).ready;
          await coldContainer.read(libraryProvider.notifier).ready;
          await coldContainer.read(offlineDownloadProvider.notifier).ready;
        });

        // Verify offlineModeOnly persisted across cold restart!
        expect(coldContainer.read(offlineDownloadProvider).offlineModeOnly, isTrue);

        // 2a. Cover art widget emits 0 HTTP requests in offline mode!
        final loadedBook = coldContainer.read(libraryProvider).books.single;
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: coldContainer,
            child: MaterialApp(
              home: Scaffold(
                body: SizedBox(
                  width: 140,
                  height: 200,
                  child: BookCoverArt(book: loadedBook),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(coverHttpRequests, 0);
        expect(totalHttpRequests, 0);

        // 2b. Entry 1 — From OfflineDownloadsSheet directly targeting Chapter 9!
        final dlSession = _SpySession(
          loadedBook,
          library: coldContainer.read(libraryProvider.notifier),
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: coldContainer,
            child: MaterialApp(
              home: OnlineMangaReaderScreen(
                key: const ValueKey('entry_download_sheet'),
                book: loadedBook,
                session: dlSession,
                initialChapterId: ch9DownloadedId,
                initialChapterKey: ch9SignedKey,
              ),
            ),
          ),
        );
        for (var i = 0; i < 30 && !dlSession.done; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(dlSession.checkpoints, isNotEmpty);
        // MUST preserve full-book chapter index 8 (NOT subset index 1)!
        expect(dlSession.checkpoints.last.chapter, 8);
        expect(totalHttpRequests, 0);
        expect(spyEngine.chaptersCalls, 0);
        expect(spyEngine.pagesCalls, 0);

        // 2c. Entry 2 — From Bookmark pointing to Chapter 9 (signed URL!) page 4 / fraction 0.35!
        final bmSession = _SpySession(
          loadedBook,
          target: loadedBook.bookmarks.single,
          library: coldContainer.read(libraryProvider.notifier),
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: coldContainer,
            child: MaterialApp(
              home: OnlineMangaReaderScreen(
                key: const ValueKey('entry_bookmark'),
                book: loadedBook,
                session: bmSession,
              ),
            ),
          ),
        );
        for (var i = 0; i < 30 && !bmSession.done; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(bmSession.checkpoints, isNotEmpty);
        expect(bmSession.checkpoints.last.chapter, 8);
        expect(bmSession.checkpoints.last.page, 5); // physical 4 -> display 5
        expect(bmSession.checkpoints.last.fraction, closeTo(0.35, 0.001));
        expect(totalHttpRequests, 0);
        expect(spyEngine.chaptersCalls, 0);
        expect(spyEngine.pagesCalls, 0);

        // 2d. Entry 3 — From Bookshelf (signed URL at Chapter 3, page 2 / fraction 0.25)!
        // Pass original book saved at Ch3 to simulate bookshelf continue-reading entry.
        final shelfSession = _SpySession(
          book,
          library: coldContainer.read(libraryProvider.notifier),
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: coldContainer,
            child: MaterialApp(
              home: OnlineMangaReaderScreen(
                key: const ValueKey('entry_bookshelf'),
                book: book,
                session: shelfSession,
              ),
            ),
          ),
        );
        for (var i = 0; i < 30 && !shelfSession.done; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(shelfSession.checkpoints, isNotEmpty);
        // MUST preserve full-book index 2 (NOT subset index 0)!
        expect(shelfSession.checkpoints.last.chapter, 2);
        expect(shelfSession.checkpoints.last.page, 3); // physical 2 -> display 3
        expect(shelfSession.checkpoints.last.fraction, closeTo(0.25, 0.001));
        expect(totalHttpRequests, 0);
        expect(spyEngine.bookInfoCalls, 0);
        expect(spyEngine.chaptersCalls, 0);
        expect(spyEngine.pagesCalls, 0);

        // ---- Phase 3 (Re-online): Disable offline mode -> full 12-chapter TOC works & signed Ch3 hits offline manifest! ----
        await tester.runAsync(() async {
          await coldContainer
              .read(offlineDownloadProvider.notifier)
              .setOfflineModeOnly(false);
        });
        final onlineAgainSession = _SpySession(
          book,
          library: coldContainer.read(libraryProvider.notifier),
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: coldContainer,
            child: MaterialApp(
              home: OnlineMangaReaderScreen(
                key: const ValueKey('entry_online_again'),
                book: book,
                session: onlineAgainSession,
              ),
            ),
          ),
        );
        for (var i = 0; i < 30 && !onlineAgainSession.done; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(spyEngine.chaptersCalls, 1);
        // Because Ch3 is already downloaded locally, pagesCalls stays 0 even when online!
        expect(spyEngine.pagesCalls, 0);
        expect(onlineAgainSession.checkpoints.last.chapter, 2);
        expect(onlineAgainSession.checkpoints.last.page, 3);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'H05 UI: OnlineMangaReaderScreen renders per-page repair button when online (fetching ONLY broken page) and blocks repair in offline mode',
      (tester) async {
        final prevOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevOverrides);
        SharedPreferences.setMockInitialValues({});
        final root = await tester.runAsync(
          () => Directory.systemTemp.createTemp('lumina_h05_ui_'),
        );
        addTearDown(() async {
          try {
            await root!.delete(recursive: true);
          } catch (_) {}
        });

        final pages = [
          for (var i = 0; i < 4; i++)
            _makeValidPng('h05_ui_p$i', extraPayloadBytes: 256),
        ];
        final hits = <String, int>{};
        final server = await tester.runAsync(() async {
          final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          s.listen((req) async {
            hits[req.uri.path] = (hits[req.uri.path] ?? 0) + 1;
            final m = RegExp(r'^/p(\d+)\.png$').firstMatch(req.uri.path);
            if (m != null) {
              final body = pages[int.parse(m.group(1)!)];
              req.response
                ..statusCode = 200
                ..headers.contentType = ContentType('image', 'png')
                ..contentLength = body.length
                ..add(body);
              await req.response.close();
              return;
            }
            req.response.statusCode = 404;
            await req.response.close();
          });
          return s;
        });
        addTearDown(() => server!.close(force: true));

        final baseUrl = 'http://127.0.0.1:${server!.port}';
        final src = BookSource(
          id: 'src_h05_ui',
          name: 'H05 UI Source',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: baseUrl,
          searchUrlTemplate: '$baseUrl/s?q={query}',
        );
        final ch1 = MangaChapter(
          id: 'ch_ui_1',
          title: '第 1 话',
          url: '$baseUrl/ch/1',
        );
        final book = BookItem(
          id: 'book_h05_ui',
          fileHash: 'hash_h05_ui',
          title: '修复界面测试',
          author: '作者',
          format: BookFormat.onlineManga,
          filePath: '',
          fileSize: 0,
          accentColorValue: 0xFF274060,
          addedAt: DateTime(2026, 12, 27),
          sourceId: src.id,
          sourceName: src.name,
          remoteBookUrl: '$baseUrl/book/1',
          currentChapterIndex: 0,
          currentPage: 1,
          location: ReadingLocation(
            kind: LocationKind.comic,
            revision: 'hash_h05_ui',
            chapterKey: ReaderSession.key(ch1.url),
            page: 0,
          ),
        );

        final store = LibraryStore(directory: root!);
        final engine = _SpyMangaSourceEngine(
          chaptersHandler: (_, _) => [ch1],
          pagesHandler: (_, _) => MangaPageBundle(
            chapterTitle: ch1.title,
            images: [
              for (var i = 0; i < 4; i++) MangaImage(url: '$baseUrl/p$i.png'),
            ],
          ),
        );
        final container = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            mangaSourceEngineProvider.overrideWithValue(engine),
          ],
        );
        addTearDown(container.dispose);

        await tester.runAsync(() async {
          await store.saveBookSources([src]);
          await store.saveBooks([book]);
          await container.read(bookSourcesProvider.notifier).ready;
          await container.read(libraryProvider.notifier).ready;
          await container.read(offlineDownloadProvider.notifier).ready;
          final dl = container.read(offlineDownloadProvider.notifier);
          final res = await dl.downloadChapter(
            book: book,
            chapter: ch1,
            orderIndex: 0,
          );
          expect(res.status, OfflineTaskStatus.completed);

          // Corrupt page 0 on disk!
          final m = (await OfflineManifestStore(store).load()).find(
            book.id,
            ch1.id!,
          )!;
          final p0 = File(p.join(root.path, m.pages[0].relativePath));
          await p0.writeAsBytes(utf8.encode('BROKEN_PAGE_0'), flush: true);
          await dl.setOfflineModeOnly(true);
        });

        // 1. Offline mode: NO repair button, shows offline block notice, 0 HTTP requests!
        hits.clear();
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: OnlineMangaReaderScreen(
                key: const ValueKey('h05_offline'),
                book: book,
              ),
            ),
          ),
        );
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(find.text('修复此页'), findsNothing);
        expect(find.textContaining('当前处于离线模式'), findsOneWidget);
        expect(hits, isEmpty);

        // 2. Switch back online: shows「修复此页」, tapping it fetches ONLY /p0.png!
        await tester.runAsync(
          () => container
              .read(offlineDownloadProvider.notifier)
              .setOfflineModeOnly(false),
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: OnlineMangaReaderScreen(
                key: const ValueKey('h05_online'),
                book: book,
              ),
            ),
          ),
        );
        for (var i = 0; i < 20 && find.text('修复此页').evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(find.text('修复此页'), findsOneWidget);
        await tester.tap(find.text('修复此页'));
        await tester.pump();
        for (var i = 0;
            i < 120 &&
                (hits.isEmpty ||
                    !(container
                            .read(offlineDownloadProvider)
                            .manifests['${book.id}|${ch1.id!}']
                            ?.completed ??
                        false));
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        await tester.pump();

        // ONLY page 0 was fetched to repair, placeholder gone, and manifest restored complete!
        expect(hits.keys.toSet(), {'/p0.png'});
        expect(hits['/p0.png'], 1);
        final repairedManifest = container
            .read(offlineDownloadProvider)
            .manifests['${book.id}|${ch1.id!}']!;
        expect(repairedManifest.completed, isTrue);
        expect(repairedManifest.integrityState, OfflineIntegrityState.complete);
        expect(find.text('修复此页'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });
}
