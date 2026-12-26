import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/reading_progress_store.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'benchmarks/v160_synthetic_corpus.dart';

class _FlakyProgressStore extends LibraryStore {
  _FlakyProgressStore({required super.directory});
  bool failNextProgressSave = false;

  @override
  Future<void> saveProgressBatch(Map<String, ReadingProgressRecord> dirty) async {
    if (failNextProgressSave) {
      failNextProgressSave = false;
      throw const FileSystemException('Simulated disk full');
    }
    return super.saveProgressBatch(dirty);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'P4 separated progress cuts 100-turn write volume by >95% on 1000-book library without rewriting catalog',
    () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('lumina_p4_vol_');
      try {
        for (final count in [1, 100, 1000]) {
          final vault = await Directory('${root.path}/v_$count').create();
          final store = LibraryStore(directory: vault);
          final books = V160SyntheticCorpus.generateLibraryBooks(
            count: count,
            vaultDir: vault.path,
          );
          await store.saveBooks(books);

          final indexFile = File(p.join(vault.path, 'library_index.json'));
          final indexSizeBefore = await indexFile.length();
          final indexMtimeBefore = await indexFile.lastModified();

          final target = books.first;
          for (var turn = 1; turn <= 100; turn++) {
            if (turn % 5 == 0) {
              final rec = ReadingProgressRecord(
                bookId: target.id,
                progress: turn / 100.0,
                currentChapterIndex: turn ~/ 10,
                currentPage: turn,
                chapterTitle: '第 ${(turn ~/ 10) + 1} 章',
                location: ReadingLocation(
                  kind: LocationKind.text,
                  revision: target.fileHash,
                  chapterKey: 'ch_${turn ~/ 10}',
                  block: turn % 12,
                  offset: 8,
                ),
                lastOpenedAt: DateTime.now(),
                updatedAtMicros: DateTime.now().microsecondsSinceEpoch + turn,
              );
              await store.saveProgressBatch({target.id: rec});
            }
          }

          // Catalog index was NEVER rewritten during 100 page turns!
          expect(await indexFile.lastModified(), indexMtimeBefore);
          expect(store.progressStore.writeCount, 20);
          if (count == 1000) {
            // 1000-book legacy write was ~14.25 MB; separated progress is < 25 KB!
            expect(store.progressStore.totalWriteBytes, lessThan(25 * 1024));
            expect(indexSizeBefore, greaterThan(500 * 1024));
          }

          // Reload merges latest progress accurately
          final reloaded = await store.loadBooks();
          final restored = reloaded.firstWhere((b) => b.id == target.id);
          expect(restored.currentPage, 100);
          expect(restored.progress, closeTo(1.0, 0.0001));
          expect(restored.location?.block, 4);
        }
      } finally {
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
  );

  test(
    'P4 handles interleaved bookmarks, favorites, delete tombstones, failure retry, recovery, and legacy downgrade export',
    () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('lumina_p4_ops_');
      try {
        final vault = await Directory('${root.path}/vault').create();
        final flakyStore = _FlakyProgressStore(directory: vault);
        final books = V160SyntheticCorpus.generateLibraryBooks(
          count: 5,
          vaultDir: vault.path,
        );
        await flakyStore.saveBooks(books);

        final container = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(flakyStore)],
        );
        addTearDown(container.dispose);

        final notifier = container.read(libraryProvider.notifier);
        expect(await notifier.ready, isTrue);

        final b0 = books[0];
        final b1 = books[1];

        // 1. Progress write failure retains pending & does NOT advance lastSavedAt
        flakyStore.failNextProgressSave = true;
        await notifier.updateBookProgress(
          bookId: b0.id,
          progress: 0.55,
          currentChapterIndex: 3,
          currentPage: 12,
        );
        await notifier.flushProgress();
        var st = container.read(libraryProvider);
        expect(st.hasUnsavedChanges, isTrue);
        expect(st.lastSavedAt, isNull);
        expect(st.lastSaveError, isNotNull);

        // 2. Manual retry succeeds and updates lastSavedAt
        final retried = await notifier.retrySave();
        expect(retried, isTrue);
        st = container.read(libraryProvider);
        expect(st.hasUnsavedChanges, isFalse);
        expect(st.lastSavedAt, isNotNull);

        // 3. Interleaved bookmark + favorite preserves latest progress
        await notifier.addBookmark(
          bookId: b0.id,
          chapterIndex: 3,
          pageIndex: 11,
          label: '第4章',
          excerpt: '关键段落',
        );
        await notifier.toggleFavorite(b0.id);
        final afterCatalog = container
            .read(libraryProvider)
            .books
            .firstWhere((b) => b.id == b0.id);
        expect(afterCatalog.currentPage, 12);
        expect(afterCatalog.bookmarks.first.excerpt, '关键段落');

        // 4. Delete b1, then attempt late stale progress callback -> MUST NOT resurrect b1
        await notifier.deleteBook(b1);
        await flakyStore.saveProgressBatch({
          b1.id: ReadingProgressRecord(
            bookId: b1.id,
            progress: 0.9,
            currentChapterIndex: 9,
            currentPage: 99,
            updatedAtMicros: DateTime.now().microsecondsSinceEpoch + 999999,
          ),
        });
        final reloadedAfterDelete = await flakyStore.loadBooks();
        expect(reloadedAfterDelete.any((b) => b.id == b1.id), isFalse);

        // 5. Corrupt primary reading_progress.json -> recovers from .bak & keeps .damaged-*
        final progressFile = File(p.join(vault.path, 'reading_progress.json'));
        // Trigger a second write so .bak exists
        await notifier.updateBookProgress(
          bookId: b0.id,
          progress: 0.77,
          currentChapterIndex: 4,
          currentPage: 19,
        );
        await notifier.flushProgress();
        expect(await File('${progressFile.path}.bak').exists(), isTrue);

        await progressFile.writeAsString('{CORRUPTED_JSON', flush: true);
        final freshStore = LibraryStore(directory: vault);
        final recoveredBooks = await freshStore.loadBooks();
        expect(freshStore.recoveredProgress, isTrue);
        expect(
          vault
              .listSync()
              .any((e) => e.path.contains('reading_progress.json.damaged-')),
          isTrue,
        );
        expect(recoveredBooks.any((b) => b.id == b0.id), isTrue);

        // 6. Both primary and .bak corrupt -> throws (never silently resets to empty!)
        await progressFile.writeAsString('{BROKEN', flush: true);
        await File('${progressFile.path}.bak').writeAsString('{BROKEN', flush: true);
        final brokenStore = LibraryStore(directory: vault);
        await expectLater(brokenStore.loadBooks(), throwsA(anything));

        // 7. Restore clean state and verify legacy downgrade export merges progress into library_index.json
        await progressFile.delete();
        await File('${progressFile.path}.bak').delete();
        final cleanStore = LibraryStore(directory: vault);
        await cleanStore.saveProgressBatch({
          b0.id: ReadingProgressRecord(
            bookId: b0.id,
            progress: 0.88,
            currentChapterIndex: 7,
            currentPage: 25,
            lastOpenedAt: DateTime.now(),
            updatedAtMicros: DateTime.now().microsecondsSinceEpoch + 500000,
          ),
        });
        await cleanStore.exportLegacyMergedIndex();
        // Delete separated progress file to simulate opening on v1.5.0
        await progressFile.delete();
        final v15View = await LibraryStore(directory: vault).loadBooks();
        final v15Book = v15View.firstWhere((b) => b.id == b0.id);
        expect(v15Book.currentPage, 25);
        expect(v15Book.currentChapterIndex, 7);
      } finally {
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
  );
}
