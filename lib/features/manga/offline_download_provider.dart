import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';
import '../../core/models/book_source.dart';
import '../../core/models/manga.dart';
import '../../core/offline/offline_download.dart';
import '../../core/sources/request_scheduler.dart';
import '../../core/storage/storage_manager_service.dart';
import '../discover/discover_providers.dart';
import '../library/library_providers.dart';
import 'manga_follow_provider.dart';

final offlineDownloadManagerProvider = Provider<OfflineDownloadManager>((ref) {
  final store = ref.read(libraryStoreProvider);
  final mgr = OfflineDownloadManager(
    store: store,
    scheduler: ref.read(sourceRequestSchedulerProvider),
    cookieStore: ref.read(sourceCookieStoreProvider),
    globalUserAgentProvider: () => ref.read(settingsProvider).defaultUserAgent,
    // H08: Production disk-free space budget probe wired directly into manager!
    availableSpaceProvider: () async {
      if (!store.usesSeparatedProgress) return null;
      final dir = await store.vaultDirectory();
      return StorageManagerService.probeAvailableSpaceBytes(dir);
    },
    sourceLookup: (sourceId) {
      final list = ref.read(bookSourcesProvider);
      return list.cast<BookSource?>().firstWhere(
        (s) =>
            s != null && (s.id == sourceId || s.legacyIds.contains(sourceId)),
        orElse: () => null,
      );
    },
    pageListResolver: (task, token) async {
      final list = ref.read(bookSourcesProvider);
      final source = list.cast<BookSource?>().firstWhere(
        (s) =>
            s != null &&
            (s.id == task.sourceId || s.legacyIds.contains(task.sourceId)),
        orElse: () => null,
      );
      if (source == null) {
        throw StateError('原书源不存在或已删除，无法下载');
      }
      final engine = ref.read(mangaSourceEngineProvider);
      final bundle = await engine.pages(
        source,
        task.chapterUrl,
        book: <String, dynamic>{'title': task.bookTitle},
        chapter: MangaChapter(
          id: task.chapterId,
          title: task.chapterTitle,
          url: task.chapterUrl,
        ).toMap(),
        token: token,
        priority: RequestPriority.background,
      );
      return bundle.images;
    },
  );
  return mgr;
});

final offlineReaderResolverProvider = Provider<OfflineReaderResolver>(
  (ref) => OfflineReaderResolver(
    ref.read(libraryStoreProvider),
    sourceLookup: (sourceId) {
      final list = ref.read(bookSourcesProvider);
      return list.cast<BookSource?>().firstWhere(
        (s) =>
            s != null && (s.id == sourceId || s.legacyIds.contains(sourceId)),
        orElse: () => null,
      );
    },
    cookieStore: ref.read(sourceCookieStoreProvider),
  ),
);

@immutable
class OfflineDownloadState {
  const OfflineDownloadState({
    this.tasks = const <String, OfflineDownloadTask>{},
    this.manifests = const <String, OfflineChapterManifest>{},
    this.offlineModeOnly = false,
    this.hydrated = false,
  });

  final Map<String, OfflineDownloadTask> tasks;
  final Map<String, OfflineChapterManifest> manifests;
  final bool offlineModeOnly;
  final bool hydrated;

  int get completedChapterCount => manifests.values
      .where(
        (m) =>
            m.completed && m.integrityState == OfflineIntegrityState.complete,
      )
      .length;

  int get totalOfflineBytes => manifests.values
      .where((m) => m.completed)
      .fold<int>(0, (sum, m) => sum + m.totalBytes);

  OfflineDownloadState copyWith({
    Map<String, OfflineDownloadTask>? tasks,
    Map<String, OfflineChapterManifest>? manifests,
    bool? offlineModeOnly,
    bool? hydrated,
  }) => OfflineDownloadState(
    tasks: tasks ?? this.tasks,
    manifests: manifests ?? this.manifests,
    offlineModeOnly: offlineModeOnly ?? this.offlineModeOnly,
    hydrated: hydrated ?? this.hydrated,
  );
}

class OfflineDownloadNotifier extends Notifier<OfflineDownloadState> {
  late final Future<void> ready;

  @override
  OfflineDownloadState build() {
    final mgr = ref.read(offlineDownloadManagerProvider);
    void onLiveTask(OfflineDownloadTask task) {
      if (!ref.mounted) return;
      final nextTasks = Map<String, OfflineDownloadTask>.from(state.tasks)
        ..[task.taskKey] = task;
      state = state.copyWith(tasks: nextTasks);
    }

    mgr.addTaskListener(onLiveTask);
    ref.onDispose(() => mgr.removeTaskListener(onLiveTask));
    ready = _hydrate(recover: true);
    return const OfflineDownloadState();
  }

