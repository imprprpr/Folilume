import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/parsers/epub_parser.dart';
import 'package:lumina_read/core/parsers/lazy_reflowable_book.dart';
import 'package:lumina_read/core/parsers/txt_fb2_parser.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'benchmarks/v160_synthetic_corpus.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'P2 streaming import deduplicates before parsing, repairs missing files, handles cancel & concurrency',
    () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('lumina_p2_import_');
      try {
        final corpusDir = await Directory('${root.path}/corpus').create();
        final vaultDir = await Directory('${root.path}/vault').create();
        final store = LibraryStore(directory: vaultDir);

        final epubInfo = await V160SyntheticCorpus.generateDenseEpub(
          corpusDir,
          chapters: 6,
          imagesPerChapter: 1,
          imageBytesEach: 8 * 1024,
        );

        // 1. First import parses metadata once.
        final first = await store.importFile(epubInfo.path, const []);
        expect(first, isNotNull);
        expect(first!.fileHash, epubInfo.sha256Hex);
        expect(store.metadataParseCount, 1);

        // Attach bookmark & progress to simulate existing user data.
        final enriched = first.copyWith(
          isFavorite: true,
          collections: const ['我的收藏'],
          progress: 0.42,
          currentChapterIndex: 2,
          currentPage: 5,
        );

        // 2. Duplicate import MUST skip metadata parsing completely (count stays 1).
        final dup = await store.importFile(epubInfo.path, [enriched]);
        expect(dup, isNotNull);
        expect(dup!.id, enriched.id);
        expect(dup.progress, 0.42);
        expect(dup.isFavorite, isTrue);
        expect(store.metadataParseCount, 1);

        // 3. Missing vault original is repaired on duplicate re-import without re-parsing.
        final vaultBookFile = File(enriched.filePath);
        expect(await vaultBookFile.exists(), isTrue);
        await vaultBookFile.delete();
        expect(await vaultBookFile.exists(), isFalse);

        final repaired = await store.importFile(epubInfo.path, [enriched]);
        expect(repaired?.id, enriched.id);
        expect(await vaultBookFile.exists(), isTrue);
        expect(
          await LibraryStore.computeFileSha256(vaultBookFile),
          epubInfo.sha256Hex,
        );
        expect(store.metadataParseCount, 1);

        // 4. Cancelled import throws ImportCancelledException and leaves no half-record.
        final txtInfo = await V160SyntheticCorpus.generateLargeTxt(
          corpusDir,
          chapters: 4,
          paragraphsPerChapter: 6,
        );
        final token = ImportCancelToken()..cancel();
        await expectLater(
          store.importFileStreamed(
            txtInfo.path,
            [enriched],
            cancelToken: token,
          ),
          throwsA(isA<ImportCancelledException>()),
        );
        final booksDir = Directory(p.join(vaultDir.path, 'books'));
        final leftoverTxt = booksDir
            .listSync()
            .where((e) => e.path.endsWith('.txt'))
            .toList();
        expect(leftoverTxt, isEmpty);

        // 5. Concurrent import of same file coalesces cleanly.
        final results = await Future.wait([
          store.importFile(txtInfo.path, [enriched]),
          store.importFile(txtInfo.path, [enriched]),
        ]);
        expect(results[0], isNotNull);
        expect(results[1]?.id, results[0]?.id);
      } finally {
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
  );

  test(
    'P2 LazyReflowableBook TXT matches eager parse, bounds LRU cache, and searches uncached chapters',
    () async {
      final root = await Directory.systemTemp.createTemp('lumina_p2_lazy_txt_');
      try {
        final txtInfo = await V160SyntheticCorpus.generateLargeTxt(
          root,
          chapters: 12,
          paragraphsPerChapter: 14,
        );

        final eagerTxt = TxtParser.parse(
          await File(txtInfo.path).readAsBytes(),
          fallbackTitle: 'TXT Test',
        );
        final lazyTxt = await LazyReflowableBook.openFile(
          path: txtInfo.path,
          format: BookFormat.txt,
          fallbackTitle: 'TXT Test',
          maxCachedChapters: 3,
        );
        expect(lazyTxt.capability, FormatReadCapability.randomChapterRead);
        expect(lazyTxt.chapterCount, eagerTxt.chapters.length);
        expect(lazyTxt.chapterLoadCount, 0);

        final ch0 = await lazyTxt.loadChapter(0);
        final chLast = await lazyTxt.loadChapter(lazyTxt.chapterCount - 1);
        expect(lazyTxt.chapterLoadCount, 2);
        expect(ch0.title, eagerTxt.chapters.first.title);
        expect(ch0.blocks.length, eagerTxt.chapters.first.blocks.length);
        expect(ch0.blocks[1].text, eagerTxt.chapters.first.blocks[1].text);
        expect(chLast.blocks.length, eagerTxt.chapters.last.blocks.length);

        await lazyTxt.loadChapter(2);
        await lazyTxt.loadChapter(3);
        await lazyTxt.loadChapter(4);
        expect(lazyTxt.cachedChapterCount, lessThanOrEqualTo(3));

        final txtHits = <LazySearchHit>[];
        await for (final batch in lazyTxt.searchAcrossChapters(
          'LUMINA_NEEDLE_',
        )) {
          txtHits.addAll(batch);
        }
        expect(txtHits, isNotEmpty);
        expect(txtHits.first.hit.chapter, 10);

        final cancelToken = SearchCancelToken()..cancel();
        final cancelledHits = <LazySearchHit>[];
        await for (final batch in lazyTxt.searchAcrossChapters(
          '观测站',
          token: cancelToken,
        )) {
          cancelledHits.addAll(batch);
        }
        expect(cancelledHits, isEmpty);
        await lazyTxt.close();
      } finally {
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
  );

  test(
    'P2 LazyReflowableBook EPUB matches eager parse, preserves illustrations, and searches uncached chapters',
    () async {
      final root = await Directory.systemTemp.createTemp('lumina_p2_lazy_epub_');
      try {
        final epubInfo = await V160SyntheticCorpus.generateDenseEpub(
          root,
          chapters: 8,
          imagesPerChapter: 2,
          imageBytesEach: 4 * 1024,
        );

        final eagerEpub = EpubParser.parse(
          await File(epubInfo.path).readAsBytes(),
          fallbackTitle: 'EPUB Test',
        );
        final lazyEpub = await LazyReflowableBook.openFile(
          path: epubInfo.path,
          format: BookFormat.epub,
          fallbackTitle: 'EPUB Test',
          maxCachedChapters: 3,
        );
        expect(lazyEpub.capability, FormatReadCapability.randomChapterRead);
        expect(lazyEpub.chapterCount, eagerEpub.chapters.length);
        expect(lazyEpub.chapterLoadCount, 0);

        final epubCh = await lazyEpub.loadChapter(3);
        expect(lazyEpub.chapterLoadCount, 1);
        expect(epubCh.blocks.length, eagerEpub.chapters[3].blocks.length);
        final imgBlocks = epubCh.blocks
            .where((b) => b.imageBytes != null)
            .toList();
        expect(imgBlocks.length, 2);
        expect(imgBlocks.first.caption, contains('彩插'));

        final epubHits = <LazySearchHit>[];
        await for (final batch in lazyEpub.searchAcrossChapters(
          'EPUB_NEEDLE_TARGET_',
        )) {
          epubHits.addAll(batch);
        }
        expect(epubHits, isNotEmpty);
        expect(epubHits.first.hit.chapter, 6);
        await lazyEpub.close();
      } finally {
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
  );
}
