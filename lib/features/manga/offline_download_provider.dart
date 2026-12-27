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
  final mgr = OfflineDownloadManager(
    store: ref.read(libraryStoreProvider),
    scheduler: ref.read(sourceRequestSchedulerProvider),
    cookieStore: ref.read(sourceCookieStoreProvider),
    globalUserAgentProvider: () => ref.read(settingsProvider).defaultUserAgent,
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
  });

  final Map<String, OfflineDownloadTask> tasks;
  final Map<String, OfflineChapterManifest> manifests;
  final bool offlineModeOnly;

  int get completedChapterCount =>
      manifests.values.where((m) => m.completed).length;

  int get totalOfflineBytes => manifests.values
      .where((m) => m.completed)
      .fold<int>(0, (sum, m) => sum + m.totalBytes);

  OfflineDownloadState copyWith({
    Map<String, OfflineDownloadTask>? tasks,
    Map<String, OfflineChapterManifest>? manifests,
    bool? offlineModeOnly,
  }) => OfflineDownloadState(
    tasks: tasks ?? this.tasks,
    manifests: manifests ?? this.manifests,
    offlineModeOnly: offlineModeOnly ?? this.offlineModeOnly,
  );
}

class OfflineDownloadNotifier extends Notifier<OfflineDownloadState> {
  late final Future<void> ready;

  @override
  OfflineDownloadState build() {
    ready = _hydrate(recover: true);
    return const OfflineDownloadState();
  }

  Future<void> _hydrate({bool recover = false}) async {
    final mgr = ref.read(offlineDownloadManagerProvider);
    try {
      if (recover) {
        await mgr.recoverOnStartup();
      }
      final q = await mgr.queueStore.load();
      final m = await mgr.manifestStore.load();
      if (!ref.mounted) return;
      state = state.copyWith(tasks: q.tasks, manifests: m.manifests);
    } catch (_) {}
  }

  Future<void> reload() => _hydrate();

  void setOfflineModeOnly(bool enabled) {
    state = state.copyWith(offlineModeOnly: enabled);
  }

  Future<OfflineDownloadTask> downloadChapter({
    required BookItem book,
    required MangaChapter chapter,
    required int orderIndex,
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
      forceContentRefresh: forceContentRefresh,
      accessPolicy: accessPolicy,
    );
    await _hydrate();
    final done = await mgr.runTask(task.taskKey);
    await _hydrate();
    return done;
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
  const OfflineDownloadsSheet({super.key, this.onOpenBook});

  final ValueChanged<BookItem>? onOpenBook;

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
        .where((m) => m.completed)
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
                                subtitle: Text(
                                  t.totalPages == null
                                      ? '${t.status.label} · 大小待确定${t.lastError != null ? ' · ${t.lastError}' : ''}'
                                      : '${t.status.label} · ${t.verifiedPages.length}/${t.totalPages} 页 · ${StorageUsageBreakdown.formatBytes(t.verifiedBytes)}${t.lastError != null ? ' · ${t.lastError}' : ''}',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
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
                                    else if (t.status !=
                                        OfflineTaskStatus.completed)
                                      IconButton(
                                        tooltip: '继续/重试',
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
                            '已下载章节 (${completed.length})',
                            style: Theme.of(ctx).textTheme.titleSmall
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 6),
                          for (final m in completed)
                            Card(
                              child: ListTile(
                                title: Text(
                                  m.chapterTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(
                                  '${m.totalPages} 页 · ${StorageUsageBreakdown.formatBytes(m.totalBytes)} · 断网可读',
                                ),
                                onTap:
                                    onOpenBook == null || byId[m.bookId] == null
                                    ? null
                                    : () {
                                        Navigator.pop(ctx);
                                        onOpenBook!(byId[m.bookId]!);
                                      },
                                trailing: IconButton(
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
                              ),
                            ),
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
