import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lumina_read/core/manga/manga_follow.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/manga.dart';
import 'package:lumina_read/core/offline/offline_download.dart';
import 'package:lumina_read/core/sources/manga_source_engine.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/sources/source_cookie_store.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/manga/manga_follow_provider.dart';
import 'package:lumina_read/features/manga/offline_download_provider.dart';
import 'package:lumina_read/features/reader/online_manga_reader_screen.dart';
import 'package:lumina_read/features/reader/reader_session.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// Minimal valid 1x1 PNG (67 bytes) with a unique trailing ancillary comment chunk
/// so every test image has a distinct SHA-256 and decodes as a real PNG.
Uint8List _makeValidPng(String tag) {
  // Real 1x1 RGBA PNG header+IHDR+IDAT+IEND base (67 bytes)
  final base = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
  );
  // Insert a valid tEXt chunk before IEND (last 12 bytes) so PNG stays 100% valid
  final textData = utf8.encode('Tag\x00$tag');
  final chunkType = utf8.encode('tEXt');
  final lengthBytes = ByteData(4)..setUint32(0, textData.length);
  final crcInput = Uint8List(chunkType.length + textData.length)
    ..setRange(0, 4, chunkType)
    ..setRange(4, 4 + textData.length, textData);
  final crc = _crc32(crcInput);
  final crcBytes = ByteData(4)..setUint32(0, crc);

  final out = BytesBuilder();
  out.add(base.sublist(0, base.length - 12));
  out.add(lengthBytes.buffer.asUint8List());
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
      if ((crc & 1) != 0) {
        crc = (crc >>> 1) ^ 0xEDB88320;
      } else {
        crc >>>= 1;
      }
    }
  }
  return crc ^ 0xFFFFFFFF;
}

class _FakeMangaSourceEngine extends MangaSourceEngine {
  _FakeMangaSourceEngine({
    required this.chaptersHandler,
    required this.pagesHandler,
  });

  List<MangaChapter> Function(BookSource source, String bookUrl)
  chaptersHandler;
  MangaPageBundle Function(BookSource source, String chapterUrl) pagesHandler;

  int chaptersCalls = 0;
  int pagesCalls = 0;
  final List<String> requestedChapterUrls = <String>[];

  @override
  Future<MangaBookInfo> bookInfo(
    BookSource source,
    String bookUrl, {
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    return MangaBookInfo(
      title: 'Test Manga',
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
    requestedChapterUrls.add(chapterUrl);
    return pagesHandler(source, chapterUrl);
  }

  @override
  Future<void> clearSession(String sourceId) async {}

  @override
  Future<void> cancelGroup(String groupId) async {}
}

class _RecordingReaderSession extends ReaderSession {
  _RecordingReaderSession(super.book, {super.target, super.library});
  final List<({int chapter, int page, double? fraction, double progress})>
  checkpoints = [];
  Future<void>? lastFuture;
  String? lastErr;
  bool completed = false;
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
      progress: progress,
    ));
    lastFuture = library?.updateBookProgress(
      bookId: book.id,
      location: location,
      progress: progress,
      currentPage: currentPage,
      currentChapterIndex: currentChapterIndex,
      chapterTitle: chapterTitle,
      scrollFraction: scrollFraction,
    ).then((_) {
      completed = true;
    }, onError: (Object e) {
      lastErr = e.toString();
    });
  }
}

List<MangaChapter> _buildChapters(
  int count, {
  String host = 'https://manga.h11.example',
  bool withIds = true,
}) => [
  for (var i = 1; i <= count; i++)
    MangaChapter(
      id: withIds ? 'src_c${i.toString().padLeft(2, '0')}' : null,
      title: '第 ${i.toString().padLeft(2, '0')} 话',
      url: '$host/book/1/ch/$i',
    ),
];

