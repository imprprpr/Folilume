import 'dart:convert';
import 'dart:typed_data';
import 'package:charset/charset.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'book_content.dart';
import 'media_format_utils.dart';
import 'txt_fb2_parser.dart';

/// Pure-Dart Kindle MOBI / AZW / AZW3 / KF8 / PRC e-book parser.
/// Supports:
/// - Uncompressed PalmDOC (compression = 1)
/// - PalmDOC LZ77 decompression (compression = 2) with trailing multibyte stripping
/// - HUFF/CDIC decompression (compression = 17480)
/// - EXTH metadata (Title, Author, Cover Offset) & embedded image records
class MobiAzwParser {
  const MobiAzwParser._();

  static ParsedMetadata extractMetadata(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    try {
      final header = _parseHeader(bytes);
      final cover = _extractCoverImage(bytes, header);
      return ParsedMetadata(
        title: header.title.isEmpty ? fallbackTitle : header.title,
        author: header.author.isEmpty ? 'Kindle 电子书' : header.author,
        coverBytes: cover,
        coverExtension:
            cover != null ? MediaFormatUtils.detectImageExtension(cover) : 'jpg',
      );
    } catch (_) {
      return ParsedMetadata(title: fallbackTitle, author: 'Kindle 电子书');
    }
  }

  static ParsedReflowableBook parse(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    final header = _parseHeader(bytes);
    if (header.encryptionType != 0) {
      throw const FormatException(
        '该 Kindle 电子书包含 DRM 加密保护，请先移除 DRM 后再导入阅读。',
      );
    }

    final textBytes = _extractDecompressedText(bytes, header);
    final rawHtml = _decodeMobiText(textBytes, header.textEncoding);
    final coverBytes = _extractCoverImage(bytes, header);
    final imageRecords = _collectImageRecords(bytes, header);

    final chapters = _buildChapters(
      rawHtml: rawHtml,
      imageRecords: imageRecords,
      fallbackTitle: header.title.isEmpty ? fallbackTitle : header.title,
    );

    return ParsedReflowableBook(
      title: header.title.isEmpty ? fallbackTitle : header.title,
      author: header.author.isEmpty ? 'Kindle 电子书' : header.author,
      chapters: chapters,
      coverBytes: coverBytes,
    );
  }

