import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'archive_entry_bytes.dart';
import 'book_content.dart';

/// Lazy EPUB file handle backed by [InputFileStream] + ZIP central directory.
/// Only reads OPF/TOC upfront; chapter XHTML and embedded images are read on demand.
class EpubLazyHandle {
  EpubLazyHandle._(
    this._inputStream,
    this._fileMap,
    this._spine, {
    required this.title,
    required this.author,
  });

  final String title;
  final String author;
  final InputFileStream _inputStream;
  final Map<String, ArchiveFile> _fileMap;
  final List<({String path, String title})> _spine;
  bool _closed = false;

  int get chapterCount => _spine.length;
  List<String> get chapterTitles =>
      _spine.map((e) => e.title).toList(growable: false);
  String chapterResourcePath(int index) => _spine[index].path;

  BookChapter loadChapter(int index) {
    if (_closed) {
      throw StateError('EPUB 文件句柄已关闭');
    }
    if (index < 0 || index >= _spine.length) {
      throw RangeError.index(index, _spine, 'index');
    }
    final spec = _spine[index];
    final entry = _fileMap[spec.path.toLowerCase()];
    if (entry == null) {
      return BookChapter(
        index: index,
        title: spec.title,
        blocks: const [
          ContentBlock(type: ContentBlockType.paragraph, text: '该章节内容缺失。'),
        ],
      );
    }
    final htmlText = EpubParser._decodeText(readEntryBytes(entry));
    final doc = html_parser.parse(htmlText);
    final chapterDir = p.posix.dirname(spec.path);
    final blocks = EpubParser._extractBlocks(doc.body, chapterDir, _fileMap);
    if (blocks.isEmpty) {
      return BookChapter(
        index: index,
        title: spec.title,
        blocks: const [
          ContentBlock(type: ContentBlockType.paragraph, text: ''),
        ],
      );
    }
    final isImageOnly = blocks.every((b) => b.type == ContentBlockType.image);
    final normalizedBlocks = isImageOnly
        ? blocks
              .map(
                (b) => b.imageBytes != null
                    ? ContentBlock(
                        type: ContentBlockType.image,
                        imageBytes: b.imageBytes,
                        imageWidth: b.imageWidth,
                        imageHeight: b.imageHeight,
                        caption: b.caption,
                        isFullPageIllustration: true,
                      )
                    : b,
              )
              .toList()
        : blocks;
    var title = spec.title;
    if (title.isEmpty || title.startsWith('第 ')) {
      for (final b in normalizedBlocks) {
        if (b.type == ContentBlockType.heading1 ||
            b.type == ContentBlockType.heading2) {
          final candidate = b.text.trim();
          if (candidate.isNotEmpty) {
            title = candidate;
            break;
          }
        }
      }
    }
    return BookChapter(index: index, title: title, blocks: normalizedBlocks);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _inputStream.close();
  }
}

/// Pure-Dart EPUB 2 & EPUB 3 parser with metadata, cover, TOC, and XHTML chapter rendering.
class EpubParser {
  const EpubParser._();

  /// Extracts EPUB metadata and cover by reading only the ZIP central directory,
  /// OPF manifest, and cover asset without loading chapter XHTML or illustrations.
  static Future<ParsedMetadata> extractMetadataFromFile(
    String filePath, {
    required String fallbackTitle,
  }) async {
    if (!await File(filePath).exists()) {
      return ParsedMetadata(title: fallbackTitle, author: '未知作者');
    }
    final input = InputFileStream(filePath);
    try {
      final archive = ZipDecoder().decodeStream(input);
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
    } finally {
      await input.close();
    }
  }

  /// Probe spine titles and empty chapters off the UI isolate. Return only
  /// the small directory, never a live file descriptor or parsed XHTML.
  static Future<EpubLazyHandle> openLazyFile(
    String filePath, {
    required String fallbackTitle,
  }) async {
    final index = await Isolate.run(() => _indexSpine(filePath, fallbackTitle));
    final handle = InputFileStream(filePath);
    try {
      final files = _buildFileMap(ZipDecoder().decodeStream(handle));
      return EpubLazyHandle._(
        handle,
        files,
        index.spine,
        title: index.title,
        author: index.author,
      );
    } catch (_) {
      await handle.close();
      rethrow;
    }
  }

