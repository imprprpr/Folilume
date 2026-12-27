import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../storage/media_cache_budget.dart';
import 'archive_entry_bytes.dart';
import 'book_content.dart';
import 'media_format_utils.dart';

class _ComicPageEntry {
  const _ComicPageEntry({
    required this.name,
    this.archiveFile,
    this.diskFile,
    this.rawBytes,
  });

  final String name;
  final ArchiveFile? archiveFile;
  final File? diskFile;
  final Uint8List? rawBytes;

  Uint8List readBytes() {
    if (rawBytes != null) return rawBytes!;
    if (diskFile != null) return diskFile!.readAsBytesSync();
    return readEntryBytes(archiveFile!);
  }
}

/// Universal comic archive & animated media reader:
/// - CBZ / ZIP: on-demand central-directory indexing via [InputFileStream]
/// - CBT / TAR / TAR.GZ / TGZ / TAR.BZ2 / TAR.XZ / TAR.ZST with extraction guards
/// - CBR / RAR & CB7 / 7Z (magic-byte sniffing + native/desktop isolated temp dir)
/// - Standalone static & animated images (GIF, Animated WebP, APNG, PNG, JPG, BMP, AVIF, HEIC)
class ComicArchiveBook {
  ComicArchiveBook._(
    this._inputStream,
    this._ownedTempDir,
    this._maxCachedPages, {
    required this.title,
    required List<_ComicPageEntry> entries,
    int? maxCompressedBytes,
  }) : _entries = List<_ComicPageEntry>.unmodifiable(entries),
       _maxCompressedBytes =
           maxCompressedBytes ?? MediaCacheBudget.instance.maxCompressedBytes;

  static const MethodChannel _archiveChannel = MethodChannel(
    'com.luminaread/archive_extractor',
  );

  final String title;
  final List<_ComicPageEntry> _entries;
  final InputFileStream? _inputStream;
  final Directory? _ownedTempDir;
  final int _maxCompressedBytes;
  final int _maxCachedPages;

  final LinkedHashMap<int, Uint8List> _lruCache =
      LinkedHashMap<int, Uint8List>();
  final Map<int, bool> _animatedCache = <int, bool>{};
  final Map<int, String> _pageErrors = <int, String>{};
  int _cachedBytes = 0;
  bool _disposed = false;

  int get pageCount => _entries.length;
  int get cachedPageCount => _lruCache.length;
  int get cachedCompressedBytes => _cachedBytes;
  bool get isDisposed => _disposed;

  String pageName(int index) => p.posix.basename(_entries[index].name);
  String? pageError(int index) => _pageErrors[index];

  bool isPageAnimated(int index) {
    if (index < 0 || index >= _entries.length || _disposed) return false;
    final cached = _animatedCache[index];
    if (cached != null) return cached;
    final bytes = pageBytes(index);
    final result =
        bytes != null && MediaFormatUtils.isAnimatedImageBytes(bytes);
    _animatedCache[index] = result;
    return result;
  }

  /// Reads page [index] on demand with byte + count LRU budgeting.
  /// If a single page is corrupted or unreadable, records an error for that
  /// page and returns `null` without crashing the rest of the comic.
  Uint8List? pageBytes(int index) {
    if (index < 0 || index >= _entries.length || _disposed) return null;
    final existing = _lruCache.remove(index);
    if (existing != null) {
      _lruCache[index] = existing;
      return existing;
    }

    try {
      final bytes = _entries[index].readBytes();
      if (bytes.isEmpty || !MediaFormatUtils.isLikelyImageBytes(bytes)) {
        _pageErrors[index] = '该页图片数据损坏或不受支持';
        return null;
      }
      _pageErrors.remove(index);
      _putCache(index, bytes);
      _animatedCache[index] = MediaFormatUtils.isAnimatedImageBytes(bytes);
      return bytes;
    } catch (e) {
      _pageErrors[index] = '读取该页失败：$e';
      return null;
    }
  }

