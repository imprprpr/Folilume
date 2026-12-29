import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/book_source.dart';
import '../../core/storage/library_store.dart';
import '../../core/storage/safe_index.dart';
import '../../core/sources/book_source_service.dart';
import '../../core/sources/image_request_headers.dart';
import '../../core/sources/manga_source_engine.dart';
import '../../core/sources/request_scheduler.dart';
import '../../core/sources/source_auth_policy.dart';
import '../../core/sources/source_cookie_store.dart';
import '../../core/sources/source_diagnostics.dart';
import '../../core/sources/source_identity.dart';
import '../library/library_providers.dart';
import '../manga/manga_follow_provider.dart';
import '../manga/offline_download_provider.dart';

final sourceCookieStoreProvider = Provider<SourceCookieStore>(
  (ref) => SourceCookieStore(
    onSessionChanged: (id) {
      if (ref.mounted) {
        ref.read(sourceSessionRevisionsProvider.notifier).bump(id);
      }
    },
  ),
);

final sourceRequestSchedulerProvider = Provider<SourceRequestScheduler>(
  (ref) => SourceRequestScheduler(),
);

/// Tracks per-source session/credential revision counters (N3/N5).
/// Bumped whenever a source's session is cleared or its UA/Cookie/Auth/baseUrl
/// changes so [ScopedNetworkImage] bypasses stale cached images.
class SourceSessionRevisionsNotifier extends Notifier<Map<String, int>> {
  @override
  Map<String, int> build() => const <String, int>{};

  int bump(String sourceId) {
    final trimmed = sourceId.trim();
    if (trimmed.isEmpty) return 0;
    final nextVal = (state[trimmed] ?? 0) + 1;
    state = {...state, trimmed: nextVal};
    return nextVal;
  }
}

final sourceSessionRevisionsProvider =
    NotifierProvider<SourceSessionRevisionsNotifier, Map<String, int>>(
      SourceSessionRevisionsNotifier.new,
    );

final mangaSourceEngineProvider = Provider<MangaSourceEngine>(
  (ref) => MangaSourceEngine(
    globalUserAgentProvider: () => ref.read(settingsProvider).defaultUserAgent,
    ensureNetworkAllowed: () =>
        ref.read(offlineDownloadProvider.notifier).ensureNetworkAllowed(),
  ),
);

/// O(1) lookup map derived from [bookSourcesProvider] so per-request session
/// scope checks and UI live-source lookups never rescan 1,000+ sources.
final bookSourcesByIdProvider = Provider<Map<String, BookSource>>((ref) {
  final list = ref.watch(bookSourcesProvider);
  return <String, BookSource>{for (final s in list) s.id: s};
});

final bookSourceServiceProvider = Provider<BookSourceService>(
  (ref) => BookSourceService(
    globalUserAgentProvider: () => ref.read(settingsProvider).defaultUserAgent,
    mangaEngine: ref.read(mangaSourceEngineProvider),
    cookieStore: ref.read(sourceCookieStoreProvider),
    scheduler: ref.read(sourceRequestSchedulerProvider),
    ensureNetworkAllowed: () =>
        ref.read(offlineDownloadProvider.notifier).ensureNetworkAllowed(),
    hasPersistedSource: (sourceId) {
      if (!ref.mounted) return false;
      return ref.read(bookSourcesByIdProvider).containsKey(sourceId);
    },
    isSessionScopeValid: (sourceId, expectedAccountKey) {
      if (!ref.mounted) return false;
      final current = ref.read(bookSourcesByIdProvider)[sourceId];
      if (current == null || !current.enabled) return false;
      return SourceAuthPolicy.accountFingerprint(current) == expectedAccountKey;
    },
  ),
);

final sourceDiagnosticsServiceProvider = Provider<SourceDiagnosticsService>(
  (ref) => SourceDiagnosticsService(
    bookSourceService: ref.read(bookSourceServiceProvider),
    cookieStore: ref.read(sourceCookieStoreProvider),
    globalUserAgentProvider: () => ref.read(settingsProvider).defaultUserAgent,
  ),
);

final sourceMigrationServiceProvider = Provider<SourceMigrationService>(
  (ref) => SourceMigrationService(
    store: ref.read(libraryStoreProvider),
    cookieStore: ref.read(sourceCookieStoreProvider),
    onSessionInvalidated: (id) {
      if (ref.mounted) {
        ref.read(sourceSessionRevisionsProvider.notifier).bump(id);
      }
    },
    onCancelSourceRequests: (id) {
      ref.read(bookSourceServiceProvider).clearSession(id);
      ref.read(mangaSourceEngineProvider).cancelGroup('source_$id');
    },
    extraMigrationHooks: [
      (fromId, toSource) => ref
          .read(mangaFollowServiceProvider)
          .migrateSourceReferences(fromId, toSource),
      (fromId, toSource) => ref
          .read(offlineDownloadManagerProvider)
          .migrateSourceReferences(fromId, toSource),
    ],
    extraImpactProvider: (sourceIds) async {
      final follows = await ref
          .read(mangaFollowServiceProvider)
          .countFollowedBySources(sourceIds);
      final offline = await ref
          .read(offlineDownloadManagerProvider)
          .countImpactBySources(sourceIds);
      return (
        followCount: follows,
        offlineChapters: offline.chapterCount,
        offlineBytes: offline.bytes,
      );
    },
  ),
);

/// Persisted list of user-defined Parent Source Groups (父书源).
class ParentGroupsNotifier extends Notifier<List<String>> {
  late final Future<void> ready;
  @override
  List<String> build() {
    ready = _hydrate();
    return const [];
  }

  Future<void> _hydrate() async {
    final loaded = await ref.read(libraryStoreProvider).loadParentGroups();
    if (!ref.mounted) return;
    state = loaded;
  }

