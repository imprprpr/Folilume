import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

BookItem book(String id) => BookItem.fromJson({
  'id': id,
  'format': 'txt',
  'filePath': 'missing/$id.txt',
  'fileHash': id,
  'title': id,
});
const source = BookSource(
  id: 'first',
  name: 'source',
  description: 'test',
  type: BookSourceType.opds,
  baseUrl: 'https://example.org',
  searchUrlTemplate: 'https://example.org?q={query}',
  cookieHeader: 'local',
);

class PausedStore extends LibraryStore {
  PausedStore(Directory dir) : super(directory: dir);
  final parsing = Completer<void>(),
      parsed = Completer<void>(),
      loaded = Completer<void>();
  bool fail = false, deleted = false;
  @override
  Future<BookItem?> importFile(
    String path,
    List<BookItem> existingBooks,
  ) async {
    if (path == 'bad') throw const FormatException();
    parsing.complete();
    await parsed.future;
    return book(path);
  }

  @override
  Future<void> saveBooks(List<BookItem> books) async {
    if (fail) throw const FileSystemException('full');
    await super.saveBooks(books);
  }

  @override
  Future<void> deleteBookFiles(BookItem book) async {
    deleted = true;
  }

  @override
  Future<List<BookSource>> loadBookSources() async {
    await loaded.future;
    return super.loadBookSources();
  }