  static _MobiHeaderInfo _parseHeader(Uint8List bytes) {
    if (bytes.length < 86) {
      throw const FormatException('MOBI/AZW 文件头不完整');
    }
    final bd = ByteData.sublistView(bytes);
    final rawDbName = bytes.sublist(0, 32);
    final nulIdx = rawDbName.indexOf(0);
    final dbName = utf8
        .decode(nulIdx >= 0 ? rawDbName.sublist(0, nulIdx) : rawDbName,
            allowMalformed: true)
        .replaceAll('_', ' ')
        .trim();

    final recordCount = bd.getUint16(76, Endian.big);
    if (recordCount < 2 || bytes.length < 78 + recordCount * 8) {
      throw const FormatException('MOBI/AZW 记录表损坏');
    }

    final offsets = <int>[];
    for (int i = 0; i < recordCount; i++) {
      offsets.add(bd.getUint32(78 + i * 8, Endian.big));
    }

    Uint8List recordSlice(int index) {
      final start = offsets[index];
      final end = index + 1 < offsets.length ? offsets[index + 1] : bytes.length;
      if (start < 0 || start >= bytes.length || end <= start) {
        return Uint8List(0);
      }
      return bytes.sublist(start, end.clamp(start, bytes.length));
    }

    final rec0 = recordSlice(0);
    if (rec0.length < 16) {
      throw const FormatException('PalmDOC 记录头无效');
    }
    final r0 = ByteData.sublistView(rec0);
    final compression = r0.getUint16(0, Endian.big);
    final textRecordCount = r0.getUint16(8, Endian.big);
    final encryptionType = r0.getUint16(12, Endian.big);

    int textEncoding = 65001;
    int firstImageIndex = -1;
    int huffRecordOffset = -1;
    int huffRecordCount = 0;
    int extraDataFlags = 0;
    String title = dbName;
    String author = '';
    int? coverOffset;
    int? thumbOffset;

    if (rec0.length >= 24 &&
        rec0[16] == 0x4D &&
        rec0[17] == 0x4F &&
        rec0[18] == 0x42 &&
        rec0[19] == 0x49) {
      final mobiHeaderLen = r0.getUint32(20, Endian.big);
      if (rec0.length >= 32) {
        textEncoding = r0.getUint32(28, Endian.big);
      }
      if (rec0.length >= 92) {
        final fullNameOffset = r0.getUint32(84, Endian.big);
        final fullNameLen = r0.getUint32(88, Endian.big);
        if (fullNameOffset > 0 &&
            fullNameLen > 0 &&
            fullNameOffset + fullNameLen <= rec0.length) {
          final parsed = _decodeMobiText(
            rec0.sublist(fullNameOffset, fullNameOffset + fullNameLen),
            textEncoding,
          ).trim();
          if (parsed.isNotEmpty) title = parsed;
        }
      }
      if (rec0.length >= 112) {
        firstImageIndex = r0.getUint32(108, Endian.big);
      }
      if (rec0.length >= 120) {
        huffRecordOffset = r0.getUint32(112, Endian.big);
        huffRecordCount = r0.getUint32(116, Endian.big);
      }
      if (rec0.length >= 244 && mobiHeaderLen >= 228) {
        extraDataFlags = r0.getUint16(242, Endian.big);
      }

      // Parse EXTH metadata block if flag bit 0x40 is set
      final exthFlags = rec0.length >= 132 ? r0.getUint32(128, Endian.big) : 0;
      final exthStart = 16 + mobiHeaderLen;
      if ((exthFlags & 0x40) != 0 &&
          exthStart + 12 <= rec0.length &&
          rec0[exthStart] == 0x45 &&
          rec0[exthStart + 1] == 0x58 &&
          rec0[exthStart + 2] == 0x54 &&
          rec0[exthStart + 3] == 0x48) {
        final exthCount = r0.getUint32(exthStart + 8, Endian.big);
        var pos = exthStart + 12;
        final authors = <String>[];
        for (int i = 0; i < exthCount && pos + 8 <= rec0.length; i++) {
          final type = r0.getUint32(pos, Endian.big);
          final len = r0.getUint32(pos + 4, Endian.big);
          if (len < 8 || pos + len > rec0.length) break;
          final payload = rec0.sublist(pos + 8, pos + len);
          if (type == 100) {
            final a = _decodeMobiText(payload, textEncoding).trim();
            if (a.isNotEmpty) authors.add(a);
          } else if (type == 503) {
            final t = _decodeMobiText(payload, textEncoding).trim();
            if (t.isNotEmpty) title = t;
          } else if (type == 201 && payload.length >= 4) {
            coverOffset = ByteData.sublistView(payload).getUint32(0, Endian.big);
          } else if (type == 202 && payload.length >= 4) {
            thumbOffset = ByteData.sublistView(payload).getUint32(0, Endian.big);
          }
          pos += len;
        }
        if (authors.isNotEmpty) {
          author = authors.join(' / ');
        }
      }
    }

    return _MobiHeaderInfo(
      offsets: offsets,
      compression: compression,
      textRecordCount: textRecordCount,
      encryptionType: encryptionType,
      textEncoding: textEncoding,
      firstImageIndex: firstImageIndex,
      huffRecordOffset: huffRecordOffset,
      huffRecordCount: huffRecordCount,
      extraDataFlags: extraDataFlags,
      title: title,
      author: author,
      coverOffset: coverOffset ?? thumbOffset,
    );
  }

  static Uint8List _recordBytes(Uint8List bytes, List<int> offsets, int index) {
    if (index < 0 || index >= offsets.length) return Uint8List(0);
    final start = offsets[index];
    final end = index + 1 < offsets.length ? offsets[index + 1] : bytes.length;
    if (start < 0 || start >= bytes.length || end <= start) {
      return Uint8List(0);
    }
    return bytes.sublist(start, end.clamp(start, bytes.length));
  }

