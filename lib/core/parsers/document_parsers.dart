import 'dart:convert';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:charset/charset.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:xml/xml.dart';
import 'book_content.dart';
import 'media_format_utils.dart';
import 'txt_fb2_parser.dart';

/// Pure-Dart Word OpenXML (.docx) novel & document parser.
/// Extracts `docProps/core.xml` metadata, heading structure, paragraphs,
/// and embedded static/animated illustrations from `word/media/*`.
class DocxParser {
  const DocxParser._();

  static ParsedMetadata extractMetadata(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    try {
      final archive = ZipDecoder().decodeBytes(bytes);
      final coreFile = _findEntry(archive, 'docProps/core.xml');
      var title = fallbackTitle;
      var author = 'DOCX 文档';
      if (coreFile != null) {
        final doc = XmlDocument.parse(
          utf8.decode(coreFile.content as List<int>, allowMalformed: true),
        );
        final parsedTitle = _firstLocalText(doc, 'title');
        final parsedAuthor = _firstLocalText(doc, 'creator');
        if (parsedTitle != null && parsedTitle.isNotEmpty) title = parsedTitle;
        if (parsedAuthor != null && parsedAuthor.isNotEmpty) {
          author = parsedAuthor;
        }
      }
      Uint8List? cover;
      for (final f in archive.files) {
        if (!f.isFile) continue;
        if (f.name.toLowerCase().startsWith('word/media/')) {
          final b = Uint8List.fromList(f.content as List<int>);
          if (MediaFormatUtils.isLikelyImageBytes(b)) {
            cover = b;
            break;
          }
        }
      }
      return ParsedMetadata(
        title: title,
        author: author,
        coverBytes: cover,
        coverExtension:
            cover != null ? MediaFormatUtils.detectImageExtension(cover) : 'jpg',
      );
    } catch (_) {
      return ParsedMetadata(title: fallbackTitle, author: 'DOCX 文档');
    }
  }

