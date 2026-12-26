import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/parsers/comic_parser.dart';
import 'package:lumina_read/core/parsers/lazy_reflowable_book.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/reading_progress_store.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'v160_synthetic_corpus.dart';

int _medianInt(List<int> values) {
  final sorted = [...values]..sort();
  return sorted[sorted.length ~/ 2];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final runFull300Mb = Platform.environment['LUMINA_BENCH_FULL_300MB'] == '1';
  final runBench = Platform.environment['LUMINA_RUN_BENCH'] == '1';

  test(
    'P1 reproducible performance benchmark (corpus + import + parse + 100-turn writes + 1000-book filter)',
    () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('lumina_p1_bench_');
      try {
        final corpusDir = await Directory('${root.path}/corpus').create();
        final vaultDir = await Directory('${root.path}/vault').create();

        // 1. Build deterministic corpus
        final txtInfo = await V160SyntheticCorpus.generateLargeTxt(
          corpusDir,
          chapters: runBench ? 60 : 12,
          paragraphsPerChapter: runBench ? 36 : 10,
        );
        final epubInfo = await V160SyntheticCorpus.generateDenseEpub(
          corpusDir,
          chapters: runBench ? 20 : 6,
          imagesPerChapter: runBench ? 2 : 1,
          imageBytesEach: runBench ? 64 * 1024 : 8 * 1024,
        );
        final cbzMb = runFull300Mb ? 300 : (runBench ? 32 : 2);
        final cbzPages = runFull300Mb ? 301 : (runBench ? 65 : 11);
        final cbzInfo = await V160SyntheticCorpus.generateLargeCbz(
          corpusDir,
          totalMegabytes: cbzMb,
          pageCount: cbzPages,
        );
        final sourcePackInfo = await V160SyntheticCorpus.generateLargeSourcePack(
          corpusDir,
          count: 200,
        );

        // ignore: avoid_print
        print('=== P1 CORPUS MANIFEST ===');
        // ignore: avoid_print
        print(txtInfo);
        // ignore: avoid_print
        print(epubInfo);
        // ignore: avoid_print
        print(cbzInfo);
        // ignore: avoid_print
        print(sourcePackInfo);

        final rounds = runBench ? 3 : 1;

        // 2. Import + duplicate re-import latency
        final importFirstMs = <int>[];
        final importDupMs = <int>[];
        BookItem? importedEpub;
        for (var r = 0; r < rounds; r++) {
          final roundVault = await Directory(
            '${root.path}/vault_imp_$r',
          ).create();
          final roundStore = LibraryStore(directory: roundVault);
          final sw1 = Stopwatch()..start();
          final book = await roundStore.importFile(epubInfo.path, const []);
          sw1.stop();
          expect(book, isNotNull);
          importedEpub = book;
          importFirstMs.add(sw1.elapsedMilliseconds);

          final sw2 = Stopwatch()..start();
          final dup = await roundStore.importFile(epubInfo.path, [book!]);
          sw2.stop();
          expect(dup?.id, book.id);
          importDupMs.add(sw2.elapsedMilliseconds);
        }
        expect(importedEpub, isNotNull);

        // 3. Large TXT lazy open + first chapter + cross-chapter search latency
        final txtOpenMs = <int>[];
        final txtSearchMs = <int>[];
        for (var r = 0; r < rounds; r++) {
          final sw = Stopwatch()..start();
          final lazy = await LazyReflowableBook.openFile(
            path: txtInfo.path,
            format: BookFormat.txt,
            fallbackTitle: 'Large TXT',
          );
          final ch0 = await lazy.loadChapter(0);
          sw.stop();
          expect(lazy.chapterCount, greaterThanOrEqualTo(12));
          expect(ch0.blocks, isNotEmpty);
          txtOpenMs.add(sw.elapsedMilliseconds);

          final swS = Stopwatch()..start();
          var hits = 0;
          await for (final batch in lazy.searchAcrossChapters(
            'LUMINA_NEEDLE_',
          )) {
            hits += batch.length;
          }
          swS.stop();
          if (runBench) {
            expect(hits, greaterThanOrEqualTo(1));
          }
          txtSearchMs.add(swS.elapsedMilliseconds);
          await lazy.close();
        }

        // 4. Dense EPUB lazy open + first chapter latency
        final epubOpenMs = <int>[];
        for (var r = 0; r < rounds; r++) {
          final sw = Stopwatch()..start();
          final lazy = await LazyReflowableBook.openFile(
            path: epubInfo.path,
            format: BookFormat.epub,
            fallbackTitle: 'Dense EPUB',
          );
          final ch0 = await lazy.loadChapter(0);
          sw.stop();
          expect(lazy.chapterCount, greaterThanOrEqualTo(6));
          expect(ch0.blocks, isNotEmpty);
          epubOpenMs.add(sw.elapsedMilliseconds);
          await lazy.close();
        }

        // 5. Large CBZ on-demand open + first page + jump to end + dispose
        final cbzOpenMs = <int>[];
        for (var r = 0; r < rounds; r++) {
          final sw = Stopwatch()..start();
          final comic = await ComicArchiveBook.parseFile(
            cbzInfo.path,
            fallbackTitle: 'Large CBZ',
          );
          final first = comic.pageBytes(0);
          final last = comic.pageBytes(comic.pageCount - 1);
          sw.stop();
          expect(first, isNotNull);
          expect(last, isNotNull);
          cbzOpenMs.add(sw.elapsedMilliseconds);
          await comic.dispose();
        }

        // 6. Write amplification: 100 page turns on 1, 100, and 1000 books
        //    using P4 separated ReadingProgressStore
        final writeStats = <int, ({int writes, int totalBytes, int elapsedMs})>{};
        for (final bookCount in [1, 100, 1000]) {
          final books = V160SyntheticCorpus.generateLibraryBooks(
            count: bookCount,
            vaultDir: vaultDir.path,
          );
          final subVault = await Directory(
            '${root.path}/vault_w_$bookCount',
          ).create();
          final subStore = LibraryStore(directory: subVault);
          await subStore.saveBooks(books);

          final target = books.first;
          final sw = Stopwatch()..start();
          for (var turn = 1; turn <= 100; turn++) {
            if (turn % 5 == 0) {
              await subStore.saveProgressBatch({
                target.id: ReadingProgressRecord(
                  bookId: target.id,
                  progress: turn / 100.0,
                  currentChapterIndex: turn ~/ 10,
                  currentPage: turn,
                  lastOpenedAt: DateTime.now(),
                  updatedAtMicros:
                      DateTime.now().microsecondsSinceEpoch + turn,
                ),
              });
            }
          }
          sw.stop();
          writeStats[bookCount] = (
            writes: subStore.progressStore.writeCount,
            totalBytes: subStore.progressStore.totalWriteBytes,
            elapsedMs: sw.elapsedMilliseconds,
          );
        }

        // 7. 1,000-book library filter + lastReadBook cost
        final thousand = V160SyntheticCorpus.generateLibraryBooks(count: 1000);
        final state = LibraryState(
          books: thousand,
          isLoading: false,
          searchQuery: 'EPUB',
        );
        final filterSw = Stopwatch()..start();
        for (var i = 0; i < 100; i++) {
          final res = state.filteredBooks;
          final last = state.lastReadBook;
          expect(res.length, 200);
          expect(last, isNotNull);
        }
        filterSw.stop();

        final rssMb = (ProcessInfo.currentRss / (1024 * 1024)).toStringAsFixed(1);
        final maxRssMb = (ProcessInfo.maxRss / (1024 * 1024)).toStringAsFixed(1);

        // ignore: avoid_print
        print('=== P1 METRICS (rounds=$rounds, cbz=${cbzMb}MB) ===');
        // ignore: avoid_print
        print('import_epub_first_ms: median=${_medianInt(importFirstMs)} raw=$importFirstMs');
        // ignore: avoid_print
        print('import_epub_dup_ms: median=${_medianInt(importDupMs)} raw=$importDupMs');
        // ignore: avoid_print
        print('txt_open_parse_ms: median=${_medianInt(txtOpenMs)} raw=$txtOpenMs');
        // ignore: avoid_print
        print('txt_search_ms: median=${_medianInt(txtSearchMs)} raw=$txtSearchMs');
        // ignore: avoid_print
        print('epub_open_parse_ms: median=${_medianInt(epubOpenMs)} raw=$epubOpenMs');
        // ignore: avoid_print
        print('cbz_${cbzMb}mb_open_first_last_ms: median=${_medianInt(cbzOpenMs)} raw=$cbzOpenMs');
        for (final e in writeStats.entries) {
          // ignore: avoid_print
          print(
            'writes_100turns_${e.key}books: flushes=${e.value.writes}, totalBytes=${e.value.totalBytes}, elapsedMs=${e.value.elapsedMs}',
          );
        }
        // ignore: avoid_print
        print('shelf_1000books_100x_filter_lastRead_ms: ${filterSw.elapsedMilliseconds}');
        // ignore: avoid_print
        print('process_rss_mb: current=$rssMb, max=$maxRssMb');
      } finally {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
