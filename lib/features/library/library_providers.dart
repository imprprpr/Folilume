import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/book.dart';
import '../../core/sources/source_identity.dart';
import '../../core/storage/library_store.dart';
import '../../core/storage/reading_progress_store.dart';
import '../../core/storage/store_provider.dart';
import '../../core/storage/safe_index.dart';

import '../reader/reading_progress.dart';
export '../../core/storage/store_provider.dart';
export '../settings/settings_provider.dart';

enum BatchImportItemOutcome {
  added,
  duplicate,
  repaired,
  skipped,
  failed,
  cancelled,
}

@immutable
class BatchImportItemResult {
  const BatchImportItemResult({
    required this.path,
    required this.outcome,
    this.bookId,
    this.reason,
  });

  final String path;
  final BatchImportItemOutcome outcome;
  final String? bookId;
  final String? reason;
}

@immutable
class BatchImportReport {
  const BatchImportReport({required this.items});

  final List<BatchImportItemResult> items;

  int get addedCount =>
      items.where((i) => i.outcome == BatchImportItemOutcome.added).length;
  int get duplicateCount =>
      items.where((i) => i.outcome == BatchImportItemOutcome.duplicate).length;
  int get repairedCount =>
      items.where((i) => i.outcome == BatchImportItemOutcome.repaired).length;
  int get skippedCount =>
      items.where((i) => i.outcome == BatchImportItemOutcome.skipped).length;
  int get failedCount =>
      items.where((i) => i.outcome == BatchImportItemOutcome.failed).length;
  int get cancelledCount =>
      items.where((i) => i.outcome == BatchImportItemOutcome.cancelled).length;

  List<String> get failedPaths => items
      .where((i) => i.outcome == BatchImportItemOutcome.failed)
      .map((i) => i.path)
      .toList(growable: false);

  bool get hasFailures => failedCount > 0;
}

/// Memoizes filteredBooks, sortedBooks, favoriteCount, and lastReadBook per
/// [LibraryState] instance so 1,000-book shelves never recompute filters or
/// sorts on repeated reads.
final Expando<List<BookItem>> _filteredCache = Expando<List<BookItem>>();
final Expando<BookItem> _lastReadCache = Expando<BookItem>();
final Expando<int> _favoriteCountCache = Expando<int>();
final Expando<Map<String, List<BookItem>>> _sortedTabCache =
    Expando<Map<String, List<BookItem>>>();

@immutable
class LibraryState {
  const LibraryState({
    this.books = const [],
    this.collections = const ['我的收藏', '稍后再读', '推理与科幻', '漫画精选'],
    this.isLoading = true,
    this.isImporting = false,
    this.searchQuery = '',
    this.formatFilter,
    this.selectedCollection,
    this.favoritesOnly = false,
    this.comicsOnly = false,
    this.statusMessage,
    this.lastSavedAt,
    this.hasUnsavedChanges = false,
    this.lastSaveError,
    this.catalogRevision = 0,
  });

  final List<BookItem> books;
  final List<String> collections;
  final bool isLoading;
  final bool isImporting;
  final String searchQuery;
  final BookFormat? formatFilter;
  final String? selectedCollection;
  final bool favoritesOnly;
  final bool comicsOnly;
  final String? statusMessage;
  final DateTime? lastSavedAt;
  final bool hasUnsavedChanges;
  final String? lastSaveError;
  final int catalogRevision;

  List<BookItem> get filteredBooks {
    final cached = _filteredCache[this];
    if (cached != null) return cached;
    final q = searchQuery.trim().toLowerCase();
    final result = books
        .where((b) {
          if (comicsOnly && !b.format.isComic) return false;
          if (formatFilter != null && b.format != formatFilter) return false;
          if (favoritesOnly && !b.isFavorite) return false;
          if (selectedCollection != null &&
              !b.collections.contains(selectedCollection)) {
            return false;
          }
          if (q.isEmpty) return true;
          return b.title.toLowerCase().contains(q) ||
              b.author.toLowerCase().contains(q) ||
              b.format.badge.toLowerCase().contains(q);
        })
        .toList(growable: false);
    _filteredCache[this] = result;
    return result;
  }

  BookItem? get lastReadBook {
    if (books.isEmpty) return null;
    final cached = _lastReadCache[this];
    if (cached != null) return cached;
    BookItem? best;
    DateTime? bestTime;
    for (final b in books) {
      final t = b.lastOpenedAt;
      if (t != null && (bestTime == null || t.isAfter(bestTime))) {
        best = b;
        bestTime = t;
      }
    }
    final result = best ?? books.first;
    _lastReadCache[this] = result;
    return result;
  }