  static Uint8List? _extractCoverImage(Uint8List bytes, _MobiHeaderInfo header) {
    if (header.firstImageIndex <= 0) return null;
    if (header.coverOffset != null) {
      final idx = header.firstImageIndex + header.coverOffset!;
      final raw = _recordBytes(bytes, header.offsets, idx);
      if (MediaFormatUtils.isLikelyImageBytes(raw)) return raw;
    }
    // Fallback: scan first few image records for a valid image
    for (int i = 0; i < 4; i++) {
      final idx = header.firstImageIndex + i;
      if (idx >= header.offsets.length) break;
      final raw = _recordBytes(bytes, header.offsets, idx);
      if (MediaFormatUtils.isLikelyImageBytes(raw)) return raw;
    }
    return null;
  }

  static Map<int, Uint8List> _collectImageRecords(
    Uint8List bytes,
    _MobiHeaderInfo header,
  ) {
    final map = <int, Uint8List>{};
    if (header.firstImageIndex <= 0 ||
        header.firstImageIndex >= header.offsets.length) {
      return map;
    }
    var recIndex = 1; // MOBI HTML recindex is 1-based from firstImageIndex
    for (int i = header.firstImageIndex; i < header.offsets.length; i++) {
      final raw = _recordBytes(bytes, header.offsets, i);
      if (MediaFormatUtils.isLikelyImageBytes(raw)) {
        map[recIndex] = raw;
      }
      recIndex++;
      if (recIndex > 2000) break; // safety cap for multi-volume omnibuses
    }
    return map;
  }

  static Uint8List _extractDecompressedText(
    Uint8List bytes,
    _MobiHeaderInfo header,
  ) {
    final out = BytesBuilder(copy: false);
    final maxRec = (header.textRecordCount)
        .clamp(0, header.offsets.length - 1);

    _HuffCdicDecoder? huffDecoder;
    if (header.compression == 17480 &&
        header.huffRecordOffset > 0 &&
        header.huffRecordCount >= 2) {
      final huffRec = _recordBytes(bytes, header.offsets, header.huffRecordOffset);
      final cdics = <Uint8List>[];
      for (int k = 1; k < header.huffRecordCount; k++) {
        cdics.add(
          _recordBytes(bytes, header.offsets, header.huffRecordOffset + k),
        );
      }
      huffDecoder = _HuffCdicDecoder.tryCreate(huffRec, cdics);
    }

    for (int i = 1; i <= maxRec; i++) {
      var rec = _recordBytes(bytes, header.offsets, i);
      if (rec.isEmpty) continue;
      rec = _stripTrailingExtraData(rec, header.extraDataFlags);
      if (rec.isEmpty) continue;

      switch (header.compression) {
        case 1:
          out.add(rec);
        case 2:
          out.add(decompressPalmDoc(rec));
        case 17480:
          if (huffDecoder != null) {
            out.add(huffDecoder.unpack(rec));
          } else {
            throw const FormatException('无法初始化 HUFF/CDIC 解码表');
          }
        default:
          out.add(rec);
      }
    }
    return out.toBytes();
  }

  /// Strips MOBI trailing extra data entries (bits 1..15) and multibyte
  /// UTF-8 overlap (bit 0) from the end of a compressed text record.
  static Uint8List _stripTrailingExtraData(Uint8List rec, int flags) {
    if (flags == 0 || rec.isEmpty) return rec;
    var end = rec.length;
    var remaining = flags >> 1;
    while (remaining != 0 && end > 0) {
      if ((remaining & 1) != 0) {
        final size = _readTrailingVarInt(rec, end);
        if (size <= 0 || size > end) break;
        end -= size;
      }
      remaining >>= 1;
    }
    if ((flags & 1) != 0 && end > 0) {
      final overlap = (rec[end - 1] & 0x03) + 1;
      if (overlap <= end) {
        end -= overlap;
      }
    }
    return end == rec.length ? rec : rec.sublist(0, end);
  }

  static int _readTrailingVarInt(Uint8List data, int end) {
    var value = 0;
    var shift = 0;
    var pos = end - 1;
    while (pos >= 0 && shift < 28) {
      final b = data[pos];
      value |= (b & 0x7F) << shift;
      shift += 7;
      if ((b & 0x80) != 0) break;
      pos--;
    }
    return value;
  }