  Future<void> reload() => _hydrate();

  Future<void> _save(List<String> next) async {
    state = next;
    await ref.read(libraryStoreProvider).saveParentGroups(next);
  }

  Future<void> ensureGroup(String name) async {
    await ready;
    final trimmed = name.trim();
    if (trimmed.isEmpty || state.contains(trimmed)) return;
    await _save([...state, trimmed]);
  }

  Future<void> ensureGroups(Iterable<String> names) async {
    await ready;
    final next = List<String>.from(state);
    var changed = false;
    for (final raw in names) {
      final trimmed = raw.trim();
      if (trimmed.isNotEmpty && !next.contains(trimmed)) {
        next.add(trimmed);
        changed = true;
      }
    }
    if (changed) await _save(next);
  }

  Future<void> renameGroup(String oldName, String newName) async {
    await ready;
    final target = newName.trim();
    if (target.isEmpty || oldName == target) return;
    final next = <String>[];
    for (final g in state) {
      final mapped = g == oldName ? target : g;
      if (!next.contains(mapped)) next.add(mapped);
    }
    if (!next.contains(target)) next.add(target);
    await _save(next);
  }

  Future<void> removeGroup(String name) async {
    await ready;
    final next = state.where((g) => g != name).toList();
    await _save(next);
  }
}

final parentGroupsProvider =
    NotifierProvider<ParentGroupsNotifier, List<String>>(
      ParentGroupsNotifier.new,
    );

/// Manages all user-added book sources (no built-in sources).
class BookSourcesNotifier extends Notifier<List<BookSource>> {
  late final Future<bool> ready;
  final _queue = SerialQueue();
  @override
  List<BookSource> build() {
    ready = _hydrate();
    return const [];
  }

  Future<bool> _hydrate() async {
    final store = ref.read(libraryStoreProvider);
    try {
      final loaded = await store.loadBookSources();
      if (!ref.mounted) return false;
      state = loaded;
      if (store.recoveredSources) {
        ref.read(storageNoticeProvider.notifier).show('已从备份恢复书源');
      }
      if (loaded.isNotEmpty) {
        await ref
            .read(parentGroupsProvider.notifier)
            .ensureGroups(loaded.map((s) => s.effectiveParentGroup));
      }
      return true;
    } catch (_) {
      if (ref.mounted) {
        ref.read(storageNoticeProvider.notifier).show('书源读取失败，已暂停写入。请检查存储后重启。');
      }
      return false;
    }
  }

  Future<bool> reload() => _queue.run(_hydrate);

  Future<T> _commit<T>(T failure, Future<T> Function() operation) =>
      _queue.run(() async {
        if (await ready) {
          try {
            return await operation();
          } catch (_) {
            // Keep the last committed list on failure.
          }
        }
        if (ref.mounted) {
          ref.read(storageNoticeProvider.notifier).show('书源未保存，请检查存储后重试');
        }
        return failure;
      });

  Future<void> _save(List<BookSource> next) async {
    await ref.read(libraryStoreProvider).saveBookSources(next);
    state = next;
  }

  Future<bool> addSource(BookSource source) => _commit<bool>(false, () async {
    await ref
        .read(parentGroupsProvider.notifier)
        .ensureGroup(source.effectiveParentGroup);
    await _save([source, ...state]);
    ref.read(bookSourceServiceProvider).notifySourceAdded(source.id);
    return true;
  });

  Future<int> importSources(
    List<BookSource> incoming, {
    String? targetParentGroup,
    Map<int, SourceImportAction> decisionOverrides = const {},
    Map<int, String> conflictTargetIds = const {},
    Map<int, SourceMergeFieldPolicy> fieldPolicies = const {},
  }) => _commit<int>(-1, () async {
    if (incoming.isEmpty) return 0;
    final store = ref.read(libraryStoreProvider);
    final identityStore = SourceIdentityStore(store);
    final (applied, changedCount) = await store.exclusive(() async {
      final existing = store.usesSeparatedProgress
          ? await store.loadBookSources()
          : state;
      final aliasMap = store.usesSeparatedProgress
          ? await identityStore.load()
          : const SourceIdentityMap();
      final plan = SourceImportPlanner.plan(
        existing: existing,
        incoming: incoming,
        aliasMap: aliasMap,
      );
      final applied = SourceImportPlanner.applyDecisions(
        existing: existing,
        plan: plan,
        overrides: decisionOverrides,
        conflictTargetIds: conflictTargetIds,
        fieldPolicies: fieldPolicies,
        targetParentGroup: targetParentGroup,
        aliasMap: aliasMap,
      );
      final changedCount =
          applied.addedCount + applied.updatedCount + applied.savedAsNewCount;
      if (changedCount == 0) return (applied, 0);

      final groupsToEnsure = applied.sources
          .map((s) => s.effectiveParentGroup)
          .toSet();
      if (store.usesSeparatedProgress) {
        // H12: Unified RestoreJournal transaction across alias table, sources & parent groups.
        final vault = await store.vaultDirectory();
        final journal = await RestoreJournal.begin(vault);
        try {
          if (!applied.aliasMap.sameAliasesAs(aliasMap)) {
            await identityStore.save(applied.aliasMap);
          }
          await store.saveBookSources(applied.sources);
          final existingGroups = await store.loadParentGroups();
          final mergedGroups = <String>{
            ...existingGroups,
            ...groupsToEnsure,
          }.toList(growable: false);
          if (mergedGroups.length != existingGroups.length) {
            await store.saveParentGroups(mergedGroups);
          }
          await journal.commit();
        } catch (_) {
          try {
            await journal.rollback();
          } catch (_) {
            store.blockUntilRecovery();
          }
          rethrow;
        }
      } else {
        final groups = {...await store.loadParentGroups(), ...groupsToEnsure};
        await store.saveParentGroups(groups.toList());
        await store.saveBookSources(applied.sources);
      }
      return (applied, changedCount);
    });
    if (changedCount == 0) return 0;
    state = await store.loadBookSources();
    await ref.read(parentGroupsProvider.notifier).reload();
    final svc = ref.read(bookSourceServiceProvider);
    for (final src in applied.sources) {
      if (!applied.sessionInvalidatedSourceIds.contains(src.id)) {
        // Clear any deletion tombstone for freshly imported/re-created IDs
        // without invalidating untouched unrelated sources.
        if (incoming.any((inc) => inc.id == src.id)) {
          svc.notifySourceAdded(src.id);
        }
      }
    }
    for (final sid in applied.sessionInvalidatedSourceIds) {
      await _invalidateSourceRuntime(
        sid,
        freezeDownloads: true,
        freezeReason: '书源凭据或作用域已变更，已暂停未完成下载',
      );
    }
    return changedCount;
  });