  int get favoriteCount {
    final cached = _favoriteCountCache[this];
    if (cached != null) return cached;
    var count = 0;
    for (final b in books) {
      if (b.isFavorite) count++;
    }
    _favoriteCountCache[this] = count;
    return count;
  }

  /// Memoized per-tab filtered & sorted list keyed by `(isComicTab, sortMode)`
  /// so bookshelf and comic tabs keep independent sorting without resorting
  /// 1,000 books on unrelated rebuilds.
  List<BookItem> sortedBooksFor({
    required bool isComicTab,
    required BookSortMode sortMode,
  }) {
    final map = _sortedTabCache[this] ??= <String, List<BookItem>>{};
    final key = '${isComicTab ? 1 : 0}:${sortMode.id}';
    final hit = map[key];
    if (hit != null) return hit;

    final List<BookItem> raw;
    if (isComicTab) {
      final q = searchQuery.trim().toLowerCase();
      raw = books
          .where((b) {
            if (!b.format.isComic) return false;
            if (q.isEmpty) return true;
            return b.title.toLowerCase().contains(q) ||
                b.author.toLowerCase().contains(q) ||
                b.format.badge.toLowerCase().contains(q);
          })
          .toList(growable: false);
    } else {
      raw = filteredBooks;
    }
    final sorted = List<BookItem>.unmodifiable(sortMode.sortBooks(raw));
    map[key] = sorted;
    return sorted;
  }

  LibraryState copyWith({
    List<BookItem>? books,
    List<String>? collections,
    bool? isLoading,
    bool? isImporting,
    String? searchQuery,
    BookFormat? formatFilter,
    bool clearFormatFilter = false,
    String? selectedCollection,
    bool clearSelectedCollection = false,
    bool? favoritesOnly,
    bool? comicsOnly,
    String? statusMessage,
    bool clearStatus = false,
    DateTime? lastSavedAt,
    bool? hasUnsavedChanges,
    String? lastSaveError,
    bool clearLastSaveError = false,
    int? catalogRevision,
  }) {
    final result = LibraryState(
      books: books ?? this.books,
      collections: collections ?? this.collections,
      isLoading: isLoading ?? this.isLoading,
      isImporting: isImporting ?? this.isImporting,
      searchQuery: searchQuery ?? this.searchQuery,
      formatFilter: clearFormatFilter
          ? null
          : (formatFilter ?? this.formatFilter),
      selectedCollection: clearSelectedCollection
          ? null
          : (selectedCollection ?? this.selectedCollection),
      favoritesOnly: favoritesOnly ?? this.favoritesOnly,
      comicsOnly: comicsOnly ?? this.comicsOnly,
      statusMessage: clearStatus ? null : (statusMessage ?? this.statusMessage),
      lastSavedAt: lastSavedAt ?? this.lastSavedAt,
      hasUnsavedChanges: hasUnsavedChanges ?? this.hasUnsavedChanges,
      lastSaveError: clearLastSaveError
          ? null
          : (lastSaveError ?? this.lastSaveError),
      catalogRevision: catalogRevision ?? this.catalogRevision,
    );
    if (identical(result.books, this.books) &&
        result.formatFilter == this.formatFilter &&
        result.searchQuery == this.searchQuery &&
        result.favoritesOnly == this.favoritesOnly &&
        result.selectedCollection == this.selectedCollection &&
        result.comicsOnly == this.comicsOnly) {
      _sortedTabCache[result] = _sortedTabCache[this];
      _filteredCache[result] = _filteredCache[this];
      _favoriteCountCache[result] = _favoriteCountCache[this];
      _lastReadCache[result] = _lastReadCache[this];
    }
    return result;
  }
}

class StorageNotice extends Notifier<String?> {
  @override
  String? build() => null;
  void show(String message) {
    state = null;
    state = message;
  }
}

final storageNoticeProvider = NotifierProvider<StorageNotice, String?>(
  StorageNotice.new,
);

class LibraryNotifier extends Notifier<LibraryState> {
  late final ReadingProgress _reading = ReadingProgress(flushProgress);
  final _queue = SerialQueue();
  late Future<bool> ready;
  List<BookItem>? _pendingCatalog;

  Future<T> maintenance<T>(
    Future<T> Function() action, {
    bool rescue = false,
    bool Function(T)? reload,
  }) => _queue.run(() async {
    if (!await ready && !rescue) throw StateError('书库尚未就绪');
    if (_pendingCatalog != null) throw StateError('请先重试保存书目');
    try {
      await _flush();
    } catch (e) {
      if (ref.mounted) {
        state = state.copyWith(
          hasUnsavedChanges: true,
          lastSaveError: '进度保存失败：$e',
        );
      }
      rethrow;
    }
    return ref.read(libraryStoreProvider).exclusive(() async {
      final result = await action();
      if (reload?.call(result) == true && !await _reload()) {
        throw StateError('已写入但重新加载失败，请重启检查');
      }
      return result;
    });
  });
  int _imports = 0;

