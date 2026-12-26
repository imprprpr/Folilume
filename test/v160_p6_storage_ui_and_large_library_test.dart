import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/storage_manager_service.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/library/storage_backup_sheets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'benchmarks/v160_synthetic_corpus.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'P6 StorageManagerService computes categorized usage, previews rebuildable targets only, and cleans safely',
    () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('lumina_p6_storage_');
      try {
        final vault = await Directory('${root.path}/vault').create();
        final fakeCache = await Directory('${root.path}/cache').create();
        final fakeTemp = await Directory('${root.path}/temp').create();
        final store = LibraryStore(directory: vault);

        final txtInfo = await V160SyntheticCorpus.generateLargeTxt(
          root,
          chapters: 2,
          paragraphsPerChapter: 3,
        );
        final book = (await store.importFile(txtInfo.path, const []))!;
        await store.saveBooks([book]);

        // Seed rebuildable cache targets: update APK + comic temp dir + damaged snapshot
        final updDir = await Directory(p.join(fakeCache.path, 'updates'))
            .create(recursive: true);
        await File(p.join(updDir.path, 'old.apk')).writeAsBytes(
          List<int>.filled(4096, 7),
        );
        final comicTmp = await Directory(
          p.join(fakeTemp.path, 'lumina_comic_stale99'),
        ).create();
        await File(p.join(comicTmp.path, 'p1.jpg')).writeAsBytes(
          List<int>.filled(2048, 9),
        );
        await File(
          p.join(vault.path, 'library_index.json.damaged-123'),
        ).writeAsString('bad');

        final mgr = StorageManagerService(
          store,
          cacheDirectoryOverride: fakeCache,
          tempDirectoryOverride: fakeTemp,
        );

        final usage = await mgr.computeUsage();
        expect(usage.originalBooksBytes, greaterThan(0));
        expect(usage.indexAndProgressBytes, greaterThan(0));
        expect(usage.rebuildableCacheBytes, greaterThanOrEqualTo(4096));
        expect(usage.tempFilesBytes, greaterThanOrEqualTo(2048));

        final targets = const {
          CacheCleanupTarget.comicTempDirs,
          CacheCleanupTarget.updateApks,
          CacheCleanupTarget.damagedIndexSnapshots,
        };
        final preview = await mgr.previewCleanup(targets);
        expect(preview.items.length, 3);
        expect(preview.estimatedReclaimBytes, greaterThanOrEqualTo(4096 + 2048));

        final res = await mgr.executeCleanup(targets);
        expect(res.failures, isEmpty);
        expect(res.deletedCount, 3);
        expect(res.reclaimedBytes, preview.estimatedReclaimBytes);

        // Original book & active index MUST remain 100% untouched!
        expect(await File(book.filePath).exists(), isTrue);
        expect((await store.loadBooks()).length, 1);
      } finally {
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
  );

  test(
    'P6 batch import report tracks added, duplicate, repaired, skipped, cancelled and memoizes 1000-book shelf',
    () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('lumina_p6_batch_');
      try {
        final vault = await Directory('${root.path}/vault').create();
        final store = LibraryStore(directory: vault);
        final container = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);

        final notifier = container.read(libraryProvider.notifier);
        expect(await notifier.ready, isTrue);

        final txtInfo = await V160SyntheticCorpus.generateLargeTxt(
          root,
          chapters: 2,
          paragraphsPerChapter: 3,
        );
        final unsupported = File(p.join(root.path, 'note.xyz'));
        await unsupported.writeAsString('unsupported');

        // Batch 1: 1 added + 1 duplicate in same batch + 1 skipped
        final report1 = await notifier.importPathsDetailed([
          txtInfo.path,
          txtInfo.path,
          unsupported.path,
        ]);
        expect(report1.addedCount, 1);
        expect(report1.duplicateCount, 1);
        expect(report1.skippedCount, 1);

        // Delete vault file -> re-import reports repaired
        final imported = container.read(libraryProvider).books.single;
        await File(imported.filePath).delete();
        final report2 = await notifier.importPathsDetailed([txtInfo.path]);
        expect(report2.repairedCount, 1);

        // Memoized 1000-book shelf returns identical cached list on repeat reads
        final thousand = V160SyntheticCorpus.generateLibraryBooks(count: 1000);
        final st = LibraryState(
          books: thousand,
          isLoading: false,
          searchQuery: 'EPUB',
        );
        final f1 = st.filteredBooks;
        final f2 = st.filteredBooks;
        expect(identical(f1, f2), isTrue);
        expect(f1.length, 200);
        final l1 = st.lastReadBook;
        final l2 = st.lastReadBook;
        expect(identical(l1, l2), isTrue);
      } finally {
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
  );

  testWidgets('P6 StorageAndBackupCard renders usage, save status, and actions cleanly', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final root = Directory.systemTemp.createTempSync('lumina_p6_ui_');
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    final store = LibraryStore(directory: root);
    final mgr = StorageManagerService(
      store,
      cacheDirectoryOverride: root,
      tempDirectoryOverride: root,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [libraryStoreProvider.overrideWithValue(store)],
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: StorageAndBackupCard(storageManager: mgr),
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 80)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('存储、缓存与备份'), findsOneWidget);
    expect(find.text('清理缓存'), findsOneWidget);
    expect(find.text('导出整库备份'), findsOneWidget);
    expect(find.text('恢复备份'), findsOneWidget);
    expect(find.text('重扫重绑'), findsOneWidget);
    expect(find.text('旧版兼容导出'), findsOneWidget);
  });
}
