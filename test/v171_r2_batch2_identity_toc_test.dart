import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lumina_read/core/manga/manga_follow.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/manga.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/offline/offline_download.dart';
import 'package:lumina_read/core/sources/manga_source_engine.dart';
import 'package:lumina_read/core/sources/source_identity.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/reader/online_manga_reader_screen.dart';
import 'package:lumina_read/features/reader/reader_session.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DirectHttpOverrides extends HttpOverrides {}

int _crc32(List<int> data) {
  var crc = 0xFFFFFFFF;
  for (final b in data) {
    crc ^= b;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? ((crc >>> 1) ^ 0xEDB88320) : (crc >>> 1);
    }
  }
  return crc ^ 0xFFFFFFFF;
}

List<int> _makeValidPng(int seed) {
  final base = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
  );
  final payload = utf8.encode('k\x00batch2_$seed');
  final chunkType = utf8.encode('tEXt');
  final crc = _crc32([...chunkType, ...payload]);
  final len = payload.length;
  final textChunk = <int>[
    (len >> 24) & 0xFF,
    (len >> 16) & 0xFF,
    (len >> 8) & 0xFF,
    len & 0xFF,
    ...chunkType,
    ...payload,
    (crc >> 24) & 0xFF,
    (crc >> 16) & 0xFF,
    (crc >> 8) & 0xFF,
    crc & 0xFF,
  ];
  return <int>[
    ...base.sublist(0, base.length - 12),
    ...textChunk,
    ...base.sublist(base.length - 12),
  ];
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
    await tester.pump(const Duration(milliseconds: 10));
    if (predicate()) return;
  }
}

class _StubMangaEngine extends MangaSourceEngine {
  _StubMangaEngine({required this.onChapters});

  final Future<List<MangaChapter>> Function(BookSource source, String bookUrl)
  onChapters;

  @override
  Future<List<MangaChapter>> chapters(
    BookSource source,
    String bookUrl, {
    required Map<String, dynamic> book,
    RequestPriority priority = RequestPriority.interactive,
    RequestToken? token,
  }) => onChapters(source, bookUrl);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late String baseUrl;
  late Directory tempVault;
  late LibraryStore store;
  final pageBytes = <String, List<int>>{};
  final getCounts = <String, int>{};

  setUpAll(() async {
    HttpOverrides.global = _DirectHttpOverrides();
    for (var c = 1; c <= 12; c++) {
      for (var i = 0; i < 4; i++) {
        pageBytes['/ch$c/p$i.png'] = _makeValidPng(c * 100 + i);
      }
    }
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final path = req.uri.path;
      getCounts[path] = (getCounts[path] ?? 0) + 1;
      final data = pageBytes[path];
      if (data == null) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      req.response
        ..statusCode = 200
        ..headers.set('content-type', 'image/png')
        ..headers.contentLength = data.length
        ..add(data);
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
    HttpOverrides.global = null;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempVault = await Directory.systemTemp.createTemp('lumina_r2_b2_');
    store = LibraryStore(directory: tempVault);
    getCounts.clear();
  });

  tearDown(() async {
    if (await tempVault.exists()) {
      await tempVault.delete(recursive: true);
    }
  });