  @override
  LibraryState build() {
    ref.onDispose(_reading.markSaved);
    ready = _loadInitial();
    return const LibraryState();
  }

  void _notice(String text) {
    if (ref.mounted) ref.read(storageNoticeProvider.notifier).show(text);
  }

  Future<bool> _loadInitial() async {
    final store = ref.read(libraryStoreProvider);
    try {
      final loaded = await store.loadBooks();
      final cols = await store.loadCollections();
      if (!ref.mounted) return false;
      state = state.copyWith(
        books: loaded,
        collections: cols,
        isLoading: false,
      );
      if (store.recoveredBooks || store.recoveredProgress) {
        _notice('已从上一份备份恢复书库，损坏的原件已保留');
      }
      return true;
    } catch (_) {
      if (ref.mounted) {
        state = state.copyWith(isLoading: false, statusMessage: '书库读取失败，已暂停写入');
      }
      _notice('书库读取失败，已暂停写入。请检查存储空间和索引文件后重启。');
      return false;
    }
  }

  /// Reloads books and collections from disk (e.g. after P5 restore or rescan).
  Future<bool> reloadFromStore() => _queue.run(() async {
    if (_reading.pending || _pendingCatalog != null) return false;
    return _reload();
  });
  Future<bool> _reload() async {
    final store = ref.read(libraryStoreProvider);
    store.progressStore.invalidateCache();
    try {
      final loaded = await store.loadBooks();
      final cols = await store.loadCollections();
      ready = Future.value(true);
      _reading.markSaved();
      if (ref.mounted) {
        state = state.copyWith(
          books: loaded,
          collections: cols,
          isLoading: false,
          hasUnsavedChanges: false,
          clearStatus: true,
          clearLastSaveError: true,
          catalogRevision: state.catalogRevision + 1,
        );
      }
      return true;
    } catch (_) {
      ready = Future.value(false);
      if (ref.mounted) {
        state = state.copyWith(statusMessage: '重新加载失败，已暂停写入');
      }
      _notice('重新加载书库失败，请检查存储状态');
      return false;
    }
  }

  Future<T> _commit<T>(
    T failure,
    Future<T> Function() action, {
    bool beforeRetry = false,
  }) => _queue.run(() async {
    if (!await ready) {
      _notice('书库不可用，未保存更改');
      return failure;
    }
    try {
      if (!beforeRetry && _pendingCatalog != null) {
        await _publish(_pendingCatalog!);
      }
      return await action();
    } catch (e) {
      if (ref.mounted) {
        state = state.copyWith(
          hasUnsavedChanges:
              _pendingCatalog != null ||
              _reading.pending ||
              state.hasUnsavedChanges,
          lastSaveError: '书库保存失败：$e',
        );
      }
      _notice('书库保存失败，请检查可用空间后重试');
      return failure;
    }
  });

  Future<void> _publish(List<BookItem> books) async {
    final store = ref.read(libraryStoreProvider);
    // Persist outstanding positions first. A failed catalog write can be
    // retried without repeating destructive file operations.
    if (books.length >= state.books.length) _pendingCatalog = books;
    // Keep reading_progress.json in sync if any books had pending progress
    if (store.usesSeparatedProgress &&
        _reading.pending &&
        _reading.dirtyBookIds.isNotEmpty) {
      final dirtyMap = <String, ReadingProgressRecord>{};
      for (final b in books) {
        if (_reading.dirtyBookIds.contains(b.id)) {
          dirtyMap[b.id] = ReadingProgressRecord.fromBook(b);
        }
      }
      if (dirtyMap.isNotEmpty) {
        await store.saveProgressBatch(dirtyMap);
      }
    }
    await store.saveBooks(books);
    _pendingCatalog = null;
    _reading.markSaved();
    if (ref.mounted) {
      state = state.copyWith(
        books: books,
        lastSavedAt: DateTime.now(),
        hasUnsavedChanges: false,
        clearLastSaveError: true,
        catalogRevision: state.catalogRevision + 1,
      );
    }
  }

