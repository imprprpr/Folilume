import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/book_source.dart';
import '../../core/storage/safe_index.dart';
import '../../core/sources/book_source_service.dart';
import '../../core/sources/manga_source_engine.dart';
import '../library/library_providers.dart';

final bookSourceServiceProvider = Provider<BookSourceService>(
  (ref) => BookSourceService(),
);

final mangaSourceEngineProvider = Provider<MangaSourceEngine>(
  (ref) => const MangaSourceEngine(),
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
    state = loaded;
  }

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
  }) => _commit<int>(-1, () async {
    if (incoming.isEmpty) return 0;
    final existingKeys = state
        .map((s) => '${s.name.toLowerCase()}|${s.baseUrl.toLowerCase()}')
        .toSet();
    final overrideGroup = targetParentGroup?.trim();
    final toAdd = <BookSource>[];
    final groupsToEnsure = <String>{};

    for (final raw in incoming) {
      final s = (overrideGroup != null && overrideGroup.isNotEmpty)
          ? raw.copyWith(parentGroup: overrideGroup)
          : raw;
      final key = '${s.name.toLowerCase()}|${s.baseUrl.toLowerCase()}';
      if (existingKeys.add(key)) {
        toAdd.add(s);
        groupsToEnsure.add(s.effectiveParentGroup);
      }
    }
    if (toAdd.isEmpty) return 0;
    await ref.read(parentGroupsProvider.notifier).ensureGroups(groupsToEnsure);
    await _save([...toAdd, ...state]);
    return toAdd.length;
  });

  Future<void> updateSource(BookSource updated) => _commit<void>(
    null,
    () async {
      await ref
          .read(parentGroupsProvider.notifier)
          .ensureGroup(updated.effectiveParentGroup);
      final next = state.map((s) => s.id == updated.id ? updated : s).toList();
      await _save(next);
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
    state = loaded.toSet();
  }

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
    this.error,
  });

  final BookSource source;
  final List<RemoteBookEntry> results;
  final bool isLoading;
  final String? error;

  SourceSearchSectionState copyWith({
    List<RemoteBookEntry>? results,
    bool? isLoading,
    String? error,
    bool clearError = false,
  }) {
    return SourceSearchSectionState(
      source: source,
      results: results ?? this.results,
      isLoading: isLoading ?? this.isLoading,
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
    this.error,
    this.downloadingIds = const {},
  });

  final String? selectedSourceId;
  final bool globalSearchMode;
  final String query;
  final List<RemoteBookEntry> results;
  final List<SourceSearchSectionState> globalSections;
  final bool isLoading;
  final String? error;
  final Set<String> downloadingIds;

  int get globalCompletedCount =>
      globalSections.where((s) => !s.isLoading).length;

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
      error: clearError ? null : (error ?? this.error),
      downloadingIds: downloadingIds ?? this.downloadingIds,
    );
  }
}

class DiscoverNotifier extends Notifier<DiscoverState> {
  int _searchGeneration = 0;

  @override
  DiscoverState build() => const DiscoverState();

  void setGlobalSearchMode(bool enabled) {
    if (state.globalSearchMode == enabled) return;
    _searchGeneration++;
    state = state.copyWith(
      globalSearchMode: enabled,
      isLoading: false,
      clearError: true,
    );
  }

  void selectSource(String sourceId) {
    _searchGeneration++;
    state = state.copyWith(
      selectedSourceId: sourceId,
      globalSearchMode: false,
      query: '',
      results: const [],
      isLoading: false,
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
      clearError: true,
    );

    final svc = ref.read(bookSourceServiceProvider);
    var nextIndex = 0;

    Future<void> runWorker() async {
      while (true) {
        if (gen != _searchGeneration) return;
        final currentIdx = nextIndex++;
        if (currentIdx >= targets.length) return;
        final source = targets[currentIdx];

        List<RemoteBookEntry> hits = const [];
        String? err;
        try {
          hits = await svc
              .searchOrBrowse(source, query: trimmed)
              .timeout(const Duration(seconds: 16));
        } catch (e) {
          err = e.toString().replaceFirst('Exception: ', '');
        }

        if (gen != _searchGeneration) return;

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
    await Future.wait(List.generate(workerCount, (_) => runWorker()));
  }

  Future<void> search({required String query}) async {
    if (state.globalSearchMode) {
      await searchGlobal(query: query);
      return;
    }

    final trimmed = query.trim();
    final gen = ++_searchGeneration;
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
      clearError: true,
    );

    try {
      final list = await ref
          .read(bookSourceServiceProvider)
          .searchOrBrowse(target, query: trimmed);
      if (gen != _searchGeneration) return;
      state = state.copyWith(results: list, isLoading: false);
    } catch (e) {
      if (gen != _searchGeneration) return;
      state = state.copyWith(
        results: const [],
        isLoading: false,
        error: '加载书源失败：$e',
      );
    }
  }

  Future<bool> downloadAndImport(
    RemoteBookEntry entry, {
    bool favorite = false,
    List<String> collections = const [],
  }) async {
    if (state.downloadingIds.contains(entry.id)) return false;

    state = state.copyWith(downloadingIds: {...state.downloadingIds, entry.id});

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
        final book = await ref
            .read(libraryProvider.notifier)
            .addOnlineManga(
              title: entry.title,
              author: entry.author,
              bookUrl: entry.downloadUrl,
              sourceId: source.id,
              sourceName: source.name,
              coverUrl: entry.coverUrl,
              headers: source.requestHeaders,
              favorite: favorite,
              collections: collections,
            );
        return book != null;
      }
      final bytes = await svc.downloadBytes(entry.downloadUrl, source: source);
      final coverBytes = await svc.downloadOptionalCover(
        entry.coverUrl,
        source: source,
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
