import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/book_source.dart';
import '../../core/storage/safe_index.dart';
import '../../core/sources/book_source_service.dart';
import '../../core/sources/image_request_headers.dart';
import '../../core/sources/manga_source_engine.dart';
import '../../core/sources/request_scheduler.dart';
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
  ),
);

final bookSourceServiceProvider = Provider<BookSourceService>(
  (ref) => BookSourceService(
    globalUserAgentProvider: () => ref.read(settingsProvider).defaultUserAgent,
    mangaEngine: ref.read(mangaSourceEngineProvider),
    cookieStore: ref.read(sourceCookieStoreProvider),
    scheduler: ref.read(sourceRequestSchedulerProvider),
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
    return true;
  });

  Future<int> importSources(
    List<BookSource> incoming, {
    String? targetParentGroup,
    Map<int, SourceImportAction> decisionOverrides = const {},
    Map<int, String> conflictTargetIds = const {},
  }) => _commit<int>(-1, () async {
    if (incoming.isEmpty) return 0;
    final store = ref.read(libraryStoreProvider);
    final identityStore = SourceIdentityStore(store);
    final aliasMap = store.usesSeparatedProgress
        ? await identityStore.load()
        : const SourceIdentityMap();
    final plan = SourceImportPlanner.plan(
      existing: state,
      incoming: incoming,
      aliasMap: aliasMap,
    );
    final applied = SourceImportPlanner.applyDecisions(
      existing: state,
      plan: plan,
      overrides: decisionOverrides,
      conflictTargetIds: conflictTargetIds,
      targetParentGroup: targetParentGroup,
      aliasMap: aliasMap,
    );
    final changedCount =
        applied.addedCount + applied.updatedCount + applied.savedAsNewCount;
    if (changedCount == 0) return 0;

    final groupsToEnsure = applied.sources
        .map((s) => s.effectiveParentGroup)
        .toSet();
    await ref.read(parentGroupsProvider.notifier).ensureGroups(groupsToEnsure);
    if (store.usesSeparatedProgress &&
        applied.aliasMap.aliases.length != aliasMap.aliases.length) {
      await identityStore.save(applied.aliasMap);
    }
    await _save(applied.sources);
    for (final sid in applied.sessionInvalidatedSourceIds) {
      ref.read(sourceCookieStoreProvider).clearSession(sid);
      ref.read(sourceSessionRevisionsProvider.notifier).bump(sid);
    }
    return changedCount;
  });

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

  Future<void> updateSource(BookSource updated) => _commit<void>(
    null,
    () async {
      final previous = state.cast<BookSource?>().firstWhere(
        (s) => s?.id == updated.id,
        orElse: () => null,
      );
      await ref
          .read(parentGroupsProvider.notifier)
          .ensureGroup(updated.effectiveParentGroup);
      final next = state.map((s) => s.id == updated.id ? updated : s).toList();
      await _save(next);
      if (previous == null ||
          previous.userAgent != updated.userAgent ||
          previous.cookieHeader != updated.cookieHeader ||
          previous.authUsername != updated.authUsername ||
          previous.authPassword != updated.authPassword ||
          previous.baseUrl != updated.baseUrl) {
        ref.read(sourceSessionRevisionsProvider.notifier).bump(updated.id);
      }
    },
  );

  Future<void> toggleEnabled(String id, bool enabled) =>
      _commit<void>(null, () async {
        final next = state
            .map((s) => s.id == id ? s.copyWith(enabled: enabled) : s)
            .toList();
        await _save(next);
      });

  Future<void> removeSource(String id) => _commit<void>(null, () async {
    final next = state.where((s) => s.id != id).toList();
    await _save(next);
  });

  /// Batch-delete multiple sources at once.
  Future<int> removeSources(Set<String> ids) => _commit<int>(-1, () async {
    if (ids.isEmpty) return 0;
    final before = state.length;
    final next = state.where((s) => !ids.contains(s.id)).toList();
    await _save(next);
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
    final before = state.length;
    final next = state
        .where((s) => s.effectiveParentGroup != groupName)
        .toList();
    await _save(next);
    await ref.read(parentGroupsProvider.notifier).removeGroup(groupName);
    return before - next.length;
  });
}

final bookSourcesProvider =
    NotifierProvider<BookSourcesNotifier, List<BookSource>>(
      BookSourcesNotifier.new,
    );