  /// High-frequency progress flush: writes ONLY dirty records into
  /// `reading_progress.json` without touching `library_index.json`.
  Future<bool> flushProgress() => _commit(false, () async {
    await _flush();
    return true;
  });
  Future<void> _flush() async {
    if (!_reading.pending || _reading.dirtyBookIds.isEmpty) return;
    final store = ref.read(libraryStoreProvider);
    final dirtyIds = _reading.dirtyBookIds;
    if (!store.usesSeparatedProgress) {
      await _publish(state.books);
      return;
    }
    final dirtyMap = <String, ReadingProgressRecord>{};
    for (final book in state.books) {
      if (dirtyIds.contains(book.id)) {
        dirtyMap[book.id] = ReadingProgressRecord.fromBook(book);
      }
    }
    if (dirtyMap.isEmpty) {
      _reading.markSaved(savedBookIds: dirtyIds);
      return;
    }
    await store.saveProgressBatch(dirtyMap);
    _reading.markSaved(savedBookIds: dirtyMap.keys);
    if (ref.mounted) {
      state = state.copyWith(
        lastSavedAt: DateTime.now(),
        hasUnsavedChanges: _reading.pending,
        clearLastSaveError: true,
      );
    }
  }

  /// Manually retries saving any pending progress or unsaved library changes.
  Future<bool> retrySave() => _commit<bool>(false, () async {
    if (_reading.pending && _reading.dirtyBookIds.isNotEmpty) {
      final dirtyIds = _reading.dirtyBookIds;
      final dirtyMap = <String, ReadingProgressRecord>{};
      for (final book in state.books) {
        if (dirtyIds.contains(book.id)) {
          dirtyMap[book.id] = ReadingProgressRecord.fromBook(book);
        }
      }
      if (dirtyMap.isNotEmpty) {
        await ref.read(libraryStoreProvider).saveProgressBatch(dirtyMap);
      }
      _reading.markSaved(savedBookIds: dirtyIds);
    } else {
      await _publish(state.books);
    }
    if (ref.mounted) {
      state = state.copyWith(
        lastSavedAt: DateTime.now(),
        hasUnsavedChanges: false,
        clearLastSaveError: true,
      );
    }
    return true;
  });

  void setSearchQuery(String query) {
    state = state.copyWith(searchQuery: query);
  }

  void setFormatFilter(BookFormat? format) {
    if (format == null) {
      state = state.copyWith(clearFormatFilter: true);
    } else {
      state = state.copyWith(formatFilter: format, comicsOnly: false);
    }
  }

  void setComicsOnly(bool value) {
    state = state.copyWith(
      comicsOnly: value,
      clearFormatFilter: true,
      clearSelectedCollection: value,
      favoritesOnly: false,
    );
  }

  void setFavoritesOnly(bool value) {
    state = state.copyWith(favoritesOnly: value, clearSelectedCollection: true);
  }

  void setSelectedCollection(String? name) {
    if (name == null) {
      state = state.copyWith(
        clearSelectedCollection: true,
        favoritesOnly: false,
      );
    } else {
      state = state.copyWith(selectedCollection: name, favoritesOnly: false);
    }
  }