  Future<void> _invalidateSourceRuntime(
    String sourceId, {
    required bool freezeDownloads,
    required String freezeReason,
  }) async {
    ref.read(bookSourceServiceProvider).clearSession(sourceId);
    await ref.read(mangaSourceEngineProvider).clearSession(sourceId);
    await ref.read(mangaSourceEngineProvider).cancelGroup('source_$sourceId');
    if (freezeDownloads) {
      await ref
          .read(offlineDownloadManagerProvider)
          .freezeTasksForSource(sourceId, reason: freezeReason);
      if (ref.mounted) {
        await ref.read(offlineDownloadProvider.notifier).reload();
      }
    }
    if (ref.mounted) {
      ref.read(sourceSessionRevisionsProvider.notifier).bump(sourceId);
    }
  }

  Future<SourceImpactReport> computeDeleteImpact(Set<String> sourceIds) => ref
      .read(sourceMigrationServiceProvider)
      .computeImpact(sourceIds: sourceIds);

  Future<SourceRebindReport?> rebindSource({
    required String fromSourceId,
    required BookSource toSource,
    bool rewriteBookUrlDomain = true,
    bool removeOldSource = false,
  }) => _commit<SourceRebindReport?>(null, () async {
    final report = await ref
        .read(sourceMigrationServiceProvider)
        .rebindSource(
          fromSourceId: fromSourceId,
          toSource: toSource,
          rewriteBookUrlDomain: rewriteBookUrlDomain,
          removeOldSource: removeOldSource,
        );
    final reloaded = await ref.read(libraryStoreProvider).loadBookSources();
    if (ref.mounted) {
      state = reloaded;
      await ref.read(libraryProvider.notifier).reloadFromStore();
      await ref.read(globalSearchPresetProvider.notifier).reload();
      await ref.read(mangaFollowProvider.notifier).reload();
      await ref.read(offlineDownloadProvider.notifier).reload();
    }
    return report;
  });

  Future<void> updateSource(BookSource updated) =>
      _commit<void>(null, () async {
        final previous = state.cast<BookSource?>().firstWhere(
          (s) => s?.id == updated.id,
          orElse: () => null,
        );
        var effective = updated;
        var originChanged = false;
        var accountChanged = false;
        var credentialChanged = false;

        if (previous != null) {
          final transition = SourceIdentity.sanitizeCredentialTransition(
            previous: previous,
            next: updated,
          );
          effective = transition.source;
          originChanged = transition.originChanged;
          accountChanged = transition.accountChanged;
          credentialChanged = transition.credentialChanged;
        }

        final shouldInvalidate =
            previous == null ||
            originChanged ||
            accountChanged ||
            credentialChanged ||
            previous.userAgent != effective.userAgent ||
            (previous.enabled && !effective.enabled);
        // Cancel queued & in-flight tasks immediately BEFORE persisting to disk
        // so late responses cannot slip through during the disk write window.
        if (shouldInvalidate) {
          ref.read(bookSourceServiceProvider).clearSession(effective.id);
        }

        await ref
            .read(parentGroupsProvider.notifier)
            .ensureGroup(effective.effectiveParentGroup);
        final next = state
            .map((s) => s.id == effective.id ? effective : s)
            .toList();
        await _save(next);
        if (shouldInvalidate) {
          await _invalidateSourceRuntime(
            effective.id,
            freezeDownloads:
                originChanged ||
                accountChanged ||
                credentialChanged ||
                !effective.enabled,
            freezeReason: !effective.enabled
                ? '对应书源已停用，下载任务已暂停'
                : '书源站点或凭据已变更，下载任务已冻结',
          );
        }
      });

  Future<void> toggleEnabled(String id, bool enabled) =>
      _commit<void>(null, () async {
        if (!enabled) {
          ref.read(bookSourceServiceProvider).clearSession(id);
        }
        final next = state
            .map((s) => s.id == id ? s.copyWith(enabled: enabled) : s)
            .toList();
        await _save(next);
        if (!enabled) {
          await _invalidateSourceRuntime(
            id,
            freezeDownloads: true,
            freezeReason: '对应书源已停用，下载任务已暂停',
          );
        }
      });

  Future<void> _stopDeletedSources(
    Iterable<String> ids, {
    required String reason,
  }) async {
    for (final id in ids) {
      await ref.read(mangaSourceEngineProvider).clearSession(id);
      await ref.read(mangaSourceEngineProvider).cancelGroup('source_$id');
      await ref
          .read(offlineDownloadManagerProvider)
          .freezeTasksForSource(id, reason: reason);
      ref.read(sourceSessionRevisionsProvider.notifier).bump(id);
    }
  }