  Future<void> _hydrate({bool recover = false}) async {
    final mgr = ref.read(offlineDownloadManagerProvider);
    final store = ref.read(libraryStoreProvider);
    try {
      final persistedOfflineMode = await store.loadOfflineModeOnly();
      if (!store.usesSeparatedProgress) {
        if (!ref.mounted) return;
        state = state.copyWith(
          offlineModeOnly: persistedOfflineMode,
          hydrated: true,
        );
        return;
      }
      if (recover) {
        await mgr.recoverOnStartup();
      }
      final q = await mgr.queueStore.load();
      final m = await mgr.manifestStore.load();
      if (!ref.mounted) return;
      state = state.copyWith(
        tasks: q.tasks,
        manifests: m.manifests,
        offlineModeOnly: persistedOfflineMode,
        hydrated: true,
      );
    } catch (_) {
      if (ref.mounted) state = state.copyWith(hydrated: true);
    }
  }

  Future<void> reload() => _hydrate();

  /// Persists explicit offline-only mode to disk so cold starts honor zero-network
  /// guarantees immediately (H09).
  Future<void> setOfflineModeOnly(bool enabled) async {
    state = state.copyWith(offlineModeOnly: enabled, hydrated: true);
    await ref.read(libraryStoreProvider).saveOfflineModeOnly(enabled);
  }

  Future<OfflineDownloadTask> downloadChapter({
    required BookItem book,
    required MangaChapter chapter,
    required int orderIndex,
    int? totalBookChapters,
    String? chapterId,
    String? chapterKey,
    int contentVersion = 1,
    bool forceContentRefresh = false,
    OfflineAccessPolicy? accessPolicy,
  }) async {
    final mgr = ref.read(offlineDownloadManagerProvider);
    final followRecord = ref.read(mangaFollowProvider).records[book.id];
    final cid = OfflineDownloadTask.resolveStableChapterId(
      bookId: book.id,
      chapter: chapter,
      followRecord: followRecord,
      explicitChapterId: chapterId,
    );
    final task = await mgr.enqueueChapter(
      bookId: book.id,
      bookTitle: book.title,
      sourceId: book.sourceId ?? '',
      chapterId: cid,
      chapterTitle: chapter.title,
      chapterUrl: chapter.url,
      chapterKey: chapterKey,
      contentVersion: contentVersion,
      orderIndex: orderIndex,
      totalBookChapters: totalBookChapters,
      forceContentRefresh: forceContentRefresh,
      accessPolicy: accessPolicy,
    );
    await _hydrate();
    final done = await mgr.runTask(task.taskKey);
    await _hydrate();
    return done;
  }

  /// Enqueues and downloads multiple selected chapters sequentially while
  /// emitting live per-page progress updates to listeners (M03).
  Future<List<OfflineDownloadTask>> downloadChapters({
    required BookItem book,
    required List<({MangaChapter chapter, int orderIndex})> chapters,
    int? totalBookChapters,
    OfflineAccessPolicy? accessPolicy,
  }) async {
    if (chapters.isEmpty) return const [];
    final mgr = ref.read(offlineDownloadManagerProvider);
    final followRecord = ref.read(mangaFollowProvider).records[book.id];
    final queuedKeys = <String>[];
    for (final entry in chapters) {
      final cid = OfflineDownloadTask.resolveStableChapterId(
        bookId: book.id,
        chapter: entry.chapter,
        followRecord: followRecord,
      );
      final task = await mgr.enqueueChapter(
        bookId: book.id,
        bookTitle: book.title,
        sourceId: book.sourceId ?? '',
        chapterId: cid,
        chapterTitle: entry.chapter.title,
        chapterUrl: entry.chapter.url,
        orderIndex: entry.orderIndex,
        totalBookChapters: totalBookChapters,
        accessPolicy: accessPolicy,
      );
      queuedKeys.add(task.taskKey);
    }
    await _hydrate();
    final results = <OfflineDownloadTask>[];
    for (final key in queuedKeys) {
      final current = state.tasks[key];
      if (current != null &&
          (current.status == OfflineTaskStatus.pausedByUser ||
              current.status == OfflineTaskStatus.cancelled ||
              current.status == OfflineTaskStatus.waitingAuth)) {
        results.add(current);
        continue;
      }
      results.add(await mgr.runTask(key));
      await _hydrate();
    }
    return results;
  }

