import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

/// Thrown when a downloaded payload fails HTTP, MIME, size, truncation, or
/// structural book format validation (C · P2-01).
class InvalidBookPayloadException implements Exception {
  const InvalidBookPayloadException(this.message);

  final String message;

  @override
  String toString() => 'InvalidBookPayloadException: $message';
}

/// Validates downloaded book bytes before returning them to callers or writing
/// anything into the local library vault.
///
/// Shared across direct downloads, two-hop session downloads, and CDN fetches.
class BookPayloadValidator {
  const BookPayloadValidator._();

  /// Upper sanity bound (512 MB) preventing runaway/abnormal payload buffering.
  static const int defaultMaxBytes = 512 * 1024 * 1024;

  static const Set<String> _zipContainerExts = {'epub', 'cbz', 'docx', 'zip'};
  static const Set<String> _textExts = {'txt', 'md'};
  static const Set<String> _htmlExts = {'html', 'htm', 'xhtml'};

  /// Validates [bytes] combined with HTTP status, response headers, and
  /// expected format. Throws [InvalidBookPayloadException] on invalid payloads.
  static void validate({
    required Uint8List bytes,
    required int statusCode,
    String contentType = '',
    String? expectedExtension,
    String? contentDisposition,
    int? declaredContentLength,
    int maxBytes = defaultMaxBytes,
  }) {
    if (statusCode < 200 || statusCode >= 300 || statusCode == 204) {
      throw InvalidBookPayloadException('下载响应状态异常 (HTTP $statusCode)');
    }
    if (bytes.isEmpty) {
      throw const InvalidBookPayloadException('下载文件为空，已取消导入');
    }
    if (bytes.length > maxBytes) {
      throw InvalidBookPayloadException(
        '下载文件体积超出允许上限（${bytes.length} 字节）',
      );
    }
    if (declaredContentLength != null &&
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
            !_decodeTailSample(bytes).toLowerCase().contains('</fictionbook>')) {
          throw const InvalidBookPayloadException('FB2 文件结构不完整或格式不匹配');
        }
      case 'rtf':
        if (!lowerHead.startsWith(r'{\rtf') ||
            !_decodeTailSample(bytes).contains('}')) {
          throw const InvalidBookPayloadException('RTF 文件结构不完整或格式不匹配');
        }
      case 'cbt':
        if (bytes.length < 512) {
          throw const InvalidBookPayloadException('CBT 归档不完整或被截断');
        }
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
      archive = ZipDecoder().decodeBytes(bytes, verify: true);
    } catch (_) {
      throw InvalidBookPayloadException(
        '${ext.toUpperCase()} 归档解压校验失败，文件已损坏或截断',
      );
    }
    final files = archive.files.where((f) => f.isFile).toList(growable: false);
    if (files.isEmpty) {
      throw InvalidBookPayloadException('${ext.toUpperCase()} 归档不包含任何有效文件');
    }

    if (ext == 'epub') {
      final hasEpubStructure = files.any((f) {
        final name = f.name.toLowerCase();
        return name == 'meta-inf/container.xml' ||
            name == 'mimetype' ||
            name.endsWith('.opf') ||
            name.endsWith('.xhtml') ||
            name.endsWith('.html');
      });
      if (!hasEpubStructure) {
        throw const InvalidBookPayloadException('EPUB 归档缺少标准书籍结构');
      }
    } else if (ext == 'docx') {
      final hasDocxStructure = files.any((f) {
        final name = f.name.toLowerCase();
        return name == '[content_types].xml' || name == 'word/document.xml';
      });
      if (!hasDocxStructure) {
        throw const InvalidBookPayloadException('DOCX 归档缺少标准文档结构');
      }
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
      if (RegExp(
        r'^\{\s*"(success|error|message|msg|code|status|detail)"\s*:',
      ).hasMatch(lower)) {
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