  static Future<
    ({List<({String path, String title})> spine, String title, String author})
  >
  _indexSpine(String filePath, String fallbackTitle) async {
    final input = InputFileStream(filePath);
    try {
      final archive = ZipDecoder().decodeStream(input);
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
      final title = (_firstTextByLocalName(opfXml, 'title') ?? fallbackTitle)
          .trim();
      final author = (_firstTextByLocalName(opfXml, 'creator') ?? '未知作者')
          .trim();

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

      final tocLabels = _parseTocLabels(manifest, opfDir, fileMap);
      final spineHrefs = <String>[];
      for (final ref in opfXml.descendants.whereType<XmlElement>()) {
        if (ref.name.local != 'itemref') continue;
        final idref = ref.getAttribute('idref');
        if (idref == null) continue;
        final item = manifest[idref];
        if (item == null) continue;
        final resolved = _resolveZipPath(opfDir, item.href);
        if (fileMap.containsKey(resolved.toLowerCase())) {
          spineHrefs.add(resolved);
        }
      }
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
      if (spineHrefs.isEmpty) {
        throw const FormatException('该 EPUB 文件未解析到可显示的章节');
      }

      final spine = <({String path, String title})>[];
      for (final path in spineHrefs) {
        final entry = fileMap[path.toLowerCase()];
        if (entry == null) continue;
        // Lightweight text-only scan of XHTML (never decodes embedded images!)
        // so empty spine items are skipped and titles match EpubParser.parse
        // 100%, keeping v1.5 chapterIndex & chapterKey parity intact.
        final probe = _probeSpineChapterMeta(
          _decodeText(readEntryBytes(entry)),
          tocTitle: tocLabels[path.toLowerCase()],
          chapterDir: p.posix.dirname(path),
          fileMap: fileMap,
          currentChapterCount: spine.length,
        );
        if (probe == null) continue;
        spine.add((path: path, title: probe));
      }
      if (spine.isEmpty) {
        throw const FormatException('该 EPUB 文件未解析到可显示的章节');
      }

      return (
        spine: spine,
        title: title.isEmpty ? fallbackTitle : title,
        author: author.isEmpty ? '未知作者' : author,
      );
    } finally {
      await input.close();
    }
  }

  /// Probes an EPUB spine XHTML file without reading any image bytes to
  /// determine whether it has displayable content and its exact chapter title
  /// matching [parse]. Returns `null` if the spine item would yield 0 blocks.
  static String? _probeSpineChapterMeta(
    String htmlText, {
    required String? tocTitle,
    required String chapterDir,
    required Map<String, ArchiveFile> fileMap,
    required int currentChapterCount,
  }) {
    final doc = html_parser.parse(htmlText);
    final body = doc.body;
    if (body == null) return null;

    var hasText = false;
    var hasImage = false;
    String? headingTitle;

    for (final el in body.querySelectorAll('h1, h2')) {
      final t = el.text.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (t.isNotEmpty) {
        headingTitle = t;
        hasText = true;
        break;
      }
    }
    if (!hasText) {
      final plain = body.text
          .replaceAll(RegExp(r'[\s\u00A0\u3000]+'), '')
          .trim();
      hasText = plain.isNotEmpty;
    }
    for (final img in body.querySelectorAll('img, image')) {
      final rawSrc =
          img.attributes['src'] ??
          img.attributes['xlink:href'] ??
          img.attributes['href'];
      if (rawSrc == null || rawSrc.trim().isEmpty) continue;
      if (rawSrc.trim().toLowerCase().startsWith('data:image/')) {
        hasImage = true;
        break;
      }
      final resolved = _resolveZipPath(
        chapterDir,
        Uri.decodeFull(rawSrc.split('#').first.split('?').first.trim()),
      );
      if (fileMap.containsKey(resolved.toLowerCase())) {
        hasImage = true;
        break;
      }
    }

    if (!hasText && !hasImage) return null;

    var chapterTitle = tocTitle?.trim();
    if (chapterTitle == null || chapterTitle.isEmpty) {
      chapterTitle = headingTitle;
    }
    if (chapterTitle == null || chapterTitle.isEmpty) {
      final htmlTitle = doc.querySelector('title')?.text.trim();
      if (htmlTitle != null &&
          htmlTitle.isNotEmpty &&
          htmlTitle.toLowerCase() != 'unknown' &&
          htmlTitle.toLowerCase() != 'untitled') {
        chapterTitle = htmlTitle;
      }
    }
    if (chapterTitle == null || chapterTitle.isEmpty) {
      if (!hasText && hasImage) {
        chapterTitle = currentChapterCount == 0 ? '封面 / 彩插' : '插图';
      } else {
        chapterTitle = '第 ${currentChapterCount + 1} 节';
      }
    }
    return chapterTitle;
  }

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

