import 'dart:convert';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import '../../parsers/archive_entry_bytes.dart';
import '../../parsers/media_format_utils.dart';

/// Thrown when a downloaded payload fails HTTP, MIME, size, truncation, or
/// structural book format validation (C · P2-01).
class InvalidBookPayloadException implements Exception {
  const InvalidBookPayloadException(this.message);

  final String message;

  @override
  String toString() => 'InvalidBookPayloadException: $message';
}

class _PayloadValidationRequest {
  const _PayloadValidationRequest({
    required this.bytes,
    required this.statusCode,
    required this.contentType,
    required this.expectedExtension,
    required this.contentDisposition,
    required this.declaredContentLength,
    required this.contentRange,
    required this.contentEncoding,
    required this.maxBytes,
  });

  final Uint8List bytes;
  final int statusCode;
  final String contentType;
  final String? expectedExtension;
  final String? contentDisposition;
  final int? declaredContentLength;
  final String? contentRange;
  final String? contentEncoding;
  final int maxBytes;
}

void _validatePayloadIsolateEntry(_PayloadValidationRequest req) {
  BookPayloadValidator.validate(
    bytes: req.bytes,
    statusCode: req.statusCode,
    contentType: req.contentType,
    expectedExtension: req.expectedExtension,
    contentDisposition: req.contentDisposition,
    declaredContentLength: req.declaredContentLength,
    contentRange: req.contentRange,
    contentEncoding: req.contentEncoding,
    maxBytes: req.maxBytes,
  );
}

/// Validates downloaded book bytes before returning them to callers or writing
/// anything into the local library vault.
///
/// Shared across direct downloads, two-hop session downloads, and CDN fetches.
class BookPayloadValidator {
  const BookPayloadValidator._();

  /// Upper sanity bound (512 MB) preventing runaway/abnormal payload buffering.
  static const int defaultMaxBytes = 512 * 1024 * 1024;

  /// Payloads at or above 2 MiB are validated in a background isolate via
  /// [validateAsync] so UI animations and scroll frames remain uninterrupted.
  static const int isolateOffloadThresholdBytes = 2 * 1024 * 1024;

  /// Full-archive CRC verification threshold (4 MiB). Larger ZIP containers
  /// use lazy Central Directory parsing plus bounded structural/sample entry
  /// decompression to avoid multi-hundred-MB memory spikes.
  static const int _fullZipVerifyMaxBytes = 4 * 1024 * 1024;
  static const int _fullZipVerifyMaxUncompressedBytes = 32 * 1024 * 1024;
  static const int _maxXmlMetadataEntryBytes = 8 * 1024 * 1024;
  static const int _maxSampleMediaEntryBytes = 32 * 1024 * 1024;

  static const Set<String> _zipContainerExts = {'epub', 'cbz', 'docx', 'zip'};
  static const Set<String> _textExts = {'txt', 'md'};
  static const Set<String> _htmlExts = {'html', 'htm', 'xhtml'};
  static const Set<String> _comicImageExts = {
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.gif',
    '.bmp',
    '.avif',
    '.heic',
    '.heif',
  };

  /// Async wrapper that offloads large payloads (`>= 2 MiB`) to a background
  /// isolate while keeping small payloads zero-overhead inline.
  static Future<void> validateAsync({
    required Uint8List bytes,
    required int statusCode,
    String contentType = '',
    String? expectedExtension,
    String? contentDisposition,
    int? declaredContentLength,
    String? contentRange,
    String? contentEncoding,
    int maxBytes = defaultMaxBytes,
  }) async {
    // A tiny ZIP can expand to many MiB. Never inflate archives on the UI isolate.
    if (bytes.length >= isolateOffloadThresholdBytes ||
        _startsWithZipSignature(bytes)) {
      await compute(
        _validatePayloadIsolateEntry,
        _PayloadValidationRequest(
          bytes: bytes,
          statusCode: statusCode,
          contentType: contentType,
          expectedExtension: expectedExtension,
          contentDisposition: contentDisposition,
          declaredContentLength: declaredContentLength,
          contentRange: contentRange,
          contentEncoding: contentEncoding,
          maxBytes: maxBytes,
        ),
      );
      return;
    }
    validate(
      bytes: bytes,
      statusCode: statusCode,
      contentType: contentType,
      expectedExtension: expectedExtension,
      contentDisposition: contentDisposition,
      declaredContentLength: declaredContentLength,
      contentRange: contentRange,
      contentEncoding: contentEncoding,
      maxBytes: maxBytes,
    );
  }