  /// Standard PalmDOC LZ77 decompression (exposed for unit testing).
  static Uint8List decompressPalmDoc(Uint8List input) {
    final out = <int>[];
    var i = 0;
    final len = input.length;

    while (i < len) {
      final b = input[i++];
      if (b == 0x00 || (b >= 0x09 && b <= 0x7F)) {
        out.add(b);
      } else if (b >= 0x01 && b <= 0x08) {
        final count = b;
        for (int k = 0; k < count && i < len; k++) {
          out.add(input[i++]);
        }
      } else if (b >= 0x80 && b <= 0xBF) {
        if (i >= len) break;
        final next = input[i++];
        final pair = ((b << 8) | next) & 0x3FFF;
        final distance = pair >> 3;
        final copyLen = (pair & 0x07) + 3;
        if (distance <= 0 || distance > out.length) continue;
        for (int k = 0; k < copyLen; k++) {
          out.add(out[out.length - distance]);
        }
      } else {
        // 0xC0..0xFF: space followed by (b ^ 0x80)
        out.add(0x20);
        out.add(b ^ 0x80);
      }
    }
    return Uint8List.fromList(out);
  }

  static String _decodeMobiText(Uint8List bytes, int encoding) {
    if (encoding == 1252) {
      return latin1.decode(bytes, allowInvalid: true);
    }
    try {
      return utf8.decode(bytes, allowMalformed: false);
    } catch (_) {
      try {
        return gbk.decode(bytes);
      } catch (_) {
        return utf8.decode(bytes, allowMalformed: true);
      }
    }
  }

  static List<BookChapter> _buildChapters({
    required String rawHtml,
    required Map<int, Uint8List> imageRecords,
    required String fallbackTitle,
  }) {
    // Check if HTML markup is present; plain-text PalmDOC falls back to TxtParser
    final hasTags = RegExp(r'<(p|div|h1|h2|h3|br|html|body|mbp:pagebreak)',
            caseSensitive: false)
        .hasMatch(rawHtml);
    if (!hasTags) {
      return TxtParser.parse(
        Uint8List.fromList(utf8.encode(rawHtml)),
        fallbackTitle: fallbackTitle,
      ).chapters;
    }

    // Split on Kindle pagebreaks first when present
    final rawSections = rawHtml.split(
      RegExp(r'<mbp:pagebreak\s*/?>', caseSensitive: false),
    );
    final chapters = <BookChapter>[];

    for (final section in rawSections) {
      final doc = html_parser.parse(section);
      final body = doc.body;
      if (body == null) continue;
      final blocks = _extractHtmlBlocks(body, imageRecords);
      if (blocks.isEmpty) continue;

      // Sub-split a huge section if it contains multiple h1/h2 chapter headers
      var currentTitle = '';
      var currentBlocks = <ContentBlock>[];

      void flush() {
        if (currentBlocks.isEmpty) return;
        final title = currentTitle.isNotEmpty
            ? currentTitle
            : '第 ${chapters.length + 1} 章';
        chapters.add(
          BookChapter(
            index: chapters.length,
            title: title,
            blocks: List<ContentBlock>.from(currentBlocks),
          ),
        );
        currentBlocks = <ContentBlock>[];
        currentTitle = '';
      }

      for (final b in blocks) {
        if ((b.type == ContentBlockType.heading1 ||
                b.type == ContentBlockType.heading2) &&
            currentBlocks.length >= 3) {
          flush();
          currentTitle = b.text;
          currentBlocks.add(b);
        } else {
          if (currentTitle.isEmpty &&
              (b.type == ContentBlockType.heading1 ||
                  b.type == ContentBlockType.heading2 ||
                  b.type == ContentBlockType.heading3)) {
            currentTitle = b.text;
          }
          currentBlocks.add(b);
        }
      }
      flush();
    }

    // If still a single massive chapter, chunk cleanly so pagination stays instant
    if (chapters.length == 1 && chapters.first.blocks.length > 180) {
      final all = chapters.first.blocks;
      final chunked = <BookChapter>[];
      const chunkSize = 120;
      for (int i = 0; i < all.length; i += chunkSize) {
        final end = (i + chunkSize).clamp(0, all.length);
        chunked.add(
          BookChapter(
            index: chunked.length,
            title: '第 ${chunked.length + 1} 节',
            blocks: all.sublist(i, end),
          ),
        );
      }
      return chunked;
    }

    if (chapters.isEmpty) {
      chapters.add(
        const BookChapter(
          index: 0,
          title: '正文',
          blocks: [
            ContentBlock(
              type: ContentBlockType.paragraph,
              text: '未能从该 MOBI/AZW 文件提取到正文内容。',
            ),
          ],
        ),
      );
    }
    return chapters;
  }