  // Block queued requests immediately. A failed save restores availability
  // without reviving any token from before the attempted deletion.
  Future<void> _saveRemoval(Iterable<String> ids, List<BookSource> next) async {
    final svc = ref.read(bookSourceServiceProvider);
    final existing = state.map((s) => s.id).toSet();
    final removing = ids.where(existing.contains).toList();
    removing.forEach(svc.markSourceDeleted);
    try {
      await _save(next);
    } catch (_) {
      removing.forEach(svc.notifySourceAdded);
      rethrow;
    }
  }

  Future<void> removeSource(String id) => _commit<void>(null, () async {
    final next = state.where((s) => s.id != id).toList();
    await _saveRemoval([id], next);
    await _stopDeletedSources([id], reason: '对应书源已删除，已停止关联下载');
  });

  /// Batch-delete multiple sources at once.
  Future<int> removeSources(Set<String> ids) => _commit<int>(-1, () async {
    if (ids.isEmpty) return 0;
    final before = state.length;
    final next = state.where((s) => !ids.contains(s.id)).toList();
    await _saveRemoval(ids, next);
    await _stopDeletedSources(ids, reason: '对应书源已删除，已停止关联下载');
    return before - next.length;
  });

  /// Renames a Parent Source Group and updates all child sources under it.
  Future<void> renameParentGroup(String oldName, String newName) =>
      _commit<void>(null, () async {
        final target = newName.trim();
        if (target.isEmpty || oldName == target) return;
        final next = state
            .map(
              (s) => s.effectiveParentGroup == oldName
                  ? s.copyWith(parentGroup: target)
                  : s,
            )
            .toList();
        await _save(next);
        await ref
            .read(parentGroupsProvider.notifier)
            .renameGroup(oldName, target);
      });

  /// Directly deletes a Parent Source Group and ALL child sources under it.
  Future<int> removeParentGroup(String groupName) => _commit<int>(-1, () async {
    final removedIds = state
        .where((s) => s.effectiveParentGroup == groupName)
        .map((s) => s.id)
        .toList(growable: false);
    final before = state.length;
    final next = state
        .where((s) => s.effectiveParentGroup != groupName)
        .toList();
    await _saveRemoval(removedIds, next);
    await ref.read(parentGroupsProvider.notifier).removeGroup(groupName);
    if (removedIds.isNotEmpty) {
      await _stopDeletedSources(removedIds, reason: '所属父书源已删除，已停止关联下载');
    }
    return before - next.length;
  });
}

final bookSourcesProvider =
    NotifierProvider<BookSourcesNotifier, List<BookSource>>(
      BookSourcesNotifier.new,
    );

/// Explicit status of the user's global search preset resolution (M4-C).
enum GlobalSearchPresetStatus {
  loading('载入中'),
  loadFailed('读取失败'),
  unconfiguredDefault('默认前 5 个'),
  configuredValid('已预设'),
  configuredPartial('部分失效'),
  allInvalid('全部失效'),
  explicitlyCleared('已清空预设');

  const GlobalSearchPresetStatus(this.label);
  final String label;
}

/// Detailed resolution outcome for Global Concurrent Search (M4-C).
@immutable
class GlobalSearchPresetResolution {
  const GlobalSearchPresetResolution({
    required this.status,
    required this.targets,
    this.invalidIds = const [],
    this.message = '',
  });

  final GlobalSearchPresetStatus status;
  final List<BookSource> targets;
  final List<String> invalidIds;
  final String message;

  bool get canSearch => targets.isNotEmpty;
}

/// Persisted set of preset source IDs selected by the user for Global
/// Concurrent Search (全局并发搜索预设书源).
///
/// Tracks [isLoading], [loadFailed], and [configured] explicitly so async
/// hydration, read errors, explicit clearing, or all-invalid presets NEVER
/// silently expand into default global search requests (M4-C).
class GlobalSearchPresetNotifier extends Notifier<Set<String>> {
  late Future<void> ready;
  bool _isLoading = true;
  bool _loadFailed = false;
  bool _configured = false;

  bool get isLoading => _isLoading;
  bool get loadFailed => _loadFailed;
  bool get configured => _configured;

  @override
  Set<String> build() {
    ready = _hydrate();
    return const <String>{};
  }

  Future<void> _hydrate() async {
    _isLoading = true;
    _loadFailed = false;
    try {
      final store = ref.read(libraryStoreProvider);
      final loaded = await store.loadGlobalSearchSourceIds();
      final persistedConfigured = await store
          .loadGlobalSearchPresetConfigured();
      if (!ref.mounted) return;
      _configured =
          persistedConfigured == true ||
          (persistedConfigured == null && loaded.isNotEmpty);
      _isLoading = false;
      _loadFailed = false;
      state = loaded.toSet();
    } catch (_) {
      if (!ref.mounted) return;
      _isLoading = false;
      _loadFailed = true;
      state = const <String>{};
    }
  }

  Future<void> reload() {
    final future = _hydrate();
    ready = future;
    return future;
  }

  Future<void> _save(Set<String> next, {required bool configured}) async {
    _configured = configured;
    _isLoading = false;
    _loadFailed = false;
    state = next;
    final store = ref.read(libraryStoreProvider);
    await store.saveGlobalSearchSourceIds(next.toList());
    await store.saveGlobalSearchPresetConfigured(configured);
  }

  Future<void> toggleSource(String sourceId) async {
    final next = Set<String>.from(state);
    if (!next.add(sourceId)) {
      next.remove(sourceId);
    }
    await _save(next, configured: true);
  }

  Future<void> setSources(Iterable<String> ids) async {
    await _save(ids.toSet(), configured: true);
  }

