import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:material_ui/material_ui.dart';

import '../../core/manga/manga_follow.dart';
import '../../core/models/book.dart';
import '../../core/models/book_source.dart';
import '../../core/models/manga.dart';
import '../../core/sources/request_scheduler.dart';
import '../../core/storage/safe_index.dart';
import '../discover/discover_providers.dart';
import '../library/library_providers.dart';
import 'offline_download_provider.dart';

final mangaFollowStoreProvider = Provider<MangaFollowStore>(
  (ref) => MangaFollowStore(ref.read(libraryStoreProvider)),
);

/// Delivered follow-update alerts inbox for real in-app consumption & verification (M02).
class FollowNotificationInboxNotifier
    extends Notifier<List<FollowNotificationEvent>> {
  late final SafeIndex<FollowNotificationEvent> _index;
  late final Future<void> ready;

  @override
  List<FollowNotificationEvent> build() {
    final store = ref.read(libraryStoreProvider);
    _index = SafeIndex(
      () async => File(
        p.join((await store.vaultDirectory()).path, 'follow_inbox.json'),
      ),
      (raw) => (jsonDecode(raw) as List)
          .map(
            (item) =>
                FollowNotificationEvent.fromJson(item as Map<String, dynamic>),
          )
          .toList(),
    );
    ready = _hydrate();
    return const [];
  }

  Future<void> _hydrate() async {
    if (!ref.read(libraryStoreProvider).usesSeparatedProgress) return;
    try {
      final entries = await _index.read();
      if (ref.mounted) state = entries;
    } catch (_) {
      // A damaged inbox must fail writes instead of acknowledging lost alerts.
    }
  }

  Future<void> append(List<FollowNotificationEvent> events) async {
    if (events.isEmpty) return;
    await ready;
    if (!ref.mounted) throw StateError('追更通知已关闭');
    final store = ref.read(libraryStoreProvider);
    await store.serial(() async {
      final previous = store.usesSeparatedProgress
          ? await _index.read()
          : state;
      final seen = previous.map((e) => e.eventId).toSet();
      final next = [...events.where((e) => seen.add(e.eventId)), ...previous];
      if (store.usesSeparatedProgress) {
        await _index.write(jsonEncode(next.map((e) => e.toJson()).toList()));
      }
      if (ref.mounted) state = next;
    });
  }
}

final followNotificationInboxProvider =
    NotifierProvider<
      FollowNotificationInboxNotifier,
      List<FollowNotificationEvent>
    >(FollowNotificationInboxNotifier.new);

/// Delivery channel for follow-update alerts. Defaults to delivering into
/// [followNotificationInboxProvider]; can be overridden in tests to inject
/// delivery failures and verify retry recovery (M02).
final followNotificationDelivererProvider =
    Provider<FollowNotificationDeliverer>((ref) {
      return (events) async {
        await ref.read(followNotificationInboxProvider.notifier).append(events);
        return true;
      };
    });

final mangaFollowServiceProvider = Provider<MangaFollowService>((ref) {
  return MangaFollowService(
    store: ref.read(libraryStoreProvider),
    followStore: ref.read(mangaFollowStoreProvider),
    scheduler: ref.read(sourceRequestSchedulerProvider),
    notificationPermissionProvider: () =>
        ref.read(mangaFollowProvider).notificationPermission,
    notificationDeliverer: ref.read(followNotificationDelivererProvider),
    tocFetcher: (record, token) async {
      final res = await _fetchTocDetailed(ref, record, token);
      return res.chapters;
    },
    detailedTocFetcher: (record, token) =>
        _fetchTocDetailed(ref, record, token),
  );
});