  /// Validates [bytes] combined with HTTP status, response headers, and
  /// expected format. Throws [InvalidBookPayloadException] on invalid payloads.
  static void validate({
    required Uint8List bytes,
    required int statusCode,
    String contentType = '',
    String? expectedExtension,
    String? contentDisposition,
    int? declaredContentLength,
    String? contentRange,
    String? contentEncoding,
    int maxBytes = defaultMaxBytes,
  }) {
    if (statusCode == 206) {
      throw const InvalidBookPayloadException(
        '下载返回了分段响应 (HTTP 206 Partial Content)，非完整电子书文件',
      );
    }
    if (statusCode < 200 || statusCode >= 300 || statusCode == 204) {
      throw InvalidBookPayloadException('下载响应状态异常 (HTTP $statusCode)');
    }
    if (bytes.isEmpty) {
      throw const InvalidBookPayloadException('下载文件为空，已取消导入');
    }
    if (bytes.length > maxBytes) {
      throw InvalidBookPayloadException('下载文件体积超出允许上限（${bytes.length} 字节）');
    }

    final isCompressedTransfer = _hasTransportContentEncoding(contentEncoding);
    if (contentRange != null && contentRange.trim().isNotEmpty) {
      _validateContentRangeCompleteness(
        contentRange,
        actualBytes: bytes.length,
        isCompressedTransfer: isCompressedTransfer,
      );
    }
    if (!isCompressedTransfer &&
        declaredContentLength != null &&
        declaredContentLength > 0 &&
        bytes.length < declaredContentLength) {
      throw InvalidBookPayloadException(
        '下载文件不完整或被截断（实际 ${bytes.length} 字节，预期 $declaredContentLength 字节）',
      );
    }

    final mime = contentType.split(';').first.trim().toLowerCase();
    final inferredExt = _resolveEffectiveExtension(
      expectedExtension: expectedExtension,
      contentDisposition: contentDisposition,
      mime: mime,
    );

    // 1. Always reject JSON error responses (both by MIME and body sniff).
    if (mime == 'application/json' ||
        mime == 'text/json' ||
        mime.endsWith('+json')) {
      throw const InvalidBookPayloadException('下载返回了 JSON 响应而非电子书文件');
    }

    final headSample = _decodeHeadSample(bytes, maxBytes: 4096);
    final trimmedHead = headSample.trimLeft();
    final lowerHead = trimmedHead.toLowerCase();

    if (_looksLikeJsonPayload(trimmedHead)) {
      throw const InvalidBookPayloadException('下载内容为 JSON 错误数据，非有效电子书');
    }

    // 2. Reject HTML / login walls (including disguised binary MIME!).
    final expectsHtml = inferredExt != null && _htmlExts.contains(inferredExt);
    if (!expectsHtml) {
      if (mime == 'text/html' || mime == 'application/xhtml+xml') {
        throw const InvalidBookPayloadException(
          '服务端返回了 HTML 页面（可能未登录或会话已失效），非电子书文件',
        );
      }
      if (_looksLikeHtmlDocument(lowerHead)) {
        throw const InvalidBookPayloadException(
          '下载内容实为 HTML 网页或登录页（即使 MIME 伪装为文件），已拒绝导入',
        );
      }
    } else {
      if (bytes.length < 32 || _looksLikeLoginOrChallengeWall(lowerHead)) {
        throw const InvalidBookPayloadException('HTML 下载内容为登录拦截页或无效空页');
      }
    }

    // 3. Reject S3/CDN XML error documents (while allowing valid FB2 XML).
    if (_looksLikeErrorXml(lowerHead)) {
      throw const InvalidBookPayloadException('服务端返回了 XML 错误响应，非电子书文件');
    }

    // 4. Format-specific structural validation.
    if (inferredExt != null) {
      _validateKnownFormat(
        ext: inferredExt,
        bytes: bytes,
        lowerHead: lowerHead,
      );
      return;
    }

    // 5. No explicit extension or recognizable MIME: sniff binary magic or
    //    require genuine plain text; never accept arbitrary tiny/corrupt bytes.
    _validateSniffedUnknownFormat(
      bytes: bytes,
      mime: mime,
      lowerHead: lowerHead,
    );
  }