  @override
  Future<void> saveBookSources(List<BookSource> sources) async {
    if (fail) throw const FileSystemException('full');
    await super.saveBookSources(sources);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late PausedStore store;
  late ProviderContainer app;
  late File index;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('lumina-test-');
    index = File('${dir.path}/library_index.json');
    store = PausedStore(dir);
    app = ProviderContainer(
      overrides: [libraryStoreProvider.overrideWithValue(store)],
    );
  });
  tearDown(() async {
    app.dispose();
    await dir.delete(recursive: true);
  });

  test(
    'v1 index retains missing files, favorites, references and bookmarks',
    () async {
      final local = book('B').copyWith(
        isFavorite: true,
        collections: ['saved'],
        bookmarks: [
          BookmarkEntry(
            id: 'm',
            chapterIndex: 3,
            pageIndex: 4,
            label: 'mark',
            excerpt: 'e',
            createdAt: DateTime(2025),
            scrollFraction: .35,
          ),
        ],
      );
      await index.writeAsString(jsonEncode([local.toJson()]));
      final n = app.read(libraryProvider.notifier);
      expect(await n.ready, isTrue);
      await n.addOnlineManga(
        title: 'A',
        author: 'B',
        bookUrl: 'https://example.org/1',
        sourceId: 'first',
        sourceName: 'test',
      );
      final books = await store.loadBooks();
      expect(books.singleWhere((b) => b.isOnlineManga).sourceId, 'first');
      expect(books.singleWhere((b) => b.id == 'B').toJson(), local.toJson());
    },
  );

  test('corrupt or partial index without backup locks writes', () async {
    for (final invalid in [
      '[broken',
      '[{},42]',
      jsonEncode([book('a').toJson(), null]),
    ]) {
      await index.writeAsString(invalid);
      await expectLater(store.loadBooks(), throwsA(anything));
      await expectLater(store.saveBooks([]), throwsA(anything));
      expect(await index.readAsString(), invalid);
    }
    final n = app.read(libraryProvider.notifier);
    expect(await n.ready, isFalse);
    expect(await n.importPaths(['x']), -1);
    expect(store.parsing.isCompleted, isFalse);
  });

  test('recovery preserves damaged primary and accepts later edits', () async {
    await store.saveBooks([book('A')]);
    await store.saveBooks([book('A'), book('B')]);
    await index.writeAsString('[bad');
    expect((await store.loadBooks()).single.id, 'A');
    expect(store.recoveredBooks, isTrue);
    final damaged = dir.listSync().whereType<File>().singleWhere(
      (f) => f.path.contains('.damaged-'),
    );
    expect(await damaged.readAsString(), '[bad');
    await store.saveBooks([book('C')]);
    expect((await store.loadBooks()).single.id, 'C');
    await index.delete();
    expect((await store.loadBooks()).single.id, 'A');
  });

  test(
    'paused import merges latest edits and flush saves before debounce',
    () async {
      await store.saveBooks([book('B')]);
      final n = app.read(libraryProvider.notifier);
      final task = n.importPaths(['A', 'bad']);
      await store.parsing.future;
      await n.toggleFavorite('B');
      await n.importDownloadedBytes(
        bytes: Uint8List.fromList(utf8.encode('test')),
        filename: 'C.txt',
      );
      store.parsed.complete();
      expect(await task, 1);
      expect(app.read(libraryProvider).isImporting, isFalse);
      await Future.wait([
        n.updateBookProgress(bookId: 'B', progress: .7, currentPage: 7),
        n.updateBookProgress(bookId: 'B', progress: .8, currentPage: 8),
        n.flushProgress(),
      ]);
      final list = await LibraryStore(directory: dir).loadBooks();
      expect(list.length, 3);
      final b = list.singleWhere((b) => b.id == 'B');
      expect(b.currentPage, 8);
      expect(b.isFavorite, isTrue);
    },
  );

  test(
    'failed writes never publish edits or delete files, retries work',
    () async {
      await store.saveBooks([book('B')]);
      final n = app.read(libraryProvider.notifier);
      store.fail = true;
      await n.deleteBook(book('B'));
      await n.toggleFavorite('B');
      expect(store.deleted, isFalse);
      expect(app.read(libraryProvider).books.single.isFavorite, isFalse);
      expect(app.read(storageNoticeProvider), isNotNull);
      store.fail = false;
      await n.toggleFavorite('B');
      expect((await store.loadBooks()).single.isFavorite, isTrue);
    },
  );

  test('concurrent index writes serialize', () async {
    await Future.wait(List.generate(10, (i) => store.saveBooks([book('$i')])));
    expect((await store.loadBooks()).single.id, '9');
    expect(await File('${index.path}.tmp').exists(), isFalse);
  });

  test(
    'cold source import waits for disk and preserves local credentials',
    () async {
      await store.saveBookSources([source]);
      final n = app.read(bookSourcesProvider.notifier);
      final adding = n.addSource(
        BookSource.fromJson({
          ...source.toJson(),
          'id': 'second',
          'name': 'second',
        }),
      );
      expect(app.read(bookSourcesProvider), isEmpty);
      store.loaded.complete();
      expect(await n.ready, isTrue);
      expect(await adding, isTrue);
      expect((await store.loadBookSources()).last.cookieHeader, 'local');
      store.fail = true;
      expect(
        await n.importSources([
          BookSource.fromJson({
            ...source.toJson(),
            'id': 'third',
            'name': 'third',
          }),
        ]),
        -1,
      );
      expect(app.read(bookSourcesProvider).length, 2);
    },
  );

  test(
    'reimport restores missing vault bytes without resetting notes or progress',
    () async {
      final bytes = Uint8List.fromList(utf8.encode('test content'));
      final item = (await store.importBytes(
        bytes: bytes,
        filename: 'test.txt',
        existingBooks: [],
      ))!.copyWith(isFavorite: true, currentPage: 9);
      await File(item.filePath).delete();
      final restored = await store.importBytes(
        bytes: bytes,
        filename: 'test.txt',
        existingBooks: [item],
      );
      expect(restored!.toJson(), item.toJson());
      expect(await File(item.filePath).readAsBytes(), bytes);
    },
  );

  test('invalid UTF-8 and invalid backups never replace the primary', () async {
    final backup = File('${index.path}.bak');
    await index.writeAsBytes([0xff]);
    await backup.writeAsString('not json');
    await expectLater(store.loadBooks(), throwsFormatException);
    expect(await index.readAsBytes(), [0xff]);
    await backup.writeAsString(jsonEncode([book('A').toJson()]));
    expect((await store.loadBooks()).single.id, 'A');
  });

  test('scroll checkpoint survives reload and paged navigation clears obsolete offset', () async {
    await store.saveBooks([book('A')]);
    final n = app.read(libraryProvider.notifier);
    await n.updateBookProgress(bookId: 'A', progress: .6, scrollFraction: .6);
    await n.flushProgress();
    expect((await store.loadBooks()).single.scrollFraction, .6);
    await n.updateBookProgress(bookId: 'A', progress: .3, currentPage: 3);
    await n.flushProgress();
    expect((await store.loadBooks()).single.scrollFraction, isNull);
  });
}