Future<MangaTocFetchResult> _fetchTocDetailed(
  Ref ref,
  MangaFollowRecord record,
  RequestToken token,
) async {
  if (!await ref
      .read(offlineDownloadProvider.notifier)
      .ensureNetworkAllowed()) {
    throw OfflineModeBlockedException();
  }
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
  return engine.chaptersDetailed(
    source,
    record.remoteBookUrl,
    book: info.toMap(),
    token: token.createChild(
      suffix: 'toc',
      maxTimeout: const Duration(seconds: 20),
    ),
    priority: RequestPriority.background,
  );
}

@immutable
class MangaFollowState {
  const MangaFollowState({
    this.records = const <String, MangaFollowRecord>{},
    this.isRefreshing = false,
    this.onlyUpdates = false,
    this.notificationPermission = FollowNotificationPermission.notRequested,
  });

  final Map<String, MangaFollowRecord> records;
  final bool isRefreshing;
  final bool onlyUpdates;
  final FollowNotificationPermission notificationPermission;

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

  int get totalPendingNotifications => records.values
      .where((r) => r.following)
      .fold<int>(0, (sum, r) => sum + r.pendingNotifications.length);

  MangaFollowState copyWith({
    Map<String, MangaFollowRecord>? records,
    bool? isRefreshing,
    bool? onlyUpdates,
    FollowNotificationPermission? notificationPermission,
  }) => MangaFollowState(
    records: records ?? this.records,
    isRefreshing: isRefreshing ?? this.isRefreshing,
    onlyUpdates: onlyUpdates ?? this.onlyUpdates,
    notificationPermission:
        notificationPermission ?? this.notificationPermission,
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
    final store = ref.read(libraryStoreProvider);
    try {
      final rawPerm = await store.loadFollowNotificationPermission();
      if (!store.usesSeparatedProgress) {
        if (!ref.mounted) return;
        state = state.copyWith(
          notificationPermission: FollowNotificationPermission.fromName(
            rawPerm,
          ),
        );
        return;
      }
      final snap = await ref.read(mangaFollowStoreProvider).load();
      if (!ref.mounted) return;
      state = state.copyWith(
        records: snap.records,
        notificationPermission: FollowNotificationPermission.fromName(rawPerm),
      );
    } catch (_) {}
  }

  Future<void> reload() => _hydrate();

  void setOnlyUpdates(bool value) {
    state = state.copyWith(onlyUpdates: value);
  }

  /// Updates user notification authorization and persists it across restarts.
  /// When transitioning to [FollowNotificationPermission.granted], flushes any
  /// queued pending alerts automatically (M02).
  Future<List<FollowNotificationEvent>> setNotificationPermission(
    FollowNotificationPermission permission,
  ) async {
    state = state.copyWith(notificationPermission: permission);
    await ref
        .read(libraryStoreProvider)
        .saveFollowNotificationPermission(permission.name);
    if (permission == FollowNotificationPermission.granted) {
      final delivered = await ref
          .read(mangaFollowServiceProvider)
          .retryPendingNotifications();
      await _hydrate();
      return delivered;
    }
    return const [];
  }

  Future<List<FollowNotificationEvent>> retryPendingNotifications({
    String? bookId,
  }) async {
    final delivered = await ref
        .read(mangaFollowServiceProvider)
        .retryPendingNotifications(bookId: bookId);
    await _hydrate();
    return delivered;
  }

  Future<void> markChapterOpened(
    String bookId,
    String chapterInternalId,
  ) async {
    await ref
        .read(mangaFollowServiceProvider)
        .markChapterOpened(bookId, chapterInternalId);
    await _hydrate();
  }

  Future<void> markChapterRead(String bookId, String chapterInternalId) async {
    await ref
        .read(mangaFollowServiceProvider)
        .markChapterRead(bookId, chapterInternalId);
    await _hydrate();
  }

  Future<void> markChapterUnread(
    String bookId,
    String chapterInternalId,
  ) async {
    await ref
        .read(mangaFollowServiceProvider)
        .markChapterUnread(bookId, chapterInternalId);
    await _hydrate();
  }

