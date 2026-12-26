import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'book_content.dart';
import 'media_format_utils.dart';

class _ComicPageEntry {
  const _ComicPageEntry({
    required this.name,
    this.archiveFile,
    this.rawBytes,
  });

  final String name;
  final ArchiveFile? archiveFile;
  final Uint8List? rawBytes;

  Uint8List readBytes() {
    if (rawBytes != null) return rawBytes!;
    return Uint8List.fromList(archiveFile!.content as List<int>);
  }
}

/// Universal comic archive & animated media reader:
/// - CBZ / ZIP
/// - CBT / TAR / TAR.GZ / TGZ / TAR.BZ2 / TAR.XZ / TAR.ZST
/// - CBR / RAR & CB7 / 7Z (magic-byte sniffing + native Android/Desktop extraction)
/// - Standalone static & animated images (GIF, Animated WebP, APNG, PNG, JPG, BMP, AVIF, HEIC)
class ComicArchiveBook {
  ComicArchiveBook._({
    required this.title,
    required List<_ComicPageEntry> entries,
  }) : _entries = List<_ComicPageEntry>.unmodifiable(entries);

  static const MethodChannel _archiveChannel =
      MethodChannel('com.luminaread/archive_extractor');

  final String title;
  final List<_ComicPageEntry> _entries;
  final Map<int, Uint8List> _lruCache = {};
  final Map<int, bool> _animatedCache = {};

  int get pageCount => _entries.length;

  String pageName(int index) => p.posix.basename(_entries[index].name);

  bool isPageAnimated(int index) {
    if (index < 0 || index >= _entries.length) return false;
    final cached = _animatedCache[index];
    if (cached != null) return cached;
    final bytes = pageBytes(index);
    final result = bytes != null && MediaFormatUtils.isAnimatedImageBytes(bytes);
    _animatedCache[index] = result;
    return result;
  }

  Uint8List? pageBytes(int index) {
    if (index < 0 || index >= _entries.length) return null;
    if (_lruCache.containsKey(index)) {
      final hit = _lruCache.remove(index)!;
      _lruCache[index] = hit;
      return hit;
    }

    final bytes = _entries[index].readBytes();
    _lruCache[index] = bytes;
    _animatedCache[index] = MediaFormatUtils.isAnimatedImageBytes(bytes);

    // Keep bounded memory footprint (max 16 decoded pages in memory)
    while (_lruCache.length > 16) {
      _lruCache.remove(_lruCache.keys.first);
    }
    return bytes;
  }

