import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/book.dart';
import '../../core/storage/library_store.dart';
import '../../core/storage/safe_index.dart';
import '../../core/theme/wallpaper_theme_extractor.dart';

final libraryStoreProvider = Provider<LibraryStore>((ref) => LibraryStore());

class SettingsNotifier extends Notifier<ReaderSettings> {
  Timer? _saveTimer;

  @override
  ReaderSettings build() {
    ref.onDispose(() {
      _saveTimer?.cancel();
    });
    _hydrate();
    return const ReaderSettings();
  }

  Future<void> _hydrate() async {
    final loaded = await ref.read(libraryStoreProvider).loadSettings();
    state = loaded;
  }

  void _update(ReaderSettings next, {bool immediate = false}) {
    if (next == state) return;
    state = next;
    _saveTimer?.cancel();
    if (immediate) {
      ref.read(libraryStoreProvider).saveSettings(next);
    } else {
      // Debounce rapid slider gestures (brightness/font size) so disk I/O
      // never interferes with 120fps animations.
      _saveTimer = Timer(const Duration(milliseconds: 320), () {
        ref.read(libraryStoreProvider).saveSettings(state);
      });
    }
  }

  void setDarkMode(bool value) =>
      _update(state.copyWith(darkMode: value), immediate: true);
  void setAccentSeed(String id) => _update(
    state.copyWith(accentSeedId: id, clearCustomAccentColor: true),
    immediate: true,
  );
  void setCustomAccentColor(int? colorValue) => _update(
    colorValue == null
        ? state.copyWith(clearCustomAccentColor: true)
        : state.copyWith(customAccentColorValue: colorValue),
    immediate: true,
  );
  void setBackgroundOpacity(double v) =>
      _update(state.copyWith(backgroundOpacity: v.clamp(0.15, 0.85)));
  void setBackgroundBlur(double v) =>
      _update(state.copyWith(backgroundBlur: v.clamp(0.0, 18.0)));
  void setAutoThemeFromWallpaper(bool enabled) {
    if (enabled && state.wallpaperPalette.isNotEmpty) {
      _update(
        state.copyWith(
          autoThemeFromWallpaper: true,
          customAccentColorValue: state.wallpaperPalette.first,
        ),
        immediate: true,
      );
    } else {
      _update(state.copyWith(autoThemeFromWallpaper: enabled), immediate: true);
    }
  }

  /// Imports a custom wallpaper (static or animated GIF/WebP), runs Monet-style
  /// color extraction, and automatically switches the app theme to match it.
  Future<WallpaperColorExtraction> applyCustomWallpaper({
    required Uint8List bytes,
    required String filename,
  }) async {
    final store = ref.read(libraryStoreProvider);
    final savedPath = await store.saveWallpaperBytes(bytes, filename);
    final extraction = await WallpaperThemeExtractor.extractFromBytes(bytes);
    final paletteInts = extraction.palette
        .map((c) => c.toARGB32())
        .toList(growable: false);

    _update(
      state.copyWith(
        customBackgroundPath: savedPath,
        wallpaperPalette: paletteInts,
        customAccentColorValue: state.autoThemeFromWallpaper
            ? extraction.seedColor.toARGB32()
            : state.customAccentColorValue,
      ),
      immediate: true,
    );
    return extraction;
  }

  Future<void> clearCustomWallpaper() async {
    await ref.read(libraryStoreProvider).clearWallpaperFiles();
    _update(
      state.copyWith(
        clearCustomBackground: true,
        clearCustomAccentColor: true,
        wallpaperPalette: const [],
      ),
      immediate: true,
    );
  }

