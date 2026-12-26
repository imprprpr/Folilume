import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/parsers/book_content.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/reader/reader_router.dart';
import 'package:lumina_read/features/reader/text_position.dart';
import 'package:lumina_read/features/reader/widgets/comic_viewport.dart';
import 'package:lumina_read/features/reader/widgets/chapter_paginator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/features/reader/reader_session.dart';

void main() {
  testWidgets(
    'live single to RTL spread change keeps 9 and 10 instead of clamping to 11',
    (tester) async {
      final single = PageController(initialPage: 8, keepPage: false);
      final spread = PageController(initialPage: 4, keepPage: false);
      addTearDown(single.dispose);
      addTearDown(spread.dispose);
      final changes = <int>[];
      Widget view(ComicLayoutMode mode, PageController controller) =>
          MaterialApp(
            home: ComicViewport(
              layout: mode,
              rtl: true,
              pageCount: 11,
              controller: controller,
              physicalPage: 8,
              onPageChanged: changes.add,
              onStripPosition: (_, _) {},
              imageBuilder: (i, _) => Text('image $i'),
            ),
          );
      await tester.pumpWidget(view(ComicLayoutMode.single, single));
      await tester.pumpAndSettle();
      await tester.pumpWidget(view(ComicLayoutMode.doublePage, spread));
      await tester.pumpAndSettle();
      expect(spread.page, 4);
      expect(
        tester.getCenter(find.text('image 9')).dx,
        lessThan(tester.getCenter(find.text('image 8')).dx),
      );
      expect(changes, isEmpty);
      await tester.pumpWidget(view(ComicLayoutMode.single, single));
      await tester.pumpAndSettle();
      expect(single.page, 8);
    },
  );

  test(
    'closed route rejects late callbacks and preserves newer checkpoint',
    () async {
      final store = _Store(
        BookItem.fromJson({
          'id': 'same',
          'format': 'cbz',
          'fileHash': 'r',
          'collections': ['kept'],
          'isFavorite': true,
        }),
      );
      final container = ProviderContainer(
        overrides: [libraryStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      final library = container.read(libraryProvider.notifier);
      expect(await library.ready, isTrue);
      final old = ReaderSession(store.book, library: library);
      final current = ReaderSession(store.book, library: library);
      void save(ReaderSession session, int i) => session.checkpoint(
        location: ReadingLocation(
          kind: LocationKind.comic,
          revision: 'r',
          page: i,
          fraction: .375,
        ),
        progress: .4,
        currentPage: i + 1,
        chapterTitle: 'test',
      );
      save(old, 1);
      old.close();
      save(current, 8);
      save(old, 2);
      current.close();
      await library.flushProgress();
      expect(store.book.currentPage, 9);
      expect(ReaderSession(store.book).page, 8);
      expect(store.book.location?.fraction, .375);
      expect(store.book.isFavorite, isTrue);
      expect(store.book.collections, ['kept']);
    },
  );
  testWidgets('first visible line maps to the same grapheme after scroll', (
    tester,
  ) async {
    final text = 'This is a paragraph with a long sentence. ' * 80;
    final chapter = BookChapter(
      index: 0,
      title: 'one',
      blocks: [ContentBlock(type: ContentBlockType.paragraph, text: text)],
    );
    final index = ScrollTextIndex()..reset(1);
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Transform.translate(
          offset: const Offset(0, 120),
          child: Transform.scale(
            scale: .8,
            child: SingleChildScrollView(
              controller: controller,
              child: Text('　　$text', key: index.keys.single),
            ),
          ),
        ),
      ),
    );
    controller.jumpTo(480);
    await tester.pumpAndSettle();
    final pos = index.first(chapter, 0)!;
    expect(pos.$2, greaterThan(10));
    final location = TextPositionIndex().anchor(
      chapter,
      'r',
      'k',
      pos.$1,
      pos.$2,
    );
    expect(index.top(chapter, location), inInclusiveRange(-60.0, 2.0));
    expect(location.context, startsWith(text.substring(pos.$2, pos.$2 + 10)));
  });

  test('legacy page and bookmark keep separate zero/one based positions', () {
    final book = BookItem.fromJson({
      'id': 'old',
      'format': 'txt',
      'currentChapterIndex': 7,
      'currentPage': 12,
      'scrollFraction': .6,
      'bookmarks': [
        {'id': 'b', 'chapterIndex': 2, 'pageIndex': 8},
      ],
    });
    expect(book.toJson(), isNot(contains('location')));
    expect(book.bookmarks.single.toJson(), isNot(contains('location')));
    final saved = book.copyWith(
      location: const ReadingLocation(
        kind: LocationKind.text,
        revision: '',
        block: 5,
        offset: 19,
      ),
    );
    final target = ReaderSession(saved, target: book.bookmarks.single);
    expect(
      (target.chapter, target.page, target.fraction, target.location),
      (2, 8, null, null),
    );
    expect(ReaderSession(saved).page, 11);
    expect(ReaderSession(saved).location?.offset, 19);
  });

  test('malformed optional fields and other revisions fall back to legacy positions', () {
    for (final value in [
      null,
      12,
      {'v': 1, 'kind': 'text', 'revision': 'h', 'offset': -1, 'block': 'b'},
      {'v': 2},
    ]) {
      final b = BookItem.fromJson({
        'format': 'txt',
        'currentPage': 4,
        'location': value,
      });
      expect(b.location, isNull);
      expect(ReaderSession(b).page, 3);
    }
    final pdf = BookItem.fromJson({
      'format': 'pdf',
      'currentPage': 7,
      'fileHash': 'abc',
    });
    expect(ReaderSession(pdf).page, 6);
    final newer = pdf.copyWith(
      location: const ReadingLocation(
        kind: LocationKind.pdf,
        revision: 'abc',
        page: 9,
      ),
    );
    expect(ReaderSession(BookItem.fromJson(newer.toJson())).page, 9);
    expect(
      ReaderSession(
        BookItem.fromJson({...newer.toJson(), 'fileHash': 'changed'}),
      ).page,
      6,
    );
  });
  test(
    'online insertion, reordering and missing chapters use stable identity',
    () {
      final key = ReaderSession.key('chapter-2');
      expect(ReaderSession.resolveChapter(['new', 'a', key], key, 1), 2);
      expect(ReaderSession.resolveChapter([key, 'a'], key, 1), 0);
      expect(ReaderSession.resolveChapter(['a'], key, 9), 0);
      expect(ReaderSession.resolveChapter(['x', 'y'], null, 1), 1);
    },
  );
  test(
    'same chapter bookmarks and search ranges survive reflow and graphemes',
    () {
      final text = '😀é${'阅读内容👩‍🚀。' * 80}落点A${'换行文字。' * 150}落点B';
      final chapter = BookChapter(
        index: 0,
        title: '第一章',
        blocks: [ContentBlock(type: ContentBlockType.paragraph, text: text)],
      );
      final hits = TextPositionIndex.search([chapter], '落点').toList();
      expect(hits, hasLength(2));
      final index = TextPositionIndex();
      expect(index.boundary(text, 1), 0);
      expect(index.boundary(text, 3), 2);
      final marks = [
        for (final hit in hits)
          BookmarkEntry(
            id: hit.start.toString(),
            chapterIndex: 0,
            pageIndex: 0,
            label: 'mark',
            excerpt: '落点',
            createdAt: DateTime(2026),
            location: index.anchor(chapter, 'rev', 'key', hit.block, hit.start),
          ),
      ];
      final book = BookItem.fromJson({
        'format': 'txt',
        'fileHash': 'rev',
        'bookmarks': marks.map((m) => m.toJson()).toList(),
      });
      for (final width in [225.0, 420.0]) {
        final pages = ChapterPaginator.paginate(
          chapter: chapter,
          maxWidth: width,
          maxHeight: 315,
          fontSize: width < 300 ? 16 : 24,
          lineHeight: 1.6,
          useSerifFont: false,
          textDirection: TextDirection.ltr,
        );
        final ranges = pages.expand((p) => p.ranges);
        expect(ranges.map((r) => text.substring(r.start, r.end)).join(), text);
        final indices = <int>{};
        for (final mark in book.bookmarks) {
          final loc = ReaderSession(book, target: mark).location!;
          final pos = ChapterPage.locate(pages, loc.block, loc.offset);
          indices.add(pos);
          expect(
            pages[pos].ranges.any(
              (r) => r.start <= loc.offset && loc.offset < r.end,
            ),
            true,
          );
          expect(loc.context, startsWith('落点'));
        }
        expect(indices.length, 2);
      }
    },
  );
  testWidgets(
    'physical page nine is fifth RTL spread, odd tail remains valid',
    (tester) async {
      final slot = ComicViewport.slot(8, ComicLayoutMode.doublePage);
      expect(slot, 4);
      expect(ComicViewport.physical(slot, ComicLayoutMode.doublePage), 8);
      final controller = PageController(initialPage: slot);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: ComicViewport(
            layout: ComicLayoutMode.doublePage,
            rtl: true,
            pageCount: 9,
            controller: controller,
            physicalPage: 8,
            onPageChanged: (_) {},
            imageBuilder: (i, _) => Text('page $i'),
          ),
        ),
      );
      expect(find.text('page 8'), findsOneWidget);
      expect(find.text('page 9'), findsNothing);
    },
  );
  testWidgets(
    'strip restores target after delayed height and reports physical offset',
    (tester) async {
      final controller = PageController();
      addTearDown(controller.dispose);
      (int, double)? saved;
      Widget strip(double height) => MaterialApp(
        home: ComicViewport(
          layout: ComicLayoutMode.webtoonStrip,
          rtl: false,
          pageCount: 15,
          controller: controller,
          physicalPage: 8,
          fraction: .25,
          onPageChanged: (_) {},
          onStripPosition: (i, f) => saved = (i, f),
          imageBuilder: (i, _) =>
              SizedBox(key: ValueKey('img$i'), height: height, width: 200),
        ),
      );
      await tester.pumpWidget(strip(200));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('img8'))).dy,
        closeTo(-50, 1),
      );
      await tester.pumpWidget(strip(800));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('img8'))).dy,
        closeTo(-200, 1),
      );
      final scroll = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!;
      scroll.jumpTo(1000);
      await tester.pumpAndSettle();
      expect(saved?.$1, 9);
      expect(saved?.$2, closeTo(.25, .01));
    },
  );
  testWidgets(
    'search second hit, bookmark, change type and switch modes without losing destination',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('reader150');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/demo.md')
        ..writeAsStringSync(
          'needle first\n\n${'Testing the reader for changes in typography. ' * 80}\n\nneedle second\n\n${'Remaining chapter text. ' * 80}',
        );
      final store = _Store(
        BookItem.fromJson({
          'id': 'b',
          'format': 'md',
          'filePath': file.path,
          'fileHash': 'r',
        }),
      );
      final container = ProviderContainer(
        overrides: [libraryStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: ReaderRouter(bookId: 'b')),
        ),
      );
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();
        if (find.textContaining('needle first').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(400, 300));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('书内搜索'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'needle');
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('needle second').last);
      await tester.pumpAndSettle();
      final library = container.read(libraryProvider.notifier);
      BookItem current() => container.read(libraryProvider).books.single;
      expect(current().location?.context, startsWith('needle second'));
      final dest = current().location!.block;
      expect(
        find.textContaining('needle second', findRichText: true),
        findsWidgets,
      );
      final settings = container.read(settingsProvider.notifier);
      settings.setFontSize(24);
      await tester.pumpAndSettle();
      expect(current().location!.block, dest);
      settings.setPageTurnMode(PageTurnMode.scroll);
      await tester.pumpAndSettle();
      expect(current().location!.block, dest);
      final y = tester
          .getTopLeft(
            find.textContaining('needle second', findRichText: true).last,
          )
          .dy;
      expect(y, inInclusiveRange(0.0, 100.0));
      settings.setPageTurnMode(PageTurnMode.slide);
      await tester.pumpAndSettle();
      expect(current().location!.block, dest);
      await tester.tapAt(const Offset(400, 300));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('添加书签'));
      await tester.pumpAndSettle();
      expect(current().bookmarks.first.location!.block, dest);
      expect(current().bookmarks.first.excerpt, startsWith('needle second'));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      await library.flushProgress();
      expect(store.book.location!.block, dest);
    },
  );
}

class _Store extends LibraryStore {
  _Store(this.book);
  BookItem book;
  @override
  Future<List<BookItem>> loadBooks() async => [book];
  @override
  Future<void> saveBooks(List<BookItem> books) async {
    book = BookItem.fromJson(books.single.toJson());
  }

  @override
  Future<List<String>> loadCollections() async => [];
  @override
  Future<ReaderSettings> loadSettings() async => const ReaderSettings();
  @override
  Future<void> saveSettings(ReaderSettings settings) async {}
}