  Future<void> toggleGroup(
    String groupName,
    List<BookSource> enabledSources,
  ) async {
    final groupIds = enabledSources
        .where((s) => s.effectiveParentGroup == groupName)
        .map((s) => s.id)
        .toSet();
    if (groupIds.isEmpty) return;
    final next = Set<String>.from(state);
    final allSelected = groupIds.every(next.contains);
    if (allSelected) {
      next.removeAll(groupIds);
    } else {
      next.addAll(groupIds);
    }
    await _save(next, configured: true);
  }

  /// Explicitly clears the preset so global search sends 0 requests until
  /// the user selects sources again or clicks「恢复默认」.
  Future<void> clearExplicitly() async =>
      _save(const <String>{}, configured: true);

  /// Resets back to the unconfigured default behavior (first 5 enabled sources).
  Future<void> resetToDefault() async =>
      _save(const <String>{}, configured: false);

  /// Alias kept for backward compatibility (resets to default).
  Future<void> clear() async => resetToDefault();
}

final globalSearchPresetProvider =
    NotifierProvider<GlobalSearchPresetNotifier, Set<String>>(
      GlobalSearchPresetNotifier.new,
    );

/// Detailed M4-C preset scope resolver.
///
/// Guarantees:
/// - `isLoading` or `loadFailed` -> 0 targets (never expands to default 5);
/// - Never configured (`!presetConfigured && savedPresetIds.isEmpty`) -> legacy
///   default first 5 enabled sources;
/// - Explicitly cleared (`presetConfigured && savedPresetIds.isEmpty`) -> 0
///   targets with explicit explanation and restore-default hint;
/// - Configured & partially valid -> ONLY valid enabled targets (never expands);
/// - Configured & all invalid -> 0 targets with re-select / restore hint.
GlobalSearchPresetResolution resolveGlobalSearchTargetsDetailed(
  List<BookSource> enabledSources,
  Set<String> savedPresetIds, {
  required bool presetConfigured,
  bool isLoading = false,
  bool loadFailed = false,
}) {
  if (isLoading) {
    return const GlobalSearchPresetResolution(
      status: GlobalSearchPresetStatus.loading,
      targets: <BookSource>[],
      message: '正在载入搜索预设，请稍候再试',
    );
  }
  if (loadFailed) {
    return const GlobalSearchPresetResolution(
      status: GlobalSearchPresetStatus.loadFailed,
      targets: <BookSource>[],
      message: '搜索预设读取失败，已阻止默认全库搜索，请重新选择预设或恢复默认',
    );
  }

  if (!presetConfigured && savedPresetIds.isEmpty) {
    final defaults = enabledSources.take(5).toList(growable: false);
    return GlobalSearchPresetResolution(
      status: GlobalSearchPresetStatus.unconfiguredDefault,
      targets: defaults,
      message: defaults.isEmpty ? '请先在书源管理中开启至少一个书源' : '',
    );
  }

  if (presetConfigured && savedPresetIds.isEmpty) {
    return const GlobalSearchPresetResolution(
      status: GlobalSearchPresetStatus.explicitlyCleared,
      targets: <BookSource>[],
      message: '已清空全局搜索预设，本次不会发起请求；请重新勾选预设书源或点击「恢复默认」',
    );
  }

  final enabledById = {for (final s in enabledSources) s.id: s};
  final matched = <BookSource>[];
  final invalidIds = <String>[];
  for (final s in enabledSources) {
    if (savedPresetIds.contains(s.id)) matched.add(s);
  }
  for (final id in savedPresetIds) {
    if (!enabledById.containsKey(id)) invalidIds.add(id);
  }

  if (matched.isEmpty) {
    return GlobalSearchPresetResolution(
      status: GlobalSearchPresetStatus.allInvalid,
      targets: const <BookSource>[],
      invalidIds: List<String>.unmodifiable(invalidIds),
      message:
          '已配置的 ${invalidIds.length} 个预设书源已全部失效（可能被删除或停用），本次未发起请求；请重新选择预设书源或点击「恢复默认」',
    );
  }

  if (invalidIds.isNotEmpty) {
    return GlobalSearchPresetResolution(
      status: GlobalSearchPresetStatus.configuredPartial,
      targets: List<BookSource>.unmodifiable(matched),
      invalidIds: List<String>.unmodifiable(invalidIds),
      message: '预设中有 ${invalidIds.length} 个书源已失效，仅搜索其余 ${matched.length} 个有效书源',
    );
  }

  return GlobalSearchPresetResolution(
    status: GlobalSearchPresetStatus.configuredValid,
    targets: List<BookSource>.unmodifiable(matched),
  );
}

/// Legacy convenience helper for callers that only have `(enabledSources, savedPresetIds)`.
List<BookSource> resolveGlobalSearchTargets(
  List<BookSource> enabledSources,
  Set<String> savedPresetIds, {
  bool presetConfigured = false,
}) {
  return resolveGlobalSearchTargetsDetailed(
    enabledSources,
    savedPresetIds,
    presetConfigured: presetConfigured,
  ).targets;
}

/// Per-source result group returned during concurrent Global Search.
@immutable
class SourceSearchSectionState {
  const SourceSearchSectionState({
    required this.source,
    this.results = const [],
    this.isLoading = true,
    this.cancelled = false,
    this.error,
  });

  final BookSource source;
  final List<RemoteBookEntry> results;
  final bool isLoading;
  final bool cancelled;
  final String? error;