  static ParsedReflowableBook parse(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    final archive = ZipDecoder().decodeBytes(bytes);
    final meta = extractMetadata(bytes, fallbackTitle: fallbackTitle);
    final docFile = _findEntry(archive, 'word/document.xml');
    if (docFile == null) {
      throw const FormatException('无法在 DOCX 中找到 word/document.xml');
    }

    // Build rId -> target media path mapping
    final relMap = <String, String>{};
    final relsFile = _findEntry(archive, 'word/_rels/document.xml.rels');
    if (relsFile != null) {
      try {
        final relDoc = XmlDocument.parse(
          utf8.decode(relsFile.content as List<int>, allowMalformed: true),
        );
        for (final rel in relDoc.descendants.whereType<XmlElement>()) {
          if (rel.name.local != 'Relationship') continue;
          final id = rel.getAttribute('Id');
          final target = rel.getAttribute('Target');
          if (id != null && target != null) {
            relMap[id] = target.startsWith('/')
                ? target.substring(1)
                : 'word/$target';
          }
        }
      } catch (_) {}
    }

    final xmlDoc = XmlDocument.parse(
      utf8.decode(docFile.content as List<int>, allowMalformed: true),
    );
    final chapters = <BookChapter>[];
    var currentTitle = '正文';
    var currentBlocks = <ContentBlock>[];

    void flush() {
      if (currentBlocks.isEmpty) return;
      chapters.add(
        BookChapter(
          index: chapters.length,
          title: currentTitle,
          blocks: List<ContentBlock>.from(currentBlocks),
        ),
      );
      currentBlocks = <ContentBlock>[];
    }

    final chapterRegex = RegExp(
      r'^\s*(第[零一二三四五六七八九十百千万两0-9]+[章节回卷部篇集].*|序章.*|序言.*|前言.*|楔子.*|尾声.*|后记.*|番外.*|Chapter\s+[0-9IVXivx]+.*)$',
    );

    for (final pEl in xmlDoc.descendants.whereType<XmlElement>()) {
      if (pEl.name.local != 'p') continue;

      // Extract embedded drawings/images inside this paragraph
      for (final blip in pEl.descendants.whereType<XmlElement>()) {
        if (blip.name.local == 'blip') {
          final embedId = blip.attributes
              .cast<XmlAttribute?>()
              .firstWhere((a) => a?.name.local == 'embed', orElse: () => null)
              ?.value;
          final targetPath = embedId != null ? relMap[embedId] : null;
          final imgFile =
              targetPath != null ? _findEntry(archive, targetPath) : null;
          if (imgFile != null) {
            currentBlocks.add(
              ContentBlock(
                type: ContentBlockType.image,
                imageBytes: Uint8List.fromList(imgFile.content as List<int>),
              ),
            );
          }
        }
      }

      // Check paragraph heading style
      String? styleVal;
      for (final ps in pEl.descendants.whereType<XmlElement>()) {
        if (ps.name.local == 'pStyle') {
          styleVal = ps.attributes
              .cast<XmlAttribute?>()
              .firstWhere((a) => a?.name.local == 'val', orElse: () => null)
              ?.value;
          break;
        }
      }

      final buf = StringBuffer();
      for (final node in pEl.descendants.whereType<XmlElement>()) {
        if (node.name.local == 't') {
          buf.write(node.innerText);
        } else if (node.name.local == 'tab') {
          buf.write('  ');
        } else if (node.name.local == 'br') {
          buf.write('\n');
        }
      }
      final text = buf.toString().replaceAll(RegExp(r'[ \t]+'), ' ').trim();
      if (text.isEmpty) continue;

      final lowerStyle = (styleVal ?? '').toLowerCase();
      final isHeading1 = lowerStyle == 'heading1' ||
          lowerStyle == '1' ||
          lowerStyle.contains('title');
      final isHeading2 = lowerStyle == 'heading2' ||
          lowerStyle == '2' ||
          (text.length <= 42 && chapterRegex.hasMatch(text));
      final isHeading3 = lowerStyle == 'heading3' || lowerStyle == '3';

      if ((isHeading1 || isHeading2) && currentBlocks.isNotEmpty) {
        flush();
        currentTitle = text;
      } else if (currentBlocks.isEmpty && (isHeading1 || isHeading2)) {
        currentTitle = text;
      }

      currentBlocks.add(
        ContentBlock(
          type: isHeading1
              ? ContentBlockType.heading1
              : isHeading2
                  ? ContentBlockType.heading2
                  : isHeading3
                      ? ContentBlockType.heading3
                      : ContentBlockType.paragraph,
          text: text,
        ),
      );
    }
    flush();

    if (chapters.length == 1 && chapters.first.blocks.length > 180) {
      return ParsedReflowableBook(
        title: meta.title,
        author: meta.author,
        chapters: _chunkBlocks(chapters.first.blocks),
        coverBytes: meta.coverBytes,
      );
    }

    if (chapters.isEmpty) {
      chapters.add(
        const BookChapter(
          index: 0,
          title: '空白文档',
          blocks: [
            ContentBlock(type: ContentBlockType.paragraph, text: '该 DOCX 文档为空。'),
          ],
        ),
      );
    }

    return ParsedReflowableBook(
      title: meta.title,
      author: meta.author,
      chapters: chapters,
      coverBytes: meta.coverBytes,
    );
  }

  static ArchiveFile? _findEntry(Archive archive, String path) {
    final target = path.toLowerCase().replaceAll('\\', '/');
    for (final f in archive.files) {
      if (f.isFile && f.name.toLowerCase().replaceAll('\\', '/') == target) {
        return f;
      }
    }
    return null;
  }

  static String? _firstLocalText(XmlDocument doc, String localName) {
    for (final el in doc.descendants.whereType<XmlElement>()) {
      if (el.name.local == localName) {
        final t = el.innerText.trim();
        if (t.isNotEmpty) return t;
      }
    }
    return null;
  }
}

/// Pure-Dart HTML / HTM / XHTML web-novel parser.
class HtmlNovelParser {
  const HtmlNovelParser._();

  static ParsedMetadata extractMetadata(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    try {
      final doc = html_parser.parse(TxtParser.decodeSmart(bytes));
      final title = doc.querySelector('title')?.text.trim();
      final author = doc
          .querySelector('meta[name="author"]')
          ?.attributes['content']
          ?.trim();
      return ParsedMetadata(
        title: (title != null && title.isNotEmpty) ? title : fallbackTitle,
        author: (author != null && author.isNotEmpty) ? author : 'HTML 电子书',
      );
    } catch (_) {
      return ParsedMetadata(title: fallbackTitle, author: 'HTML 电子书');
    }
  }

