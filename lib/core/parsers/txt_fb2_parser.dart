import 'dart:convert';
import 'dart:typed_data';
import 'package:charset/charset.dart';
import 'package:xml/xml.dart';
import 'book_content.dart';

/// TXT parser with automatic UTF-8 / GBK / UTF-16 encoding detection and smart
/// Chinese + English chapter segmentation.
class TxtParser {
  const TxtParser._();

  static final RegExp _chapterPattern = RegExp(
    r'^\s*(第[零一二三四五六七八九十百千万两0-9]+[章节回卷部篇集].*|序章.*|序言.*|前言.*|楔子.*|尾声.*|后记.*|番外.*|Chapter\s+[0-9IVXivx]+.*|CHAPTER\s+[0-9IVXivx]+.*|Part\s+[0-9IVXivx]+.*)$',
  );

  static String decodeSmart(Uint8List bytes) {
    // Handle UTF-8 BOM
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      return utf8.decode(bytes.sublist(3), allowMalformed: true);
    }
    // Handle UTF-16 LE/BE BOM
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      return utf16.decode(bytes);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      return utf16.decode(bytes);
    }
    // Try strict UTF-8 first
    try {
      return utf8.decode(bytes, allowMalformed: false);
    } catch (_) {
      // Fallback to GBK / GB18030 for legacy Chinese TXT novels
      try {
        return gbk.decode(bytes);
      } catch (_) {
        return utf8.decode(bytes, allowMalformed: true);
      }
    }
  }

  static ParsedReflowableBook parse(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    final text = decodeSmart(bytes).replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final lines = text.split('\n');

    final chapters = <BookChapter>[];
    var currentTitle = '引子 / 正文';
    var currentBlocks = <ContentBlock>[];

    void flushChapter() {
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

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;

      if (line.length <= 42 && _chapterPattern.hasMatch(line)) {
        flushChapter();
        currentTitle = line;
        currentBlocks.add(
          ContentBlock(type: ContentBlockType.heading2, text: line),
        );
      } else {
        currentBlocks.add(
          ContentBlock(type: ContentBlockType.paragraph, text: line),
        );
      }
    }
    flushChapter();

    // If no chapter markers were found and the single chapter is huge, split into
    // readable chunks so navigation and performance remain snappy.
    if (chapters.length == 1 && chapters.first.blocks.length > 180) {
      final allBlocks = chapters.first.blocks;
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
      return ParsedReflowableBook(
        title: fallbackTitle,
        author: '本地文本',
        chapters: chunked,
      );
    }

    if (chapters.isEmpty) {
      chapters.add(
        const BookChapter(
          index: 0,
          title: '空白文档',
          blocks: [
            ContentBlock(type: ContentBlockType.paragraph, text: '该 TXT 文件为空。'),
          ],
        ),
      );
    }

    return ParsedReflowableBook(
      title: fallbackTitle,
      author: '本地文本',
      chapters: chapters,
    );
  }
}

/// FictionBook 2 (.fb2) XML e-book parser.
class Fb2Parser {
  const Fb2Parser._();

  static ParsedMetadata extractMetadata(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    try {
      final doc = XmlDocument.parse(TxtParser.decodeSmart(bytes));
      final title = _firstText(doc, 'book-title') ?? fallbackTitle;
      final first = _firstText(doc, 'first-name') ?? '';
      final last = _firstText(doc, 'last-name') ?? '';
      final author = '$first $last'.trim();
      final coverBytes = _extractBinaryCover(doc);
      return ParsedMetadata(
        title: title,
        author: author.isEmpty ? '未知作者' : author,
        coverBytes: coverBytes,
      );
    } catch (_) {
      return ParsedMetadata(title: fallbackTitle, author: '未知作者');
    }
  }

  static ParsedReflowableBook parse(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    final doc = XmlDocument.parse(TxtParser.decodeSmart(bytes));
    final meta = extractMetadata(bytes, fallbackTitle: fallbackTitle);
    final chapters = <BookChapter>[];

    final body = doc.descendants
        .whereType<XmlElement>()
        .cast<XmlElement?>()
        .firstWhere((e) => e?.name.local == 'body', orElse: () => null);

    if (body != null) {
      final sections = body.childElements
          .where((e) => e.name.local == 'section')
          .toList();
      final targets = sections.isEmpty ? [body] : sections;

      for (final section in targets) {
        final blocks = <ContentBlock>[];
        String? title;

        for (final el in section.descendants.whereType<XmlElement>()) {
          final name = el.name.local;
          if (name == 'title') {
            final t = el.innerText.replaceAll(RegExp(r'\s+'), ' ').trim();
            if (t.isNotEmpty) {
              title ??= t;
              blocks.add(ContentBlock(type: ContentBlockType.heading2, text: t));
            }
          } else if (name == 'p' && el.parentElement?.name.local != 'title') {
            final t = el.innerText.replaceAll(RegExp(r'\s+'), ' ').trim();
            if (t.isNotEmpty) {
              blocks.add(ContentBlock(type: ContentBlockType.paragraph, text: t));
            }
          }
        }

        if (blocks.isNotEmpty) {
          chapters.add(
            BookChapter(
              index: chapters.length,
              title: title ?? '第 ${chapters.length + 1} 章',
              blocks: blocks,
            ),
          );
        }
      }
    }

    if (chapters.isEmpty) {
      chapters.add(
        const BookChapter(
          index: 0,
          title: '正文',
          blocks: [
            ContentBlock(type: ContentBlockType.paragraph, text: '未解析到正文内容。'),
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

  static String? _firstText(XmlDocument doc, String localName) {
    for (final el in doc.descendants.whereType<XmlElement>()) {
      if (el.name.local == localName) {
        final t = el.innerText.trim();
        if (t.isNotEmpty) return t;
      }
    }
    return null;
  }

  static Uint8List? _extractBinaryCover(XmlDocument doc) {
    for (final el in doc.descendants.whereType<XmlElement>()) {
      if (el.name.local == 'binary') {
        final raw = el.innerText.replaceAll(RegExp(r'\s+'), '');
        if (raw.isNotEmpty) {
          try {
            return base64Decode(raw);
          } catch (_) {
            return null;
          }
        }
      }
    }
    return null;
  }
}
