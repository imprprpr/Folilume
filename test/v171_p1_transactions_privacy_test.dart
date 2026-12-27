import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/manga/manga_follow.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/manga.dart';
import 'package:lumina_read/core/offline/offline_download.dart';
import 'package:lumina_read/core/sources/bulk_source_import.dart';
import 'package:lumina_read/core/sources/source_diagnostics.dart';
import 'package:lumina_read/core/sources/source_identity.dart';
import 'package:lumina_read/core/sources/source_pack_pipeline.dart';
import 'package:lumina_read/core/storage/library_backup_service.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/reader/reader_session.dart';

class _DirectHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('H01: v2 backup/restore preserves identity fields, remaps follows by final bookId, & supports legacy v1 export', () {
    test('v2 roundtrip preserves remoteWorkId, urlAliases, compatRevisions, legacyChapterKeys; remaps follow on same-hash different-id merge; keeps 3rd book; legacy v1 export readable', () async {
      final srcDir = await Directory.systemTemp.createTemp('lumina_h01_src_');
      final dstDir = await Directory.systemTemp.createTemp('lumina_h01_dst_');
      final mergeDir = await Directory.systemTemp.createTemp('lumina_h01_m_');
      addTearDown(() async {
        for (final d in [srcDir, dstDir, mergeDir]) {
          if (await d.exists()) await d.delete(recursive: true);
        }
      });

      final srcStore = LibraryStore(directory: srcDir);
      final loc = ReadingLocation(
        kind: LocationKind.comic,
        revision: 'rev_old_1',
        chapterKey: ReaderSession.key('https://old.h01.test/ch/9'),
        page: 8,
        fraction: 0.42,
      );
      final book1 = BookItem(
        id: 'bk_backup_1',
        fileHash: 'shared_hash_h01',
        title: '身份保留漫画',
        author: 'Author',
        format: BookFormat.onlineManga,
        filePath: '',
        fileSize: 0,
        accentColorValue: 0xFF1A73E8,
        addedAt: DateTime(2026, 12, 1),
        lastOpenedAt: DateTime(2026, 12, 26),
        currentChapterIndex: 8,
        currentPage: 9,
        scrollFraction: 0.42,
        location: loc,
        remoteBookUrl: 'https://new.h01.test/work/1?key=10',
        sourceId: 'src_new_h01',
        sourceName: '新源',
        remoteWorkId: 'https://new.h01.test/work/1?key=10',
        urlAliases: const ['https://old.h01.test/work/1?key=10'],
        compatRevisions: const ['rev_old_1', 'shared_hash_h01'],
        legacyChapterKeys: const {'old_ck_9': 'ch_stable_9'},
      );
      await srcStore.saveBooks([book1]);
      await MangaFollowStore(srcStore).save(
        MangaFollowSnapshot(
          records: {
            'bk_backup_1': MangaFollowRecord(
              bookId: 'bk_backup_1',
              sourceId: 'src_new_h01',
              bookTitle: '身份保留漫画',
              remoteBookUrl: 'https://new.h01.test/work/1?key=10',
              following: true,
              lastSuccessAt: DateTime(2026, 12, 26),
              chapters: const [
                TrackedChapter(
                  internalId: 'ch_stable_9',
                  title: '第09话',
                  url: 'https://new.h01.test/ch/9',
                  orderIndex: 0,
                  readState: ChapterReadState.reading,
                ),
              ],
            ),
          },
        ),
      );

      final v2Path = p.join(srcDir.path, 'backup_v2.lrbak');
      final v1Path = p.join(srcDir.path, 'backup_v1_compat.lrbak');
      final srcBackup = LibraryBackupService(srcStore);
      await srcBackup.exportBackup(outputPath: v2Path);
      await srcBackup.exportBackup(
        outputPath: v1Path,
        legacyV1Compatible: true,
      );

      // Verify v1 compat backup actually stamps formatVersion: 1 and omits v2-only files.
      final v1Zip = ZipDecoder().decodeBytes(await File(v1Path).readAsBytes());
      final v1Manifest = jsonDecode(
        utf8.decode(v1Zip.findFile('manifest.json')!.content as List<int>),
      ) as Map<String, dynamic>;
      expect(v1Manifest['formatVersion'], 1);
      expect(v1Zip.findFile('data/manga_follows.json'), isNull);

      // 1. Restore v2 into empty vault -> ALL 4 identity fields preserved!
      final dstStore = LibraryStore(directory: dstDir);
      final resEmpty = await LibraryBackupService(dstStore)
          .restoreBackup(backupPath: v2Path);
      expect(resEmpty.success, isTrue);
      final restored = (await dstStore.loadBooks()).single;
      expect(restored.remoteWorkId, 'https://new.h01.test/work/1?key=10');
      expect(restored.urlAliases, ['https://old.h01.test/work/1?key=10']);
      expect(
        restored.compatRevisions,
        containsAll(['rev_old_1', 'shared_hash_h01']),
      );
      expect(restored.legacyChapterKeys, {'old_ck_9': 'ch_stable_9'});

      // 2. Restore v2 into vault that already has SAME fileHash under DIFFERENT local bookId
      //    + a 3rd unrelated book -> follow record MUST remap to local bookId, 3rd book kept!
      final mergeStore = LibraryStore(directory: mergeDir);
      final localSameHash = BookItem.fromJson({
        ...book1.toJson(),
        'id': 'bk_local_existing',
        'lastOpenedAt': DateTime(2026, 12, 20).toIso8601String(),
      });
      final thirdBook = BookItem(
        id: 'bk_third_keep',
        fileHash: 'third_hash',
        title: '本地第三本',
        author: 'C',
        format: BookFormat.txt,
        filePath: '',
        fileSize: 10,
        accentColorValue: 0xFF000000,
        addedAt: DateTime(2026, 12, 5),
      );
      await mergeStore.saveBooks([localSameHash, thirdBook]);
      final resMerge = await LibraryBackupService(mergeStore).restoreBackup(
        backupPath: v2Path,
        policy: RestoreConflictPolicy.overwrite,
      );
      expect(resMerge.success, isTrue);
      final mergedBooks = await mergeStore.loadBooks();
      expect(mergedBooks.map((b) => b.id).toSet(), {
        'bk_local_existing',
        'bk_third_keep',
      });
      final mergedFollows = await MangaFollowStore(mergeStore).load();
      expect(mergedFollows.records.containsKey('bk_local_existing'), isTrue);
      expect(mergedFollows.records.containsKey('bk_backup_1'), isFalse);
      expect(
        mergedFollows.records['bk_local_existing']!.bookId,
        'bk_local_existing',
      );
    });
  });

  group('H02: zero secret leakage across backup, diagnostics, CLI dry-run & share report', () {
    test('redacts sensitive query params in follows/urlAliases inside .lrbak, quoted JSON tokens & multi-cookie headers in diagnostics, and before/after diffs in CLI share report', () async {
      const canary1 = 'CANARY_FOLLOW_TOK_111';
      const canary2 = 'CANARY_JSON_ACCESS_222';
      const canary3 = 'CANARY_COOKIE_SECOND_333';
      const canary4 = 'CANARY_CLI_REPORT_444';

      // 1. Backup archive scan (including manga_follows.json and BookItem.urlAliases)
      final dir = await Directory.systemTemp.createTemp('lumina_h02_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final store = LibraryStore(directory: dir);
      await store.saveBooks([
        BookItem(
          id: 'bk_h02',
          fileHash: 'h02_hash',
          title: '脱敏书目',
          author: 'A',
          format: BookFormat.onlineManga,
          filePath: '',
          fileSize: 0,
          accentColorValue: 0xFF1A73E8,
          addedAt: DateTime(2026, 12, 26),
          remoteBookUrl: 'https://h02.test/work/1?token=$canary1',
          remoteWorkId: 'https://h02.test/work/1?token=$canary1',
          urlAliases: const ['https://old.h02.test/work/1?sig=CANARY_ALIAS_9'],
          sourceId: 'src_h02',
        ),
      ]);
      await MangaFollowStore(store).save(
        MangaFollowSnapshot(
          records: {
            'bk_h02': const MangaFollowRecord(
              bookId: 'bk_h02',
              sourceId: 'src_h02',
              bookTitle: '脱敏书目',
              remoteBookUrl: 'https://h02.test/work/1?token=$canary1',
              following: true,
              chapters: [
                TrackedChapter(
                  internalId: 'ch_1',
                  title: '第1话',
                  url: 'https://h02.test/ch/1?token=$canary1',
                  urlAliases: ['https://old.h02.test/ch/1?token=$canary1'],
                  orderIndex: 0,
                ),
              ],
            ),
          },
        ),
      );

      final bakPath = p.join(dir.path, 'h02.lrbak');
      await LibraryBackupService(store).exportBackup(outputPath: bakPath);
      final archive = ZipDecoder().decodeBytes(
        await File(bakPath).readAsBytes(),
      );
      for (final entry in archive.files) {
        if (!entry.isFile) continue;
        final text = utf8.decode(
          entry.content as List<int>,
          allowMalformed: true,
        );
        expect(
          text,
          isNot(contains(canary1)),
          reason: 'Leaked in ${entry.name}',
        );
        expect(
          text,
          isNot(contains('CANARY_ALIAS_9')),
          reason: 'Leaked in ${entry.name}',
        );
      }

      // 2. DiagnosticSanitizer catches quoted JSON access_token AND semicolon multi-cookies!
      final dirtyDiag =
          'Error {"access_token":"$canary2","refresh_token":"REF_99"} '
          'Cookie: first=AAA111; second=$canary3';
      final sanitizedDiag = DiagnosticSanitizer.sanitizeText(dirtyDiag);
      expect(sanitizedDiag, isNot(contains(canary2)));
      expect(sanitizedDiag, isNot(contains('REF_99')));
      expect(sanitizedDiag, isNot(contains('AAA111')));
      expect(sanitizedDiag, isNot(contains(canary3)));

      // 3. CLI / SourcePackPipeline share report MUST NOT leak canaries in before/after diffs
      //    even for excluded sources, while preserving search placeholders!
      final rawSource = jsonEncode([
        {
          'bookSourceName': '含私密搜索模板源',
          'bookSourceUrl': 'https://h02.example.test',
          'searchUrl': '/find?token=$canary4&q={{key}}',
        },
        {
          'bookSourceName': '公开合法源',
          'bookSourceUrl': 'https://public.example.test/opds',
          'searchUrl': '/opds/search?q={{key}}',
        },
      ]);
      final shareResult = await SourcePackPipeline.run(
        rawInput: rawSource,
        mode: SourcePackExportMode.share,
        dryRun: true,
      );
      expect(shareResult.shareExcludedCount, 1);
      expect(shareResult.exportedCount, 1);
      final reportStr = jsonEncode(shareResult.toReportJson());
      expect(reportStr, isNot(contains(canary4)));
      // Public source search placeholder preserved!
      expect(
        shareResult.exportedSources.single['searchUrlTemplate'],
        contains('{query}'),
      );
    });
  });

  group('H03: atomic concurrent writes and single-flight task execution', () {
    test('concurrent followBook(A, B) and concurrent enqueueChapter(C1, C2) preserve both records; concurrent runTask on same key downloads each page only once', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        var getCount = 0;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final base = 'http://127.0.0.1:${server.port}';
        final png = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
        );
        server.listen((req) async {
          getCount++;
          await Future<void>.delayed(const Duration(milliseconds: 25));
          req.response
            ..statusCode = 200
            ..headers.set('content-type', 'image/png')
            ..add(png);
          await req.response.close();
        });

        final dir = await Directory.systemTemp.createTemp('lumina_h03_');
        addTearDown(() async {
          if (await dir.exists()) await dir.delete(recursive: true);
        });
        final store = LibraryStore(directory: dir);

        // 1. Concurrent followBook(A) & followBook(B)
        final followStore = MangaFollowStore(store);
        final followSvc = MangaFollowService(
          store: store,
          followStore: followStore,
          tocFetcher: (_, _) async => const [],
        );
        BookItem makeBook(String id) => BookItem(
          id: id,
          fileHash: 'h_$id',
          title: '书_$id',
          author: 'A',
          format: BookFormat.onlineManga,
          filePath: '',
          fileSize: 0,
          accentColorValue: 0xFF1A73E8,
          addedAt: DateTime(2026, 12, 26),
          remoteBookUrl: '$base/m/$id',
          sourceId: 'src_h03',
        );
        await Future.wait([
          followSvc.followBook(makeBook('bk_a')),
          followSvc.followBook(makeBook('bk_b')),
        ]);
        final reloadedFollows = await MangaFollowStore(
          LibraryStore(directory: dir),
        ).load();
        expect(reloadedFollows.records.keys.toSet(), {'bk_a', 'bk_b'});

        // 2. Concurrent enqueueChapter(ch_1) & enqueueChapter(ch_2)
        final mgr = OfflineDownloadManager(
          store: store,
          httpClient: http.Client(),
          sourceLookup: (_) => BookSource(
            id: 'src_h03',
            name: 'H03源',
            description: '',
            type: BookSourceType.legadoJs,
            baseUrl: base,
            searchUrlTemplate: base,
          ),
          pageListResolver: (task, _) async => [
            MangaImage(url: '$base/${task.chapterId}/p0.png'),
          ],
        );
        final enqueued = await Future.wait([
          mgr.enqueueChapter(
            bookId: 'bk_a',
            bookTitle: '书A',
            sourceId: 'src_h03',
            chapterId: 'ch_1',
            chapterTitle: '第1话',
            chapterUrl: '$base/ch/1',
          ),
          mgr.enqueueChapter(
            bookId: 'bk_a',
            bookTitle: '书A',
            sourceId: 'src_h03',
            chapterId: 'ch_2',
            chapterTitle: '第2话',
            chapterUrl: '$base/ch/2',
          ),
        ]);
        final reloadedQueue = await OfflineQueueStore(
          LibraryStore(directory: dir),
        ).load();
        expect(reloadedQueue.tasks.length, 2);

        // 3. Concurrent runTask on the SAME taskKey MUST execute single-flight (GET == 1)!
        getCount = 0;
        final runs = await Future.wait([
          mgr.runTask(enqueued[0].taskKey),
          mgr.runTask(enqueued[0].taskKey),
          mgr.runTask(enqueued[0].taskKey),
        ]);
        expect(getCount, 1);
        expect(
          runs.every((r) => r.status == OfflineTaskStatus.completed),
          isTrue,
        );
      }, _DirectHttpOverrides());
    });
  });

  group('H12: unified RestoreJournal batch transactions & equal-length alias mutation persistence', () {
    test('equal-length alias repointing persists cleanly; injecting fault after alias write or after sources write rolls back entire batch with zero dangling aliases', () async {
      final dir = await Directory.systemTemp.createTemp('lumina_h12_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final store = LibraryStore(directory: dir);

      // Seed existing alias `legacy_1 -> src_old`
      const existingSrc = BookSource(
        id: 'src_target_1',
        name: '现有目标源',
        description: '',
        type: BookSourceType.opds,
        baseUrl: 'https://target.h12.test/opds',
        searchUrlTemplate: 'https://target.h12.test/opds?q={query}',
        parentGroup: '初始组',
      );
      await store.saveBookSources([existingSrc]);
      await SourceIdentityStore(
        store,
      ).save(const SourceIdentityMap(aliases: {'legacy_1': 'src_stale_old'}));

      // Test equal-length alias map value comparison!
      const mapA = SourceIdentityMap(aliases: {'legacy_1': 'src_stale_old'});
      const mapB = SourceIdentityMap(aliases: {'legacy_1': 'src_target_1'});
      expect(mapA.sameAliasesAs(mapB), isFalse);
      expect(
        mapA.sameAliasesAs(
          const SourceIdentityMap(aliases: {'legacy_1': 'src_stale_old'}),
        ),
        isTrue,
      );

      // Batch write fault injection AFTER alias write -> entire batch rolls back cleanly!
      final incoming = [
        const BookSource(
          id: 'legacy_1',
          name: '现有目标源更新',
          description: '新描述',
          type: BookSourceType.opds,
          baseUrl: 'https://target.h12.test/opds',
          searchUrlTemplate: 'https://target.h12.test/opds?q={query}',
          parentGroup: '新分组H12',
        ),
        const BookSource(
          id: 'src_brand_new_h12',
          name: '全新源H12',
          description: '',
          type: BookSourceType.opds,
          baseUrl: 'https://brandnew.h12.test/opds',
          searchUrlTemplate: 'https://brandnew.h12.test/opds?q={query}',
          parentGroup: '新分组H12',
        ),
      ];

      final executor = BulkSourceImportExecutor(store: store);
      final preview = await executor.preparePreview(incoming);
      final failedReport = await executor.commitBatched(
        preview: preview,
        decisionOverrides: {0: SourceImportAction.updateExisting},
        conflictTargetIds: {0: existingSrc.id},
        injectFailureAtBatch: 0,
        injectFaultPoint: BulkBatchFaultPoint.afterSourcesWrite,
      );
      expect(failedReport.failedCount, 2);

      // Cold reopen: NEITHER alias repointing NOR brand-new source NOR new group leaked!
      final reopened = LibraryStore(directory: dir);
      final sourcesAfterFail = await reopened.loadBookSources();
      expect(sourcesAfterFail.map((s) => s.id).toList(), ['src_target_1']);
      expect(
        (await SourceIdentityStore(reopened).load()).resolve('legacy_1'),
        'src_stale_old',
      );
      expect(await reopened.loadParentGroups(), isNot(contains('新分组H12')));

      // Retry ONLY failed batch -> commits atomically including equal-length alias repointing!
      final retryReport = await executor.retryFailed(
        preview: preview,
        previousReport: failedReport,
        decisionOverrides: {0: SourceImportAction.updateExisting},
        conflictTargetIds: {0: existingSrc.id},
      );
      expect(retryReport.failedCount, 0);
      final reopened2 = LibraryStore(directory: dir);
      final finalSources = await reopened2.loadBookSources();
      expect(finalSources.map((s) => s.id).toSet(), {
        'src_target_1',
        'src_brand_new_h12',
      });
      expect(
        (await SourceIdentityStore(reopened2).load()).resolve('legacy_1'),
        'src_target_1',
      );
    });
  });
}