  static int? _parseKindleEmbedIndex(String rawSrc) {
    final match = RegExp(
      r'kindle:embed:([0-9a-vA-V]+)',
      caseSensitive: false,
    ).firstMatch(rawSrc);
    if (match == null) return null;
    final token = match.group(1)!.toUpperCase();
    // Kindle KF8/AZW3 encodes 1-based image resource index in base-32 (0-9, A-V).
    return int.tryParse(token, radix: 32);
  }

  static List<ContentBlock> _extractHtmlBlocks(
    dom.Element body,
    Map<int, Uint8List> imageRecords,
  ) {
    final blocks = <ContentBlock>[];

    Uint8List? resolveImage(dom.Element el) {
      final recAttr =
          el.attributes['recindex'] ?? el.attributes['mediarecindex'] ?? '';
      final recIdx = int.tryParse(recAttr.trim());
      if (recIdx != null && imageRecords.containsKey(recIdx)) {
        return imageRecords[recIdx];
      }
      final src =
          el.attributes['src'] ??
          el.attributes['xlink:href'] ??
          el.attributes['href'] ??
          '';
      if (src.trim().isEmpty) return null;
      final embedIdx = _parseKindleEmbedIndex(src);
      if (embedIdx != null && imageRecords.containsKey(embedIdx)) {
        return imageRecords[embedIdx];
      }
      if (src.toLowerCase().startsWith('data:image/') &&
          src.contains('base64,')) {
        try {
          final b64 = src.split('base64,').last.replaceAll(RegExp(r'\s+'), '');
          return base64Decode(b64);
        } catch (_) {
          return null;
        }
      }
      return null;
    }

    String extractRuby(dom.Element rubyEl) {
      final baseBuf = StringBuffer();
      final rtBuf = StringBuffer();
      for (final child in rubyEl.nodes) {
        if (child is dom.Text) {
          baseBuf.write(child.text);
        } else if (child is dom.Element) {
          final ct = child.localName?.toLowerCase() ?? '';
          if (ct == 'rp') continue;
          if (ct == 'rt') {
            rtBuf.write(child.text);
          } else {
            baseBuf.write(child.text);
          }
        }
      }
      final base = baseBuf.toString().trim();
      final rt = rtBuf.toString().trim();
      if (rt.isEmpty || rt == base) return base;
      if (base.isEmpty) return rt;
      return '$base（$rt）';
    }

    String extractText(dom.Element element) {
      final buf = StringBuffer();
      void collect(dom.Node node) {
        if (node is dom.Text) {
          buf.write(node.text);
          return;
        }
        if (node is! dom.Element) return;
        final tag = node.localName?.toLowerCase() ?? '';
        if (tag == 'script' || tag == 'style' || tag == 'rp') return;
        if (tag == 'ruby') {
          buf.write(extractRuby(node));
          return;
        }
        for (final child in node.nodes) {
          collect(child);
        }
      }

      collect(element);
      return NovelTextNormalizer.cleanParagraph(buf.toString());
    }

    void addParagraphOrDivider(String raw) {
      final t = NovelTextNormalizer.cleanParagraph(raw);
      if (t.isEmpty) return;
      if (NovelTextNormalizer.isSceneBreak(t)) {
        blocks.add(const ContentBlock(type: ContentBlockType.divider));
      } else {
        blocks.add(ContentBlock(type: ContentBlockType.paragraph, text: t));
      }
    }

    void emitImage(
      dom.Element imgEl, {
      String? explicitCaption,
      bool isFullPage = false,
    }) {
      final bytes = resolveImage(imgEl);
      if (bytes == null || bytes.isEmpty) return;
      blocks.add(
        ContentBlock.illustration(
          bytes: bytes,
          caption: explicitCaption ?? imgEl.attributes['alt'],
          isFullPage: isFullPage,
        ),
      );
    }

    void walk(dom.Node node) {
      if (node is dom.Text) {
        addParagraphOrDivider(node.text);
        return;
      }
      if (node is! dom.Element) return;
      final tag = node.localName?.toLowerCase() ?? '';
      if (tag == 'script' || tag == 'style' || tag == 'head') return;

      if (tag == 'img' || tag == 'image') {
        emitImage(node);
        return;
      }
      if (tag == 'svg') {
        for (final img in node.querySelectorAll('image, img')) {
          emitImage(img, isFullPage: true);
        }
        return;
      }
      if (tag == 'figure') {
        final captionEl = node.querySelector('figcaption');
        final caption = captionEl != null ? extractText(captionEl) : null;
        final imgs = node.querySelectorAll('img, image');
        if (imgs.isNotEmpty) {
          for (var i = 0; i < imgs.length; i++) {
            emitImage(
              imgs[i],
              explicitCaption: i == imgs.length - 1 ? caption : null,
            );
          }
          return;
        }
      }
      if (tag == 'hr') {
        blocks.add(const ContentBlock(type: ContentBlockType.divider));
        return;
      }
      if (tag == 'h1' || tag == 'h2' || tag == 'h3' || tag == 'h4') {
        for (final img in node.querySelectorAll('img, image')) {
          emitImage(img);
        }
        final t = extractText(node);
        if (t.isNotEmpty) {
          blocks.add(
            ContentBlock(
              type: tag == 'h1'
                  ? ContentBlockType.heading1
                  : tag == 'h2'
                  ? ContentBlockType.heading2
                  : ContentBlockType.heading3,
              text: t,
            ),
          );
        }
        return;
      }
      if (tag == 'blockquote') {
        for (final img in node.querySelectorAll('img, image')) {
          emitImage(img);
        }
        final t = extractText(node);
        if (t.isNotEmpty) {
          blocks.add(ContentBlock(type: ContentBlockType.quote, text: t));
        }
        return;
      }
      if (tag == 'p' || tag == 'li') {
        for (final img in node.querySelectorAll('img, image')) {
          emitImage(img);
        }
        final t = extractText(node);
        if (t.isNotEmpty) {
          addParagraphOrDivider(tag == 'li' ? '• $t' : t);
        }
        return;
      }

      final hasEmbeddedMedia = node.querySelector('img, image, svg') != null;
      final hasBlocks =
          hasEmbeddedMedia ||
          node.children.any((c) {
            final ct = c.localName?.toLowerCase() ?? '';
            return const {
              'p',
              'div',
              'section',
              'article',
              'h1',
              'h2',
              'h3',
              'h4',
              'blockquote',
              'ul',
              'ol',
              'img',
              'image',
              'svg',
              'figure',
              'hr',
              'center',
            }.contains(ct);
          });

      if (hasBlocks) {
        for (final child in node.nodes) {
          walk(child);
        }
      } else {
        addParagraphOrDivider(extractText(node));
      }
    }

    for (final child in body.nodes) {
      walk(child);
    }
    return blocks;
  }
}

