import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/manga/manga_follow.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/manga.dart';
import 'package:lumina_read/core/offline/offline_download.dart';
import 'package:lumina_read/core/sources/bulk_source_import.dart';
import 'package:lumina_read/core/sources/manga_source_engine.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/storage/library_backup_service.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/storage_manager_service.dart';
import 'package:lumina_read/features/discover/book_source_detail_screen.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/discover/source_transfer.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/manga/manga_follow_provider.dart';
import 'package:lumina_read/features/manga/offline_download_provider.dart';
import 'package:lumina_read/features/reader/online_manga_reader_screen.dart';

/// Minimal structurally valid 1x1 transparent PNG.
final Uint8List _kValidPng = Uint8List.fromList(
  base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
  ),
);

/// Minimal valid 1x1 PNG with extra trailing bytes to make measurable sizes.
Uint8List _sizedValidPng(int targetBytes) {
  if (targetBytes <= _kValidPng.length) return _kValidPng;
  final out = Uint8List(targetBytes);
  out.setRange(0, _kValidPng.length, _kValidPng);
  for (var i = _kValidPng.length; i < targetBytes; i++) {
    out[i] = (i * 31) & 0xFF;
  }
  return out;
}

BookItem _onlineMangaBook({
  required String id,
  required String title,
  required String sourceId,
  required String remoteBookUrl,
  String author = '作者',
  String? remoteWorkId,
  int currentPage = 1,
  double progress = 0,
  List<BookmarkEntry> bookmarks = const [],
}) => BookItem(
  id: id,
  title: title,
  author: author,
  format: BookFormat.onlineManga,
  filePath: '',
  fileHash: 'hash_$id',
  fileSize: 0,
  accentColorValue: 0xFF274060,
  addedAt: DateTime(2026, 12, 1),
  sourceId: sourceId,
  remoteBookUrl: remoteBookUrl,
  remoteWorkId: remoteWorkId,
  currentPage: currentPage,
  progress: progress,
  bookmarks: bookmarks,
);

class _SpyMangaSourceEngine extends MangaSourceEngine {
  _SpyMangaSourceEngine({
    required this.chaptersByBook,
    required this.pagesByChapter,
  });

  final Map<String, List<MangaChapter>> chaptersByBook;
  final Map<String, List<MangaImage>> pagesByChapter;
  final List<String> cancelledGroups = <String>[];
  final List<String> clearedSessions = <String>[];

  @override
  Future<void> cancelGroup(String groupId) async {
    cancelledGroups.add(groupId);
  }

  @override
  Future<void> clearSession(String sourceId) async {
    clearedSessions.add(sourceId);
  }