  static String? _resolveEffectiveExtension({
    String? expectedExtension,
    String? contentDisposition,
    required String mime,
  }) {
    final normalizedExpected = _normalizeExt(expectedExtension);
    if (normalizedExpected != null) return normalizedExpected;

    if (contentDisposition != null && contentDisposition.trim().isNotEmpty) {
      final m = RegExp(
        r'''filename\*?=(?:UTF-8''|")?([^";\r\n]+)''',
        caseSensitive: false,
      ).firstMatch(contentDisposition);
      final filename = m?.group(1)?.trim();
      if (filename != null && filename.contains('.')) {
        final dotExt = _normalizeExt(filename.split('.').last);
        if (dotExt != null) return dotExt;
      }
    }

    switch (mime) {
      case 'application/epub+zip':
        return 'epub';
      case 'application/pdf':
        return 'pdf';
      case 'application/x-mobipocket-ebook':
      case 'application/vnd.amazon.ebook':
        return 'mobi';
      case 'application/vnd.openxmlformats-officedocument.wordprocessingml.document':
        return 'docx';
      case 'application/vnd.comicbook+zip':
      case 'application/x-cbz':
        return 'cbz';
      case 'application/vnd.comicbook-rar':
      case 'application/x-cbr':
        return 'cbr';
      case 'application/x-7z-compressed':
        return 'cb7';
      case 'application/x-fictionbook+xml':
        return 'fb2';
      case 'application/rtf':
      case 'text/rtf':
        return 'rtf';
      case 'text/plain':
        return 'txt';
      case 'text/markdown':
        return 'md';
      case 'application/zip':
        return 'zip';
    }
    return null;
  }

  static String? _normalizeExt(String? raw) {
    if (raw == null) return null;
    final clean = raw.trim().toLowerCase().replaceAll('.', '');
    if (clean.isEmpty) return null;
    const known = {
      'epub',
      'pdf',
      'mobi',
      'azw',
      'azw3',
      'docx',
      'cbz',
      'cbr',
      'cb7',
      'cbt',
      'zip',
      'fb2',
      'rtf',
      'txt',
      'md',
      'html',
      'htm',
      'xhtml',
    };
    return known.contains(clean) ? clean : null;
  }

  static void _validateKnownFormat({
    required String ext,
    required Uint8List bytes,
    required String lowerHead,
  }) {
    if (_zipContainerExts.contains(ext)) {
      _validateZipArchive(bytes, ext: ext);
      return;
    }
    switch (ext) {
      case 'pdf':
        _validatePdf(bytes);
      case 'mobi':
      case 'azw':
      case 'azw3':
        _validateMobi(bytes);
      case 'cbr':
        _validateRar(bytes);
      case 'cb7':
        _validateSevenZip(bytes);
      case 'fb2':
        if (!lowerHead.contains('<fictionbook') ||
            !_decodeTailSample(bytes)
                .toLowerCase()
                .contains('</fictionbook>')) {
          throw const InvalidBookPayloadException('FB2 文件结构不完整或格式不匹配');
        }
      case 'rtf':
        if (!lowerHead.startsWith(r'{\rtf') ||
            !_decodeTailSample(bytes).contains('}')) {
          throw const InvalidBookPayloadException('RTF 文件结构不完整或格式不匹配');
        }
      case 'cbt':
        _validateTar(bytes);
      default:
        if (_textExts.contains(ext)) {
          _validateTextContent(bytes);
        }
    }
  }

  static void _validateSniffedUnknownFormat({
    required Uint8List bytes,
    required String mime,
    required String lowerHead,
  }) {
    if (_startsWithZipSignature(bytes)) {
      _validateZipArchive(bytes, ext: 'zip');
      return;
    }
    if (_hasPdfMagic(bytes)) {
      _validatePdf(bytes);
      return;
    }
    if (_hasMobiMagic(bytes)) {
      _validateMobi(bytes);
      return;
    }
    if (_hasRarMagic(bytes)) {
      _validateRar(bytes);
      return;
    }
    if (_hasSevenZipMagic(bytes)) {
      _validateSevenZip(bytes);
      return;
    }
    if (lowerHead.startsWith(r'{\rtf')) {
      if (!_decodeTailSample(bytes).contains('}')) {
        throw const InvalidBookPayloadException('RTF 文件不完整或被截断');
      }
      return;
    }
    if (lowerHead.contains('<fictionbook')) {
      if (!_decodeTailSample(bytes).toLowerCase().contains('</fictionbook>')) {
        throw const InvalidBookPayloadException('FB2 文件不完整或被截断');
      }
      return;
    }
    if (mime == 'text/plain' || mime == 'text/markdown') {
      _validateTextContent(bytes);
      return;
    }
    throw const InvalidBookPayloadException('下载内容无法识别为有效的电子书格式');
  }