class _MobiHeaderInfo {
  const _MobiHeaderInfo({
    required this.offsets,
    required this.compression,
    required this.textRecordCount,
    required this.encryptionType,
    required this.textEncoding,
    required this.firstImageIndex,
    required this.huffRecordOffset,
    required this.huffRecordCount,
    required this.extraDataFlags,
    required this.title,
    required this.author,
    this.coverOffset,
  });

  final List<int> offsets;
  final int compression;
  final int textRecordCount;
  final int encryptionType;
  final int textEncoding;
  final int firstImageIndex;
  final int huffRecordOffset;
  final int huffRecordCount;
  final int extraDataFlags;
  final String title;
  final String author;
  final int? coverOffset;
}

/// Pure-Dart HUFF/CDIC decompressor for Kindle AZW3/KF8 records.
class _HuffCdicDecoder {
  _HuffCdicDecoder({
    required this.dict1,
    required this.minCode,
    required this.maxCode,
    required this.dictionary,
  });

  final List<int> dict1;
  final List<int> minCode;
  final List<int> maxCode;
  final List<({Uint8List slice, int flag})> dictionary;

  static _HuffCdicDecoder? tryCreate(Uint8List huff, List<Uint8List> cdics) {
    if (huff.length < 24 ||
        huff[0] != 0x48 ||
        huff[1] != 0x55 ||
        huff[2] != 0x46 ||
        huff[3] != 0x46) {
      return null;
    }
    final hbd = ByteData.sublistView(huff);
    final off1 = hbd.getUint32(16, Endian.big);
    final off2 = hbd.getUint32(20, Endian.big);
    if (off1 + 1024 > huff.length || off2 + 256 > huff.length) return null;

    final dict1 = List<int>.generate(
      256,
      (i) => hbd.getUint32(off1 + i * 4, Endian.little),
    );
    final minCode = List<int>.filled(33, 0);
    final maxCode = List<int>.filled(33, 0);
    for (int codelen = 1; codelen <= 32; codelen++) {
      final base = off2 + (codelen - 1) * 8;
      final minVal = hbd.getUint32(base, Endian.little);
      final maxVal = hbd.getUint32(base + 4, Endian.little);
      minCode[codelen] = minVal << (32 - codelen);
      maxCode[codelen] = ((maxVal + 1) << (32 - codelen)) - 1;
    }

    final dictionary = <({Uint8List slice, int flag})>[];
    for (final cdic in cdics) {
      if (cdic.length < 16 ||
          cdic[0] != 0x43 ||
          cdic[1] != 0x44 ||
          cdic[2] != 0x49 ||
          cdic[3] != 0x43) {
        continue;
      }
      final cbd = ByteData.sublistView(cdic);
      final phrases = cbd.getUint32(8, Endian.big);
      final bits = cbd.getUint32(12, Endian.big);
      final count = (1 << bits).clamp(0, phrases - dictionary.length);
      for (int i = 0; i < count; i++) {
        if (16 + i * 2 + 2 > cdic.length) break;
        final off = cbd.getUint16(16 + i * 2, Endian.big);
        final entryStart = 16 + off;
        if (entryStart + 2 > cdic.length) break;
        final blen = cbd.getUint16(entryStart, Endian.big);
        final sliceLen = blen & 0x7FFF;
        final flag = blen & 0x8000;
        if (entryStart + 2 + sliceLen > cdic.length) break;
        dictionary.add((
          slice: cdic.sublist(entryStart + 2, entryStart + 2 + sliceLen),
          flag: flag,
        ));
      }
    }

    return _HuffCdicDecoder(
      dict1: dict1,
      minCode: minCode,
      maxCode: maxCode,
      dictionary: dictionary,
    );
  }