/// Persisted set of preset source IDs selected by the user for Global
/// Concurrent Search (全局并发搜索预设书源).
class GlobalSearchPresetNotifier extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    _hydrate();
    return const <String>{};
  }

  Future<void> _hydrate() async {
    final loaded = await ref
        .read(libraryStoreProvider)
        .loadGlobalSearchSourceIds();
    if (!ref.mounted) return;
    state = loaded.toSet();
  }

  Future<void> reload() => _hydrate();

  Future<void> _save(Set<String> next) async {
    state = next;
    await ref
        .read(libraryStoreProvider)
        .saveGlobalSearchSourceIds(next.toList());
  }

  Future<void> toggleSource(String sourceId) async {
    final next = Set<String>.from(state);
    if (!next.add(sourceId)) {
      next.remove(sourceId);
    }
    await _save(next);
  }

  Future<void> setSources(Iterable<String> ids) async {
    await _save(ids.toSet());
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
    await _save(next);
  }

  Future<void> clear() async => _save(const <String>{});
}

final globalSearchPresetProvider =
    NotifierProvider<GlobalSearchPresetNotifier, Set<String>>(
      GlobalSearchPresetNotifier.new,
    );

/// Resolves the active list of sources to query in Global Search mode.
/// If the user has not saved a preset (or all saved IDs were disabled/removed),
/// gracefully defaults to the first 5 enabled sources so global search works immediately.
List<BookSource> resolveGlobalSearchTargets(
  List<BookSource> enabledSources,
  Set<String> savedPresetIds,
) {
  if (enabledSources.isEmpty) return const [];
  final matched = enabledSources
      .where((s) => savedPresetIds.contains(s.id))
      .toList();
  if (matched.isNotEmpty) return matched;
  return enabledSources.take(5).toList();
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
    final targets = resolveGlobalSearchTargets(enabledSources, presetIds);

    if (targets.isEmpty) {
      state = state.copyWith(
        query: trimmed,
        globalSections: const [],
        isLoading: false,
        error: '请先在书源管理中开启至少一个书源',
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
          return;
        } on TimeoutException catch (e) {
          if (groupToken.isCancelled) return;
          err = e.message ?? '请求超时';
        } catch (e) {
          if (groupToken.isCancelled) return;
          err = e.toString().replaceFirst('Exception: ', '');
        }

        if (gen != _searchGeneration || groupToken.isCancelled) return;

        final updated = List<SourceSearchSectionState>.from(
          state.globalSections,
        );
        final slot = updated.indexWhere((s) => s.source.id == source.id);
        if (slot >= 0) {
          updated[slot] = updated[slot].copyWith(
            results: hits,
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

    try {
      final list = await ref
          .read(bookSourceServiceProvider)
          .searchOrBrowse(
            target,
            query: trimmed,
            token: token,
            priority: RequestPriority.interactive,
          );
      if (gen != _searchGeneration || token.isCancelled) return;
      state = state.copyWith(results: list, isLoading: false);
    } on RequestCancelledException {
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
  }) async {
    if (state.downloadingIds.contains(entry.id)) return false;

    state = state.copyWith(downloadingIds: {...state.downloadingIds, entry.id});
    // Independent download token so cancelling search/switching sources never
    // interrupts an in-flight book download (N4).
    final downloadToken = RequestToken(timeout: const Duration(seconds: 45));

    try {
      final svc = ref.read(bookSourceServiceProvider);
      final source = ref
          .read(bookSourcesProvider)
          .cast<BookSource?>()
          .firstWhere((s) => s?.id == entry.sourceId, orElse: () => null);
      if (entry.isOnlineManga) {
        if (source == null) {
          throw Exception('找不到对应书源，无法保存在线漫画');
        }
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
      );
      final coverBytes = await svc.downloadOptionalCover(
        entry.coverUrl,
        source: source,
        token: downloadToken.createChild(
          maxTimeout: const Duration(seconds: 12),
        ),
      );

      final safeName =
          '${entry.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')}.${entry.formatExtension}';
      final imported = await ref
          .read(libraryProvider.notifier)
          .importDownloadedBytes(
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
      final next = Set<String>.from(state.downloadingIds)..remove(entry.id);
      state = state.copyWith(downloadingIds: next);
    }
  }
}

final discoverProvider = NotifierProvider<DiscoverNotifier, DiscoverState>(
  DiscoverNotifier.new,
);
