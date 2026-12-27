import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/manga/manga_follow.dart';
import '../../core/models/book.dart';
import '../../core/models/book_source.dart';
import '../../core/models/manga.dart';
import '../../core/sources/request_scheduler.dart';
import '../discover/discover_providers.dart';
import '../library/library_providers.dart';

final mangaFollowStoreProvider = Provider<MangaFollowStore>(
  (ref) => MangaFollowStore(ref.read(libraryStoreProvider)),
);

final mangaFollowServiceProvider = Provider<MangaFollowService>((ref) {
  return MangaFollowService(
    store: ref.read(libraryStoreProvider),
    followStore: ref.read(mangaFollowStoreProvider),
    scheduler: ref.read(sourceRequestSchedulerProvider),
    tocFetcher: (record, token) async {
      final sources = ref.read(bookSourcesProvider);
      final source = sources.cast<BookSource?>().firstWhere(
        (s) =>
            s != null &&
            (s.id == record.sourceId || s.legacyIds.contains(record.sourceId)),
        orElse: () => null,
      );
      if (source == null) {
        throw StateError('原书源不存在或已删除，请重绑书源');
      }
      if (!source.enabled) {
        throw StateError('对应书源已停用');
      }
      final engine = ref.read(mangaSourceEngineProvider);
      MangaBookInfo info;
      try {
        info = await engine.bookInfo(
          source,
          record.remoteBookUrl,
          token: token.createChild(
            suffix: 'info',
            maxTimeout: const Duration(seconds: 12),
          ),
          priority: RequestPriority.background,
        );
      } on RequestCancelledException {
        rethrow;
      } catch (_) {
        info = MangaBookInfo(
          title: record.bookTitle,
          author: '',
          bookUrl: record.remoteBookUrl,
          tocUrl: record.remoteBookUrl,
        );
      }
      return engine.chapters(
        source,
        record.remoteBookUrl,
        book: info.toMap(),
        token: token.createChild(
          suffix: 'toc',
          maxTimeout: const Duration(seconds: 20),
        ),
        priority: RequestPriority.background,
      );
    },
  );
});

@immutable
class MangaFollowState {
  const MangaFollowState({
    this.records = const <String, MangaFollowRecord>{},
    this.isRefreshing = false,
    this.onlyUpdates = false,
  });

  final Map<String, MangaFollowRecord> records;
  final bool isRefreshing;
  final bool onlyUpdates;

  List<MangaFollowRecord> get followedList {
    final active = records.values.where((r) => r.following).toList();
    if (onlyUpdates) {
      return active.where((r) => r.hasUpdates).toList(growable: false);
    }
    return active;
  }

  int get totalNewUpdates => records.values
      .where((r) => r.following)
      .fold<int>(0, (sum, r) => sum + r.newCount);

  MangaFollowState copyWith({
    Map<String, MangaFollowRecord>? records,
    bool? isRefreshing,
    bool? onlyUpdates,
  }) => MangaFollowState(
    records: records ?? this.records,
    isRefreshing: isRefreshing ?? this.isRefreshing,
    onlyUpdates: onlyUpdates ?? this.onlyUpdates,
  );
}

class MangaFollowNotifier extends Notifier<MangaFollowState> {
  late final Future<void> ready;

  @override
  MangaFollowState build() {
    ready = _hydrate();
    return const MangaFollowState();
  }

  Future<void> _hydrate() async {
    try {
      final snap = await ref.read(mangaFollowStoreProvider).load();
      if (!ref.mounted) return;
      state = state.copyWith(records: snap.records);
    } catch (_) {}
  }

  Future<void> reload() => _hydrate();

  void setOnlyUpdates(bool value) {
    state = state.copyWith(onlyUpdates: value);
  }

  Future<void> toggleFollow(BookItem book) async {
    final existing = state.records[book.id];
    final svc = ref.read(mangaFollowServiceProvider);
    if (existing != null && existing.following) {
      await svc.unfollowBook(book.id);
    } else {
      await svc.followBook(book);
    }
    await _hydrate();
  }

  Future<void> setNotifications(String bookId, bool enabled) async {
    await ref
        .read(mangaFollowServiceProvider)
        .setNotificationsEnabled(bookId, enabled);
    await _hydrate();
  }

  Future<MangaFollowRefreshResult> refreshSingle(String bookId) async {
    state = state.copyWith(isRefreshing: true);
    try {
      final res = await ref
          .read(mangaFollowServiceProvider)
          .refreshBook(bookId);
      await _hydrate();
      return res;
    } finally {
      if (ref.mounted) state = state.copyWith(isRefreshing: false);
    }
  }