BookItem _makeOnlineBook({
  required String id,
  required String sourceId,
  required String url,
  String title = '测试在线漫画',
  int currentChapterIndex = 0,
  int currentPage = 1,
  ReadingLocation? location,
  Map<String, String> legacyChapterKeys = const {},
}) => BookItem(
  id: id,
  fileHash: 'hash_$id',
  title: title,
  author: '测试作者',
  format: BookFormat.onlineManga,
  filePath: '',
  fileSize: 0,
  accentColorValue: 0xFF274060,
  addedAt: DateTime(2026, 12, 27),
  sourceId: sourceId,
  sourceName: 'Test Source',
  remoteBookUrl: url,
  currentChapterIndex: currentChapterIndex,
  currentPage: currentPage,
  location: location,
  legacyChapterKeys: legacyChapterKeys,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // =========================================================================
  // H10: Incomplete / truncated non-empty TOC guard
  // =========================================================================
  group('H10: Truncated & partial non-empty TOC protection', () {
    test(
      'C01..C12 returning non-empty C01..C03 without exception holds snapshot, protects read states, and recovers cleanly',
      () async {
        SharedPreferences.setMockInitialValues({});
        final root = await Directory.systemTemp.createTemp('lumina_h10_');
        addTearDown(() => root.delete(recursive: true));
        final store = LibraryStore(directory: root);
        final followStore = MangaFollowStore(store);

        var now = DateTime(2026, 12, 27, 10, 0);
        final notifications = <FollowNotificationEvent>[];
        var nextFetch = MangaTocFetchResult(
          chapters: _buildChapters(12),
          completeness: TocCompleteness.unknown,
        );

        final svc = MangaFollowService(
          store: store,
          followStore: followStore,
          tocFetcher: (_, _) async => nextFetch.chapters,
          detailedTocFetcher: (_, _) async => nextFetch,
          clock: () => now,
          onNotificationsEmitted: notifications.addAll,
        );

        final book = _makeOnlineBook(
          id: 'book_h10',
          sourceId: 'src_h10',
          url: 'https://manga.h10.example/book/1',
        );
        await svc.followBook(book, notificationsEnabled: true);

        // Step 1: Baseline C01..C12
        final baseline = await svc.refreshBook(book.id);
        expect(baseline.succeeded, isTrue);
        expect(baseline.record.chapters.length, 12);
        final baselineSuccessAt = baseline.record.lastSuccessAt!;
        final c04Id = baseline.record.chapters[3].internalId;
        final c08Id = baseline.record.chapters[7].internalId;
        await svc.markChapterRead(book.id, c04Id);
        await svc.markChapterOpened(book.id, c08Id);

        // Step 2: Sudden unverified non-empty truncation (C01..C03, NO exception!)
        now = now.add(const Duration(minutes: 5));
        nextFetch = MangaTocFetchResult(
          chapters: _buildChapters(3),
          completeness: TocCompleteness.unknown,
        );
        final truncated = await svc.refreshBook(book.id);
        expect(truncated.succeeded, isFalse);
        expect(truncated.suspiciousTruncation, isTrue);
        expect(truncated.record.tocPendingVerification, isTrue);
        expect(truncated.record.chapters.length, 12);
        expect(truncated.record.removedChapters, isEmpty);
        expect(truncated.record.lastSuccessAt, baselineSuccessAt);
        expect(
          truncated.record.chapters
              .firstWhere((c) => c.internalId == c04Id)
              .readState,
          ChapterReadState.read,
        );
        expect(
          truncated.record.chapters
              .firstWhere((c) => c.internalId == c08Id)
              .readState,
          ChapterReadState.reading,
        );
        expect(notifications, isEmpty);

        // Step 3: Explicit partial pagination (C01..C10 with hasMorePages: true)
        now = now.add(const Duration(minutes: 5));
        nextFetch = MangaTocFetchResult(
          chapters: _buildChapters(10),
          completeness: TocCompleteness.partial,
          hasMorePages: true,
        );
        final partial = await svc.refreshBook(book.id);
        expect(partial.succeeded, isFalse);
        expect(partial.suspiciousTruncation, isTrue);
        expect(partial.record.chapters.length, 12);
        expect(partial.record.removedChapters, isEmpty);
        expect(partial.record.lastSuccessAt, baselineSuccessAt);

        // Step 4: Full TOC recovers with 1 genuinely new chapter C13
        now = now.add(const Duration(minutes: 5));
        nextFetch = MangaTocFetchResult(
          chapters: _buildChapters(13),
          completeness: TocCompleteness.unknown,
        );
        final recovered = await svc.refreshBook(book.id);
        expect(recovered.succeeded, isTrue);
        expect(recovered.suspiciousTruncation, isFalse);
        expect(recovered.record.tocPendingVerification, isFalse);
        expect(recovered.record.chapters.length, 13);
        expect(recovered.newChapterCount, 1);
        expect(recovered.record.lastSuccessAt, now);
        expect(notifications.length, 1);
        expect(notifications.single.chapterTitle, '第 13 话');
        expect(
          recovered.record.chapters
              .firstWhere((c) => c.internalId == c04Id)
              .readState,
          ChapterReadState.read,
        );

        // Step 5: Re-refresh same C01..C13 produces ZERO duplicate alerts
        now = now.add(const Duration(minutes: 5));
        final dup = await svc.refreshBook(book.id);
        expect(dup.succeeded, isTrue);
        expect(dup.newChapterCount, 0);
        expect(notifications.length, 1);

        // Step 6: Hold the unverified result until the deletion is confirmed.
        now = now.add(const Duration(minutes: 5));
        final withoutC09 = _buildChapters(13)
          ..removeWhere((c) => c.id == 'src_c09');
        nextFetch = MangaTocFetchResult(
          chapters: withoutC09,
          completeness: TocCompleteness.unknown,
        );
        final unverifiedSingle = await svc.refreshBook(book.id);
        expect(unverifiedSingle.succeeded, isFalse);
        expect(unverifiedSingle.record.chapters, hasLength(13));
        expect(unverifiedSingle.record.removedChapters, isEmpty);
        expect(unverifiedSingle.record.pendingMissingChapterIds, hasLength(1));

        now = now.add(const Duration(minutes: 5));
        nextFetch = MangaTocFetchResult(
          chapters: withoutC09,
          completeness: TocCompleteness.confirmedComplete,
        );
        final singleRemoved = await svc.refreshBook(book.id);
        expect(singleRemoved.succeeded, isTrue);
        expect(singleRemoved.record.chapters.length, 12);
        expect(singleRemoved.record.removedChapters.length, 1);
        expect(
          singleRemoved.record.removedChapters.single.sourceChapterId,
          'src_c09',
        );

        // Step 7: Confirmed complete mass removal IS honored when explicitly proven!
        now = now.add(const Duration(minutes: 5));
        nextFetch = MangaTocFetchResult(
          chapters: _buildChapters(3),
          completeness: TocCompleteness.confirmedComplete,
        );
        final confirmedMass = await svc.refreshBook(book.id);
        expect(confirmedMass.succeeded, isTrue);
        expect(confirmedMass.record.chapters.length, 3);
        expect(confirmedMass.record.removedChapters.length, 10);
      },
    );

    test(
      'H10: Stale slow response arriving after newer full refresh is discarded',
      () async {
        SharedPreferences.setMockInitialValues({});
        final root = await Directory.systemTemp.createTemp('lumina_h10_stale_');
        addTearDown(() => root.delete(recursive: true));
        final store = LibraryStore(directory: root);
        final followStore = MangaFollowStore(store);

        final slowCompleter = Completer<MangaTocFetchResult>();
        var callIndex = 0;
        final svc = MangaFollowService(
          store: store,
          followStore: followStore,
          tocFetcher: (_, _) async => const [],
          detailedTocFetcher: (_, _) {
            callIndex++;
            if (callIndex == 1) {
              return Future.value(
                MangaTocFetchResult(chapters: _buildChapters(12)),
              );
            }
            if (callIndex == 2) return slowCompleter.future;
            return Future.value(
              MangaTocFetchResult(chapters: _buildChapters(14)),
            );
          },
        );

        final book = _makeOnlineBook(
          id: 'book_stale',
          sourceId: 'src_stale',
          url: 'https://manga.h10.example/book/2',
        );
        await svc.followBook(book, notificationsEnabled: true);
        await svc.refreshBook(book.id);

        final slowFuture = svc.refreshBook(book.id);
        final fastResult = await svc.refreshBook(book.id);
        expect(fastResult.succeeded, isTrue);
        expect(fastResult.record.chapters.length, 14);

        slowCompleter.complete(
          MangaTocFetchResult(chapters: _buildChapters(3)),
        );
        final slowResult = await slowFuture;
        expect(slowResult.staleDiscarded, isTrue);
        expect(slowResult.succeeded, isFalse);

        final onDisk = (await followStore.load()).records[book.id]!;
        expect(onDisk.chapters.length, 14);
        expect(onDisk.tocPendingVerification, isFalse);
      },
    );
  });

  // =========================================================================
  // H11: Unified chapter identity across follow, reader, bookmarks & progress
  // =========================================================================
  group('H11: Unified chapter identity across reader, bookmarks & follow', () {
    Future<void> runReaderLandingScenario({
      required WidgetTester tester,
      required List<MangaChapter> liveChapters,
      required MangaFollowRecord followRecord,
      required BookItem book,
      BookmarkEntry? bookmark,
      required int expectedChapterIndex,
      required String expectedChapterUrl,
      required int expectedPhysicalPage,
      required double expectedFraction,
      bool expectLegacyKeySynced = false,
      String? expectedLegacyOldKey,
    }) async {
      SharedPreferences.setMockInitialValues({});
      final root = await tester.runAsync(
        () => Directory.systemTemp.createTemp('lumina_h11_ui_'),
      );
      addTearDown(() async {
        try {
          await root!.delete(recursive: true);
        } catch (_) {}
      });
      final store = LibraryStore(directory: root!);
      final source = BookSource(
        id: book.sourceId!,
        name: 'H11 Source',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: 'https://manga.h11.example',
        searchUrlTemplate: 'https://manga.h11.example/s?q={query}',
      );
      await tester.runAsync(() async {
        await store.saveBookSources([source]);
        await store.saveBooks([book]);
        await MangaFollowStore(store).save(
          MangaFollowSnapshot(records: {book.id: followRecord}),
        );
      });

      final fakeEngine = _FakeMangaSourceEngine(
        chaptersHandler: (_, _) => liveChapters,
        pagesHandler: (_, chUrl) => MangaPageBundle(
          chapterTitle: 'Chapter',
          images: [
            for (var i = 0; i < 12; i++)
              MangaImage(url: 'offline:///nonexistent/$i.png'),
          ],
        ),
      );

      final container = ProviderContainer(
        overrides: [
          libraryStoreProvider.overrideWithValue(store),
          mangaSourceEngineProvider.overrideWithValue(fakeEngine),
        ],
      );
      addTearDown(container.dispose);

      await tester.runAsync(() async {
        await container.read(bookSourcesProvider.notifier).ready;
        await container.read(libraryProvider.notifier).ready;
        await container.read(mangaFollowProvider.notifier).ready;
        await container.read(offlineDownloadProvider.notifier).ready;
      });

      final liveBook = container
          .read(libraryProvider)
          .books
          .firstWhere((b) => b.id == book.id);
      final session = _RecordingReaderSession(
        liveBook,
        target: bookmark,
        library: container.read(libraryProvider.notifier),
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: OnlineMangaReaderScreen(book: liveBook, session: session),
          ),
        ),
      );
      var cpIter = -1;
      for (var i = 0; i < 80 && !session.completed; i++) {
        if (cpIter < 0 && session.checkpoints.isNotEmpty) cpIter = i;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }

      expect(fakeEngine.requestedChapterUrls, [expectedChapterUrl]);
      // Reader saved checkpoint back to libraryProvider with preserved page & fraction!
      final afterBook = container
          .read(libraryProvider)
          .books
          .firstWhere((b) => b.id == book.id);
      expect(
        afterBook.currentChapterIndex,
        expectedChapterIndex,
        reason:
            'cpIter=$cpIter, lastFutureNull=${session.lastFuture == null}, completed=${session.completed}, lastErr=${session.lastErr}, legacyKeys=${afterBook.legacyChapterKeys}, checkpoints=${session.checkpoints}, progress=${afterBook.progress}, notice=${container.read(storageNoticeProvider)}, hasUnsaved=${container.read(libraryProvider).hasUnsavedChanges}, err=${container.read(libraryProvider).lastSaveError}',
      );
      expect(afterBook.currentPage, expectedPhysicalPage + 1);
      expect(afterBook.location?.page, expectedPhysicalPage);
      expect(afterBook.location?.fraction, closeTo(expectedFraction, 0.001));
      if (expectLegacyKeySynced && expectedLegacyOldKey != null) {
        final expectedNewKey = ChapterIdentityResolver.chapterKeyFor(
          liveChapters[expectedChapterIndex],
        );
        expect(afterBook.legacyChapterKeys[expectedLegacyOldKey], expectedNewKey);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
    }

    testWidgets(
      'H11: C09 (page 9 / physical 8 / fraction 0.42) survives prepend, reverse, and rename+re-URL from BOTH continue-reading and bookmark',
      (tester) async {
        final origChapters = _buildChapters(12);
        final c09Orig = origChapters[8];
        final c09OrigKey = ChapterIdentityResolver.chapterKeyFor(c09Orig);

        // Seed baseline follow record with C01..C12
        final initFollow = MangaChapterDiffEngine.applySnapshot(
          existing: MangaFollowRecord.initial(
            bookId: 'b_h11',
            sourceId: 'src_h11',
            bookTitle: 'H11 漫画',
            remoteBookUrl: 'https://manga.h11.example/book/1',
          ),
          incoming: origChapters,
        ).record;

        final savedLoc = ReadingLocation(
          kind: LocationKind.comic,
          revision: 'hash_b_h11',
          page: 8, // physical image index 8 -> display page 9
          fraction: 0.42,
          chapterKey: c09OrigKey,
        );
        final book = _makeOnlineBook(
          id: 'b_h11',
          sourceId: 'src_h11',
          url: 'https://manga.h11.example/book/1',
          currentChapterIndex: 8,
          currentPage: 9,
          location: savedLoc,
        );
        final bookmark = BookmarkEntry(
          id: 'bm_c09',
          label: c09Orig.title,
          excerpt: '第 9 页书签',
          chapterIndex: 8,
          pageIndex: 8,
          scrollFraction: 0.42,
          location: savedLoc,
          createdAt: DateTime(2026, 12, 27),
        );

        // Scenario 1: Prepend 2 chapters -> C09 shifts 8 -> 10 (continue reading)
        final prepended = [
          const MangaChapter(
            id: 'src_p0',
            title: '序章 0',
            url: 'https://manga.h11.example/book/1/ch/p0',
          ),
          const MangaChapter(
            id: 'src_p1',
            title: '序章 1',
            url: 'https://manga.h11.example/book/1/ch/p1',
          ),
          ...origChapters,
        ];
        await runReaderLandingScenario(
          tester: tester,
          liveChapters: prepended,
          followRecord: initFollow,
          book: book,
          expectedChapterIndex: 10,
          expectedChapterUrl: c09Orig.url,
          expectedPhysicalPage: 8,
          expectedFraction: 0.42,
        );

        // Scenario 2: Reverse order -> C09 moves to index 3 (bookmark entry)
        final reversed = origChapters.reversed.toList();
        await runReaderLandingScenario(
          tester: tester,
          liveChapters: reversed,
          followRecord: initFollow,
          book: book,
          bookmark: bookmark,
          expectedChapterIndex: 3,
          expectedChapterUrl: c09Orig.url,
          expectedPhysicalPage: 8,
          expectedFraction: 0.42,
        );

        // Scenario 3: Rename + re-URL C09 (same sourceChapterId) + prepend 1 chapter!
        // Previously reset targetPage to 0 because BOTH index and key changed!
        final renamedC09 = const MangaChapter(
          id: 'src_c09',
          title: '第 09 话（精修重制版）',
          url: 'https://manga.h11.example/book/1/v2/chapter-09-remastered',
        );
        final renamedPrepended = [
          const MangaChapter(
            id: 'src_intro',
            title: '新序章',
            url: 'https://manga.h11.example/book/1/v2/intro',
          ),
          ...origChapters.sublist(0, 8),
          renamedC09,
          ...origChapters.sublist(9),
        ];
        final updatedFollow = MangaChapterDiffEngine.applySnapshot(
          existing: initFollow,
          incoming: renamedPrepended,
        ).record;

        // Continue reading entry
        await runReaderLandingScenario(
          tester: tester,
          liveChapters: renamedPrepended,
          followRecord: updatedFollow,
          book: book,
          expectedChapterIndex: 9,
          expectedChapterUrl: renamedC09.url,
          expectedPhysicalPage: 8,
          expectedFraction: 0.42,
          expectLegacyKeySynced: true,
          expectedLegacyOldKey: c09OrigKey,
        );

        // Bookmark entry on the same rename+re-URL+prepend TOC
        await runReaderLandingScenario(
          tester: tester,
          liveChapters: renamedPrepended,
          followRecord: updatedFollow,
          book: book,
          bookmark: bookmark,
          expectedChapterIndex: 9,
          expectedChapterUrl: renamedC09.url,
          expectedPhysicalPage: 8,
          expectedFraction: 0.42,
        );
      },
    );

    testWidgets(
      'H11: Removed C09 and ambiguous duplicate-title chapters NEVER jump to C10 or overwrite saved location; cancel preserves old location',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final root = await tester.runAsync(
          () => Directory.systemTemp.createTemp('lumina_h11_guard_'),
        );
        addTearDown(() async {
          try {
            await root!.delete(recursive: true);
          } catch (_) {}
        });
        final store = LibraryStore(directory: root!);

        final origChapters = _buildChapters(12);
        final c09Orig = origChapters[8];
        final c09OrigKey = ChapterIdentityResolver.chapterKeyFor(c09Orig);
        final savedLoc = ReadingLocation(
          kind: LocationKind.comic,
          revision: 'hash_b_rem',
          page: 8,
          fraction: 0.42,
          chapterKey: c09OrigKey,
        );
        final book = _makeOnlineBook(
          id: 'b_rem',
          sourceId: 'src_rem',
          url: 'https://manga.h11.example/book/rem',
          currentChapterIndex: 8,
          currentPage: 9,
          location: savedLoc,
        );
        final source = BookSource(
          id: 'src_rem',
          name: 'Rem Source',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: 'https://manga.h11.example',
          searchUrlTemplate: 'https://manga.h11.example/s?q={query}',
        );
        await tester.runAsync(() async {
          await store.saveBookSources([source]);
          await store.saveBooks([book]);
        });

        // Follow record knows C09 was removed
        final initFollow = MangaChapterDiffEngine.applySnapshot(
          existing: MangaFollowRecord.initial(
            bookId: book.id,
            sourceId: source.id,
            bookTitle: book.title,
            remoteBookUrl: book.remoteBookUrl!,
          ),
          incoming: origChapters,
        ).record;
        final withoutC09 = [...origChapters]
          ..removeWhere((c) => c.id == 'src_c09');
        final removedFollow = MangaChapterDiffEngine.applySnapshot(
          existing: initFollow,
          incoming: withoutC09,
          completeness: TocCompleteness.confirmedComplete,
        ).record;
        await tester.runAsync(
          () => MangaFollowStore(store).save(
            MangaFollowSnapshot(records: {book.id: removedFollow}),
          ),
        );

        final fakeEngine = _FakeMangaSourceEngine(
          chaptersHandler: (_, _) => withoutC09,
          pagesHandler: (_, _) =>
              const MangaPageBundle(chapterTitle: 'Empty', images: []),
        );
        final container = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            mangaSourceEngineProvider.overrideWithValue(fakeEngine),
          ],
        );
        addTearDown(container.dispose);

        await tester.runAsync(() async {
          await container.read(bookSourcesProvider.notifier).ready;
          await container.read(libraryProvider.notifier).ready;
          await container.read(mangaFollowProvider.notifier).ready;
        });

        var popped = false;
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async {
                    final liveBook = container
                        .read(libraryProvider)
                        .books
                        .firstWhere((b) => b.id == book.id);
                    await Navigator.of(ctx).push(
                      MaterialPageRoute(
                        builder: (_) => OnlineMangaReaderScreen(book: liveBook),
                      ),
                    );
                    popped = true;
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pump();
        for (var i = 0; i < 30 && fakeEngine.chaptersCalls == 0; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // MUST NOT fetch C10 pages and MUST display explicit removed notice!
        expect(fakeEngine.pagesCalls, 0);
        expect(find.text('原阅读章节已被书源移除'), findsOneWidget);
        expect(find.text('取消并返回'), findsOneWidget);

        // User cancels -> pops back and saved location is 100% untouched!
        await tester.tap(find.text('取消并返回'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(popped, isTrue);

        final afterBook = container
            .read(libraryProvider)
            .books
            .firstWhere((b) => b.id == book.id);
        expect(afterBook.currentChapterIndex, 8);
        expect(afterBook.currentPage, 9);
        expect(afterBook.location?.chapterKey, c09OrigKey);
        expect(afterBook.location?.page, 8);
        expect(afterBook.location?.fraction, closeTo(0.42, 0.001));

        // Ambiguous duplicate-title test via ChapterIdentityResolver
        final dupOrig = const [
          MangaChapter(title: '番外', url: 'https://manga.h11.example/ex/1'),
          MangaChapter(title: '番外', url: 'https://manga.h11.example/ex/2'),
        ];
        final dupFollowInit = MangaChapterDiffEngine.applySnapshot(
          existing: MangaFollowRecord.initial(
            bookId: 'b_dup',
            sourceId: source.id,
            bookTitle: 'Dup',
            remoteBookUrl: 'https://manga.h11.example/dup',
          ),
          incoming: dupOrig,
        ).record;
        final dupNew = const [
          MangaChapter(title: '番外', url: 'https://manga.h11.example/new/a'),
          MangaChapter(title: '番外', url: 'https://manga.h11.example/new/b'),
        ];
        final dupAmbigFollow = MangaChapterDiffEngine.applySnapshot(
          existing: dupFollowInit,
          incoming: dupNew,
        ).record;
        expect(dupAmbigFollow.ambiguousMatches.length, 2);

        final ambigRes = ChapterIdentityResolver.resolve(
          liveChapters: dupNew,
          followRecord: dupAmbigFollow,
          savedChapterKey: ChapterIdentityResolver.chapterKeyFor(dupOrig[0]),
          fallbackIndex: 0,
        );
        expect(ambigRes.kind, ReaderChapterResolutionKind.ambiguous);
        expect(ambigRes.chapterIndex, isNull);
        expect(ambigRes.ambiguousMatch?.candidates.length, 2);
      },
    );
  });

  // =========================================================================
  // H04: Stable chapter ID & content-versioned offline downloads
  // =========================================================================
  group('H04: Stable chapter ID & content-versioned offline downloads', () {
    test(
      'No-ID prepend B at index 0 downloads B (not A); moving A to index 1 does NOT re-download A; failed v2 preserves readable v1',
      () async {
        final prevOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevOverrides);
        SharedPreferences.setMockInitialValues({});
        final root = await Directory.systemTemp.createTemp('lumina_h04_');
        addTearDown(() => root.delete(recursive: true));
        final store = LibraryStore(directory: root);

        final pngA0 = _makeValidPng('CHAPTER_A_PAGE_0_V1');
        final pngA1 = _makeValidPng('CHAPTER_A_PAGE_1_V1');
        final pngB0 = _makeValidPng('CHAPTER_B_PAGE_0_V1');
        final pngB1 = _makeValidPng('CHAPTER_B_PAGE_1_V1');
        final pngA0V2 = _makeValidPng('CHAPTER_A_PAGE_0_V2');
        final pngA1V2 = _makeValidPng('CHAPTER_A_PAGE_1_V2');

        final hits = <String, int>{};
        var failA1V2 = true;

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          final path = req.uri.path;
          hits[path] = (hits[path] ?? 0) + 1;
          Uint8List? body;
          if (path == '/img/a0.png') body = pngA0;
          if (path == '/img/a1.png') body = pngA1;
          if (path == '/img/b0.png') body = pngB0;
          if (path == '/img/b1.png') body = pngB1;
          if (path == '/img/a0_v2.png') body = pngA0V2;
          if (path == '/img/a1_v2.png') {
            if (failA1V2) {
              req.response.statusCode = 500;
              await req.response.close();
              return;
            }
            body = pngA1V2;
          }
          if (body == null) {
            req.response.statusCode = 404;
            await req.response.close();
            return;
          }
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType('image', 'png');
          req.response.contentLength = body.length;
          req.response.add(body);
          await req.response.close();
        });

        final baseUrl = 'http://127.0.0.1:${server.port}';
        final source = BookSource(
          id: 'src_h04',
          name: 'H04 Public Source',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: baseUrl,
          searchUrlTemplate: '$baseUrl/s?q={query}',
        );
        await store.saveBookSources([source]);

        final book = _makeOnlineBook(
          id: 'book_h04',
          sourceId: source.id,
          url: '$baseUrl/book/h04',
        );
        await store.saveBooks([book]);

        // Chapters WITHOUT sourceChapterId (like MangaWebEngine.kt!)
        final chapterA = MangaChapter(
          title: '第 1 话 A',
          url: '$baseUrl/ch/a?token=SIG_1',
        );
        final chapterB = MangaChapter(
          title: '新番外 B',
          url: '$baseUrl/ch/b',
        );

        var serveV2ForA = false;
        final fakeEngine = _FakeMangaSourceEngine(
          chaptersHandler: (_, _) => [chapterB, chapterA],
          pagesHandler: (_, chUrl) {
            if (chUrl.contains('/ch/b')) {
              return MangaPageBundle(
                chapterTitle: 'B',
                images: [
                  MangaImage(url: '$baseUrl/img/b0.png'),
                  MangaImage(url: '$baseUrl/img/b1.png'),
                ],
              );
            }
            if (serveV2ForA) {
              return MangaPageBundle(
                chapterTitle: 'A v2',
                images: [
                  MangaImage(url: '$baseUrl/img/a0_v2.png'),
                  MangaImage(url: '$baseUrl/img/a1_v2.png'),
                ],
              );
            }
            return MangaPageBundle(
              chapterTitle: 'A v1',
              images: [
                MangaImage(url: '$baseUrl/img/a0.png'),
                MangaImage(url: '$baseUrl/img/a1.png'),
              ],
            );
          },
        );

        final container = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            mangaSourceEngineProvider.overrideWithValue(fakeEngine),
          ],
        );
        addTearDown(container.dispose);
        await container.read(bookSourcesProvider.notifier).ready;
        await container.read(offlineDownloadProvider.notifier).ready;

        final dl = container.read(offlineDownloadProvider.notifier);
        final resolver = container.read(offlineReaderResolverProvider);

        // 1. Download A at index 0
        final taskA = await dl.downloadChapter(
          book: book,
          chapter: chapterA,
          orderIndex: 0,
        );
        expect(taskA.status, OfflineTaskStatus.completed);
        expect(taskA.chapterId, isNot('ch_0'));
        expect(hits['/img/a0.png'], 1);
        expect(hits['/img/a1.png'], 1);

        // 2. Prepend B at index 0 (no ID!) -> MUST NOT reuse A!
        final taskB = await dl.downloadChapter(
          book: book,
          chapter: chapterB,
          orderIndex: 0,
        );
        expect(taskB.status, OfflineTaskStatus.completed);
        expect(taskB.chapterId, isNot(taskA.chapterId));
        expect(hits['/img/b0.png'], 1);
        expect(hits['/img/b1.png'], 1);

        final manifestsAfterB = await resolver.loadOfflineChapters(book.id);
        expect(manifestsAfterB.length, 2);
        final mA = manifestsAfterB.firstWhere(
          (m) => m.chapterId == taskA.chapterId,
        );
        final mB = manifestsAfterB.firstWhere(
          (m) => m.chapterId == taskB.chapterId,
        );
        expect(mA.pages[0].sha256Hex, sha256.convert(pngA0).toString());
        expect(mB.pages[0].sha256Hex, sha256.convert(pngB0).toString());
        expect(mA.pages[0].sha256Hex, isNot(mB.pages[0].sha256Hex));

        // 3. Move A from index 0 -> index 1 with rotated signed token -> ZERO re-download!
        final chapterAMoved = MangaChapter(
          title: '第 1 话 A',
          url: '$baseUrl/ch/a?token=SIG_ROTATED_2',
        );
        final taskAMoved = await dl.downloadChapter(
          book: book,
          chapter: chapterAMoved,
          orderIndex: 1,
        );
        expect(taskAMoved.chapterId, taskA.chapterId);
        expect(taskAMoved.status, OfflineTaskStatus.completed);
        expect(hits['/img/a0.png'], 1, reason: 'Moved chapter A must NOT re-download!');
        expect(hits['/img/a1.png'], 1);

        // Order index updated cleanly on manifest
        final mAMoved = (await resolver.loadOfflineChapters(book.id))
            .firstWhere((m) => m.chapterId == taskA.chapterId);
        expect(mAMoved.orderIndex, 1);

        // 4. Content refresh v2 fails on page 1 -> old v1 manifest MUST stay 100% readable!
        serveV2ForA = true;
        failA1V2 = true;
        final failedV2 = await dl.downloadChapter(
          book: book,
          chapter: chapterAMoved,
          orderIndex: 1,
          forceContentRefresh: true,
        );
        expect(failedV2.contentVersion, 2);
        expect(failedV2.status, OfflineTaskStatus.failed);

        final mStillV1 = (await resolver.loadOfflineChapters(book.id))
            .firstWhere((m) => m.chapterId == taskA.chapterId);
        expect(mStillV1.contentVersion, 1);
        final readV1Page0 = await resolver.readOfflinePage(mStillV1, 0);
        expect(readV1Page0.isReadable, isTrue);
        expect(sha256.convert(readV1Page0.bytes!).toString(), sha256.convert(pngA0).toString());

        // 5. Retry v2 succeeding -> atomically switches to v2 with v2 digests!
        failA1V2 = false;
        final okV2 = await dl.downloadChapter(
          book: book,
          chapter: chapterAMoved,
          orderIndex: 1,
          contentVersion: 2,
        );
        expect(okV2.status, OfflineTaskStatus.completed);
        final mNowV2 = (await resolver.loadOfflineChapters(book.id))
            .firstWhere((m) => m.chapterId == taskA.chapterId);
        expect(mNowV2.contentVersion, 2);
        final readV2Page0 = await resolver.readOfflinePage(mNowV2, 0);
        expect(readV2Page0.isReadable, isTrue);
        expect(
          sha256.convert(readV2Page0.bytes!).toString(),
          sha256.convert(pngA0V2).toString(),
        );
      },
    );
  });

  // =========================================================================
  // H06: Authorization scope & account isolation for offline content
  // =========================================================================
  group('H06: Offline authorization policy, account isolation & safe rebind', () {
    test(
      'Public vs account-scoped vs unknown policies; logout, account switch, disable, cross-domain rebind never leak or auto-delete',
      () async {
        final prevOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevOverrides);
        SharedPreferences.setMockInitialValues({});
        final root = await Directory.systemTemp.createTemp('lumina_h06_');
        addTearDown(() => root.delete(recursive: true));
        final store = LibraryStore(directory: root);
        final cookieStore = SourceCookieStore();

        final pngPublic = _makeValidPng('PUBLIC_PAGE');
        final pngVipA = _makeValidPng('VIP_ACCOUNT_A_PAGE');

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          final body = req.uri.path.contains('vip') ? pngVipA : pngPublic;
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType('image', 'png');
          req.response.contentLength = body.length;
          req.response.add(body);
          await req.response.close();
        });

        final originA = 'http://127.0.0.1:${server.port}';
        final publicSrc = BookSource(
          id: 'src_public',
          name: 'Public Manga',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: originA,
          searchUrlTemplate: '$originA/s?q={query}',
        );
        var vipSrc = BookSource(
          id: 'src_vip',
          name: 'VIP Manga',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: originA,
          searchUrlTemplate: '$originA/s?q={query}',
          authUsername: 'alice_secret_user',
          authPassword: 'alice_secret_password',
          cookieHeader: 'session=ALICE_CANARY_COOKIE',
          ruleJson: '{"loginUrl":"$originA/login"}',
        );

        final sourceRegistry = <String, BookSource>{
          publicSrc.id: publicSrc,
          vipSrc.id: vipSrc,
        };

        var pageResolverCalls = 0;
        final mgr = OfflineDownloadManager(
          store: store,
          cookieStore: cookieStore,
          sourceLookup: (id) => sourceRegistry[id],
          httpClient: http.Client(),
          pageListResolver: (task, _) async {
            pageResolverCalls++;
            return [
              MangaImage(
                url: task.sourceId == 'src_vip'
                    ? '$originA/vip/p0.png'
                    : '$originA/pub/p0.png',
              ),
            ];
          },
        );
        final resolver = OfflineReaderResolver(
          store,
          sourceLookup: (id) => sourceRegistry[id],
          cookieStore: cookieStore,
        );

        // 1. Unknown/missing source -> download DENIED (waitingAuth, 0 network calls)
        final unknownTask = await mgr.enqueueChapter(
          bookId: 'b_unk',
          bookTitle: 'Unknown',
          sourceId: 'src_missing',
          chapterId: 'ch_u1',
          chapterTitle: 'U1',
          chapterUrl: '$originA/u/1',
        );
        expect(unknownTask.status, OfflineTaskStatus.waitingAuth);
        final ranUnknown = await mgr.runTask(unknownTask.taskKey);
        expect(ranUnknown.status, OfflineTaskStatus.waitingAuth);
        expect(pageResolverCalls, 0);

        // 2. Public content downloads and stays readable even when source is disabled/offline!
        final pubTask = await mgr.enqueueChapter(
          bookId: 'b_pub',
          bookTitle: 'Public Book',
          sourceId: publicSrc.id,
          chapterId: 'ch_pub1',
          chapterTitle: 'Pub 1',
          chapterUrl: '$originA/pub/1',
        );
        final pubDone = await mgr.runTask(pubTask.taskKey);
        expect(pubDone.status, OfflineTaskStatus.completed);
        expect(pubDone.accessPolicy, OfflineAccessPolicy.publicContent);

        sourceRegistry[publicSrc.id] = publicSrc.copyWith(enabled: false);
        final pubManifest = (await resolver.loadOfflineChapters('b_pub')).single;
        expect(resolver.checkReadAccess(pubManifest).isAllowed, isTrue);

        // 3. Account A downloads restricted VIP chapter
        final vipTaskA = await mgr.enqueueChapter(
          bookId: 'b_vip',
          bookTitle: 'VIP Book',
          sourceId: vipSrc.id,
          chapterId: 'ch_vip1',
          chapterTitle: 'VIP 1',
          chapterUrl: '$originA/vip/1',
        );
        final vipDoneA = await mgr.runTask(vipTaskA.taskKey);
        expect(vipDoneA.status, OfflineTaskStatus.completed);
        expect(vipDoneA.accessPolicy, OfflineAccessPolicy.accountScoped);
        expect(vipDoneA.authScopeKey, startsWith('scope_'));

        // Verify ZERO plaintext credentials/username/cookie persisted on disk!
        final vaultDir = await store.vaultDirectory();
        final manifestRaw = await File(
          p.join(vaultDir.path, 'offline_manifests.json'),
        ).readAsString();
        final queueRaw = await File(
          p.join(vaultDir.path, 'offline_queue.json'),
        ).readAsString();
        for (final secret in [
          'alice_secret_user',
          'alice_secret_password',
          'ALICE_CANARY_COOKIE',
        ]) {
          expect(manifestRaw.contains(secret), isFalse);
          expect(queueRaw.contains(secret), isFalse);
        }

        final vipManifest = (await resolver.loadOfflineChapters('b_vip')).single;
        final vipFilePath = p.join(
          vaultDir.path,
          vipManifest.pages.single.relativePath,
        );
        expect(await File(vipFilePath).exists(), isTrue);

        // Account A active -> allowed!
        expect(resolver.checkReadAccess(vipManifest).isAllowed, isTrue);

        // 4. Account A logs out / credentials expired -> DENIED, file NOT deleted!
        sourceRegistry[vipSrc.id] = vipSrc.copyWith(
          authUsername: '',
          authPassword: '',
          cookieHeader: '',
        );
        final loggedOut = resolver.checkReadAccess(vipManifest);
        expect(loggedOut.isAllowed, isFalse);
        expect(loggedOut.status, OfflineAuthDecisionStatus.deniedAuthRequired);
        expect(await File(vipFilePath).exists(), isTrue);

        // 5. Switch to Account B -> DENIED (account mismatch), file NOT deleted!
        sourceRegistry[vipSrc.id] = vipSrc.copyWith(
          authUsername: 'bob_other_user',
          authPassword: 'bob_password',
          cookieHeader: 'session=BOB_COOKIE',
        );
        final switched = resolver.checkReadAccess(vipManifest);
        expect(switched.isAllowed, isFalse);
        expect(
          switched.status,
          OfflineAuthDecisionStatus.deniedAccountMismatch,
        );
        expect(await File(vipFilePath).exists(), isTrue);

        // Also test Account A in-flight task cannot be resumed by Account B!
        sourceRegistry[vipSrc.id] = vipSrc; // restore Alice to enqueue
        final vipTaskA2 = await mgr.enqueueChapter(
          bookId: 'b_vip',
          bookTitle: 'VIP Book',
          sourceId: vipSrc.id,
          chapterId: 'ch_vip2',
          chapterTitle: 'VIP 2',
          chapterUrl: '$originA/vip/2',
        );
        expect(vipTaskA2.status, OfflineTaskStatus.queued);
        // Switch to Bob BEFORE running Alice's queued task
        sourceRegistry[vipSrc.id] = vipSrc.copyWith(
          authUsername: 'bob_other_user',
          authPassword: 'bob_password',
          cookieHeader: 'session=BOB_COOKIE',
        );
        final callsBeforeBob = pageResolverCalls;
        final bobAttempt = await mgr.runTask(vipTaskA2.taskKey);
        expect(bobAttempt.status, OfflineTaskStatus.waitingAuth);
        expect(bobAttempt.authFrozen, isTrue);
        expect(pageResolverCalls, callsBeforeBob);

        // 6. Disable source -> DENIED (source disabled), file NOT deleted!
        sourceRegistry[vipSrc.id] = vipSrc.copyWith(enabled: false);
        final disabled = resolver.checkReadAccess(vipManifest);
        expect(disabled.isAllowed, isFalse);
        expect(disabled.status, OfflineAuthDecisionStatus.deniedSourceDisabled);
        expect(await File(vipFilePath).exists(), isTrue);

        // 7. Re-enable & re-login Account A -> readable again!
        sourceRegistry[vipSrc.id] = vipSrc;
        expect(resolver.checkReadAccess(vipManifest).isAllowed, isTrue);

        // 8. Cross-domain rebind (src_vip -> src_new_domain with Account B or different host)
        // MUST NOT silently reassign Account A's VIP manifest to new source and MUST NOT delete!
        final crossDomainTarget = BookSource(
          id: 'src_new_domain',
          name: 'New Domain',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: 'https://other-host.example',
          searchUrlTemplate: 'https://other-host.example/s?q={query}',
          authUsername: 'bob_other_user',
          cookieHeader: 'session=BOB_NEW',
        );
        sourceRegistry[crossDomainTarget.id] = crossDomainTarget;

        await mgr.migrateSourceReferences(vipSrc.id, crossDomainTarget);
        final afterRebindVip = (await resolver.loadOfflineChapters(
          'b_vip',
        )).single;
        expect(
          afterRebindVip.sourceId,
          vipSrc.id,
          reason: 'Restricted manifest MUST NOT be silently reassigned to new source/account',
        );
        expect(afterRebindVip.authFrozen, isTrue);
        expect(await File(vipFilePath).exists(), isTrue);
        expect(
          resolver
              .checkReadAccess(afterRebindVip, source: crossDomainTarget)
              .isAllowed,
          isFalse,
        );
        expect(
          resolver
              .checkReadAccess(afterRebindVip, source: crossDomainTarget)
              .status,
          OfflineAuthDecisionStatus.deniedCrossDomainRebind,
        );

        // Public manifest on cross-domain rebind DOES migrate cleanly and stays readable!
        await mgr.migrateSourceReferences(publicSrc.id, crossDomainTarget);
        final afterRebindPub = (await resolver.loadOfflineChapters(
          'b_pub',
        )).single;
        expect(afterRebindPub.sourceId, crossDomainTarget.id);
        expect(afterRebindPub.authFrozen, isFalse);
        expect(
          resolver
              .checkReadAccess(afterRebindPub, source: crossDomainTarget)
              .isAllowed,
          isTrue,
        );
      },
    );
  });
}