  static bool _isValidImagePath(String name) {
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
        final cover = images.isNotEmpty
            ? Uint8List.fromList(images.first.content as List<int>)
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
      final isAnim = cover != null && MediaFormatUtils.isAnimatedImageBytes(cover);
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
  }) {
    // 1. Standalone image or animated media (GIF / WebP / APNG / PNG / JPG / BMP / AVIF / HEIC)
    if (MediaFormatUtils.isLikelyImageBytes(bytes)) {
      final ext = MediaFormatUtils.detectImageExtension(bytes);
      return ComicArchiveBook._(
        title: fallbackTitle,
        entries: [
          _ComicPageEntry(name: '$fallbackTitle.$ext', rawBytes: bytes),
        ],
      );
    }

    // 2. Decode archive via magic bytes (handles misnamed .cbr/.cb7 that are actually ZIP/TAR!)
    final archive = _decodeArchiveByMagic(bytes);
    final images = archive.files.where(_isValidComicArchiveFile).toList();
    images.sort((a, b) => naturalCompare(a.name, b.name));
    return ComicArchiveBook._(
      title: fallbackTitle,
      entries: images
          .map((f) => _ComicPageEntry(name: f.name, archiveFile: f))
          .toList(),
    );
  }

  /// Full async parser that supports pure-Dart formats PLUS genuine `.cbr`/`.rar`
  /// and `.cb7`/`.7z` via Android native extractor or Desktop system `tar`/`7z`.
  static Future<ComicArchiveBook> parseFile(
    String filePath, {
    required String fallbackTitle,
  }) async {
    final file = File(filePath);
    final bytes = await file.readAsBytes();

    // Fast pure-Dart path for images, ZIP/CBZ, TAR/CBT/TGZ/TBZ2/TXZ/ZST
    if (MediaFormatUtils.isLikelyImageBytes(bytes) ||
        !_isNativeArchiveMagic(bytes)) {
      return compute(_parseBytesIsolateTask, (
        bytes: bytes,
        title: fallbackTitle,
      ));
    }

    // Native RAR / 7z extraction path
    if (!kIsWeb && Platform.isAndroid) {
      return _extractViaAndroidNative(filePath, fallbackTitle: fallbackTitle);
    }
    return _extractViaDesktopTool(filePath, fallbackTitle: fallbackTitle);
  }

  static bool _isNativeArchiveMagic(Uint8List bytes) {
    if (bytes.length < 7) return false;
    // RAR4 / RAR5: "Rar!"
    final isRar = bytes[0] == 0x52 &&
        bytes[1] == 0x61 &&
        bytes[2] == 0x72 &&
        bytes[3] == 0x21;
    // 7z: 37 7A BC AF 27 1C
    final is7z = bytes[0] == 0x37 &&
        bytes[1] == 0x7A &&
        bytes[2] == 0xBC &&
        bytes[3] == 0xAF &&
        bytes[4] == 0x27 &&
        bytes[5] == 0x1C;
    return isRar || is7z;
  }

  static Archive _decodeArchiveByMagic(Uint8List bytes) {
    if (bytes.length >= 4 &&
        bytes[0] == 0x50 &&
        bytes[1] == 0x4B &&
        (bytes[2] == 0x03 || bytes[2] == 0x05 || bytes[2] == 0x07)) {
      return ZipDecoder().decodeBytes(bytes);
    }
    // GZIP (.tgz / .tar.gz)
    if (bytes.length >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B) {
      final unpacked = GZipDecoder().decodeBytes(bytes);
      return TarDecoder().decodeBytes(unpacked);
    }
    // BZIP2 (.tbz2 / .tar.bz2)
    if (bytes.length >= 3 &&
        bytes[0] == 0x42 &&
        bytes[1] == 0x5A &&
        bytes[2] == 0x68) {
      final unpacked = BZip2Decoder().decodeBytes(bytes);
      return TarDecoder().decodeBytes(unpacked);
    }
    // XZ (.txz / .tar.xz)
    if (bytes.length >= 6 &&
        bytes[0] == 0xFD &&
        bytes[1] == 0x37 &&
        bytes[2] == 0x7A &&
        bytes[3] == 0x58 &&
        bytes[4] == 0x5A &&
        bytes[5] == 0x00) {
      final unpacked = XZDecoder().decodeBytes(bytes);
      return TarDecoder().decodeBytes(unpacked);
    }
    // ZSTD (.tar.zst)
    if (bytes.length >= 4 &&
        bytes[0] == 0x28 &&
        bytes[1] == 0xB5 &&
        bytes[2] == 0x2F &&
        bytes[3] == 0xFD) {
      final unpacked = ZstdDecoder().decodeBytes(bytes);
      return TarDecoder().decodeBytes(unpacked);
    }
    // Plain TAR (.cbt / .tar)
    if (bytes.length >= 265 &&
        bytes[257] == 0x75 &&
        bytes[258] == 0x73 &&
        bytes[259] == 0x74 &&
        bytes[260] == 0x61 &&
        bytes[261] == 0x72) {
      return TarDecoder().decodeBytes(bytes);
    }
    // Try ZIP then TAR as final fallback
    try {
      return ZipDecoder().decodeBytes(bytes);
    } catch (_) {
      return TarDecoder().decodeBytes(bytes);
    }
  }

  static Future<ComicArchiveBook> _extractViaAndroidNative(
    String filePath, {
    required String fallbackTitle,
  }) async {
    final tempDir = await Directory.systemTemp.createTemp('lumina_comic_');
    try {
      final rawPaths = await _archiveChannel.invokeListMethod<String>(
        'extractArchive',
        <String, dynamic>{
          'archivePath': filePath,
          'outputDir': tempDir.path,
        },
      );
      final paths = (rawPaths ?? const <String>[])
          .where(_isValidImagePath)
          .toList()
        ..sort(naturalCompare);
      final entries = <_ComicPageEntry>[];
      for (final imgPath in paths) {
        final f = File(imgPath);
        if (await f.exists()) {
          entries.add(
            _ComicPageEntry(
              name: p.relative(imgPath, from: tempDir.path),
              rawBytes: await f.readAsBytes(),
            ),
          );
        }
      }
      return ComicArchiveBook._(title: fallbackTitle, entries: entries);
    } finally {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  static Future<ComicArchiveBook> _extractViaDesktopTool(
    String filePath, {
    required String fallbackTitle,
  }) async {
    final tempDir = await Directory.systemTemp.createTemp('lumina_comic_');
    try {
      // Windows 10/11 built-in bsdtar (libarchive) natively extracts RAR4/RAR5 & 7z!
      var result = await Process.run('tar', ['-xf', filePath, '-C', tempDir.path]);
      if (result.exitCode != 0) {
        // Fallback to 7z CLI if installed (common on Windows/macOS)
        try {
          result = await Process.run('7z', ['x', '-y', '-o${tempDir.path}', filePath]);
        } catch (_) {}
      }
      if (result.exitCode != 0 && Platform.isMacOS) {
        try {
          result = await Process.run('unar', ['-q', '-o', tempDir.path, filePath]);
        } catch (_) {}
      }
      if (result.exitCode != 0) {
        throw FormatException(
          '无法解压该 RAR/7Z 漫画包（${result.stderr.toString().trim()}）。建议安装 7-Zip 或转换为 CBZ/CBT 格式。',
        );
      }

      final found = <File>[];
      await for (final entity in tempDir.list(recursive: true, followLinks: false)) {
        if (entity is File && _isValidImagePath(entity.path)) {
          found.add(entity);
        }
      }
      found.sort((a, b) => naturalCompare(a.path, b.path));
      final entries = <_ComicPageEntry>[];
      for (final f in found) {
        entries.add(
          _ComicPageEntry(
            name: p.relative(f.path, from: tempDir.path),
            rawBytes: await f.readAsBytes(),
          ),
        );
      }
      return ComicArchiveBook._(title: fallbackTitle, entries: entries);
    } finally {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// Natural sort so `page_2.jpg` comes before `page_10.jpg`.
  static int naturalCompare(String a, String b) {
    final tokenPattern = RegExp(r'(\d+|\D+)');
    final aTokens = tokenPattern.allMatches(a.toLowerCase()).toList();
    final bTokens = tokenPattern.allMatches(b.toLowerCase()).toList();
    final len = aTokens.length < bTokens.length ? aTokens.length : bTokens.length;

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

ComicArchiveBook _parseBytesIsolateTask(({Uint8List bytes, String title}) args) {
  return ComicArchiveBook.parse(args.bytes, fallbackTitle: args.title);
}