    final title = (_firstTextByLocalName(opfXml, 'title') ?? fallbackTitle)
        .trim();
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

      final htmlText = _decodeText(readEntryBytes(entry));
      final doc = html_parser.parse(htmlText);
      final chapterDir = p.posix.dirname(chapterPath);
      final blocks = _extractBlocks(doc.body, chapterDir, fileMap);

      if (blocks.isEmpty) continue;

      final isImageOnlyChapter = blocks.every(
        (b) => b.type == ContentBlockType.image,
      );
      final normalizedBlocks = isImageOnlyChapter
          ? blocks
                .map(
                  (b) => b.imageBytes != null
                      ? ContentBlock(
                          type: ContentBlockType.image,
                          imageBytes: b.imageBytes,
                          imageWidth: b.imageWidth,
                          imageHeight: b.imageHeight,
                          caption: b.caption,
                          isFullPageIllustration: true,
                        )
                      : b,
                )
                .toList()
          : blocks;

      // Determine best chapter title: TOC label -> first heading -> <title> -> fallback
      var chapterTitle = tocLabels[chapterPath.toLowerCase()];
      if (chapterTitle == null || chapterTitle.isEmpty) {
        for (final b in normalizedBlocks) {
          if (b.type == ContentBlockType.heading1 ||
              b.type == ContentBlockType.heading2) {
            chapterTitle = b.text.trim();
            break;
          }
        }
      }
      if (chapterTitle == null || chapterTitle.isEmpty) {
        final htmlTitle = doc.querySelector('title')?.text.trim();
        if (htmlTitle != null &&
            htmlTitle.isNotEmpty &&
            htmlTitle.toLowerCase() != 'unknown' &&
            htmlTitle.toLowerCase() != 'untitled') {
          chapterTitle = htmlTitle;
        }
      }
      if (chapterTitle == null || chapterTitle.isEmpty) {
        if (isImageOnlyChapter) {
          chapterTitle = chapters.isEmpty ? '封面 / 彩插' : '插图';
        } else {
          chapterTitle = '第 ${chapters.length + 1} 节';
        }
      }

