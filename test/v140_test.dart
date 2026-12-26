import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/reader/reading_progress.dart';
import 'package:lumina_read/features/reader/widgets/comic_viewport.dart';
import 'package:lumina_read/features/discover/source_manager.dart';
import 'package:lumina_read/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final localFirst in [true, false]) {
    test(
      'file and download share storage, deduplication and metadata, local first $localFirst',
      () async {
        final dir = await Directory.systemTemp.createTemp('lumina140-');
        addTearDown(() => dir.delete(recursive: true));
        final store = LibraryStore(directory: dir);
        final app = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        addTearDown(app.dispose);
        final lib = app.read(libraryProvider.notifier);
        final bytes = Uint8List.fromList('fixture'.codeUnits);
        final file = await File('${dir.path}/a.txt').writeAsBytes(bytes);
        Future<int> local() => lib.importPaths([file.path, file.path]);
        Future<BookItem?> remote() => lib.importDownloadedBytes(
          bytes: bytes,
          filename: 'b.txt',
          favorite: true,
          collections: ['saved'],
        );
        if (localFirst) expect(await local(), 1);
        final item = await remote();
        expect(item, isNotNull);
        if (!localFirst) expect(await local(), 0);
        final result = (await store.loadBooks()).single;
        expect(result.id, item!.id);
        expect(result.isFavorite, isTrue);
        expect(result.collections, ['saved']);
        expect(await File(result.filePath).readAsBytes(), bytes);
        expect(Directory('${dir.path}/books').listSync(), hasLength(1));
      },
    );
  }

  testWidgets(
    'continuous progress has a deadline, idle writes coalesce and cancel',
    (tester) async {
      var writes = 0;
      late ReadingProgress schedule;
      schedule = ReadingProgress(() async {
        writes++;
        schedule.markSaved();
      });
      final books = [
        BookItem.fromJson({'id': 'a'}),
        BookItem.fromJson({'id': 'b'}),
      ];
      void page() {
        final next = schedule.record(
          books,
          bookId: 'b',
          progress: 1.4,
          currentPage: 5,
        );
        expect(next.first, same(books.first));
        expect(next.last.progress, 1);
        expect(next.last.currentPage, 5);
      }

      for (var i = 0; i < 10; i++) {
        page();
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(writes, 1);
      page();
      await tester.pump(const Duration(milliseconds: 700));
      expect(writes, 2);
      page();
      schedule.markSaved();
      await tester.pump(const Duration(seconds: 6));
      expect(writes, 2);
    },
  );

  for (final mode in ComicLayoutMode.values) {
    testWidgets(
      'shared comic layout ${mode.name} preserves page index, RTL, footer and fit',
      (tester) async {
        final controller = PageController();
        addTearDown(controller.dispose);
        final changes = <int>[];
        final fits = <BoxFit>{};
        await tester.pumpWidget(
          MaterialApp(
            home: ComicViewport(
              layout: mode,
              rtl: true,
              pageCount: 3,
              controller: controller,
              onPageChanged: changes.add,
              imageBuilder: (i, fit) {
                fits.add(fit);
                return SizedBox(
                  width: 100,
                  height: 80,
                  child: Text('image $i'),
                );
              },
              footer: (_) => const Text('next chapter'),
            ),
          ),
        );
        if (mode == ComicLayoutMode.webtoonStrip) {
          expect(find.text('next chapter'), findsOneWidget);
          expect(find.text('image 2'), findsOneWidget);
          expect(fits, {BoxFit.fitWidth});
          return;
        }
        expect(tester.widget<PageView>(find.byType(PageView)).reverse, isTrue);
        expect(fits, {BoxFit.contain});
        expect(find.text('next chapter'), findsNothing);
        if (mode == ComicLayoutMode.doublePage) {
          expect(
            tester.getCenter(find.text('image 1')).dx,
            lessThan(tester.getCenter(find.text('image 0')).dx),
          );
        }
        controller.jumpToPage(1);
        await tester.pumpAndSettle();
        expect(changes.last, mode == ComicLayoutMode.doublePage ? 2 : 1);
        expect(find.text('image ${changes.last}'), findsOneWidget);
        expect(find.text('image 3'), findsNothing);
      },
    );
  }

  testWidgets('shell opens source management and returns to shelf', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [libraryStoreProvider.overrideWithValue(_EmptyStore())],
        child: const LuminaReadApp(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.explore_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('书源管理 (0)'));
    await tester.pumpAndSettle();
    expect(find.byType(BookSourceManagerSheet), findsOneWidget);
    Navigator.of(tester.element(find.byType(BookSourceManagerSheet))).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.auto_stories_outlined));
    await tester.pumpAndSettle();
    expect(find.text('导入书籍'), findsOneWidget);
  });
}

class _EmptyStore extends LibraryStore {
  @override
  Future<List<BookItem>> loadBooks() async => [];
  @override
  Future<List<Never>> loadBookSources() async => [];
}
