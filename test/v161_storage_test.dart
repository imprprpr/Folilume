import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'benchmarks/v160_synthetic_corpus.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/storage/library_backup_service.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/reading_progress_store.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class FaultStore extends LibraryStore {
  FaultStore(Directory d) : super(directory: d);
  String? failure;
  BackupCancelToken? cancelOnSettings;
  @override
  Future<List<BookItem>> readCatalog({bool repair = false}) async {
    check('read');
    return super.readCatalog(repair: repair);
  }

  void check(String stage) {
    if (failure == stage) throw FileSystemException('injected $stage');
  }

  @override
  Future<void> saveBooks(List<BookItem> books) async {
    check('catalog');
    await super.saveBooks(books);
  }

  @override
  Future<void> saveProgressBatch(
    Map<String, ReadingProgressRecord> dirty,
  ) async {
    check('progress');
    await super.saveProgressBatch(dirty);
  }

  @override
  Future<void> saveSettings(ReaderSettings settings) async {
    await super.saveSettings(settings);
    cancelOnSettings?.cancel();
    check('settings');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late FaultStore target;
  late LibraryBackupService service;
  late String backup;
  late BookItem incoming;
  late ProviderContainer container;
  Future<BookItem> seed(LibraryStore store, String title) async {
    final file = File(p.join(root.path, '$title.txt'))
      ..writeAsStringSync('chapter 1\n$title');
    final b = (await store.importFile(file.path, []))!;
    await store.saveBooks([b]);
    return b;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('lr161');
    final source = LibraryStore(
      directory: await Directory(p.join(root.path, 'src')).create(),
    );
    incoming = await seed(source, 'incoming');
    await source.saveBooks([
      incoming.copyWith(
        remoteHeaders: {
          'X-Api-Key': 'private',
          'Referer': 'https://example.invalid/?token=secret',
        },
      ),
    ]);
    backup = p.join(root.path, 'audit.lrbak');
    await LibraryBackupService(source).exportBackup(outputPath: backup);
    target = FaultStore(await Directory(p.join(root.path, 'dest')).create());
    service = LibraryBackupService(target);
    container = ProviderContainer(
      overrides: [libraryStoreProvider.overrideWithValue(target)],
    );
  });
  tearDown(() async {
    container.dispose();
    await root.delete(recursive: true);
  });
  LibraryStore fresh() => LibraryStore(directory: target.directory);
  File file(String name) => File(p.join(target.directory!.path, name));
  for (final stage in ['catalog', 'progress', 'settings']) {
    test(
      'rollback after $stage failure preserves indexes, preferences and originals',
      () async {
        final old = await seed(target, 'old');
        await target.saveSettings(const ReaderSettings(fontSize: 23));
        final raw = file('library_index.json').readAsBytesSync();
        target.failure = stage;
        final result = await service.restoreBackup(backupPath: backup);
        expect(result.success, false);
        expect(file('library_index.json').readAsBytesSync(), raw);
        expect((await fresh().loadBooks()).single.id, old.id);
        expect((await fresh().loadSettings()).fontSize, 23);
        expect(
          file('books/\${p.basename(incoming.filePath)}').existsSync(),
          false,
        );
        expect(file('reading_progress.json').existsSync(), false);
      },
    );
  }
  test('cancel after preferences undoes media and indexes', () async {
    final old = await seed(target, 'old');
    final token = BackupCancelToken();
    target.cancelOnSettings = token;
    final r = await service.restoreBackup(
      backupPath: backup,
      cancelToken: token,
    );
    expect(r.cancelled, true);
    expect((await fresh().loadBooks()).single.id, old.id);
    expect(file('books/${p.basename(incoming.filePath)}').existsSync(), false);
  });
  test(
    'transient catalog I/O failure does not quarantine healthy files',
    () async {
      final old = await seed(target, 'old');
      target.failure = 'read';
      await expectLater(
        service.inspectBackup(backup),
        throwsA(isA<FileSystemException>()),
      );
      expect((await service.restoreBackup(backupPath: backup)).success, false);
      expect((await fresh().loadBooks()).single.id, old.id);
      expect(
        target.directory!.listSync().where((e) => e.path.contains('.damaged-')),
        isEmpty,
      );
    },
  );
  test(
    'failed favorite retry persists once and merges later reading position',
    () async {
      final old = await seed(target, 'old');
      final n = container.read(libraryProvider.notifier);
      await n.ready;
      target.failure = 'catalog';
      await n.toggleFavorite(old.id);
      await n.updateBookProgress(bookId: old.id, progress: .4, currentPage: 4);
      target.failure = null;
      expect(await n.retrySave(), true);
      final b = (await fresh().loadBooks()).single;
      expect(b.isFavorite, true);
      expect(b.currentPage, 4);
    },
  );
  test(
    'interrupted restore replays persistent undo log on next open',
    () async {
      final old = await seed(target, 'old');
      final journal = await RestoreJournal.begin(target.directory!);
      final saved = await journal.install(
        File(incoming.filePath),
        Directory(p.join(target.directory!.path, 'books')),
      );
      await target.saveBooks([]);
      expect((await fresh().loadBooks()).single.id, old.id);
      expect(File(saved).existsSync(), false);
      expect((await fresh().loadBooks()).single.id, old.id);
    },
  );
  test(
    'corrupt progress retains catalog, rescue unblocks writes in same session',
    () async {
      final old = await seed(target, 'old');
      file('reading_progress.json').writeAsStringSync('{');
      final n = container.read(libraryProvider.notifier);
      expect(await n.ready, false);
      expect(container.read(libraryProvider).statusMessage, isNotNull);
      final result = await n.maintenance(
        () => service.restoreBackup(backupPath: backup),
        rescue: true,
        reload: (r) => r.success,
      );
      expect(result.success, true, reason: result.errorMessage);
      expect(await n.ready, true);
      expect(container.read(libraryProvider).statusMessage, isNull);
      await n.updateBookProgress(
        bookId: old.id,
        progress: 0.83,
        currentPage: 83,
      );
      await n.flushProgress();
      final books = await fresh().loadBooks();
      expect(books.length, 2);
      expect(books.firstWhere((b) => b.id == old.id).currentPage, 83);
    },
  );
  test('preview never repairs a corrupt primary from backup', () async {
    await seed(target, 'old');
    file('library_index.json').copySync(file('library_index.json.bak').path);
    file('library_index.json').writeAsStringSync('{');
    await service.inspectBackup(backup);
    expect(file('library_index.json').readAsStringSync(), '{');
  });
  test(
    'collision preserves unrelated file and redacts private headers',
    () async {
      await seed(target, 'old');
      final wrong = file('books/\${p.basename(incoming.filePath)}')
        ..writeAsStringSync('wrong');
      expect((await service.restoreBackup(backupPath: backup)).success, true);
      final b = (await fresh().loadBooks()).firstWhere(
        (b) => b.id == incoming.id,
      );
      expect(
        await LibraryStore.computeFileSha256(File(b.filePath)),
        incoming.fileHash,
      );
      expect(wrong.readAsStringSync(), 'wrong');
      expect(b.remoteHeaders, isEmpty);
      final s = LibraryBackupService.sanitizeSourceForBackup(
        const BookSource(
          id: 's',
          name: 's',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: 'https://example.invalid',
          searchUrlTemplate:
              'https://example.invalid/?q={query}&api_key=secret',
        ),
      );
      expect(
        s.sanitized.searchUrlTemplate,
        'https://example.invalid/?q={query}',
      );
    },
  );
  test(
    'overwrite by digest preserves local identity and progress key',
    () async {
      final local = BookItem.fromJson({
        ...incoming.toJson(),
        'id': 'other',
        'filePath': file('books/missing.txt').path,
      });
      await target.saveBooks([local]);
      final res = await service.restoreBackup(
        backupPath: backup,
        policy: RestoreConflictPolicy.overwrite,
      );
      expect(res.success, true, reason: res.errorMessage);
      expect((await fresh().loadBooks()).single.id, 'other');
      expect(
        (await fresh().progressStore.load()).records['other']!.bookId,
        'other',
      );
    },
  );
  test('maintenance refuses stale export and keeps failed edits', () async {
    final b = await seed(target, 'old');
    final n = container.read(libraryProvider.notifier);
    await n.ready;
    await n.updateBookProgress(bookId: b.id, progress: 0.83, currentPage: 83);
    target.failure = 'progress';
    await expectLater(
      n.maintenance(
        () => service.exportBackup(outputPath: file('bad.lrbak').path),
      ),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      service.exportBackup(
        outputPath: file('bad.lrbak').path,
        flushPending: n.flushProgress,
      ),
      throwsStateError,
    );
    expect(await n.reloadFromStore(), false);
    expect(file('bad.lrbak').existsSync(), false);
    expect(container.read(libraryProvider).hasUnsavedChanges, true);
    target.failure = null;
    expect(await n.retrySave(), true);
    expect((await fresh().loadBooks()).single.currentPage, 83);
  });
  test('failed batch reports failed path and retry actually commits', () async {
    final n = container.read(libraryProvider.notifier);
    await n.ready;
    target.failure = 'catalog';
    final report = await n.importPathsDetailed([incoming.filePath]);
    expect(report.failedPaths, [incoming.filePath]);
    expect(report.addedCount, 0);
    target.failure = null;
    expect(await n.retrySave(), true);
    expect((await fresh().loadBooks()).single.id, incoming.id);
    await n.importPathsDetailed(report.failedPaths);
    expect((await fresh().loadBooks()).length, 1);
  });

  test('all shelf orders survive 100 real updates in a fully read 1000-book library', () async {
    final books = V160SyntheticCorpus.generateLibraryBooks(count: 1000);
    await target.saveBooks(books);
    await target.saveProgressBatch({
      for (final b in books) b.id: ReadingProgressRecord.fromBook(b),
    });
    final n = container.read(libraryProvider.notifier);
    expect(await n.ready, true);
    final store = target.progressStore;
    final start = store.totalWriteBytes;
    final watch = Stopwatch()..start();
    for (var i = 1; i <= 100; i++) {
      final prior = container.read(libraryProvider);
      for (final mode in BookSortMode.values) {
        for (final comic in [true, false]) {
          prior.sortedBooksFor(isComicTab: comic, sortMode: mode);
        }
      }
      await n.updateBookProgress(
        bookId: books.first.id,
        progress: i / 100,
        currentPage: i,
      );
      final state = container.read(libraryProvider);
      if (i % 5 == 0) await n.flushProgress();
      if (i == 100) {
        for (final mode in BookSortMode.values) {
          for (final comic in [true, false]) {
            final expected = mode.sortBooks(
              state.books.where((b) => !comic || b.format.isComic).toList(),
            );
            expect(
              state.sortedBooksFor(isComicTab: comic, sortMode: mode),
              expected,
            );
          }
        }
      }
    }
    debugPrint(
      '1000 populated records main=${store.totalWriteBytes - start} backup=${store.backupWriteBytes} elapsedMs=${watch.elapsedMilliseconds}',
    );
    expect(
      (await fresh().loadBooks())
          .firstWhere((b) => b.id == books.first.id)
          .currentPage,
      100,
    );
    expect(store.backupWriteBytes, greaterThan(0));
  });
}
