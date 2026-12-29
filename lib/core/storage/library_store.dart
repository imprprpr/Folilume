import 'reading_progress_store.dart';
import 'safe_index.dart';
import 'media_cache_budget.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/book.dart';
import '../models/book_source.dart';
import '../parsers/book_content.dart';
import '../parsers/comic_parser.dart';
import '../parsers/document_parsers.dart';
import '../parsers/epub_parser.dart';
import '../parsers/mobi_azw_parser.dart';
import '../parsers/txt_fb2_parser.dart';

part 'restore_journal.dart';

/// Cooperative cancellation token for streaming file imports.
class ImportCancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

class ImportCancelledException implements Exception {
  const ImportCancelledException();
  @override
  String toString() => '导入已取消';
}

/// Runs archive/document metadata extraction in a background isolate.
ParsedMetadata _extractMetadataOnlyTask(
  ({Uint8List bytes, BookFormat format, String fallbackTitle}) args,
) {
  switch (args.format) {
    case BookFormat.epub:
      return EpubParser.extractMetadata(
        args.bytes,
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.mobi:
      return MobiAzwParser.extractMetadata(
        args.bytes,
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.docx:
      return DocxParser.extractMetadata(
        args.bytes,
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.html:
      return HtmlNovelParser.extractMetadata(
        args.bytes,
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.markdown:
      return MarkdownParser.extractMetadata(
        args.bytes,
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.rtf:
      return ParsedMetadata(title: args.fallbackTitle, author: 'RTF 文档');
    case BookFormat.fb2:
      return Fb2Parser.extractMetadata(
        unwrapFb2Bytes(args.bytes),
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.pdf:
      return ParsedMetadata(title: args.fallbackTitle, author: 'PDF 文档');
    case BookFormat.txt:
      return ParsedMetadata(title: args.fallbackTitle, author: '本地文本');
    case BookFormat.cbz:
    case BookFormat.cbt:
    case BookFormat.cbr:
    case BookFormat.cb7:
    case BookFormat.animatedMedia:
      return ComicArchiveBook.extractMetadata(
        args.bytes,
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.onlineManga:
      return ParsedMetadata(title: args.fallbackTitle, author: '在线漫画');
  }
}

/// Local-first FileVault + JSON metadata index + SharedPreferences reader settings & book sources.
class LibraryStore {
  LibraryStore({this.directory});
  final _storeQueue = SerialQueue();
  final _serialZone = Object();
  Future<T> serial<T>(Future<T> Function() work) =>
      RestoreJournal.active || Zone.current[_serialZone] == true
      ? work()
      : _storeQueue.run(() => runZoned(work, zoneValues: {_serialZone: true}));
  Future<T> exclusive<T>(Future<T> Function() work) => RestoreJournal.active
      ? work()
      : _storeQueue.run(
          () => runZoned(work, zoneValues: {RestoreJournal: true}),
        );

  final Directory? directory;
  late final _books = SafeIndex<BookItem>(_indexFile, _parseBooks);
  late final _sources = SafeIndex<BookSource>(_sourcesFile, _parseSources);
  late final ReadingProgressStore progressStore = ReadingProgressStore(
    _progressFile,
  );
  bool get recoveredBooks => _books.recovered;
  bool get recoveredSources => _sources.recovered;
  bool get recoveredProgress => progressStore.recovered;

  bool _loadedFromDiskVault = false;

  /// True for real disk-backed vaults (both default app support dir and
  /// explicit test [directory]). False only for pure in-memory test subclasses
  /// that override [loadBooks]/[saveBooks] without touching disk.
  bool get usesSeparatedProgress => directory != null || _loadedFromDiskVault;

  /// Number of times full metadata extraction was actually invoked (used in P2
  /// regression tests to verify duplicate files skip parsing).
  int metadataParseCount = 0;

  /// Per-key lock to coalesce concurrent imports of the same path or hash.
  final Map<String, Future<BookItem?>> _inFlightImports =
      <String, Future<BookItem?>>{};

  /// Computes SHA-256 of [file] via chunked streaming without loading the file
  /// into memory.
  static Future<String> computeFileSha256(
    File file, {
    ImportCancelToken? cancelToken,
  }) async {
    Digest? digest;
    final output = ChunkedConversionSink<Digest>.withCallback((chunks) {
      digest = chunks.single;
    });
    final input = sha256.startChunkedConversion(output);
    await for (final chunk in file.openRead()) {
      if (cancelToken != null && cancelToken.isCancelled) {
        input.close();
        throw const ImportCancelledException();
      }
      input.add(chunk);
    }
    input.close();
    return digest!.toString();
  }

  /// Exposes the vault directory path for P5/P6 backup and storage management.
  Future<Directory> vaultDirectory() => _vaultDir();

  static const _settingsKey = 'lumina_reader_settings_v1';
  static const _sourcesKey = 'lumina_book_sources_v2';
  static const _parentGroupsKey = 'lumina_parent_groups_v1';
  static const _collectionsKey = 'lumina_collections_v1';
  static const _globalSearchSourcesKey = 'lumina_global_search_sources_v1';
  static const _globalSearchPresetConfiguredKey =
      'lumina_global_search_preset_configured_v1';
  static const _offlineModeOnlyKey = 'lumina_offline_mode_only_v1';
  static const _followNotificationPermissionKey =
      'lumina_follow_notif_permission_v1';

  static const List<int> _coverPalette = [
    0xFF274060,
    0xFF4A3B8C,
    0xFF1B6B65,
    0xFF8B4A18,
    0xFF2F6F4E,
    0xFF5C4B7D,
    0xFF1F4E79,
    0xFF7A3E48,
  ];

  void blockUntilRecovery() {
    _opening = null;
  }

  Future<Directory>? _opening;
  Future<Directory> _vaultDir() =>
      _opening ??= _openVault().catchError((Object e) {
        _opening = null;
        throw e;
      });
  Future<Directory> _openVault() async {
    final vault = await _resolveVault();
    await RestoreJournal.recover(vault);
    return vault;
  }

  Future<Directory> _resolveVault() async {
    if (directory != null) return directory!;
    final support = await getApplicationSupportDirectory();
    final dir = Directory(p.join(support.path, 'lumina_vault'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<File> _indexFile() async {
    final dir = await _vaultDir();
    return File(p.join(dir.path, 'library_index.json'));
  }

  Future<File> _progressFile() async {
    final dir = await _vaultDir();
    return File(p.join(dir.path, 'reading_progress.json'));
  }

  List<BookItem> _parseBooks(String raw) {
    final ids = <String>{};
    return (jsonDecode(raw) as List).map((row) {
      final map = row as Map<String, dynamic>;
      final book = BookItem.fromJson(map);
      if (book.id.isEmpty ||
          !ids.add(book.id) ||
          map['format'] != book.format.id ||
          book.bookmarks.length != ((map['bookmarks'] as List?)?.length ?? 0) ||
          book.collections.length !=
              ((map['collections'] as List?)?.length ?? 0)) {
        throw const FormatException('书目或书签记录异常');
      }
      return book;
    }).toList();
  }

  Future<List<BookItem>> readCatalog({bool repair = false}) =>
      _books.read(repair: repair);
  List<BookItem> validateCatalog(String raw) => _parseBooks(raw);
  Future<List<BookItem>> loadBooks() => serial(() async {
    _loadedFromDiskVault = true;
    final catalog = await _books.read();
    final progressSnap = await progressStore.load();
    final merged = catalog.map((book) {
      final rec = progressSnap.records[book.id];
      return rec != null ? rec.applyTo(book) : book;
    }).toList();
    merged.sort(
      (a, b) =>
          (b.lastOpenedAt ?? b.addedAt).compareTo(a.lastOpenedAt ?? a.addedAt),
    );
    return merged;
  });

  Future<void> saveBooks(List<BookItem> books) => serial(
    () => _books.write(jsonEncode(books.map((b) => b.toJson()).toList())),
  );

  /// Saves ONLY the changed high-frequency reading progress records into
  /// `reading_progress.json` without rewriting `library_index.json`.
  Future<void> saveProgressBatch(Map<String, ReadingProgressRecord> dirty) =>
      serial(() => progressStore.upsertMany(dirty));

  Future<void> removeProgressForBooks(Iterable<String> bookIds) =>
      serial(() => progressStore.removeBooks(bookIds));

  Future<void> unmarkDeletedProgress(Iterable<String> bookIds) =>
      serial(() => progressStore.unmarkDeleted(bookIds));

  /// Merges all latest reading progress back into legacy `library_index.json`
  /// so downgrading to v1.5.0 preserves every reading position.
  Future<void> exportLegacyMergedIndex() async {
    final merged = await loadBooks();
    await saveBooks(merged);
  }

  Future<SharedPreferences> _preferences() async {
    if (directory != null ||
        _opening != null ||
        Platform.isAndroid ||
        Platform.isIOS) {
      await _vaultDir();
    }
    return SharedPreferences.getInstance();
  }

  Future<ReaderSettings> loadSettings() => serial(() async {
    try {
      final prefs = await _preferences();
      final raw = prefs.getString(_settingsKey);
      if (raw == null || raw.isEmpty) return const ReaderSettings();
      return ReaderSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      if (RestoreJournal.active) rethrow;
      return const ReaderSettings();
    }
  });

  Future<void> saveSettings(ReaderSettings settings) => serial(() async {
    try {
      final prefs = await _preferences();
      if (!await prefs.setString(_settingsKey, jsonEncode(settings.toJson()))) {
        throw StateError('设置写入失败');
      }
    } catch (_) {
      if (RestoreJournal.active) rethrow;
    }
  });

  Future<File> _sourcesFile() async {
    final dir = await _vaultDir();
    return File(p.join(dir.path, 'book_sources.json'));
  }

  Future<List<BookSource>> loadBookSources() => serial(() async {
    final file = await _sourcesFile();
    if (await file.exists() || await File('${file.path}.bak').exists()) {
      return _sources.read();
    }
    final prefs = await _preferences();
    final legacy = prefs.getString(_sourcesKey);
    if (legacy == null || legacy.isEmpty) return const [];
    final parsed = _parseSources(legacy);
    await saveBookSources(parsed);
    await prefs.remove(_sourcesKey);
    return parsed;
  });

  List<BookSource> _parseSources(String raw) {
    return (jsonDecode(raw) as List).map((row) {
      final source = BookSource.fromJson(row as Map<String, dynamic>);
      if (source.id.isEmpty || source.baseUrl.isEmpty) {
        throw const FormatException('书源记录不完整');
      }
      return source;
    }).toList();
  }

  Future<void> saveBookSources(List<BookSource> sources) => serial(
    () => _sources.write(jsonEncode(sources.map((s) => s.toJson()).toList())),
  );

  Future<List<String>> loadParentGroups() => serial(() async {
    try {
      final prefs = await _preferences();
      final list = prefs.getStringList(_parentGroupsKey);
      if (list == null) return const [];
      return list.where((g) => g.trim().isNotEmpty).toList();
    } catch (_) {
      if (RestoreJournal.active) rethrow;
      return const [];
    }
  });

  Future<void> saveParentGroups(List<String> groups) => serial(() async {
    try {
      final prefs = await _preferences();
      if (!await prefs.setStringList(_parentGroupsKey, groups)) {
        throw StateError('设置写入失败');
      }
    } catch (_) {
      if (RestoreJournal.active) rethrow;
    }
  });

  Future<List<String>> loadCollections() => serial(() async {
    try {
      final prefs = await _preferences();
      final list = prefs.getStringList(_collectionsKey);
      if (list == null || list.isEmpty) {
        return const ['我的收藏', '稍后再读', '推理与科幻', '漫画精选'];
      }
      return list;
    } catch (_) {
      if (RestoreJournal.active) rethrow;
      return const ['我的收藏', '稍后再读', '推理与科幻', '漫画精选'];
    }
  });

  Future<void> saveCollections(List<String> collections) => serial(() async {
    try {
      final prefs = await _preferences();
      if (!await prefs.setStringList(_collectionsKey, collections)) {
        throw StateError('设置写入失败');
      }
    } catch (_) {
      if (RestoreJournal.active) rethrow;
    }
  });

  Future<List<String>> loadGlobalSearchSourceIds() => serial(() async {
    try {
      final prefs = await _preferences();
      return prefs.getStringList(_globalSearchSourcesKey) ?? const [];
    } catch (_) {
      if (RestoreJournal.active) rethrow;
      return const [];
    }
  });

  Future<void> saveGlobalSearchSourceIds(List<String> ids) => serial(() async {
    try {
      final prefs = await _preferences();
      if (!await prefs.setStringList(_globalSearchSourcesKey, ids)) {
        throw StateError('设置写入失败');
      }
    } catch (_) {
      if (RestoreJournal.active) rethrow;
    }
  });

  Future<bool?> loadGlobalSearchPresetConfigured() => serial(() async {
    try {
      final prefs = await _preferences();
      if (!prefs.containsKey(_globalSearchPresetConfiguredKey)) return null;
      return prefs.getBool(_globalSearchPresetConfiguredKey);
    } catch (_) {
      if (RestoreJournal.active) rethrow;
      return null;
    }
  });

  Future<void> saveGlobalSearchPresetConfigured(bool? configured) => serial(
    () async {
      try {
        final prefs = await _preferences();
        final ok = configured == null
            ? (!prefs.containsKey(_globalSearchPresetConfiguredKey) ||
                  await prefs.remove(_globalSearchPresetConfiguredKey))
            : await prefs.setBool(_globalSearchPresetConfiguredKey, configured);
        if (!ok) throw StateError('设置写入失败');
      } catch (_) {
        if (RestoreJournal.active) rethrow;
      }
    },
  );

  /// Persisted explicit offline-only mode flag (H09).
  /// When [throwOnError] is true, preference-read failures propagate so callers
  /// fail closed (blocks network) instead of silently flipping `true` to `false`.
  Future<bool> loadOfflineModeOnly({bool throwOnError = false}) =>
      serial(() async {
        try {
          final prefs = await _preferences();
          return prefs.getBool(_offlineModeOnlyKey) ?? false;
        } catch (_) {
          if (throwOnError || RestoreJournal.active) rethrow;
          return false;
        }
      });

  Future<void> saveOfflineModeOnly(bool enabled) => serial(() async {
    try {
      final prefs = await _preferences();
      if (!await prefs.setBool(_offlineModeOnlyKey, enabled)) {
        throw StateError('离线模式设置写入失败');
      }
    } catch (_) {
      if (RestoreJournal.active) rethrow;
    }
  });

  /// Persisted follow-update notification authorization state (M02).
  Future<String> loadFollowNotificationPermission() => serial(() async {
    try {
      final prefs = await _preferences();
      return prefs.getString(_followNotificationPermissionKey) ??
          'notRequested';
    } catch (_) {
      if (RestoreJournal.active) rethrow;
      return 'notRequested';
    }
  });

  Future<void> saveFollowNotificationPermission(String value) =>
      serial(() async {
        try {
          final prefs = await _preferences();
          if (!await prefs.setString(_followNotificationPermissionKey, value)) {
            throw StateError('通知授权状态写入失败');
          }
        } catch (_) {
          if (RestoreJournal.active) rethrow;
        }
      });

  /// Stores a user-picked wallpaper safely inside the app vault so it persists
  /// even if the original photo is moved or Android clears FilePicker cache.
  Future<String> saveWallpaperBytes(Uint8List bytes, String filename) =>
      serial(() async {
        final vault = await _vaultDir();
        final dir = Directory(p.join(vault.path, 'wallpapers'));
        await dir.create(recursive: true);

        final rawExt = p.extension(filename).toLowerCase().replaceAll('.', '');
        final ext = rawExt.isEmpty ? 'jpg' : rawExt;
        final targetPath = p.join(
          dir.path,
          'bg_${DateTime.now().millisecondsSinceEpoch}.$ext',
        );
        await File(targetPath).writeAsBytes(bytes, flush: true);

        // Clean up older unused wallpaper files so disk stays tidy
        try {
          await for (final entity in dir.list()) {
            if (entity is File && entity.path != targetPath) {
              await entity.delete();
            }
          }
        } catch (_) {
          if (RestoreJournal.active) rethrow;
        }

        return targetPath;
      });

  Future<void> clearWallpaperFiles() => serial(() async {
    try {
      final vault = await _vaultDir();
      final dir = Directory(p.join(vault.path, 'wallpapers'));
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {
      if (RestoreJournal.active) rethrow;
    }
  });

  // A missing local file must not destroy an existing book's notes. Only
  // restore a hash match at its canonical vault location.
  Future<BookItem> _restoreDuplicate(
    BookItem book,
    Uint8List bytes,
    void Function()? beforeWrite,
  ) async {
    final path = book.filePath;
    if (book.isOnlineManga || await File(path).exists()) return book;
    final vault = await _vaultDir();
    final books = Directory(p.join(vault.path, 'books'));
    if (!p.equals(p.dirname(path), books.path) ||
        _stripCompositeExtension(p.basename(path)) != book.id) {
      throw const FormatException('书籍路径不属于当前书库');
    }
    await books.create(recursive: true);
    beforeWrite?.call();
    await _writeMedia(path, bytes, beforeCommit: beforeWrite);
    return book;
  }

  Future<void> _writeMedia(
    String path,
    Uint8List bytes, {
    void Function()? beforeCommit,
  }) async {
    final temp = await File(path).parent.createTemp('.import-');
    MediaCacheBudget.track(temp);
    try {
      final file = File(p.join(temp.path, 'content'));
      await file.writeAsBytes(bytes, flush: true);
      // Last cancellable point: after this rename the media must be indexed.
      beforeCommit?.call();
      await file.rename(path);
    } finally {
      MediaCacheBudget.release(temp);
      await temp.delete(recursive: true);
    }
  }

  Future<BookItem> _restoreDuplicateFromFile(
    BookItem book,
    File source, {
    required String expectedHash,
    ImportCancelToken? cancelToken,
  }) async {
    final path = book.filePath;
    if (book.isOnlineManga || await File(path).exists()) return book;
    final vault = await _vaultDir();
    final books = Directory(p.join(vault.path, 'books'));
    if (!p.equals(p.dirname(path), books.path) ||
        _stripCompositeExtension(p.basename(path)) != book.id) {
      throw const FormatException('书籍路径不属于当前书库');
    }
    await books.create(recursive: true);
    await _copyVerifiedStream(
      source,
      path,
      expectedHash: expectedHash,
      cancelToken: cancelToken,
    );
    return book;
  }

  Future<int> copyForRebind(File source, String target, String hash) =>
      _copyVerifiedStream(source, target, expectedHash: hash);

  Future<int> _copyVerifiedStream(
    File source,
    String targetPath, {
    required String expectedHash,
    ImportCancelToken? cancelToken,
  }) async {
    final temp = await File(targetPath).parent.createTemp('.import-');
    MediaCacheBudget.track(temp);
    try {
      final staged = File(p.join(temp.path, 'content'));
      Digest? digest;
      final outDigest = ChunkedConversionSink<Digest>.withCallback((chunks) {
        digest = chunks.single;
      });
      final hashSink = sha256.startChunkedConversion(outDigest);
      final sink = staged.openWrite();
      var totalBytes = 0;
      try {
        await for (final chunk in source.openRead()) {
          if (cancelToken != null && cancelToken.isCancelled) {
            throw const ImportCancelledException();
          }
          hashSink.add(chunk);
          sink.add(chunk);
          totalBytes += chunk.length;
        }
        await sink.flush();
      } finally {
        await sink.close();
        hashSink.close();
      }
      if (cancelToken != null && cancelToken.isCancelled) {
        throw const ImportCancelledException();
      }
      if (digest?.toString() != expectedHash) {
        throw StateError('导入期间源文件发生变化或校验失败，已中止');
      }
      await staged.rename(targetPath);
      return totalBytes;
    } finally {
      MediaCacheBudget.release(temp);
      if (await temp.exists()) {
        await temp.delete(recursive: true);
      }
    }
  }

  Future<BookItem?> importBytes({
    void Function()? beforeWrite,
    required Uint8List bytes,
    required String filename,
    required List<BookItem> existingBooks,
    String? overrideTitle,
    String? overrideAuthor,
    Uint8List? overrideCoverBytes,
    bool favorite = false,
    List<String> collections = const [],
  }) => serial(() async {
    beforeWrite?.call();
    final ext = _extractCompositeExtension(filename);
    final format = BookFormat.fromFilename(filename);
    if (format == null) return null;

    // Hash first so duplicate memory imports skip metadata parsing too.
    final hash = sha256.convert(bytes).toString();
    final dup = existingBooks.cast<BookItem?>().firstWhere(
      (b) => b?.fileHash == hash,
      orElse: () => null,
    );
    if (dup != null) return _restoreDuplicate(dup, bytes, beforeWrite);

    final fallbackTitle = overrideTitle?.trim().isNotEmpty == true
        ? overrideTitle!.trim()
        : _cleanTitleFromFilename(_stripCompositeExtension(filename));

    metadataParseCount++;
    final meta = await compute(_extractMetadataOnlyTask, (
      bytes: bytes,
      format: format,
      fallbackTitle: fallbackTitle,
    ));

    final vault = await _vaultDir();
    final booksDir = Directory(p.join(vault.path, 'books'));
    final coversDir = Directory(p.join(vault.path, 'covers'));
    await booksDir.create(recursive: true);
    await coversDir.create(recursive: true);

    final id = hash.substring(0, 16);
    final storedBookPath = p.join(booksDir.path, '$id.$ext');
    if (await File(storedBookPath).exists()) {
      if (await computeFileSha256(File(storedBookPath)) != hash) {
        throw const FormatException('目标已存在且内容不符');
      }
      beforeWrite?.call();
    } else {
      beforeWrite?.call();
      await _writeMedia(storedBookPath, bytes, beforeCommit: beforeWrite);
    }

    return _finalizeBookItem(
      id: id,
      hash: hash,
      format: format,
      storedBookPath: storedBookPath,
      fileSize: bytes.length,
      meta: meta,
      coversDir: coversDir,
      overrideAuthor: overrideAuthor,
      overrideCoverBytes: overrideCoverBytes,
      favorite: favorite,
      collections: collections,
    );
  });

  Future<BookItem?> importFile(
    String sourcePath,
    List<BookItem> existingBooks,
  ) => importFileStreamed(sourcePath, existingBooks);

  Future<BookItem?> importFileStreamed(
    String sourcePath,
    List<BookItem> existingBooks, {
    ImportCancelToken? cancelToken,
  }) async {
    final canonical = p.canonicalize(sourcePath);
    final inFlight = _inFlightImports[canonical];
    if (inFlight != null) {
      return inFlight;
    }

    final future = serial(
      () => _importFileInternal(
        sourcePath,
        existingBooks,
        cancelToken: cancelToken,
      ),
    );
    _inFlightImports[canonical] = future;
    try {
      return await future;
    } finally {
      _inFlightImports.remove(canonical);
    }
  }

  Future<BookItem?> _importFileInternal(
    String sourcePath,
    List<BookItem> existingBooks, {
    ImportCancelToken? cancelToken,
  }) async {
    final source = File(sourcePath);
    if (!await source.exists()) return null;

    final filename = p.basename(sourcePath);
    final format = BookFormat.fromFilename(filename);
    if (format == null) return null;

    // 1. Stream SHA-256 first — duplicate files never parse or copy.
    final hash = await computeFileSha256(source, cancelToken: cancelToken);
    final dup = existingBooks.cast<BookItem?>().firstWhere(
      (b) => b?.fileHash == hash,
      orElse: () => null,
    );
    if (dup != null) {
      return _restoreDuplicateFromFile(
        dup,
        source,
        expectedHash: hash,
        cancelToken: cancelToken,
      );
    }

    // 2. Stage copy via verified stream into vault/books/.import-* temp dir.
    final vault = await _vaultDir();
    final booksDir = Directory(p.join(vault.path, 'books'));
    final coversDir = Directory(p.join(vault.path, 'covers'));
    await booksDir.create(recursive: true);
    await coversDir.create(recursive: true);

    final ext = _extractCompositeExtension(filename);
    final id = hash.substring(0, 16);
    final storedBookPath = p.join(booksDir.path, '$id.$ext');

    final tempDir = await booksDir.createTemp('.import-');
    MediaCacheBudget.track(tempDir);
    try {
      final stagedPath = p.join(tempDir.path, 'content.$ext');
      final fileSize = await _copyVerifiedStream(
        source,
        stagedPath,
        expectedHash: hash,
        cancelToken: cancelToken,
      );
      if (cancelToken != null && cancelToken.isCancelled) {
        throw const ImportCancelledException();
      }

      // 3. Extract metadata from staged verified file (streaming for EPUB/CBZ).
      final fallbackTitle = _cleanTitleFromFilename(
        _stripCompositeExtension(filename),
      );
      metadataParseCount++;
      final ParsedMetadata meta;
      if (format == BookFormat.epub) {
        meta = await EpubParser.extractMetadataFromFile(
          stagedPath,
          fallbackTitle: fallbackTitle,
        );
      } else if (format == BookFormat.txt) {
        meta = ParsedMetadata(title: fallbackTitle, author: '本地文本');
      } else if (format == BookFormat.pdf) {
        meta = ParsedMetadata(title: fallbackTitle, author: 'PDF 文档');
      } else if (format == BookFormat.rtf) {
        meta = ParsedMetadata(title: fallbackTitle, author: 'RTF 文档');
      } else if (format == BookFormat.cbz) {
        meta = await ComicArchiveBook.extractMetadataFromFile(
          stagedPath,
          fallbackTitle: fallbackTitle,
        );
      } else {
        final bytes = await File(stagedPath).readAsBytes();
        meta = await compute(_extractMetadataOnlyTask, (
          bytes: bytes,
          format: format,
          fallbackTitle: fallbackTitle,
        ));
      }

      if (cancelToken != null && cancelToken.isCancelled) {
        throw const ImportCancelledException();
      }

      // 4. Commit staged file atomically only after metadata & checks succeed.
      if (await File(storedBookPath).exists()) {
        if (await computeFileSha256(File(storedBookPath)) != hash) {
          throw const FormatException('目标已存在且内容不符');
        }
      } else {
        await File(stagedPath).rename(storedBookPath);
      }
      return await _finalizeBookItem(
        id: id,
        hash: hash,
        format: format,
        storedBookPath: storedBookPath,
        fileSize: fileSize,
        meta: meta,
        coversDir: coversDir,
      );
    } finally {
      MediaCacheBudget.release(tempDir);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    }
  }

  Future<BookItem> _finalizeBookItem({
    required String id,
    required String hash,
    required BookFormat format,
    required String storedBookPath,
    required int fileSize,
    required ParsedMetadata meta,
    required Directory coversDir,
    String? overrideAuthor,
    Uint8List? overrideCoverBytes,
    bool favorite = false,
    List<String> collections = const [],
  }) async {
    String? coverPath;
    final effectiveCover = meta.coverBytes ?? overrideCoverBytes;
    if (effectiveCover != null && effectiveCover.isNotEmpty) {
      final candidate = p.join(coversDir.path, '$id.${meta.coverExtension}');
      await _writeMedia(candidate, effectiveCover);
      coverPath = candidate;
    }

    final colorIndex =
        hash.codeUnits.fold<int>(0, (a, b) => a + b) % _coverPalette.length;

    final finalAuthor =
        (meta.author == '未知作者' &&
            overrideAuthor != null &&
            overrideAuthor.trim().isNotEmpty)
        ? overrideAuthor.trim()
        : meta.author;

    return BookItem(
      id: id,
      fileHash: hash,
      title: meta.title,
      author: finalAuthor,
      format: format,
      filePath: storedBookPath,
      coverPath: coverPath,
      fileSize: fileSize,
      accentColorValue: _coverPalette[colorIndex],
      addedAt: DateTime.now(),
      isFavorite: favorite || collections.isNotEmpty,
      collections: collections,
    );
  }

  static String _extractCompositeExtension(String filename) {
    final lower = filename.toLowerCase();
    const composite = ['fb2.zip', 'tar.gz', 'tar.bz2', 'tar.xz', 'tar.zst'];
    for (final ext in composite) {
      if (lower.endsWith('.$ext')) return ext;
    }
    return p.extension(lower).replaceAll('.', '');
  }

  static String _stripCompositeExtension(String filename) {
    final ext = _extractCompositeExtension(filename);
    if (ext.isEmpty) return filename;
    final suffix = '.$ext';
    if (filename.toLowerCase().endsWith(suffix)) {
      return filename.substring(0, filename.length - suffix.length);
    }
    return p.basenameWithoutExtension(filename);
  }

  Future<void> deleteBookFiles(BookItem book) async {
    if (book.isOnlineManga) return;
    try {
      final f = File(book.filePath);
      if (await f.exists()) await f.delete();
      if (book.coverPath != null) {
        final c = File(book.coverPath!);
        if (await c.exists()) await c.delete();
      }
    } catch (_) {
      // Ignore cleanup errors
    }
  }

  static String _cleanTitleFromFilename(String name) {
    // Strip common archive suffixes like "(z-library.sk, ...)" cleanly
    final cleaned = name
        .replaceAll(
          RegExp(
            r'\s*\([^)]*(z-lib|1lib|anna|libgen)[^)]*\)',
            caseSensitive: false,
          ),
          '',
        )
        .trim();
    return cleaned.isEmpty ? name : cleaned;
  }
}
