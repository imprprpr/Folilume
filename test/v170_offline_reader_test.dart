import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/manga.dart';
import 'package:lumina_read/core/offline/offline_download.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/storage_manager_service.dart';
import 'package:lumina_read/features/reader/reader_session.dart';

class _DirectHttpOverrides extends HttpOverrides {}

List<int> _makePng(int seed) {
  final base = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
  );
  return [...base, ...List<int>.generate(256, (i) => (seed + i * 7) & 0xFF)];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late String baseUrl;
  late Directory tempVault;
  late LibraryStore store;
  var externalRequestCount = 0;

  setUpAll(() async {
    HttpOverrides.global = _DirectHttpOverrides();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((HttpRequest req) async {
      externalRequestCount++;
      final segs = req.uri.pathSegments;
      final seed = segs.join('/').hashCode.abs() % 200;
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.set('content-type', 'image/png')
        ..add(_makePng(seed));
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
    HttpOverrides.global = null;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempVault = await Directory.systemTemp.createTemp('lumina_v170_m3r_');
    store = LibraryStore(directory: tempVault);
    externalRequestCount = 0;
  });

  tearDown(() async {
    if (await tempVault.exists()) {
      await tempVault.delete(recursive: true);
    }
  });

  test('M3-C: cold-starting in airplane mode opens downloaded chapters with 0 external requests, preserves bookmark/location & survives ordinary cache cleanup', () async {
    final source = BookSource(
      id: 'src_airplane',
      name: '飞行模式测试源',
      description: '',
      type: BookSourceType.legadoJs,
      baseUrl: baseUrl,
      searchUrlTemplate: '$baseUrl/s?q={{key}}',
    );
    final ch1Url = '$baseUrl/work/1/ch1';
    final ch2Url = '$baseUrl/work/1/ch2';
    final book = BookItem(
      id: 'manga_airplane',
      fileHash: 'rev_airplane',
      title: '断网可读漫画',
      author: '林屿',
      format: BookFormat.onlineManga,
      filePath: '',
      fileSize: 0,
      accentColorValue: 0xFF274060,
      addedAt: DateTime(2026, 2, 1),
      currentChapterIndex: 1,
      currentPage: 5,
      scrollFraction: 0.35,
      location: ReadingLocation(
        kind: LocationKind.comic,
        revision: 'rev_airplane',
        chapterKey: ReaderSession.key(ch2Url),
        page: 4,
        fraction: 0.35,
      ),
      remoteBookUrl: '$baseUrl/work/1',
      sourceId: source.id,
      sourceName: source.name,
      bookmarks: [
        BookmarkEntry(
          id: 'bm_off',
          chapterIndex: 1,
          pageIndex: 4,
          scrollFraction: 0.35,
          location: ReadingLocation(
            kind: LocationKind.comic,
            revision: 'rev_airplane',
            chapterKey: ReaderSession.key(ch2Url),
            page: 4,
            fraction: 0.35,
          ),
          label: '第2话 · 第5页',
          excerpt: '离线书签定位',
          createdAt: DateTime(2026, 2, 2),
        ),
      ],
    );

    await store.saveBookSources([source]);
    await store.saveBooks([book]);

    // Download 2 chapters × 12 pages while online.
    final mgr = OfflineDownloadManager(
      store: store,
      httpClient: http.Client(),
      sourceLookup: (_) => source,
      pageListResolver: (task, token) async => [
        for (var i = 0; i < 12; i++)
          MangaImage(url: '$baseUrl/${task.chapterId}/p$i.png'),
      ],
    );
    for (final entry in [
      ('ch1', '第1话', ch1Url, 0),
      ('ch2', '第2话', ch2Url, 1),
    ]) {
      final t = await mgr.enqueueChapter(
        bookId: book.id,
        bookTitle: book.title,
        sourceId: source.id,
        chapterId: entry.$1,
        chapterTitle: entry.$2,
        chapterUrl: entry.$3,
        orderIndex: entry.$4,
      );
      final res = await mgr.runTask(t.taskKey);
      expect(res.status, OfflineTaskStatus.completed);
    }

    // Now enter STRICT AIRPLANE MODE: zero external requests allowed!
    externalRequestCount = 0;

    // Fresh cold-started store & resolver reading solely from disk.
    final coldStore = LibraryStore(directory: tempVault);
    final resolver = OfflineReaderResolver(coldStore);

    final loadedBook = (await coldStore.loadBooks()).single;
    final chapters = await resolver.loadOfflineChapters(loadedBook.id);
    expect(chapters.length, 2);
    expect(chapters[0].chapterTitle, '第1话');
    expect(chapters[1].chapterTitle, '第2话');

    // Bookmark resolves directly to chapter 2, physical page index 4, fraction 0.35.
    final session = ReaderSession(
      loadedBook,
      target: loadedBook.bookmarks.single,
    );
    final chapterIdx = resolver.resolveOfflineChapterIndex(
      chapters,
      savedChapterKey: session.location?.chapterKey,
      fallbackIndex: session.chapter,
    );
    expect(chapterIdx, 1);
    expect(session.page, 4);
    expect(session.location!.fraction, closeTo(0.35, 0.001));

    // Read pages across both chapters offline.
    for (final ch in chapters) {
      for (var p = 0; p < 12; p++) {
        final pageRes = await resolver.readOfflinePage(ch, p);
        expect(pageRes.isReadable, isTrue);
        expect(pageRes.bytes, isNotEmpty);
      }
    }

    // Clear ordinary rebuildable cache and verify offline chapters still open with 0 network calls!
    await StorageManagerService(coldStore).executeCleanup(const {
      CacheCleanupTarget.comicTempDirs,
      CacheCleanupTarget.updateApks,
      CacheCleanupTarget.damagedIndexSnapshots,
    });
    final afterCachePage = await resolver.readOfflinePage(chapters[1], 4);
    expect(afterCachePage.isReadable, isTrue);

    // Strict M3-C invariant: ZERO network requests during entire offline cold start & reading!
    expect(externalRequestCount, 0);
  });
}