  Future<MangaFollowRefreshSummary> refreshAll({
    bool failedOnly = false,
  }) async {
    state = state.copyWith(isRefreshing: true);
    try {
      final summary = await ref
          .read(mangaFollowServiceProvider)
          .refreshAll(failedOnly: failedOnly);
      await _hydrate();
      return summary;
    } finally {
      if (ref.mounted) state = state.copyWith(isRefreshing: false);
    }
  }
}

final mangaFollowProvider =
    NotifierProvider<MangaFollowNotifier, MangaFollowState>(
      MangaFollowNotifier.new,
    );

/// Bottom sheet displaying followed manga, update counts, read status, and
/// refresh/retry controls accessible from the Comic tab (M2).
class MangaFollowsSheet extends ConsumerWidget {
  const MangaFollowsSheet({super.key, required this.onOpenBook});

  final ValueChanged<BookItem> onOpenBook;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final followState = ref.watch(mangaFollowProvider);
    final notifier = ref.read(mangaFollowProvider.notifier);
    final books = ref.watch(libraryProvider.select((s) => s.books));
    final byId = <String, BookItem>{for (final b in books) b.id: b};
    final items = followState.followedList;
    final hasFailures = followState.records.values.any(
      (r) => r.following && r.lastError != null && r.lastError!.isNotEmpty,
    );
    final scheme = Theme.of(context).colorScheme;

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
                        '漫画追更',
                        style: Theme.of(ctx).textTheme.titleLarge
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        '共关注 ${followState.records.values.where((r) => r.following).length} 部 · 新增 ${followState.totalNewUpdates} 话',
                        style: Theme.of(ctx).textTheme.bodySmall
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                FilledButton.tonalIcon(
                  onPressed: followState.isRefreshing
                      ? null
                      : () => notifier.refreshAll(),
                  icon: const Icon(Icons.refresh_rounded, size: 17),
                  label: const Text('刷新全部'),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                FilterChip(
                  label: const Text('只看有更新'),
                  selected: followState.onlyUpdates,
                  onSelected: notifier.setOnlyUpdates,
                ),
                if (hasFailures)
                  ActionChip(
                    avatar: const Icon(Icons.replay_rounded, size: 16),
                    label: const Text('重试失败项'),
                    onPressed: followState.isRefreshing
                        ? null
                        : () => notifier.refreshAll(failedOnly: true),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Expanded(
              child: items.isEmpty
                  ? Center(
                      child: Text(
                        followState.onlyUpdates
                            ? '当前暂无新章节更新'
                            : '还没有关注在线漫画。\n在书架或漫画卡片菜单中点击「关注追更」即可开始追踪。',
                        textAlign: TextAlign.center,
                        style: Theme.of(ctx).textTheme.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                          height: 1.6,
                        ),
                      ),
                    )
                  : ListView.separated(
                      controller: scrollCtrl,
                      itemCount: items.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (_, i) {
                        final rec = items[i];
                        final book = byId[rec.bookId];
                        final checkedLabel = rec.lastSuccessAt != null
                            ? '上次成功：${rec.lastSuccessAt!.hour.toString().padLeft(2, '0')}:${rec.lastSuccessAt!.minute.toString().padLeft(2, '0')}'
                            : '尚未检查';
                        return Card(
                          child: ListTile(
                            title: Text(
                              rec.bookTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            subtitle: Text(
                              rec.lastError != null && rec.lastError!.isNotEmpty
                                  ? '检查失败：${rec.lastError} · $checkedLabel'
                                  : '新增 ${rec.newCount} · 未读 ${rec.unreadCount} · 最新：${rec.latestChapterTitle.isEmpty ? '待获取' : rec.latestChapterTitle} · $checkedLabel',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            onTap: book == null
                                ? null
                                : () {
                                    Navigator.pop(ctx);
                                    onOpenBook(book);
                                  },
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  tooltip: rec.notificationsEnabled
                                      ? '关闭更新提醒'
                                      : '开启更新提醒',
                                  onPressed: () => notifier.setNotifications(
                                    rec.bookId,
                                    !rec.notificationsEnabled,
                                  ),
                                  icon: Icon(
                                    rec.notificationsEnabled
                                        ? Icons.notifications_active_rounded
                                        : Icons.notifications_off_outlined,
                                    size: 19,
                                  ),
                                ),
                                IconButton(
                                  tooltip: '刷新目录',
                                  onPressed: followState.isRefreshing
                                      ? null
                                      : () =>
                                            notifier.refreshSingle(rec.bookId),
                                  icon: const Icon(
                                    Icons.sync_rounded,
                                    size: 19,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