  @override
  Future<MangaBookInfo> bookInfo(
    BookSource source,
    String bookUrl, {
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    return MangaBookInfo(
      title: '测试漫画',
      author: '作者',
      bookUrl: bookUrl,
      tocUrl: bookUrl,
    );
  }

  @override
  Future<List<MangaChapter>> chapters(
    BookSource source,
    String bookUrl, {
    Map<String, dynamic> book = const {},
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    return chaptersByBook[bookUrl] ?? const [];
  }

  @override
  Future<MangaPageBundle> pages(
    BookSource source,
    String chapterUrl, {
    Map<String, dynamic> book = const {},
    Map<String, dynamic> chapter = const {},
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    return MangaPageBundle(
      chapterTitle: chapter['title']?.toString() ?? '',
      images: pagesByChapter[chapterUrl] ?? const [],
    );
  }
}

class _FailLoadPresetStore extends LibraryStore {
  _FailLoadPresetStore({super.directory});

  @override
  Future<List<String>> loadGlobalSearchSourceIds() async {
    throw StateError('模拟读取全局搜索预设失败');
  }
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Timed out waiting for condition');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 60));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  HttpOverrides? savedOverrides;
  late Directory tempRoot;

  setUp(() async {
    savedOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempRoot = await Directory.systemTemp.createTemp('lumina_v171_p2_');
  });

  tearDown(() async {
    HttpOverrides.global = savedOverrides;
    if (await tempRoot.exists()) {
      try {
        await tempRoot.delete(recursive: true);
      } catch (_) {}
    }
  });

  group('M01 — Source Rebind, Field-Keep Direction & Unified Delete Impact', () {
    testWidgets(
      'M01-A: Conflict preview lets user choose preferLocal vs preferIncoming while preserving B01 credential isolation',
      (tester) async {
        final store = LibraryStore(directory: tempRoot);
        const localSource = BookSource(
          id: 'src_conflict_01',
          name: '本地精选源',
          description: '',
          type: BookSourceType.customJson,
          baseUrl: 'https://same.example.test',
          searchUrlTemplate: 'https://same.example.test/local?q={query}',
          parentGroup: '本地组',
          listPath: 'items',
          titleKey: 'local_title',
          cookieHeader: 'sid=local_secret_m01',
          authUsername: 'alice',
          authPassword: 'pw_local_secret',
          ruleJson: '{"rule":"local_v1"}',
        );
        await tester.runAsync(() => store.saveBookSources([localSource]));

        final incomingSameOrigin = localSource.copyWith(
          name: '新包改名源',
          description: '来自新包的补充描述',
          searchUrlTemplate: 'https://same.example.test/incoming?q={query}',
          titleKey: 'incoming_title',
          ruleJson: '{"rule":"incoming_v2"}',
          cookieHeader: '',
          authUsername: '',
          authPassword: '',
        );
        final payloadJson = jsonEncode([incomingSameOrigin.toJson()]);

        final container = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);
        await tester.runAsync(() async {
          await container.read(bookSourcesProvider.notifier).reload();
        });

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Consumer(
                builder: (context, ref, _) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      onPressed: () => showSourceImportPreviewAndCommit(
                        ref,
                        context,
                        payloadJson,
                        existingGroups: const ['本地组'],
                      ),
                      child: const Text('打开导入预览'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        // 1) Open preview and choose "合并保留（优先保留本地规则）"
        await tester.tap(find.text('打开导入预览'));
        await tester.pumpAndSettle();
        expect(find.textContaining('书源导入预览'), findsOneWidget);

        await tester.tap(find.byTooltip('选择处理策略与字段方向'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('合并保留（优先保留本地规则）'));
        await tester.pumpAndSettle();
        expect(find.textContaining('优先保留本地规则'), findsOneWidget);

        await tester.tap(find.textContaining('导入选中'));
        await _pumpUntil(
          tester,
          () => container.read(bookSourcesProvider).single.configVersion >= 2,
        );
        await tester.pumpAndSettle();

        var saved = container.read(bookSourcesProvider).single;
        expect(saved.name, '本地精选源');
        expect(
          saved.searchUrlTemplate,
          'https://same.example.test/local?q={query}',
        );
        expect(saved.ruleJson, '{"rule":"local_v1"}');
        // Empty local description filled from incoming!
        expect(saved.description, '来自新包的补充描述');
        // Same-origin credentials preserved
        expect(saved.cookieHeader, 'sid=local_secret_m01');

        // 2) Now import with "更新覆盖（优先新包规则）" onto a DIFFERENT origin ->
        // incoming rules win AND B01 drops old origin credentials!
        final crossOriginPayload = jsonEncode([
          incomingSameOrigin
              .copyWith(
                baseUrl: 'https://evil-new-host.example.test',
                searchUrlTemplate:
                    'https://evil-new-host.example.test/incoming?q={query}',
              )
              .toJson(),
        ]);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Consumer(
                builder: (context, ref, _) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      onPressed: () => showSourceImportPreviewAndCommit(
                        ref,
                        context,
                        crossOriginPayload,
                        existingGroups: const ['本地组'],
                      ),
                      child: const Text('打开跨域导入'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开跨域导入'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('选择处理策略与字段方向'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('更新覆盖（优先新包规则）'));
        await tester.pumpAndSettle();
        await tester.tap(find.textContaining('导入选中'));
        await _pumpUntil(
          tester,
          () => container.read(bookSourcesProvider).single.configVersion >= 3,
        );
        await tester.pumpAndSettle();

        saved = container.read(bookSourcesProvider).single;
        expect(saved.name, '新包改名源');
        expect(saved.ruleJson, '{"rule":"incoming_v2"}');
        expect(saved.baseUrl, 'https://evil-new-host.example.test');
        // B01 credential isolation still enforced!
        expect(saved.cookieHeader, isEmpty);
        expect(saved.authUsername, isEmpty);
        expect(saved.authPassword, isEmpty);
      },
    );

    testWidgets(
      'M01-B: Single-source delete impact preview, cancel=0 writes, disable/delete stops requests, rebind preserves book & dedupes re-add',
      (tester) async {
        final store = LibraryStore(directory: tempRoot);
        final spyEngine = _SpyMangaSourceEngine(
          chaptersByBook: const {},
          pagesByChapter: const {},
        );
        const oldSource = BookSource(
          id: 'src_old_m01',
          name: '旧漫画源',
          description: '旧源',
          type: BookSourceType.legadoJs,
          baseUrl: 'https://old-comic.example.test',
          searchUrlTemplate: 'https://old-comic.example.test/s?q={query}',
        );
        const newSource = BookSource(
          id: 'src_new_m01',
          name: '新镜像漫画源',
          description: '新源',
          type: BookSourceType.legadoJs,
          baseUrl: 'https://new-comic.example.test',
          searchUrlTemplate: 'https://new-comic.example.test/s?q={query}',
        );
        final mangaBook = _onlineMangaBook(
          id: 'bk_m01_01',
          title: '星海漫游',
          author: '作者A',
          sourceId: oldSource.id,
          remoteBookUrl: 'https://old-comic.example.test/work/77',
          remoteWorkId: '77',
          currentPage: 5,
          progress: 0.4,
          bookmarks: [
            BookmarkEntry(
              id: 'bm_1',
              label: '精彩页',
              chapterIndex: 0,
              pageIndex: 4,
              excerpt: 'p5',
              createdAt: DateTime(2026, 12, 1),
            ),
          ],
        );

        await tester.runAsync(() async {
          await store.saveBookSources([oldSource, newSource]);
          await store.saveBooks([mangaBook]);
          await store.saveGlobalSearchSourceIds([oldSource.id]);
          await store.saveGlobalSearchPresetConfigured(true);
          await MangaFollowStore(store).save(
            MangaFollowSnapshot(
              records: {
                mangaBook.id: MangaFollowRecord.initial(
                  bookId: mangaBook.id,
                  sourceId: oldSource.id,
                  bookTitle: mangaBook.title,
                  remoteBookUrl: mangaBook.remoteBookUrl!,
                ),
              },
            ),
          );
          final vault = await store.vaultDirectory();
          final ch1Dir = Directory(
            p.join(vault.path, 'offline', 'm01_b_ch1'),
          );
          await ch1Dir.create(recursive: true);
          final ch1Page = File(p.join(ch1Dir.path, 'p0000.png'));
          await ch1Page.writeAsBytes(_kValidPng, flush: true);
          final ch1Hash = await LibraryStore.computeFileSha256(ch1Page);
          await OfflineManifestStore(store).save(
            OfflineManifestSnapshot(
              manifests: {
                '${mangaBook.id}|ch1': OfflineChapterManifest(
                  bookId: mangaBook.id,
                  sourceId: oldSource.id,
                  chapterId: 'ch1',
                  chapterTitle: '第 1 话',
                  chapterUrl: 'https://old-comic.example.test/work/77/c1',
                  chapterKey: 'ck1',
                  contentVersion: 1,
                  orderIndex: 0,
                  totalPages: 1,
                  totalBytes: _kValidPng.length,
                  completed: true,
                  pages: [
                    OfflinePageRecord(
                      pageIndex: 0,
                      relativePath: p.relative(ch1Page.path, from: vault.path),
                      sizeBytes: _kValidPng.length,
                      sha256Hex: ch1Hash,
                      mimeType: 'image/png',
                      verified: true,
                    ),
                  ],
                  completedAt: DateTime(2026, 12, 1),
                ),
              },
            ),
          );
        });

        final container = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            mangaSourceEngineProvider.overrideWithValue(spyEngine),
          ],
        );
        addTearDown(container.dispose);
        await tester.runAsync(() async {
          await container.read(bookSourcesProvider.notifier).reload();
          await container.read(libraryProvider.notifier).reloadFromStore();
          await container.read(globalSearchPresetProvider.notifier).ready;
          await container.read(mangaFollowProvider.notifier).ready;
          await container.read(offlineDownloadProvider.notifier).ready;
        });

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: BookSourceDetailScreen(sourceId: oldSource.id),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1) Tap delete -> inspect full impact preview -> tap Cancel -> 0 writes!
        await tester.tap(find.byTooltip('删除此书源'));
        await _pumpUntil(
          tester,
          () => find.textContaining('关联书架作品 1 本').evaluate().isNotEmpty,
        );
        expect(find.textContaining('关联书架作品 1 本'), findsOneWidget);
        expect(find.textContaining('已被全局搜索预设引用'), findsOneWidget);
        expect(find.textContaining('关联追更 1 本'), findsOneWidget);
        expect(find.textContaining('离线章节 1 章'), findsOneWidget);

        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(container.read(bookSourcesProvider).length, 2);
        expect(
          container
              .read(bookSourcesProvider)
              .firstWhere((s) => s.id == oldSource.id)
              .enabled,
          isTrue,
        );
        expect(spyEngine.cancelledGroups, isEmpty);

        // 2) Tap delete -> choose "仅停用" -> stops requests & preserves all records!
        await tester.tap(find.byTooltip('删除此书源'));
        await _pumpUntil(
          tester,
          () => find.text('仅停用').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('仅停用'));
        await _pumpUntil(
          tester,
          () => !container
              .read(bookSourcesProvider)
              .firstWhere((s) => s.id == oldSource.id)
              .enabled,
        );
        await tester.pumpAndSettle();

        expect(
          container
              .read(bookSourcesProvider)
              .firstWhere((s) => s.id == oldSource.id)
              .enabled,
          isFalse,
        );
        expect(spyEngine.cancelledGroups, contains('source_${oldSource.id}'));
        expect(container.read(libraryProvider).books.single.bookmarks.length, 1);

        // 3) Open rebind dialog -> Cancel = 0 writes!
        await tester.tap(find.byTooltip('迁移 / 重绑书源'));
        await _pumpUntil(
          tester,
          () => find.text('确认重绑').evaluate().isNotEmpty,
        );
        expect(find.textContaining('迁移 / 重绑书源'), findsAtLeastNWidgets(1));
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(
          container.read(libraryProvider).books.single.sourceId,
          oldSource.id,
        );

        // 4) Open rebind dialog -> Confirm rebind -> migrates book/preset/follow
        //    AND re-adding the book via old URL hits the SAME book (0 dup)!
        await tester.tap(find.byTooltip('迁移 / 重绑书源'));
        await _pumpUntil(
          tester,
          () => find.text('确认重绑').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('确认重绑'));
        await _pumpUntil(
          tester,
          () => find.textContaining('已将「旧漫画源」重绑至').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();

        final migratedBook = container.read(libraryProvider).books.single;
        expect(migratedBook.sourceId, newSource.id);
        expect(
          migratedBook.remoteBookUrl,
          'https://new-comic.example.test/work/77',
        );
        expect(
          migratedBook.urlAliases,
          contains('https://old-comic.example.test/work/77'),
        );
        expect(migratedBook.bookmarks.length, 1);
        expect(
          container.read(globalSearchPresetProvider),
          contains(newSource.id),
        );
        expect(
          container.read(mangaFollowProvider).records[mangaBook.id]?.sourceId,
          newSource.id,
        );

        // Re-adding via old URL hits original book instead of duplicating!
        BookItem? readded;
        var readdDone = false;
        container
            .read(libraryProvider.notifier)
            .addOnlineManga(
              title: mangaBook.title,
              author: mangaBook.author,
              sourceId: newSource.id,
              sourceName: newSource.name,
              bookUrl: 'https://old-comic.example.test/work/77',
            )
            .then((v) {
              readded = v;
              readdDone = true;
            });
        await _pumpUntil(tester, () => readdDone);
        expect(readded?.id, mangaBook.id);
        expect(container.read(libraryProvider).books.length, 1);

        // 5) Delete old source via unified dialog -> cancels requests & preserves records!
        spyEngine.cancelledGroups.clear();
        await tester.tap(find.byTooltip('删除此书源'));
        await _pumpUntil(
          tester,
          () => find.text('删除（保留记录）').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('删除（保留记录）'));
        await _pumpUntil(
          tester,
          () => !container
              .read(bookSourcesProvider)
              .any((s) => s.id == oldSource.id),
        );
        await tester.pumpAndSettle();

        expect(
          container.read(bookSourcesProvider).any((s) => s.id == oldSource.id),
          isFalse,
        );
        expect(spyEngine.cancelledGroups, contains('source_${oldSource.id}'));
        expect(container.read(libraryProvider).books.length, 1);
        expect(container.read(libraryProvider).books.single.bookmarks.length, 1);
      },
    );
  });

  group('M02 — Follow Notification Permission/Retry & Reader Read-State Lifecycle', () {
    testWidgets(
      'M02-A: Permission denied -> pending -> delivery failure -> retry -> 0 duplicates across refresh & restart',
      (tester) async {
        final store = LibraryStore(directory: tempRoot);
        const source = BookSource(
          id: 'src_m02',
          name: '追更测试源',
          description: '追更测试',
          type: BookSourceType.legadoJs,
          baseUrl: 'https://follow.example.test',
          searchUrlTemplate: 'https://follow.example.test/s?q={query}',
        );
        final book = _onlineMangaBook(
          id: 'bk_m02',
          title: '追更物语',
          author: '作者B',
          sourceId: source.id,
          remoteBookUrl: 'https://follow.example.test/book/1',
        );

        final liveChapters = <MangaChapter>[
          const MangaChapter(
            id: 'c1',
            title: '第 1 话',
            url: 'https://follow.example.test/c1',
          ),
          const MangaChapter(
            id: 'c2',
            title: '第 2 话',
            url: 'https://follow.example.test/c2',
          ),
        ];
        final spyEngine = _SpyMangaSourceEngine(
          chaptersByBook: {book.remoteBookUrl!: liveChapters},
          pagesByChapter: const {},
        );
        var delivererShouldFail = false;
        final deliveredLog = <FollowNotificationEvent>[];

        await tester.runAsync(() async {
          await store.saveBookSources([source]);
          await store.saveBooks([book]);
          await store.saveFollowNotificationPermission('denied');
        });

        final container = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            mangaSourceEngineProvider.overrideWithValue(spyEngine),
            followNotificationDelivererProvider.overrideWithValue((events) async {
              if (delivererShouldFail) return false;
              deliveredLog.addAll(events);
              return true;
            }),
          ],
        );
        addTearDown(container.dispose);

        await tester.runAsync(() async {
          await container.read(bookSourcesProvider.notifier).reload();
          await container.read(libraryProvider.notifier).reloadFromStore();
          await container.read(mangaFollowProvider.notifier).ready;
          await container.read(mangaFollowProvider.notifier).toggleFollow(book);
          await container
              .read(mangaFollowProvider.notifier)
              .setNotifications(book.id, true);
          // Baseline snapshot (C1..C2)
          await container
              .read(mangaFollowProvider.notifier)
              .refreshSingle(book.id);
        });
        expect(deliveredLog, isEmpty);

        // Publish C3 while permission is DENIED -> queued in pending, 0 delivered, notifiedEventIds still empty!
        liveChapters.add(
          const MangaChapter(
            id: 'c3',
            title: '第 3 话',
            url: 'https://follow.example.test/c3',
          ),
        );
        final deniedRes = await tester.runAsync(
          () => container
              .read(mangaFollowProvider.notifier)
              .refreshSingle(book.id),
        );
        expect(deniedRes!.succeeded, isTrue);
        expect(deniedRes.notifications, isEmpty);
        expect(deliveredLog, isEmpty);
        var rec = container.read(mangaFollowProvider).records[book.id]!;
        expect(rec.pendingNotifications.length, 1);
        expect(rec.notifiedEventIds, isEmpty);
        expect(
          rec.lastNotificationStatus,
          FollowNotificationDeliveryStatus.denied,
        );

        // Mount real MangaFollowsSheet; inject delivery failure then grant permission -> fails safely & stays pending!
        delivererShouldFail = true;
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Scaffold(body: MangaFollowsSheet(onOpenBook: (_) {})),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('通知权限：已拒绝'), findsOneWidget);
        expect(find.text('重发待发通知 (1)'), findsOneWidget);

        await tester.runAsync(() => tester.tap(find.text('通知权限：已拒绝')));
        await _pumpUntil(
          tester,
          () =>
              container
                  .read(mangaFollowProvider)
                  .records[book.id]
                  ?.lastNotificationStatus ==
              FollowNotificationDeliveryStatus.failed,
        );
        await tester.pumpAndSettle();

        rec = container.read(mangaFollowProvider).records[book.id]!;
        expect(
          container.read(mangaFollowProvider).notificationPermission,
          FollowNotificationPermission.granted,
        );
        expect(deliveredLog, isEmpty);
        expect(rec.pendingNotifications.length, 1);
        expect(rec.notifiedEventIds, isEmpty);
        expect(
          rec.lastNotificationStatus,
          FollowNotificationDeliveryStatus.failed,
        );

        // Now deliverer succeeds -> tap "重发待发通知 (1)" -> delivered ONCE!
        delivererShouldFail = false;
        await tester.runAsync(() => tester.tap(find.text('重发待发通知 (1)')));
        await _pumpUntil(
          tester,
          () =>
              container
                  .read(mangaFollowProvider)
                  .records[book.id]
                  ?.lastNotificationStatus ==
              FollowNotificationDeliveryStatus.delivered,
        );
        await tester.pumpAndSettle();

        rec = container.read(mangaFollowProvider).records[book.id]!;
        expect(deliveredLog.length, 1);
        expect(deliveredLog.single.chapterTitle, '第 3 话');
        expect(rec.pendingNotifications, isEmpty);
        expect(rec.notifiedEventIds.length, 1);
        expect(
          rec.lastNotificationStatus,
          FollowNotificationDeliveryStatus.delivered,
        );

        // Repeated refresh -> 0 duplicates!
        await tester.runAsync(
          () => container
              .read(mangaFollowProvider.notifier)
              .refreshSingle(book.id),
        );
        expect(deliveredLog.length, 1);

        // Cold restart new container -> permission persists & refresh produces 0 duplicates!
        final restarted = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            mangaSourceEngineProvider.overrideWithValue(spyEngine),
            followNotificationDelivererProvider.overrideWithValue((events) async {
              deliveredLog.addAll(events);
              return true;
            }),
          ],
        );
        addTearDown(restarted.dispose);
        await tester.runAsync(() async {
          await restarted.read(bookSourcesProvider.notifier).reload();
          await restarted.read(mangaFollowProvider.notifier).ready;
          await restarted
              .read(mangaFollowProvider.notifier)
              .refreshSingle(book.id);
        });
        expect(
          restarted.read(mangaFollowProvider).notificationPermission,
          FollowNotificationPermission.granted,
        );
        expect(deliveredLog.length, 1);
      },
    );

    testWidgets(
      'M02-B: Real OnlineMangaReaderScreen — open=reading, genuine read=read, manual unread=unread; fast-scrub/skip/prefetch/download never falsely mark read',
      (tester) async {
        late HttpServer server;
        late String baseUrl;
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          baseUrl = 'http://127.0.0.1:${server.port}';
          server.listen((req) async {
            req.response.headers.contentType = ContentType('image', 'png');
            req.response.add(_kValidPng);
            await req.response.close();
          });
        });
        addTearDown(
          () async => tester.runAsync(() => server.close(force: true)),
        );

        final store = LibraryStore(directory: tempRoot);
        final source = BookSource(
          id: 'src_m02_reader',
          name: '阅读态测试源',
          description: '阅读态测试',
          type: BookSourceType.legadoJs,
          baseUrl: baseUrl,
          searchUrlTemplate: '$baseUrl/s?q={query}',
        );
        final book = _onlineMangaBook(
          id: 'bk_m02_reader',
          title: '阅读状态漫',
          author: '作者C',
          sourceId: source.id,
          remoteBookUrl: '$baseUrl/work/read-state',
        );
        final chapters = [
          MangaChapter(id: 'ch0', title: '第 1 话', url: '$baseUrl/ch0'),
          MangaChapter(id: 'ch1', title: '第 2 话', url: '$baseUrl/ch1'),
          MangaChapter(id: 'ch2', title: '第 3 话', url: '$baseUrl/ch2'),
        ];
        final pagesByChapter = {
          for (final ch in chapters)
            ch.url: [
              for (var pIdx = 0; pIdx < 4; pIdx++)
                MangaImage(url: '${ch.url}/p$pIdx.png'),
            ],
        };
        final spyEngine = _SpyMangaSourceEngine(
          chaptersByBook: {book.remoteBookUrl!: chapters},
          pagesByChapter: pagesByChapter,
        );

        await tester.runAsync(() async {
          await store.saveBookSources([source]);
          await store.saveBooks([book]);
          await store.saveSettings(
            const ReaderSettings(
              comicLayout: ComicLayoutMode.single,
              comicRtl: false,
            ),
          );
        });

        final container = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            mangaSourceEngineProvider.overrideWithValue(spyEngine),
          ],
        );
        addTearDown(container.dispose);

