import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/storage/library_backup_service.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/reading_progress_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'benchmarks/v160_synthetic_corpus.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'P5 exports sanitized full backup, inspects read-only, restores to empty & different root, and is idempotent on repeat',
    () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('lumina_p5_full_');
      try {
        final srcVault = await Directory('${root.path}/src_vault').create();
        final corpusDir = await Directory('${root.path}/corpus').create();
        final srcStore = LibraryStore(directory: srcVault);

        // 1. Seed source vault with TXT + EPUB + progress + bookmark + wallpaper + credentialed source
        final txtInfo = await V160SyntheticCorpus.generateLargeTxt(
          corpusDir,
          chapters: 4,
          paragraphsPerChapter: 5,
        );
        final book = await srcStore.importFile(txtInfo.path, const []);
        expect(book, isNotNull);

        final bookWithBm = book!.copyWith(
          isFavorite: true,
          collections: const ['我的收藏'],
          bookmarks: [
            BookmarkEntry(
              id: 'bm_1',
              chapterIndex: 2,
              pageIndex: 4,
              label: '第3章',
              excerpt: '测试摘录',
              createdAt: DateTime(2026, 6, 1),
              location: ReadingLocation(
                kind: LocationKind.text,
                revision: book.fileHash,
                chapterKey: 'ch_2',
                block: 3,
                offset: 10,
                context: '测试摘录',
              ),
            ),
          ],
        );
        await srcStore.saveBooks([bookWithBm]);
        await srcStore.saveProgressBatch({
          book.id: ReadingProgressRecord(
            bookId: book.id,
            progress: 0.65,
            currentChapterIndex: 2,
            currentPage: 7,
            chapterTitle: '第3章',
            location: ReadingLocation(
              kind: LocationKind.text,
              revision: book.fileHash,
              chapterKey: 'ch_2',
              block: 5,
              offset: 4,
            ),
            lastOpenedAt: DateTime(2026, 6, 2, 10, 0),
            updatedAtMicros: DateTime(2026, 6, 2, 10, 0).microsecondsSinceEpoch,
          ),
        });

        final wpPath = await srcStore.saveWallpaperBytes(
          V160SyntheticCorpus.buildValidPng(),
          'wall.png',
        );
        await srcStore.saveSettings(
          ReaderSettings(fontSize: 21, customBackgroundPath: wpPath),
        );
        await srcStore.saveBookSources([
          const BookSource(
            id: 'secret_src',
            name: '私有书源',
            description: '含凭据',
            type: BookSourceType.legadoJs,
            baseUrl: 'https://manga.example.invalid/?token=TOPSECRET&lang=zh',
            searchUrlTemplate:
                'https://manga.example.invalid/s?q={query}&api_key=XYZ',
            cookieHeader: 'session=SENSITIVE_COOKIE',
            authUsername: 'alice',
            authPassword: 'super_secret_password',
          ),
        ]);

        // 2. Export backup
        final backupPath = p.join(root.path, 'library_backup.lrbak');
        final srcBackup = LibraryBackupService(srcStore);
        final exp = await srcBackup.exportBackup(outputPath: backupPath);
        expect(exp.bookCount, 1);
        expect(exp.packedOriginalCount, 1);
        expect(exp.reauthRequiredSources, isNotEmpty);

        // Verify NO secrets exist anywhere in the archive JSON
        final rawArchive = ZipDecoder().decodeBytes(
          await File(backupPath).readAsBytes(),
        );
        final sourcesJson = String.fromCharCodes(
          rawArchive.findFile('data/sources_sanitized.json')!.content
              as List<int>,
        );
        expect(sourcesJson, isNot(contains('SENSITIVE_COOKIE')));
        expect(sourcesJson, isNot(contains('super_secret_password')));
        expect(sourcesJson, isNot(contains('TOPSECRET')));
        expect(sourcesJson, isNot(contains('api_key=XYZ')));

        // 3. Restore to a BRAND-NEW vault at a different root path
        final dstVault = await Directory('${root.path}/dst_vault_new').create();
        final dstStore = LibraryStore(directory: dstVault);
        final dstBackup = LibraryBackupService(dstStore);

        final preflight = await dstBackup.inspectBackup(backupPath);
        expect(preflight.totalBooksInBackup, 1);
        expect(preflight.newBookIds, [book.id]);
        expect(preflight.reauthRequiredSources, isNotEmpty);

        final res1 = await dstBackup.restoreBackup(backupPath: backupPath);
        expect(res1.success, isTrue);
        expect(res1.addedBooks, 1);
        expect(res1.restoredSources, 1);
        expect(res1.restoredSettings, isTrue);

        final restoredBooks = await dstStore.loadBooks();
        expect(restoredBooks.length, 1);
        final rb = restoredBooks.single;
        expect(rb.id, book.id);
        expect(rb.fileHash, book.fileHash);
        expect(rb.currentPage, 7);
        expect(rb.bookmarks.length, 1);
        expect(p.isWithin(dstVault.path, rb.filePath), isTrue);
        expect(await File(rb.filePath).exists(), isTrue);

        // 4. Advance local progress, then REPEAT restore with keepNewer ->
        //    must NOT duplicate book, duplicate bookmark, or overwrite newer progress!
        await dstStore.saveProgressBatch({
          rb.id: ReadingProgressRecord(
            bookId: rb.id,
            progress: 0.92,
            currentChapterIndex: 3,
            currentPage: 15,
            lastOpenedAt: DateTime(2026, 6, 5, 12, 0),
            updatedAtMicros: DateTime(2026, 6, 5, 12, 0).microsecondsSinceEpoch,
          ),
        });
        final res2 = await dstBackup.restoreBackup(
          backupPath: backupPath,
          policy: RestoreConflictPolicy.keepNewer,
        );
        expect(res2.success, isTrue);
        final afterRepeat = await dstStore.loadBooks();
        expect(afterRepeat.length, 1);
        expect(afterRepeat.single.bookmarks.length, 1);
        expect(afterRepeat.single.currentPage, 15);
      } finally {
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
  );

  test(
    'P5 fault injection: tampered archive & cancelled restore keep existing library intact; rescan rebinds by hash & flags name conflicts',
    () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('lumina_p5_fault_');
      try {
        final vault = await Directory('${root.path}/vault').create();
        final scanDir = await Directory('${root.path}/scan').create();
        final store = LibraryStore(directory: vault);
        final backup = LibraryBackupService(store);

        final txtInfo = await V160SyntheticCorpus.generateLargeTxt(
          root,
          chapters: 3,
          paragraphsPerChapter: 4,
        );
        final book = (await store.importFile(txtInfo.path, const []))!;
        await store.saveBooks([book]);

        // Export valid backup, then tamper with its library_index.json -> SHA-256 mismatch!
        final validBak = p.join(root.path, 'valid.lrbak');
        await backup.exportBackup(outputPath: validBak);

        final tamperedBak = p.join(root.path, 'tampered.lrbak');
        final decoded = ZipDecoder().decodeBytes(
          await File(validBak).readAsBytes(),
        );
        final tamperedArchive = Archive();
        for (final f in decoded.files) {
          if (f.name == 'data/library_index.json') {
            final bad = Uint8List.fromList('[]'.codeUnits);
            tamperedArchive.addFile(ArchiveFile(f.name, bad.length, bad));
          } else {
            tamperedArchive.addFile(f);
          }
        }
        await File(tamperedBak).writeAsBytes(
          ZipEncoder().encode(tamperedArchive),
          flush: true,
        );

        final badRes = await backup.restoreBackup(backupPath: tamperedBak);
        expect(badRes.success, isFalse);
        expect(badRes.errorMessage, contains('SHA-256'));
        // Original library untouched!
        expect((await store.loadBooks()).length, 1);

        // Cancelled restore leaves original library untouched
        final cancelToken = BackupCancelToken()..cancel();
        final cancelRes = await backup.restoreBackup(
          backupPath: validBak,
          cancelToken: cancelToken,
        );
        expect(cancelRes.success, isFalse);
        expect(cancelRes.cancelled, isTrue);
        expect((await store.loadBooks()).length, 1);

        // Rescan & Rebind: delete vault original file (record stays intact!),
        // put same-name DIFFERENT-content file -> must ask confirmation, NOT silently overwrite!
        final originalFile = File(book.filePath);
        await originalFile.delete();
        expect(await originalFile.exists(), isFalse);

        final imposter = File(p.join(scanDir.path, p.basename(book.filePath)));
        await imposter.writeAsString('第1章 不同的内容\n这不是原书。', flush: true);

        final rescan1 = await backup.rescanAndRebind(scanDir);
        expect(rescan1.reboundBookIds, isEmpty);
        expect(rescan1.pendingConfirmation.length, 1);
        expect(rescan1.stillMissingBookIds, [book.id]);

        // Put genuine matching content under a DIFFERENT filename -> hash match rebinds automatically!
        final movedCopy = File(p.join(scanDir.path, 'renamed_elsewhere.txt'));
        await File(txtInfo.path).copy(movedCopy.path);
        final rescan2 = await backup.rescanAndRebind(scanDir);
        expect(rescan2.reboundBookIds, [book.id]);
        expect(await originalFile.exists(), isTrue);
        expect(
          await LibraryStore.computeFileSha256(originalFile),
          book.fileHash,
        );
      } finally {
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
  );
}
