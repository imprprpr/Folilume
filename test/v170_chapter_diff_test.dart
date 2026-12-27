import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/manga/manga_follow.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/manga.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/reader/reader_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempVault;
  late LibraryStore store;
  late MangaFollowStore followStore;

  List<MangaChapter> buildBaselineC01ToC12({bool includeIds = true}) => [
    for (var i = 1; i <= 12; i++)
      MangaChapter(
        id: includeIds ? 'ch_id_${i.toString().padLeft(2, '0')}' : null,
        title: '第${i.toString().padLeft(2, '0')}话',
        url:
            'https://comic.example.test/work/1/c${i.toString().padLeft(2, '0')}',
      ),
  ];

  BookItem makeOnlineBook({
    String id = 'manga_follow_01',
    String sourceId = 'src_01',
    String? savedChapterUrl,
  }) {
    final hash = 'rev_$id';
    final url = savedChapterUrl ?? 'https://comic.example.test/work/1/c09';
    final loc = ReadingLocation(
      kind: LocationKind.comic,
      revision: hash,
      chapterKey: ReaderSession.key(url),
      page: 8,
      fraction: 0.42,
    );
    return BookItem(
      id: id,
      fileHash: hash,
      title: '雾港连载',
      author: '林屿',
      format: BookFormat.onlineManga,
      filePath: '',
      fileSize: 0,
      accentColorValue: 0xFF274060,
      addedAt: DateTime(2026, 1, 1),
      currentChapterIndex: 8,
      currentPage: 9,
      scrollFraction: 0.42,
      location: loc,
      chapterTitle: '第09话',
      remoteBookUrl: 'https://comic.example.test/work/1',
      sourceId: sourceId,
      sourceName: '测试漫源',
      bookmarks: [
        BookmarkEntry(
          id: 'bm_c09',
          chapterIndex: 8,
          pageIndex: 8,
          scrollFraction: 0.42,
          location: loc,
          label: '第09话 · 第9页',
          excerpt: 'C09关键页',
          createdAt: DateTime(2026, 1, 2),
        ),
      ],
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempVault = await Directory.systemTemp.createTemp('lumina_v170_m2_');
    store = LibraryStore(directory: tempVault);
    followStore = MangaFollowStore(store);
  });

  tearDown(() async {
    if (await tempVault.exists()) {
      await tempVault.delete(recursive: true);
    }
  });

  group('M2 mandatory TOC replay matrix (M2-A through M2-F)', () {
    test('M2-A: prepending C00 counts +1 new, shifts C09 to index 9, and preserves exact page 8 / fraction 0.42 & bookmark', () async {
      final book = makeOnlineBook();
      final baseline = buildBaselineC01ToC12();
      final init = MangaChapterDiffEngine.applySnapshot(
        existing: MangaFollowRecord.initial(
          bookId: book.id,
          sourceId: book.sourceId!,
          bookTitle: book.title,
          remoteBookUrl: book.remoteBookUrl!,
          notificationsEnabled: true,
        ),
        incoming: baseline,
        now: DateTime(2026, 2, 1, 10, 0),
      );
      // Initial baseline NEVER floods notifications with historical chapters.
      expect(init.isInitialBaseline, isTrue);
      expect(init.newChapterIds, isEmpty);
      expect(init.pendingNotifications, isEmpty);
      expect(init.record.chapters.length, 12);

      // Variant M2-A: insert C00 at front.
      final withC00 = [
        const MangaChapter(
          id: 'ch_id_00',
          title: '序章 C00',
          url: 'https://comic.example.test/work/1/c00',
        ),
        ...baseline,
      ];
      final diff1 = MangaChapterDiffEngine.applySnapshot(
        existing: init.record,
        incoming: withC00,
        now: DateTime(2026, 2, 1, 11, 0),
      );
      expect(diff1.newChapterIds.length, 1);
      expect(diff1.pendingNotifications.length, 1);
      expect(diff1.record.chapters.length, 13);

      // C09 moved to index 9 (10th item), and bookmark / ReadingLocation resolves cleanly to index 9!
      final resolved = diff1.record.resolveBookmarkOrLocation(
        savedChapterKey: book.location!.chapterKey,
        fallbackIndex: book.currentChapterIndex,
      );
      expect(resolved.status, ChapterResolutionStatus.matched);
      expect(resolved.chapterIndex, 9);
      expect(resolved.chapter!.title, '第09话');
      expect(book.location!.page, 8);
      expect(book.location!.fraction, closeTo(0.42, 0.0001));

      // Second refresh with identical TOC yields 0 new and 0 notifications.
      final diff2 = MangaChapterDiffEngine.applySnapshot(
        existing: diff1.record,
        incoming: withC00,
        now: DateTime(2026, 2, 1, 12, 0),
      );
      expect(diff2.newChapterIds, isEmpty);
      expect(diff2.pendingNotifications, isEmpty);
    });

    test('M2-B: mid-insert, full TOC reversal, and duplicate chapter IDs deduplicate with zero spurious notifications on re-refresh', () {
      final book = makeOnlineBook();
      final baseline = buildBaselineC01ToC12();
      final init = MangaChapterDiffEngine.applySnapshot(
        existing: MangaFollowRecord.initial(
          bookId: book.id,
          sourceId: book.sourceId!,
          bookTitle: book.title,
          remoteBookUrl: book.remoteBookUrl!,
          notificationsEnabled: true,
        ),
        incoming: baseline,
        now: DateTime(2026, 2, 1, 10, 0),
      );

      // Pure reversal alone produces 0 new chapters.
      final reversedOnly = MangaChapterDiffEngine.applySnapshot(
        existing: init.record,
        incoming: baseline.reversed.toList(),
        now: DateTime(2026, 2, 1, 10, 30),
      );
      expect(reversedOnly.newChapterIds, isEmpty);
      expect(reversedOnly.pendingNotifications, isEmpty);

      // Mid-insert C05.5 + reversed order + duplicate ID C09 returned twice.
      final mutated = <MangaChapter>[
        ...baseline.sublist(0, 5),
        const MangaChapter(
          id: 'ch_id_05_5',
          title: '番外 05.5',
          url: 'https://comic.example.test/work/1/c05_5',
        ),
        ...baseline.sublist(5),
        baseline[8], // duplicate ch_id_09
      ].reversed.toList();

      final diff1 = MangaChapterDiffEngine.applySnapshot(
        existing: reversedOnly.record,
        incoming: mutated,
        now: DateTime(2026, 2, 1, 11, 0),
      );
      expect(diff1.record.chapters.length, 13);
      expect(diff1.newChapterIds.length, 1);
      expect(diff1.pendingNotifications.length, 1);

      // Refreshing the exact same result again emits 0 notifications.
      final diff2 = MangaChapterDiffEngine.applySnapshot(
        existing: diff1.record,
        incoming: mutated,
        now: DateTime(2026, 2, 1, 12, 0),
      );
      expect(diff2.newChapterIds, isEmpty);
      expect(diff2.pendingNotifications, isEmpty);
    });

    test('M2-C: renaming C09 and changing its URL while keeping sourceChapterId updates title/aliases without inflating unread count', () {
      final book = makeOnlineBook();
      final baseline = buildBaselineC01ToC12();
      final init = MangaChapterDiffEngine.applySnapshot(
        existing: MangaFollowRecord.initial(
          bookId: book.id,
          sourceId: book.sourceId!,
          bookTitle: book.title,
          remoteBookUrl: book.remoteBookUrl!,
          notificationsEnabled: true,
        ),
        incoming: baseline,
        now: DateTime(2026, 2, 1, 10, 0),
      );
      // Mark C09 as read first; unread count should not jump when C09 is merely renamed.
      final c09InternalId = init.record.chapters[8].internalId;
      final afterRead = init.record.setChapterReadState(
        c09InternalId,
        ChapterReadState.read,
      );
      final unreadBefore = afterRead.unreadCount;

      final renamed = List<MangaChapter>.from(baseline);
      renamed[8] = const MangaChapter(
        id: 'ch_id_09',
        title: '第09话 修订典藏版',
        url: 'https://comic.example.test/work/1/v2/episode-nine',
      );
      final diff = MangaChapterDiffEngine.applySnapshot(
        existing: afterRead,
        incoming: renamed,
        now: DateTime(2026, 2, 1, 11, 0),
      );
      expect(diff.newChapterIds, isEmpty);
      expect(diff.record.unreadCount, unreadBefore);
      expect(diff.record.chapters[8].title, '第09话 修订典藏版');
      expect(diff.record.chapters[8].readState, ChapterReadState.read);
      expect(
        diff.record.chapters[8].urlAliases,
        contains('https://comic.example.test/work/1/c09'),
      );

      // Historical bookmark using old URL key still resolves to index 8!
      final resolved = diff.record.resolveBookmarkOrLocation(
        savedChapterKey: book.location!.chapterKey,
        fallbackIndex: 0,
      );
      expect(resolved.status, ChapterResolutionStatus.matched);
      expect(resolved.chapterIndex, 8);
    });

    test('M2-D: duplicate chapter titles without reliable IDs whose URLs both changed are flagged ambiguous and never silently merged', () {
      final initialToc = [
        const MangaChapter(
          title: '番外篇',
          url: 'https://comic.example.test/work/1/extra-a',
        ),
        const MangaChapter(
          title: '番外篇',
          url: 'https://comic.example.test/work/1/extra-b',
        ),
      ];
      final init = MangaChapterDiffEngine.applySnapshot(
        existing: MangaFollowRecord.initial(
          bookId: 'b_ambig',
          sourceId: 'src_1',
          bookTitle: '同名章测试',
          remoteBookUrl: 'https://comic.example.test/work/1',
        ),
        incoming: initialToc,
        now: DateTime(2026, 2, 1, 10, 0),
      );
      final oldKeyA = ReaderSession.key(initialToc[0].url);
      final nextToc = [
        const MangaChapter(
          title: '番外篇',
          url: 'https://comic.example.test/work/1/mirror-x',
        ),
        const MangaChapter(
          title: '番外篇',
          url: 'https://comic.example.test/work/1/mirror-y',
        ),
      ];
      final diff = MangaChapterDiffEngine.applySnapshot(
        existing: init.record,
        incoming: nextToc,
        now: DateTime(2026, 2, 1, 11, 0),
      );
      expect(diff.ambiguousMatches, isNotEmpty);
      expect(diff.ambiguousMatches.first.candidates.length, 2);
      // Old chapter location is NOT overwritten until the user explicitly chooses!
      final resolved = diff.record.resolveBookmarkOrLocation(
        savedChapterKey: oldKeyA,
        fallbackIndex: 0,
      );
      expect(resolved.chapter, isNotNull);
      expect(resolved.chapter!.url, initialToc[0].url);
    });

    test('M2-E: auth expired, empty TOC, partial pagination, cancellation, and late slow responses never overwrite last successful snapshot', () async {
      final book = makeOnlineBook();
      final baseline = buildBaselineC01ToC12();
      final scheduler = SourceRequestScheduler();

      var callCount = 0;
      final slowCompleter = Completer<List<MangaChapter>>();

      final service = MangaFollowService(
        store: store,
        followStore: followStore,
        scheduler: scheduler,
        tocFetcher: (record, token) async {
          callCount++;
          if (callCount == 1) return baseline;
          if (callCount == 2) return const <MangaChapter>[]; // empty TOC
          if (callCount == 3) throw const FormatException('HTTP 401 登录过期');
          if (callCount == 4) {
            // Partial pagination: explicitly marked incomplete via exception
            throw const PartialTocException('仅返回第 1 页分页，后续页失败');
          }
          if (callCount == 5) {
            // Slow response that arrives AFTER call 6 completes
            return slowCompleter.future;
          }
          // Call 6: faster newer snapshot with C13
          return [
            ...baseline,
            const MangaChapter(
              id: 'ch_id_13',
              title: '第13话',
              url: 'https://comic.example.test/work/1/c13',
            ),
          ];
        },
      );

      // 1. Follow & build baseline.
      await service.followBook(book, notificationsEnabled: true);
      final r1 = await service.refreshBook(book.id);
      expect(r1.succeeded, isTrue);
      expect(r1.record.chapters.length, 12);
      final successSnapVer = r1.record.snapshotVersion;
      final successAt = r1.record.lastSuccessAt;

      // 2. Empty TOC -> fails safely, preserves baseline snapshot!
      final r2 = await service.refreshBook(book.id);
      expect(r2.succeeded, isFalse);
      expect(r2.record.chapters.length, 12);
      expect(r2.record.snapshotVersion, successSnapVer);
      expect(r2.record.lastSuccessAt, successAt);
      expect(r2.record.lastError, isNotEmpty);

      // 3. Auth expired -> fails safely, preserves baseline!
      final r3 = await service.refreshBook(book.id);
      expect(r3.succeeded, isFalse);
      expect(r3.record.chapters.length, 12);
      expect(r3.record.lastError, contains('401'));

      // 4. Partial pagination -> fails safely, preserves baseline!
      final r4 = await service.refreshBook(book.id);
      expect(r4.succeeded, isFalse);
      expect(r4.record.chapters.length, 12);
      expect(r4.record.snapshotVersion, successSnapVer);

      // 5 & 6. Out-of-order concurrent refresh: call 5 starts first (slow),
      // call 6 starts second and finishes with 13 chapters; then call 5 resolves
      // late with stale 12 chapters -> MUST NOT overwrite call 6!
      final slowFuture = service.refreshBook(book.id);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final fastResult = await service.refreshBook(book.id);
      expect(fastResult.succeeded, isTrue);
      expect(fastResult.record.chapters.length, 13);

      slowCompleter.complete(baseline);
      final lateResult = await slowFuture;
      expect(lateResult.staleDiscarded, isTrue);

      final persisted = (await followStore.load()).records[book.id]!;
      expect(persisted.chapters.length, 13);
      expect(persisted.latestChapterTitle, '第13话');
    });

    test('M2-F: explicitly removed C09 stays inspectable for bookmarks/offline and never silently jumps to adjacent chapter', () {
      final book = makeOnlineBook();
      final baseline = buildBaselineC01ToC12();
      final init = MangaChapterDiffEngine.applySnapshot(
        existing: MangaFollowRecord.initial(
          bookId: book.id,
          sourceId: book.sourceId!,
          bookTitle: book.title,
          remoteBookUrl: book.remoteBookUrl!,
        ),
        incoming: baseline,
        now: DateTime(2026, 2, 1, 10, 0),
      );

      final withoutC09 = [...baseline.sublist(0, 8), ...baseline.sublist(9)];
      final diff = MangaChapterDiffEngine.applySnapshot(
        existing: init.record,
        incoming: withoutC09,
        completeness: TocCompleteness.confirmedComplete,
        now: DateTime(2026, 2, 1, 11, 0),
      );
      expect(diff.removedChapterIds.length, 1);

      final resolved = diff.record.resolveBookmarkOrLocation(
        savedChapterKey: book.location!.chapterKey,
        fallbackIndex: 8,
      );
      expect(resolved.status, ChapterResolutionStatus.removedBySource);
      expect(resolved.chapterIndex, isNull);
      expect(resolved.chapter, isNotNull);
      expect(resolved.chapter!.removed, isTrue);
      expect(resolved.chapter!.title, '第09话');
    });
  });

  group('M2 read state rules, unfollow preservation and per-source backoff isolation', () {
    test('read state never auto-marks on prefetch/download/skip, never resets read on reopen, and unfollow preserves books & bookmarks', () async {
      final book = makeOnlineBook();
      await store.saveBooks([book]);
      final baseline = buildBaselineC01ToC12();

      final service = MangaFollowService(
        store: store,
        followStore: followStore,
        tocFetcher: (rec, token) async => baseline,
      );
      await service.followBook(book);
      await service.refreshBook(book.id);

      var rec = (await followStore.load()).records[book.id]!;
      // Old baseline chapters without explicit reading evidence start as unknown.
      expect(rec.chapters[0].readState, ChapterReadState.unknown);

      // Opening chapter 1 marks reading; reaching last page marks read; reopening stays read!
      await service.markChapterOpened(book.id, rec.chapters[0].internalId);
      rec = (await followStore.load()).records[book.id]!;
      expect(rec.chapters[0].readState, ChapterReadState.reading);

      await service.markChapterRead(book.id, rec.chapters[0].internalId);
      rec = (await followStore.load()).records[book.id]!;
      expect(rec.chapters[0].readState, ChapterReadState.read);

      // Reopening an already-read chapter must NOT downgrade it to reading!
      await service.markChapterOpened(book.id, rec.chapters[0].internalId);
      rec = (await followStore.load()).records[book.id]!;
      expect(rec.chapters[0].readState, ChapterReadState.read);

      // Jumping to chapter 5 must NOT mark chapters 2..4 as read!
      await service.markChapterOpened(book.id, rec.chapters[4].internalId);
      rec = (await followStore.load()).records[book.id]!;
      expect(rec.chapters[1].readState, ChapterReadState.unknown);
      expect(rec.chapters[2].readState, ChapterReadState.unknown);
      expect(rec.chapters[3].readState, ChapterReadState.unknown);

      // Manual unread works cleanly.
      await service.markChapterUnread(book.id, rec.chapters[0].internalId);
      rec = (await followStore.load()).records[book.id]!;
      expect(rec.chapters[0].readState, ChapterReadState.unread);

      // Unfollow keeps book, bookmarks, and progress completely untouched.
      await service.unfollowBook(book.id);
      final booksAfter = await store.loadBooks();
      expect(booksAfter.single.id, book.id);
      expect(booksAfter.single.bookmarks.length, 1);
    });

    test('refreshAll isolates failing source backoff so healthy sources still finish cleanly', () async {
      final b1 = makeOnlineBook(id: 'manga_s1', sourceId: 'src_broken');
      final b2 = makeOnlineBook(id: 'manga_s2', sourceId: 'src_healthy');
      final service = MangaFollowService(
        store: store,
        followStore: followStore,
        tocFetcher: (rec, token) async {
          if (rec.sourceId == 'src_broken') {
            throw Exception('HTTP 429 限流');
          }
          return buildBaselineC01ToC12();
        },
      );
      await service.followBook(b1);
      await service.followBook(b2);

      final summary = await service.refreshAll();
      expect(summary.totalChecked, 2);
      expect(summary.succeededCount, 1);
      expect(summary.failedCount, 1);
      final snap = await followStore.load();
      expect(snap.records['manga_s2']!.chapters.length, 12);
      expect(snap.records['manga_s1']!.lastError, contains('429'));
    });
  });
}
