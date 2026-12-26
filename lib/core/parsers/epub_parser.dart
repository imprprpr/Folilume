import 'dart:convert';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';
import 'book_content.dart';

/// Pure-Dart EPUB 2 & EPUB 3 parser with metadata, cover, TOC, and XHTML chapter rendering.
class EpubParser {
  const EpubParser._();

  static ParsedMetadata extractMetadata(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    try {
      final archive = ZipDecoder().decodeBytes(bytes);
      final fileMap = _buildFileMap(archive);
      final opfPath = _locateOpfPath(fileMap);
      if (opfPath == null) {
        return ParsedMetadata(title: fallbackTitle, author: '未知作者');
      }

      final opfEntry = fileMap[opfPath.toLowerCase()];
      if (opfEntry == null) {
        return ParsedMetadata(title: fallbackTitle, author: '未知作者');
      }

      final opfXml = XmlDocument.parse(_decodeText(opfEntry.content));
      final opfDir = p.posix.dirname(opfPath);
      final title = _firstTextByLocalName(opfXml, 'title') ?? fallbackTitle;
      final author = _firstTextByLocalName(opfXml, 'creator') ?? '未知作者';
      final cover = _extractCover(opfXml, opfDir, fileMap);

      return ParsedMetadata(
        title: title.trim().isEmpty ? fallbackTitle : title.trim(),
        author: author.trim().isEmpty ? '未知作者' : author.trim(),
        coverBytes: cover?.$1,
        coverExtension: cover?.$2 ?? 'jpg',
      );
    } catch (_) {
      return ParsedMetadata(title: fallbackTitle, author: '未知作者');
    }
  }

  static ParsedReflowableBook parse(
    Uint8List bytes, {
    required String fallbackTitle,
  }) {
    final archive = ZipDecoder().decodeBytes(bytes);
    final fileMap = _buildFileMap(archive);
    final opfPath = _locateOpfPath(fileMap);
    if (opfPath == null) {
      throw const FormatException('无法在 EPUB 中定位 OPF 清单文件');
    }

    final opfEntry = fileMap[opfPath.toLowerCase()];
    if (opfEntry == null) {
      throw const FormatException('OPF 清单文件缺失');
    }

    final opfXml = XmlDocument.parse(_decodeText(opfEntry.content));
    final opfDir = p.posix.dirname(opfPath);

    final title =
        (_firstTextByLocalName(opfXml, 'title') ?? fallbackTitle).trim();
    final author = (_firstTextByLocalName(opfXml, 'creator') ?? '未知作者').trim();
    final cover = _extractCover(opfXml, opfDir, fileMap);

    // Build manifest id -> manifest item info
    final manifest = <String, _ManifestItem>{};
    for (final item in opfXml.descendants.whereType<XmlElement>()) {
      if (item.name.local != 'item') continue;
      final id = item.getAttribute('id');
      final href = item.getAttribute('href');
      if (id == null || href == null) continue;
      manifest[id] = _ManifestItem(
        id: id,
        href: Uri.decodeFull(href),
        mediaType: item.getAttribute('media-type') ?? '',
        properties: item.getAttribute('properties') ?? '',
      );
    }

    // Parse TOC labels (EPUB3 nav or EPUB2 NCX)
    final tocLabels = _parseTocLabels(manifest, opfDir, fileMap);

    // Read spine order
    final spineHrefs = <String>[];
    for (final ref in opfXml.descendants.whereType<XmlElement>()) {
      if (ref.name.local != 'itemref') continue;
      final idref = ref.getAttribute('idref');
      if (idref == null) continue;
      final item = manifest[idref];
      if (item == null) continue;
      spineHrefs.add(_resolveZipPath(opfDir, item.href));
    }

    // Fallback if spine is empty: collect all xhtml/html files in archive
    if (spineHrefs.isEmpty) {
      for (final file in archive.files) {
        if (!file.isFile) continue;
        final lower = file.name.toLowerCase();
        if (lower.endsWith('.xhtml') ||
            lower.endsWith('.html') ||
            lower.endsWith('.htm')) {
          spineHrefs.add(file.name);
        }
      }
      spineHrefs.sort();
    }

    final chapters = <BookChapter>[];
    for (final chapterPath in spineHrefs) {
      final entry = fileMap[chapterPath.toLowerCase()];
      if (entry == null) continue;

      final htmlText = _decodeText(entry.content);
      final doc = html_parser.parse(htmlText);
      final chapterDir = p.posix.dirname(chapterPath);
      final blocks = _extractBlocks(doc.body, chapterDir, fileMap);

      if (blocks.isEmpty) continue;

      // Determine best chapter title: TOC label -> first heading -> <title> -> fallback
      var chapterTitle = tocLabels[chapterPath.toLowerCase()];
      if (chapterTitle == null || chapterTitle.isEmpty) {
        for (final b in blocks) {
          if (b.type == ContentBlockType.heading1 ||
              b.type == ContentBlockType.heading2) {
            chapterTitle = b.text.trim();
            break;
          }
        }
      }
      if (chapterTitle == null || chapterTitle.isEmpty) {
        final htmlTitle = doc.querySelector('title')?.text.trim();
        if (htmlTitle != null && htmlTitle.isNotEmpty) {
          chapterTitle = htmlTitle;
        }
      }
      chapterTitle ??= '第 ${chapters.length + 1} 节';

      chapters.add(
        BookChapter(
          index: chapters.length,
          title: chapterTitle,
          blocks: blocks,
        ),
      );
    }

    if (chapters.isEmpty) {
      chapters.add(
        const BookChapter(
          index: 0,
          title: '正文',
          blocks: [
            ContentBlock(
              type: ContentBlockType.paragraph,
              text: '该 EPUB 文件未解析到可显示的文本内容（可能是纯扫描版或受 DRM 加密保护）。',
            ),
          ],
        ),
      );
    }

    return ParsedReflowableBook(
      title: title.isEmpty ? fallbackTitle : title,
      author: author.isEmpty ? '未知作者' : author,
      chapters: chapters,
      coverBytes: cover?.$1,
    );
  }

