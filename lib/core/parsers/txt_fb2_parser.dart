import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:charset/charset.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';
import 'book_content.dart';
import 'media_format_utils.dart';

/// TXT parser with automatic UTF-8 / GBK / UTF-16 encoding detection, light-novel
/// chapter segmentation, scene-break dividers, and optional local/data illustrations.
class TxtParser {
  const TxtParser._();

  static final RegExp _chapterPattern = RegExp(
    r'^\s*(第[零一二三四五六七八九十百千万两0-9]+[章节回卷部篇集话幕].*|序章.*|序言.*|前言.*|楔子.*|间章.*|终章.*|尾声.*|后记.*|番外.*|插图.*|彩插.*|Prologue\b.*|Epilogue\b.*|Interlude\b.*|Volume\s+[0-9IVXivx]+.*|Chapter\s+[0-9IVXivx]+.*|CHAPTER\s+[0-9IVXivx]+.*|Part\s+[0-9IVXivx]+.*|Act\s+[0-9IVXivx]+.*)$',
    caseSensitive: false,
  );

  static final RegExp _mdImageLine = RegExp(
    r'^!\[([^\]]*)\]\(([^)]+)\)$',
  );

  static final RegExp _bracketImageLine = RegExp(
    r'^\[img:([^\]]+)\]$',
    caseSensitive: false,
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

  /// Safely resolves an inline `data:image/...` or local relative image path
  /// confined strictly inside [baseDirectory].
  static Uint8List? resolveLocalOrDataImage(
    String rawSrc, {
    String? baseDirectory,
  }) {
    final trimmed = rawSrc.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.toLowerCase().startsWith('data:image/') &&
        trimmed.contains('base64,')) {
      try {
        final b64 = trimmed
            .split('base64,')
            .last
            .replaceAll(RegExp(r'\s+'), '');
        final bytes = base64Decode(b64);
        return MediaFormatUtils.isLikelyImageBytes(bytes) ? bytes : null;
      } catch (_) {
        return null;
      }
    }
    if (baseDirectory == null || baseDirectory.trim().isEmpty) return null;
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return null;
    }
    try {
      final cleanRel = Uri.decodeFull(trimmed.split('#').first.split('?').first);
      final root = p.canonicalize(baseDirectory);
      final candidate = p.canonicalize(p.join(root, cleanRel));
      // Prevent path traversal outside the book's parent directory.
      if (candidate != root && !p.isWithin(root, candidate)) return null;
      final file = File(candidate);
      if (!file.existsSync()) return null;
      final bytes = file.readAsBytesSync();
      return MediaFormatUtils.isLikelyImageBytes(bytes) ? bytes : null;
    } catch (_) {
      return null;
    }
  }

  /// Returns true if a normalized TXT line matches a chapter heading marker.
  static bool isChapterHeading(String cleanedLine) =>
      cleanedLine.length <= 48 && _chapterPattern.hasMatch(cleanedLine);

  /// Parses a single chapter's raw lines into [ContentBlock]s using the exact
  /// same rules as [parse].
  static List<ContentBlock> parseChapterLines(
    Iterable<String> rawLines, {
    String? baseDirectory,
    bool allowHeadingAtStart = true,
  }) {
    final blocks = <ContentBlock>[];
    var isFirst = true;
    for (final rawLine in rawLines) {
      final line = NovelTextNormalizer.cleanParagraph(rawLine);
      if (line.isEmpty) continue;

      final mdImg = _mdImageLine.firstMatch(line);
      if (mdImg != null) {
        final imgBytes = resolveLocalOrDataImage(
          mdImg.group(2)!,
          baseDirectory: baseDirectory,
        );
        if (imgBytes != null) {
          blocks.add(
            ContentBlock.illustration(
              bytes: imgBytes,
              caption: mdImg.group(1),
            ),
          );
          isFirst = false;
          continue;
        }
      }
      final bracketImg = _bracketImageLine.firstMatch(line);
      if (bracketImg != null) {
        final imgBytes = resolveLocalOrDataImage(
          bracketImg.group(1)!,
          baseDirectory: baseDirectory,
        );
        if (imgBytes != null) {
          blocks.add(ContentBlock.illustration(bytes: imgBytes));
          isFirst = false;
          continue;
        }
      }

      if (NovelTextNormalizer.isSceneBreak(line)) {
        blocks.add(const ContentBlock(type: ContentBlockType.divider));
        isFirst = false;
        continue;
      }

      if (isFirst && allowHeadingAtStart && isChapterHeading(line)) {
        blocks.add(ContentBlock(type: ContentBlockType.heading2, text: line));
      } else {
        blocks.add(ContentBlock(type: ContentBlockType.paragraph, text: line));
      }
      isFirst = false;
    }
    return blocks;
  }

  static ParsedReflowableBook parse(
    Uint8List bytes, {
    required String fallbackTitle,
    String? baseDirectory,
  }) {
    final text = decodeSmart(bytes)
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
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
      final line = NovelTextNormalizer.cleanParagraph(rawLine);
      if (line.isEmpty) continue;

      final mdImg = _mdImageLine.firstMatch(line);
      if (mdImg != null) {
        final imgBytes = resolveLocalOrDataImage(
          mdImg.group(2)!,
          baseDirectory: baseDirectory,
        );
        if (imgBytes != null) {
          currentBlocks.add(
            ContentBlock.illustration(
              bytes: imgBytes,
              caption: mdImg.group(1),
            ),
          );
          continue;
        }
      }
      final bracketImg = _bracketImageLine.firstMatch(line);
      if (bracketImg != null) {
        final imgBytes = resolveLocalOrDataImage(
          bracketImg.group(1)!,
          baseDirectory: baseDirectory,
        );
        if (imgBytes != null) {
          currentBlocks.add(ContentBlock.illustration(bytes: imgBytes));
          continue;
        }
      }

      if (NovelTextNormalizer.isSceneBreak(line)) {
        currentBlocks.add(const ContentBlock(type: ContentBlockType.divider));
        continue;
      }

      if (line.length <= 48 && _chapterPattern.hasMatch(line)) {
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

/// FictionBook 2 (.fb2 / .fb2.zip) XML e-book parser with full `<binary>`
/// illustration extraction, coverpage inserts, epigraphs, poems, and dividers.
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
      final binaries = _collectBinaries(doc);
      final coverBytes = _extractCoverBytes(doc, binaries);
      return ParsedMetadata(
        title: title,
        author: author.isEmpty ? '未知作者' : author,
        coverBytes: coverBytes,
        coverExtension: coverBytes != null
            ? MediaFormatUtils.detectImageExtension(coverBytes)
            : 'jpg',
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
    final title = _firstText(doc, 'book-title') ?? fallbackTitle;
    final first = _firstText(doc, 'first-name') ?? '';
    final last = _firstText(doc, 'last-name') ?? '';
    final author = '$first $last'.trim();
    final binaries = _collectBinaries(doc);
    final coverBytes = _extractCoverBytes(doc, binaries);

    final chapters = <BookChapter>[];

    // Emit dedicated cover/color-insert page if coverpage defines illustrations
    final coverImages = <ContentBlock>[];
    for (final cp in doc.descendants.whereType<XmlElement>()) {
      if (cp.name.local != 'coverpage') continue;
      for (final img in cp.descendants.whereType<XmlElement>()) {
        if (img.name.local != 'image') continue;
        final bin = _lookupImageBinary(img, binaries);
        if (bin != null) {
          coverImages.add(
            ContentBlock.illustration(
              bytes: bin,
              caption: img.getAttribute('alt') ?? img.getAttribute('title'),
              isFullPage: true,
            ),
          );
        }
      }
    }
    if (coverImages.isNotEmpty) {
      chapters.add(
        BookChapter(index: 0, title: '封面 / 彩插', blocks: coverImages),
      );
    }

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
        String? sectionTitle;

        void walkElement(XmlElement el) {
          final name = el.name.local;
          if (name == 'title') {
            final t = NovelTextNormalizer.cleanParagraph(el.innerText);
            if (t.isNotEmpty) {
              sectionTitle ??= t;
              blocks.add(ContentBlock(type: ContentBlockType.heading2, text: t));
            }
            return;
          }
          if (name == 'subtitle') {
            final t = NovelTextNormalizer.cleanParagraph(el.innerText);
            if (t.isNotEmpty) {
              blocks.add(
                ContentBlock(
                  type: ContentBlockType.heading3,
                  text: t,
                  centered: true,
                ),
              );
            }
            return;
          }
          if (name == 'image') {
            final bin = _lookupImageBinary(el, binaries);
            if (bin != null) {
              blocks.add(
                ContentBlock.illustration(
                  bytes: bin,
                  caption: el.getAttribute('alt') ?? el.getAttribute('title'),
                ),
              );
            }
            return;
          }
          if (name == 'empty-line') {
            blocks.add(const ContentBlock(type: ContentBlockType.divider));
            return;
          }
          if (name == 'epigraph' || name == 'cite') {
            final t = NovelTextNormalizer.cleanParagraph(el.innerText);
            if (t.isNotEmpty) {
              blocks.add(ContentBlock(type: ContentBlockType.quote, text: t));
            }
            return;
          }
          if (name == 'poem' || name == 'stanza') {
            for (final child in el.childElements) {
              if (child.name.local == 'v') {
                final line = NovelTextNormalizer.cleanParagraph(child.innerText);
                if (line.isNotEmpty) {
                  blocks.add(
                    ContentBlock(
                      type: ContentBlockType.quote,
                      text: line,
                    ),
                  );
                }
              } else {
                walkElement(child);
              }
            }
            return;
          }
          if (name == 'p') {
            for (final img in el.descendants.whereType<XmlElement>()) {
              if (img.name.local == 'image') {
                final bin = _lookupImageBinary(img, binaries);
                if (bin != null) {
                  blocks.add(
                    ContentBlock.illustration(
                      bytes: bin,
                      caption:
                          img.getAttribute('alt') ?? img.getAttribute('title'),
                    ),
                  );
                }
              }
            }
            final t = NovelTextNormalizer.cleanParagraph(el.innerText);
            if (t.isNotEmpty) {
              if (NovelTextNormalizer.isSceneBreak(t)) {
                blocks.add(const ContentBlock(type: ContentBlockType.divider));
              } else {
                blocks.add(
                  ContentBlock(type: ContentBlockType.paragraph, text: t),
                );
              }
            }
            return;
          }

          for (final child in el.childElements) {
            walkElement(child);
          }
        }

        for (final child in section.childElements) {
          walkElement(child);
        }

        if (blocks.isNotEmpty) {
          final isImgOnly = blocks.every((b) => b.type == ContentBlockType.image);
          chapters.add(
            BookChapter(
              index: chapters.length,
              title: sectionTitle ?? (isImgOnly ? '插图' : '第 ${chapters.length + 1} 章'),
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
      title: title.isEmpty ? fallbackTitle : title,
      author: author.isEmpty ? '未知作者' : author,
      chapters: chapters,
      coverBytes: coverBytes,
    );
  }

  static Map<String, Uint8List> _collectBinaries(XmlDocument doc) {
    final out = <String, Uint8List>{};
    for (final el in doc.descendants.whereType<XmlElement>()) {
      if (el.name.local != 'binary') continue;
      final id = el.getAttribute('id')?.trim();
      final raw = el.innerText.replaceAll(RegExp(r'\s+'), '');
      if (raw.isEmpty) continue;
      try {
        final decoded = base64Decode(raw);
        if (decoded.isEmpty) continue;
        if (id != null && id.isNotEmpty) {
          out[id.toLowerCase()] = decoded;
        }
      } catch (_) {
        // Ignore malformed binary blocks
      }
    }
    return out;
  }

  static Uint8List? _lookupImageBinary(
    XmlElement imgEl,
    Map<String, Uint8List> binaries,
  ) {
    String? href;
    for (final attr in imgEl.attributes) {
      if (attr.name.local == 'href' || attr.name.local == 'src') {
        final v = attr.value.trim();
        if (v.isNotEmpty) {
          href = v;
          break;
        }
      }
    }
    if (href == null) return null;
    final cleanId = href.startsWith('#') ? href.substring(1) : href;
    return binaries[cleanId.toLowerCase()];
  }

  static Uint8List? _extractCoverBytes(
    XmlDocument doc,
    Map<String, Uint8List> binaries,
  ) {
    for (final cp in doc.descendants.whereType<XmlElement>()) {
      if (cp.name.local != 'coverpage') continue;
      for (final img in cp.descendants.whereType<XmlElement>()) {
        if (img.name.local == 'image') {
          final bin = _lookupImageBinary(img, binaries);
          if (bin != null) return bin;
        }
      }
    }
    return binaries.values.isNotEmpty ? binaries.values.first : null;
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
}
