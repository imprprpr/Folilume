import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/manga.dart';
import 'package:lumina_read/core/offline/offline_download.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/bulk_source_import.dart';
import 'package:lumina_read/core/sources/source_cookie_store.dart';
import 'package:lumina_read/core/sources/source_identity.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/media_cache_budget.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/reader/reader_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group(
    'B01: credential isolation across origin/scheme/port/account changes',
    () {
      test('same-ID import targeting a different host, scheme, port, or username MUST NOT inherit old Cookie/Authorization (small pack & 41+ bulk pack)', () async {
        final dir = await Directory.systemTemp.createTemp('lumina_b01_');
        addTearDown(() async {
          if (await dir.exists()) await dir.delete(recursive: true);
        });
        final store = LibraryStore(directory: dir);

        const sourceA = BookSource(
          id: 'src_shared_b01',
          name: '站A',
          description: '',
          type: BookSourceType.opds,
          baseUrl: 'https://host-a.example.test:443/opds',
          searchUrlTemplate: 'https://host-a.example.test/opds?q={query}',
          cookieHeader: 'sid=SECRET_COOKIE_A',
          authUsername: 'alice_a',
          authPassword: 'SECRET_PASSWORD_A',
          enabled: true,
        );
        await store.saveBookSources([sourceA]);

        final cookieStore = SourceCookieStore();
        cookieStore.saveFromSetCookieHeaders(
          sourceA.id,
          Uri.parse(sourceA.baseUrl),
          ['runtime_sess=RUNTIME_A; Path=/'],
        );

        // 1. Planner MUST classify cross-host, cross-scheme, cross-port, and cross-account
        //    same-ID imports as CONFLICT (never silent updateExisting!).
        for (final variant in [
          const BookSource(
            id: 'src_shared_b01',
            name: '站B跨主机',
            description: '',
            type: BookSourceType.opds,
            baseUrl: 'https://host-b.example.test/opds',
            searchUrlTemplate: 'https://host-b.example.test/opds?q={query}',
          ),
          const BookSource(
            id: 'src_shared_b01',
            name: '站A降级HTTP',
            description: '',
            type: BookSourceType.opds,
            baseUrl: 'http://host-a.example.test/opds',
            searchUrlTemplate: 'http://host-a.example.test/opds?q={query}',
          ),
          const BookSource(
            id: 'src_shared_b01',
            name: '站A不同端口',
            description: '',
            type: BookSourceType.opds,
            baseUrl: 'https://host-a.example.test:8443/opds',
            searchUrlTemplate:
                'https://host-a.example.test:8443/opds?q={query}',
          ),
          const BookSource(
            id: 'src_shared_b01',
            name: '站A切换账号',
            description: '',
            type: BookSourceType.opds,
            baseUrl: 'https://host-a.example.test/opds',
            searchUrlTemplate: 'https://host-a.example.test/opds?q={query}',
            authUsername: 'bob_b',
          ),
        ]) {
          final plan = SourceImportPlanner.plan(
            existing: [sourceA],
            incoming: [variant],
          );
          expect(
            plan.items.single.classification,
            SourceImportClassification.conflict,
            reason: 'Expected conflict for ${variant.name}',
          );
          expect(
            plan.items.single.defaultAction,
            isNot(SourceImportAction.updateExisting),
            reason: 'Must not default to updateExisting for ${variant.name}',
          );

          // Even when user explicitly confirms updateExisting on cross-origin /
          // cross-account, old credentials MUST be wiped, never inherited!
          final applied = SourceImportPlanner.applyDecisions(
            existing: [sourceA],
            plan: plan,
            overrides: {0: SourceImportAction.updateExisting},
          );
          final updated = applied.sources.singleWhere(
            (s) => s.id == sourceA.id,
          );
          expect(updated.cookieHeader, isEmpty);
          expect(updated.authPassword, isEmpty);
          if (variant.authUsername.isEmpty) {
            expect(updated.authUsername, isEmpty);
          } else {
            expect(updated.authUsername, variant.authUsername);
          }
          expect(applied.sessionInvalidatedSourceIds, contains(sourceA.id));
          for (final sid in applied.sessionInvalidatedSourceIds) {
            cookieStore.clearSession(sid);
          }

          // Verify actual HTTP headers constructed for target host contain ZERO old secrets!
          final svc = BookSourceService(cookieStore: cookieStore);
          final hdrs = svc.buildHeadersForTest(
            updated,
            targetUri: Uri.parse(updated.baseUrl),
          );
          final dump = hdrs.entries
              .map((e) => '${e.key}:${e.value}')
              .join('\n');
          expect(dump, isNot(contains('SECRET_COOKIE_A')));
          expect(dump, isNot(contains('SECRET_PASSWORD_A')));
          expect(dump, isNot(contains('RUNTIME_A')));
          expect(dump, isNot(contains('alice_a')));
          if (variant.authUsername.isEmpty) {
            expect(dump, isNot(contains('Authorization:')));
          }
        }

        // 2. Legitimate same-origin same-account update STILL preserves credentials!
        final sameOriginUpdate = const BookSource(
          id: 'src_shared_b01',
          name: '站A合法更新',
          description: '新描述',
          type: BookSourceType.opds,
          baseUrl: 'https://host-a.example.test/opds',
          searchUrlTemplate: 'https://host-a.example.test/opds?q={query}',
        );
        final legitPlan = SourceImportPlanner.plan(
          existing: [sourceA],
          incoming: [sameOriginUpdate],
        );
        expect(
          legitPlan.items.single.classification,
          SourceImportClassification.update,
        );
        final legitApplied = SourceImportPlanner.applyDecisions(
          existing: [sourceA],
          plan: legitPlan,
        );
        expect(legitApplied.sources.single.cookieHeader, 'sid=SECRET_COOKIE_A');
        expect(legitApplied.sources.single.authUsername, 'alice_a');
        expect(legitApplied.sources.single.authPassword, 'SECRET_PASSWORD_A');

        // 3. 41+ bulk import path invalidates sessions and never transfers creds across hosts!
        final bulkIncoming = <BookSource>[
          const BookSource(
            id: 'src_shared_b01',
            name: '大包跨主机',
            description: '',
            type: BookSourceType.opds,
            baseUrl: 'https://host-c.example.test/opds',
            searchUrlTemplate: 'https://host-c.example.test/opds?q={query}',
          ),
          for (var i = 0; i < 42; i++)
            BookSource(
              id: 'bulk_extra_$i',
              name: '大包附加源$i',
              description: '',
              type: BookSourceType.opds,
              baseUrl: 'https://extra-$i.example.test/opds',
              searchUrlTemplate: 'https://extra-$i.example.test/opds?q={query}',
            ),
        ];
        final invalidatedInBulk = <String>{};
        final executor = BulkSourceImportExecutor(
          store: store,
          onSessionInvalidated: invalidatedInBulk.add,
        );
        final preview = await executor.preparePreview(bulkIncoming);
        final bulkReport = await executor.commitBatched(
          preview: preview,
          decisionOverrides: {0: SourceImportAction.updateExisting},
        );
        expect(bulkReport.failedCount, 0);
        expect(invalidatedInBulk, contains('src_shared_b01'));
        expect(
          bulkReport.sessionInvalidatedSourceIds,
          contains('src_shared_b01'),
        );
        // Restart / reload from disk: host-c MUST have zero old credentials.
        final afterReload = await LibraryStore(directory: dir)
            .loadBookSources();
        final reloaded = afterReload.singleWhere(
          (s) => s.id == 'src_shared_b01',
        );
        expect(reloaded.baseUrl, 'https://host-c.example.test/opds');
        expect(reloaded.cookieHeader, isEmpty);
        expect(reloaded.authUsername, isEmpty);
        expect(reloaded.authPassword, isEmpty);
      });

      test('editing a source to a new host/port or changing password clears runtime session and strips old host creds', () async {
        final dir = await Directory.systemTemp.createTemp('lumina_b01_edit_');
        addTearDown(() async {
          if (await dir.exists()) await dir.delete(recursive: true);
        });
        final store = LibraryStore(directory: dir);
        const orig = BookSource(
          id: 'src_edit_b01',
          name: '编辑源',
          description: '',
          type: BookSourceType.opds,
          baseUrl: 'https://orig.example.test/opds',
          searchUrlTemplate: 'https://orig.example.test/opds?q={query}',
          cookieHeader: 'sid=ORIG_COOKIE',
          authUsername: 'user_orig',
          authPassword: 'PW_1',
        );
        await store.saveBookSources([orig]);

        final container = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);

        await container.read(bookSourcesProvider.notifier).ready;
        final cookieStore = container.read(sourceCookieStoreProvider);
        cookieStore.saveFromSetCookieHeaders(orig.id, Uri.parse(orig.baseUrl), [
          'sess=RT_1; Path=/',
        ]);
        expect(cookieStore.hasRuntimeSession(orig.id), isTrue);

        // Password-only edit clears runtime session while preserving new password.
        await container
            .read(bookSourcesProvider.notifier)
            .updateSource(orig.copyWith(authPassword: 'PW_2'));
        expect(cookieStore.hasRuntimeSession(orig.id), isFalse);
        expect(
          container
              .read(bookSourcesProvider)
              .singleWhere((s) => s.id == orig.id)
              .authPassword,
          'PW_2',
        );

        // Re-seed runtime cookie, then edit host -> old creds MUST be cleared!
        cookieStore.saveFromSetCookieHeaders(orig.id, Uri.parse(orig.baseUrl), [
          'sess=RT_2; Path=/',
        ]);
        final current = container
            .read(bookSourcesProvider)
            .singleWhere((s) => s.id == orig.id);
        await container
            .read(bookSourcesProvider.notifier)
            .updateSource(
              current.copyWith(
                baseUrl: 'https://other-host.example.test/opds',
                searchUrlTemplate:
                    'https://other-host.example.test/opds?q={query}',
              ),
            );
        expect(cookieStore.hasRuntimeSession(orig.id), isFalse);
        final afterHostEdit = (await LibraryStore(
          directory: dir,
        ).loadBookSources()).singleWhere((s) => s.id == orig.id);
        expect(afterHostEdit.cookieHeader, isEmpty);
        expect(afterHostEdit.authUsername, isEmpty);
        expect(afterHostEdit.authPassword, isEmpty);
      });
    },
  );

  group('B02: offline cleanup ownership, symlink, shared-page, and collision safety', () {
    test('rejects deleting library originals, indexes, covers, symlinks, shared pages, and in-use files; uses collision-free directories', () async {
      final dir = await Directory.systemTemp.createTemp('lumina_b02_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final store = LibraryStore(directory: dir);
      final vault = await store.vaultDirectory();

      // 1. Library original & cover sentinel files outside offline/
      final originalBook = File(p.join(vault.path, 'synthetic-original.txt'));
      await originalBook.writeAsString('DO_NOT_DELETE_ORIGINAL_BOOK');
      final origShaBefore = await LibraryStore.computeFileSha256(originalBook);

      final indexSentinel = File(p.join(vault.path, 'library_index.json'));
      await indexSentinel.writeAsString('[]');
      final indexShaBefore = await LibraryStore.computeFileSha256(
        indexSentinel,
      );

      // 2. Shared page owned by another chapter AND an in-use file inside offline/
      final mgr = OfflineDownloadManager(
        store: store,
        sourceLookup: (_) => null,
        pageListResolver: (_, _) async => const <MangaImage>[],
      );

      final sharedDir = Directory(
        p.join(vault.path, 'offline', 'shared_bucket'),
      )..createSync(recursive: true);
      final sharedPage = File(p.join(sharedDir.path, 'shared_0000.png'))
        ..writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4]);
      final sharedShaBefore = await LibraryStore.computeFileSha256(sharedPage);

      // Owned real page for ch_malicious
      final ownedDir = mgr.chapterDirectoryForTest(
        vault,
        bookId: 'bk_b02',
        chapterId: 'ch_bad',
        contentVersion: 1,
      )..createSync(recursive: true);
      final ownedPage = File(p.join(ownedDir.path, 'page_0000.png'))
        ..writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 9, 8, 7, 6]);
      final inUsePage = File(p.join(ownedDir.path, 'page_0001.png'))
        ..writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 5, 5, 5, 5]);
      final inUseShaBefore = await LibraryStore.computeFileSha256(inUsePage);

      // Track ownedDir as busy to test in-use protection on inUsePage?
      // Better: track a nested busy marker dir or file lock so ownedPage can still be tested cleanly.
      final busyDir = Directory(p.join(ownedDir.path, 'busy_sub'))
        ..createSync(recursive: true);
      final busyFile = File(p.join(busyDir.path, 'active.png'))
        ..writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 4, 4, 4, 4]);
      final busyShaBefore = await LibraryStore.computeFileSha256(busyFile);
      MediaCacheBudget.track(busyDir);
      addTearDown(() => MediaCacheBudget.release(busyDir));

      // Optional symlink inside ownedDir pointing to originalBook (when OS permits)
      final symlinkPath = p.join(ownedDir.path, 'evil_link.png');
      var symlinkCreated = false;
      try {
        Link(symlinkPath).createSync(originalBook.path);
        symlinkCreated = true;
      } catch (_) {
        // Windows without Developer Mode may disallow symlink creation.
      }

      // Write two manifests: ch_bad points at originalBook, indexSentinel, sharedPage, busyFile, symlink, and ownedPage;
      // ch_other legitimately references sharedPage.
      final badManifest = OfflineChapterManifest(
        bookId: 'bk_b02',
        sourceId: 'src_1',
        chapterId: 'ch_bad',
        chapterTitle: '异常清单章',
        chapterUrl: 'https://example.test/ch/bad',
        chapterKey: ReaderSession.key('https://example.test/ch/bad'),
        contentVersion: 1,
        totalPages: 6,
        totalBytes: 100,
        completedAt: DateTime(2026, 12, 27),
        pages: [
          const OfflinePageRecord(
            pageIndex: 0,
            relativePath: 'synthetic-original.txt',
            sizeBytes: 10,
            sha256Hex: 'deadbeef',
          ),
          const OfflinePageRecord(
            pageIndex: 1,
            relativePath: 'library_index.json',
            sizeBytes: 2,
            sha256Hex: 'deadbeef',
          ),
          OfflinePageRecord(
            pageIndex: 2,
            relativePath: p
                .relative(sharedPage.path, from: vault.path)
                .replaceAll('\\', '/'),
            sizeBytes: 8,
            sha256Hex: sharedShaBefore,
          ),
          OfflinePageRecord(
            pageIndex: 3,
            relativePath: p
                .relative(busyFile.path, from: vault.path)
                .replaceAll('\\', '/'),
            sizeBytes: 8,
            sha256Hex: busyShaBefore,
          ),
          OfflinePageRecord(
            pageIndex: 4,
            relativePath: p
                .relative(ownedPage.path, from: vault.path)
                .replaceAll('\\', '/'),
            sizeBytes: 8,
            sha256Hex: await LibraryStore.computeFileSha256(ownedPage),
          ),
          if (symlinkCreated)
            OfflinePageRecord(
              pageIndex: 5,
              relativePath: p
                  .relative(symlinkPath, from: vault.path)
                  .replaceAll('\\', '/'),
              sizeBytes: 10,
              sha256Hex: origShaBefore,
            ),
        ],
      );

      final otherManifest = OfflineChapterManifest(
        bookId: 'bk_other',
        sourceId: 'src_1',
        chapterId: 'ch_other',
        chapterTitle: '共享引用章',
        chapterUrl: 'https://example.test/ch/other',
        chapterKey: ReaderSession.key('https://example.test/ch/other'),
        contentVersion: 1,
        totalPages: 1,
        totalBytes: 8,
        completedAt: DateTime(2026, 12, 27),
        pages: [
          OfflinePageRecord(
            pageIndex: 0,
            relativePath: p
                .relative(sharedPage.path, from: vault.path)
                .replaceAll('\\', '/'),
            sizeBytes: 8,
            sha256Hex: sharedShaBefore,
          ),
        ],
      );

      await mgr.manifestStore.save(
        OfflineManifestSnapshot(
          manifests: {
            badManifest.manifestKey: badManifest,
            otherManifest.manifestKey: otherManifest,
          },
        ),
      );

      final delReport = await mgr.deleteOfflineChapterDetailed(
        'bk_b02',
        'ch_bad',
      );

      // Owned normal file deleted, ALL protected/anomalous files preserved byte-for-byte!
      expect(await ownedPage.exists(), isFalse);
      expect(await originalBook.exists(), isTrue);
      expect(await LibraryStore.computeFileSha256(originalBook), origShaBefore);
      expect(await indexSentinel.exists(), isTrue);
      expect(
        await LibraryStore.computeFileSha256(indexSentinel),
        indexShaBefore,
      );
      expect(await sharedPage.exists(), isTrue);
      expect(await LibraryStore.computeFileSha256(sharedPage), sharedShaBefore);
      expect(await busyFile.exists(), isTrue);
      expect(await LibraryStore.computeFileSha256(busyFile), busyShaBefore);
      expect(await inUsePage.exists(), isTrue);
      expect(await LibraryStore.computeFileSha256(inUsePage), inUseShaBefore);
      expect(delReport.rejectedPaths.length, greaterThanOrEqualTo(3));

      // 3. Collision-free directory keys: `a/b` vs `a_b` MUST map to distinct paths!
      final dirSlash = mgr.chapterDirectoryForTest(
        vault,
        bookId: 'book/1',
        chapterId: 'ch/2',
        contentVersion: 1,
      );
      final dirUnderscore = mgr.chapterDirectoryForTest(
        vault,
        bookId: 'book_1',
        chapterId: 'ch_2',
        contentVersion: 1,
      );
      expect(dirSlash.path, isNot(dirUnderscore.path));
    });
  });

  group('B03: distinct works with query params or different hosts never merge silently', () {
    test('same-source /read?key=1 vs /read?key=2, ?p=, ?q=, repeated params, and cross-host same-path stay distinct; confirmed rebind alias still hits original book', () async {
      final dir = await Directory.systemTemp.createTemp('lumina_b03_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final store = LibraryStore(directory: dir);
      const src = BookSource(
        id: 'src_b03',
        name: '多参数漫源',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: 'https://manga.example.test',
        searchUrlTemplate: 'https://manga.example.test/s?q={{key}}',
        ruleJson: '{"bookSourceUrl":"https://manga.example.test"}',
      );
      await store.saveBookSources([src]);

      final container = ProviderContainer(
        overrides: [libraryStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);

      await container.read(libraryProvider.notifier).ready;
      final lib = container.read(libraryProvider.notifier);

      // 1. /read?key=1 and /read?key=2 MUST remain 2 distinct books!
      final bKey1 = await lib.addOnlineManga(
        title: '作品一',
        author: '作者甲',
        bookUrl: 'https://manga.example.test/read?key=1',
        sourceId: src.id,
        sourceName: src.name,
      );
      final bKey2 = await lib.addOnlineManga(
        title: '作品二',
        author: '作者乙',
        bookUrl: 'https://manga.example.test/read?key=2',
        sourceId: src.id,
        sourceName: src.name,
      );
      expect(bKey1, isNotNull);
      expect(bKey2, isNotNull);
      expect(bKey1!.id, isNot(bKey2!.id));
      expect(container.read(libraryProvider).books.length, 2);

      // Re-adding in reverse order MUST hit their exact respective books (still 2)!
      final bKey2Again = await lib.addOnlineManga(
        title: '作品二',
        author: '作者乙',
        bookUrl: 'https://manga.example.test/read?key=2',
        sourceId: src.id,
        sourceName: src.name,
      );
      final bKey1Again = await lib.addOnlineManga(
        title: '作品一',
        author: '作者甲',
        bookUrl: 'https://manga.example.test/read?key=1',
        sourceId: src.id,
        sourceName: src.name,
      );
      expect(bKey2Again!.id, bKey2.id);
      expect(bKey1Again!.id, bKey1.id);
      expect(container.read(libraryProvider).books.length, 2);

      // 2. ?p=1 vs ?p=2, ?q=a vs ?q=b, repeated params, different hosts with same path!
      final distinctUrls = [
        'https://manga.example.test/view?p=1',
        'https://manga.example.test/view?p=2',
        'https://manga.example.test/view?q=alpha',
        'https://manga.example.test/view?q=beta',
        'https://manga.example.test/view?tag=a&tag=b',
        'https://manga.example.test/view?tag=a',
        'https://sub1.example.test/comic/100',
        'https://sub2.example.test/comic/100',
      ];
      final createdIds = <String>{};
      for (var i = 0; i < distinctUrls.length; i++) {
        final item = await lib.addOnlineManga(
          title: '差异作品_$i',
          author: 'A',
          bookUrl: distinctUrls[i],
          sourceId: src.id,
          sourceName: src.name,
        );
        expect(item, isNotNull);
        createdIds.add(item!.id);
      }
      expect(createdIds.length, distinctUrls.length);

      // Ephemeral tracking/token param on SAME URL still deduplicates cleanly!
      final withToken = await lib.addOnlineManga(
        title: '作品一',
        author: '作者甲',
        bookUrl: 'https://manga.example.test/read?key=1&token=EPHEM_999',
        sourceId: src.id,
        sourceName: src.name,
      );
      expect(withToken!.id, bKey1.id);

      // 3. Confirmed domain rebind STILL matches original book via new domain & alias!
      const mirror = BookSource(
        id: 'src_b03_mirror',
        name: '多参数漫源新域',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: 'https://mirror.example.test',
        searchUrlTemplate: 'https://mirror.example.test/s?q={{key}}',
        ruleJson: '{"bookSourceUrl":"https://mirror.example.test"}',
      );
      await container
          .read(bookSourcesProvider.notifier)
          .rebindSource(
            fromSourceId: src.id,
            toSource: mirror,
            rewriteBookUrlDomain: true,
          );
      final reAddedAfterRebind = await lib.addOnlineManga(
        title: '作品一',
        author: '作者甲',
        bookUrl: 'https://mirror.example.test/read?key=1',
        sourceId: mirror.id,
        sourceName: mirror.name,
      );
      expect(reAddedAfterRebind!.id, bKey1.id);

      // And re-adding /read?key=2 on mirror hits bKey2, NOT bKey1!
      final reAddedKey2Mirror = await lib.addOnlineManga(
        title: '作品二',
        author: '作者乙',
        bookUrl: 'https://mirror.example.test/read?key=2',
        sourceId: mirror.id,
        sourceName: mirror.name,
      );
      expect(reAddedKey2Mirror!.id, bKey2.id);

      // Verify SHA-256 digests / book counts never collapsed.
      expect(
        container.read(libraryProvider).books.length,
        2 + distinctUrls.length,
      );
      expect(
        sha256.convert(utf8.encode(bKey1.id)).toString(),
        isNot(sha256.convert(utf8.encode(bKey2.id)).toString()),
      );
    });
  });
}