  static ParsedReflowableBook parse(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    final raw = TxtParser.decodeSmart(bytes);
    final doc = html_parser.parse(raw);
    final meta = extractMetadata(bytes, fallbackTitle: fallbackTitle);
    final body = doc.body;
    final blocks = <ContentBlock>[];

    void walk(dom.Node node) {
      if (node is dom.Text) {
        final t = node.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (t.isNotEmpty) {
          blocks.add(ContentBlock(type: ContentBlockType.paragraph, text: t));
        }
        return;
      }
      if (node is! dom.Element) return;
      final tag = node.localName?.toLowerCase() ?? '';
      if (tag == 'script' || tag == 'style' || tag == 'head' || tag == 'nav') {
        return;
      }
      if (tag == 'img') {
        final src = node.attributes['src'] ?? '';
        if (src.startsWith('data:image/') && src.contains('base64,')) {
          try {
            final b64 = src.split('base64,').last.replaceAll(RegExp(r'\s+'), '');
            blocks.add(
              ContentBlock(
                type: ContentBlockType.image,
                imageBytes: base64Decode(b64),
                caption: node.attributes['alt'],
              ),
            );
          } catch (_) {}
        }
        return;
      }
      if (tag == 'hr') {
        blocks.add(const ContentBlock(type: ContentBlockType.divider));
        return;
      }
      if (tag == 'h1' || tag == 'h2' || tag == 'h3' || tag == 'h4') {
        final t = node.text.replaceAll(RegExp(r'\s+'), ' ').trim();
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
        final t = node.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (t.isNotEmpty) {
          blocks.add(ContentBlock(type: ContentBlockType.quote, text: t));
        }
        return;
      }
      if (tag == 'p' || tag == 'li') {
        for (final img in node.querySelectorAll('img')) {
          walk(img);
        }
        final t = node.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (t.isNotEmpty) {
          blocks.add(
            ContentBlock(
              type: ContentBlockType.paragraph,
              text: tag == 'li' ? '• $t' : t,
            ),
          );
        }
        return;
      }

      for (final child in node.nodes) {
        walk(child);
      }
    }

    if (body != null) {
      for (final child in body.nodes) {
        walk(child);
      }
    }

    final chapters = _splitBlocksByHeadings(blocks);
    return ParsedReflowableBook(
      title: meta.title,
      author: meta.author,
      chapters: chapters,
    );
  }
}

/// Pure-Dart Markdown (.md / .markdown) light-novel & document parser.
class MarkdownParser {
  const MarkdownParser._();

  static ParsedMetadata extractMetadata(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    final text = TxtParser.decodeSmart(bytes);
    for (final raw in text.split('\n')) {
      final line = raw.trim();
      if (line.startsWith('# ')) {
        final t = line.substring(2).trim();
        if (t.isNotEmpty) {
          return ParsedMetadata(title: t, author: 'Markdown 文档');
        }
      }
    }
    return ParsedMetadata(title: fallbackTitle, author: 'Markdown 文档');
  }

  static ParsedReflowableBook parse(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    final text = TxtParser.decodeSmart(bytes)
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    final meta = extractMetadata(bytes, fallbackTitle: fallbackTitle);
    final lines = text.split('\n');
    final blocks = <ContentBlock>[];
    var inCodeBlock = false;
    final codeBuf = StringBuffer();

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.startsWith('```')) {
        if (inCodeBlock) {
          final codeText = codeBuf.toString().trim();
          if (codeText.isNotEmpty) {
            blocks.add(
              ContentBlock(type: ContentBlockType.quote, text: codeText),
            );
          }
          codeBuf.clear();
          inCodeBlock = false;
        } else {
          inCodeBlock = true;
        }
        continue;
      }
      if (inCodeBlock) {
        codeBuf.writeln(rawLine);
        continue;
      }
      if (line.isEmpty) continue;