  static Map<String, ArchiveFile> _buildFileMap(Archive archive) {
    final map = <String, ArchiveFile>{};
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final normalized = _normalizeZipPath(file.name);
      map[normalized.toLowerCase()] = file;
    }
    return map;
  }

  static String? _locateOpfPath(Map<String, ArchiveFile> fileMap) {
    final container = fileMap['meta-inf/container.xml'];
    if (container != null) {
      try {
        final doc = XmlDocument.parse(_decodeText(container.content));
        for (final el in doc.descendants.whereType<XmlElement>()) {
          if (el.name.local == 'rootfile') {
            final fullPath = el.getAttribute('full-path');
            if (fullPath != null && fullPath.isNotEmpty) {
              return _normalizeZipPath(Uri.decodeFull(fullPath));
            }
          }
        }
      } catch (_) {
        // Fallback below
      }
    }

    for (final key in fileMap.keys) {
      if (key.endsWith('.opf')) return key;
    }
    return null;
  }

  static (Uint8List, String)? _extractCover(
    XmlDocument opfXml,
    String opfDir,
    Map<String, ArchiveFile> fileMap,
  ) {
    String? coverId;
    for (final meta in opfXml.descendants.whereType<XmlElement>()) {
      if (meta.name.local == 'meta' && meta.getAttribute('name') == 'cover') {
        coverId = meta.getAttribute('content');
        break;
      }
    }

    String? coverHref;
    for (final item in opfXml.descendants.whereType<XmlElement>()) {
      if (item.name.local != 'item') continue;
      final id = item.getAttribute('id') ?? '';
      final props = item.getAttribute('properties') ?? '';
      final media = item.getAttribute('media-type') ?? '';
      final href = item.getAttribute('href') ?? '';
      if (!media.startsWith('image/')) continue;

      if (props.contains('cover-image') || (coverId != null && id == coverId)) {
        coverHref = Uri.decodeFull(href);
        break;
      }
      if (coverHref == null &&
          (id.toLowerCase().contains('cover') ||
              href.toLowerCase().contains('cover'))) {
        coverHref = Uri.decodeFull(href);
      }
    }

    if (coverHref != null) {
      final resolved = _resolveZipPath(opfDir, coverHref).toLowerCase();
      final entry = fileMap[resolved];
      if (entry != null) {
        final ext = p.posix.extension(resolved).replaceAll('.', '');
        return (
          Uint8List.fromList(entry.content as List<int>),
          ext.isEmpty ? 'jpg' : ext,
        );
      }
    }
    return null;
  }

  static Map<String, String> _parseTocLabels(
    Map<String, _ManifestItem> manifest,
    String opfDir,
    Map<String, ArchiveFile> fileMap,
  ) {
    final labels = <String, String>{};

    // 1. Try EPUB3 nav.xhtml
    final navItem = manifest.values.cast<_ManifestItem?>().firstWhere(
          (i) => i != null && i.properties.split(' ').contains('nav'),
          orElse: () => null,
        );
    if (navItem != null) {
      final navPath = _resolveZipPath(opfDir, navItem.href);
      final navDir = p.posix.dirname(navPath);
      final navFile = fileMap[navPath.toLowerCase()];
      if (navFile != null) {
        final doc = html_parser.parse(_decodeText(navFile.content));
        for (final a in doc.querySelectorAll('nav a[href]')) {
          final rawHref = a.attributes['href'] ?? '';
          final cleanHref = Uri.decodeFull(rawHref.split('#').first);
          if (cleanHref.isEmpty) continue;
          final resolved = _resolveZipPath(navDir, cleanHref).toLowerCase();
          final text = _cleanInlineText(a.text);
          if (text.isNotEmpty) {
            labels.putIfAbsent(resolved, () => text);
          }
        }
      }
    }

    // 2. Fallback / supplement with EPUB2 NCX
    final ncxItem = manifest.values.cast<_ManifestItem?>().firstWhere(
          (i) =>
              i != null &&
              (i.mediaType == 'application/x-dtbncx+xml' ||
                  i.href.toLowerCase().endsWith('.ncx')),
          orElse: () => null,
        );
    if (ncxItem != null) {
      final ncxPath = _resolveZipPath(opfDir, ncxItem.href);
      final ncxDir = p.posix.dirname(ncxPath);
      final ncxFile = fileMap[ncxPath.toLowerCase()];
      if (ncxFile != null) {
        try {
          final ncxDoc = XmlDocument.parse(_decodeText(ncxFile.content));
          for (final navPoint in ncxDoc.descendants.whereType<XmlElement>()) {
            if (navPoint.name.local != 'navPoint') continue;
            final labelText = _firstTextByLocalName(navPoint, 'text');
            final contentEl = navPoint.descendants
                .whereType<XmlElement>()
                .cast<XmlElement?>()
                .firstWhere(
                  (e) => e?.name.local == 'content',
                  orElse: () => null,
                );
            final src = contentEl?.getAttribute('src');
            if (labelText == null || src == null) continue;
            final cleanSrc = Uri.decodeFull(src.split('#').first);
            final resolved = _resolveZipPath(ncxDir, cleanSrc).toLowerCase();
            final trimmed = _cleanInlineText(labelText);
            if (trimmed.isNotEmpty) {
              labels.putIfAbsent(resolved, () => trimmed);
            }
          }
        } catch (_) {
          // Ignore malformed NCX
        }
      }
    }

    return labels;
  }

  static List<ContentBlock> _extractBlocks(
    dom.Element? body,
    String chapterDir,
    Map<String, ArchiveFile> fileMap,
  ) {
    if (body == null) return const [];
    final blocks = <ContentBlock>[];

    void walk(dom.Node node) {
      if (node is dom.Text) {
        final t = _cleanInlineText(node.text);
        if (t.isNotEmpty) {
          blocks.add(ContentBlock(type: ContentBlockType.paragraph, text: t));
        }
        return;
      }
      if (node is! dom.Element) return;

      final tag = node.localName?.toLowerCase() ?? '';
      if (tag == 'script' || tag == 'style' || tag == 'head') return;

      if (tag == 'img' || tag == 'image') {
        final src = node.attributes['src'] ??
            node.attributes['xlink:href'] ??
            node.attributes['href'];
        if (src != null && src.isNotEmpty) {
          final resolved =
              _resolveZipPath(chapterDir, Uri.decodeFull(src)).toLowerCase();
          final imgFile = fileMap[resolved];
          if (imgFile != null) {
            blocks.add(
              ContentBlock(
                type: ContentBlockType.image,
                imageBytes: Uint8List.fromList(imgFile.content as List<int>),
                caption: node.attributes['alt'],
              ),
            );
          }
        }
        return;
      }

      if (tag == 'hr') {
        blocks.add(const ContentBlock(type: ContentBlockType.divider));
        return;
      }

      if (tag == 'h1' || tag == 'h2' || tag == 'h3' || tag == 'h4') {
        final t = _cleanInlineText(node.text);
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
        final t = _cleanInlineText(node.text);
        if (t.isNotEmpty) {
          blocks.add(ContentBlock(type: ContentBlockType.quote, text: t));
        }
        return;
      }

      if (tag == 'p' || tag == 'li') {
        // Check for embedded images inside paragraphs
        for (final img in node.querySelectorAll('img, image')) {
          walk(img);
        }
        final t = _cleanInlineText(node.text);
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

      if (tag == 'svg') {
        for (final img in node.querySelectorAll('image')) {
          walk(img);
        }
        return;
      }

      // Container tags (div, section, article, body, etc.)
      final hasBlockChildren = node.children.any((c) {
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
          'svg',
          'figure',
          'hr',
        }.contains(ct);
      });

      if (hasBlockChildren) {
        for (final child in node.nodes) {
          walk(child);
        }
      } else {
        final t = _cleanInlineText(node.text);
        if (t.isNotEmpty) {
          blocks.add(ContentBlock(type: ContentBlockType.paragraph, text: t));
        }
      }
    }

    for (final child in body.nodes) {
      walk(child);
    }

    return blocks;
  }

  static String? _firstTextByLocalName(XmlNode node, String localName) {
    for (final el in node.descendants.whereType<XmlElement>()) {
      if (el.name.local == localName) {
        final txt = el.innerText.trim();
        if (txt.isNotEmpty) return txt;
      }
    }
    return null;
  }

  static String _decodeText(dynamic raw) {
    final bytes = raw is Uint8List ? raw : Uint8List.fromList(raw as List<int>);
    return utf8.decode(bytes, allowMalformed: true);
  }

  static String _cleanInlineText(String raw) {
    return raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static String _normalizeZipPath(String rawPath) {
    var clean = rawPath.replaceAll('\\', '/');
    while (clean.startsWith('/')) {
      clean = clean.substring(1);
    }
    return p.posix.normalize(clean);
  }

  static String _resolveZipPath(String baseDir, String relativeHref) {
    if (baseDir == '.' || baseDir.isEmpty) {
      return _normalizeZipPath(relativeHref);
    }
    return _normalizeZipPath(p.posix.join(baseDir, relativeHref));
  }
}

class _ManifestItem {
  const _ManifestItem({
    required this.id,
    required this.href,
    required this.mediaType,
    required this.properties,
  });

  final String id;
  final String href;
  final String mediaType;
  final String properties;
}