        await tester.runAsync(() async {
          await container.read(bookSourcesProvider.notifier).reload();
          await container.read(libraryProvider.notifier).reloadFromStore();
          await container.read(offlineDownloadProvider.notifier).ready;
          await container.read(mangaFollowProvider.notifier).ready;
          await container.read(mangaFollowProvider.notifier).toggleFollow(book);
          await container
              .read(mangaFollowProvider.notifier)
              .refreshSingle(book.id);
        });

        ChapterReadState stateOf(String sourceChapId) => container
            .read(mangaFollowProvider)
            .records[book.id]!
            .chapters
            .firstWhere((c) => c.sourceChapterId == sourceChapId)
            .readState;

        // Initial baseline snapshot marks chapters as `unknown` per M2-A spec;
        // newly discovered chapters after baseline start as `unread`.
        expect(stateOf('ch0'), ChapterReadState.unknown);
        expect(stateOf('ch1'), ChapterReadState.unknown);
        expect(stateOf('ch2'), ChapterReadState.unknown);

        // 1) Download ch2 offline -> MUST stay non-read (offline download never marks read!)
        await tester.runAsync(
          () => container.read(offlineDownloadProvider.notifier).downloadChapter(
                book: book,
                chapter: chapters[2],
                orderIndex: 2,
                totalBookChapters: chapters.length,
              ),
        );
        expect(stateOf('ch2'), ChapterReadState.unknown);