  /// Clears any cached error for [index] and attempts to read the page again.
  Uint8List? retryPage(int index) {
    _pageErrors.remove(index);
    final removed = _lruCache.remove(index);
    if (removed != null) {
      _cachedBytes -= removed.length;
    }
    return pageBytes(index);
  }

  void _putCache(int index, Uint8List bytes) {
    final prev = _lruCache.remove(index);
    if (prev != null) _cachedBytes -= prev.length;
    _lruCache[index] = bytes;
    _cachedBytes += bytes.length;

    while (_lruCache.length > 1 &&
        (_lruCache.length > _maxCachedPages ||
            _cachedBytes > _maxCompressedBytes)) {
      final oldestKey = _lruCache.keys.first;
      final removed = _lruCache.remove(oldestKey);
      if (removed != null) _cachedBytes -= removed.length;
    }
  }

  /// Releases pages far away from [activeIndex] (e.g. under memory pressure or
  /// fast flinging) while keeping immediate neighbors resident.
  void evictDistantPages(int activeIndex, {int radius = 2}) {
    final toRemove = <int>[];
    for (final key in _lruCache.keys) {
      if ((key - activeIndex).abs() > radius) {
        toRemove.add(key);
      }
    }
    for (final key in toRemove) {
      final removed = _lruCache.remove(key);
      if (removed != null) _cachedBytes -= removed.length;
    }
  }