  Future<void> markChapterOpenedByChapter(
    String bookId,
    MangaChapter chapter,
  ) async {
    final updated = await ref
        .read(mangaFollowServiceProvider)
        .markChapterStateByChapter(
          bookId,
          chapter,
          ChapterReadState.reading,
          allowDowngradeFromRead: false,
        );
    if (updated != null && ref.mounted) {
      state = state.copyWith(
        records: Map<String, MangaFollowRecord>.from(state.records)
          ..[bookId] = updated,
      );
    }
  }

  Future<void> markChapterReadByChapter(
    String bookId,
    MangaChapter chapter,
  ) async {
    final updated = await ref
        .read(mangaFollowServiceProvider)
        .markChapterStateByChapter(bookId, chapter, ChapterReadState.read);
    if (updated != null && ref.mounted) {
      state = state.copyWith(
        records: Map<String, MangaFollowRecord>.from(state.records)
          ..[bookId] = updated,
      );
    }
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
    if (!await ref
        .read(offlineDownloadProvider.notifier)
        .ensureNetworkAllowed()) {
      final existing =
          state.records[bookId] ??
          MangaFollowRecord(
            bookId: bookId,
            bookTitle: '',
            sourceId: '',
            remoteBookUrl: '',
            following: false,
          );
      return MangaFollowRefreshResult(
        record: existing,
        succeeded: false,
        errorMessage: '当前处于离线模式，已禁止联网刷新目录',
      );
    }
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
    if (!await ref
        .read(offlineDownloadProvider.notifier)
        .ensureNetworkAllowed()) {
      return const MangaFollowRefreshSummary(
        totalChecked: 0,
        succeededCount: 0,
        failedCount: 0,
        totalNewChapters: 0,
        notifications: [],
      );
    }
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
                ActionChip(
                  avatar: const Icon(Icons.inbox_outlined),
                  label: const Text('追更提醒'),
                  onPressed: () => showDialog<void>(
                    context: ctx,
                    builder: (dialogContext) => Consumer(
                      builder: (context, ref, _) {
                        final alerts = ref.watch(
                          followNotificationInboxProvider,
                        );
                        return AlertDialog(
                          title: const Text('追更提醒'),
                          content: SizedBox(
                            width: 360,
                            child: alerts.isEmpty
                                ? const Text('暂无追更提醒')
                                : ListView.builder(
                                    shrinkWrap: true,
                                    itemCount: alerts.length,
                                    itemBuilder: (_, i) => ListTile(
                                      title: Text(alerts[i].bookTitle),
                                      subtitle: Text(alerts[i].chapterTitle),
                                    ),
                                  ),
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(dialogContext),
                              child: const Text('关闭'),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
                ActionChip(
                  avatar: Icon(
                    followState.notificationPermission ==
                            FollowNotificationPermission.granted
                        ? Icons.notifications_active_rounded
                        : Icons.notifications_paused_outlined,
                    size: 16,
                  ),
                  label: Text(
                    '通知权限：${followState.notificationPermission.label}',
                  ),
                  onPressed: () async {
                    final next =
                        followState.notificationPermission ==
                            FollowNotificationPermission.granted
                        ? FollowNotificationPermission.denied
                        : FollowNotificationPermission.granted;
                    final flushed = await notifier.setNotificationPermission(
                      next,
                    );
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          next == FollowNotificationPermission.granted
                              ? (flushed.isNotEmpty
                                    ? '已允许更新通知，并补发 ${flushed.length} 条待发提醒'
                                    : '已允许更新通知')
                              : '已拒绝更新通知（待发提醒将保留，重新允许后可补发）',
                        ),
                      ),
                    );
                  },
                ),
                if (followState.totalPendingNotifications > 0)
                  ActionChip(
                    avatar: const Icon(Icons.send_rounded, size: 16),
                    label: Text(
                      '重发待发通知 (${followState.totalPendingNotifications})',
                    ),
                    onPressed: () async {
                      final delivered = await notifier
                          .retryPendingNotifications();
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            delivered.isNotEmpty
                                ? '已补发 ${delivered.length} 条更新提醒'
                                : '暂无可发提醒（请检查通知权限是否已允许）',
                          ),
                        ),
                      );
                    },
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
                                if (rec.pendingMissingChapterIds.isNotEmpty)
                                  IconButton(
                                    tooltip: '核对消失章节',
                                    icon: const Icon(Icons.rule_rounded),
                                    onPressed: () async {
                                      final answer = await showDialog<bool>(
                                        context: context,
                                        builder: (ctx) => AlertDialog(
                                          title: const Text('确认原站已删除章节'),
                                          content: Text(
                                            '本次目录缺少 ${rec.pendingMissingChapterIds.length} 章。确认前请核对来源目录是否完整。书签与离线文件会保留。',
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(ctx, false),
                                              child: const Text('继续保留'),
                                            ),
                                            FilledButton(
                                              onPressed: () =>
                                                  Navigator.pop(ctx, true),
                                              child: const Text('确认已删除'),
                                            ),
                                          ],
                                        ),
                                      );
                                      if (answer != true || !context.mounted) {
                                        return;
                                      }
                                      await ref
                                          .read(mangaFollowServiceProvider)
                                          .confirmPendingRemovals(
                                            rec.bookId,
                                            expectedMissingChapterIds:
                                                rec.pendingMissingChapterIds,
                                          );
                                      if (context.mounted) {
                                        await notifier.reload();
                                      }
                                    },
                                  ),
                                IconButton(
                                  tooltip: '章节已读管理',
                                  onPressed: rec.chapters.isEmpty
                                      ? null
                                      : () => _openChapterReadStateSheet(
                                          context,
                                          rec.bookId,
                                        ),
                                  icon: const Icon(
                                    Icons.checklist_rtl_rounded,
                                    size: 19,
                                  ),
                                ),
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
                                      : () async {
                                          final res = await notifier
                                              .refreshSingle(rec.bookId);
                                          if (!context.mounted) return;
                                          if (res.notifications.isNotEmpty) {
                                            ScaffoldMessenger.of(
                                              context,
                                            ).showSnackBar(
                                              SnackBar(
                                                content: Text(
                                                  '《${rec.bookTitle}》新增 ${res.notifications.length} 话，已投递提醒',
                                                ),
                                              ),
                                            );
                                          }
                                        },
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

void _openChapterReadStateSheet(BuildContext context, String bookId) {
  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => Consumer(
      builder: (ctx, ref, _) {
        final rec = ref.watch(mangaFollowProvider).records[bookId];
        final notifier = ref.read(mangaFollowProvider.notifier);
        if (rec == null) {
          return const SizedBox(
            height: 200,
            child: Center(child: Text('未找到追更记录')),
          );
        }
        return SizedBox(
          height: MediaQuery.sizeOf(ctx).height * 0.65,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${rec.bookTitle} · 章节阅读状态',
                  style: Theme.of(ctx).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                Text(
                  '共 ${rec.chapters.length} 话 · 未读 ${rec.unreadCount} 话',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: ListView.builder(
                    itemCount: rec.chapters.length,
                    itemBuilder: (_, i) {
                      final ch = rec.chapters[i];
                      final isRead = ch.readState == ChapterReadState.read;
                      final statusLabel = switch (ch.readState) {
                        ChapterReadState.unread => '未读',
                        ChapterReadState.reading => '阅读中',
                        ChapterReadState.read => '已读',
                        ChapterReadState.unknown => '未知',
                      };
                      return ListTile(
                        dense: true,
                        title: Text(
                          ch.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text('状态：$statusLabel'),
                        trailing: TextButton(
                          onPressed: () => isRead
                              ? notifier.markChapterUnread(
                                  bookId,
                                  ch.internalId,
                                )
                              : notifier.markChapterRead(bookId, ch.internalId),
                          child: Text(isRead ? '标为未读' : '标为已读'),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}