  void setPaperPreset(String id) =>
      _update(state.copyWith(paperPresetId: id), immediate: true);
  void setBrightness(double v) =>
      _update(state.copyWith(brightness: v.clamp(0.10, 1.0)));
  void setWarmLight(bool v) =>
      _update(state.copyWith(warmLight: v), immediate: true);
  void setFontSize(double v) =>
      _update(state.copyWith(fontSize: v.clamp(13.0, 28.0)));
  void setLineHeight(double v) =>
      _update(state.copyWith(lineHeight: v.clamp(1.3, 2.3)), immediate: true);
  void setUseSerifFont(bool v) =>
      _update(state.copyWith(useSerifFont: v), immediate: true);
  void setTwoColumnDesktop(bool v) =>
      _update(state.copyWith(twoColumnDesktop: v), immediate: true);
  void setPageTurnMode(PageTurnMode m) =>
      _update(state.copyWith(pageTurnMode: m), immediate: true);
  void setComicLayout(ComicLayoutMode m) =>
      _update(state.copyWith(comicLayout: m), immediate: true);
  void setComicRtl(bool v) =>
      _update(state.copyWith(comicRtl: v), immediate: true);
  void setComicApplyPaperTint(bool v) =>
      _update(state.copyWith(comicApplyPaperTint: v), immediate: true);
}

