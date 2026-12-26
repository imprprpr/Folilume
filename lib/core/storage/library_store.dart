import 'safe_index.dart';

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

/// Runs heavy SHA-256 hashing + archive metadata extraction in a background
/// isolate so importing large EPUB/CBZ/MOBI/DOCX files never janks the UI thread.
({String hash, ParsedMetadata meta}) _extractImportMetadataTask(
  ({Uint8List bytes, BookFormat format, String fallbackTitle}) args,
) {
  final hash = sha256.convert(args.bytes).toString();
  final ParsedMetadata meta;
  switch (args.format) {
    case BookFormat.epub:
      meta = EpubParser.extractMetadata(
        args.bytes,
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.mobi:
      meta = MobiAzwParser.extractMetadata(
        args.bytes,
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.docx:
      meta = DocxParser.extractMetadata(
        args.bytes,
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.html:
      meta = HtmlNovelParser.extractMetadata(
        args.bytes,
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.markdown:
      meta = MarkdownParser.extractMetadata(
        args.bytes,
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.rtf:
      meta = ParsedMetadata(title: args.fallbackTitle, author: 'RTF 文档');
    case BookFormat.fb2:
      meta = Fb2Parser.extractMetadata(
        unwrapFb2Bytes(args.bytes),
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.pdf:
      meta = ParsedMetadata(title: args.fallbackTitle, author: 'PDF 文档');
    case BookFormat.txt:
      meta = ParsedMetadata(title: args.fallbackTitle, author: '本地文本');
    case BookFormat.cbz:
    case BookFormat.cbt:
    case BookFormat.cbr:
    case BookFormat.cb7:
    case BookFormat.animatedMedia:
      meta = ComicArchiveBook.extractMetadata(
        args.bytes,
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.onlineManga:
      meta = ParsedMetadata(title: args.fallbackTitle, author: '在线漫画');
  }
  return (hash: hash, meta: meta);
}

/// Local-first FileVault + JSON metadata index + SharedPreferences reader settings & book sources.
class LibraryStore {
  LibraryStore({this.directory});
  final Directory? directory;
  late final _books = SafeIndex<BookItem>(_indexFile, _parseBooks);
  late final _sources = SafeIndex<BookSource>(_sourcesFile, _parseSources);
  bool get recoveredBooks => _books.recovered;
  bool get recoveredSources => _sources.recovered;

  static const _settingsKey = 'lumina_reader_settings_v1';
  static const _sourcesKey = 'lumina_book_sources_v2';
  static const _parentGroupsKey = 'lumina_parent_groups_v1';
  static const _collectionsKey = 'lumina_collections_v1';
  static const _globalSearchSourcesKey = 'lumina_global_search_sources_v1';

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

  Future<Directory> _vaultDir() async {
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

  Future<List<BookItem>> loadBooks() async {
    final items = await _books.read();
    items.sort(
      (a, b) =>
          (b.lastOpenedAt ?? b.addedAt).compareTo(a.lastOpenedAt ?? a.addedAt),
    );
    return items;
  }

  Future<void> saveBooks(List<BookItem> books) =>
      _books.write(jsonEncode(books.map((b) => b.toJson()).toList()));

  Future<ReaderSettings> loadSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_settingsKey);
      if (raw == null || raw.isEmpty) return const ReaderSettings();
      return ReaderSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const ReaderSettings();
    }
  }

  Future<void> saveSettings(ReaderSettings settings) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_settingsKey, jsonEncode(settings.toJson()));
    } catch (_) {
      // Ignore persistence failures on restricted sandboxes
    }
  }

  Future<File> _sourcesFile() async {
    final dir = await _vaultDir();
    return File(p.join(dir.path, 'book_sources.json'));
  }

  Future<List<BookSource>> loadBookSources() async {
    final file = await _sourcesFile();
    if (await file.exists() || await File('${file.path}.bak').exists()) {
      return _sources.read();
    }
    final prefs = await SharedPreferences.getInstance();
    final legacy = prefs.getString(_sourcesKey);
    if (legacy == null || legacy.isEmpty) return const [];
    final parsed = _parseSources(legacy);
    await saveBookSources(parsed);
    await prefs.remove(_sourcesKey);
    return parsed;
  }

  List<BookSource> _parseSources(String raw) {
    return (jsonDecode(raw) as List).map((row) {
      final source = BookSource.fromJson(row as Map<String, dynamic>);
      if (source.id.isEmpty || source.baseUrl.isEmpty) {
        throw const FormatException('书源记录不完整');
      }
      return source;
    }).toList();
  }

  Future<void> saveBookSources(List<BookSource> sources) =>
      _sources.write(jsonEncode(sources.map((s) => s.toJson()).toList()));

  Future<List<String>> loadParentGroups() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(_parentGroupsKey);
      if (list == null) return const [];
      return list.where((g) => g.trim().isNotEmpty).toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveParentGroups(List<String> groups) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_parentGroupsKey, groups);
    } catch (_) {}
  }

  Future<List<String>> loadCollections() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(_collectionsKey);
      if (list == null || list.isEmpty) {
        return const ['我的收藏', '稍后再读', '推理与科幻', '漫画精选'];
      }
      return list;
    } catch (_) {
      return const ['我的收藏', '稍后再读', '推理与科幻', '漫画精选'];
    }
  }

  Future<void> saveCollections(List<String> collections) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_collectionsKey, collections);
    } catch (_) {}
  }

  Future<List<String>> loadGlobalSearchSourceIds() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getStringList(_globalSearchSourcesKey) ?? const [];
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveGlobalSearchSourceIds(List<String> ids) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_globalSearchSourcesKey, ids);
    } catch (_) {}
  }

  /// Stores a user-picked wallpaper safely inside the app vault so it persists
  /// even if the original photo is moved or Android clears FilePicker cache.
  Future<String> saveWallpaperBytes(Uint8List bytes, String filename) async {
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
    } catch (_) {}

    return targetPath;
  }

  Future<void> clearWallpaperFiles() async {
    try {
      final vault = await _vaultDir();
      final dir = Directory(p.join(vault.path, 'wallpapers'));
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  // A missing local file must not destroy an existing book's notes. Only
  // restore a hash match at its canonical vault location.
  Future<BookItem> _restoreDuplicate(BookItem book, Uint8List bytes) async {
    final path = book.filePath;
    if (book.isOnlineManga || await File(path).exists()) return book;
    final vault = await _vaultDir();
    final books = Directory(p.join(vault.path, 'books'));
    if (!p.equals(p.dirname(path), books.path) ||
        p.basenameWithoutExtension(path) != book.id) {
      throw const FormatException('书籍路径不属于当前书库');
    }
    await books.create(recursive: true);
    await _writeMedia(path, bytes);
    return book;
  }

  Future<void> _writeMedia(String path, Uint8List bytes) async {
    final temp = await File(path).parent.createTemp('.import-');
    try {
      final file = File(p.join(temp.path, 'content'));
      await file.writeAsBytes(bytes, flush: true);
      await file.rename(path);
    } finally {
      await temp.delete(recursive: true);
    }
  }

  Future<BookItem?> importBytes({
    required Uint8List bytes,
    required String filename,
    required List<BookItem> existingBooks,
    String? overrideTitle,
    String? overrideAuthor,
    Uint8List? overrideCoverBytes,
    bool favorite = false,
    List<String> collections = const [],
  }) async {
    final ext = p.extension(filename).toLowerCase().replaceAll('.', '');
    final format = BookFormat.fromFilename(filename);
    if (format == null) return null;

    final fallbackTitle = overrideTitle?.trim().isNotEmpty == true
        ? overrideTitle!.trim()
        : _cleanTitleFromFilename(p.basenameWithoutExtension(filename));

    final extracted = await compute(_extractImportMetadataTask, (
      bytes: bytes,
      format: format,
      fallbackTitle: fallbackTitle,
    ));
    final hash = extracted.hash;
    final meta = extracted.meta;

    final dup = existingBooks.cast<BookItem?>().firstWhere(
      (b) => b?.fileHash == hash,
      orElse: () => null,
    );
    if (dup != null) return _restoreDuplicate(dup, bytes);

    final vault = await _vaultDir();
    final booksDir = Directory(p.join(vault.path, 'books'));
    final coversDir = Directory(p.join(vault.path, 'covers'));
    await booksDir.create(recursive: true);
    await coversDir.create(recursive: true);

    final id = hash.substring(0, 16);
    final storedBookPath = p.join(booksDir.path, '$id.$ext');
    await _writeMedia(storedBookPath, bytes);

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
      fileSize: bytes.length,
      accentColorValue: _coverPalette[colorIndex],
      addedAt: DateTime.now(),
      isFavorite: favorite || collections.isNotEmpty,
      collections: collections,
    );
  }

  Future<BookItem?> importFile(
    String sourcePath,
    List<BookItem> existingBooks,
  ) async {
    final source = File(sourcePath);
    if (!await source.exists()) return null;

    final ext = p.extension(sourcePath).toLowerCase().replaceAll('.', '');
    final format = BookFormat.fromFilename(sourcePath);
    if (format == null) return null;

    final bytes = await source.readAsBytes();
    final fallbackTitle = _cleanTitleFromFilename(
      p.basenameWithoutExtension(sourcePath),
    );
    final extracted = await compute(_extractImportMetadataTask, (
      bytes: bytes,
      format: format,
      fallbackTitle: fallbackTitle,
    ));
    final hash = extracted.hash;
    final meta = extracted.meta;

    // Deduplicate if already imported
    final dup = existingBooks.cast<BookItem?>().firstWhere(
      (b) => b?.fileHash == hash,
      orElse: () => null,
    );
    if (dup != null) return _restoreDuplicate(dup, bytes);

    final vault = await _vaultDir();
    final booksDir = Directory(p.join(vault.path, 'books'));
    final coversDir = Directory(p.join(vault.path, 'covers'));
    await booksDir.create(recursive: true);
    await coversDir.create(recursive: true);

    final id = hash.substring(0, 16);
    final storedBookPath = p.join(booksDir.path, '$id.$ext');
    await _writeMedia(storedBookPath, bytes);

    String? coverPath;
    if (meta.coverBytes != null && meta.coverBytes!.isNotEmpty) {
      final candidate = p.join(coversDir.path, '$id.${meta.coverExtension}');
      await _writeMedia(candidate, meta.coverBytes!);
      coverPath = candidate;
    }

    final colorIndex =
        hash.codeUnits.fold<int>(0, (a, b) => a + b) % _coverPalette.length;

    return BookItem(
      id: id,
      fileHash: hash,
      title: meta.title,
      author: meta.author,
      format: format,
      filePath: storedBookPath,
      coverPath: coverPath,
      fileSize: bytes.length,
      accentColorValue: _coverPalette[colorIndex],
      addedAt: DateTime.now(),
    );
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