      chapters.add(
        BookChapter(
          index: chapters.length,
          title: chapterTitle,
          blocks: normalizedBlocks,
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
        return (readEntryBytes(entry), ext.isEmpty ? 'jpg' : ext);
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

    Uint8List? resolveImageBytes(String rawSrc) {
      final cleaned = rawSrc.trim();
      if (cleaned.isEmpty) return null;
      if (cleaned.toLowerCase().startsWith('data:image/') &&
          cleaned.contains('base64,')) {
        try {
          final b64 = cleaned
              .split('base64,')
              .last
              .replaceAll(RegExp(r'\s+'), '');
          return base64Decode(b64);
        } catch (_) {
          return null;
        }
      }

      final stripped = cleaned.split('#').first.split('?').first.trim();
      if (stripped.isEmpty) return null;
      final decoded = _safeDecodeUri(stripped);
      final candidates = <String>{
        _resolveZipPath(chapterDir, decoded).toLowerCase(),
        _resolveZipPath(chapterDir, stripped).toLowerCase(),
        _normalizeZipPath(decoded).toLowerCase(),
      };
      for (final path in candidates) {
        final exact = fileMap[path];
        if (exact != null) {
          return readEntryBytes(exact);
        }
      }
      // Fuzzy fallback for fan-translated light-novel EPUBs with mismatched
      // relative prefixes (e.g. `Images/01.jpg` vs `OEBPS/Images/01.jpg`).
      final baseName = p.posix.basename(decoded).toLowerCase();
      if (baseName.isNotEmpty) {
        final suffix = '/$baseName';
        for (final entry in fileMap.entries) {
          if (entry.key == baseName || entry.key.endsWith(suffix)) {
            return readEntryBytes(entry.value);
          }
        }
      }
      return null;
    }

    String? imageSrcOf(dom.Element el) {
      for (final key in const [
        'src',
        'xlink:href',
        'href',
        'data-src',
        'data-original',
      ]) {
        final val = el.attributes[key]?.trim();
        if (val != null && val.isNotEmpty) return val;
      }
      for (final entry in el.attributes.entries) {
        final k = entry.key.toString().toLowerCase();
        if (k.endsWith(':href') || k == 'href' || k == 'src') {
          final v = entry.value.trim();
          if (v.isNotEmpty) return v;
        }
      }
      return null;
    }

    void addParagraphOrDivider(String rawText, {bool centered = false}) {
      final t = NovelTextNormalizer.cleanParagraph(rawText);
      if (t.isEmpty) return;
      if (NovelTextNormalizer.isSceneBreak(t)) {
        blocks.add(const ContentBlock(type: ContentBlockType.divider));
      } else {
        blocks.add(
          ContentBlock(
            type: ContentBlockType.paragraph,
            text: t,
            centered: centered,
          ),
        );
      }
    }

    void emitImageElement(
      dom.Element imgEl, {
      String? explicitCaption,
      bool isFullPage = false,
    }) {
      final src = imageSrcOf(imgEl);
      if (src == null) return;
      final bytes = resolveImageBytes(src);
      if (bytes == null || bytes.isEmpty) return;
      blocks.add(
        ContentBlock.illustration(
          bytes: bytes,
          caption: explicitCaption ?? imgEl.attributes['alt'],
          isFullPage: isFullPage,
        ),
      );
    }

    bool isCenteredElement(dom.Element el) {
      final cls = (el.attributes['class'] ?? '').toLowerCase();
      final style = (el.attributes['style'] ?? '').toLowerCase();
      final align = (el.attributes['align'] ?? '').toLowerCase();
      return el.localName?.toLowerCase() == 'center' ||
          align == 'center' ||
          cls.contains('center') ||
          cls.contains('duokan-image') ||
          style.contains('text-align:center') ||
          style.contains('text-align: center');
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
        emitImageElement(node);
        return;
      }

      if (tag == 'svg') {
        final imgs = node.querySelectorAll('image, img');
        for (final img in imgs) {
          emitImageElement(img, isFullPage: true);
        }
        return;
      }

      if (tag == 'figure') {
        final captionEl = node.querySelector('figcaption');
        final caption = captionEl != null
            ? _extractInlineWithRuby(captionEl)
            : null;
        final imgs = node.querySelectorAll('img, image');
        if (imgs.isNotEmpty) {
          for (var i = 0; i < imgs.length; i++) {
            emitImageElement(
              imgs[i],
              explicitCaption: i == imgs.length - 1 ? caption : null,
            );
          }
          return;
        }
        for (final child in node.nodes) {
          walk(child);
        }
        return;
      }

      if (tag == 'hr') {
        blocks.add(const ContentBlock(type: ContentBlockType.divider));
        return;
      }

      if (tag == 'h1' || tag == 'h2' || tag == 'h3' || tag == 'h4') {
        final imgs = node.querySelectorAll('img, image');
        for (final img in imgs) {
          emitImageElement(img);
        }
        final t = _extractInlineWithRuby(node);
        if (t.isNotEmpty) {
          blocks.add(
            ContentBlock(
              type: tag == 'h1'
                  ? ContentBlockType.heading1
                  : tag == 'h2'
                  ? ContentBlockType.heading2
                  : ContentBlockType.heading3,
              text: t,
              centered: isCenteredElement(node),
            ),
          );
        }
        return;
      }

      if (tag == 'blockquote') {
        for (final img in node.querySelectorAll('img, image')) {
          emitImageElement(img);
        }
        final t = _extractInlineWithRuby(node);
        if (t.isNotEmpty) {
          blocks.add(ContentBlock(type: ContentBlockType.quote, text: t));
        }
        return;
      }

      if (tag == 'p' || tag == 'li') {
        final centered = isCenteredElement(node);
        // Preserve interleaved order of inline text & images inside <p>
        final imgs = node.querySelectorAll('img, image, svg');
        if (imgs.isNotEmpty) {
          final textBuf = StringBuffer();
          void flushText() {
            final t = NovelTextNormalizer.cleanParagraph(textBuf.toString());
            textBuf.clear();
            if (t.isEmpty) return;
            addParagraphOrDivider(tag == 'li' ? '• $t' : t, centered: centered);
          }

          void walkInline(dom.Node child) {
            if (child is dom.Text) {
              textBuf.write(child.text);
              return;
            }
            if (child is! dom.Element) return;
            final ct = child.localName?.toLowerCase() ?? '';
            if (ct == 'img' || ct == 'image') {
              flushText();
              emitImageElement(child);
            } else if (ct == 'svg') {
              flushText();
              for (final svgImg in child.querySelectorAll('image, img')) {
                emitImageElement(svgImg, isFullPage: true);
              }
            } else if (ct == 'br') {
              flushText();
            } else if (ct == 'ruby') {
              textBuf.write(_extractRuby(child));
            } else {
              for (final grand in child.nodes) {
                walkInline(grand);
              }
            }
          }

          for (final child in node.nodes) {
            walkInline(child);
          }
          flushText();
          return;
        }

        final t = _extractInlineWithRuby(node);
        if (t.isNotEmpty) {
          addParagraphOrDivider(tag == 'li' ? '• $t' : t, centered: centered);
        }
        return;
      }

      // Container tags (div, section, article, center, a, span, table, etc.)
      // ALWAYS recurse when the subtree contains any image/svg or block tag so
      // wrapped light-novel illustrations like `<div><a><img/></a></div>` are
      // never silently dropped!
      final hasEmbeddedMedia = node.querySelector('img, image, svg') != null;
      final hasBlockChildren =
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
              'table',
              'tbody',
              'tr',
              'td',
            }.contains(ct);
          });

      if (hasBlockChildren) {
        for (final child in node.nodes) {
          walk(child);
        }
      } else {
        final t = _extractInlineWithRuby(node);
        if (t.isNotEmpty) {
          addParagraphOrDivider(t, centered: isCenteredElement(node));
        }
      }
    }

    for (final child in body.nodes) {
      walk(child);
    }

    return blocks;
  }

  static String _extractInlineWithRuby(dom.Element element) {
    final buf = StringBuffer();
    void collect(dom.Node node) {
      if (node is dom.Text) {
        buf.write(node.text);
        return;
      }
      if (node is! dom.Element) return;
      final tag = node.localName?.toLowerCase() ?? '';
      if (tag == 'script' || tag == 'style' || tag == 'rp') return;
      if (tag == 'br') {
        buf.write('\n');
        return;
      }
      if (tag == 'ruby') {
        buf.write(_extractRuby(node));
        return;
      }
      for (final child in node.nodes) {
        collect(child);
      }
    }

    collect(element);
    return NovelTextNormalizer.cleanParagraph(buf.toString());
  }

  /// Formats Japanese/Chinese light-novel `<ruby>漢字<rp>(</rp><rt>かんじ</rt><rp>)</rp></ruby>`
  /// cleanly as `漢字（かんじ）` instead of raw concatenated text.
  static String _extractRuby(dom.Element rubyEl) {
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

  static String _safeDecodeUri(String input) {
    try {
      return Uri.decodeFull(input);
    } catch (_) {
      return input;
    }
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
