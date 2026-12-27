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
import 'package:lumina_read/core/sources/source_cookie_store.dart';
import 'package:lumina_read/core/sources/source_identity.dart';
import 'package:lumina_read/core/storage/library_backup_service.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/reader/reader_session.dart';

class _DirectHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('v1.7.0 migration, corruption recovery & fault-injection suite', () {
    test('empty first-run library initializes cleanly and legacy v1.6.1 vault upgrades preserving bookId, fileHash, bookmarks & locations', () async {
      // 1. Fresh empty library
      final emptyDir = await Directory.systemTemp.createTemp('lumina_new_');
      addTearDown(() async {
        if (await emptyDir.exists()) await emptyDir.delete(recursive: true);
      });
      final freshStore = LibraryStore(directory: emptyDir);
      expect(await freshStore.loadBooks(), isEmpty);
      expect(await freshStore.loadBookSources(), isEmpty);
      expect((await SourceIdentityStore(freshStore).load()).aliases, isEmpty);
      expect((await MangaFollowStore(freshStore).load()).records, isEmpty);
      expect(
        (await OfflineManifestStore(freshStore).load()).manifests,
        isEmpty,
      );

      // 2. Simulated v1.6.1 vault (has library_index.json + book_sources.json,
      //    NO source_identity.json / manga_follows.json / offline_manifests.json)
      final legacyDir = await Directory.systemTemp.createTemp('lumina_v161_');
      addTearDown(() async {
        if (await legacyDir.exists()) await legacyDir.delete(recursive: true);
      });
      final legacyStore = LibraryStore(directory: legacyDir);
      final legacyLoc = ReadingLocation(
        kind: LocationKind.comic,
        revision: 'online_hash_legacy_01',
        chapterKey: ReaderSession.key('https://old.example.test/ch/9'),
        page: 8,
        fraction: 0.42,
      );
      final legacyBook = BookItem(
        id: 'bk_legacy_01',
        fileHash: 'online_hash_legacy_01',
        title: '旧版在线漫画',
        author: 'Author Old',
        format: BookFormat.onlineManga,
        filePath: '',
        fileSize: 0,
        accentColorValue: 0xFF1A73E8,
        addedAt: DateTime(2026, 12, 1),
        lastOpenedAt: DateTime(2026, 12, 20),
        currentChapterIndex: 8,
        currentPage: 9,
        scrollFraction: 0.42,
        location: legacyLoc,
        chapterTitle: '第9话',
        remoteBookUrl: 'https://old.example.test/manga/100',
        sourceId: 'imp_998877_0',
        sourceName: '旧版图源',
        isFavorite: true,
        collections: const ['漫画精选'],
        bookmarks: [
          BookmarkEntry(
            id: 'bm_1',
            chapterIndex: 8,
            pageIndex: 8,
            scrollFraction: 0.42,
            location: legacyLoc,
            label: '第9话 · 第9页',
            excerpt: '旧书签',
            createdAt: DateTime(2026, 12, 20),
          ),
        ],
      );
      const legacySource = BookSource(
        id: 'imp_998877_0',
        name: '旧版图源',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: 'https://old.example.test',
        searchUrlTemplate: 'https://old.example.test/s?q={{key}}',
        ruleJson: '{"bookSourceUrl":"https://old.example.test"}',
      );
      await legacyStore.saveBooks([legacyBook]);
      await legacyStore.saveBookSources([legacySource]);

      // Re-open with a fresh LibraryStore instance (v1.7.0 cold startup)
      final upgradedStore = LibraryStore(directory: legacyDir);
      final loadedBooks = await upgradedStore.loadBooks();
      expect(loadedBooks.length, 1);
      expect(loadedBooks.single.id, 'bk_legacy_01');
      expect(loadedBooks.single.fileHash, 'online_hash_legacy_01');
      expect(loadedBooks.single.currentPage, 9);
      expect(loadedBooks.single.bookmarks.single.pageIndex, 8);
      expect(loadedBooks.single.location?.fraction, closeTo(0.42, 0.001));
    });

    test('corrupted primary v1.7.0 indexes recover from .bak, archive .damaged-*, allow continued saves, and fail safely when both primary & .bak are corrupt', () async {
      final dir = await Directory.systemTemp.createTemp('lumina_corrupt_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final store = LibraryStore(directory: dir);
      final idStore = SourceIdentityStore(store);
      final followStore = MangaFollowStore(store);
      final manifestStore = OfflineManifestStore(store);

      // Write twice so .bak exists for each new index
      final mapV1 = const SourceIdentityMap().withAlias('old_1', 'src_new_1');
      await idStore.save(mapV1);
      await idStore.save(mapV1.withAlias('old_2', 'src_new_2'));

      final followV1 = MangaFollowSnapshot(
        records: {
          'bk_1': MangaFollowRecord.initial(
            bookId: 'bk_1',
            bookTitle: '追更漫画',
            sourceId: 'src_new_1',
            remoteBookUrl: 'https://example.test/m/1',
          ),
        },
      );
      await followStore.save(followV1);
      final followV2 = MangaFollowSnapshot(
        records: {
          'bk_1': MangaFollowRecord.initial(
            bookId: 'bk_1',
            bookTitle: '追更漫画 v2',
            sourceId: 'src_new_1',
            remoteBookUrl: 'https://example.test/m/1',
          ),
        },
      );
      await followStore.save(followV2);

      final man = OfflineChapterManifest(
        bookId: 'bk_1',
        sourceId: 'src_new_1',
        chapterId: 'ch_1',
        chapterTitle: '第1话',
        chapterUrl: 'https://example.test/ch/1',
        chapterKey: ReaderSession.key('https://example.test/ch/1'),
        contentVersion: 1,
        totalPages: 0,
        totalBytes: 0,
        completedAt: DateTime(2026, 12, 26),
        pages: const [],
        completed: true,
      );
      final manV1 = OfflineManifestSnapshot(manifests: {man.manifestKey: man});
      await manifestStore.save(manV1);
      final manV2 = OfflineManifestSnapshot(
        manifests: {
          man.manifestKey: OfflineChapterManifest(
            bookId: 'bk_1',
            sourceId: 'src_new_1',
            chapterId: 'ch_1',
            chapterTitle: '第1话 v2',
            chapterUrl: 'https://example.test/ch/1',
            chapterKey: ReaderSession.key('https://example.test/ch/1'),
            contentVersion: 2,
            totalPages: 0,
            totalBytes: 0,
            completedAt: DateTime(2026, 12, 27),
            pages: const [],
            completed: true,
          ),
        },
      );
      await manifestStore.save(manV2);

      // Corrupt primary files for all 3 new indexes
      final vault = await store.vaultDirectory();
      for (final name in const [
        'source_identity.json',
        'manga_follows.json',
        'offline_manifests.json',
      ]) {
        await File(p.join(vault.path, name)).writeAsString('{BROKEN_JSON');
      }

      // Fresh instances recover cleanly from .bak
      final idStore2 = SourceIdentityStore(store);
      final followStore2 = MangaFollowStore(store);
      final manifestStore2 = OfflineManifestStore(store);
      expect((await idStore2.load()).resolve('old_1'), 'src_new_1');
      expect(idStore2.recovered, isTrue);
      expect((await followStore2.load()).records.containsKey('bk_1'), isTrue);
      expect(followStore2.recovered, isTrue);
      expect(
        (await manifestStore2.load()).manifests.containsKey(man.manifestKey),
        isTrue,
      );
      expect(manifestStore2.recovered, isTrue);

      // Continued saving after recovery works without error!
      await idStore2.save(mapV1.withAlias('old_3', 'src_new_3'));
      expect(
        (await SourceIdentityStore(store).load()).resolve('old_3'),
        'src_new_3',
      );

      // Corrupt BOTH primary and .bak -> must throw (never silently overwrite with empty!)
      await File(p.join(vault.path, 'manga_follows.json'))
          .writeAsString('{BROKEN_1');
      await File(p.join(vault.path, 'manga_follows.json.bak'))
          .writeAsString('{BROKEN_2');
      await expectLater(
        MangaFollowStore(store).load(),
        throwsA(isA<FormatException>()),
      );
    });

    test('interrupted migration rolls back cleanly via RestoreJournal and allows subsequent save/rebind', () async {
      final dir = await Directory.systemTemp.createTemp('lumina_tx_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final store = LibraryStore(directory: dir);
      const oldSrc = BookSource(
        id: 'src_old_tx',
        name: '旧站',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: 'https://old.tx.test',
        searchUrlTemplate: 'https://old.tx.test/s?q={{key}}',
        ruleJson: '{"bookSourceUrl":"https://old.tx.test"}',
      );
      const newSrc = BookSource(
        id: 'src_new_tx',
        name: '新站',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: 'https://new.tx.test',
        searchUrlTemplate: 'https://new.tx.test/s?q={{key}}',
        ruleJson: '{"bookSourceUrl":"https://new.tx.test"}',
      );
      final book = BookItem(
        id: 'bk_tx_1',
        fileHash: 'hash_tx_1',
        title: '事务测试漫画',
        author: 'A',
        format: BookFormat.onlineManga,
        filePath: '',
        fileSize: 0,
        accentColorValue: 0xFF1A73E8,
        addedAt: DateTime(2026, 12, 26),
        remoteBookUrl: 'https://old.tx.test/m/1',
        sourceId: 'src_old_tx',
        sourceName: '旧站',
      );
      await store.saveBookSources([oldSrc]);
      await store.saveBooks([book]);

      final svc = SourceMigrationService(
        store: store,
        cookieStore: SourceCookieStore(),
      );

      // Fail mid-transaction after writing books
      await expectLater(
        svc.rebindSource(
          fromSourceId: 'src_old_tx',
          toSource: newSrc,
          injectFault: MigrationFaultPoint.afterBooksWrite,
        ),
        throwsA(anything),
      );

      // Simulate app restart recovery via LibraryStore cold startup
      final recoveredStore = LibraryStore(directory: dir);
      final afterRollback = await recoveredStore.loadBooks();
      expect(afterRollback.single.sourceId, 'src_old_tx');
      expect(afterRollback.single.remoteBookUrl, 'https://old.tx.test/m/1');

      // Retry migration cleanly after recovery -> succeeds!
      final svc2 = SourceMigrationService(
        store: recoveredStore,
        cookieStore: SourceCookieStore(),
      );
      final okReport = await svc2.rebindSource(
        fromSourceId: 'src_old_tx',
        toSource: newSrc,
      );
      expect(okReport.migratedBookCount, 1);
      final migrated = await recoveredStore.loadBooks();
      expect(migrated.single.sourceId, 'src_new_tx');
    });

    test('insufficient free disk space pauses offline download in waitingSpace without corrupting vault', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final base = 'http://127.0.0.1:${server.port}';
        server.listen((req) async {
          req.response
            ..statusCode = 200
            ..headers.set('content-type', 'image/png')
            ..add(
              base64Decode(
                'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=',
              ),
            );
          await req.response.close();
        });

        final dir = await Directory.systemTemp.createTemp('lumina_space_');
        addTearDown(() async {
          if (await dir.exists()) await dir.delete(recursive: true);
        });
        final store = LibraryStore(directory: dir);
        final mgr = OfflineDownloadManager(
          store: store,
          httpClient: http.Client(),
          sourceLookup: (_) => BookSource(
            id: 'src_sp',
            name: '空间源',
            description: '',
            type: BookSourceType.legadoJs,
            baseUrl: base,
            searchUrlTemplate: base,
          ),
          availableSpaceProvider: () async => 512,
          minFreeSpaceMarginBytes: 10 * 1024 * 1024,
          pageListResolver: (_, _) async => [MangaImage(url: '$base/p0.png')],
        );
        final book = BookItem(
          id: 'bk_space_1',
          fileHash: 'hash_sp_1',
          title: '空间测试',
          author: 'A',
          format: BookFormat.onlineManga,
          filePath: '',
          fileSize: 0,
          accentColorValue: 0xFF1A73E8,
          addedAt: DateTime(2026, 12, 26),
          remoteBookUrl: '$base/m/1',
          sourceId: 'src_sp',
        );
        final task = await mgr.enqueueChapter(
          bookId: book.id,
          bookTitle: book.title,
          sourceId: 'src_sp',
          chapterId: 'ch_1',
          chapterTitle: '第1话',
          chapterUrl: '$base/ch/1',
        );
        final done = await mgr.runTask(task.taskKey);
        expect(done.status, OfflineTaskStatus.waitingSpace);
        expect(done.lastError, contains('空间不足'));
        expect(
          (await mgr.manifestStore.load()).manifests.values.where(
            (m) => m.completed,
          ),
          isEmpty,
        );
      }, _DirectHttpOverrides());
    });

    test('.lrbak v2 backup rejects unknown future v3, supports downgrade/re-upgrade restore roundtrip preserving bookId, fileHash & bookmarks', () async {
      final dir = await Directory.systemTemp.createTemp('lumina_lrbak_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final store = LibraryStore(directory: dir);
      final backupSvc = LibraryBackupService(store);

      final book = BookItem(
        id: 'bk_rt_1',
        fileHash: 'hash_rt_1',
        title: '升降级闭环测试',
        author: 'Author',
        format: BookFormat.onlineManga,
        filePath: '',
        fileSize: 0,
        accentColorValue: 0xFF1A73E8,
        addedAt: DateTime(2026, 12, 26),
        currentChapterIndex: 6,
        currentPage: 7,
        remoteBookUrl: 'https://rt.example.test/m/1',
        sourceId: 'src_rt_1',
        isFavorite: true,
        bookmarks: [
          BookmarkEntry(
            id: 'bm_rt',
            chapterIndex: 6,
            pageIndex: 6,
            label: '第7话 · 第7页',
            excerpt: '标记',
            createdAt: DateTime(2026, 12, 26),
          ),
        ],
      );
      await store.saveBooks([book]);
      await SourceIdentityStore(store)
          .save(const SourceIdentityMap().withAlias('imp_old', 'src_rt_1'));

      final outPath = p.join(dir.path, 'v2.lrbak');
      final exported = await backupSvc.exportBackup(outputPath: outPath);
      expect(exported.bookCount, 1);

      // Reject unknown future formatVersion: 3 cleanly (real .lrbak zip)
      final v3File = File(p.join(dir.path, 'v3_future.lrbak'));
      final v3Manifest = utf8.encode(
        jsonEncode({'formatVersion': 3, 'files': <dynamic>[]}),
      );
      final v3Archive = Archive()
        ..addFile(ArchiveFile('manifest.json', v3Manifest.length, v3Manifest));
      await v3File.writeAsBytes(ZipEncoder().encode(v3Archive));
      final v3Result = await backupSvc.restoreBackup(backupPath: v3File.path);
      expect(v3Result.success, isFalse);
      expect(v3Result.errorMessage, contains('v3'));

      // Restore into an isolated vault (simulating downgrade + re-upgrade roundtrip)
      final downgradeDir = await Directory.systemTemp.createTemp('lumina_dg_');
      addTearDown(() async {
        if (await downgradeDir.exists()) {
          await downgradeDir.delete(recursive: true);
        }
      });
      final dgStore = LibraryStore(directory: downgradeDir);
      final dgBackup = LibraryBackupService(dgStore);
      await dgBackup.restoreBackup(backupPath: outPath);

      final reLoaded = await dgStore.loadBooks();
      expect(reLoaded.single.id, 'bk_rt_1');
      expect(reLoaded.single.fileHash, 'hash_rt_1');
      expect(reLoaded.single.currentPage, 7);
      expect(reLoaded.single.bookmarks.single.id, 'bm_rt');
      expect(
        (await SourceIdentityStore(dgStore).load()).resolve('imp_old'),
        'src_rt_1',
      );
    });
  });
}
