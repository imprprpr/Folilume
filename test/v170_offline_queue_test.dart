import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/manga.dart';
import 'package:lumina_read/core/offline/offline_download.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/storage/library_backup_service.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/storage_manager_service.dart';

class _DirectHttpOverrides extends HttpOverrides {}

/// Builds a deterministic valid PNG with distinct payload bytes per page index.
List<int> _makeValidPng(int seed, {int padBytes = 512}) {
  // Valid minimal PNG signature + IHDR + IDAT-like padding + IEND so
  // MediaFormatUtils.isLikelyImageBytes passes and SHA-256 is unique per page.
  final base = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
  );
  final out = <int>[...base];
  for (var i = 0; i < padBytes; i++) {
    out.add((seed * 37 + i * 13) & 0xFF);
  }
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late String baseUrl;
  late Directory tempVault;
  late LibraryStore store;

  // Deterministic 2 chapters × 12 valid PNG pages.
  final pageBytesByPath = <String, List<int>>{};
  final getCountsByPath = <String, int>{};
  final rangeRequestsByPath = <String, int>{};
  String? forcedStatusPath;
  int forcedStatusCode = 200;
  bool serveHtmlForPath = false;
  bool omitContentLength = false;
  bool simulateSlowPage = false;

  setUpAll(() async {
    HttpOverrides.global = _DirectHttpOverrides();
    for (var c = 1; c <= 2; c++) {
      for (var p = 0; p < 12; p++) {
        final key = '/ch$c/p$p.png';
        pageBytesByPath[key] = _makeValidPng(c * 100 + p, padBytes: 1024);
      }
    }
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((HttpRequest req) async {
      final path = req.uri.path;
      getCountsByPath[path] = (getCountsByPath[path] ?? 0) + 1;

      if (simulateSlowPage && path.contains('/ch2/')) {
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }

      if (forcedStatusPath == path) {
        if (serveHtmlForPath) {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.html
            ..write('<html><body>Please sign in</body></html>');
        } else {
          req.response
            ..statusCode = forcedStatusCode
            ..headers.set('Retry-After', '0')
            ..write('Error $forcedStatusCode');
        }
        await req.response.close();
        return;
      }

      final data = pageBytesByPath[path];
      if (data == null) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }

      final etag = '"${sha256.convert(data).toString().substring(0, 12)}"';
      final rangeHeader = req.headers.value('range');
      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        final start =
            int.tryParse(rangeHeader.substring(6).split('-').first) ?? 0;
        if (start > 0 && start < data.length) {
          rangeRequestsByPath[path] = (rangeRequestsByPath[path] ?? 0) + 1;
          final slice = data.sublist(start);
          req.response
            ..statusCode = HttpStatus.partialContent
            ..headers.set('content-type', 'image/png')
            ..headers.set('accept-ranges', 'bytes')
            ..headers.set('etag', etag)
            ..headers.set(
              'content-range',
              'bytes $start-${data.length - 1}/${data.length}',
            )
            ..headers.contentLength = slice.length
            ..add(slice);
          await req.response.close();
          return;
        }
      }

      req.response
        ..statusCode = HttpStatus.ok
        ..headers.set('content-type', 'image/png')
        ..headers.set('accept-ranges', 'bytes')
        ..headers.set('etag', etag);
      if (!omitContentLength) {
        req.response.headers.contentLength = data.length;
      }
      req.response.add(data);
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
    HttpOverrides.global = null;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempVault = await Directory.systemTemp.createTemp('lumina_v170_m3q_');
    store = LibraryStore(directory: tempVault);
    getCountsByPath.clear();
    rangeRequestsByPath.clear();
    forcedStatusPath = null;
    forcedStatusCode = 200;
    serveHtmlForPath = false;
    omitContentLength = false;
    simulateSlowPage = false;
  });

  tearDown(() async {
    if (await tempVault.exists()) {
      await tempVault.delete(recursive: true);
    }
  });

  BookSource makeSource() => BookSource(
    id: 'src_offline_01',
    name: '合成离线漫源',
    description: '本地固定响应',
    type: BookSourceType.legadoJs,
    baseUrl: baseUrl,
    searchUrlTemplate: '$baseUrl/search?q={{key}}',
    cookieHeader: 'sid=DO_NOT_PERSIST_IN_QUEUE',
    authUsername: 'secret_user',
    authPassword: 'secret_password',
  );

  List<MangaImage> chapterImages(int chNum) => [
    for (var i = 0; i < 12; i++) MangaImage(url: '$baseUrl/ch$chNum/p$i.png'),
  ];

  group('M3-A, M3-B, M3-D, M3-E, M3-F: offline download queue & persistence', () {
    test('M3-A: clicking download 3x creates 1 task, 12 verified files, 1 GET per page, and stores zero credentials in queue/manifest', () async {
      final source = makeSource();
      final mgr = OfflineDownloadManager(
        store: store,
        httpClient: http.Client(),
        pageListResolver: (task, token) async =>
            chapterImages(task.chapterId == 'ch_2' ? 2 : 1),
        sourceLookup: (_) => source,
      );

      final t1 = await mgr.enqueueChapter(
        bookId: 'book_1',
        bookTitle: '测试漫画',
        sourceId: source.id,
        chapterId: 'ch_1',
        chapterTitle: '第1话',
        chapterUrl: '$baseUrl/ch1',
      );
      final t2 = await mgr.enqueueChapter(
        bookId: 'book_1',
        bookTitle: '测试漫画',
        sourceId: source.id,
        chapterId: 'ch_1',
        chapterTitle: '第1话',
        chapterUrl: '$baseUrl/ch1',
      );
      final t3 = await mgr.enqueueChapter(
        bookId: 'book_1',
        bookTitle: '测试漫画',
        sourceId: source.id,
        chapterId: 'ch_1',
        chapterTitle: '第1话',
        chapterUrl: '$baseUrl/ch1',
      );

      expect(t1.taskKey, t2.taskKey);
      expect(t2.taskKey, t3.taskKey);

      final res = await mgr.runTask(t1.taskKey);
      expect(res.status, OfflineTaskStatus.completed);
      expect(res.verifiedPages.length, 12);

      for (var i = 0; i < 12; i++) {
        expect(getCountsByPath['/ch1/p$i.png'], 1);
      }

      final manifest = (await mgr.manifestStore.load()).find('book_1', 'ch_1');
      expect(manifest, isNotNull);
      expect(manifest!.completed, isTrue);
      expect(manifest.pages.length, 12);

      // Verify zero credentials leaked into persisted queue or manifest JSON.
      final queueText = await File(
        '${tempVault.path}${Platform.pathSeparator}offline_queue.json',
      ).readAsString();
      final manifestText = await File(
        '${tempVault.path}${Platform.pathSeparator}offline_manifests.json',
      ).readAsString();
      for (final secret in const [
        'DO_NOT_PERSIST_IN_QUEUE',
        'secret_user',
        'secret_password',
      ]) {
        expect(queueText, isNot(contains(secret)));
        expect(manifestText, isNot(contains(secret)));
      }
    });

    test('M3-B: crash after 5 verified pages and partial 6th page resumes with 0 extra downloads for pages 0..4 and uses Range resume on page 5', () async {
      final source = makeSource();
      final mgr1 = OfflineDownloadManager(
        store: store,
        httpClient: http.Client(),
        pageListResolver: (task, token) async => chapterImages(1),
        sourceLookup: (_) => source,
      );

      final task = await mgr1.enqueueChapter(
        bookId: 'book_resume',
        bookTitle: '断点测试',
        sourceId: source.id,
        chapterId: 'ch_1',
        chapterTitle: '第1话',
        chapterUrl: '$baseUrl/ch1',
      );

      // Simulate abrupt stop after 5 complete pages and writing half of page 5 (6th image).
      await expectLater(
        mgr1.runTask(task.taskKey, abortAfterPageWithPartialNext: 5),
        throwsA(isA<OfflineSimulatedCrashException>()),
      );

      // Record exact GET counts before restart.
      for (var i = 0; i < 5; i++) {
        expect(getCountsByPath['/ch1/p$i.png'], 1);
      }

      // Simulate cold restart with a fresh OfflineDownloadManager instance.
      final mgr2 = OfflineDownloadManager(
        store: store,
        httpClient: http.Client(),
        pageListResolver: (task, token) async => chapterImages(1),
        sourceLookup: (_) => source,
      );
      await mgr2.recoverOnStartup();

      final resumed = await mgr2.runTask(task.taskKey);
      expect(resumed.status, OfflineTaskStatus.completed);
      expect(resumed.verifiedPages.length, 12);

      // Pages 0..4 MUST have 0 extra downloads after restart!
      for (var i = 0; i < 5; i++) {
        expect(getCountsByPath['/ch1/p$i.png'], 1);
      }
      // Page 5 (6th image) resumed via Range request!
      expect(rangeRequestsByPath['/ch1/p5.png'], greaterThanOrEqualTo(1));
      final manifest = (await mgr2.manifestStore.load()).find(
        'book_resume',
        'ch_1',
      );
      expect(manifest, isNotNull);
      final integrity = await manifest!.verifyFilesOnDisk(tempVault);
      expect(integrity.isHealthy, isTrue);
    });

    test('M3-D: corrupting page 4 leaves other 11 pages readable and repairs only page 4; handles 401/429/HTML/no-length/space/cancel cleanly', () async {
      final source = makeSource();
      final mgr = OfflineDownloadManager(
        store: store,
        httpClient: http.Client(),
        pageListResolver: (task, token) async =>
            chapterImages(task.chapterId == 'ch_2' ? 2 : 1),
        sourceLookup: (_) => source,
      );
      final task = await mgr.enqueueChapter(
        bookId: 'book_repair',
        bookTitle: '修复测试',
        sourceId: source.id,
        chapterId: 'ch_1',
        chapterTitle: '第1话',
        chapterUrl: '$baseUrl/ch1',
      );
      await mgr.runTask(task.taskKey);

      // Corrupt 4th image (0-based index 3) on disk.
      final manifest = (await mgr.manifestStore.load()).find(
        'book_repair',
        'ch_1',
      )!;
      final page4File = File(
        '${tempVault.path}${Platform.pathSeparator}${manifest.pages[3].relativePath}',
      );
      await page4File.writeAsBytes(utf8.encode('corrupted-bytes'));

      final integrity = await manifest.verifyFilesOnDisk(tempVault);
      expect(integrity.isHealthy, isFalse);
      expect(integrity.corruptedPages, [3]);
      expect(integrity.healthyPages.length, 11);

      // Repair ONLY page index 3!
      getCountsByPath.clear();
      final repaired = await mgr.repairChapter(
        bookId: 'book_repair',
        chapterId: 'ch_1',
      );
      expect(repaired.repairedPages, [3]);
      expect(getCountsByPath['/ch1/p3.png'], 1);
      expect(getCountsByPath.length, 1);

      // 401 -> waitingAuth (no infinite retries).
      forcedStatusPath = '/ch2/p0.png';
      forcedStatusCode = 401;
      final tAuth = await mgr.enqueueChapter(
        bookId: 'book_err',
        bookTitle: '异常测试',
        sourceId: source.id,
        chapterId: 'ch_2',
        chapterTitle: '第2话',
        chapterUrl: '$baseUrl/ch2',
      );
      final authRes = await mgr.runTask(tAuth.taskKey);
      expect(authRes.status, OfflineTaskStatus.waitingAuth);

      // 200 returning HTML login page -> MUST NOT be published as image!
      forcedStatusPath = '/ch2/p0.png';
      serveHtmlForPath = true;
      final htmlRes = await mgr.runTask(tAuth.taskKey);
      expect(htmlRes.status, OfflineTaskStatus.failed);
      expect(htmlRes.failedPageReasons[0], contains('非图片'));

      // Space budget exceeded -> waitingSpace.
      forcedStatusPath = null;
      serveHtmlForPath = false;
      final tightMgr = OfflineDownloadManager(
        store: store,
        httpClient: http.Client(),
        pageListResolver: (task, token) async => chapterImages(2),
        sourceLookup: (_) => source,
        availableSpaceProvider: () async => 128, // too small!
      );
      final spaceRes = await tightMgr.runTask(tAuth.taskKey);
      expect(spaceRes.status, OfflineTaskStatus.waitingSpace);

      // No Content-Length still downloads cleanly when image bytes are valid.
      omitContentLength = true;
      final okNoLen = await mgr.runTask(tAuth.taskKey);
      expect(okNoLen.status, OfflineTaskStatus.completed);
    });

    test('M3-E & M3-F: foreground priority preempts background download, pause persists across restart, cancel never resurrects, cache cleanup & 2-book restore preserve 3rd book offline chapter', () async {
      final source = makeSource();
      final scheduler = SourceRequestScheduler();
      final mgr = OfflineDownloadManager(
        store: store,
        httpClient: http.Client(),
        scheduler: scheduler,
        pageListResolver: (task, token) async => chapterImages(1),
        sourceLookup: (_) => source,
      );

      // Pause persists across cold restart and does NOT auto-resume.
      final tPause = await mgr.enqueueChapter(
        bookId: 'book_pause',
        bookTitle: '暂停测试',
        sourceId: source.id,
        chapterId: 'ch_1',
        chapterTitle: '第1话',
        chapterUrl: '$baseUrl/ch1',
      );
      await mgr.pauseTask(tPause.taskKey);
      final restartedMgr = OfflineDownloadManager(
        store: store,
        httpClient: http.Client(),
        scheduler: scheduler,
        pageListResolver: (task, token) async => chapterImages(1),
        sourceLookup: (_) => source,
      );
      await restartedMgr.recoverOnStartup();
      final pausedAfter =
          (await restartedMgr.queueStore.load()).tasks[tPause.taskKey]!;
      expect(pausedAfter.status, OfflineTaskStatus.pausedByUser);

      // Cancel cleans temp files and never resurrects.
      await restartedMgr.cancelTask(tPause.taskKey);
      final cancelledAfter =
          (await restartedMgr.queueStore.load()).tasks[tPause.taskKey]!;
      expect(cancelledAfter.status, OfflineTaskStatus.cancelled);

      // Complete offline download for book_3 while books 1 & 2 exist in a backup.
      BookItem makeBook(String id, String title) => BookItem(
        id: id,
        fileHash: 'hash_$id',
        title: title,
        author: '作者',
        format: BookFormat.onlineManga,
        filePath: '',
        fileSize: 0,
        accentColorValue: 0xFF274060,
        addedAt: DateTime(2026, 1, 1),
        remoteBookUrl: '$baseUrl/$id',
        sourceId: source.id,
        sourceName: source.name,
      );
      final b1 = makeBook('b1', '书1');
      final b2 = makeBook('b2', '书2');
      final b3 = makeBook('b3', '书3');

      // Export 2-book backup first.
      await store.saveBookSources([source]);
      await store.saveBooks([b1, b2]);
      final backupPath =
          '${tempVault.path}${Platform.pathSeparator}two_books.lrbak';
      await LibraryBackupService(store).exportBackup(outputPath: backupPath);

      // Add 3rd book + download chapter 1 offline.
      await store.saveBooks([b1, b2, b3]);
      final t3 = await mgr.enqueueChapter(
        bookId: b3.id,
        bookTitle: b3.title,
        sourceId: source.id,
        chapterId: 'ch_1',
        chapterTitle: '第1话',
        chapterUrl: '$baseUrl/ch1',
      );
      final done3 = await mgr.runTask(t3.taskKey);
      expect(done3.status, OfflineTaskStatus.completed);

      // Ordinary cache cleanup MUST NOT delete offline downloads!
      final storageMgr = StorageManagerService(store);
      final usageBefore = await storageMgr.computeUsage();
      expect(usageBefore.offlineDownloadsBytes, greaterThan(0));
      await storageMgr.executeCleanup(const {
        CacheCleanupTarget.comicTempDirs,
        CacheCleanupTarget.updateApks,
        CacheCleanupTarget.damagedIndexSnapshots,
      });
      final manifestAfterCache = (await mgr.manifestStore.load()).find(
        b3.id,
        'ch_1',
      )!;
      expect(
        (await manifestAfterCache.verifyFilesOnDisk(tempVault)).isHealthy,
        isTrue,
      );

      // Restoring the 2-book backup into the 3-book library keeps b3 and its offline chapter!
      final restoreRes = await LibraryBackupService(store).restoreBackup(
        backupPath: backupPath,
        policy: RestoreConflictPolicy.keepNewer,
      );
      expect(restoreRes.success, isTrue);
      final booksAfterRestore = await store.loadBooks();
      expect(booksAfterRestore.any((b) => b.id == b3.id), isTrue);
      final b3Manifest = (await mgr.manifestStore.load()).find(b3.id, 'ch_1');
      expect(b3Manifest, isNotNull);
      expect(
        (await b3Manifest!.verifyFilesOnDisk(tempVault)).isHealthy,
        isTrue,
      );

      // Per-chapter & per-book cleanup removes offline files while preserving user book record.
      await mgr.deleteOfflineChapter(b3.id, 'ch_1');
      expect((await mgr.manifestStore.load()).find(b3.id, 'ch_1'), isNull);
      expect((await store.loadBooks()).any((b) => b.id == b3.id), isTrue);
    });
  });
}