  SourceSearchSectionState copyWith({
    List<RemoteBookEntry>? results,
    bool? isLoading,
    bool? cancelled,
    String? error,
    bool clearError = false,
  }) {
    return SourceSearchSectionState(
      source: source,
      results: results ?? this.results,
      isLoading: isLoading ?? this.isLoading,
      cancelled: cancelled ?? this.cancelled,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

@immutable
class DiscoverState {
  const DiscoverState({
    this.selectedSourceId,
    this.globalSearchMode = true,
    this.query = '',
    this.results = const [],
    this.globalSections = const [],
    this.isLoading = false,
    this.wasCancelled = false,
    this.error,
    this.downloadingIds = const {},
  });

  final String? selectedSourceId;
  final bool globalSearchMode;
  final String query;
  final List<RemoteBookEntry> results;
  final List<SourceSearchSectionState> globalSections;
  final bool isLoading;
  final bool wasCancelled;
  final String? error;
  final Set<String> downloadingIds;

  int get globalCompletedCount =>
      globalSections.where((s) => !s.isLoading && !s.cancelled).length;

  int get globalTotalHits =>
      globalSections.fold<int>(0, (acc, s) => acc + s.results.length);

  DiscoverState copyWith({
    String? selectedSourceId,
    bool clearSelectedSource = false,
    bool? globalSearchMode,
    String? query,
    List<RemoteBookEntry>? results,
    List<SourceSearchSectionState>? globalSections,
    bool? isLoading,
    bool? wasCancelled,
    String? error,
    bool clearError = false,
    Set<String>? downloadingIds,
  }) {
    return DiscoverState(
      selectedSourceId: clearSelectedSource
          ? null
          : (selectedSourceId ?? this.selectedSourceId),
      globalSearchMode: globalSearchMode ?? this.globalSearchMode,
      query: query ?? this.query,
      results: results ?? this.results,
      globalSections: globalSections ?? this.globalSections,
      isLoading: isLoading ?? this.isLoading,
      wasCancelled: wasCancelled ?? this.wasCancelled,
      error: clearError ? null : (error ?? this.error),
      downloadingIds: downloadingIds ?? this.downloadingIds,
    );
  }
}

class DiscoverNotifier extends Notifier<DiscoverState> {
  int _searchGeneration = 0;
  RequestToken? _activeSearchToken;

  @override
  DiscoverState build() {
    ref.onDispose(() {
      _cancelActiveToken(reason: 'provider_disposed');
    });
    return const DiscoverState();
  }

  void _cancelActiveToken({String reason = 'superseded'}) {
    final token = _activeSearchToken;
    _activeSearchToken = null;
    if (token == null) return;
    token.cancel(reason: reason);
    final group = token.groupId;
    if (group != null && group.isNotEmpty) {
      ref.read(mangaSourceEngineProvider).cancelGroup(group);
    }
  }

  /// Cancels any active search (global or single-source) cleanly without
  /// surfacing a network error and without affecting ongoing book downloads.
  void cancelActiveSearch({String reason = 'user_cancelled'}) {
    _searchGeneration++;
    _cancelActiveToken(reason: reason);
    if (!state.isLoading &&
        !state.globalSections.any((section) => section.isLoading)) {
      return;
    }
    final settledSections = state.globalSections
        .map(
          (section) => section.isLoading
              ? section.copyWith(
                  isLoading: false,
                  cancelled: true,
                  clearError: true,
                )
              : section,
        )
        .toList();
    state = state.copyWith(
      globalSections: settledSections,
      isLoading: false,
      wasCancelled: true,
      clearError: true,
    );
  }

  void setGlobalSearchMode(bool enabled) {
    if (state.globalSearchMode == enabled) return;
    _searchGeneration++;
    _cancelActiveToken(reason: 'mode_switched');
    state = state.copyWith(
      globalSearchMode: enabled,
      isLoading: false,
      wasCancelled: false,
      clearError: true,
    );
  }

  void selectSource(String sourceId) {
    _searchGeneration++;
    _cancelActiveToken(reason: 'source_switched');
    state = state.copyWith(
      selectedSourceId: sourceId,
      globalSearchMode: false,
      query: '',
      results: const [],
      isLoading: false,
      wasCancelled: false,
      clearError: true,
    );
  }

  /// Concurrent multi-source streaming search across the user's preset sources.
  /// Runs up to [maxConcurrency] sources in parallel and streams each source's
  /// results to the UI the instant it finishes so slow sources never block hits.
  Future<void> searchGlobal({
    required String query,
    int maxConcurrency = 5,
  }) async {
    final trimmed = query.trim();
    final gen = ++_searchGeneration;
    _cancelActiveToken(reason: 'new_search');

    if (trimmed.isEmpty) {
      state = state.copyWith(
        query: '',
        globalSections: const [],
        isLoading: false,
        clearError: true,
      );
      return;
    }

    final enabledSources = ref
        .read(bookSourcesProvider)
        .where((s) => s.enabled)
        .toList();
    final presetIds = ref.read(globalSearchPresetProvider);
    final presetNotifier = ref.read(globalSearchPresetProvider.notifier);
    final resolution = resolveGlobalSearchTargetsDetailed(
      enabledSources,
      presetIds,
      presetConfigured: presetNotifier.configured,
      isLoading: presetNotifier.isLoading,
      loadFailed: presetNotifier.loadFailed,
    );
    final targets = resolution.targets;

    if (!resolution.canSearch) {
      state = state.copyWith(
        query: trimmed,
        globalSections: const [],
        isLoading: false,
        error: resolution.message.isNotEmpty
            ? resolution.message
            : '请先在书源管理中开启至少一个书源',
      );
      return;
    }

    final initialSections = [
      for (final s in targets)
        SourceSearchSectionState(source: s, isLoading: true),
    ];

    state = state.copyWith(
      globalSearchMode: true,
      query: trimmed,
      globalSections: initialSections,
      isLoading: true,
      wasCancelled: false,
      clearError: true,
    );

    final groupToken = RequestToken(
      taskId: 'gsearch_${gen}_${DateTime.now().microsecondsSinceEpoch}',
      groupId: 'gsearch_$gen',
    );
    _activeSearchToken = groupToken;

    final svc = ref.read(bookSourceServiceProvider);
    var nextIndex = 0;

    Future<void> runWorker() async {
      while (true) {
        if (gen != _searchGeneration || groupToken.isCancelled) return;
        final currentIdx = nextIndex++;
        if (currentIdx >= targets.length) return;
        final source = targets[currentIdx];

        final childToken = groupToken.createChild(
          suffix: source.id,
          maxTimeout: const Duration(seconds: 16),
        );
        final startEpoch = svc.cookieStore.sessionEpoch(source.id);
        final startAccountKey = SourceAuthPolicy.accountFingerprint(source);

        bool sourceStillCurrent() {
          final live = ref.read(bookSourcesByIdProvider)[source.id];
          if (live == null || !live.enabled) return false;
          if (svc.cookieStore.sessionEpoch(source.id) != startEpoch) {
            return false;
          }
          return SourceAuthPolicy.accountFingerprint(live) == startAccountKey;
        }

        List<RemoteBookEntry> hits = const [];
        String? err;
        try {
          hits = await svc
              .searchOrBrowse(
                source,
                query: trimmed,
                token: childToken,
                priority: RequestPriority.background,
              )
              .timeout(
                const Duration(seconds: 16),
                onTimeout: () {
                  childToken.cancel(reason: 'timeout');
                  throw TimeoutException('请求超时（16秒）');
                },
              );
        } on RequestCancelledException {
          if (gen != _searchGeneration || groupToken.isCancelled) return;
          // Source-scoped invalidation (session cleared / disabled / deleted):
          // stop this slot cleanly without keeping the global spinner spinning
          // or polluting UI with stale results.
          final updated = List<SourceSearchSectionState>.from(
            state.globalSections,
          );
          final slot = updated.indexWhere((s) => s.source.id == source.id);
          if (slot >= 0) {
            updated[slot] = updated[slot].copyWith(
              results: const [],
              isLoading: false,
              error: '书源会话已失效或已变更',
            );
          }
          state = state.copyWith(
            globalSections: updated,
            isLoading: updated.any((s) => s.isLoading),
          );
          continue;
        } on TimeoutException catch (e) {
          if (groupToken.isCancelled) return;
          err = e.message ?? '请求超时';
        } catch (e) {
          if (groupToken.isCancelled) return;
          err = e.toString().replaceFirst('Exception: ', '');
        }

        if (gen != _searchGeneration || groupToken.isCancelled) return;
        if (!sourceStillCurrent()) {
          final updated = List<SourceSearchSectionState>.from(
            state.globalSections,
          );
          final slot = updated.indexWhere((s) => s.source.id == source.id);
          if (slot >= 0) {
            updated[slot] = updated[slot].copyWith(
              results: const [],
              isLoading: false,
              error: '书源会话已失效或已变更',
            );
          }
          state = state.copyWith(
            globalSections: updated,
            isLoading: updated.any((s) => s.isLoading),
          );
          continue;
        }

        final updated = List<SourceSearchSectionState>.from(
          state.globalSections,
        );
        final slot = updated.indexWhere((s) => s.source.id == source.id);
        if (slot >= 0) {
          updated[slot] = updated[slot].copyWith(
            results: hits
                .map((e) => e.forEpoch(startEpoch))
                .toList(growable: false),
            isLoading: false,
            error: err,
            clearError: err == null,
          );
        }

        final stillLoading = updated.any((s) => s.isLoading);
        state = state.copyWith(
          globalSections: updated,
          isLoading: stillLoading,
        );
      }
    }

    final workerCount = targets.length < maxConcurrency
        ? targets.length
        : maxConcurrency;
    try {
      await Future.wait(List.generate(workerCount, (_) => runWorker()));
    } finally {
      if (identical(_activeSearchToken, groupToken)) {
        _activeSearchToken = null;
      }
    }
  }

  Future<void> search({required String query}) async {
    if (state.globalSearchMode) {
      await searchGlobal(query: query);
      return;
    }

    final trimmed = query.trim();
    final gen = ++_searchGeneration;
    _cancelActiveToken(reason: 'new_search');
    if (trimmed.isEmpty) {
      state = state.copyWith(
        query: '',
        results: const [],
        isLoading: false,
        clearError: true,
      );
      return;
    }
    final sources = ref.read(bookSourcesProvider);
    final enabledSources = sources.where((s) => s.enabled).toList();
    if (enabledSources.isEmpty) {
      state = state.copyWith(
        clearSelectedSource: true,
        query: trimmed,
        results: const [],
        isLoading: false,
        clearError: true,
      );
      return;
    }

    final target = enabledSources.firstWhere(
      (s) => s.id == state.selectedSourceId,
      orElse: () => enabledSources.first,
    );

    state = state.copyWith(
      selectedSourceId: target.id,
      query: trimmed,
      isLoading: true,
      wasCancelled: false,
      clearError: true,
    );

    final token = RequestToken(timeout: const Duration(seconds: 20));
    _activeSearchToken = token;
    final svc = ref.read(bookSourceServiceProvider);
    final startEpoch = svc.cookieStore.sessionEpoch(target.id);
    final startAccountKey = SourceAuthPolicy.accountFingerprint(target);

    try {
      final list = await svc.searchOrBrowse(
        target,
        query: trimmed,
        token: token,
        priority: RequestPriority.interactive,
      );
      if (gen != _searchGeneration || token.isCancelled) return;
      final live = ref.read(bookSourcesByIdProvider)[target.id];
      if (live == null ||
          !live.enabled ||
          svc.cookieStore.sessionEpoch(target.id) != startEpoch ||
          SourceAuthPolicy.accountFingerprint(live) != startAccountKey) {
        state = state.copyWith(results: const [], isLoading: false);
        return;
      }
      state = state.copyWith(
        results: list
            .map((e) => e.forEpoch(startEpoch))
            .toList(growable: false),
        isLoading: false,
      );
    } on RequestCancelledException {
      if (gen == _searchGeneration && !token.isCancelled) {
        state = state.copyWith(results: const [], isLoading: false);
      }
      return;
    } catch (e) {
      if (gen != _searchGeneration || token.isCancelled) return;
      state = state.copyWith(
        results: const [],
        isLoading: false,
        error: '加载书源失败：$e',
      );
    } finally {
      if (identical(_activeSearchToken, token)) {
        _activeSearchToken = null;
      }
    }
  }

  Future<bool> downloadAndImport(
    RemoteBookEntry entry, {
    bool favorite = false,
    List<String> collections = const [],
    RequestToken? token,
    Duration coverTimeout = const Duration(seconds: 12),
  }) async {
    if (state.downloadingIds.contains(entry.id)) return false;

    // Independent download token (or child of caller token) so cancelling
    // search/switching tabs never interrupts an in-flight download, while
    // explicit cancel / timeout / offline / source lifecycle mutations abort
    // deterministically before writing anything to the vault (N4, F · P2-02).
    token?.throwIfCancelled();
    token?.throwIfTimedOut();
    final downloadToken = token != null
        ? token.createChild(maxTimeout: const Duration(seconds: 45))
        : RequestToken(timeout: const Duration(seconds: 45));

    final svc = ref.read(bookSourceServiceProvider);
    final source = ref.read(bookSourcesByIdProvider)[entry.sourceId];
    if (source == null || !source.enabled) {
      throw RequestCancelledException(
        taskId: downloadToken.taskId,
        reason: '书源已删除或停用，请重新搜索',
      );
    }
    final startEpoch =
        entry.sourceEpoch ?? svc.cookieStore.sessionEpoch(source.id);
    final startAccountKey = SourceAuthPolicy.accountFingerprint(source);

    void checkBeforeWrite() {
      downloadToken.throwIfCancelled();
      downloadToken.throwIfTimedOut();
      final live = ref.read(bookSourcesByIdProvider)[source.id];
      if (live == null ||
          !live.enabled ||
          svc.cookieStore.sessionEpoch(source.id) != startEpoch ||
          SourceAuthPolicy.accountFingerprint(live) != startAccountKey) {
        throw RequestCancelledException(
          taskId: downloadToken.taskId,
          reason: '书源会话、状态或账号已变更，请重新搜索',
        );
      }
      if (ref.read(offlineDownloadProvider).blocksNetwork) {
        throw OfflineModeBlockedException();
      }
    }

    Future<void> assertCommitAllowed() async {
      downloadToken.throwIfCancelled();
      downloadToken.throwIfTimedOut();
      if (!await ref
          .read(offlineDownloadProvider.notifier)
          .ensureNetworkAllowed()) {
        throw OfflineModeBlockedException();
      }
      checkBeforeWrite();
    }

    state = state.copyWith(downloadingIds: {...state.downloadingIds, entry.id});
    final detachLifecycle = svc.attachSourceLifecycleToken(
      source.id,
      downloadToken,
    );
    try {
      await assertCommitAllowed();

      if (entry.isOnlineManga) {
        final resolvedCoverHeaders =
            entry.coverUrl != null && entry.coverUrl!.trim().isNotEmpty
            ? ImageRequestHeaders.resolve(
                imageUrl: entry.coverUrl!,
                source: source,
                globalDefaultUserAgent: ref
                    .read(settingsProvider)
                    .defaultUserAgent,
                cookieStore: ref.read(sourceCookieStoreProvider),
              ).headers
            : source.buildRequestHeaders(
                globalDefault: ref.read(settingsProvider).defaultUserAgent,
              );
        await assertCommitAllowed();
        final book = await ref
            .read(libraryProvider.notifier)
            .addOnlineManga(
              title: entry.title,
              author: entry.author,
              bookUrl: entry.downloadUrl,
              sourceId: source.id,
              sourceName: source.name,
              coverUrl: entry.coverUrl,
              headers: resolvedCoverHeaders,
              favorite: favorite,
              collections: collections,
            );
        return book != null;
      }

      final bytes = await svc.downloadBytes(
        entry.downloadUrl,
        source: source,
        token: downloadToken,
        expectedExtension: entry.formatExtension,
      );
      await assertCommitAllowed();

      final coverBytes = await svc.downloadOptionalCover(
        entry.coverUrl,
        source: source,
        token: downloadToken,
        timeout: coverTimeout,
      );

      // Final pre-commit boundary check right before writing to the vault:
      // ensures late cancel, timeout, offline switch, clearSession, disable,
      // delete, or account switch during cover fetch or post-fetch NEVER
      // writes any book or file into the library (F · P2-02).
      await assertCommitAllowed();

      final safeName =
          '${entry.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')}.${entry.formatExtension}';
      final imported = await ref
          .read(libraryProvider.notifier)
          .importDownloadedBytes(
            beforeWrite: checkBeforeWrite,
            bytes: bytes,
            filename: safeName,
            title: entry.title,
            author: entry.author,
            coverBytes: coverBytes,
            favorite: favorite,
            collections: collections,
          );
      return imported != null;
    } finally {
      detachLifecycle();
      final next = Set<String>.from(state.downloadingIds)..remove(entry.id);
      state = state.copyWith(downloadingIds: next);
    }
  }
}

final discoverProvider = NotifierProvider<DiscoverNotifier, DiscoverState>(
  DiscoverNotifier.new,
);