final settingsProvider = NotifierProvider<SettingsNotifier, ReaderSettings>(
  SettingsNotifier.new,
);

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

  List<BookItem> get filteredBooks {
    final q = searchQuery.trim().toLowerCase();
    return books.where((b) {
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
    }).toList();
  }

  BookItem? get lastReadBook {
    if (books.isEmpty) return null;
    final opened = books.where((b) => b.lastOpenedAt != null).toList();
    if (opened.isNotEmpty) {
      opened.sort((a, b) => b.lastOpenedAt!.compareTo(a.lastOpenedAt!));
      return opened.first;
    }
    return books.first;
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
  }) {
    return LibraryState(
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
    );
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
  Timer? _progressSaveTimer;
  Timer? _checkpoint;
  bool _dirty = false;
  final _queue = SerialQueue();
  late final Future<bool> ready;
  int _imports = 0;

  @override
  LibraryState build() {
    ref.onDispose(() {
      _progressSaveTimer?.cancel();
      _checkpoint?.cancel();
    });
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
      if (store.recoveredBooks) _notice('已从上一份备份恢复书库，损坏的原件已保留');
      return true;
    } catch (_) {
      if (ref.mounted) {
        state = state.copyWith(isLoading: false, statusMessage: '书库读取失败，已暂停写入');
      }
      _notice('书库读取失败，已暂停写入。请检查存储空间和索引文件后重启。');
      return false;
    }
  }

  Future<T> _commit<T>(T failure, Future<T> Function() action) =>
      _queue.run(() async {
        if (!await ready) {
          _notice('书库不可用，未保存更改');
          return failure;
        }
        try {
          return await action();
        } catch (_) {
          _notice('书库保存失败，请检查可用空间后重试');
          return failure;
        }
      });

  Future<void> _publish(List<BookItem> books) async {
    await ref.read(libraryStoreProvider).saveBooks(books);
    _dirty = false;
    _checkpoint?.cancel();
    _checkpoint = null;
    _progressSaveTimer?.cancel();
    if (ref.mounted) state = state.copyWith(books: books);
  }

  Future<void> flushProgress() => _commit<void>(null, () async {
    if (_dirty) await _publish(state.books);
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

  Future<void> toggleFavorite(String bookId) => _commit<void>(null, () async {
    final updated = state.books.map((b) {
      if (b.id != bookId) return b;
      return b.copyWith(isFavorite: !b.isFavorite);
    }).toList();
    await _publish(updated);
  });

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

  Future<int> importPaths(List<String> paths) async {
    if (paths.isEmpty) return 0;
    if (!await ready) {
      _notice('书库不可用，未导入文件');
      return -1;
    }
    _imports++;
    state = state.copyWith(isImporting: true, clearStatus: true);
    final store = ref.read(libraryStoreProvider);
    final prepared = <BookItem>[];
    var failed = 0;
    try {
      for (final path in paths) {
        try {
          final book = await store.importFile(path, [
            ...state.books,
            ...prepared,
          ]);
          if (book != null) prepared.add(book);
        } catch (_) {
          failed++;
        }
      }
      return await _commit<int>(-1, () async {
        final current = [...state.books];
        var added = 0;
        for (final book in prepared) {
          if (current.any((b) => b.id == book.id)) continue;
          current.insert(0, book);
          added++;
        }
        if (added > 0) await _publish(current);
        if (failed > 0) _notice('有 $failed 个文件导入失败，请检查文件后重试');
        return added;
      });
    } finally {
      _imports--;
      if (ref.mounted) state = state.copyWith(isImporting: _imports > 0);
    }
  }

  Future<BookItem?> importDownloadedBytes({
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
      final current = [...state.books];
      if (!current.any((b) => b.id == imported.id)) {
        current.insert(0, imported);
      } else if (collections.isNotEmpty || favorite) {
        // Merge newly selected collections into existing book
        final idx = current.indexWhere((b) => b.id == imported.id);
        final existing = current[idx];
        final mergedCols = {...existing.collections, ...collections}.toList();
        current[idx] = existing.copyWith(
          isFavorite: existing.isFavorite || favorite || mergedCols.isNotEmpty,
          collections: mergedCols,
        );
      }

      await _publish(current);
      return current.firstWhere((b) => b.id == imported.id);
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
    final current = List<BookItem>.from(state.books);
    final existing = current.cast<BookItem?>().firstWhere(
      (b) =>
          b?.format == BookFormat.onlineManga &&
          b?.remoteBookUrl == bookUrl &&
          b?.sourceId == sourceId,
      orElse: () => null,
    );

    if (existing != null) {
      if (favorite || collections.isNotEmpty) {
        final index = current.indexWhere((b) => b.id == existing.id);
        final mergedCollections = {
          ...existing.collections,
          ...collections,
        }.toList();
        final updated = existing.copyWith(
          isFavorite: existing.isFavorite || favorite,
          collections: mergedCollections,
          remoteCoverUrl: coverUrl,
          remoteHeaders: headers.isEmpty ? null : headers,
        );
        current[index] = updated;
        await _publish(current);
        return updated;
      }
      return existing;
    }

    final digest = sha256.convert(utf8.encode('$sourceId|$bookUrl')).toString();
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
      sourceId: sourceId,
      sourceName: sourceName,
      remoteCoverUrl: coverUrl,
      remoteHeaders: headers,
      isFavorite: favorite || collections.isNotEmpty,
      collections: collections,
    );

    current.insert(0, book);
    await _publish(current);
    return book;
  });

  Future<void> updateBookProgress({
    required String bookId,
    required double progress,
    int? currentChapterIndex,
    int? currentPage,
    double? scrollFraction,
    String? chapterTitle,
  }) => _commit<void>(null, () async {
    final updated = state.books.map((b) {
      if (b.id != bookId) return b;
      return b.copyWith(
        progress: progress.clamp(0.0, 1.0),
        currentChapterIndex: currentChapterIndex ?? b.currentChapterIndex,
        currentPage: currentPage ?? b.currentPage,
        scrollFraction: scrollFraction,
        clearScrollFraction: scrollFraction == null,
        chapterTitle: chapterTitle ?? b.chapterTitle,
        lastOpenedAt: DateTime.now(),
      );
    }).toList();

    state = state.copyWith(books: updated);
    // Debounce disk writes during rapid page flipping to avoid main-thread
    // JSON + flush stalls on every page turn.
    _progressSaveTimer?.cancel();
    _dirty = true;
    _progressSaveTimer = Timer(
      const Duration(milliseconds: 700),
      flushProgress,
    );
    _checkpoint ??= Timer(const Duration(seconds: 5), () {
      _checkpoint = null;
      flushProgress();
    });
  });

  Future<bool> addBookmark({
    required String bookId,
    required int chapterIndex,
    required int pageIndex,
    required String label,
    required String excerpt,
    double? scrollFraction,
  }) => _commit<bool>(false, () async {
    final entry = BookmarkEntry(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      chapterIndex: chapterIndex,
      pageIndex: pageIndex,
      label: label,
      excerpt: excerpt,
      scrollFraction: scrollFraction,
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
    final updated = state.books.where((b) => b.id != book.id).toList();
    await _publish(updated);
    await store.deleteBookFiles(book);
  });
}

final libraryProvider = NotifierProvider<LibraryNotifier, LibraryState>(
  LibraryNotifier.new,
);
