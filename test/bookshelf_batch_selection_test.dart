import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/library/bookshelf_cards.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/main.dart';

class _InMemoryBatchStore extends LibraryStore {
  _InMemoryBatchStore(List<BookItem> initial)
    : storedBooks = List<BookItem>.from(initial);

  List<BookItem> storedBooks;
  List<String> storedCollections = ['我的收藏', '稍后再读', '漫画精选'];
  ReaderSettings storedSettings = const ReaderSettings();
  final List<String> deletedFileBookIds = <String>[];
  int saveBooksCount = 0;

  @override
  Future<ReaderSettings> loadSettings() async => storedSettings;

  @override
  Future<void> saveSettings(ReaderSettings settings) async {
    storedSettings = settings;
  }

  @override
  Future<List<BookItem>> loadBooks() async => List<BookItem>.from(storedBooks);

  @override
  Future<void> saveBooks(List<BookItem> books) async {
    saveBooksCount++;
    storedBooks = List<BookItem>.from(books);
  }

  @override
  Future<List<String>> loadCollections() async =>
      List<String>.from(storedCollections);

  @override
  Future<void> saveCollections(List<String> cols) async {
    storedCollections = List<String>.from(cols);
  }

  @override
  Future<void> deleteBookFiles(BookItem book) async {
    deletedFileBookIds.add(book.id);
  }

  @override
  Future<List<BookSource>> loadBookSources() async => const [];

  @override
  Future<void> saveBookSources(List<BookSource> sources) async {}

  @override
  Future<List<String>> loadParentGroups() async => const [];

  @override
  Future<void> saveParentGroups(List<String> groups) async {}
}

