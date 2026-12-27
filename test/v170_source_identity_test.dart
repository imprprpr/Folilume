import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/source_cookie_store.dart';
import 'package:lumina_read/core/sources/source_identity.dart';
import 'package:lumina_read/core/sources/source_import_export.dart';
import 'package:lumina_read/core/storage/library_backup_service.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/reader/reader_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempVault;
  late LibraryStore store;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempVault = await Directory.systemTemp.createTemp('lumina_v170_m1_');
    store = LibraryStore(directory: tempVault);
  });

  tearDown(() async {
    if (await tempVault.exists()) {
      await tempVault.delete(recursive: true);
    }
  });

  BookSource makeLegadoSource({
    required String name,
    required String baseUrl,
    String id = '',
    String ruleList = '.list .item',
    String cookie = '',
    String user = '',
    String pass = '',
    String group = '漫画分组',
  }) {
    final raw = {
      if (id.isNotEmpty) 'id': id,
      'bookSourceName': name,
      'bookSourceUrl': baseUrl,
      'bookSourceGroup': group,
      'searchUrl': '$baseUrl/search?q={{key}}',
      'ruleSearch': {
        'bookList': ruleList,
        'name': '.title@text',
        'bookUrl': 'a@href',
      },
      'ruleToc': {
        'chapterList': '.toc a',
        'chapterName': 'text',
        'chapterUrl': 'href',
      },
      'ruleContent': {'imageList': '.pages img@src'},
      if (cookie.isNotEmpty) 'cookieHeader': cookie,
    };
    final parsed = SourceImportExport.parseRawPayload(jsonEncode([raw])).single;
    return parsed.source.copyWith(authUsername: user, authPassword: pass);
  }

  group('M1-A: order-independent permanent identity and anti-merge guard', () {
    test('reverse-order double import preserves identical source IDs and online book IDs without duplicates', () async {
      final rawA = {
        'bookSourceName': '源甲',
        'bookSourceUrl': 'https://alpha.example.test/catalog?lang=zh',
        'bookSourceGroup': '默认组',
        'searchUrl': 'https://alpha.example.test/search?q={{key}}',
        'ruleSearch': {
          'bookList': '.alpha .item',
          'name': '.t@text',
          'bookUrl': 'a@href',
        },
        'ruleToc': {
          'chapterList': '.toc a',
          'chapterName': 'text',
          'chapterUrl': 'href',
        },
      };
      final rawB = {
        'bookSourceName': '源乙',
        'bookSourceUrl': 'https://beta.example.test/manga',
        'bookSourceGroup': '默认组',
        'searchUrl': 'https://beta.example.test/s?k={{key}}',
        'ruleSearch': {
          'bookList': '.beta .row',
          'name': '.n@text',
          'bookUrl': 'a@href',
        },
        'ruleToc': {
          'chapterList': '.ch a',
          'chapterName': 'text',
          'chapterUrl': 'href',
        },
      };

      final container = ProviderContainer(
        overrides: [libraryStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);

      await container.read(libraryProvider.notifier).ready;
      await container.read(bookSourcesProvider.notifier).ready;

      // First import: [A, B]
      final batch1 = SourceImportExport.parseRawPayload(
        jsonEncode([rawA, rawB]),
      ).map((e) => e.source).toList();
      await container.read(bookSourcesProvider.notifier).importSources(batch1);
      final afterFirst = container.read(bookSourcesProvider);
      expect(afterFirst.length, 2);
      final sourceA1 = afterFirst.firstWhere((s) => s.name == '源甲');
      final sourceB1 = afterFirst.firstWhere((s) => s.name == '源乙');
      expect(sourceA1.id, startsWith('src_'));
      expect(sourceB1.id, startsWith('src_'));
      expect(sourceA1.id, isNot(sourceB1.id));

      // Add online manga from A.
      final book1 = await container
          .read(libraryProvider.notifier)
          .addOnlineManga(
            title: '星海漫游',
            author: '林屿',
            bookUrl: 'https://alpha.example.test/comic/1001',
            sourceId: sourceA1.id,
            sourceName: sourceA1.name,
          );

      // Second import in reverse order: [B, A]
      final batch2 = SourceImportExport.parseRawPayload(
        jsonEncode([rawB, rawA]),
      ).map((e) => e.source).toList();
      final plan2 = SourceImportPlanner.plan(
        existing: container.read(bookSourcesProvider),
        incoming: batch2,
      );
      expect(
        plan2.items.every(
          (item) => item.classification == SourceImportClassification.identical,
        ),
        isTrue,
      );
      await container.read(bookSourcesProvider.notifier).importSources(batch2);

      // Third import again in reverse order: [B, A]
      final batch3 = SourceImportExport.parseRawPayload(
        jsonEncode([rawB, rawA]),
      ).map((e) => e.source).toList();
      await container.read(bookSourcesProvider.notifier).importSources(batch3);

      final afterAll = container.read(bookSourcesProvider);
      expect(afterAll.length, 2);
      final sourceA2 = afterAll.firstWhere((s) => s.name == '源甲');
      final sourceB2 = afterAll.firstWhere((s) => s.name == '源乙');
      expect(sourceA2.id, sourceA1.id);
      expect(sourceB2.id, sourceB1.id);

      // Re-adding the same work produces the exact same bookId and never duplicates.
      final book2 = await container
          .read(libraryProvider.notifier)
          .addOnlineManga(
            title: '星海漫游',
            author: '林屿',
            bookUrl: 'https://alpha.example.test/comic/1001',
            sourceId: sourceA2.id,
            sourceName: sourceA2.name,
          );
      expect(book1, isNotNull);
      expect(book2, isNotNull);
      expect(book2!.id, book1!.id);
      expect(container.read(libraryProvider).books.length, 1);
    });

    test('same-name different-origin sources are flagged as conflict and never auto-merged', () {
      final existing = [
        makeLegadoSource(
          name: '同名漫画站',
          baseUrl: 'https://site-one.example.test',
          ruleList: '.one .item',
        ),
      ];
      final incoming = [
        makeLegadoSource(
          name: '同名漫画站',
          baseUrl: 'https://site-two.example.test',
          ruleList: '.two .card',
        ),
      ];

      final plan = SourceImportPlanner.plan(
        existing: existing,
        incoming: incoming,
      );
      expect(plan.items.length, 1);
      final item = plan.items.single;
      expect(item.classification, SourceImportClassification.conflict);
      expect(item.candidates.length, 1);
      expect(item.defaultAction, SourceImportAction.saveAsNew);

      // Applying default plan creates an independent permanent ID rather than overwriting.
      final applied = SourceImportPlanner.applyDecisions(
        existing: existing,
        plan: plan,
      );
      expect(applied.sources.length, 2);
      expect(applied.sources[0].id, isNot(applied.sources[1].id));
    });
  });

  group(
    'M1-B: import decisions, credential preservation and saveAsNew/skip',
    () {
      test('update preserves permanent ID and existing credentials while exposing field diffs', () {
        final local = makeLegadoSource(
          name: '极光漫画',
          baseUrl: 'https://aurora.example.test',
          cookie: 'sid=secret_session_999',
          user: 'alice',
          pass: 'pw_keep_me',
        );
        final incoming = local.copyWith(
          description: '新描述说明',
          cookieHeader: '',
          authUsername: '',
          authPassword: '',
          userAgent: '',
        );

        final plan = SourceImportPlanner.plan(
          existing: [local],
          incoming: [incoming],
        );
        final item = plan.items.single;
        expect(item.classification, SourceImportClassification.update);
        expect(item.fieldDiffs.any((d) => d.field == 'description'), isTrue);

        // Update keeps local permanent ID and NEVER wipes local credentials with empty incoming values.
        final updated = SourceImportPlanner.applyDecisions(
          existing: [local],
          plan: plan,
          overrides: {0: SourceImportAction.updateExisting},
        ).sources.single;
        expect(updated.id, local.id);
        expect(updated.description, '新描述说明');
        expect(updated.cookieHeader, 'sid=secret_session_999');
        expect(updated.authUsername, 'alice');
        expect(updated.authPassword, 'pw_keep_me');
        expect(updated.configVersion, greaterThan(local.configVersion));

        // Skip produces zero side effects.
        final skipped = SourceImportPlanner.applyDecisions(
          existing: [local],
          plan: plan,
          overrides: {0: SourceImportAction.skip},
        ).sources.single;
        expect(skipped.description, local.description);
        expect(skipped.configVersion, local.configVersion);

        // saveAsNew mints a distinct permanent ID without touching local.
        final duplicated = SourceImportPlanner.applyDecisions(
          existing: [local],
          plan: plan,
          overrides: {0: SourceImportAction.saveAsNew},
        ).sources;
        expect(duplicated.length, 2);
        expect(duplicated.map((s) => s.id).toSet().length, 2);
      });
    },
  );

  group('M1-C & M1-D: domain rebind, session isolation, atomic fault recovery and delete impact', () {
    test('rebinding source to new domain preserves bookId, favorites, bookmarks, location, preset, invalidates session and deduplicates new entry', () async {
      final oldSource = makeLegadoSource(
        name: '海角漫画',
        baseUrl: 'https://old-cape.example.test',
        cookie: 'token=old_cookie_abc',
        user: 'reader1',
        pass: 'secret1',
      );
      final newSource = makeLegadoSource(
        name: '海角漫画（新域名）',
        baseUrl: 'https://new-cape.example.test',
      );

      await store.saveBookSources([oldSource, newSource]);
      await store.saveGlobalSearchSourceIds([oldSource.id]);

      final container = ProviderContainer(
        overrides: [libraryStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);

      await container.read(libraryProvider.notifier).ready;
      await container.read(bookSourcesProvider.notifier).ready;
      await container.read(globalSearchPresetProvider.notifier).reload();

      final book = (await container
          .read(libraryProvider.notifier)
          .addOnlineManga(
            title: '雾港拾光',
            author: '沈墨',
            bookUrl: 'https://old-cape.example.test/manga/wugang-01',
            sourceId: oldSource.id,
            sourceName: oldSource.name,
            favorite: true,
            collections: const ['漫画精选'],
          ))!;

      final loc = ReadingLocation(
        kind: LocationKind.comic,
        revision: book.fileHash,
        chapterKey: ReaderSession.key(
          'https://old-cape.example.test/manga/wugang-01/ch09',
        ),
        page: 8,
        fraction: 0.42,
      );
      await container
          .read(libraryProvider.notifier)
          .updateBookProgress(
            bookId: book.id,
            progress: 0.75,
            currentChapterIndex: 8,
            currentPage: 9,
            scrollFraction: 0.42,
            location: loc,
            chapterTitle: '第9话',
          );
      await container.read(libraryProvider.notifier).flushProgress();
      await container
          .read(libraryProvider.notifier)
          .addBookmark(
            bookId: book.id,
            chapterIndex: 8,
            pageIndex: 8,
            scrollFraction: 0.42,
            location: loc,
            label: '第9话 · 第9页',
            excerpt: '夕照铁桥',
          );

      // Seed runtime session cookie for oldSource and verify isolation on rebind.
      final cookieStore = container.read(sourceCookieStoreProvider);
      cookieStore.saveFromSetCookieHeaders(
        oldSource.id,
        Uri.parse('https://old-cape.example.test/login'),
        const ['sess=old_runtime_cookie; Path=/'],
      );
      expect(
        cookieStore.cookieHeaderFor(
          source: oldSource,
          uri: Uri.parse('https://old-cape.example.test/api'),
        ),
        contains('sess=old_runtime_cookie'),
      );

      final revBefore =
          container.read(sourceSessionRevisionsProvider)[newSource.id] ?? 0;

      final migration = SourceMigrationService(
        store: store,
        cookieStore: cookieStore,
        onSessionInvalidated: (id) =>
            container.read(sourceSessionRevisionsProvider.notifier).bump(id),
      );

      final report = await migration.rebindSource(
        fromSourceId: oldSource.id,
        toSource: newSource,
        rewriteBookUrlDomain: true,
      );
      expect(report.migratedBookCount, 1);
      expect(report.presetUpdated, isTrue);
      expect(report.requiresReauth, isTrue);
      expect(
        container.read(sourceSessionRevisionsProvider)[newSource.id],
        greaterThan(revBefore),
      );

      // Old runtime session must be cleared and NOT copied to newSource.
      expect(
        cookieStore.cookieHeaderFor(
          source: newSource,
          uri: Uri.parse('https://new-cape.example.test/api'),
        ),
        isNot(contains('old_runtime_cookie')),
      );
      expect(
        cookieStore.cookieHeaderFor(
          source: newSource,
          uri: Uri.parse('https://new-cape.example.test/api'),
        ),
        isNot(contains('old_cookie_abc')),
      );

      // Reload providers and verify all book metadata, bookmarks, and ReadingLocation survive.
      await container.read(libraryProvider.notifier).reloadFromStore();
      await container.read(bookSourcesProvider.notifier).reload();
      await container.read(globalSearchPresetProvider.notifier).reload();

      final migratedBook = container.read(libraryProvider).books.single;
      expect(migratedBook.id, book.id);
      expect(migratedBook.title, '雾港拾光');
      expect(migratedBook.isFavorite, isTrue);
      expect(migratedBook.collections, contains('漫画精选'));
      expect(migratedBook.sourceId, newSource.id);
      expect(
        migratedBook.remoteBookUrl,
        'https://new-cape.example.test/manga/wugang-01',
      );
      expect(
        migratedBook.urlAliases,
        contains('https://old-cape.example.test/manga/wugang-01'),
      );
      expect(migratedBook.bookmarks.length, 1);
      expect(migratedBook.bookmarks.single.excerpt, '夕照铁桥');

      // ReaderSession still accepts the book's ReadingLocation after rebind!
      final session = ReaderSession(migratedBook);
      expect(session.location, isNotNull);
      expect(session.location!.page, 8);
      expect(session.location!.fraction, closeTo(0.42, 0.001));

      // Preset points to newSource.id instead of oldSource.id.
      expect(
        container.read(globalSearchPresetProvider),
        contains(newSource.id),
      );
      expect(
        container.read(globalSearchPresetProvider),
        isNot(contains(oldSource.id)),
      );

      // Re-adding the same work from the new domain entry hits the existing bookId.
      final readded = (await container
          .read(libraryProvider.notifier)
          .addOnlineManga(
            title: '雾港拾光',
            author: '沈墨',
            bookUrl: 'https://new-cape.example.test/manga/wugang-01',
            sourceId: newSource.id,
            sourceName: newSource.name,
          ))!;
      expect(readded.id, book.id);
      expect(container.read(libraryProvider).books.length, 1);
    });

    test('faults between alias, book, and preset writes roll back atomically on restart', () async {
      for (final faultPoint in const [
        MigrationFaultPoint.afterAliasWrite,
        MigrationFaultPoint.afterBooksWrite,
        MigrationFaultPoint.afterPresetWrite,
      ]) {
        final faultDir = await Directory.systemTemp.createTemp(
          'lumina_m1_fault_${faultPoint.name}_',
        );
        addTearDown(() async {
          if (await faultDir.exists()) {
            await faultDir.delete(recursive: true);
          }
        });
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final faultStore = LibraryStore(directory: faultDir);

        final oldSrc = makeLegadoSource(
          name: '旧源',
          baseUrl: 'https://old.example.test',
        );
        final newSrc = makeLegadoSource(
          name: '新源',
          baseUrl: 'https://new.example.test',
        );
        final book = BookItem(
          id: 'manga_fixed_001',
          fileHash: 'hash_fixed_001',
          title: '测试连载',
          author: '作者',
          format: BookFormat.onlineManga,
          filePath: '',
          fileSize: 0,
          accentColorValue: 0xFF274060,
          addedAt: DateTime(2026, 1, 1),
          remoteBookUrl: 'https://old.example.test/work/1',
          sourceId: oldSrc.id,
          sourceName: oldSrc.name,
        );
        await faultStore.saveBookSources([oldSrc, newSrc]);
        await faultStore.saveBooks([book]);
        await faultStore.saveGlobalSearchSourceIds([oldSrc.id]);

        final svc = SourceMigrationService(
          store: faultStore,
          cookieStore: SourceCookieStore(),
        );

        await expectLater(
          svc.rebindSource(
            fromSourceId: oldSrc.id,
            toSource: newSrc,
            rewriteBookUrlDomain: true,
            injectFault: faultPoint,
          ),
          throwsA(isA<StateError>()),
        );

        // Simulate cold restart with a fresh LibraryStore instance pointing at the same vault.
        final restartedStore = LibraryStore(directory: faultDir);
        final booksAfter = await restartedStore.loadBooks();
        final sourcesAfter = await restartedStore.loadBookSources();
        final presetsAfter = await restartedStore.loadGlobalSearchSourceIds();
        final aliasAfter = await SourceIdentityStore(restartedStore).load();

        // Consistent old state restored (never half-migrated!).
        expect(booksAfter.single.sourceId, oldSrc.id);
        expect(
          booksAfter.single.remoteBookUrl,
          'https://old.example.test/work/1',
        );
        expect(presetsAfter, [oldSrc.id]);
        expect(aliasAfter.resolve(oldSrc.id), oldSrc.id);
        expect(sourcesAfter.length, 2);
      }
    });

    test('disable/re-enable, delete impact preview, keep-orphan delete, and v1.6.1 backup restore preserve user books', () async {
      final src = makeLegadoSource(
        name: '受保护书源',
        baseUrl: 'https://keep.example.test',
      );
      final book = BookItem(
        id: 'manga_keep_001',
        fileHash: 'hash_keep_001',
        title: '保留记录漫画',
        author: '作者',
        format: BookFormat.onlineManga,
        filePath: '',
        fileSize: 0,
        accentColorValue: 0xFF274060,
        addedAt: DateTime(2026, 1, 2),
        remoteBookUrl: 'https://keep.example.test/book/7',
        sourceId: src.id,
        sourceName: src.name,
        isFavorite: true,
      );
      await store.saveBookSources([src]);
      await store.saveBooks([book]);
      await store.saveGlobalSearchSourceIds([src.id]);

      // Export v1.6-compatible backup before deletion.
      final backupSvc = LibraryBackupService(store);
      final backupOut = '${tempVault.path}${Platform.pathSeparator}m1.lrbak';
      final exported = await backupSvc.exportBackup(outputPath: backupOut);

      final migration = SourceMigrationService(
        store: store,
        cookieStore: SourceCookieStore(),
      );
      final impact = await migration.computeImpact(sourceIds: {src.id});
      expect(impact.affectedBooks.length, 1);
      expect(impact.affectedBooks.single.id, book.id);
      expect(impact.inGlobalSearchPreset, isTrue);

      // Delete source while keeping orphan book records: book & favorite MUST remain untouched!
      final removed = await migration.deleteSourcesKeepRecords({src.id});
      expect(removed, 1);
      expect(await store.loadBookSources(), isEmpty);
      final survivingBooks = await store.loadBooks();
      expect(survivingBooks.length, 1);
      expect(survivingBooks.single.id, book.id);
      expect(survivingBooks.single.isFavorite, isTrue);

      // Restore exported backup into a clean vault and verify source + book reference roundtrip.
      final restoreDir = await Directory.systemTemp.createTemp(
        'lumina_m1_restore_',
      );
      addTearDown(() async {
        if (await restoreDir.exists()) {
          await restoreDir.delete(recursive: true);
        }
      });
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final restoreStore = LibraryStore(directory: restoreDir);
      final res = await LibraryBackupService(restoreStore)
          .restoreBackup(backupPath: exported.archivePath);
      expect(res.success, isTrue);
      final restoredBooks = await restoreStore.loadBooks();
      final restoredSources = await restoreStore.loadBookSources();
      expect(restoredBooks.single.id, book.id);
      expect(restoredSources.single.id, src.id);
    });
  });
}