      if (RegExp(r'^(-{3,}|\*{3,}|_{3,})$').hasMatch(line)) {
        blocks.add(const ContentBlock(type: ContentBlockType.divider));
      } else if (line.startsWith('# ')) {
        blocks.add(
          ContentBlock(
            type: ContentBlockType.heading1,
            text: _stripMdInline(line.substring(2)),
          ),
        );
      } else if (line.startsWith('## ')) {
        blocks.add(
          ContentBlock(
            type: ContentBlockType.heading2,
            text: _stripMdInline(line.substring(3)),
          ),
        );
      } else if (line.startsWith('### ') || line.startsWith('#### ')) {
        final cleaned = line.replaceFirst(RegExp(r'^#{3,6}\s+'), '');
        blocks.add(
          ContentBlock(
            type: ContentBlockType.heading3,
            text: _stripMdInline(cleaned),
          ),
        );
      } else if (line.startsWith('> ')) {
        blocks.add(
          ContentBlock(
            type: ContentBlockType.quote,
            text: _stripMdInline(line.substring(2)),
          ),
        );
      } else if (line.startsWith('- ') || line.startsWith('* ')) {
        blocks.add(
          ContentBlock(
            type: ContentBlockType.paragraph,
            text: '• ${_stripMdInline(line.substring(2))}',
          ),
        );
      } else {
        blocks.add(
          ContentBlock(
            type: ContentBlockType.paragraph,
            text: _stripMdInline(line),
          ),
        );
      }
    }

    final chapters = _splitBlocksByHeadings(blocks);
    return ParsedReflowableBook(
      title: meta.title,
      author: meta.author,
      chapters: chapters,
    );
  }

  static String _stripMdInline(String input) {
    return input
        .replaceAllMapped(RegExp(r'!\[([^\]]*)\]\([^)]*\)'), (m) => m[1] ?? '')
        .replaceAllMapped(RegExp(r'\[([^\]]+)\]\([^)]*\)'), (m) => m[1] ?? '')
        .replaceAll(RegExp(r'(\*\*|__)(.*?)\1'), r'$2')
        .replaceAll(RegExp(r'(\*|_)(.*?)\1'), r'$2')
        .replaceAll(RegExp(r'`([^`]+)`'), r'$1')
        .trim();
  }
}

/// Pure-Dart RTF (.rtf) e-book parser supporting Unicode (\uN) and Chinese
/// GBK hex escapes (\'xx).
class RtfParser {
  const RtfParser._();

  static ParsedReflowableBook parse(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    final plain = extractPlainText(bytes);
    return TxtParser.parse(
      Uint8List.fromList(utf8.encode(plain)),
      fallbackTitle: fallbackTitle,
    );
  }

  static String extractPlainText(Uint8List bytes) {
    final raw = latin1.decode(bytes, allowInvalid: true);
    final out = StringBuffer();
    final hexBuffer = <int>[];
    final skipStack = <bool>[false];
    var skipNextChars = 0;

    const ignoredDestinations = {
      'fonttbl',
      'colortbl',
      'stylesheet',
      'info',
      'pict',
      'object',
      'header',
      'footer',
      'headerl',
      'headerr',
      'footerl',
      'footerr',
      'xmlnstbl',
      'themedata',
      'colorschememapping',
      'latentstyles',
    };

    void flushHex() {
      if (hexBuffer.isEmpty) return;
      try {
        out.write(gbk.decode(hexBuffer));
      } catch (_) {
        out.write(latin1.decode(hexBuffer, allowInvalid: true));
      }
      hexBuffer.clear();
    }

    var i = 0;
    while (i < raw.length) {
      final ch = raw[i];
      final ignoring = skipStack.last;

      if (ch == '{') {
        flushHex();
        skipStack.add(ignoring);
        i++;
        continue;
      }
      if (ch == '}') {
        flushHex();
        if (skipStack.length > 1) skipStack.removeLast();
        i++;
        continue;
      }
      if (ch == '\r' || ch == '\n') {
        i++;
        continue;
      }
      if (ch == '\\') {
        i++;
        if (i >= raw.length) break;
        final next = raw[i];
        if (next == '\\' || next == '{' || next == '}') {
          flushHex();
          if (!ignoring) out.write(next);
          i++;
          continue;
        }
        if (next == '*') {
          flushHex();
          skipStack[skipStack.length - 1] = true;
          i++;
          continue;
        }
        if (next == "'" && i + 2 < raw.length) {
          final hex = raw.substring(i + 1, i + 3);
          final val = int.tryParse(hex, radix: 16);
          if (val != null && !ignoring) {
            if (skipNextChars > 0) {
              skipNextChars--;
            } else {
              hexBuffer.add(val);
            }
          }
          i += 3;
          continue;
        }
        if (next == '~') {
          flushHex();
          if (!ignoring) out.write(' ');
          i++;
          continue;
        }
        if (next == '\n' || next == '\r') {
          flushHex();
          if (!ignoring) out.write('\n');
          i++;
          continue;
        }

        // Parse control word + optional numeric argument
        final wordStart = i;
        while (i < raw.length && RegExp(r'[a-zA-Z]').hasMatch(raw[i])) {
          i++;
        }
        final word = raw.substring(wordStart, i);
        final numStart = i;
        if (i < raw.length && raw[i] == '-') i++;
        while (i < raw.length && RegExp(r'[0-9]').hasMatch(raw[i])) {
          i++;
        }
        final numStr = raw.substring(numStart, i);
        if (i < raw.length && raw[i] == ' ') i++;

        if (ignoredDestinations.contains(word)) {
          flushHex();
          skipStack[skipStack.length - 1] = true;
          continue;
        }
        if (ignoring) continue;

        if (word == 'par' || word == 'line') {
          flushHex();
          out.write('\n');
        } else if (word == 'tab') {
          flushHex();
          out.write('  ');
        } else if (word == 'u' && numStr.isNotEmpty) {
          flushHex();
          var code = int.tryParse(numStr);
          if (code != null) {
            if (code < 0) code += 65536;
            out.writeCharCode(code);
            skipNextChars = 1; // skip standard fallback char
          }
        }
        continue;
      }

      flushHex();
      if (!ignoring) {
        if (skipNextChars > 0) {
          skipNextChars--;
        } else {
          out.write(ch);
        }
      }
      i++;
    }
    flushHex();
    return out.toString();
  }
}