  group(
    'B03: Work Identity Preserves Ordered Repeated Params & Business Keys',
    () {
      test('ordered repeated query params ?tag=1&tag=2 vs ?tag=2&tag=1 stay distinct across forward/reverse re-add & restart; ephemeral sig refreshes merge cleanly', () async {
        final c1 = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        addTearDown(c1.dispose);
        final lib1 = c1.read(libraryProvider.notifier);
        await lib1.ready;

        final url12 = '$baseUrl/read?tag=1&tag=2';
        final url21 = '$baseUrl/read?tag=2&tag=1';
        final urlKeyA = '$baseUrl/read?key=alpha&p=1&q=hero';
        final urlKeyB = '$baseUrl/read?key=beta&p=1&q=hero';
        final urlPage2 = '$baseUrl/read?key=alpha&p=2&q=hero';

        final b12 = await lib1.addOnlineManga(
          title: 'Work 12',
          author: 'Author 12',
          bookUrl: url12,
          sourceId: 'src_1',
          sourceName: 'S1',
        );
        final b21 = await lib1.addOnlineManga(
          title: 'Work 21',
          author: 'Author 21',
          bookUrl: url21,
          sourceId: 'src_1',
          sourceName: 'S1',
        );
        final bKeyA = await lib1.addOnlineManga(
          title: 'Work Key A',
          author: 'Author A',
          bookUrl: urlKeyA,
          sourceId: 'src_1',
          sourceName: 'S1',
        );
        final bKeyB = await lib1.addOnlineManga(
          title: 'Work Key B',
          author: 'Author B',
          bookUrl: urlKeyB,
          sourceId: 'src_1',
          sourceName: 'S1',
        );
        final bPage2 = await lib1.addOnlineManga(
          title: 'Work Page 2',
          author: 'Author P2',
          bookUrl: urlPage2,
          sourceId: 'src_1',
          sourceName: 'S1',
        );

        final ids = {b12!.id, b21!.id, bKeyA!.id, bKeyB!.id, bPage2!.id};
        expect(ids, hasLength(5));
        expect(c1.read(libraryProvider).books, hasLength(5));

        // Reverse-order re-add + ephemeral signature refresh must update exact work without collapsing!
        final b21SigUrl =
            '$url21&sig=ephemeral_999&ts=1700000000&utm_source=app';
        final b12SigUrl = '$url12&token=temp_tok_abc';
        final b21Sig = await lib1.addOnlineManga(
          title: 'Work 21',
          author: 'Author 21',
          bookUrl: b21SigUrl,
          sourceId: 'src_1',
          sourceName: 'S1',
        );
        final b12Sig = await lib1.addOnlineManga(
          title: 'Work 12',
          author: 'Author 12',
          bookUrl: b12SigUrl,
          sourceId: 'src_1',
          sourceName: 'S1',
        );
        expect(b21Sig!.id, b21.id);
        expect(b12Sig!.id, b12.id);
        expect(c1.read(libraryProvider).books, hasLength(5));
        expect(b12Sig.urlAliases, contains(url12));
        expect(b21Sig.urlAliases, contains(url21));

        // Simulate restart with fresh store & container
        final c2 = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(
              LibraryStore(directory: tempVault),
            ),
          ],
        );
        addTearDown(c2.dispose);
        final lib2 = c2.read(libraryProvider.notifier);
        await lib2.ready;
        final afterRestart = c2.read(libraryProvider).books;
        expect(afterRestart, hasLength(5));
        expect(
          afterRestart.firstWhere((b) => b.id == b12.id).remoteBookUrl,
          b12SigUrl,
        );
        expect(
          afterRestart.firstWhere((b) => b.id == b21.id).remoteBookUrl,
          b21SigUrl,
        );

        // Weak legacy remoteWorkId must NOT collapse distinct ordered-param book URLs
        final legacyWithStaleKey = b12.copyWith(
          remoteBookUrl: url12,
          remoteWorkId: 'legacy_weak_key',
        );
        await store.saveBooks([legacyWithStaleKey]);
        final c3 = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(
              LibraryStore(directory: tempVault),
            ),
          ],
        );
        addTearDown(c3.dispose);
        final lib3 = c3.read(libraryProvider.notifier);
        await lib3.ready;
        final addedOther = await lib3.addOnlineManga(
          title: 'Work 21 New',
          author: 'Author 21',
          bookUrl: url21,
          sourceId: 'src_1',
          sourceName: 'S1',
        );
        expect(addedOther!.id, isNot(legacyWithStaleKey.id));
        expect(c3.read(libraryProvider).books, hasLength(2));