List<BookItem> _sampleBooks() => [
  BookItem(
    id: 'epub_1',
    fileHash: 'hash_epub_1',
    title: '克莱因壶',
    author: '冈岛二人',
    format: BookFormat.epub,
    filePath: '/vault/epub_1.epub',
    fileSize: 450000,
    accentColorValue: 0xFF274060,
    addedAt: DateTime(2026, 12, 24),
  ),
  BookItem(
    id: 'manga_1',
    fileHash: 'hash_manga_1',
    title: '化物語',
    author: '大暮维人',
    format: BookFormat.onlineManga,
    filePath: '',
    fileSize: 0,
    accentColorValue: 0xFF4A3B8C,
    addedAt: DateTime(2026, 12, 25),
    sourceId: 'src_1',
    sourceName: '测试图源',
    remoteBookUrl: 'https://manga.example.test/1',
  ),
  BookItem(
    id: 'manga_2',
    fileHash: 'hash_manga_2',
    title: '电锯人',
    author: '藤本树',
    format: BookFormat.onlineManga,
    filePath: '',
    fileSize: 0,
    accentColorValue: 0xFF8B4A18,
    addedAt: DateTime(2026, 12, 26),
    sourceId: 'src_1',
    sourceName: '测试图源',
    remoteBookUrl: 'https://manga.example.test/2',
  ),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('Bookshelf & Comic long-press batch multi-select management', () {
    testWidgets(
      'long-press enters multi-select, selects multiple books/comics, and batch deletes atomically',
      (WidgetTester tester) async {
        final store = _InMemoryBatchStore(_sampleBooks());

        await tester.pumpWidget(
          ProviderScope(
            overrides: [libraryStoreProvider.overrideWithValue(store)],
            child: const LuminaReadApp(),
          ),
        );
        await tester.pumpAndSettle();

        // Long-press the first book card ("克莱因壶") -> enters multi-select mode
        await tester.longPress(find.text('克莱因壶').first);
        await tester.pumpAndSettle();

        expect(find.text('已选择 1 项'), findsOneWidget);
        expect(find.text('全选'), findsOneWidget);
        expect(find.text('删除 (1)'), findsOneWidget);

        // Tap a second book ("化物語") -> multi-selects 2 items
        await tester.tap(find.text('化物語').first);
        await tester.pumpAndSettle();
        expect(find.text('已选择 2 项'), findsOneWidget);
        expect(find.text('删除 (2)'), findsOneWidget);

        // Tap batch delete -> confirm dialog -> deletes both in 1 saveBooks call
        await tester.tap(find.text('删除 (2)'));
        await tester.pumpAndSettle();
        expect(find.text('批量删除书目'), findsOneWidget);

        final savesBefore = store.saveBooksCount;
        await tester.tap(find.text('确认删除'));
        await tester.pumpAndSettle();

        expect(store.saveBooksCount, savesBefore + 1);
        expect(store.storedBooks.map((b) => b.id).toList(), ['manga_2']);
        expect(store.deletedFileBookIds, containsAll(['epub_1', 'manga_1']));
        expect(find.text('已选择 2 项'), findsNothing);
        expect(find.text('电锯人'), findsWidgets);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'supports batch add to collection and batch remove from collection without deleting books',
      (WidgetTester tester) async {
        final store = _InMemoryBatchStore(_sampleBooks());

        await tester.pumpWidget(
          ProviderScope(
            overrides: [libraryStoreProvider.overrideWithValue(store)],
            child: const LuminaReadApp(),
          ),
        );
        await tester.pumpAndSettle();

        // Long-press -> select all -> assign to "漫画精选"
        await tester.longPress(find.text('化物語').first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('全选'));
        await tester.pumpAndSettle();
        expect(find.text('已选择 3 项'), findsOneWidget);

        await tester.tap(find.text('收藏夹'));
        await tester.pumpAndSettle();
        expect(find.text('整理 3 本到收藏夹'), findsOneWidget);

        await tester.tap(find.widgetWithText(FilterChip, '漫画精选'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认添加'));
        await tester.pumpAndSettle();

        expect(
          store.storedBooks.every((b) => b.collections.contains('漫画精选')),
          isTrue,
        );
        expect(store.storedBooks.every((b) => b.isFavorite), isTrue);

        // Filter to "漫画精选", long-press 1 book, remove from collection only
        await tester.tap(find.widgetWithText(ChoiceChip, '漫画精选'));
        await tester.pumpAndSettle();

        await tester.longPress(find.text('克莱因壶').first);
        await tester.pumpAndSettle();
        expect(find.text('移出此夹'), findsOneWidget);

        await tester.tap(find.text('移出此夹'));
        await tester.pumpAndSettle();

        // Still 3 books in library, but "克莱因壶" no longer in "漫画精选"
        expect(store.storedBooks.length, 3);
        final epub = store.storedBooks.firstWhere((b) => b.id == 'epub_1');
        expect(epub.collections.contains('漫画精选'), isFalse);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Comic tab supports long-press batch selection and batch delete',
      (WidgetTester tester) async {
        final store = _InMemoryBatchStore(_sampleBooks());

        await tester.pumpWidget(
          ProviderScope(
            overrides: [libraryStoreProvider.overrideWithValue(store)],
            child: const LuminaReadApp(),
          ),
        );
        await tester.pumpAndSettle();

        // Switch to 漫画 tab (only 2 online comics visible)
        await tester.tap(find.text('漫画'));
        await tester.pumpAndSettle();

        await tester.longPress(find.text('化物語').first);
        await tester.pumpAndSettle();
        expect(find.text('已选择 1 项'), findsOneWidget);

        await tester.tap(find.text('全选'));
        await tester.pumpAndSettle();
        expect(find.text('已选择 2 项'), findsOneWidget);

        await tester.tap(find.text('删除 (2)'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认删除'));
        await tester.pumpAndSettle();

        // Both comics removed, EPUB on bookshelf stays untouched!
        expect(store.storedBooks.map((b) => b.id).toList(), ['epub_1']);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Bookshelf & Comic sort modes', () {
    test('BookSortMode sorts deterministically across all 6 modes and persists in ReaderSettings', () {
      final b1 = BookItem(
        id: 'b1',
        fileHash: 'h1',
        title: 'Beta Book',
        author: 'Zed',
        format: BookFormat.epub,
        filePath: '/1',
        fileSize: 10,
        accentColorValue: 0xFF111111,
        addedAt: DateTime(2026, 12, 1),
        lastOpenedAt: DateTime(2026, 12, 26),
        progress: 0.25,
      );
      final b2 = BookItem(
        id: 'b2',
        fileHash: 'h2',
        title: 'Alpha Book',
        author: 'Amy',
        format: BookFormat.onlineManga,
        filePath: '',
        fileSize: 0,
        accentColorValue: 0xFF222222,
        addedAt: DateTime(2026, 12, 20),
        lastOpenedAt: DateTime(2026, 12, 22),
        progress: 0.85,
      );
      final b3 = BookItem(
        id: 'b3',
        fileHash: 'h3',
        title: 'Gamma Book',
        author: 'Mid',
        format: BookFormat.onlineManga,
        filePath: '',
        fileSize: 0,
        accentColorValue: 0xFF333333,
        addedAt: DateTime(2026, 12, 25),
        lastOpenedAt: null,
        progress: 0.0,
      );
      final all = [b1, b2, b3];

      expect(
        BookSortMode.recentRead.sortBooks(all).map((b) => b.id).toList(),
        ['b1', 'b2', 'b3'],
      );
      expect(
        BookSortMode.addedNewest.sortBooks(all).map((b) => b.id).toList(),
        ['b3', 'b2', 'b1'],
      );
      expect(
        BookSortMode.addedOldest.sortBooks(all).map((b) => b.id).toList(),
        ['b1', 'b2', 'b3'],
      );
      expect(
        BookSortMode.titleAsc.sortBooks(all).map((b) => b.id).toList(),
        ['b2', 'b1', 'b3'],
      );
      expect(
        BookSortMode.progressDesc.sortBooks(all).map((b) => b.id).toList(),
        ['b2', 'b1', 'b3'],
      );
      expect(
        BookSortMode.authorAsc.sortBooks(all).map((b) => b.id).toList(),
        ['b2', 'b3', 'b1'],
      );

      final settings = const ReaderSettings(
        shelfSortMode: BookSortMode.recentRead,
        comicSortMode: BookSortMode.titleAsc,
      );
      final restored = ReaderSettings.fromJson(settings.toJson());
      expect(restored.shelfSortMode, BookSortMode.recentRead);
      expect(restored.comicSortMode, BookSortMode.titleAsc);
    });

    testWidgets(
      'sort selector button switches and persists sort modes independently on Bookshelf and Comic tabs',
      (WidgetTester tester) async {
        final books = [
          BookItem(
            id: 'old_recent',
            fileHash: 'h1',
            title: '最先添加但刚看过',
            author: '甲作者',
            format: BookFormat.onlineManga,
            filePath: '',
            fileSize: 0,
            accentColorValue: 0xFF111111,
            addedAt: DateTime(2026, 12, 1),
            lastOpenedAt: DateTime(2026, 12, 26, 12),
            progress: 0.90,
            sourceId: 's1',
            remoteBookUrl: 'https://m.test/1',
          ),
          BookItem(
            id: 'new_unread',
            fileHash: 'h2',
            title: '最新添加未观看',
            author: '乙作者',
            format: BookFormat.onlineManga,
            filePath: '',
            fileSize: 0,
            accentColorValue: 0xFF222222,
            addedAt: DateTime(2026, 12, 25),
            lastOpenedAt: null,
            progress: 0.0,
            sourceId: 's1',
            remoteBookUrl: 'https://m.test/2',
          ),
        ];
        final store = _InMemoryBatchStore(books);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [libraryStoreProvider.overrideWithValue(store)],
            child: const LuminaReadApp(),
          ),
        );
        await tester.pumpAndSettle();

        List<String> visibleGridOrder() => tester
            .widgetList<BookGridCard>(find.byType(BookGridCard))
            .map((c) => c.book.id)
            .toList();

        // Default on Bookshelf: addedNewest -> new_unread first
        expect(visibleGridOrder(), ['new_unread', 'old_recent']);

        // Open sort menu on Bookshelf -> pick 最近观看
        await tester.tap(find.text('最新添加'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('最近观看'));
        await tester.pumpAndSettle();

        expect(visibleGridOrder(), ['old_recent', 'new_unread']);
        expect(store.storedSettings.shelfSortMode, BookSortMode.recentRead);
        expect(store.storedSettings.comicSortMode, BookSortMode.addedNewest);

        // Switch to 漫画 tab -> still addedNewest independently, switch to addedOldest
        await tester.tap(find.text('漫画'));
        await tester.pumpAndSettle();
        expect(visibleGridOrder(), ['new_unread', 'old_recent']);

        await tester.tap(find.text('最新添加'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('添加时间（旧→新）'));
        await tester.pumpAndSettle();

        expect(visibleGridOrder(), ['old_recent', 'new_unread']);
        expect(store.storedSettings.comicSortMode, BookSortMode.addedOldest);
        expect(store.storedSettings.shelfSortMode, BookSortMode.recentRead);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