  /// Retries a single failed / waiting task and returns the updated task (M03).
  Future<OfflineDownloadTask> retryFailedTask(String taskKey) async {
    final mgr = ref.read(offlineDownloadManagerProvider);
    await mgr.resumeTask(taskKey);
    await _hydrate();
    final done = await mgr.runTask(taskKey);
    await _hydrate();
    return done;
  }

  Future<OfflineBookCleanupPreview> previewBookCleanup(String bookId) =>
      ref.read(offlineDownloadManagerProvider).previewBookCleanup(bookId);

  Future<OfflineDeleteReport> deleteBookDetailed(String bookId) async {
    final rep = await ref
        .read(offlineDownloadManagerProvider)
        .deleteOfflineBookDetailed(bookId);
    await _hydrate();
    return rep;
  }

  /// Repairs only missing/corrupted pages of a downloaded chapter (H05).
  /// Strictly blocked when explicit offline mode is active (0 network requests!).
  Future<OfflineRepairReport> repairChapter({
    required String bookId,
    required String chapterId,
  }) async {
    await ready;
    if (state.offlineModeOnly) {
      throw StateError('当前处于离线模式，已禁止发起修复请求');
    }
    final report = await ref
        .read(offlineDownloadManagerProvider)
        .repairChapter(bookId: bookId, chapterId: chapterId);
    await _hydrate();
    return report;
  }

  /// Resumes only queued tasks allowed to run (never user-paused or frozen, H08).
  Future<List<OfflineDownloadTask>> resumePendingQueue() async {
    await ready;
    final res = await ref
        .read(offlineDownloadManagerProvider)
        .runPendingQueue(offlineModeOnly: state.offlineModeOnly);
    await _hydrate();
    return res;
  }

  Future<void> pause(String taskKey) async {
    await ref.read(offlineDownloadManagerProvider).pauseTask(taskKey);
    await _hydrate();
  }

  Future<void> resume(String taskKey) async {
    final mgr = ref.read(offlineDownloadManagerProvider);
    await mgr.resumeTask(taskKey);
    await _hydrate();
    await mgr.runTask(taskKey);
    await _hydrate();
  }

  Future<void> cancel(String taskKey) async {
    await ref.read(offlineDownloadManagerProvider).cancelTask(taskKey);
    await _hydrate();
  }

  Future<int> deleteChapter(String bookId, String chapterId) async {
    final freed = await ref
        .read(offlineDownloadManagerProvider)
        .deleteOfflineChapter(bookId, chapterId);
    await _hydrate();
    return freed;
  }

  Future<int> deleteBook(String bookId) async {
    final freed = await ref
        .read(offlineDownloadManagerProvider)
        .deleteOfflineBook(bookId);
    await _hydrate();
    return freed;
  }
}

final offlineDownloadProvider =
    NotifierProvider<OfflineDownloadNotifier, OfflineDownloadState>(
      OfflineDownloadNotifier.new,
    );

/// Bottom sheet showing offline download tasks, completed chapters, offline-only
/// mode toggle, pause/resume/retry/cancel controls, and per-chapter/per-book cleanup (M3).
class OfflineDownloadsSheet extends ConsumerWidget {
  const OfflineDownloadsSheet({
    super.key,
    this.onOpenBook,
    this.onOpenChapter,
  });