        // 2) Open real OnlineMangaReaderScreen on ch0 -> ch0 becomes `reading` (not `read`)
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(home: OnlineMangaReaderScreen(book: book)),
          ),
        );
        await _pumpUntil(
          tester,
          () => stateOf('ch0') == ChapterReadState.reading,
        );
        expect(stateOf('ch0'), ChapterReadState.reading);
        // Prefetch around page 0 never marks ch0 or later chapters as read
        expect(stateOf('ch1'), ChapterReadState.unknown);
        expect(stateOf('ch2'), ChapterReadState.unknown);

        // 3) Toggle chrome & fast-scrub slider straight to last page -> MUST NOT mark ch0 as read!
        final viewportCenter = tester.getCenter(
          find.byType(OnlineMangaReaderScreen),
        );
        await tester.tapAt(viewportCenter);
        await tester.pumpAndSettle();

        final slider = find.byType(Slider);
        expect(slider, findsOneWidget);
        final sliderBox = tester.getRect(slider);
        await tester.tapAt(Offset(sliderBox.right - 4, sliderBox.center.dy));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pumpAndSettle();
        expect(stateOf('ch0'), ChapterReadState.reading);

        // 4) Tap "下一章" (chapter skip) -> ch0 MUST still be `reading`, ch1 becomes `reading`!
        await tester.tap(find.text('下一章'));
        await _pumpUntil(
          tester,
          () => stateOf('ch1') == ChapterReadState.reading,
        );
        expect(stateOf('ch0'), ChapterReadState.reading);
        expect(stateOf('ch1'), ChapterReadState.reading);

        // Organically turn pages 0 -> 1 -> 2 -> 3 by tapping right edge
        final size = tester.getSize(find.byType(OnlineMangaReaderScreen));
        final rightEdge = Offset(size.width * 0.88, size.height * 0.5);
        for (var step = 0; step < 3; step++) {
          await tester.tapAt(rightEdge);
          await tester.pump(const Duration(milliseconds: 350));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 60));
        }
        await _pumpUntil(
          tester,
          () => stateOf('ch1') == ChapterReadState.read,
        );
        expect(stateOf('ch1'), ChapterReadState.read);
        expect(stateOf('ch2'), ChapterReadState.unknown);

        // 5) Open MangaFollowsSheet -> "章节已读管理" -> tap "标为未读" on ch1 -> returns to `unread`!
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Scaffold(body: MangaFollowsSheet(onOpenBook: (_) {})),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('章节已读管理'));
        await tester.pumpAndSettle();
        expect(find.text('标为未读'), findsOneWidget);
        await tester.tap(find.text('标为未读'));
        await _pumpUntil(
          tester,
          () => stateOf('ch1') == ChapterReadState.unread,
        );
        expect(stateOf('ch1'), ChapterReadState.unread);

        // Drain dart:io HttpClient's 15s keep-alive idle timers in FakeAsync.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 20));
      },
    );
  });

  group('M03 — Multi-Chapter Download, Live Progress, Per-Book Cleanup & Concurrency', () {
    testWidgets(
      'M03-A: Multi-chapter selection UI, live per-page progress, single-task retry, and per-book cleanup preview + actual reclaimed bytes',
      (tester) async {
        var failCh1Once = true;
        late HttpServer server;
        late String baseUrl;
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          baseUrl = 'http://127.0.0.1:${server.port}';
          server.listen((req) async {
            if (req.uri.path.startsWith('/ch1/') && failCh1Once) {
              req.response.statusCode = HttpStatus.internalServerError;
              await req.response.close();
              return;
            }
            req.response.headers.contentType = ContentType('image', 'png');
            req.response.add(_sizedValidPng(2048));
            await req.response.close();
          });
        });
        addTearDown(
          () async => tester.runAsync(() => server.close(force: true)),
        );

        final store = LibraryStore(directory: tempRoot);
        final source = BookSource(
          id: 'src_m03',
          name: '多章下载源',
          description: '多章下载',
          type: BookSourceType.legadoJs,
          baseUrl: baseUrl,
          searchUrlTemplate: '$baseUrl/s?q={query}',
        );
        final book = _onlineMangaBook(
          id: 'bk_m03_a',
          title: '机甲传说',
          author: '作者D',
          sourceId: source.id,
          remoteBookUrl: '$baseUrl/work/m03a',
        );
        final chapters = [
          MangaChapter(id: 'c0', title: '第 1 话', url: '$baseUrl/ch0'),
          MangaChapter(id: 'c1', title: '第 2 话', url: '$baseUrl/ch1'),
          MangaChapter(id: 'c2', title: '第 3 话', url: '$baseUrl/ch2'),
        ];
        final pagesByChapter = {
          for (final ch in chapters)
            ch.url: [
              for (var i = 0; i < 3; i++) MangaImage(url: '${ch.url}/p$i.png'),
            ],
        };
        final spyEngine = _SpyMangaSourceEngine(
          chaptersByBook: {book.remoteBookUrl!: chapters},
          pagesByChapter: pagesByChapter,
        );

        await tester.runAsync(() async {
          await store.saveBookSources([source]);
          await store.saveBooks([book]);
        });

        final container = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            mangaSourceEngineProvider.overrideWithValue(spyEngine),
          ],
        );
        addTearDown(container.dispose);

        final liveVerifiedSnapshots = <int>[];
        await tester.runAsync(() async {
          await container.read(bookSourcesProvider.notifier).reload();
          await container.read(libraryProvider.notifier).reloadFromStore();
          await container.read(offlineDownloadProvider.notifier).ready;
          container.read(offlineDownloadManagerProvider).addTaskListener((t) {
            if (t.chapterId == 'c0' && t.verifiedPages.isNotEmpty) {
              liveVerifiedSnapshots.add(t.verifiedPages.length);
            }
          });
        });

        // 1) Open OnlineMangaReaderScreen -> open chapter list -> select multi-download -> pick Ch0 & Ch1!
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(home: OnlineMangaReaderScreen(book: book)),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
        );

        // Reveal top bar and open chapter list
        await tester.tapAt(
          tester.getCenter(find.byType(OnlineMangaReaderScreen)),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('章节目录'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('批量下载'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('第 1 话'));
        await tester.pump();
        await tester.tap(find.text('第 2 话'));
        await tester.pump();
        // The Windows probe launches PowerShell. Run it on the real clock
        // before pumping virtual frames against the real HTTP fixture.
        if (Platform.isWindows) {
          final free = await tester.runAsync(() async {
            final vault = await store.vaultDirectory();
            return StorageManagerService.probeAvailableSpaceBytes(
              vault,
              forceRefresh: true,
            );
          });
          expect(free, greaterThanOrEqualTo(64 * 1024 * 1024));
        }
        await tester.tap(find.text('下载选中 (2)'));

        try {
          await _pumpUntil(
            tester,
            () {
              final tasks =
                  container.read(offlineDownloadProvider).tasks.values;
              return tasks.any(
                    (t) =>
                        t.chapterId == 'c0' &&
                        t.status == OfflineTaskStatus.completed,
                  ) &&
                  tasks.any(
                    (t) =>
                        t.chapterId == 'c1' &&
                        t.status == OfflineTaskStatus.failed,
                  );
            },
            timeout: const Duration(seconds: 12),
          );
        } catch (e) {
          final snap = container
              .read(offlineDownloadProvider)
              .tasks
              .values
              .map((t) => '${t.chapterId}:${t.status}:${t.verifiedPages.length}/${t.totalPages}:${t.lastError}')
              .join(' | ');
          fail('M03-A wait failed ($e). Tasks=$snap');
        }

        // Live per-page progress was pushed progressively (1, 2, 3)!
        expect(liveVerifiedSnapshots, containsAllInOrder([1, 2, 3]));

        // 2) Open OfflineDownloadsSheet -> retry failed c1 -> completes!
        failCh1Once = false;
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Scaffold(body: OfflineDownloadsSheet(onOpenBook: (_) {})),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byTooltip('重试失败项'), findsOneWidget);
        await tester.tap(find.byTooltip('重试失败项'));
        await _pumpUntil(
          tester,
          () =>
              container.read(offlineDownloadProvider).completedChapterCount ==
              2,
        );
        await tester.pumpAndSettle();

        // 3) Tap "按书清理" -> preview shows 2 chapters -> Cancel = 0 deletes!
        expect(find.text('按书清理'), findsOneWidget);
        await tester.tap(find.text('按书清理'));
        await _pumpUntil(
          tester,
          () => find.textContaining('离线章节：2 章').evaluate().isNotEmpty,
        );
        expect(find.textContaining('离线章节：2 章'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(
          container.read(offlineDownloadProvider).completedChapterCount,
          2,
        );

        // 4) Tap "按书清理" -> Confirm -> SnackBar reports actual reclaimed bytes & book record kept!
        await tester.tap(find.text('按书清理'));
        await _pumpUntil(
          tester,
          () => find.text('确认清理').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('确认清理'));
        await _pumpUntil(
          tester,
          () =>
              container.read(offlineDownloadProvider).completedChapterCount ==
                  0 &&
              find.textContaining('实际释放').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('实际释放'), findsOneWidget);
        expect(find.textContaining('删除 6 个文件'), findsOneWidget);
        expect(container.read(libraryProvider).books.single.id, book.id);

        // Drain dart:io HttpClient's 15s keep-alive idle timers in FakeAsync.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 20));
      },
    );

    test(
      'M03-B: Concurrent 2-book download, pause one chapter, per-book cleanup isolation, and separate .tmp-* accounting',
      () async {
        final holdBookBPage1 = Completer<void>();
        final bookBPage1Started = Completer<void>();
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final baseUrl = 'http://127.0.0.1:${server.port}';
        server.listen((req) async {
          if (req.uri.path == '/b/c0/p1.png') {
            if (!bookBPage1Started.isCompleted) bookBPage1Started.complete();
            await holdBookBPage1.future;
          }
          req.response.headers.contentType = ContentType('image', 'png');
          req.response.add(_sizedValidPng(3072));
          await req.response.close();
        });

        final store = LibraryStore(directory: tempRoot);
        final source = BookSource(
          id: 'src_conc',
          name: '并发源',
          description: '并发',
          type: BookSourceType.legadoJs,
          baseUrl: baseUrl,
          searchUrlTemplate: '$baseUrl/s?q={query}',
        );
        await store.saveBookSources([source]);

        final mgr = OfflineDownloadManager(
          store: store,
          sourceLookup: (id) => id == source.id ? source : null,
          pageListResolver: (task, token) async => [
            for (var i = 0; i < 2; i++)
              MangaImage(url: '${task.chapterUrl}/p$i.png'),
          ],
        );

        // Book A completes ch0; Book B starts ch0 (held mid-flight!) and pauses ch1.
        final tA0 = await mgr.enqueueChapter(
          bookId: 'book_a',
          bookTitle: '书A',
          sourceId: source.id,
          chapterId: 'a_c0',
          chapterTitle: 'A-1',
          chapterUrl: '$baseUrl/a/c0',
          orderIndex: 0,
        );
        final tB0 = await mgr.enqueueChapter(
          bookId: 'book_b',
          bookTitle: '书B',
          sourceId: source.id,
          chapterId: 'b_c0',
          chapterTitle: 'B-1',
          chapterUrl: '$baseUrl/b/c0',
          orderIndex: 0,
        );
        final tB1 = await mgr.enqueueChapter(
          bookId: 'book_b',
          bookTitle: '书B',
          sourceId: source.id,
          chapterId: 'b_c1',
          chapterTitle: 'B-2',
          chapterUrl: '$baseUrl/b/c1',
          orderIndex: 1,
        );
        await mgr.pauseTask(tB1.taskKey);

        // Create an orphaned idle .tmp-* dir alongside Book B's active .tmp-* dir.
        final vault = await store.vaultDirectory();
        final orphanTmp = Directory(
          p.join(vault.path, 'offline', '.tmp-orphan_idle'),
        );
        await orphanTmp.create(recursive: true);
        await File(
          p.join(orphanTmp.path, 'leftover.part'),
        ).writeAsBytes(Uint8List(1024));

        // Run Book A & Book B concurrently!
        final futA = mgr.runTask(tA0.taskKey);
        final futB = mgr.runTask(tB0.taskKey);

        await futA;
        await bookBPage1Started.future;

        // Verify .tmp-* is tracked separately in offlineTempBytes AND busy Book B tmp is NOT cleanable!
        final storageSvc = StorageManagerService(
          store,
          cacheDirectoryOverride: Directory(p.join(tempRoot.path, 'cache')),
          tempDirectoryOverride: Directory(p.join(tempRoot.path, 'tmp')),
        );
        final usageDuringDownload = await storageSvc.computeUsage();
        expect(
          usageDuringDownload.offlineDownloadsBytes,
          greaterThanOrEqualTo(6144),
        );
        expect(
          usageDuringDownload.offlineTempBytes,
          greaterThanOrEqualTo(1024),
        );

        final cleanupPreview = await storageSvc.previewCleanup(const {
          CacheCleanupTarget.comicTempDirs,
        });
        expect(
          cleanupPreview.items.any((it) => it.path.contains(tB0.taskKey)),
          isFalse,
          reason: 'Active busy .tmp-* for Book B must never be marked cleanable',
        );
        expect(
          cleanupPreview.items.any((it) => it.path.contains('.tmp-orphan_idle')),
          isTrue,
        );

        // Clean Book A while Book B is mid-flight!
        final deleteA = await mgr.deleteOfflineBookDetailed('book_a');
        expect(deleteA.reclaimedBytes, greaterThanOrEqualTo(6144));
        expect(deleteA.deletedFiles, 2);

        // Release Book B -> completes intact with 100% SHA-256 verified files & paused ch1 untouched!
        holdBookBPage1.complete();
        final doneB = await futB;
        expect(doneB.status, OfflineTaskStatus.completed);
        expect(doneB.verifiedPages.length, 2);

        final mSnap = await mgr.manifestStore.load();
        expect(mSnap.chaptersForBook('book_a'), isEmpty);
        final bManifests = mSnap.chaptersForBook('book_b');
        expect(bManifests.length, 1);
        final integrity = await bManifests.single.verifyFilesOnDisk(vault);
        expect(integrity.isHealthy, isTrue);

        final qSnap = await mgr.queueStore.load();
        expect(
          qSnap.tasks[tB1.taskKey]?.status,
          OfflineTaskStatus.pausedByUser,
        );
      },
    );
  });

  group('M04 — Bulk Import (200/1000) Cancel/Exit/Retry & Explicit Empty Preset Restore', () {
    List<BookSource> generateSyntheticPack(int count) => [
      for (var i = 0; i < count; i++)
        BookSource(
          id: 'syn_src_${i.toString().padLeft(4, '0')}',
          name: '合成书源 #$i',
          description: '合成测试书源',
          type: BookSourceType.customJson,
          baseUrl: 'https://syn-$i.example.test',
          searchUrlTemplate: 'https://syn-$i.example.test/s?q={query}',
          parentGroup: '合成大包',
          listPath: 'items',
          titleKey: 'title',
        ),
    ];

    testWidgets(
      'M04-A: 200-item pack preview filter, partial failure & retry SnackBar feedback + 1000-item cancel & route-exit cancel',
      (tester) async {
        final store = LibraryStore(directory: tempRoot);
        final pack200 = generateSyntheticPack(200);
        final raw200 = jsonEncode(pack200.map((s) => s.toJson()).toList());

        final container = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Consumer(
                builder: (context, ref, _) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      onPressed: () => showSourceImportPreviewAndCommit(
                        ref,
                        context,
                        raw200,
                        existingGroups: const ['合成大包'],
                        injectFailureAtBatch: 1,
                      ),
                      child: const Text('导入200条包'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        final swFirstFrame = Stopwatch()..start();
        await tester.tap(find.text('导入200条包'));
        await tester.pumpAndSettle();
        swFirstFrame.stop();
        expect(find.text('书源导入预览 (200 条)'), findsOneWidget);

        // Filter preview by keyword!
        await tester.enterText(find.byType(TextField).last, '合成书源 #199');
        await tester.pump();
        expect(find.textContaining('全选当前 (1)'), findsOneWidget);
        // Clear filter so all 200 remain selected
        await tester.enterText(find.byType(TextField).last, '');
        await tester.pump();

        // Commit 200 items with batch #1 injected failure -> SnackBar shows retry button!
        await tester.tap(find.text('导入选中 (200)'));
        await _pumpUntil(
          tester,
          () => find.text('重试失败项').evaluate().isNotEmpty,
          timeout: const Duration(seconds: 10),
        );
        // Wait for SnackBar slide-in animation to complete so action is on-screen!
        await tester.pumpAndSettle();
        expect(find.textContaining('失败 50'), findsOneWidget);
        expect(container.read(bookSourcesProvider).length, 150);

        // Tap "重试失败项" -> explicit retry feedback SnackBar & all 200 saved!
        await tester.tap(find.text('重试失败项'));
        await _pumpUntil(
          tester,
          () => container.read(bookSourcesProvider).length == 200,
          timeout: const Duration(seconds: 10),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('重试完成：成功补导 50 条'), findsOneWidget);

        // Now test 1000-item synthetic pack cooperative cancel + exit-cancel!
        final dir1000 = Directory(p.join(tempRoot.path, 'vault1000'))
          ..createSync(recursive: true);
        final store1000 = LibraryStore(directory: dir1000);
        final pack1000 = generateSyntheticPack(1000);
        final container1000 = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store1000)],
        );
        addTearDown(container1000.dispose);

        final cancelToken = BulkImportCancelToken();
        BulkSourceImportReport? cancelledReport;
        final swCancel = Stopwatch();

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container1000,
            child: MaterialApp(
              home: Consumer(
                builder: (context, ref, _) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      onPressed: () async {
                        cancelledReport = await runBulkSourceImportWithProgress(
                          ref: ref,
                          context: context,
                          incomingSources: pack1000,
                          selectedIndices: List<int>.generate(1000, (i) => i),
                          targetParentGroup: '千条大包',
                          batchSize: 50,
                          cancelToken: cancelToken,
                        );
                      },
                      child: const Text('导入1000条包'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('导入1000条包'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('取消导入').evaluate().isNotEmpty,
        );
        swCancel.start();
        await tester.tap(find.text('取消导入'));
        await _pumpUntil(
          tester,
          () => cancelledReport != null,
          timeout: const Duration(seconds: 10),
        );
        swCancel.stop();

        expect(cancelToken.isCancelled, isTrue);
        expect(cancelledReport!.wasCancelled, isTrue);
        expect(cancelledReport!.cancelledCount, greaterThan(0));
        expect(
          cancelledReport!.importedCount + cancelledReport!.cancelledCount,
          1000,
        );
        expect(swCancel.elapsedMilliseconds, lessThan(3000));

        // Verify unmounting/exiting the host route cancels an in-flight bulk import automatically!
        final exitToken = BulkImportCancelToken();
        final dirExit = Directory(p.join(tempRoot.path, 'vaultExit'))
          ..createSync(recursive: true);
        final storeExit = LibraryStore(directory: dirExit);
        final containerExit = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(storeExit)],
        );
        addTearDown(containerExit.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: containerExit,
            child: MaterialApp(
              home: Consumer(
                builder: (context, ref, _) => Scaffold(
                  body: FilledButton(
                    onPressed: () {
                      runBulkSourceImportWithProgress(
                        ref: ref,
                        context: context,
                        incomingSources: pack1000,
                        selectedIndices: List<int>.generate(1000, (i) => i),
                        batchSize: 25,
                        cancelToken: exitToken,
                      );
                    },
                    child: const Text('启动退出测试'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('启动退出测试'));
        await tester.pump();
        await _pumpUntil(
          tester,
          () => find.text('取消导入').evaluate().isNotEmpty,
        );
        // Simulate abrupt route exit / unmount!
        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await tester.pump();
        expect(exitToken.isCancelled, isTrue);
        // Allow the current in-flight batch write to finish cleanly before tearDown.
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)),
        );
        await tester.pump(const Duration(seconds: 5));
      },
    );

    test(
      'M04-B: Restoring explicit empty global search preset into non-empty library executes 0 HTTP search requests + covers all 4 preset states',
      () async {
        var httpHits = 0;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final baseUrl = 'http://127.0.0.1:${server.port}';
        server.listen((req) async {
          httpHits++;
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'items': [
                {'title': 'Result', 'author': 'A', 'url': '$baseUrl/item/1'},
              ],
            }),
          );
          await req.response.close();
        });

        final sources = [
          for (var i = 1; i <= 3; i++)
            BookSource(
              id: 'gs_src_$i',
              name: '搜索源$i',
              description: '测试搜索源',
              type: BookSourceType.customJson,
              baseUrl: baseUrl,
              searchUrlTemplate: '$baseUrl/search?s=$i&q={query}',
              listPath: 'items',
              titleKey: 'title',
              authorKey: 'author',
              downloadUrlKey: 'url',
            ),
        ];

        // 1) Vault B explicitly clears global search preset and exports backup.
        final dirB = await Directory(
          p.join(tempRoot.path, 'vault_empty_preset'),
        ).create();
        final storeB = LibraryStore(directory: dirB);
        await storeB.saveBookSources(sources);
        await storeB.saveGlobalSearchSourceIds(const []);
        await storeB.saveGlobalSearchPresetConfigured(true);

        final backupPath = p.join(tempRoot.path, 'empty_preset.lrbak');
        final exp = await LibraryBackupService(storeB).exportBackup(
          outputPath: backupPath,
        );
        expect(File(exp.archivePath).existsSync(), isTrue);

        // 2) Vault A initially has non-empty selected preset [gs_src_1, gs_src_2].
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final dirA = await Directory(
          p.join(tempRoot.path, 'vault_nonempty_preset'),
        ).create();
        final storeA = LibraryStore(directory: dirA);
        await storeA.saveBookSources(sources);
        await storeA.saveGlobalSearchSourceIds(const ['gs_src_1', 'gs_src_2']);
        await storeA.saveGlobalSearchPresetConfigured(true);

        // Restore Vault B's explicit-empty-preset backup into Vault A!
        final restore = await LibraryBackupService(storeA).restoreBackup(
          backupPath: backupPath,
          policy: RestoreConflictPolicy.overwrite,
        );
        expect(restore.success, isTrue);
        expect(await storeA.loadGlobalSearchPresetConfigured(), isTrue);
        expect(await storeA.loadGlobalSearchSourceIds(), isEmpty);

        // Execute real DiscoverNotifier.searchGlobal -> MUST make 0 HTTP requests!
        final containerA = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(storeA)],
        );
        addTearDown(containerA.dispose);
        await containerA.read(bookSourcesProvider.notifier).reload();
        await containerA.read(globalSearchPresetProvider.notifier).ready;

        final presetA = containerA.read(globalSearchPresetProvider.notifier);
        final emptyResolution = resolveGlobalSearchTargetsDetailed(
          containerA.read(bookSourcesProvider),
          containerA.read(globalSearchPresetProvider),
          presetConfigured: presetA.configured,
          isLoading: presetA.isLoading,
          loadFailed: presetA.loadFailed,
        );
        expect(
          emptyResolution.status,
          GlobalSearchPresetStatus.explicitlyCleared,
        );
        expect(emptyResolution.targets, isEmpty);

        await containerA
            .read(discoverProvider.notifier)
            .searchGlobal(query: 'hello');
        expect(
          httpHits,
          0,
          reason: 'Explicit empty preset must trigger 0 HTTP requests',
        );

        // 3) All-invalid preset -> 0 HTTP requests!
        await containerA.read(globalSearchPresetProvider.notifier).setSources(
          const ['deleted_source_id_1', 'deleted_source_id_2'],
        );
        final invalidRes = resolveGlobalSearchTargetsDetailed(
          containerA.read(bookSourcesProvider),
          containerA.read(globalSearchPresetProvider),
          presetConfigured: presetA.configured,
          isLoading: presetA.isLoading,
          loadFailed: presetA.loadFailed,
        );
        expect(invalidRes.status, GlobalSearchPresetStatus.allInvalid);
        await containerA
            .read(discoverProvider.notifier)
            .searchGlobal(query: 'hello');
        expect(
          httpHits,
          0,
          reason: 'All-invalid preset must trigger 0 HTTP requests',
        );

        // 4) Load-failed preset -> 0 HTTP requests!
        final failStore = _FailLoadPresetStore(directory: dirA);
        final failContainer = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(failStore)],
        );
        addTearDown(failContainer.dispose);
        await failContainer.read(bookSourcesProvider.notifier).reload();
        await failContainer.read(globalSearchPresetProvider.notifier).ready;
        final failPreset = failContainer.read(
          globalSearchPresetProvider.notifier,
        );
        final failRes = resolveGlobalSearchTargetsDetailed(
          failContainer.read(bookSourcesProvider),
          failContainer.read(globalSearchPresetProvider),
          presetConfigured: failPreset.configured,
          isLoading: failPreset.isLoading,
          loadFailed: failPreset.loadFailed,
        );
        expect(failRes.status, GlobalSearchPresetStatus.loadFailed);
        await failContainer
            .read(discoverProvider.notifier)
            .searchGlobal(query: 'hello');
        expect(
          httpHits,
          0,
          reason: 'Load-failed preset must trigger 0 HTTP requests',
        );

        // 5) Loading state (before ready finishes) -> 0 HTTP requests!
        final loadingContainer = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(storeA)],
        );
        addTearDown(loadingContainer.dispose);
        final loadingPreset = loadingContainer.read(
          globalSearchPresetProvider.notifier,
        );
        final loadingRes = resolveGlobalSearchTargetsDetailed(
          sources,
          loadingContainer.read(globalSearchPresetProvider),
          presetConfigured: loadingPreset.configured,
          isLoading: loadingPreset.isLoading,
          loadFailed: loadingPreset.loadFailed,
        );
        expect(loadingRes.status, GlobalSearchPresetStatus.loading);
        expect(loadingRes.canSearch, isFalse);

        // 6) Unconfigured fresh library -> explicitly falls back to default subset and searches!
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final dirFresh = await Directory(
          p.join(tempRoot.path, 'vault_fresh'),
        ).create();
        final storeFresh = LibraryStore(directory: dirFresh);
        await storeFresh.saveBookSources(sources);
        final freshContainer = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(storeFresh)],
        );
        addTearDown(freshContainer.dispose);
        await freshContainer.read(bookSourcesProvider.notifier).reload();
        await freshContainer.read(globalSearchPresetProvider.notifier).ready;

        final freshPreset = freshContainer.read(
          globalSearchPresetProvider.notifier,
        );
        final unconfRes = resolveGlobalSearchTargetsDetailed(
          freshContainer.read(bookSourcesProvider),
          freshContainer.read(globalSearchPresetProvider),
          presetConfigured: freshPreset.configured,
          isLoading: freshPreset.isLoading,
          loadFailed: freshPreset.loadFailed,
        );
        expect(
          unconfRes.status,
          GlobalSearchPresetStatus.unconfiguredDefault,
        );
        expect(unconfRes.targets.length, 3);
        await freshContainer
            .read(discoverProvider.notifier)
            .searchGlobal(query: 'hello');
        expect(httpHits, 3);
      },
    );
  });
}