  /// Closes any open file handle and deletes owned temporary extraction files.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _lruCache.clear();
    _animatedCache.clear();
    _pageErrors.clear();
    _cachedBytes = 0;
    try {
      await _inputStream?.close();
    } catch (_) {}
    final dir = _ownedTempDir;
    if (dir != null) {
      MediaCacheBudget.release(dir);
      try {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  static bool _isValidImagePath(String name) {
    if (!MediaCacheBudget.isSafeArchiveEntryPath(name)) return false;
    final lower = name.toLowerCase().replaceAll('\\', '/');
    if (lower.contains('__macosx/') ||
        p.posix.basename(lower).startsWith('.')) {
      return false;
    }
    return MediaFormatUtils.imageExtensions.contains(p.posix.extension(lower));
  }

  static bool _isValidComicArchiveFile(ArchiveFile file) {
    return file.isFile && _isValidImagePath(file.name);
  }

  /// Streaming metadata extraction for CBZ/ZIP files using [InputFileStream]
  /// so importing a 300 MB CBZ only reads the ZIP central directory and cover.
  static Future<ParsedMetadata> extractMetadataFromFile(
    String filePath, {
    required String fallbackTitle,
  }) async {
    try {
      final file = File(filePath);
      if (!await file.exists()) {
        return ParsedMetadata(title: fallbackTitle, author: '漫画合集');
      }
      final input = InputFileStream(filePath);
      try {
        final archive = ZipDecoder().decodeStream(input);
        final images = archive.files.where(_isValidComicArchiveFile).toList()
          ..sort((a, b) => naturalCompare(a.name, b.name));
        final cover =
            images.isNotEmpty &&
                images.first.size <=
                    MediaCacheBudget.instance.maxExtractSingleEntryBytes
            ? readEntryBytes(images.first)
            : null;
        final isAnim =
            cover != null && MediaFormatUtils.isAnimatedImageBytes(cover);
        final ext = cover != null
            ? MediaFormatUtils.detectImageExtension(cover)
            : 'jpg';
        final author = images.length == 1 && isAnim
            ? '动态画集 · ${ext.toUpperCase()}'
            : '漫画合集 · ${images.length} 页';
        return ParsedMetadata(
          title: fallbackTitle,
          author: author,
          coverBytes: cover,
          coverExtension: ext,
        );
      } finally {
        await input.close();
      }
    } catch (_) {
      return ParsedMetadata(title: fallbackTitle, author: '漫画合集');
    }
  }

  static ParsedMetadata extractMetadata(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    try {
      final book = parse(bytes, fallbackTitle: fallbackTitle);
      final cover = book.pageCount > 0 ? book.pageBytes(0) : null;
      final isAnim =
          cover != null && MediaFormatUtils.isAnimatedImageBytes(cover);
      final ext = cover != null
          ? MediaFormatUtils.detectImageExtension(cover)
          : 'jpg';
      final author = book.pageCount == 1 && isAnim
          ? '动态画集 · ${ext.toUpperCase()}'
          : '漫画合集 · ${book.pageCount} 页';
      return ParsedMetadata(
        title: fallbackTitle,
        author: author,
        coverBytes: cover,
        coverExtension: ext,
      );
    } catch (_) {
      return ParsedMetadata(title: fallbackTitle, author: '漫画合集');
    }
  }

  /// Synchronously parses in-memory ZIP/CBZ, TAR/CBT/TGZ/TBZ2/TXZ/ZST, or
  /// standalone static/animated images using binary magic-byte detection.
  static ComicArchiveBook parse(
    Uint8List bytes, {
    required String fallbackTitle,
    int? maxCompressedBytes,
  }) {
    if (MediaFormatUtils.isLikelyImageBytes(bytes)) {
      final ext = MediaFormatUtils.detectImageExtension(bytes);
      return ComicArchiveBook._(
        null,
        null,
        12,
        title: fallbackTitle,
        entries: [
          _ComicPageEntry(name: '$fallbackTitle.$ext', rawBytes: bytes),
        ],
        maxCompressedBytes: maxCompressedBytes,
      );
    }

    final archive = _decodeArchiveByMagic(bytes);
    final budget = MediaCacheBudget.instance;
    if (archive.files.length > budget.maxExtractFileCount) {
      throw const FormatException('压缩包文件过多');
    }
    final images = <ArchiveFile>[];
    var totalUncompressed = 0;

    for (final f in archive.files) {
      if (!f.isFile) continue;
      if (!MediaCacheBudget.isSafeArchiveEntryPath(f.name)) {
        throw FormatException('压缩包包含不安全的越界路径：${f.name}');
      }
      if (!_isValidImagePath(f.name)) continue;
      if (f.size > budget.maxExtractSingleEntryBytes) {
        throw FormatException('单页图片超出安全大小上限（${f.name}，${f.size} B）');
      }
      totalUncompressed += f.size;
      if (totalUncompressed > budget.maxExtractTotalBytes) {
        throw const FormatException('压缩包解压后总大小超出安全预算上限');
      }
      images.add(f);
      if (images.length > budget.maxExtractFileCount) {
        throw const FormatException('压缩包图片数量超出安全上限');
      }
    }

    images.sort((a, b) => naturalCompare(a.name, b.name));
    return ComicArchiveBook._(
      null,
      null,
      12,
      title: fallbackTitle,
      entries: images
          .map((f) => _ComicPageEntry(name: f.name, archiveFile: f))
          .toList(),
      maxCompressedBytes: maxCompressedBytes,
    );
  }

  /// Full async parser:
  /// - Sniffs only the first 300 bytes to determine format without reading 300 MB into RAM.
  /// - CBZ/ZIP uses [InputFileStream] + central-directory indexing for true on-demand reads.
  /// - RAR/7z extracts into an isolated temp directory with size/count/zip-slip guards.
  static Future<ComicArchiveBook> parseFile(
    String filePath, {
    required String fallbackTitle,
    int? maxCompressedBytes,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw FileSystemException('漫画文件不存在', filePath);
    }

    final header = await _readHeaderBytes(file, 300);

    // 1. Standalone static or animated image
    if (MediaFormatUtils.isLikelyImageBytes(header)) {
      final bytes = await file.readAsBytes();
      final ext = MediaFormatUtils.detectImageExtension(bytes);
      return ComicArchiveBook._(
        null,
        null,
        12,
        title: fallbackTitle,
        entries: [
          _ComicPageEntry(name: '$fallbackTitle.$ext', rawBytes: bytes),
        ],
        maxCompressedBytes: maxCompressedBytes,
      );
    }

    // 2. Fast on-demand ZIP / CBZ path (never reads whole file into RAM!)
    if (_isZipMagic(header)) {
      final input = InputFileStream(filePath);
      try {
        final archive = ZipDecoder().decodeStream(input);
        final budget = MediaCacheBudget.instance;
        final images = <ArchiveFile>[];
        for (final f in archive.files) {
          if (!f.isFile) continue;
          if (!MediaCacheBudget.isSafeArchiveEntryPath(f.name)) {
            throw FormatException('压缩包包含越界路径：${f.name}');
          }
          if (!_isValidImagePath(f.name)) continue;
          if (f.size > budget.maxExtractSingleEntryBytes) {
            throw FormatException('单页图片超出安全上限：${f.name}');
          }
          images.add(f);
          if (images.length > budget.maxExtractFileCount) {
            throw const FormatException('漫画页数超出安全上限');
          }
        }
        images.sort((a, b) => naturalCompare(a.name, b.name));
        return ComicArchiveBook._(
          input,
          null,
          12,
          title: fallbackTitle,
          entries: images
              .map((f) => _ComicPageEntry(name: f.name, archiveFile: f))
              .toList(),
          maxCompressedBytes: maxCompressedBytes,
        );
      } catch (_) {
        await input.close();
        rethrow;
      }
    }

    // 3. Native RAR / 7z extraction into guarded isolated temp directory
    if (_isNativeArchiveMagic(header)) {
      if (!kIsWeb && Platform.isAndroid) {
        return _extractViaAndroidNative(
          filePath,
          fallbackTitle: fallbackTitle,
          maxCompressedBytes: maxCompressedBytes,
        );
      }
      return _extractViaDesktopTool(
        filePath,
        fallbackTitle: fallbackTitle,
        maxCompressedBytes: maxCompressedBytes,
      );
    }

    // TAR indexes retain slices of a file stream. Compressed variants use
    // one bounded temporary TAR, shared until the reader is disposed.
    final budget = MediaCacheBudget.instance;
    Directory? scratch;
    InputFileStream? input;
    try {
      var path = filePath;
      if (header.length >= 2 &&
          const [0x1f, 0x42, 0xfd, 0x28].contains(header.first) &&
          (header.first != 0x42 ||
              (header.length > 2 && header[1] == 0x5a && header[2] == 0x68))) {
        scratch = await Directory.systemTemp.createTemp('lumina_comic_');
        MediaCacheBudget.track(scratch);
        path = p.join(scratch.path, 'pages.tar');
        var limit = budget.diskLimit;
        if (Platform.isAndroid) {
          final free = await _archiveChannel.invokeMethod<int>('usableSpace', {
            'outputDir': scratch.path,
          });
          if (free != null) limit = (free - 16 * 1024 * 1024).clamp(0, limit);
        }
        if (limit == 0) throw const FileSystemException('设备可用空间不足');
        await compute(_unpackTar, (
          path: filePath,
          out: path,
          limit: limit,
          magic: header.first,
        ));
      }
      if (await File(path).length() > budget.maxExtractTotalBytes) {
        throw const FormatException('漫画超过容量预算');
      }
      input = InputFileStream(path);
      final entries = <_ComicPageEntry>[];
      var count = 0;
      TarDecoder().decodeStream(
        input,
        throwOnError: true,
        callback: (entry) {
          if (++count > budget.maxExtractFileCount ||
              entry.size > budget.maxExtractSingleEntryBytes) {
            throw const FormatException('漫画条目超过预算');
          }
          if (!MediaCacheBudget.isSafeArchiveEntryPath(entry.name)) {
            throw const FormatException('漫画路径异常');
          }
          if (entry.isFile && _isValidImagePath(entry.name)) {
            entries.add(_ComicPageEntry(name: entry.name, archiveFile: entry));
          }
        },
      );
      entries.sort((a, b) => naturalCompare(a.name, b.name));
      return ComicArchiveBook._(
        input,
        scratch,
        12,
        title: fallbackTitle,
        entries: entries,
        maxCompressedBytes: maxCompressedBytes,
      );
    } catch (_) {
      await input?.close();
      if (scratch != null) {
        MediaCacheBudget.release(scratch);
        await scratch.delete(recursive: true);
      }
      rethrow;
    }
  }

  static Future<Uint8List> _readHeaderBytes(File file, int maxBytes) async {
    final raf = await file.open();
    try {
      final len = await raf.length();
      final count = len < maxBytes ? len : maxBytes;
      return await raf.read(count);
    } finally {
      await raf.close();
    }
  }

  static bool _isZipMagic(Uint8List bytes) {
    return bytes.length >= 4 &&
        bytes[0] == 0x50 &&
        bytes[1] == 0x4B &&
        (bytes[2] == 0x03 || bytes[2] == 0x05 || bytes[2] == 0x07);
  }

  static bool _isNativeArchiveMagic(Uint8List bytes) {
    if (bytes.length < 7) return false;
    final isRar =
        bytes[0] == 0x52 &&
        bytes[1] == 0x61 &&
        bytes[2] == 0x72 &&
        bytes[3] == 0x21;
    final is7z =
        bytes[0] == 0x37 &&
        bytes[1] == 0x7A &&
        bytes[2] == 0xBC &&
        bytes[3] == 0xAF &&
        bytes[4] == 0x27 &&
        bytes[5] == 0x1C;
    return isRar || is7z;
  }

  static Archive _decodeArchiveByMagic(Uint8List bytes) {
    if (_isZipMagic(bytes)) {
      return ZipDecoder().decodeBytes(bytes);
    }
    if (bytes.length >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B) {
      final unpacked = GZipDecoder().decodeBytes(
        bytes,
        maxOutputSize: MediaCacheBudget.instance.maxExtractTotalBytes,
      );
      return TarDecoder().decodeBytes(unpacked);
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0x42 &&
        bytes[1] == 0x5A &&
        bytes[2] == 0x68) {
      final unpacked = BZip2Decoder().decodeBytes(
        bytes,
        maxOutputSize: MediaCacheBudget.instance.maxExtractTotalBytes,
      );
      return TarDecoder().decodeBytes(unpacked);
    }
    if (bytes.length >= 6 &&
        bytes[0] == 0xFD &&
        bytes[1] == 0x37 &&
        bytes[2] == 0x7A &&
        bytes[3] == 0x58 &&
        bytes[4] == 0x5A &&
        bytes[5] == 0x00) {
      final unpacked = XZDecoder().decodeBytes(
        bytes,
        maxOutputSize: MediaCacheBudget.instance.maxExtractTotalBytes,
      );
      return TarDecoder().decodeBytes(unpacked);
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x28 &&
        bytes[1] == 0xB5 &&
        bytes[2] == 0x2F &&
        bytes[3] == 0xFD) {
      final unpacked = ZstdDecoder().decodeBytes(
        bytes,
        maxOutputSize: MediaCacheBudget.instance.maxExtractTotalBytes,
      );
      return TarDecoder().decodeBytes(unpacked);
    }
    if (bytes.length >= 265 &&
        bytes[257] == 0x75 &&
        bytes[258] == 0x73 &&
        bytes[259] == 0x74 &&
        bytes[260] == 0x61 &&
        bytes[261] == 0x72) {
      return TarDecoder().decodeBytes(bytes);
    }
    try {
      return ZipDecoder().decodeBytes(bytes);
    } catch (_) {
      return TarDecoder().decodeBytes(bytes);
    }
  }

  static Future<ComicArchiveBook> _extractViaAndroidNative(
    String filePath, {
    required String fallbackTitle,
    int? maxCompressedBytes,
  }) async {
    final tempDir = await Directory.systemTemp.createTemp('lumina_comic_');
    MediaCacheBudget.track(tempDir);
    final rootCanonical = p.canonicalize(tempDir.path);
    try {
      final rawPaths = await _archiveChannel.invokeListMethod<String>(
        'extractArchive',
        <String, dynamic>{
          'archivePath': filePath,
          'outputDir': tempDir.path,
          'maxBytes': MediaCacheBudget.instance.diskLimit,
          'maxEntry': MediaCacheBudget.instance.maxExtractSingleEntryBytes,
          'maxFiles': MediaCacheBudget.instance.maxExtractFileCount,
        },
      );
      final entries = await _collectGuardedExtractedEntries(
        tempDir,
        rootCanonical,
        candidatePaths: rawPaths,
      );
      return ComicArchiveBook._(
        null,
        tempDir,
        12,
        title: fallbackTitle,
        entries: entries,
        maxCompressedBytes: maxCompressedBytes,
      );
    } catch (_) {
      try {
        MediaCacheBudget.release(tempDir);
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      } catch (_) {}
      rethrow;
    }
  }

  /// Refuse extraction unless the selected tool can first enumerate sizes.
  static Future<bool> _preflightTool(String tool, String path) async {
    final budget = MediaCacheBudget.instance;
    var count = 0, total = 0;
    void check(String name, int size) {
      if (!MediaCacheBudget.isSafeArchiveEntryPath(name) ||
          size < 0 ||
          size > budget.maxExtractSingleEntryBytes ||
          ++count > budget.maxExtractFileCount ||
          (total += size) > budget.diskLimit) {
        throw const FormatException('压缩包路径或解压容量超出范围');
      }
    }

    if (tool == 'tar') {
      final listing = await Process.run('tar', ['-tvf', path]);
      if (listing.exitCode != 0) return false;
      for (final line in const LineSplitter().convert(
        listing.stdout as String,
      )) {
        if (line.startsWith('d')) continue;
        final m = RegExp(
          r'^-\S+\s+\d+\s+\S+\s+\S+\s+(\d+)\s+\S+\s+\S+\s+\S+\s+(.+)$',
        ).firstMatch(line);
        if (m == null) return false;
        check(m[2]!, int.parse(m[1]!));
      }
    } else if (tool == '7z') {
      final listing = await Process.run('7z', ['l', '-slt', '-ba', path]);
      if (listing.exitCode != 0) return false;
      String? name;
      for (final line in const LineSplitter().convert(
        listing.stdout as String,
      )) {
        if (line.startsWith('Path = ')) {
          if (name != null) return false;
          name = line.substring(7);
        }
        if (line.startsWith('Size = ') && name != null) {
          check(name, int.tryParse(line.substring(7)) ?? -1);
          name = null;
        }
        if (line.startsWith('Symbolic Link = ') ||
            line.startsWith('Hard Link = ')) {
          return false;
        }
      }
      if (name != null) return false;
    } else {
      final listing = await Process.run('lsar', ['-json', path]);
      if (listing.exitCode != 0) return false;
      final records =
          jsonDecode(listing.stdout as String)['lsarContents'] as List;
      for (final row in records) {
        if (row['XADIsDirectory'] == 1) continue;
        if (row['XADIsLink'] == 1) return false;
        check(row['XADFileName'] as String, row['XADFileSize'] as int? ?? -1);
      }
    }
    return count > 0;
  }

  static Future<ComicArchiveBook> _extractViaDesktopTool(
    String filePath, {
    required String fallbackTitle,
    int? maxCompressedBytes,
  }) async {
    final tempDir = await Directory.systemTemp.createTemp('lumina_comic_');
    MediaCacheBudget.track(tempDir);
    final rootCanonical = p.canonicalize(tempDir.path);
    try {
      final tools = ['tar', '7z', if (Platform.isMacOS) 'unar'];
      var extracted = false;
      for (final tool in tools) {
        try {
          if (!await _preflightTool(tool, filePath)) continue;
          final args = switch (tool) {
            'tar' => ['-xf', filePath, '-C', tempDir.path],
            '7z' => ['x', '-y', '-o${tempDir.path}', filePath],
            _ => ['-q', '-o', tempDir.path, filePath],
          };
          final result = await Process.run(tool, args);
          if (result.exitCode == 0) {
            extracted = true;
            break;
          }
          // Never mix partly extracted files from two tools.
          await tempDir.delete(recursive: true);
          await tempDir.create();
        } on ProcessException {
          continue;
        }
      }
      if (!extracted) {
        throw const FormatException('无法校验或读取 RAR/7Z，请安装 7-Zip 或转换为 CBZ');
      }

      final entries = await _collectGuardedExtractedEntries(
        tempDir,
        rootCanonical,
      );
      return ComicArchiveBook._(
        null,
        tempDir,
        12,
        title: fallbackTitle,
        entries: entries,
        maxCompressedBytes: maxCompressedBytes,
      );
    } catch (_) {
      try {
        MediaCacheBudget.release(tempDir);
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      } catch (_) {}
      rethrow;
    }
  }

  static Future<List<_ComicPageEntry>> _collectGuardedExtractedEntries(
    Directory tempDir,
    String rootCanonical, {
    List<String>? candidatePaths,
  }) async {
    final budget = MediaCacheBudget.instance;
    final files = <File>[];
    if (candidatePaths != null) {
      for (final raw in candidatePaths) {
        final f = File(raw);
        if (await f.exists()) files.add(f);
      }
    } else {
      await for (final entity in tempDir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is File) files.add(entity);
      }
    }

    var totalBytes = 0;
    final validFiles = <({File file, String relName})>[];
    for (final f in files) {
      final canon = p.canonicalize(f.path);
      if (canon != rootCanonical && !p.isWithin(rootCanonical, canon)) {
        throw FormatException('检测到解压越界路径：${f.path}');
      }
      final rel = p.relative(canon, from: rootCanonical).replaceAll('\\', '/');
      if (!_isValidImagePath(rel)) continue;
      final size = await f.length();
      if (size > budget.maxExtractSingleEntryBytes) {
        throw FormatException('解压单页超出安全上限：$rel');
      }
      totalBytes += size;
      if (totalBytes > budget.diskLimit) {
        throw const FormatException('解压总容量超出安全预算');
      }
      validFiles.add((file: f, relName: rel));
      if (validFiles.length > budget.maxExtractFileCount) {
        throw const FormatException('解压图片数量超出安全上限');
      }
    }

    validFiles.sort((a, b) => naturalCompare(a.relName, b.relName));
    return validFiles
        .map((e) => _ComicPageEntry(name: e.relName, diskFile: e.file))
        .toList();
  }

  /// Natural sort so `page_2.jpg` comes before `page_10.jpg`.
  static int naturalCompare(String a, String b) {
    final tokenPattern = RegExp(r'(\d+|\D+)');
    final aTokens = tokenPattern.allMatches(a.toLowerCase()).toList();
    final bTokens = tokenPattern.allMatches(b.toLowerCase()).toList();
    final len = aTokens.length < bTokens.length
        ? aTokens.length
        : bTokens.length;

    for (var i = 0; i < len; i++) {
      final at = aTokens[i].group(0)!;
      final bt = bTokens[i].group(0)!;
      final an = int.tryParse(at);
      final bn = int.tryParse(bt);
      if (an != null && bn != null) {
        final cmp = an.compareTo(bn);
        if (cmp != 0) return cmp;
      } else {
        final cmp = at.compareTo(bt);
        if (cmp != 0) return cmp;
      }
    }
    return aTokens.length.compareTo(bTokens.length);
  }
}

Future<void> _unpackTar(
  ({String path, String out, int limit, int magic}) args,
) async {
  final input = InputFileStream(args.path);
  try {
    final output = OutputFileStream(args.out);
    try {
      final ok = switch (args.magic) {
        0x1f => GZipDecoder().decodeStream(
          input,
          output,
          maxOutputSize: args.limit,
        ),
        0x42 => BZip2Decoder().decodeStream(
          input,
          output,
          maxOutputSize: args.limit,
        ),
        0xfd => XZDecoder().decodeStream(
          input,
          output,
          maxOutputSize: args.limit,
        ),
        _ => ZstdDecoder().decodeStream(
          input,
          output,
          maxOutputSize: args.limit,
        ),
      };
      if (!ok) throw const FormatException('无法解压漫画或超过空间预算');
    } finally {
      await output.close();
    }
  } finally {
    await input.close();
  }
}