  Future<void> createCollection(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty || state.collections.contains(trimmed)) return;
    final next = [...state.collections, trimmed];
    state = state.copyWith(collections: next);
    await ref.read(libraryStoreProvider).saveCollections(next);
  }

  Future<void> toggleFavorite(String bookId) {
    final previous = state.books.where((b) => b.id == bookId).firstOrNull;
    final pending = _pendingCatalog?.where((b) => b.id == bookId).firstOrNull;
    final retry =
        pending != null &&
        previous != null &&
        pending.isFavorite != previous.isFavorite;
    return _commit<void>(null, () async {
      if (retry) return;
      final updated = state.books.map((b) {
        if (b.id != bookId) return b;
        return b.copyWith(isFavorite: !b.isFavorite);
      }).toList();
      await _publish(updated);
    });
  }

  Future<void> setBookCollections(String bookId, List<String> cols) =>
      _commit<void>(null, () async {
        final updated = state.books.map((b) {
          if (b.id != bookId) return b;
          return b.copyWith(
            collections: cols,
            isFavorite: b.isFavorite || cols.isNotEmpty,
          );
        }).toList();
        await _publish(updated);
      });

  /// Merge only after asynchronous parsing, against the latest committed list.
  Future<List<BookItem>> _mergeImports(
    List<BookItem> items, {
    bool favorite = false,
    List<String> collections = const [],
  }) async {
    final current = [...state.books];
    final added = <BookItem>[];
    var changed = false;
    for (final item in items) {
      final index = current.indexWhere((b) => b.id == item.id);
      if (index < 0) {
        current.insert(0, item);
        added.add(item);
        changed = true;
      } else if (favorite || collections.isNotEmpty) {
        final existing = current[index];
        current[index] = existing.copyWith(
          isFavorite: true,
          collections: {...existing.collections, ...collections}.toList(),
        );
        changed = true;
      }
    }
    if (changed) {
      final store = ref.read(libraryStoreProvider);
      if (store.usesSeparatedProgress) {
        await store.unmarkDeletedProgress(added.map((b) => b.id));
      }
      await _publish(current);
    }
    return added;
  }

  Future<BatchImportReport> importPathsDetailed(
    List<String> paths, {
    ImportCancelToken? cancelToken,
  }) async {
    if (paths.isEmpty) return const BatchImportReport(items: []);
    if (!await ready) {
      _notice('书库不可用，未导入文件');
      return BatchImportReport(
        items: paths
            .map(
              (path) => BatchImportItemResult(
                path: path,
                outcome: BatchImportItemOutcome.failed,
                reason: '书库不可用',
              ),
            )
            .toList(),
      );
    }
    _imports++;
    if (ref.mounted) {
      state = state.copyWith(isImporting: true, clearStatus: true);
    }
    final store = ref.read(libraryStoreProvider);
    final prepared = <BookItem>[];
    final itemResults = <BatchImportItemResult>[];
    final existingIds = {for (final b in state.books) b.id};
    final existingMissingBefore = <String>{
      for (final b in state.books)
        if (!b.isOnlineManga &&
            b.filePath.isNotEmpty &&
            !File(b.filePath).existsSync())
          b.id,
    };

    try {
      for (final path in paths) {
        if (cancelToken != null && cancelToken.isCancelled) {
          itemResults.add(
            BatchImportItemResult(
              path: path,
              outcome: BatchImportItemOutcome.cancelled,
              reason: '已取消',
            ),
          );
          continue;
        }
        try {
          final book = cancelToken == null
              ? await store.importFile(path, [...state.books, ...prepared])
              : await store.importFileStreamed(path, [
                  ...state.books,
                  ...prepared,
                ], cancelToken: cancelToken);
          if (book == null) {
            itemResults.add(
              BatchImportItemResult(
                path: path,
                outcome: BatchImportItemOutcome.skipped,
                reason: '文件不存在或格式不受支持',
              ),
            );
          } else if (existingIds.contains(book.id)) {
            final wasRepaired =
                existingMissingBefore.contains(book.id) &&
                File(book.filePath).existsSync();
            itemResults.add(
              BatchImportItemResult(
                path: path,
                outcome: wasRepaired
                    ? BatchImportItemOutcome.repaired
                    : BatchImportItemOutcome.duplicate,
                bookId: book.id,
              ),
            );
          } else if (prepared.any((p) => p.id == book.id)) {
            itemResults.add(
              BatchImportItemResult(
                path: path,
                outcome: BatchImportItemOutcome.duplicate,
                bookId: book.id,
              ),
            );
          } else {
            prepared.add(book);
            itemResults.add(
              BatchImportItemResult(
                path: path,
                outcome: BatchImportItemOutcome.added,
                bookId: book.id,
              ),
            );
          }
        } on ImportCancelledException {
          itemResults.add(
            BatchImportItemResult(
              path: path,
              outcome: BatchImportItemOutcome.cancelled,
              reason: '已取消',
            ),
          );
        } catch (e) {
          itemResults.add(
            BatchImportItemResult(
              path: path,
              outcome: BatchImportItemOutcome.failed,
              reason: e.toString(),
            ),
          );
        }
      }

      if (prepared.isNotEmpty) {
        final saved = await _commit(false, () async {
          await _mergeImports(prepared);
          return true;
        });
        if (!saved) {
          for (var i = 0; i < itemResults.length; i++) {
            final item = itemResults[i];
            if (item.outcome == BatchImportItemOutcome.added) {
              itemResults[i] = BatchImportItemResult(
                path: item.path,
                outcome: BatchImportItemOutcome.failed,
                reason: '书目保存失败，请重试',
              );
            }
          }
        }
      }
      final report = BatchImportReport(items: itemResults);
      if (report.failedCount > 0) {
        _notice('有 ${report.failedCount} 个文件导入失败，请检查文件后重试');
      }
      return report;
    } finally {
      _imports--;
      if (ref.mounted) state = state.copyWith(isImporting: _imports > 0);
    }
  }

  Future<int> importPaths(List<String> paths) async {
    if (paths.isEmpty) return 0;
    if (!await ready) {
      _notice('书库不可用，未导入文件');
      return -1;
    }
    final report = await importPathsDetailed(paths);
    return report.addedCount;
  }

  Future<BookItem?> importDownloadedBytes({
    void Function()? beforeWrite,
    required Uint8List bytes,
    required String filename,
    String? title,
    String? author,
    Uint8List? coverBytes,
    bool favorite = false,
    List<String> collections = const [],
  }) async {
    final store = ref.read(libraryStoreProvider);
    if (!await ready) return null;
    final imported = await store.importBytes(
      beforeWrite: beforeWrite,
      bytes: bytes,
      filename: filename,
      existingBooks: state.books,
      overrideTitle: title,
      overrideAuthor: author,
      overrideCoverBytes: coverBytes,
      favorite: favorite,
      collections: collections,
    );
    if (imported == null) return null;

    return _commit<BookItem?>(null, () async {
      await _mergeImports(
        [imported],
        favorite: favorite,
        collections: collections,
      );
      return state.books.firstWhere((b) => b.id == imported.id);
    });
  }

  /// 将网页漫画书源中的在线漫画加入书架（不下载 CBZ，阅读时按章节懒加载图片）。
  Future<BookItem?> addOnlineManga({
    required String title,
    required String author,
    required String bookUrl,
    required String sourceId,
    required String sourceName,
    String? coverUrl,
    Map<String, String> headers = const {},
    bool favorite = false,
    List<String> collections = const [],
  }) => _commit<BookItem?>(null, () async {
    final store = ref.read(libraryStoreProvider);
    var resolvedSourceId = sourceId;
    SourceIdentityMap aliasMap = const SourceIdentityMap();
    if (store.usesSeparatedProgress) {
      try {
        aliasMap = await SourceIdentityStore(store).load();
        final resolved = aliasMap.resolve(sourceId);
        if (resolved.isNotEmpty) resolvedSourceId = resolved;
      } catch (_) {}
    }

    final incomingWorkKey = SourceIdentity.extractWorkKey(bookUrl);
    final current = List<BookItem>.from(state.books);
    final existing = current.cast<BookItem?>().firstWhere((b) {
      if (b == null || b.format != BookFormat.onlineManga) return false;
      final bookSid = b.sourceId?.trim() ?? '';
      final bookResolvedSid = aliasMap.resolve(bookSid);
      final sameSource =
          bookSid == sourceId ||
          bookSid == resolvedSourceId ||
          bookResolvedSid == resolvedSourceId;
      if (!sameSource) return false;
      if (b.remoteBookUrl == bookUrl) return true;
      if (b.urlAliases.contains(bookUrl)) return true;
      if (incomingWorkKey.isNotEmpty) {
        final existingLiveKey =
            (b.remoteBookUrl != null && b.remoteBookUrl!.trim().isNotEmpty)
            ? SourceIdentity.extractWorkKey(b.remoteBookUrl!)
            : '';
        // B03: Match on work key ONLY when the book's actual URL agrees with
        // ordered business parameters (or when remoteBookUrl is empty). Never
        // let a stale weak/sorted legacy remoteWorkId fold two distinct works!
        if (existingLiveKey.isNotEmpty) {
          if (existingLiveKey == incomingWorkKey) return true;
          for (final alias in b.urlAliases) {
            if (SourceIdentity.extractWorkKey(alias) == incomingWorkKey) {
              return true;
            }
          }
          return false;
        }
        if (b.remoteWorkId != null && b.remoteWorkId == incomingWorkKey) {
          return true;
        }
      }
      return false;
    }, orElse: () => null);

    if (existing != null) {
      final needsUpdate =
          favorite ||
          collections.isNotEmpty ||
          existing.sourceId != resolvedSourceId ||
          (existing.remoteBookUrl != bookUrl && bookUrl.isNotEmpty);
      if (needsUpdate) {
        final index = current.indexWhere((b) => b.id == existing.id);
        final mergedCollections = {
          ...existing.collections,
          ...collections,
        }.toList();
        final mergedAliases = <String>{
          ...existing.urlAliases,
          if (existing.remoteBookUrl != null &&
              existing.remoteBookUrl!.isNotEmpty &&
              existing.remoteBookUrl != bookUrl)
            existing.remoteBookUrl!,
        }.toList(growable: false);
        final updated = existing.copyWith(
          sourceId: resolvedSourceId,
          sourceName: sourceName.isNotEmpty ? sourceName : existing.sourceName,
          remoteBookUrl: bookUrl.isNotEmpty ? bookUrl : existing.remoteBookUrl,
          remoteWorkId: incomingWorkKey.isNotEmpty
              ? incomingWorkKey
              : existing.remoteWorkId,
          urlAliases: mergedAliases,
          isFavorite: existing.isFavorite || favorite,
          collections: mergedCollections,
          remoteCoverUrl: coverUrl ?? existing.remoteCoverUrl,
          remoteHeaders: headers.isEmpty ? null : headers,
        );
        current[index] = updated;
        await _publish(current);
        return updated;
      }
      return existing;
    }

    final digest = sha256
        .convert(utf8.encode('$resolvedSourceId|$bookUrl'))
        .toString();
    final id = 'manga_${digest.substring(0, 16)}';
    const palette = [
      0xFF274060,
      0xFF4A3B8C,
      0xFF1B6B65,
      0xFF8B4A18,
      0xFF2F6F4E,
      0xFF5C4B7D,
      0xFF1F4E79,
      0xFF7A3E48,
    ];
    final colorIndex =
        digest.codeUnits.fold<int>(0, (sum, value) => sum + value) %
        palette.length;

    final book = BookItem(
      id: id,
      fileHash: digest,
      title: title.trim().isEmpty ? '未命名漫画' : title.trim(),
      author: author.trim().isEmpty ? '未知作者' : author.trim(),
      format: BookFormat.onlineManga,
      filePath: '',
      fileSize: 0,
      accentColorValue: palette[colorIndex],
      addedAt: DateTime.now(),
      remoteBookUrl: bookUrl,
      sourceId: resolvedSourceId,
      sourceName: sourceName,
      remoteCoverUrl: coverUrl,
      remoteHeaders: headers,
      remoteWorkId: incomingWorkKey.isNotEmpty ? incomingWorkKey : null,
      isFavorite: favorite || collections.isNotEmpty,
      collections: collections,
    );

    current.insert(0, book);
    if (store.usesSeparatedProgress) {
      await store.unmarkDeletedProgress([book.id]);
    }
    await _publish(current);
    return book;
  });

  Future<void> markBookOpened(String bookId) => _commit<void>(null, () async {
    final store = ref.read(libraryStoreProvider);
    BookItem? target;
    final now = DateTime.now();
    final updated = state.books.map((b) {
      if (b.id != bookId) return b;
      target = b.copyWith(lastOpenedAt: now);
      return target!;
    }).toList();
    if (target != null) {
      if (!store.usesSeparatedProgress) {
        await _publish(updated);
        return;
      }
      final rec = ReadingProgressRecord.fromBook(
        target!,
        updatedAtMicros: now.microsecondsSinceEpoch,
      );
      await store.saveProgressBatch({bookId: rec});
      if (ref.mounted) {
        state = state.copyWith(
          books: updated,
          lastSavedAt: DateTime.now(),
          clearLastSaveError: true,
        );
      }
    }
  });

  /// Persists verified old->current chapter key mappings back onto [BookItem]
  /// so future bookmark/continue-reading opens and v2 backups retain them (H11).
  Future<void> mergeLegacyChapterKeys(
    String bookId,
    Map<String, String> updates,
  ) => _commit<void>(null, () async {
    if (updates.isEmpty) return;
    final idx = state.books.indexWhere((b) => b.id == bookId);
    if (idx < 0) return;
    final book = state.books[idx];
    final merged = Map<String, String>.from(book.legacyChapterKeys);
    var changed = false;
    updates.forEach((oldKey, newKey) {
      if (oldKey.isEmpty || newKey.isEmpty || oldKey == newKey) return;
      if (merged[oldKey] != newKey) {
        merged[oldKey] = newKey;
        changed = true;
      }
    });
    if (!changed) return;
    final updated = List<BookItem>.from(state.books);
    updated[idx] = book.copyWith(legacyChapterKeys: merged);
    await _publish(updated);
  });

  Future<void> updateBookProgress({
    required String bookId,
    required double progress,
    int? currentChapterIndex,
    int? currentPage,
    double? scrollFraction,
    ReadingLocation? location,
    String? chapterTitle,
  }) => _commit<void>(null, () async {
    final nextBooks = _reading.record(
      state.books,
      bookId: bookId,
      progress: progress,
      currentChapterIndex: currentChapterIndex,
      currentPage: currentPage,
      scrollFraction: scrollFraction,
      location: location,
      chapterTitle: chapterTitle,
    );
    if (!identical(nextBooks, state.books)) {
      final before = state;
      state = state.copyWith(
        books: nextBooks,
        hasUnsavedChanges: _reading.pending,
      );
      final changed = nextBooks.firstWhere((b) => b.id == bookId);
      if (_pendingCatalog != null) {
        final rec = ReadingProgressRecord.fromBook(changed);
        _pendingCatalog = [
          for (final book in _pendingCatalog!)
            book.id == bookId ? rec.applyTo(book) : book,
        ];
      }
      final cached = _sortedTabCache[before];
      if (cached != null) {
        final inherited = <String, List<BookItem>>{};
        for (final entry in cached.entries) {
          final rows = entry.value;
          final index = rows.indexWhere((b) => b.id == bookId);
          if (index < 0) {
            inherited[entry.key] = rows;
            continue;
          }
          final mode = BookSortMode.fromId(entry.key.split(':').last);
          final updated = rows.toList()..removeAt(index);
          var pos = index;
          if (mode == BookSortMode.recentRead ||
              mode == BookSortMode.progressDesc) {
            var lo = 0, hi = updated.length;
            while (lo < hi) {
              final mid = (lo + hi) ~/ 2;
              if (mode.compare(updated[mid], changed) < 0) {
                lo = mid + 1;
              } else {
                hi = mid;
              }
            }
            pos = lo;
          }
          updated.insert(pos, changed);
          inherited[entry.key] = List.unmodifiable(updated);
        }
        _sortedTabCache[state] = inherited;
      }
      _favoriteCountCache[state] = _favoriteCountCache[before];
    }
  }, beforeRetry: true);

  Future<bool> addBookmark({
    required String bookId,
    required int chapterIndex,
    required int pageIndex,
    required String label,
    required String excerpt,
    double? scrollFraction,
    ReadingLocation? location,
  }) => _commit<bool>(false, () async {
    final entry = BookmarkEntry(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      chapterIndex: chapterIndex,
      pageIndex: pageIndex,
      label: label,
      excerpt: excerpt,
      scrollFraction: scrollFraction,
      location: location,
      createdAt: DateTime.now(),
    );

    final updated = state.books.map((b) {
      if (b.id != bookId) return b;
      return b.copyWith(bookmarks: [entry, ...b.bookmarks]);
    }).toList();

    await _publish(updated);
    return true;
  });

  Future<void> removeBookmark(String bookId, String bookmarkId) =>
      _commit<void>(null, () async {
        final updated = state.books.map((b) {
          if (b.id != bookId) return b;
          return b.copyWith(
            bookmarks: b.bookmarks.where((m) => m.id != bookmarkId).toList(),
          );
        }).toList();

        await _publish(updated);
      });

  Future<void> deleteBook(BookItem book) => _commit<void>(null, () async {
    final store = ref.read(libraryStoreProvider);
    _reading.discardBooks([book.id]);
    final updated = state.books.where((b) => b.id != book.id).toList();
    await _publish(updated);
    if (store.usesSeparatedProgress) {
      await store.removeProgressForBooks([book.id]);
    }
    await store.deleteBookFiles(book);
  });

  /// Atomically deletes multiple selected books/comics from the library and
  /// cleans up their vault files in one index save.
  Future<int> deleteBooks(Set<String> bookIds) => _commit<int>(0, () async {
    if (bookIds.isEmpty) return 0;
    final store = ref.read(libraryStoreProvider);
    _reading.discardBooks(bookIds);
    final removed = <BookItem>[];
    final kept = <BookItem>[];
    for (final book in state.books) {
      if (bookIds.contains(book.id)) {
        removed.add(book);
      } else {
        kept.add(book);
      }
    }
    if (removed.isEmpty) return 0;
    await _publish(kept);
    if (store.usesSeparatedProgress) {
      await store.removeProgressForBooks(removed.map((b) => b.id));
    }
    for (final book in removed) {
      await store.deleteBookFiles(book);
    }
    return removed.length;
  });

  /// Batch-adds selected books/comics into one or more collections.
  Future<int> addBooksToCollections(
    Set<String> bookIds,
    List<String> targetCollections, {
    bool markFavorite = true,
  }) => _commit<int>(0, () async {
    if (bookIds.isEmpty || targetCollections.isEmpty) return 0;
    var count = 0;
    final updated = state.books.map((b) {
      if (!bookIds.contains(b.id)) return b;
      count++;
      final merged = {...b.collections, ...targetCollections}.toList();
      return b.copyWith(
        collections: merged,
        isFavorite: b.isFavorite || markFavorite,
      );
    }).toList();
    if (count > 0) {
      await _publish(updated);
    }
    return count;
  });

  /// Batch-removes selected books/comics from a specific collection without
  /// deleting them from the main library.
  Future<int> removeBooksFromCollection(
    Set<String> bookIds,
    String collectionName,
  ) => _commit<int>(0, () async {
    if (bookIds.isEmpty || collectionName.trim().isEmpty) return 0;
    var count = 0;
    final updated = state.books.map((b) {
      if (!bookIds.contains(b.id) || !b.collections.contains(collectionName)) {
        return b;
      }
      count++;
      return b.copyWith(
        collections: b.collections.where((c) => c != collectionName).toList(),
      );
    }).toList();
    if (count > 0) {
      await _publish(updated);
    }
    return count;
  });

  /// Batch-updates favorite status for selected books/comics.
  Future<int> setBooksFavorite(Set<String> bookIds, bool favorite) =>
      _commit<int>(0, () async {
        if (bookIds.isEmpty) return 0;
        var count = 0;
        final updated = state.books.map((b) {
          if (!bookIds.contains(b.id)) return b;
          count++;
          return b.copyWith(isFavorite: favorite);
        }).toList();
        if (count > 0) {
          await _publish(updated);
        }
        return count;
      });
}

final libraryProvider = NotifierProvider<LibraryNotifier, LibraryState>(
  LibraryNotifier.new,
);
