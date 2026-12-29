import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/manga/offline_download_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DirectHttpOverrides extends HttpOverrides {}

final Uint8List _valid1x1Png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

Uint8List _validEpubBytes({String title = 'Fix F Valid Book'}) {
  final archive = Archive()
    ..addFile(
      ArchiveFile.noCompress(
        'mimetype',
        'application/epub+zip'.length,
        utf8.encode('application/epub+zip'),
      ),
    )
    ..addFile(
      ArchiveFile.string(
        'META-INF/container.xml',
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
        '<rootfiles><rootfile full-path="OEBPS/content.opf" '
        'media-type="application/oebps-package+xml"/></rootfiles></container>',
      ),
    )
    ..addFile(
      ArchiveFile.string(
        'OEBPS/content.opf',
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<package xmlns="http://www.idpf.org/2007/opf" version="3.0">'
        '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
        '<dc:title>$title</dc:title><dc:creator>QA Author</dc:creator></metadata>'
        '<manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>'
        '<spine><itemref idref="c1"/></spine></package>',
      ),
    )
    ..addFile(
      ArchiveFile.string(
        'OEBPS/ch1.xhtml',
        '<html xmlns="http://www.w3.org/1999/xhtml"><body><p>Valid chapter text.</p></body></html>',
      ),
    );
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

BookSource _zlibSource({
  String id = 'zlib_f',
  String user = 'alice@example.invalid',
  String pass = 'pass-a',
  String cookie = 'remix_userid=1; remix_userkey=ok',
}) => BookSource(
  id: id,
  name: 'Synthetic ZLib F',
  description: '',
  type: BookSourceType.customJson,
  baseUrl: 'https://books.invalid',
  searchUrlTemplate: '/eapi/book/search',
  authUsername: user,
  authPassword: pass,
  cookieHeader: cookie,
  ruleJson: '{"engine":"zlibrary"}',
);

BookSource _opdsSource({
  String id = 'opds_f',
  String baseUrl = 'https://books.invalid',
}) => BookSource(
  id: id,
  name: 'Synthetic OPDS F',
  description: '',
  type: BookSourceType.opds,
  baseUrl: baseUrl,
  searchUrlTemplate: '$baseUrl/search?q={query}',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('Round 2 · F · downloadOptionalCover propagation & degradation contract', () {
    test(
      'propagates RequestCancelledException, OfflineModeBlockedException, and parent deadline TimeoutException, while degrading ordinary 404 or cover-only sub-budget timeout to null',
      () async {
        var online = true;
        var networkCalls = 0;
        final coverStarted = Completer<void>();
        final releaseCover = Completer<void>();

        final svc = BookSourceService(
          ensureNetworkAllowed: () async => online,
          client: MockClient((r) async {
            networkCalls++;
            if (r.url.path == '/cover-404.png') {
              return http.Response('not found', 404);
            }
            if (r.url.path == '/cover-slow.png') {
              if (!coverStarted.isCompleted) coverStarted.complete();
              await releaseCover.future;
              return http.Response.bytes(_valid1x1Png, 200);
            }
            if (r.url.path == '/cover-hang.png') {
              await Future<void>.delayed(const Duration(seconds: 5));
              return http.Response.bytes(_valid1x1Png, 200);
            }
            return http.Response.bytes(_valid1x1Png, 200);
          }),
        );
        final src = _opdsSource();

        // 1. Pre-cancelled token -> throws RequestCancelledException with 0 requests!
        final cancelled = RequestToken()..cancel(reason: 'user_cancelled');
        await expectLater(
          svc.downloadOptionalCover(
            'https://books.invalid/cover.png',
            source: src,
            token: cancelled,
          ),
          throwsA(isA<RequestCancelledException>()),
        );
        expect(networkCalls, 0);

        // 2. Mid-flight cancel -> throws RequestCancelledException!
        final midToken = RequestToken(timeout: const Duration(seconds: 10));
        final midFuture = svc.downloadOptionalCover(
          'https://books.invalid/cover-slow.png',
          source: src,
          token: midToken,
        );
        await coverStarted.future;
        midToken.cancel(reason: 'aborted_mid_cover');
        await expectLater(midFuture, throwsA(isA<RequestCancelledException>()));
        releaseCover.complete();

        // 3. Offline mode active -> throws OfflineModeBlockedException (NOT null)!
        online = false;
        await expectLater(
          svc.downloadOptionalCover(
            'https://books.invalid/cover.png',
            source: src,
            token: RequestToken(timeout: const Duration(seconds: 5)),
          ),
          throwsA(isA<OfflineModeBlockedException>()),
        );
        online = true;

        // 4. Overall parent token deadline expires -> rethrows TimeoutException!
        final tightParent = RequestToken(
          timeout: const Duration(milliseconds: 90),
        );
        await expectLater(
          svc.downloadOptionalCover(
            'https://books.invalid/cover-hang.png',
            source: src,
            token: tightParent,
            timeout: const Duration(seconds: 12),
          ),
          throwsA(isA<TimeoutException>()),
        );

        // 5. Cover-only short sub-budget expires while parent STILL has plenty
        //    of time -> degrades cleanly to null!
        final generousParent = RequestToken(
          timeout: const Duration(seconds: 20),
        );
        final degradedTimeout = await svc.downloadOptionalCover(
          'https://books.invalid/cover-hang.png',
          source: src,
          token: generousParent,
          timeout: const Duration(milliseconds: 70),
        );
        expect(degradedTimeout, isNull);

        // 6. Ordinary 404 while parent token alive & online -> degrades to null!
        final degraded404 = await svc.downloadOptionalCover(
          'https://books.invalid/cover-404.png',
          source: src,
          token: generousParent,
        );
        expect(degraded404, isNull);
      },
    );
  });

  group('Round 2 · F · Pre-import commit boundary across cancel, timeout, offline & lifecycle', () {
    for (final fault in const [
      'cancel',
      'parent_timeout',
      'offline_toggle',
      'clear_session',
      'disable_source',
      'delete_source',
      'switch_account',
    ]) {
      test(
        'fault "$fault" during slow cover AFTER main file finishes aborts before vault commit with 0 books and 0 stray files',
        () async {
          final tmp = Directory.systemTemp.createTempSync('r2_f_commit_$fault');
          addTearDown(() {
            if (tmp.existsSync()) tmp.deleteSync(recursive: true);
          });
          final store = LibraryStore(directory: tmp);
          final epubBytes = _validEpubBytes();
          final src = _zlibSource(id: 'zlib_commit_$fault');
          await store.saveBookSources([src]);

          final coverEntered = Completer<void>();
          final releaseCover = Completer<void>();
          var onlineFlag = true;

          final mockClient = MockClient((r) async {
            if (r.url.path == '/eapi/book/1/h1/file') {
              return http.Response.bytes(
                epubBytes,
                200,
                headers: {
                  'content-type': 'application/epub+zip',
                  'content-length': '${epubBytes.length}',
                },
              );
            }
            if (r.url.path == '/cover.png') {
              if (!coverEntered.isCompleted) coverEntered.complete();
              await releaseCover.future;
              return http.Response.bytes(_valid1x1Png, 200);
            }
            return http.Response('not found', 404);
          });

          final container = ProviderContainer(
            overrides: [
              libraryStoreProvider.overrideWithValue(store),
              offlineDownloadProvider.overrideWith(
                () => _ControllableOfflineNotifier(() => onlineFlag),
              ),
              bookSourceServiceProvider.overrideWith(
                (ref) => BookSourceService(
                  client: mockClient,
                  cookieStore: ref.read(sourceCookieStoreProvider),
                  scheduler: ref.read(sourceRequestSchedulerProvider),
                  ensureNetworkAllowed: () => ref
                      .read(offlineDownloadProvider.notifier)
                      .ensureNetworkAllowed(),
                  hasPersistedSource: (id) =>
                      ref.read(bookSourcesByIdProvider).containsKey(id),
                  isSessionScopeValid: (id, expectedKey) {
                    final cur = ref.read(bookSourcesByIdProvider)[id];
                    if (cur == null || !cur.enabled) return false;
                    return cur.id == id &&
                        cur.enabled &&
                        cur.authUsername == src.authUsername &&
                        expectedKey.isNotEmpty;
                  },
                ),
              ),
            ],
          );
          addTearDown(container.dispose);

          await container.read(bookSourcesProvider.notifier).ready;
          await container.read(libraryProvider.notifier).ready;

          final entry = RemoteBookEntry(
            id: 'entry_$fault',
            title: 'Should Abort $fault',
            author: 'Author',
            summary: '',
            coverUrl: 'https://books.invalid/cover.png',
            downloadUrl: 'https://books.invalid/eapi/book/1/h1/file',
            formatExtension: 'epub',
            sourceId: src.id,
            sourceName: src.name,
          );

          final token = fault == 'parent_timeout'
              ? RequestToken(timeout: const Duration(milliseconds: 140))
              : RequestToken(timeout: const Duration(seconds: 20));

          final dlFuture = container
              .read(discoverProvider.notifier)
              .downloadAndImport(entry, token: token);

          // Attach matcher immediately so sync cancellation never raises unhandled.
          final expectation = expectLater(
            dlFuture,
            throwsA(
              fault == 'parent_timeout'
                  ? isA<TimeoutException>()
                  : (fault == 'offline_toggle'
                        ? isA<OfflineModeBlockedException>()
                        : isA<RequestCancelledException>()),
            ),
          );

          await coverEntered.future;

          switch (fault) {
            case 'cancel':
              token.cancel(reason: 'user_aborted_during_cover');
            case 'parent_timeout':
              // Wait for the 140ms parent deadline to expire while cover stalls.
              await Future<void>.delayed(const Duration(milliseconds: 220));
            case 'offline_toggle':
              onlineFlag = false;
              releaseCover.complete();
            case 'clear_session':
              container.read(bookSourceServiceProvider).clearSession(src.id);
            case 'disable_source':
              await container
                  .read(bookSourcesProvider.notifier)
                  .toggleEnabled(src.id, false);
            case 'delete_source':
              await container
                  .read(bookSourcesProvider.notifier)
                  .removeSource(src.id);
            case 'switch_account':
              await container
                  .read(bookSourcesProvider.notifier)
                  .updateSource(
                    src.copyWith(
                      authUsername: 'bob@example.invalid',
                      authPassword: 'pass-b',
                      cookieHeader: 'remix_userid=2; remix_userkey=bob',
                    ),
                  );
          }

          if (!releaseCover.isCompleted) releaseCover.complete();
          await expectation;

          // Zero books imported, zero downloading lock left behind, zero files in books/ or covers/!
          expect(container.read(libraryProvider).books, isEmpty);
          expect(
            container.read(discoverProvider).downloadingIds.contains(entry.id),
            isFalse,
          );
          final booksDir = Directory('${tmp.path}${Platform.pathSeparator}books');
          final coversDir = Directory('${tmp.path}${Platform.pathSeparator}covers');
          expect(
            booksDir.existsSync() ? booksDir.listSync().length : 0,
            0,
            reason: 'books/ must remain empty on $fault',
          );
          expect(
            coversDir.existsSync() ? coversDir.listSync().length : 0,
            0,
            reason: 'covers/ must remain empty on $fault',
          );
        },
      );
    }

    test(
      'degraded cover (404) still imports valid downloaded book cleanly when parent token & source stay valid',
      () async {
        final tmp = Directory.systemTemp.createTempSync('r2_f_degrade_ok');
        addTearDown(() {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        final store = LibraryStore(directory: tmp);
        final epubBytes = _validEpubBytes(title: 'Cover 404 Still Imports');
        final src = _opdsSource(id: 'opds_degrade_ok');
        await store.saveBookSources([src]);

        final mockClient = MockClient((r) async {
          if (r.url.path == '/book.epub') {
            return http.Response.bytes(
              epubBytes,
              200,
              headers: {
                'content-type': 'application/epub+zip',
                'content-length': '${epubBytes.length}',
              },
            );
          }
          return http.Response('missing cover', 404);
        });

        final container = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            offlineDownloadProvider.overrideWith(
              () => _ControllableOfflineNotifier(() => true),
            ),
            bookSourceServiceProvider.overrideWith(
              (ref) => BookSourceService(
                client: mockClient,
                cookieStore: ref.read(sourceCookieStoreProvider),
                scheduler: ref.read(sourceRequestSchedulerProvider),
                ensureNetworkAllowed: () => ref
                    .read(offlineDownloadProvider.notifier)
                    .ensureNetworkAllowed(),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(bookSourcesProvider.notifier).ready;
        await container.read(libraryProvider.notifier).ready;

        final entry = RemoteBookEntry(
          id: 'entry_404_cover',
          title: 'Cover 404 Still Imports',
          author: 'Author',
          summary: '',
          coverUrl: 'https://books.invalid/missing-cover.png',
          downloadUrl: 'https://books.invalid/book.epub',
          formatExtension: 'epub',
          sourceId: src.id,
          sourceName: src.name,
        );

        final ok = await container
            .read(discoverProvider.notifier)
            .downloadAndImport(entry);
        expect(ok, isTrue);
        expect(container.read(libraryProvider).books.length, 1);
        expect(
          container.read(libraryProvider).books.single.title,
          'Cover 404 Still Imports',
        );
      },
    );
  });

  group('Round 2 · F · Real loopback socket slow-stream abort & scheduler release', () {
    test(
      'cancel and timeout abort actual underlying TCP stream on loopback ServerSocket and release capacity-1 scheduler',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final server = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          final base = 'http://127.0.0.1:${server.port}';
          final epubBytes = _validEpubBytes(title: 'After Abort Recovery');

          var activeStreamDisconnected = Completer<void>();
          var streamChunksSent = 0;

          server.listen((Socket sock) async {
            final reqBuf = StringBuffer();
            var handled = false;
            var closed = false;

            sock.listen(
              (data) async {
                if (handled) return;
                reqBuf.write(utf8.decode(data, allowMalformed: true));
                final raw = reqBuf.toString();
                if (!raw.contains('\r\n\r\n')) return;
                handled = true;

                final firstLine = raw.split('\r\n').first;
                if (firstLine.contains('/slow-stream.txt')) {
                  try {
                    sock.write(
                      'HTTP/1.1 200 OK\r\n'
                      'Content-Type: text/plain\r\n'
                      'Transfer-Encoding: chunked\r\n'
                      '\r\n',
                    );
                    await sock.flush();
                    for (var i = 0; i < 400 && !closed; i++) {
                      streamChunksSent++;
                      final body = 'chunk_$i\n';
                      final hex = body.length.toRadixString(16);
                      sock.write('$hex\r\n$body\r\n');
                      await sock.flush();
                      await Future<void>.delayed(
                        const Duration(milliseconds: 15),
                      );
                    }
                  } catch (_) {
                    closed = true;
                    if (!activeStreamDisconnected.isCompleted) {
                      activeStreamDisconnected.complete();
                    }
                  } finally {
                    sock.destroy();
                  }
                  return;
                }

                if (firstLine.contains('/fast.epub')) {
                  sock.write(
                    'HTTP/1.1 200 OK\r\n'
                    'Content-Type: application/epub+zip\r\n'
                    'Content-Length: ${epubBytes.length}\r\n'
                    'Connection: close\r\n'
                    '\r\n',
                  );
                  sock.add(epubBytes);
                  await sock.flush();
                  await sock.close();
                  return;
                }

                sock.write(
                  'HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
                );
                await sock.close();
              },
              onDone: () {
                closed = true;
                if (!activeStreamDisconnected.isCompleted) {
                  activeStreamDisconnected.complete();
                }
              },
              onError: (_) {
                closed = true;
                if (!activeStreamDisconnected.isCompleted) {
                  activeStreamDisconnected.complete();
                }
              },
            );
          });

          addTearDown(() => server.close());

          // Capacity-1 scheduler (perSourceMaxConcurrency: 1, zero spacing so
          // the second live-stream test connects immediately) + real IOClient!
          final src = _opdsSource(id: 'loopback_f', baseUrl: base);
          final svc = BookSourceService(
            scheduler: SourceRequestScheduler(
              perSourceMaxConcurrency: 1,
              rateLimitSpacing: Duration.zero,
            ),
          );

          // 1. Explicit cancel during live chunked TCP stream aborts real socket!
          activeStreamDisconnected = Completer<void>();
          streamChunksSent = 0;
          final cancelToken = RequestToken(
            timeout: const Duration(seconds: 10),
          );
          final swCancel = Stopwatch()..start();
          final cancelFuture = svc.downloadBytes(
            '$base/slow-stream.txt',
            source: src,
            token: cancelToken,
            expectedExtension: 'txt',
          );
          await Future<void>.delayed(const Duration(milliseconds: 90));
          cancelToken.cancel(reason: 'stop_socket');
          await expectLater(
            cancelFuture,
            throwsA(isA<RequestCancelledException>()),
          );
          swCancel.stop();
          expect(swCancel.elapsedMilliseconds, lessThan(1500));
          // Prove underlying TCP socket actually connected & closed on server side!
          await activeStreamDisconnected.future.timeout(
            const Duration(seconds: 2),
          );
          expect(streamChunksSent, greaterThan(0));
          expect(streamChunksSent, lessThan(100));

          // 2. Shared deadline timeout during live chunked TCP stream aborts real socket!
          activeStreamDisconnected = Completer<void>();
          streamChunksSent = 0;
          final timeoutToken = RequestToken(
            timeout: const Duration(milliseconds: 140),
          );
          final swTimeout = Stopwatch()..start();
          await expectLater(
            svc.downloadBytes(
              '$base/slow-stream.txt',
              source: src,
              token: timeoutToken,
              expectedExtension: 'txt',
            ),
            throwsA(isA<TimeoutException>()),
          );
          swTimeout.stop();
          expect(swTimeout.elapsedMilliseconds, lessThan(1500));
          await activeStreamDisconnected.future.timeout(
            const Duration(seconds: 2),
          );
          expect(streamChunksSent, greaterThan(0));
          expect(streamChunksSent, lessThan(100));

          // 3. Capacity-1 scheduler slot is cleanly released -> immediate next download succeeds!
          final recovered = await svc.downloadBytes(
            '$base/fast.epub',
            source: src,
            expectedExtension: 'epub',
          );
          expect(recovered.length, epubBytes.length);
        }, _DirectHttpOverrides());
      },
    );
  });
}

class _ControllableOfflineNotifier extends OfflineDownloadNotifier {
  _ControllableOfflineNotifier(this._isOnline);
  final bool Function() _isOnline;

  @override
  OfflineDownloadState build() => const OfflineDownloadState(
    offlineModePrefStatus: OfflineModePrefStatus.loaded,
    offlineModeOnly: false,
  );

  @override
  Future<bool> ensureNetworkAllowed() async => _isOnline();
}