  Uint8List unpack(Uint8List data, [int depth = 0]) {
    if (depth > 32 || data.isEmpty) return Uint8List(0);
    final out = BytesBuilder(copy: false);
    final totalBits = data.length * 8;
    var bitPos = 0;

    int read32(int bp) {
      final bytePos = bp >> 3;
      final bitShift = bp & 7;
      var v = 0;
      for (int k = 0; k < 5; k++) {
        final idx = bytePos + k;
        final b = idx < data.length ? data[idx] : 0;
        v = (v << 8) | b;
      }
      return ((v >> (8 - bitShift)) & 0xFFFFFFFF);
    }

    while (bitPos < totalBits) {
      final dw = read32(bitPos);
      final v = dict1[dw >> 24];
      var codelen = v & 0x1F;
      final term = (v & 0x80) != 0;
      var code = v >> 8;

      if (!term) {
        while (codelen < 32 && dw < minCode[codelen]) {
          codelen++;
        }
        if (codelen > 32) break;
        code = ((maxCode[codelen] - dw) >> (32 - codelen));
      }

      if (codelen == 0 || bitPos + codelen > totalBits) break;
      bitPos += codelen;

      if (code < 0 || code >= dictionary.length) continue;
      final entry = dictionary[code];
      if (entry.flag != 0) {
        out.add(entry.slice);
      } else {
        out.add(unpack(entry.slice, depth + 1));
      }
    }
    return out.toBytes();
  }
}
