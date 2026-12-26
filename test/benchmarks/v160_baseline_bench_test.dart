import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/parsers/comic_parser.dart';
import 'package:lumina_read/core/parsers/epub_parser.dart';
import 'package:lumina_read/core/parsers/txt_fb2_parser.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/reader/reading_progress.dart';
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
        final store = LibraryStore(directory: vaultDir);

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

        // 3. Large TXT open/parse + search latency
        final txtOpenMs = <int>[];
        final txtSearchMs = <int>[];
        final txtBytes = await File(txtInfo.path).readAsBytes();
        for (var r = 0; r < rounds; r++) {
          final sw = Stopwatch()..start();
          final parsed = TxtParser.parse(txtBytes, fallbackTitle: 'Large TXT');
          sw.stop();
          expect(parsed.chapters.length, greaterThanOrEqualTo(12));
          txtOpenMs.add(sw.elapsedMilliseconds);

          final swS = Stopwatch()..start();
          var hits = 0;
          for (final ch in parsed.chapters) {
            for (final b in ch.blocks) {
              if (b.text.contains('LUMINA_NEEDLE_')) hits++;
            }
          }
          swS.stop();
          expect(hits, greaterThanOrEqualTo(1));
          txtSearchMs.add(swS.elapsedMilliseconds);
        }

        // 4. Dense EPUB open/parse latency
        final epubOpenMs = <int>[];
        final epubBytes = await File(epubInfo.path).readAsBytes();
        for (var r = 0; r < rounds; r++) {
          final sw = Stopwatch()..start();
          final parsed = EpubParser.parse(
            epubBytes,
            fallbackTitle: 'Dense EPUB',
          );
          sw.stop();
          expect(parsed.chapters.length, greaterThanOrEqualTo(6));
          epubOpenMs.add(sw.elapsedMilliseconds);
        }

        // 5. Large CBZ open + first page + jump to end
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
        }

        // 6. Write amplification: 100 page turns on 1, 100, and 1000 books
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

          var current = books;
          var writes = 0;
          var totalBytes = 0;
          final progressTracker = ReadingProgress(() async {});
          final sw = Stopwatch()..start();
          for (var turn = 1; turn <= 100; turn++) {
            current = progressTracker.record(
              current,
              bookId: current.first.id,
              progress: turn / 100.0,
              currentPage: turn,
            );
            // Simulate checkpoint flush every 5 turns (20 flushes per 100 turns)
            if (turn % 5 == 0) {
              final encoded = jsonEncode(
                current.map((b) => b.toJson()).toList(),
              );
              totalBytes += utf8.encode(encoded).length;
              await subStore.saveBooks(current);
              progressTracker.markSaved();
              writes++;
            }
          }
          sw.stop();
          writeStats[bookCount] = (
            writes: writes,
            totalBytes: totalBytes,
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