/// Helper to unwrap zipped FB2 (`.fb2.zip` / `.fb2z`) into raw FB2 XML bytes.
Uint8List unwrapFb2Bytes(Uint8List bytes) {
  if (bytes.length >= 4 &&
      bytes[0] == 0x50 &&
      bytes[1] == 0x4B &&
      bytes[2] == 0x03 &&
      bytes[3] == 0x04) {
    try {
      final archive = ZipDecoder().decodeBytes(bytes);
      for (final f in archive.files) {
        if (f.isFile && f.name.toLowerCase().endsWith('.fb2')) {
          return Uint8List.fromList(f.content as List<int>);
        }
      }
    } catch (_) {}
  }
  return bytes;
}

List<BookChapter> _splitBlocksByHeadings(List<ContentBlock> blocks) {
  final chapters = <BookChapter>[];
  var currentTitle = '正文';
  var currentBlocks = <ContentBlock>[];

  void flush() {
    if (currentBlocks.isEmpty) return;
    chapters.add(
      BookChapter(
        index: chapters.length,
        title: currentTitle,
        blocks: List<ContentBlock>.from(currentBlocks),
      ),
    );
    currentBlocks = <ContentBlock>[];
  }

  for (final b in blocks) {
    final isMajorHeading =
        b.type == ContentBlockType.heading1 || b.type == ContentBlockType.heading2;
    if (isMajorHeading && currentBlocks.length >= 2) {
      flush();
      currentTitle = b.text;
      currentBlocks.add(b);
    } else {
      if (currentBlocks.isEmpty && isMajorHeading) {
        currentTitle = b.text;
      }
      currentBlocks.add(b);
    }
  }
  flush();

  if (chapters.length == 1 && chapters.first.blocks.length > 180) {
    return _chunkBlocks(chapters.first.blocks);
  }
  if (chapters.isEmpty) {
    return const [
      BookChapter(
        index: 0,
        title: '正文',
        blocks: [
          ContentBlock(type: ContentBlockType.paragraph, text: '未解析到正文内容。'),
        ],
      ),
    ];
  }
  return chapters;
}

List<BookChapter> _chunkBlocks(List<ContentBlock> allBlocks) {
  final chunked = <BookChapter>[];
  const chunkSize = 120;
  for (var i = 0; i < allBlocks.length; i += chunkSize) {
    final end = (i + chunkSize).clamp(0, allBlocks.length);
    chunked.add(
      BookChapter(
        index: chunked.length,
        title: '第 ${chunked.length + 1} 节',
        blocks: allBlocks.sublist(i, end),
      ),
    );
  }
  return chunked;
}
