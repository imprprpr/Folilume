import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:archive/archive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lumina_read/core/manga/manga_follow.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/manga.dart';
import 'package:lumina_read/core/offline/offline_download.dart';
import 'package:lumina_read/core/sources/bulk_source_import.dart';
import 'package:lumina_read/core/sources/source_identity.dart';
import 'package:lumina_read/core/storage/library_backup_service.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/media_cache_budget.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/discover/source_transfer.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/library/storage_backup_sheets.dart';
import 'package:lumina_read/features/manga/manga_follow_provider.dart';
import 'package:lumina_read/features/manga/offline_download_provider.dart';
import 'package:path/path.dart' as p;
import 'package:http/io_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

BookSource _source(String id, String url) => BookSource(
  id: id,
  name: id,
  description: '',
  type: BookSourceType.legadoJs,
  baseUrl: url,
  searchUrlTemplate: '$url/s?q={{key}}',
);
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory vault;
  late LibraryStore store;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    vault = await Directory.systemTemp.createTemp('lumina_r2_verify_');
    store = LibraryStore(directory: vault);
  });
  tearDown(() async => vault.delete(recursive: true));

  test(
    'H12 concurrent successful bulk commits both survive reopening',
    () async {
      final executor = BulkSourceImportExecutor(store: store);
      final first = await executor.preparePreview([
        _source('one', 'https://one.invalid'),
      ]);
      final second = await executor.preparePreview([
        _source('two', 'https://two.invalid'),
      ]);
      final reports = await Future.wait([
        executor.commitBatched(preview: first),
        executor.commitBatched(preview: second),
      ]);
      expect(reports.map((e) => e.importedCount), [1, 1]);
      final reopened = LibraryStore(directory: vault);
      expect(
        (await reopened.loadBookSources()).map((s) => s.id),
        unorderedEquals(['one', 'two']),
      );
    },
  );

  test(
    'B02 H03 M03 held pages are retryable and parallel cleanup survives reopen',
    () async {
      final manager = OfflineDownloadManager(
        store: store,
        pageListResolver: (_, _) async => [],
        sourceLookup: (_) => null,
      );
      final manifests = <String, OfflineChapterManifest>{};
      final tasks = <String, OfflineDownloadTask>{};
      for (final chapter in ['a', 'b']) {
        final dir = manager.chapterDirectoryForTest(
          vault,
          bookId: 'book',
          chapterId: chapter,
        );
        await dir.create(recursive: true);
        final f = await File(p.join(dir.path, 'page.png')).writeAsBytes(_png);
        final page = OfflinePageRecord(
          pageIndex: 0,
          relativePath: p.relative(f.path, from: vault.path),
          sizeBytes: _png.length,
          sha256Hex: await LibraryStore.computeFileSha256(f),
        );
        final manifest = OfflineChapterManifest(
          bookId: 'book',
          sourceId: 'source',
          chapterId: chapter,
          chapterTitle: chapter,
          chapterUrl: 'https://example.invalid/$chapter',
          chapterKey: chapter,
          contentVersion: 1,
          orderIndex: 0,
          totalPages: 1,
          totalBytes: _png.length,
          completedAt: DateTime.now(),
          pages: [page],
        );
        manifests[manifest.manifestKey] = manifest;
        final task = OfflineDownloadTask(
          taskKey: OfflineDownloadTask.computeTaskKey(
            bookId: 'book',
            sourceId: 'source',
            chapterId: chapter,
          ),
          bookId: 'book',
          bookTitle: 'Book',
          sourceId: 'source',
          chapterId: chapter,
          chapterTitle: chapter,
          chapterUrl: manifest.chapterUrl,
          chapterKey: chapter,
          status: OfflineTaskStatus.completed,
          updatedAt: DateTime.now(),
        );
        tasks[task.taskKey] = task;
      }
      await manager.manifestStore.save(
        OfflineManifestSnapshot(manifests: manifests),
      );
      await manager.queueStore.save(OfflineQueueSnapshot(tasks: tasks));
      final fileA = File(
        p.join(vault.path, manifests['book|a']!.pages.single.relativePath),
      );
      final release = MediaCacheBudget.hold([fileA.path]);
      try {
        final held = await manager.deleteOfflineChapterDetailed('book', 'a');
        expect(held.skippedInUsePaths, hasLength(1));
        expect(await fileA.exists(), isTrue);
        expect(
          (await manager.manifestStore.load()).find('book', 'a'),
          isNotNull,
        );
      } finally {
        release();
      }
      final results = await Future.wait(
        ['a', 'b'].map(
          (chapter) => manager.deleteOfflineChapterDetailed('book', chapter),
        ),
      );
      expect(results.map((r) => r.deletedFiles), [1, 1]);
      final reopened = LibraryStore(directory: vault);
      expect((await OfflineManifestStore(reopened).load()).manifests, isEmpty);
      expect((await OfflineQueueStore(reopened).load()).tasks, isEmpty);
    },
  );

  test(
    'H05 corrupted compressed content cannot complete an offline page',
    () async {
      final bytes = List<int>.of(_png)
        ..[41] = 0
        ..[42] = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.headers.contentType = ContentType('image', 'png');
        req.response.contentLength = bytes.length;
        req.response.add(bytes);
        await req.response.close();
      });
      final source = _source('source', 'http://127.0.0.1:${server.port}');
      final manager = OfflineDownloadManager(
        store: store,
        httpClient: IOClient(_RealHttpOverrides().createHttpClient(null)),
        pageListResolver: (_, _) async => [
          MangaImage(url: '${source.baseUrl}/page'),
        ],
        sourceLookup: (_) => source,
      );
      final task = await manager.enqueueChapter(
        bookId: 'book',
        bookTitle: 'Book',
        sourceId: source.id,
        chapterId: 'one',
        chapterTitle: 'One',
        chapterUrl: '${source.baseUrl}/one',
      );
      expect(
        (await manager.runTask(task.taskKey)).status,
        OfflineTaskStatus.failed,
      );
      expect((await manager.manifestStore.load()).find('book', 'one'), isNull);
    },
  );

  test('H02 strips signatures on relative and absolute URLs, retaining ordered values', () async {
    const clean = '/chap?tag=2&chapter=3&tag=1';
    final book = BookItem.fromJson({
      'id': 'book',
      'title': 'Book',
      'format': 'onlineManga',
      'sourceId': 'source',
      'remoteBookUrl': '/chap?tag=2&ToKeN=CANARY&chapter=3&tag=1',
      'urlAliases': ['https://example.invalid/chap?X-Amz-Signature=CANARY'],
    });
    await store.saveBooks([book]);
    final follows = MangaFollowService(
      store: store,
      followStore: MangaFollowStore(store),
      tocFetcher: (_, _) async => const [
        MangaChapter(title: 'One', url: '/chap?%74oken=CANARY&chapter=3'),
      ],
    );
    await follows.followBook(book);
    await follows.refreshBook(book.id);
    final archive = p.join(vault.path, 'synthetic.lrbak');
    await LibraryBackupService(store).exportBackup(outputPath: archive);
    final restoredDir = await Directory(p.join(vault.path, 'restored'))
        .create();
    final restored = LibraryStore(directory: restoredDir);
    expect(
      (await LibraryBackupService(restored).restoreBackup(backupPath: archive))
          .success,
      isTrue,
    );
    final result = (await restored.loadBooks()).single;
    expect(result.remoteBookUrl, clean);
    expect(result.urlAliases, ['https://example.invalid/chap']);
    final chapter = (await MangaFollowStore(
      restored,
    ).load()).records[book.id]!.chapters.single;
    expect(chapter.url, '/chap?chapter=3');
  });

  test('M01 independent search and TOC choices survive source import', () {
    final local = _source('source', 'https://example.invalid').copyWith(
      ruleJson:
          '{"ruleSearch":{"name":"local"},"ruleToc":{"chapterName":"old"}}',
    );
    final incoming = local.copyWith(
      ruleJson:
          '{"ruleSearch":{"name":"new"},"ruleToc":{"chapterName":"incoming"}}',
    );
    final plan = SourceImportPlanner.plan(
      existing: [local],
      incoming: [incoming],
    );
    final result = SourceImportPlanner.applyDecisions(
      existing: [local],
      plan: plan,
      overrides: {0: SourceImportAction.merge},
      fieldPolicies: {
        0: SourceMergeFieldPolicy.custom(SourceMergeFieldPolicy.preferLocal, {
          'ruleJson.ruleSearch': true,
          'ruleJson.ruleToc': false,
        }),
      },
    );
    expect(jsonDecode(result.sources.single.ruleJson), {
      'ruleSearch': {'name': 'local'},
      'ruleToc': {'chapterName': 'incoming'},
    });
  });

  testWidgets(
    'M02 production delivery persists and deduplicates alerts across restart',
    (tester) async {
      await tester.runAsync(() async {
        const bookId = 'book';
        final event = FollowNotificationEvent(
          eventId: 'event',
          bookId: bookId,
          bookTitle: 'Book',
          chapterInternalId: 'ch',
          chapterTitle: 'New chapter',
          createdAt: DateTime(2026),
        );
        final first = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        try {
          expect(
            await first.read(followNotificationDelivererProvider)([event]),
            isTrue,
          );
        } finally {
          first.dispose();
        }
        final second = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(
              LibraryStore(directory: vault),
            ),
          ],
        );
        addTearDown(second.dispose);
        await second.read(followNotificationInboxProvider.notifier).ready;
        expect(
          second.read(followNotificationInboxProvider).single.chapterTitle,
          'New chapter',
        );
        expect(
          await second.read(followNotificationDelivererProvider)([event]),
          isTrue,
        );
        expect(second.read(followNotificationInboxProvider), hasLength(1));
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: second,
            child: MaterialApp(
              home: Scaffold(body: MangaFollowsSheet(onOpenBook: (_) {})),
            ),
          ),
        );
      });
      await tester.pump();
      await tester.tap(find.text('追更提醒'));
      await tester.pumpAndSettle();
      expect(find.text('New chapter'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets('H01 compatibility export button writes a v1 archive', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [libraryStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    await tester.runAsync(() async {
      await store.saveBooks([
        BookItem.fromJson({
          'id': 'book',
          'title': 'Book',
          'format': 'onlineManga',
        }),
      ]);
      await container.read(libraryProvider.notifier).ready;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: StorageAndBackupCard()),
          ),
        ),
      );
    });
    await tester.pump();
    final button = find.text('旧版兼容导出');
    expect(button, findsOneWidget);
    await tester.runAsync(() => tester.tap(button));
    final deadline = DateTime.now().add(const Duration(seconds: 6));
    while (DateTime.now().isBefore(deadline)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 20));
      if (find.textContaining('已导出整库备份').evaluate().isNotEmpty) break;
    }
    expect(find.textContaining('已导出整库备份'), findsOneWidget);
    final manifest = await tester.runAsync(() async {
      final dir = Directory(p.join(vault.path, 'backups'));
      final archive = await dir
          .list()
          .where((e) => e.path.endsWith('.lrbak'))
          .single;
      final entries = ZipDecoder().decodeBytes(
        await File(archive.path).readAsBytes(),
      );
      return jsonDecode(
        utf8.decode(entries.findFile('manifest.json')!.content as List<int>),
      );
    });
    expect(manifest['formatVersion'], 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });
  testWidgets(
    'H08 queue button resumes queued work and holds when space is unknown',
    (tester) async {
      late HttpServer server;
      late OfflineDownloadManager manager;
      late OfflineDownloadTask task;
      late ProviderContainer container;
      var hits = 0;
      int? bytesAvailable;
      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          hits++;
          req.response.headers.contentType = ContentType('image', 'png');
          req.response.add(_png);
          await req.response.close();
        });
        final source = _source('source', 'http://127.0.0.1:${server.port}');
        final client = IOClient(_RealHttpOverrides().createHttpClient(null));
        addTearDown(client.close);
        manager = OfflineDownloadManager(
          store: store,
          httpClient: client,
          availableSpaceProvider: () async => bytesAvailable,
          pageListResolver: (_, _) async => [
            MangaImage(url: '${source.baseUrl}/page'),
          ],
          sourceLookup: (_) => source,
        );
        task = await manager.enqueueChapter(
          bookId: 'book',
          bookTitle: 'Book',
          sourceId: source.id,
          chapterId: 'one',
          chapterTitle: 'One',
          chapterUrl: '${source.baseUrl}/one',
        );
        container = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            offlineDownloadManagerProvider.overrideWithValue(manager),
          ],
        );
        await container.read(offlineDownloadProvider.notifier).ready;
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const MaterialApp(
              home: Scaffold(body: OfflineDownloadsSheet()),
            ),
          ),
        );
      });
      addTearDown(() => tester.runAsync(() => server.close(force: true)));
      addTearDown(container.dispose);
      await tester.pump();
      final continueButton = find.text('继续排队下载');
      expect(continueButton, findsOneWidget);
      await tester.runAsync(() => tester.tap(continueButton));
      Future<void> waitFor(OfflineTaskStatus status) async {
        for (var i = 0; i < 200; i++) {
          final current = container
              .read(offlineDownloadProvider)
              .tasks[task.taskKey]
              ?.status;
          if (current == status) return;
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump(const Duration(milliseconds: 15));
        }
        fail('Expected queue state $status');
      }

      await waitFor(OfflineTaskStatus.waitingSpace);
      expect(hits, 0);
      bytesAvailable = 1024 * 1024 * 1024;
      await tester.runAsync(() => tester.tap(find.byTooltip('重试失败项')));
      await waitFor(OfflineTaskStatus.completed);
      expect(hits, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets('M01 per-field import choices reach persisted rules', (
    tester,
  ) async {
    final local = _source('source', 'https://example.invalid').copyWith(
      ruleJson:
          '{"ruleSearch":{"name":"local"},"ruleToc":{"chapterName":"old"}}',
    );
    final incoming = local.copyWith(
      ruleJson:
          '{"ruleSearch":{"name":"new"},"ruleToc":{"chapterName":"incoming"}}',
    );
    final container = ProviderContainer(
      overrides: [libraryStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    await tester.runAsync(() async {
      await store.saveBookSources([local]);
      await container.read(bookSourcesProvider.notifier).ready;
    });
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Consumer(
            builder: (context, ref, child) {
              return Scaffold(
                body: FilledButton(
                  onPressed: () => showSourceImportPreviewAndCommit(
                    ref,
                    context,
                    jsonEncode([incoming.toJson()]),
                    existingGroups: const [],
                  ),
                  child: const Text('打开合并预览'),
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开合并预览'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('选择处理策略与字段方向'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('逐字段合并'));
    await tester.pumpAndSettle();
    final search = find.byKey(
      const ValueKey('merge-field-ruleJson.ruleSearch'),
    );
    expect(search, findsOneWidget);
    await tester.tap(search);
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存选择'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.textContaining('导入选中')));
    for (var i = 0; i < 200; i++) {
      if (container.read(bookSourcesProvider).single.configVersion >
          local.configVersion) {
        break;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    final saved = await tester.runAsync(
      () => LibraryStore(directory: vault).loadBookSources(),
    );
    final parsed = jsonDecode(saved!.single.ruleJson) as Map<String, dynamic>;
    expect(parsed['ruleSearch'], {'name': 'local'});
    expect(parsed['ruleToc'], {'chapterName': 'incoming'});
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _RealHttpOverrides extends HttpOverrides {}