  final ValueChanged<BookItem>? onOpenBook;
  final void Function(BookItem book, {String? chapterId, String? chapterKey})?
  onOpenChapter;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dlState = ref.watch(offlineDownloadProvider);
    final notifier = ref.read(offlineDownloadProvider.notifier);
    final books = ref.watch(libraryProvider.select((s) => s.books));
    final byId = <String, BookItem>{for (final b in books) b.id: b};
    final scheme = Theme.of(context).colorScheme;
    final tasks = dlState.tasks.values.toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final completed = dlState.manifests.values
        .where(
          (m) =>
              m.completed ||
              m.integrityState == OfflineIntegrityState.partial,
        )
        .toList();

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      minChildSize: 0.45,
      maxChildSize: 0.92,
      builder: (ctx, scrollCtrl) => Padding(
        padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '离线下载与阅读',
                        style: Theme.of(ctx).textTheme.titleLarge
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        '已缓存成品 ${dlState.completedChapterCount} 章 · 占用 ${StorageUsageBreakdown.formatBytes(dlState.totalOfflineBytes)}',
                        style: Theme.of(ctx).textTheme.bodySmall
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                FilterChip(
                  visualDensity: VisualDensity.compact,
                  label: const Text('离线模式'),
                  selected: dlState.offlineModeOnly,
                  onSelected: notifier.setOfflineModeOnly,
                ),
              ],
            ),
            const SizedBox(height: 10),
            Expanded(
              child: (tasks.isEmpty && completed.isEmpty)
                  ? Center(
                      child: Text(
                        '暂无离线下载任务。\n在在线漫画阅读页顶栏点击「离线下载」即可保存允许离线的章节。',
                        textAlign: TextAlign.center,
                        style: Theme.of(ctx).textTheme.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                          height: 1.6,
                        ),
                      ),
                    )
                  : ListView(
                      controller: scrollCtrl,
                      children: [
                        if (tasks.isNotEmpty) ...[
                          Text(
                            '任务队列 (${tasks.length})',
                            style: Theme.of(ctx).textTheme.titleSmall
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 6),
                          for (final t in tasks)
                            Card(
                              child: ListTile(
                                title: Text(
                                  '${t.bookTitle} · ${t.chapterTitle}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      t.totalPages == null
                                          ? '${t.status.label} · 大小待确定${t.lastError != null ? ' · ${t.lastError}' : ''}'
                                          : '${t.status.label} · ${t.verifiedPages.length}/${t.totalPages} 页 · ${StorageUsageBreakdown.formatBytes(t.verifiedBytes)}${t.lastError != null ? ' · ${t.lastError}' : ''}',
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    if (t.status == OfflineTaskStatus.running ||
                                        (t.totalPages != null &&
                                            t.totalPages! > 0 &&
                                            t.status !=
                                                OfflineTaskStatus.completed))
                                      Padding(
                                        padding: const EdgeInsets.only(top: 4),
                                        child: LinearProgressIndicator(
                                          value:
                                              (t.totalPages != null &&
                                                  t.totalPages! > 0)
                                              ? (t.verifiedPages.length /
                                                        t.totalPages!)
                                                    .clamp(0.0, 1.0)
                                              : null,
                                          minHeight: 4,
                                        ),
                                      ),
                                  ],
                                ),
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (t.status == OfflineTaskStatus.running ||
                                        t.status == OfflineTaskStatus.queued)
                                      IconButton(
                                        tooltip: '暂停',
                                        onPressed: () =>
                                            notifier.pause(t.taskKey),
                                        icon: const Icon(
                                          Icons.pause_rounded,
                                          size: 19,
                                        ),
                                      )
                                    else if (t.status ==
                                            OfflineTaskStatus.failed ||
                                        t.status ==
                                            OfflineTaskStatus.waitingNetwork ||
                                        t.status ==
                                            OfflineTaskStatus.waitingSpace)
                                      IconButton(
                                        tooltip: '重试失败项',
                                        onPressed: () async {
                                          final done = await notifier
                                              .retryFailedTask(t.taskKey);
                                          if (!context.mounted) return;
                                          ScaffoldMessenger.of(
                                            context,
                                          ).showSnackBar(
                                            SnackBar(
                                              content: Text(
                                                done.status ==
                                                        OfflineTaskStatus
                                                            .completed
                                                    ? '《${done.chapterTitle}》重试下载完成'
                                                    : '重试状态：${done.status.label}${done.lastError != null ? ' · ${done.lastError}' : ''}',
                                              ),
                                            ),
                                          );
                                        },
                                        icon: const Icon(
                                          Icons.replay_rounded,
                                          size: 19,
                                        ),
                                      )
                                    else if (t.status !=
                                        OfflineTaskStatus.completed)
                                      IconButton(
                                        tooltip: '继续',
                                        onPressed: () =>
                                            notifier.resume(t.taskKey),
                                        icon: const Icon(
                                          Icons.play_arrow_rounded,
                                          size: 19,
                                        ),
                                      ),
                                    if (t.status != OfflineTaskStatus.completed)
                                      IconButton(
                                        tooltip: '取消任务',
                                        onPressed: () =>
                                            notifier.cancel(t.taskKey),
                                        icon: const Icon(
                                          Icons.close_rounded,
                                          size: 18,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          const SizedBox(height: 12),
                        ],
                        if (completed.isNotEmpty) ...[
                          Text(
                            '已下载章节（按书分组 · ${completed.length} 章）',
                            style: Theme.of(ctx).textTheme.titleSmall
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 6),
                          for (final entry in _groupByBook(completed).entries) ...[
                            Builder(
                              builder: (ctx) {
                                final bookId = entry.key;
                                final list = entry.value;
                                final bookTitle =
                                    byId[bookId]?.title ??
                                    list.first.chapterTitle;
                                final bookBytes = list.fold<int>(
                                  0,
                                  (sum, m) => sum + m.totalBytes,
                                );
                                return Padding(
                                  padding: const EdgeInsets.only(
                                    top: 6,
                                    bottom: 4,
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          '$bookTitle（${list.length} 章 · ${StorageUsageBreakdown.formatBytes(bookBytes)}）',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: Theme.of(ctx)
                                              .textTheme
                                              .labelLarge
                                              ?.copyWith(
                                                fontWeight: FontWeight.w700,
                                              ),
                                        ),
                                      ),
                                      TextButton.icon(
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          foregroundColor: scheme.error,
                                        ),
                                        onPressed: () =>
                                            _confirmPerBookCleanup(
                                              context,
                                              notifier,
                                              bookId,
                                              bookTitle,
                                            ),
                                        icon: const Icon(
                                          Icons.cleaning_services_outlined,
                                          size: 16,
                                        ),
                                        label: const Text('按书清理'),
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
                            for (final m in entry.value)
                              Card(
                                child: ListTile(
                                  title: Text(
                                    m.chapterTitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    m.completed &&
                                            m.integrityState ==
                                                OfflineIntegrityState.complete
                                        ? '${m.totalPages} 页 · ${StorageUsageBreakdown.formatBytes(m.totalBytes)} · 断网可读'
                                        : '${m.totalPages} 页 · 部分缺失或损坏（其余页可读，联网可修复）',
                                  ),
                                  onTap: byId[m.bookId] == null ||
                                          (onOpenChapter == null &&
                                              onOpenBook == null)
                                      ? null
                                      : () {
                                          Navigator.pop(ctx);
                                          final book = byId[m.bookId]!;
                                          if (onOpenChapter != null) {
                                            onOpenChapter!(
                                              book,
                                              chapterId: m.chapterId,
                                              chapterKey: m.chapterKey,
                                            );
                                          } else {
                                            onOpenBook!(book);
                                          }
                                        },
                                  trailing: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (!m.completed &&
                                          !dlState.offlineModeOnly)
                                        IconButton(
                                          tooltip: '修复损坏页',
                                          onPressed: () async {
                                            await notifier.repairChapter(
                                              bookId: m.bookId,
                                              chapterId: m.chapterId,
                                            );
                                          },
                                          icon: const Icon(
                                            Icons.build_circle_outlined,
                                            size: 19,
                                          ),
                                        ),
                                      IconButton(
                                        tooltip: '删除此章离线文件',
                                        onPressed: () => notifier.deleteChapter(
                                          m.bookId,
                                          m.chapterId,
                                        ),
                                        icon: Icon(
                                          Icons.delete_outline_rounded,
                                          size: 19,
                                          color: scheme.error,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ],
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

Map<String, List<OfflineChapterManifest>> _groupByBook(
  List<OfflineChapterManifest> manifests,
) {
  final map = <String, List<OfflineChapterManifest>>{};
  for (final m in manifests) {
    map.putIfAbsent(m.bookId, () => <OfflineChapterManifest>[]).add(m);
  }
  for (final list in map.values) {
    list.sort((a, b) => a.orderIndex.compareTo(b.orderIndex));
  }
  return map;
}

Future<void> _confirmPerBookCleanup(
  BuildContext context,
  OfflineDownloadNotifier notifier,
  String bookId,
  String bookTitle,
) async {
  final preview = await notifier.previewBookCleanup(bookId);
  if (!context.mounted) return;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('按书清理离线缓存'),
      content: Text(
        '作品：《$bookTitle》\n'
        '离线章节：${preview.chapterCount} 章（约 ${StorageUsageBreakdown.formatBytes(preview.estimatedBytes)}）\n'
        '${preview.tempBytes > 0 ? '本书临时缓存：${StorageUsageBreakdown.formatBytes(preview.tempBytes)}\n' : ''}'
        '仅清理本书离线缓存，不影响书架记录、书签进度或其他书籍的正在下载任务。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(ctx).colorScheme.error,
            foregroundColor: Theme.of(ctx).colorScheme.onError,
          ),
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('确认清理'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return;
  final report = await notifier.deleteBookDetailed(bookId);
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(
        '已清理《$bookTitle》离线缓存：实际释放 ${StorageUsageBreakdown.formatBytes(report.reclaimedBytes)}（删除 ${report.deletedFiles} 个文件${report.hasAnomalies ? ' · 跳过 ${report.rejectedPaths.length} 项受保护/在用文件' : ''}）',
      ),
    ),
  );
}