        // Confirmed source migration alias resolves and rebinds cleanly
        final idStore = SourceIdentityStore(store);
        await idStore.save(
          const SourceIdentityMap(aliases: {'src_1': 'src_2'}),
        );
        final rebound = await lib3.addOnlineManga(
          title: 'Work 12',
          author: 'Author 12',
          bookUrl: url12,
          sourceId: 'src_2',
          sourceName: 'S2 Migrated',
        );
        expect(rebound!.id, legacyWithStaleKey.id);
        expect(rebound.sourceId, 'src_2');
        expect(rebound.remoteWorkId, SourceIdentity.extractWorkKey(url12));
      });
    },
  );

  group('H04: Chapter Identity Preserves p/page/key/q & Ordered Params', () {
    test('unfollowed & followed chapters with ?p=1/?p=2 and ?key=1/?key=2 get distinct IDs, distinct offline storage, real ch2 download, and signature refresh stays matched', () async {
      final src = BookSource(
        id: 'src_h04',
        name: 'H04',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: baseUrl,
        searchUrlTemplate: '$baseUrl/s?q={{key}}',
      );

      // 1. Verify chapter URL normalization keeps p, page, key, q, query, ordered params
      expect(
        SourceIdentity.normalizeChapterUrl('$baseUrl/chapter?p=1&sig=old'),
        SourceIdentity.normalizeChapterUrl('$baseUrl/chapter?p=1&sig=new'),
      );
      expect(
        SourceIdentity.normalizeChapterUrl('$baseUrl/chapter?p=1'),
        isNot(SourceIdentity.normalizeChapterUrl('$baseUrl/chapter?p=2')),
      );
      expect(
        SourceIdentity.normalizeChapterUrl('$baseUrl/chapter?key=1'),
        isNot(SourceIdentity.normalizeChapterUrl('$baseUrl/chapter?key=2')),
      );
      expect(
        SourceIdentity.normalizeChapterUrl(
          '$baseUrl/chapter?page=1&tag=a&tag=b',
        ),
        isNot(
          SourceIdentity.normalizeChapterUrl(
            '$baseUrl/chapter?page=1&tag=b&tag=a',
          ),
        ),
      );

      // 2. Unfollowed offline downloads for ?p=1, ?p=2, ?key=1, ?key=2
      var activeChapterIndex = 1;
      final mgr = OfflineDownloadManager(
        store: store,
        httpClient: http.Client(),
        sourceLookup: (_) => src,
        pageListResolver: (task, _) async => [
          for (var i = 0; i < 4; i++)
            MangaImage(url: '$baseUrl/ch$activeChapterIndex/p$i.png'),
        ],
      );

      final specs = [
        (idx: 1, ch: MangaChapter(title: 'P1', url: '$baseUrl/chapter?p=1')),
        (idx: 2, ch: MangaChapter(title: 'P2', url: '$baseUrl/chapter?p=2')),
        (idx: 3, ch: MangaChapter(title: 'K1', url: '$baseUrl/chapter?key=1')),
        (idx: 4, ch: MangaChapter(title: 'K2', url: '$baseUrl/chapter?key=2')),
      ];
      final resolvedIds = <String>{};
      for (final s in specs) {
        activeChapterIndex = s.idx;
        final cid = OfflineDownloadTask.resolveStableChapterId(
          bookId: 'bk_h04',
          chapter: s.ch,
        );
        resolvedIds.add(cid);
        final task = await mgr.enqueueChapter(
          bookId: 'bk_h04',
          bookTitle: 'H04 Book',
          sourceId: src.id,
          chapterId: cid,
          chapterTitle: s.ch.title,
          chapterUrl: s.ch.url,
          orderIndex: s.idx - 1,
        );
        final res = await mgr.runTask(task.taskKey);
        expect(res.status, OfflineTaskStatus.completed);
      }
      expect(resolvedIds, hasLength(4));
      expect(getCounts['/ch1/p0.png'], 1);
      expect(getCounts['/ch2/p0.png'], 1);
      expect(getCounts['/ch3/p0.png'], 1);
      expect(getCounts['/ch4/p0.png'], 1);

      final manifests = await OfflineManifestStore(store).load();
      final bookManifests = manifests.chaptersForBook(
        'bk_h04',
        includePartial: true,
      );
      expect(bookManifests, hasLength(4));
      // Distinct storage dirs & lookup keys (none cross-match!)
      final pageDirSet = bookManifests
          .map(
            (m) => m.pages.first.relativePath
                .split(RegExp(r'[/\\]'))
                .sublist(0, 3)
                .join('/'),
          )
          .toSet();
      expect(pageDirSet, hasLength(4));
      final p1Key = ReaderSession.key('$baseUrl/chapter?p=1');
      final p2Key = ReaderSession.key('$baseUrl/chapter?p=2');
      final k1Key = ReaderSession.key('$baseUrl/chapter?key=1');
      final k2Key = ReaderSession.key('$baseUrl/chapter?key=2');
      expect(
        bookManifests.where((m) => m.strongLookupKeys.contains(p1Key)),
        hasLength(1),
      );
      expect(
        bookManifests.where((m) => m.strongLookupKeys.contains(p2Key)),
        hasLength(1),
      );
      expect(
        bookManifests.where((m) => m.strongLookupKeys.contains(k1Key)),
        hasLength(1),
      );
      expect(
        bookManifests.where((m) => m.strongLookupKeys.contains(k2Key)),
        hasLength(1),
      );

      // 3. Followed diff: prepend + reverse + sig refresh preserves identity
      final init = MangaChapterDiffEngine.applySnapshot(
        existing: MangaFollowRecord.initial(
          bookId: 'bk_h04',
          sourceId: src.id,
          bookTitle: 'H04 Book',
          remoteBookUrl: '$baseUrl/work/h04',
        ),
        incoming: [
          MangaChapter(title: 'C1', url: '$baseUrl/chapter?p=1&sig=old1'),
          MangaChapter(title: 'C2', url: '$baseUrl/chapter?p=2&sig=old2'),
        ],
      ).record;
      expect(init.chapters, hasLength(2));
      final c1Internal = init.chapters[0].internalId;
      final c2Internal = init.chapters[1].internalId;
      expect(c1Internal, isNot(c2Internal));

      final afterShift = MangaChapterDiffEngine.applySnapshot(
        existing: init,
        incoming: [
          MangaChapter(title: 'C0', url: '$baseUrl/chapter?p=0'),
          MangaChapter(title: 'C2', url: '$baseUrl/chapter?p=2&sig=new2'),
          MangaChapter(title: 'C1', url: '$baseUrl/chapter?p=1&sig=new1'),
        ],
      );
      expect(afterShift.newChapterIds, hasLength(1));
      expect(
        afterShift.record.chapters
            .firstWhere((c) => c.title == 'C1')
            .internalId,
        c1Internal,
      );
      expect(
        afterShift.record.chapters
            .firstWhere((c) => c.title == 'C2')
            .internalId,
        c2Internal,
      );

      // 4. Failed re-download (v2) preserves existing v1 manifest cleanly
      final failingMgr = OfflineDownloadManager(
        store: store,
        httpClient: http.Client(),
        sourceLookup: (_) => src,
        pageListResolver: (_, _) async => [
          MangaImage(url: '$baseUrl/missing_404.png'),
        ],
      );
      final p1Id = OfflineDownloadTask.resolveStableChapterId(
        bookId: 'bk_h04',
        chapter: specs[0].ch,
      );
      final failedTask = await failingMgr.enqueueChapter(
        bookId: 'bk_h04',
        bookTitle: 'H04 Book',
        sourceId: src.id,
        chapterId: p1Id,
        chapterTitle: 'P1',
        chapterUrl: '$baseUrl/chapter?p=1',
        forceContentRefresh: true,
      );
      expect(
        (await failingMgr.runTask(failedTask.taskKey)).status,
        OfflineTaskStatus.failed,
      );
      final afterFailManifest = (await OfflineManifestStore(
        store,
      ).load()).find('bk_h04', p1Id);
      expect(afterFailManifest, isNotNull);
      expect(afterFailManifest!.pages, hasLength(4));

      // 5. Ambiguous legacy chapterId collision guard (same explicit chapterId, different chapterUrl)
      final collideTask = await mgr.enqueueChapter(
        bookId: 'bk_h04',
        bookTitle: 'H04 Book',
        sourceId: src.id,
        chapterId: p1Id,
        chapterTitle: 'Different Chapter Same Legacy ID',
        chapterUrl: '$baseUrl/chapter?p=999',
      );
      expect(collideTask.status, OfflineTaskStatus.failed);
      expect(
        (await mgr.runTask(collideTask.taskKey)).status,
        OfflineTaskStatus.failed,
      );
      expect(
        (await OfflineManifestStore(
          store,
        ).load()).find('bk_h04', p1Id)?.chapterUrl,
        endsWith('?p=1'),
      );
    });
  });

  group('H10: TOC Completeness Proof & Paginated Collection', () {
    test('production chaptersDetailed marks paginated rule as partial and unpaginated as unknown; 12->3/9/11 unknown drops hold snapshot with 0 false alerts; confirmed deletion and full recovery work', () async {
      final paginatedSrc = BookSource(
        id: 'src_paginated',
        name: 'Paginated',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: baseUrl,
        searchUrlTemplate: '$baseUrl/s?q={{key}}',
        ruleJson: jsonEncode({
          'ruleToc': {'chapterList': '.ch', 'nextTocUrl': 'a.next@href'},
        }),
      );
      final plainSrc = BookSource(
        id: 'src_plain',
        name: 'Plain',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: baseUrl,
        searchUrlTemplate: '$baseUrl/s?q={{key}}',
        ruleJson: jsonEncode({
          'ruleToc': {'chapterList': '.ch'},
        }),
      );
      final baseChapters = [
        for (var i = 1; i <= 12; i++)
          MangaChapter(id: 'cid_$i', title: 'C$i', url: '$baseUrl/c$i'),
      ];
      final stubEngine = _StubMangaEngine(
        onChapters: (_, _) async => baseChapters,
      );
      final resPaginated = await stubEngine.chaptersDetailed(
        paginatedSrc,
        '$baseUrl/work/1',
        book: {'bookUrl': '$baseUrl/work/1'},
      );
      expect(resPaginated.completeness, TocCompleteness.partial);
      final resPlain = await stubEngine.chaptersDetailed(
        plainSrc,
        '$baseUrl/work/1',
        book: {'bookUrl': '$baseUrl/work/1'},
      );
      expect(resPlain.completeness, TocCompleteness.unknown);

      // End-to-end MangaFollowService via production detailedTocFetcher path
      final followStore = MangaFollowStore(store);
      final book = BookItem(
        id: 'bk_h10',
        fileHash: 'h10_rev',
        title: 'H10 Comic',
        author: 'A',
        format: BookFormat.onlineManga,
        filePath: '',
        fileSize: 0,
        accentColorValue: 0xFF224466,
        addedAt: DateTime(2026, 12, 1),
        remoteBookUrl: '$baseUrl/work/h10',
        sourceId: plainSrc.id,
        sourceName: plainSrc.name,
      );
      await store.saveBooks([book]);

      var nextResult = MangaTocFetchResult(
        chapters: baseChapters,
        completeness: TocCompleteness.unknown,
      );
      final alerts = <FollowNotificationEvent>[];
      var clock = DateTime(2026, 12, 10, 10, 0);
      final svc = MangaFollowService(
        store: store,
        followStore: followStore,
        tocFetcher: (_, _) async => nextResult.chapters,
        detailedTocFetcher: (_, _) async => nextResult,
        onNotificationsEmitted: alerts.addAll,
        clock: () => clock,
      );
      await svc.followBook(book);
      await svc.setNotificationsEnabled(book.id, true);
      nextResult = MangaTocFetchResult(
        chapters: baseChapters.take(3).toList(),
        completeness: TocCompleteness.partial,
        hasMorePages: true,
      );
      final firstPartial = await svc.refreshBook(book.id);
      expect(firstPartial.succeeded, isFalse);
      expect(firstPartial.record.chapters, isEmpty);
      expect(firstPartial.record.lastSuccessAt, isNull);
      nextResult = MangaTocFetchResult(chapters: baseChapters);
      final rInit = await svc.refreshBook(book.id);
      expect(rInit.succeeded, isTrue);
      expect(rInit.record.chapters, hasLength(12));

      // 12 -> 3, 12 -> 9, 12 -> 11 under unknown/partial ALL hold snapshot!
      for (final keepCount in [3, 9, 11]) {
        clock = clock.add(const Duration(minutes: 5));
        nextResult = MangaTocFetchResult(
          chapters: baseChapters.take(keepCount).toList(),
          completeness: TocCompleteness.unknown,
        );
        final held = await svc.refreshBook(book.id);
        expect(held.succeeded, isFalse);
        expect(held.record.chapters, hasLength(12));
        expect(held.record.removedChapters, isEmpty);
        expect(held.record.tocPendingVerification, isTrue);
        expect(held.record.pendingMissingChapterIds, hasLength(12 - keepCount));
        expect(alerts, isEmpty);
      }

      // Full recovery + 1 genuinely new chapter (C13) fires exactly 1 alert
      clock = clock.add(const Duration(minutes: 5));
      final thirteen = [
        ...baseChapters,
        MangaChapter(id: 'cid_13', title: 'C13', url: '$baseUrl/c13'),
      ];
      nextResult = MangaTocFetchResult(
        chapters: thirteen,
        completeness: TocCompleteness.unknown,
      );
      final recovered = await svc.refreshBook(book.id);
      expect(recovered.succeeded, isTrue);
      expect(recovered.record.chapters, hasLength(13));
      expect(recovered.record.tocPendingVerification, isFalse);
      expect(recovered.record.pendingMissingChapterIds, isEmpty);
      expect(alerts, hasLength(1));
      expect(alerts.single.chapterTitle, 'C13');

      // Explicit user confirmation of pending disappearance removes cleanly
      clock = clock.add(const Duration(minutes: 5));
      final withoutC09 = thirteen.where((c) => c.id != 'cid_9').toList();
      nextResult = MangaTocFetchResult(
        chapters: withoutC09,
        completeness: TocCompleteness.unknown,
      );
      final heldSingle = await svc.refreshBook(book.id);
      expect(heldSingle.succeeded, isFalse);
      expect(heldSingle.record.pendingMissingChapterIds, hasLength(1));

      final confirmed = await svc.confirmPendingRemovals(book.id);
      expect(confirmed, isNotNull);
      expect(confirmed!.chapters, hasLength(12));
      expect(confirmed.removedChapters, hasLength(1));
      expect(confirmed.removedChapters.single.sourceChapterId, 'cid_9');
      expect(confirmed.tocPendingVerification, isFalse);

      // Stale slow response discarded
      final slowGate = Completer<MangaTocFetchResult>();
      var callNum = 0;
      final svcStale = MangaFollowService(
        store: store,
        followStore: followStore,
        tocFetcher: (_, _) async => const [],
        detailedTocFetcher: (_, _) {
          callNum++;
          if (callNum == 1) return slowGate.future;
          return Future.value(
            MangaTocFetchResult(
              chapters: [
                ...withoutC09,
                MangaChapter(id: 'cid_14', title: 'C14', url: '$baseUrl/c14'),
              ],
              completeness: TocCompleteness.confirmedComplete,
            ),
          );
        },
        clock: () => clock.add(const Duration(minutes: 10)),
      );
      final slowFuture = svcStale.refreshBook(book.id);
      final fastRes = await svcStale.refreshBook(book.id);
      expect(fastRes.succeeded, isTrue);
      expect(fastRes.record.chapters, hasLength(13));
      slowGate.complete(
        MangaTocFetchResult(
          chapters: withoutC09,
          completeness: TocCompleteness.confirmedComplete,
        ),
      );
      final slowRes = await slowFuture;
      expect(slowRes.staleDiscarded, isTrue);
    });

    test('collectPaginatedToc distinguishes complete pagination vs last-page timeout, empty page, and duplicate pagination loop', () async {
      // Complete 2-page TOC
      final complete = await MangaFollowService.collectPaginatedToc(
        firstPageUrl: '$baseUrl/toc?page=1',
        fetchPage: (url, _) async {
          if (url.endsWith('page=1')) {
            return (
              chapters: [
                MangaChapter(id: '1', title: 'C1', url: '$baseUrl/c1'),
                MangaChapter(id: '2', title: 'C2', url: '$baseUrl/c2'),
              ],
              nextPageUrl: '$baseUrl/toc?page=2',
            );
          }
          return (
            chapters: [MangaChapter(id: '3', title: 'C3', url: '$baseUrl/c3')],
            nextPageUrl: null,
          );
        },
      );
      expect(complete.completeness, TocCompleteness.confirmedComplete);
      expect(complete.chapters, hasLength(3));

      // Last-page timeout -> partial
      final timedOut = await MangaFollowService.collectPaginatedToc(
        firstPageUrl: '$baseUrl/toc?page=1',
        fetchPage: (url, _) async {
          if (url.endsWith('page=1')) {
            return (
              chapters: [
                MangaChapter(id: '1', title: 'C1', url: '$baseUrl/c1'),
              ],
              nextPageUrl: '$baseUrl/toc?page=2',
            );
          }
          throw TimeoutException('page 2 timed out');
        },
      );
      expect(timedOut.completeness, TocCompleteness.partial);
      expect(timedOut.chapters, hasLength(1));

      // Empty page -> partial
      final emptyPage = await MangaFollowService.collectPaginatedToc(
        firstPageUrl: '$baseUrl/toc?page=1',
        fetchPage: (url, _) async {
          if (url.endsWith('page=1')) {
            return (
              chapters: [
                MangaChapter(id: '1', title: 'C1', url: '$baseUrl/c1'),
              ],
              nextPageUrl: '$baseUrl/toc?page=2',
            );
          }
          return (chapters: <MangaChapter>[], nextPageUrl: null);
        },
      );
      expect(emptyPage.completeness, TocCompleteness.partial);

      // Duplicate loop page -> partial
      final loopPage = await MangaFollowService.collectPaginatedToc(
        firstPageUrl: '$baseUrl/toc?page=1',
        fetchPage: (url, _) async => (
          chapters: [MangaChapter(id: '1', title: 'C1', url: '$baseUrl/c1')],
          nextPageUrl: '$baseUrl/toc?page=1',
        ),
      );
      expect(loopPage.completeness, TocCompleteness.partial);
    });
  });

  group('H11: Offline Subset Positioning & Missing-Chapter Prompt', () {
    testWidgets(
      'subset {C03, C09} with saved C05 prompts missing-offline without jumping or overwriting; explicit click navigates; C09 follows prepended chapter but preserves page 9 / fraction 0.42',
      (tester) async {
        final src = BookSource(
          id: 'src_h11',
          name: 'S11',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: baseUrl,
          searchUrlTemplate: '$baseUrl/s?q={{key}}',
        );
        final c03Url = '$baseUrl/c03';
        final c05Url = '$baseUrl/c05';
        final c09Url = '$baseUrl/c09';
        final c05Key = ReaderSession.key(c05Url);
        final c09Key = ReaderSession.key(c09Url);

        await tester.runAsync(() async {
          await store.saveBookSources([src]);
          await store.saveOfflineModeOnly(true);
          final mgr = OfflineDownloadManager(
            store: store,
            httpClient: http.Client(),
            sourceLookup: (_) => src,
            pageListResolver: (t, _) async => [
              for (var i = 0; i < 12; i++)
                MangaImage(url: '$baseUrl/ch1/p${i % 4}.png'),
            ],
          );
          for (final spec in [
            (id: 'c03', title: 'C03', url: c03Url, idx: 2),
            (id: 'c09', title: 'C09', url: c09Url, idx: 8),
          ]) {
            final t = await mgr.enqueueChapter(
              bookId: 'bk_h11',
              bookTitle: 'H11 Comic',
              sourceId: src.id,
              chapterId: spec.id,
              chapterTitle: spec.title,
              chapterUrl: spec.url,
              orderIndex: spec.idx,
              totalBookChapters: 12,
            );
            expect(
              (await mgr.runTask(t.taskKey)).status,
              OfflineTaskStatus.completed,
            );
          }
        });

        // Case A: Saved position targets missing C05 -> prompt, debounce leaves C05 intact!
        final bookC05 = BookItem(
          id: 'bk_h11',
          fileHash: 'rev_h11',
          title: 'H11 Comic',
          author: 'A',
          format: BookFormat.onlineManga,
          filePath: '',
          fileSize: 0,
          accentColorValue: 0xFF224466,
          addedAt: DateTime(2026, 12, 1),
          currentChapterIndex: 4,
          currentPage: 4,
          scrollFraction: 0.35,
          location: ReadingLocation(
            kind: LocationKind.comic,
            revision: 'rev_h11',
            page: 3,
            fraction: 0.35,
            chapterKey: c05Key,
          ),
          chapterTitle: 'C05',
          remoteBookUrl: '$baseUrl/work/h11',
          sourceId: src.id,
          sourceName: src.name,
        );
        await tester.runAsync(() => store.saveBooks([bookC05]));

        await tester.runAsync(
          () => tester.pumpWidget(
            ProviderScope(
              overrides: [libraryStoreProvider.overrideWithValue(store)],
              child: MaterialApp(home: OnlineMangaReaderScreen(book: bookC05)),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.textContaining('未离线下载').evaluate().isNotEmpty,
        );
        expect(find.textContaining('未离线下载'), findsOneWidget);
        expect(find.text('打开已下载：C03'), findsOneWidget);
        expect(find.text('打开已下载：C09'), findsOneWidget);

        // Wait past debounce window: saved C05 location MUST remain untouched!
        await tester.pump(const Duration(milliseconds: 2500));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        final persistedAfterPrompt = (await tester.runAsync(
          () => LibraryStore(directory: tempVault).loadBooks(),
        ))!.single;
        expect(persistedAfterPrompt.location?.chapterKey, c05Key);
        expect(persistedAfterPrompt.currentChapterIndex, 4);
        expect(persistedAfterPrompt.currentPage, 4);

        // User explicitly clicks C03 -> opens C03
        await tester.tap(find.text('打开已下载：C03'));
        await _pumpUntil(
          tester,
          () => find.textContaining('未离线下载').evaluate().isEmpty,
        );
        expect(find.textContaining('未离线下载'), findsNothing);

        // Unmount before Case B
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 50));

        // Case B: Saved position targets downloaded C09 (orderIndex=8, page=8 -> 1-based 9, fraction=0.42)
        final bookC09 = bookC05.copyWith(
          currentChapterIndex: 8,
          currentPage: 9,
          scrollFraction: 0.42,
          chapterTitle: 'C09',
          location: ReadingLocation(
            kind: LocationKind.comic,
            revision: 'rev_h11',
            page: 8,
            fraction: 0.42,
            chapterKey: c09Key,
          ),
        );
        await tester.runAsync(() async {
          await store.saveBooks([bookC09]);
          final followed = MangaFollowService(
            store: store,
            followStore: MangaFollowStore(store),
            tocFetcher: (_, _) async => [
              for (var i = 0; i <= 12; i++)
                MangaChapter(
                  id: 'c${i.toString().padLeft(2, '0')}',
                  title: 'C${i.toString().padLeft(2, '0')}',
                  url: '$baseUrl/c${i.toString().padLeft(2, '0')}',
                ),
            ],
          );
          await followed.followBook(bookC09);
          expect((await followed.refreshBook(bookC09.id)).succeeded, isTrue);
        });

        await tester.runAsync(
          () => tester.pumpWidget(
            ProviderScope(
              overrides: [libraryStoreProvider.overrideWithValue(store)],
              child: MaterialApp(home: OnlineMangaReaderScreen(book: bookC09)),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.textContaining('C09').evaluate().isNotEmpty,
        );
        expect(find.textContaining('未离线下载'), findsNothing);
        final cleanupWhileReading = await tester.runAsync(() async {
          final mgr = OfflineDownloadManager(
            store: store,
            pageListResolver: (_, _) async => [],
            sourceLookup: (_) => src,
          );
          return mgr.deleteOfflineChapterDetailed(bookC09.id, 'c09');
        });
        expect(cleanupWhileReading?.skippedInUsePaths, hasLength(12));
        expect(cleanupWhileReading?.deletedFiles, 0);
        // Wait past debounce & unmount to trigger flush
        await tester.pump(const Duration(milliseconds: 2500));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );

        final persistedC09 = (await tester.runAsync(
          () => LibraryStore(directory: tempVault).loadBooks(),
        ))!.single;
        expect(persistedC09.location?.chapterKey, c09Key);
        expect(persistedC09.currentChapterIndex, 9);
        expect(persistedC09.currentPage, 9);
        expect(persistedC09.location?.fraction, closeTo(0.42, 0.01));
      },
    );

    test('resolveOfflineChapterTarget handles duplicate-titled chapters, prepend, re-URL alias, keyless legacy fallback, and online reopen', () {
      final resolver = OfflineReaderResolver(store, sourceLookup: (_) => null);
      final extra1Url = '$baseUrl/extra1';
      final extra2Url = '$baseUrl/extra2';
      final mExtra2 = OfflineChapterManifest(
        bookId: 'bk_dup',
        chapterId: 'ch_extra2',
        chapterKey: ReaderSession.key(extra2Url),
        chapterTitle: '番外',
        chapterUrl: extra2Url,
        sourceId: 's1',
        contentVersion: 1,
        orderIndex: 5,
        totalBookChapters: 10,
        totalPages: 4,
        totalBytes: 1024,
        pages: const [],
        completedAt: DateTime(2026, 12, 1),
        accessPolicy: OfflineAccessPolicy.publicContent,
      );
      final follow = MangaChapterDiffEngine.applySnapshot(
        existing: MangaFollowRecord.initial(
          bookId: 'bk_dup',
          sourceId: 's1',
          bookTitle: 'Dup',
          remoteBookUrl: '$baseUrl/work/dup',
        ),
        incoming: [
          MangaChapter(title: '番外', url: extra1Url),
          MangaChapter(title: '番外', url: extra2Url),
        ],
      ).record;

      // Saved bookmark for Extra 1 (not downloaded) must NOT cross-match Extra 2 ("番外")!
      final resMissingExtra1 = resolver.resolveOfflineChapterTarget(
        [mExtra2],
        savedChapterKey: ReaderSession.key(extra1Url),
        fallbackIndex: 0,
        followRecord: follow,
      );
      expect(
        resMissingExtra1.kind,
        OfflineChapterResolutionKind.missingLocally,
      );

      // Saved bookmark for Extra 2 matches Extra 2 cleanly
      final resExtra2 = resolver.resolveOfflineChapterTarget(
        [mExtra2],
        savedChapterKey: ReaderSession.key(extra2Url),
        fallbackIndex: 1,
        followRecord: follow,
      );
      expect(resExtra2.kind, OfflineChapterResolutionKind.matched);
      expect(resExtra2.chapterIndex, 0);

      // Prepend + re-URL alias via followRecord still matches downloaded manifest
      final followReUrl = MangaChapterDiffEngine.applySnapshot(
        existing: follow,
        incoming: [
          MangaChapter(title: '第0话', url: '$baseUrl/c00'),
          MangaChapter(title: '番外', url: extra1Url),
          MangaChapter(
            id: follow.chapters[1].sourceChapterId,
            title: '番外',
            url: '$baseUrl/extra2_v2',
          ),
        ],
      ).record;
      final resAlias = resolver.resolveOfflineChapterTarget(
        [mExtra2],
        savedChapterKey: ReaderSession.key(extra2Url),
        fallbackIndex: 2,
        followRecord: followReUrl,
      );
      expect(resAlias.kind, OfflineChapterResolutionKind.matched);

      // Keyless legacy record safely falls back by orderIndex
      final resKeyless = resolver.resolveOfflineChapterTarget(
        [mExtra2],
        savedChapterKey: null,
        fallbackIndex: 5,
      );
      expect(resKeyless.kind, OfflineChapterResolutionKind.legacyFallback);
      expect(resKeyless.chapterIndex, 0);
    });
  });
}
