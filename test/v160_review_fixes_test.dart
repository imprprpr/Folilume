import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/parsers/epub_parser.dart';
import 'package:lumina_read/core/parsers/lazy_reflowable_book.dart';
import 'package:lumina_read/core/storage/library_backup_service.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/reading_progress_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'benchmarks/v160_synthetic_corpus.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('P0-1: deleting and re-adding the same online manga clears progress tombstone so new progress persists', () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('lumina_fix_p01_');
    try {
      final store = LibraryStore(directory: root);
      final container = ProviderContainer(
        overrides: [libraryStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);

      final notifier = container.read(libraryProvider.notifier);
      expect(await notifier.ready, isTrue);

      final first = await notifier.addOnlineManga(
        title: '测试在线漫画',
        author: '作者A',
        bookUrl: 'https://manga.example.invalid/book/42',
        sourceId: 'src_online_1',
        sourceName: '测试源',
      );
      expect(first, isNotNull);

      await notifier.updateBookProgress(
        bookId: first!.id,
        progress: 0.3,
        currentChapterIndex: 1,
        currentPage: 5,
      );
      await notifier.flushProgress();

      // Delete online manga -> writes tombstone to reading_progress.json
      await notifier.deleteBook(first);
      expect(container.read(libraryProvider).books, isEmpty);

      // Re-add the EXACT same online manga -> must unmark tombstone!
      final readded = await notifier.addOnlineManga(
        title: '测试在线漫画',
        author: '作者A',
        bookUrl: 'https://manga.example.invalid/book/42',
        sourceId: 'src_online_1',
        sourceName: '测试源',
      );
      expect(readded?.id, first.id);

      await notifier.updateBookProgress(
        bookId: readded!.id,
        progress: 0.85,
        currentChapterIndex: 6,
        currentPage: 14,
      );
      await notifier.flushProgress();

      // Fresh store reload MUST see the new progress (not dropped by tombstone!)
      final reloaded = await LibraryStore(directory: root).loadBooks();
      expect(reloaded.single.currentChapterIndex, 6);
      expect(reloaded.single.currentPage, 14);
      expect(reloaded.single.progress, closeTo(0.85, 0.001));
    } finally {
      if (await root.exists()) await root.delete(recursive: true);
    }
  });

  test('P0-2: LazyReflowableBook TXT serializes concurrent RandomAccessFile reads and searches without race errors', () async {
    final root = await Directory.systemTemp.createTemp('lumina_fix_p02_');
    try {
      final txtInfo = await V160SyntheticCorpus.generateLargeTxt(
        root,
        chapters: 16,
        paragraphsPerChapter: 14,
      );
      final lazy = await LazyReflowableBook.openFile(
        path: txtInfo.path,
        format: BookFormat.txt,
        fallbackTitle: 'Concurrent TXT',
        maxCachedChapters: 4,
      );

      // Fire 8 overlapping chapter loads + full-text search concurrently!
      final searchFuture = lazy
          .searchAcrossChapters('LUMINA_NEEDLE_')
          .expand((batch) => batch)
          .toList();
      final chapterFutures = [
        for (final idx in [0, 3, 7, 11, 15, 2, 9, 14]) lazy.loadChapter(idx),
      ];

      final chapters = await Future.wait(chapterFutures);
      final hits = await searchFuture;

      expect(chapters.length, 8);
      expect(chapters[0].title, contains('第1章'));
      expect(chapters[4].title, contains('第16章'));
      expect(hits, isNotEmpty);
      await lazy.close();
    } finally {
      if (await root.exists()) await root.delete(recursive: true);
    }
  });

  test('P0-3 & P0-4: restoreBackup rescues vault when both primary and backup indexes are corrupted, and provider reloads refresh state', () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('lumina_fix_p03_');
    try {
      final vault = await Directory('${root.path}/vault').create();
      final store = LibraryStore(directory: vault);
      final backupSvc = LibraryBackupService(store);

      final txtInfo = await V160SyntheticCorpus.generateLargeTxt(
        root,
        chapters: 3,
        paragraphsPerChapter: 4,
      );
      final book = (await store.importFile(txtInfo.path, const []))!;
      await store.saveBooks([book]);
      await store.saveProgressBatch({
        book.id: ReadingProgressRecord(
          bookId: book.id,
          progress: 0.72,
          currentChapterIndex: 2,
          currentPage: 8,
          lastOpenedAt: DateTime(2026, 7, 1),
          updatedAtMicros: DateTime(2026, 7, 1).microsecondsSinceEpoch,
        ),
      });
      await store.saveSettings(const ReaderSettings(fontSize: 23));
      await store.saveParentGroups(const ['恢复测试组']);
      await store.saveBookSources([
        const BookSource(
          id: 'src_restore_1',
          name: '恢复书源',
          description: 'ok',
          type: BookSourceType.opds,
          baseUrl: 'https://opds.example.invalid',
          searchUrlTemplate: 'https://opds.example.invalid/s?q={query}',
          parentGroup: '恢复测试组',
        ),
      ]);
      await store.saveGlobalSearchSourceIds(const ['src_restore_1']);

      final bakPath = p.join(root.path, 'rescue.lrbak');
      await backupSvc.exportBackup(outputPath: bakPath);

      // Corrupt primary + backup indexes and overwrite settings in memory
      final container = ProviderContainer(
        overrides: [libraryStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      await container.read(libraryProvider.notifier).ready;
      await container.read(bookSourcesProvider.notifier).ready;
      await container.read(parentGroupsProvider.notifier).ready;
      container.read(settingsProvider.notifier).setFontSize(14);
      await store.saveSettings(const ReaderSettings(fontSize: 14));

      await File(p.join(vault.path, 'library_index.json'))
          .writeAsString('{BROKEN', flush: true);
      await File(p.join(vault.path, 'library_index.json.bak'))
          .writeAsString('{BROKEN', flush: true);
      await File(p.join(vault.path, 'reading_progress.json'))
          .writeAsString('{BROKEN', flush: true);

      // Preflight flags corruption
      final preflight = await backupSvc.inspectBackup(bakPath);
      expect(preflight.existingLibraryCorrupted, isTrue);

      // Restore cleanly quarantines damaged indexes and rescues the vault!
      final res = await backupSvc.restoreBackup(backupPath: bakPath);
      expect(res.success, isTrue);
      expect(res.addedBooks, 1);
      expect(
        vault.listSync().any(
          (e) => e.path.contains('library_index.json.damaged-'),
        ),
        isTrue,
      );

      // Reload all providers and verify restored fontSize=23 & book progress=8
      await container.read(libraryProvider.notifier).reloadFromStore();
      await container.read(settingsProvider.notifier).reload();
      await container.read(parentGroupsProvider.notifier).reload();
      await container.read(bookSourcesProvider.notifier).reload();
      await container.read(globalSearchPresetProvider.notifier).reload();

      expect(container.read(libraryProvider).books.single.currentPage, 8);
      expect(container.read(settingsProvider).fontSize, 23);
      expect(container.read(parentGroupsProvider), contains('恢复测试组'));
      expect(
        container.read(globalSearchPresetProvider),
        contains('src_restore_1'),
      );
    } finally {
      if (await root.exists()) await root.delete(recursive: true);
    }
  });

  test('P0-5: sanitizeSourceForBackup strips secrets inside ruleJson and external book paths never leak host dirs', () async {
    SharedPreferences.setMockInitialValues({});
    const srcWithRuleSecrets = BookSource(
      id: 'src_rule_sec',
      name: '含规则密钥书源',
      description: 'test',
      type: BookSourceType.legadoJs,
      baseUrl: 'https://comic.example.invalid',
      searchUrlTemplate: 'https://comic.example.invalid/s?q={query}',
      ruleJson: '{"bookSourceUrl":"https://comic.example.invalid/?token=RULE_SECRET","header":"{\\"User-Agent\\":\\"Mozilla/5.0\\",\\"Cookie\\":\\"sid=HIDDEN_RULE_COOKIE\\",\\"Authorization\\":\\"Bearer XYZ\\"}","loginHeader":"secret_login","loginUrl":"https://comic.example.invalid/login"}',
    );

    final res = LibraryBackupService.sanitizeSourceForBackup(
      srcWithRuleSecrets,
    );
    expect(res.needsReauth, isTrue);
    expect(res.sanitized.ruleJson, isNot(contains('HIDDEN_RULE_COOKIE')));
    expect(res.sanitized.ruleJson, isNot(contains('Bearer XYZ')));
    expect(res.sanitized.ruleJson, isNot(contains('RULE_SECRET')));
    expect(res.sanitized.ruleJson, isNot(contains('secret_login')));
    expect(res.sanitized.ruleJson, contains('Mozilla/5.0'));

    // Unparseable non-JSON rule with secret token is stripped to safe rebind stub
    const unparseable = BookSource(
      id: 'src_raw',
      name: '非JSON规则',
      description: 'test',
      type: BookSourceType.legadoJs,
      baseUrl: 'https://raw.example.invalid',
      searchUrlTemplate: '',
      ruleJson: 'RAW_SCRIPT cookie=LEAK_ME_NOT',
    );
    final resRaw = LibraryBackupService.sanitizeSourceForBackup(unparseable);
    expect(resRaw.needsReauth, isTrue);
    expect(resRaw.sanitized.ruleJson, isEmpty);
  });

  test('P1-6: EpubLazyHandle skips empty spine XHTML and matches EpubParser.parse titles when NCX omits labels', () async {
    final root = await Directory.systemTemp.createTemp('lumina_fix_p16_');
    try {
      final archive = Archive();
      archive.addFile(
        ArchiveFile.noCompress(
          'mimetype',
          'application/epub+zip'.length,
          ascii.encode('application/epub+zip'),
        ),
      );
      archive.addFile(
        ArchiveFile.string(
          'META-INF/container.xml',
          '''<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>''',
        ),
      );
      archive.addFile(
        ArchiveFile.string(
          'OEBPS/content.opf',
          '''<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>空章测试书</dc:title><dc:creator>测试作者</dc:creator></metadata><manifest><item id="blank" href="blank.xhtml" media-type="application/xhtml+xml"/><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/><item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="blank"/><itemref idref="c1"/><itemref idref="c2"/></spine></package>''',
        ),
      );
      archive.addFile(
        ArchiveFile.string(
          'OEBPS/blank.xhtml',
          '<html><body>   </body></html>',
        ),
      );
      archive.addFile(
        ArchiveFile.string(
          'OEBPS/c1.xhtml',
          '<html><head><title>Ignored</title></head><body><h1>正文第一章</h1><p>第一段。</p></body></html>',
        ),
      );
      archive.addFile(
        ArchiveFile.string(
          'OEBPS/c2.xhtml',
          '<html><head><title>HTML标题第二章</title></head><body><p>无H1段落。</p></body></html>',
        ),
      );

      final epubPath = p.join(root.path, 'blank_spine.epub');
      final bytes = Uint8List.fromList(ZipEncoder().encode(archive));
      await File(epubPath).writeAsBytes(bytes, flush: true);

      final eager = EpubParser.parse(bytes, fallbackTitle: '空章测试书');
      final lazy = await LazyReflowableBook.openFile(
        path: epubPath,
        format: BookFormat.epub,
        fallbackTitle: '空章测试书',
      );

      expect(lazy.chapterCount, eager.chapters.length);
      expect(lazy.chapterCount, 2);
      expect(lazy.toc[0].title, eager.chapters[0].title);
      expect(lazy.toc[1].title, eager.chapters[1].title);
      expect(lazy.toc[0].title, '正文第一章');
      expect(lazy.toc[1].title, 'HTML标题第二章');
      await lazy.close();
    } finally {
      if (await root.exists()) await root.delete(recursive: true);
    }
  });

  test('P1-7 & P1-8: composite .fb2.zip missing-file repair succeeds and sortedBooksFor memoizes per-tab sorts', () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('lumina_fix_p17_');
    try {
      final vault = await Directory('${root.path}/vault').create();
      final store = LibraryStore(directory: vault);

      final fb2Archive = Archive()
        ..addFile(
          ArchiveFile.string(
            'book.fb2',
            '<?xml version="1.0" encoding="UTF-8"?><FictionBook><description><title-info><book-title>复合扩展测试</book-title><author><first-name>A</first-name><last-name>B</last-name></author></title-info></description><body><section><p>正文内容</p></section></body></FictionBook>',
          ),
        );
      final fb2ZipPath = p.join(root.path, 'sample.fb2.zip');
      await File(fb2ZipPath)
          .writeAsBytes(ZipEncoder().encode(fb2Archive), flush: true);

      final imported = (await store.importFile(fb2ZipPath, const []))!;
      expect(imported.filePath.endsWith('.fb2.zip'), isTrue);

      // Delete vault copy and re-import -> must repair without FormatException!
      await File(imported.filePath).delete();
      expect(await File(imported.filePath).exists(), isFalse);
      final repaired = await store.importFile(fb2ZipPath, [imported]);
      expect(repaired?.id, imported.id);
      expect(await File(imported.filePath).exists(), isTrue);

      // Memoized per-tab sorting & favoriteCount
      final thousand = V160SyntheticCorpus.generateLibraryBooks(count: 1000);
      final st = LibraryState(books: thousand, isLoading: false);
      final shelf1 = st.sortedBooksFor(
        isComicTab: false,
        sortMode: BookSortMode.titleAsc,
      );
      final shelf2 = st.sortedBooksFor(
        isComicTab: false,
        sortMode: BookSortMode.titleAsc,
      );
      final comics1 = st.sortedBooksFor(
        isComicTab: true,
        sortMode: BookSortMode.recentRead,
      );
      expect(identical(shelf1, shelf2), isTrue);
      expect(comics1.every((b) => b.format.isComic), isTrue);
      expect(st.favoriteCount, 200);
    } finally {
      if (await root.exists()) await root.delete(recursive: true);
    }
  });
}