  static bool _hasTransportContentEncoding(String? contentEncoding) {
    if (contentEncoding == null || contentEncoding.trim().isEmpty) return false;
    final encodings = contentEncoding
        .toLowerCase()
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty && e != 'identity');
    return encodings.isNotEmpty;
  }

  static void _validateContentRangeCompleteness(
    String rawHeader, {
    required int actualBytes,
    required bool isCompressedTransfer,
  }) {
    final trimmed = rawHeader.trim();
    final match = RegExp(
      r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (match == null) {
      throw InvalidBookPayloadException(
        '下载响应包含异常 Content-Range 头（$trimmed），拒绝视为完整文件',
      );
    }
    final start = int.tryParse(match.group(1) ?? '');
    final end = int.tryParse(match.group(2) ?? '');
    final totalStr = match.group(3) ?? '*';
    final total = totalStr == '*' ? null : int.tryParse(totalStr);
    if (start == null ||
        end == null ||
        total == null ||
        start != 0 ||
        total <= 0 ||
        end + 1 != total ||
        (!isCompressedTransfer && actualBytes != total)) {
      throw InvalidBookPayloadException(
        '下载响应为残缺分段内容（Content-Range: $trimmed），已拒绝导入',
      );
    }
  }

  static void _validateZipArchive(Uint8List bytes, {required String ext}) {
    if (!_startsWithZipSignature(bytes) || bytes.length < 22) {
      throw InvalidBookPayloadException(
        '${ext.toUpperCase()} 文件头损坏或被截断（非完整 ZIP 容器）',
      );
    }
    if (!_containsZipEocd(bytes)) {
      throw InvalidBookPayloadException(
        '${ext.toUpperCase()} 归档缺少结束目录记录，文件已截断',
      );
    }

    late final Archive archive;
    try {
      final input = InputMemoryStream(bytes);
      archive = ZipDecoder().decodeStream(input);
    } catch (_) {
      throw InvalidBookPayloadException(
        '${ext.toUpperCase()} 归档目录解析失败，文件已损坏或截断',
      );
    }

    final files = archive.files.where((f) => f.isFile).toList(growable: false);
    if (files.isEmpty) {
      throw InvalidBookPayloadException('${ext.toUpperCase()} 归档不包含任何有效文件');
    }

    final fileMap = <String, ArchiveFile>{};
    var totalDeclaredUncompressed = 0;
    for (final f in files) {
      final normalized = _normalizeZipPath(f.name);
      if (normalized == null) {
        throw InvalidBookPayloadException(
          '${ext.toUpperCase()} 归档包含非法越界路径：${f.name}',
        );
      }
      totalDeclaredUncompressed += f.size;
      fileMap[normalized.toLowerCase()] = f;
    }

    // For small archives (<= 4 MiB compressed and <= 32 MiB uncompressed),
    // verify full ZIP CRC32 integrity to catch even single-bit corruption.
    if (bytes.length <= _fullZipVerifyMaxBytes &&
        totalDeclaredUncompressed <= _fullZipVerifyMaxUncompressedBytes) {
      try {
        ZipDecoder().decodeBytes(bytes, verify: true);
      } catch (_) {
        throw InvalidBookPayloadException(
          '${ext.toUpperCase()} 归档解压校验失败，文件已损坏或截断',
        );
      }
    }

    switch (ext) {
      case 'epub':
        _validateEpubStructure(fileMap);
      case 'docx':
        _validateDocxStructure(fileMap);
      case 'cbz':
        _validateCbzStructure(files);
      default:
        // Generic ZIP: ensure at least first & last entries decompress cleanly.
        _readBoundedZipEntry(
          files.first,
          maxBytes: _maxSampleMediaEntryBytes,
          label: 'ZIP 首文件',
        );
        if (files.length > 1) {
          _readBoundedZipEntry(
            files.last,
            maxBytes: _maxSampleMediaEntryBytes,
            label: 'ZIP 末文件',
          );
        }
    }
  }

  static void _validateEpubStructure(Map<String, ArchiveFile> fileMap) {
    final mimetypeEntry = fileMap['mimetype'];
    if (mimetypeEntry != null) {
      if (mimetypeEntry.size > 256) {
        throw const InvalidBookPayloadException('EPUB mimetype 声明异常');
      }
      final mimeBytes = _readBoundedZipEntry(
        mimetypeEntry,
        maxBytes: 256,
        label: 'EPUB mimetype',
      );
      final declared = utf8.decode(mimeBytes, allowMalformed: true).trim();
      if (declared != 'application/epub+zip') {
        throw const InvalidBookPayloadException('EPUB mimetype 标识无效');
      }
    }

    final containerEntry = fileMap['meta-inf/container.xml'];
    if (containerEntry == null) {
      throw const InvalidBookPayloadException(
        'EPUB 缺少 META-INF/container.xml 容器清单，拒绝导入伪装归档',
      );
    }
    final containerBytes = _readBoundedZipEntry(
      containerEntry,
      maxBytes: 1024 * 1024,
      label: 'META-INF/container.xml',
    );
    late final XmlDocument containerXml;
    try {
      containerXml = XmlDocument.parse(
        utf8.decode(containerBytes, allowMalformed: false),
      );
    } catch (_) {
      throw const InvalidBookPayloadException(
        'EPUB META-INF/container.xml XML 结构损坏',
      );
    }

    String? rawOpfPath;
    for (final el in containerXml.descendants.whereType<XmlElement>()) {
      if (el.name.local.toLowerCase() != 'rootfile') continue;
      final fullPath = el.getAttribute('full-path')?.trim() ?? '';
      if (fullPath.isEmpty) continue;
      final mediaType = el.getAttribute('media-type')?.trim().toLowerCase();
      if (mediaType == 'application/oebps-package+xml') {
        rawOpfPath = fullPath;
        break;
      }
      rawOpfPath ??= fullPath;
    }
    if (rawOpfPath == null || rawOpfPath.isEmpty) {
      throw const InvalidBookPayloadException(
        'EPUB container.xml 缺少有效的 rootfile full-path 指向',
      );
    }

    String decodedOpfPath;
    try {
      decodedOpfPath = Uri.decodeFull(rawOpfPath);
    } catch (_) {
      decodedOpfPath = rawOpfPath;
    }
    final normalizedOpfPath = _normalizeZipPath(decodedOpfPath);
    if (normalizedOpfPath == null) {
      throw const InvalidBookPayloadException('EPUB OPF 路径包含非法越界段');
    }

    final opfEntry = fileMap[normalizedOpfPath.toLowerCase()];
    if (opfEntry == null) {
      throw const InvalidBookPayloadException(
        'EPUB 缺少 container.xml 指向的 OPF 清单文件',
      );
    }
    final opfBytes = _readBoundedZipEntry(
      opfEntry,
      maxBytes: _maxXmlMetadataEntryBytes,
      label: 'OPF 清单',
    );
    late final XmlDocument opfXml;
    try {
      opfXml = XmlDocument.parse(utf8.decode(opfBytes, allowMalformed: true));
    } catch (_) {
      throw const InvalidBookPayloadException('EPUB OPF 清单 XML 解析失败');
    }
    if (opfXml.rootElement.name.local.toLowerCase() != 'package') {
      throw const InvalidBookPayloadException('EPUB OPF 根节点不是有效的 package 定义');
    }

    final manifest = <String, String>{};
    for (final item in opfXml.descendants.whereType<XmlElement>()) {
      if (item.name.local.toLowerCase() != 'item') continue;
      final id = item.getAttribute('id')?.trim();
      final href = item.getAttribute('href')?.trim();
      if (id == null || id.isEmpty || href == null || href.isEmpty) continue;
      manifest[id] = href;
    }
    if (manifest.isEmpty) {
      throw const InvalidBookPayloadException('EPUB OPF 清单缺少有效 manifest 资源项');
    }

    final opfDir = p.posix.dirname(normalizedOpfPath);
    final checked = <ArchiveFile>{};
    var chapterBytes = 0;
    for (final ref in opfXml.descendants.whereType<XmlElement>()) {
      if (ref.name.local.toLowerCase() != 'itemref') continue;
      final href = manifest[ref.getAttribute('idref')?.trim()];
      final clean = href?.split('#').first.split('?').first.trim() ?? '';
      String decoded;
      try {
        decoded = Uri.decodeFull(clean);
      } on FormatException {
        decoded = clean;
      }
      final path = _resolveRelativeZipPath(opfDir, decoded);
      final entry = path == null ? null : fileMap[path.toLowerCase()];
      if (entry == null) {
        if (ref.getAttribute('linear')?.toLowerCase() == 'no') continue;
        throw const InvalidBookPayloadException('EPUB 阅读顺序引用的章节缺失');
      }
      if (!checked.add(entry)) continue;
      chapterBytes += entry.size;
      if (chapterBytes > defaultMaxBytes) {
        throw const InvalidBookPayloadException('EPUB 正文解压总量超过安全上限');
      }
      final data = _readBoundedZipEntry(
        entry,
        maxBytes: _maxSampleMediaEntryBytes,
        label: 'EPUB 章节',
      );
      // Do not build a DOM for a large chapter. Check the actual document
      // envelope, tolerating legacy HTML, XML declarations and UTF-16 markup.
      final head = _decodeHeadSample(data).replaceAll('\u0000', '');
      final tail = _decodeTailSample(data).replaceAll('\u0000', '');
      final root = _chapterRoot.firstMatch(head)?.group(1)?.toLowerCase();
      if (root == null || !tail.toLowerCase().contains('</$root>')) {
        throw const InvalidBookPayloadException('EPUB 章节不是完整的 HTML 或 SVG 文档');
      }
    }
    if (checked.isEmpty) {
      throw const InvalidBookPayloadException('EPUB 阅读顺序中没有可读章节');
    }
  }

  static final _chapterRoot = RegExp(
    r'<((?:[\w.-]+:)?(?:html|svg))(?=[\s>])',
    caseSensitive: false,
  );

  static void _validateDocxStructure(Map<String, ArchiveFile> fileMap) {
    final contentTypes = fileMap['[content_types].xml'];
    final document = fileMap['word/document.xml'];
    if (contentTypes == null || document == null) {
      throw const InvalidBookPayloadException(
        'DOCX 归档缺少必需的 [Content_Types].xml 或 word/document.xml 结构',
      );
    }
    try {
      final ctBytes = _readBoundedZipEntry(
        contentTypes,
        maxBytes: _maxXmlMetadataEntryBytes,
        label: 'DOCX [Content_Types].xml',
      );
      final ctDoc = XmlDocument.parse(
        utf8.decode(ctBytes, allowMalformed: false),
      );
      if (ctDoc.rootElement.name.local.toLowerCase() != 'types') {
        throw const FormatException('invalid content types root');
      }
      final docBytes = _readBoundedZipEntry(
        document,
        maxBytes: _maxXmlMetadataEntryBytes,
        label: 'DOCX word/document.xml',
      );
      final xmlDoc = XmlDocument.parse(
        utf8.decode(docBytes, allowMalformed: true),
      );
      if (xmlDoc.rootElement.name.local.toLowerCase() != 'document') {
        throw const FormatException('invalid document root');
      }
    } on InvalidBookPayloadException {
      rethrow;
    } catch (_) {
      throw const InvalidBookPayloadException('DOCX 核心 XML 文档解析失败');
    }
  }

  static void _validateCbzStructure(List<ArchiveFile> files) {
    final imageEntries = files
        .where((f) {
          final lower = f.name.replaceAll('\\', '/').toLowerCase();
          if (lower.startsWith('__macosx/') ||
              lower.contains('/__macosx/') ||
              p.posix.basename(lower).startsWith('._')) {
            return false;
          }
          final ext = p.posix.extension(lower);
          return _comicImageExts.contains(ext);
        })
        .toList(growable: false);

    if (imageEntries.isEmpty) {
      throw const InvalidBookPayloadException('CBZ 归档不包含任何可识别的漫画图片文件');
    }

    final firstBytes = _readBoundedZipEntry(
      imageEntries.first,
      maxBytes: _maxSampleMediaEntryBytes,
      label: 'CBZ 首页图片',
    );
    if (!MediaFormatUtils.isLikelyImageBytes(firstBytes)) {
      throw const InvalidBookPayloadException('CBZ 首页图片数据损坏或非有效图片格式');
    }
    if (imageEntries.length > 1) {
      final lastBytes = _readBoundedZipEntry(
        imageEntries.last,
        maxBytes: _maxSampleMediaEntryBytes,
        label: 'CBZ 末页图片',
      );
      if (!MediaFormatUtils.isLikelyImageBytes(lastBytes)) {
        throw const InvalidBookPayloadException('CBZ 末页图片数据损坏或非有效图片格式');
      }
    }
  }

  static Uint8List _readBoundedZipEntry(
    ArchiveFile entry, {
    required int maxBytes,
    required String label,
  }) {
    if (entry.size > maxBytes) {
      throw InvalidBookPayloadException('$label 单项解压体积超过安全上限');
    }
    late final Uint8List data;
    try {
      data = readEntryBytes(entry);
    } catch (_) {
      throw InvalidBookPayloadException('$label 解压失败，归档已损坏或截断');
    }
    if (data.length > maxBytes) {
      throw InvalidBookPayloadException('$label 实际解压体积超过安全上限');
    }
    if (entry.crc32 != 0 && getCrc32(data) != entry.crc32) {
      throw InvalidBookPayloadException('$label CRC32 校验不匹配，归档数据已损坏');
    }
    return data;
  }

  static String? _normalizeZipPath(String rawPath) {
    final replaced = rawPath.replaceAll('\\', '/').trim();
    if (replaced.isEmpty || replaced.startsWith('/')) return null;
    if (RegExp(r'^[a-zA-Z]:').hasMatch(replaced)) return null;
    final parts = <String>[];
    for (final seg in replaced.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') return null;
      parts.add(seg);
    }
    if (parts.isEmpty) return null;
    return parts.join('/');
  }

  static String? _resolveRelativeZipPath(String baseDir, String relativeHref) {
    final cleaned = relativeHref.replaceAll('\\', '/').trim();
    if (cleaned.isEmpty) return null;
    final joined = (baseDir.isEmpty || baseDir == '.')
        ? cleaned
        : p.posix.normalize(p.posix.join(baseDir, cleaned));
    return _normalizeZipPath(joined);
  }

  static void _validateTar(Uint8List bytes) {
    if (bytes.length < 512) {
      throw const InvalidBookPayloadException('CBT/TAR 归档不完整或被截断');
    }
    var anyNonZero = false;
    for (var i = 0; i < 512; i++) {
      if (bytes[i] != 0) {
        anyNonZero = true;
        break;
      }
    }
    if (!anyNonZero) {
      throw const InvalidBookPayloadException('CBT/TAR 首块为空，非有效 TAR 归档');
    }

    // Parse octal checksum stored at bytes [148..156].
    final rawChecksumField = String.fromCharCodes(
      bytes.sublist(148, 156).takeWhile((b) => b != 0),
    ).trim();
    final storedChecksum = int.tryParse(rawChecksumField, radix: 8);
    if (storedChecksum == null) {
      throw const InvalidBookPayloadException('CBT/TAR 头部校验和格式无效');
    }

    var unsignedSum = 0;
    var signedSum = 0;
    for (var i = 0; i < 512; i++) {
      final b = (i >= 148 && i < 156) ? 0x20 : bytes[i];
      unsignedSum += b;
      signedSum += b >= 128 ? b - 256 : b;
    }
    if (storedChecksum != unsignedSum && storedChecksum != signedSum) {
      throw const InvalidBookPayloadException('CBT/TAR 头部校验和不匹配，非有效 TAR 容器');
    }

    // Require a non-empty valid filename in [0..100].
    final nameBytes = bytes.sublist(0, 100).takeWhile((b) => b != 0).toList();
    if (nameBytes.isEmpty) {
      throw const InvalidBookPayloadException('CBT/TAR 归档首项缺少有效文件名');
    }
  }

  static void _validatePdf(Uint8List bytes) {
    if (bytes.length < 64 || !_hasPdfMagic(bytes)) {
      throw const InvalidBookPayloadException('PDF 文件头无效或体积过小');
    }
    final tail = _decodeTailSample(bytes, maxBytes: 2048);
    if (!tail.contains('%%EOF')) {
      throw const InvalidBookPayloadException('PDF 缺少 %%EOF 尾标记，文件已截断');
    }
  }

  static void _validateMobi(Uint8List bytes) {
    if (bytes.length < 78 || !_hasMobiMagic(bytes)) {
      throw const InvalidBookPayloadException('MOBI/AZW 文件头校验失败');
    }
  }

  static void _validateRar(Uint8List bytes) {
    if (bytes.length < 20 || !_hasRarMagic(bytes)) {
      throw const InvalidBookPayloadException('CBR/RAR 文件头无效或被截断');
    }
  }

  static void _validateSevenZip(Uint8List bytes) {
    if (bytes.length < 32 || !_hasSevenZipMagic(bytes)) {
      throw const InvalidBookPayloadException('CB7/7z 文件头无效或被截断');
    }
  }

  static void _validateTextContent(Uint8List bytes) {
    final sampleLen = bytes.length < 4096 ? bytes.length : 4096;
    var nulCount = 0;
    for (var i = 0; i < sampleLen; i++) {
      if (bytes[i] == 0) nulCount++;
    }
    if (nulCount > sampleLen ~/ 10 && nulCount > 4) {
      throw const InvalidBookPayloadException('文本文件包含异常二进制数据');
    }
    final text = utf8.decode(bytes.take(4096).toList(), allowMalformed: true);
    if (text.trim().isEmpty) {
      throw const InvalidBookPayloadException('文本电子书内容为空');
    }
  }

  static bool _startsWithZipSignature(Uint8List bytes) {
    if (bytes.length < 4) return false;
    return bytes[0] == 0x50 &&
        bytes[1] == 0x4B &&
        ((bytes[2] == 0x03 && bytes[3] == 0x04) ||
            (bytes[2] == 0x05 && bytes[3] == 0x06) ||
            (bytes[2] == 0x07 && bytes[3] == 0x08));
  }

  static bool _containsZipEocd(Uint8List bytes) {
    final start = bytes.length > 65557 ? bytes.length - 65557 : 0;
    for (var i = bytes.length - 22; i >= start; i--) {
      if (bytes[i] == 0x50 &&
          bytes[i + 1] == 0x4B &&
          bytes[i + 2] == 0x05 &&
          bytes[i + 3] == 0x06) {
        return true;
      }
    }
    return false;
  }

  static bool _hasPdfMagic(Uint8List bytes) {
    final limit = bytes.length < 1024 ? bytes.length : 1024;
    for (var i = 0; i + 5 <= limit; i++) {
      if (bytes[i] == 0x25 &&
          bytes[i + 1] == 0x50 &&
          bytes[i + 2] == 0x44 &&
          bytes[i + 3] == 0x46 &&
          bytes[i + 4] == 0x2D) {
        return true;
      }
    }
    return false;
  }

  static bool _hasMobiMagic(Uint8List bytes) {
    if (bytes.length < 68) return false;
    final tag = String.fromCharCodes(bytes.sublist(60, 68));
    return tag == 'BOOKMOBI' || tag == 'TEXtREAd';
  }

  static bool _hasRarMagic(Uint8List bytes) {
    if (bytes.length < 7) return false;
    return bytes[0] == 0x52 &&
        bytes[1] == 0x61 &&
        bytes[2] == 0x72 &&
        bytes[3] == 0x21 &&
        bytes[4] == 0x1A &&
        bytes[5] == 0x07;
  }

  static bool _hasSevenZipMagic(Uint8List bytes) {
    if (bytes.length < 6) return false;
    return bytes[0] == 0x37 &&
        bytes[1] == 0x7A &&
        bytes[2] == 0xBC &&
        bytes[3] == 0xAF &&
        bytes[4] == 0x27 &&
        bytes[5] == 0x1C;
  }

  static String _decodeHeadSample(Uint8List bytes, {int maxBytes = 4096}) {
    final len = bytes.length < maxBytes ? bytes.length : maxBytes;
    return utf8.decode(bytes.sublist(0, len), allowMalformed: true);
  }

  static String _decodeTailSample(Uint8List bytes, {int maxBytes = 2048}) {
    final start = bytes.length > maxBytes ? bytes.length - maxBytes : 0;
    return utf8.decode(bytes.sublist(start), allowMalformed: true);
  }

  static bool _looksLikeJsonPayload(String trimmedHead) {
    if (!trimmedHead.startsWith('{') && !trimmedHead.startsWith('[')) {
      return false;
    }
    try {
      final decoded = jsonDecode(trimmedHead);
      if (decoded is Map || decoded is List) return true;
    } catch (_) {
      // Truncated JSON error response starting with `{"success":` or `{"error":`
      final lower = trimmedHead.toLowerCase();
      if (RegExp(r'^\{\s*"(success|error|message|msg|code|status|detail)"\s*:')
          .hasMatch(lower)) {
        return true;
      }
    }
    return false;
  }

  static bool _looksLikeHtmlDocument(String lowerHead) {
    if (lowerHead.startsWith('<!doctype html') ||
        lowerHead.startsWith('<html') ||
        lowerHead.startsWith('<head') ||
        lowerHead.startsWith('<body') ||
        lowerHead.startsWith('<script') ||
        lowerHead.startsWith('<title')) {
      return true;
    }
    return _looksLikeLoginOrChallengeWall(lowerHead);
  }

  static bool _looksLikeLoginOrChallengeWall(String lowerHead) {
    return lowerHead.contains('type="password"') ||
        lowerHead.contains("type='password'") ||
        lowerHead.contains('<title>login') ||
        lowerHead.contains('<title>sign in') ||
        lowerHead.contains('please sign in') ||
        lowerHead.contains('cf-browser-verification') ||
        lowerHead.contains('just a moment...') ||
        (lowerHead.contains('<html') &&
            (lowerHead.contains('access denied') ||
                lowerHead.contains('请先登录') ||
                lowerHead.contains('用户登录')));
  }

  static bool _looksLikeErrorXml(String lowerHead) {
    if (!lowerHead.startsWith('<?xml') && !lowerHead.startsWith('<error')) {
      return false;
    }
    if (lowerHead.contains('<fictionbook')) return false;
    return lowerHead.contains('<error>') ||
        lowerHead.contains('accessdenied') ||
        lowerHead.contains('expiredtoken') ||
        (lowerHead.contains('<code>') && lowerHead.contains('<message>'));
  }
}
