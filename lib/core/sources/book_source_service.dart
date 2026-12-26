import 'dart:convert';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';
import '../models/book_source.dart';
import 'manga_source_engine.dart';

/// Standards-based book source client supporting:
/// - Gutendex (Project Gutenberg public-domain JSON API)
/// - OPDS 1.2 Atom XML catalogs (Calibre, Kavita, Komga, Standard Ebooks, etc.)
/// - User-defined custom JSON book source rules
class BookSourceService {
  BookSourceService({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  Map<String, String> _headersForSource(BookSource? source) {
    final headers = <String, String>{
      'User-Agent': source?.effectiveUserAgent ?? BookSource.defaultUserAgent,
      'Accept': 'application/json, application/atom+xml, application/xml, */*',
    };
    if (source != null) {
      if (source.cookieHeader.trim().isNotEmpty) {
        headers['Cookie'] = source.cookieHeader.trim();
      }
      if (source.authUsername.trim().isNotEmpty) {
        final raw = '${source.authUsername.trim()}:${source.authPassword}';
        headers['Authorization'] = 'Basic ${base64Encode(utf8.encode(raw))}';
      }
    }
    return headers;
  }

  Future<List<RemoteBookEntry>> searchOrBrowse(
    BookSource source, {
    String query = '',
  }) async {
    if (source.rateLimitDownload) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    final trimmed = query.trim();
    if (source.type == BookSourceType.legadoJs) {
      final mangaResults = trimmed.isEmpty
          ? await const MangaSourceEngine().explore(source)
          : await const MangaSourceEngine().search(source, trimmed);
      return mangaResults.map((r) {
        final summaryParts = <String>[
          if (r.latestChapter.isNotEmpty) '最新：${r.latestChapter}',
          if (r.intro.isNotEmpty) r.intro,
        ];
        return RemoteBookEntry(
          id: '${source.id}_${r.bookUrl.hashCode}',
          title: r.title,
          author: r.author,
          summary: summaryParts.join(' · '),
          coverUrl: r.coverUrl,
          downloadUrl: r.bookUrl,
          formatExtension: 'manga',
          sourceId: source.id,
          sourceName: source.name,
          language: r.kind,
        );
      }).toList();
    }
    final targetUrl = trimmed.isEmpty
        ? source.baseUrl
        : source.searchUrlTemplate.replaceAll(
            '{query}',
            Uri.encodeQueryComponent(trimmed),
          );

    final uri = Uri.parse(targetUrl);
    final response = await _client
        .get(uri, headers: _headersForSource(source))
        .timeout(const Duration(seconds: 20));

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('书源响应错误 (HTTP ${response.statusCode})');
    }

    final bodyText = utf8.decode(response.bodyBytes, allowMalformed: true);
    switch (source.type) {
      case BookSourceType.gutendex:
        return parseGutendexJson(bodyText, source);
      case BookSourceType.opds:
        return parseOpdsXml(bodyText, source, baseUri: uri);
      case BookSourceType.customJson:
        return parseCustomJson(bodyText, source, baseUri: uri);
      case BookSourceType.legadoJs:
        throw StateError('JS/Jsoup 网页书源应由 MangaSourceEngine 处理');
    }
  }

  Future<Uint8List> downloadBytes(String url, {BookSource? source}) async {
    if (source?.rateLimitDownload ?? false) {
      await Future<void>.delayed(const Duration(milliseconds: 800));
    }
    final response = await _client
        .get(Uri.parse(url), headers: _headersForSource(source))
        .timeout(const Duration(seconds: 45));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('下载失败 (HTTP ${response.statusCode})');
    }
    return response.bodyBytes;
  }

  Future<Uint8List?> downloadOptionalCover(
    String? url, {
    BookSource? source,
  }) async {
    if (url == null || url.trim().isEmpty) return null;
    try {
      final response = await _client
          .get(Uri.parse(url), headers: _headersForSource(source))
          .timeout(const Duration(seconds: 12));
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return response.bodyBytes;
      }
    } catch (_) {}
    return null;
  }

  static List<RemoteBookEntry> parseGutendexJson(
    String jsonText,
    BookSource source,
  ) {
    final decoded = jsonDecode(jsonText) as Map<String, dynamic>;
    final results = (decoded['results'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>();

    final entries = <RemoteBookEntry>[];
    for (final item in results) {
      final formats = (item['formats'] as Map<String, dynamic>? ?? const {});
      String? downloadUrl;
      var ext = 'epub';

      // Prefer EPUB3 / EPUB, fallback to plain text
      for (final entry in formats.entries) {
        final mime = entry.key.toLowerCase();
        final url = entry.value?.toString() ?? '';
        if (url.isEmpty || url.endsWith('.zip')) continue;
        if (mime.contains('epub')) {
          downloadUrl = url;
          ext = 'epub';
          break;
        }
      }
      if (downloadUrl == null) {
        for (final entry in formats.entries) {
          final mime = entry.key.toLowerCase();
          final url = entry.value?.toString() ?? '';
          if (mime.startsWith('text/plain') && url.isNotEmpty) {
            downloadUrl = url;
            ext = 'txt';
            break;
          }
        }
      }
      if (downloadUrl == null) continue;

      final authorsList = (item['authors'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map((a) => a['name']?.toString() ?? '')
          .where((s) => s.isNotEmpty)
          .toList();

      final coverUrl = formats['image/jpeg']?.toString() ??
          formats['image/png']?.toString();
      final subjects = (item['subjects'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .take(2)
          .join(' · ');
      final langs = (item['languages'] as List<dynamic>? ?? const [])
          .map((e) => e.toString().toUpperCase())
          .join('/');

      entries.add(
        RemoteBookEntry(
          id: '${source.id}_${item['id']}',
          title: item['title']?.toString().trim() ?? '未命名书籍',
          author: authorsList.isEmpty ? '未知作者' : authorsList.join(', '),
          summary: subjects,
          coverUrl: coverUrl,
          downloadUrl: downloadUrl,
          formatExtension: ext,
          sourceId: source.id,
          sourceName: source.name,
          language: langs,
        ),
      );
    }
    return entries;
  }

  static List<RemoteBookEntry> parseOpdsXml(
    String xmlText,
    BookSource source, {
    required Uri baseUri,
  }) {
    final doc = XmlDocument.parse(xmlText);
    final entries = <RemoteBookEntry>[];

    for (final entry in doc.descendants.whereType<XmlElement>()) {
      if (entry.name.local != 'entry') continue;

      final title = _firstChildText(entry, 'title') ?? '未命名书籍';
      final id = _firstChildText(entry, 'id') ?? title;
      final summary =
          _firstChildText(entry, 'summary') ?? _firstChildText(entry, 'content') ?? '';

      final authorEl = entry.childElements
          .cast<XmlElement?>()
          .firstWhere((e) => e?.name.local == 'author', orElse: () => null);
      final author =
          authorEl != null ? (_firstChildText(authorEl, 'name') ?? '未知作者') : '未知作者';

      String? downloadUrl;
      var ext = 'epub';
      String? coverUrl;

      for (final link in entry.childElements.where((e) => e.name.local == 'link')) {
        final rel = (link.getAttribute('rel') ?? '').toLowerCase();
        final type = (link.getAttribute('type') ?? '').toLowerCase();
        final rawHref = link.getAttribute('href') ?? '';
        if (rawHref.isEmpty) continue;
        final resolved = baseUri.resolve(rawHref).toString();

        if (rel.contains('image') || rel.contains('thumbnail')) {
          coverUrl ??= resolved;
          continue;
        }

        if (rel.contains('acquisition') ||
            type.contains('epub') ||
            type.contains('pdf') ||
            type.contains('mobi') ||
            type.contains('azw') ||
            type.contains('cbz') ||
            type.contains('cbr') ||
            type.contains('cb7') ||
            type.contains('cbt') ||
            type.contains('docx') ||
            type.contains('fb2')) {
          final lowerUrl = resolved.toLowerCase().split('?').first;
          if (type.contains('epub') || lowerUrl.endsWith('.epub')) {
            downloadUrl = resolved;
            ext = 'epub';
          } else if (downloadUrl == null &&
              (type.contains('mobipocket') ||
                  type.contains('azw') ||
                  lowerUrl.endsWith('.azw3') ||
                  lowerUrl.endsWith('.mobi') ||
                  lowerUrl.endsWith('.azw'))) {
            downloadUrl = resolved;
            ext = lowerUrl.endsWith('.azw3') ? 'azw3' : 'mobi';
          } else if (downloadUrl == null &&
              (type.contains('pdf') || lowerUrl.endsWith('.pdf'))) {
            downloadUrl = resolved;
            ext = 'pdf';
          } else if (downloadUrl == null &&
              (type.contains('cbz') || lowerUrl.endsWith('.cbz'))) {
            downloadUrl = resolved;
            ext = 'cbz';
          } else if (downloadUrl == null &&
              (type.contains('cbr') || lowerUrl.endsWith('.cbr'))) {
            downloadUrl = resolved;
            ext = 'cbr';
          } else if (downloadUrl == null &&
              (type.contains('cb7') || lowerUrl.endsWith('.cb7'))) {
            downloadUrl = resolved;
            ext = 'cb7';
          } else if (downloadUrl == null &&
              (type.contains('cbt') || lowerUrl.endsWith('.cbt'))) {
            downloadUrl = resolved;
            ext = 'cbt';
          } else if (downloadUrl == null &&
              (type.contains('wordprocessingml') || lowerUrl.endsWith('.docx'))) {
            downloadUrl = resolved;
            ext = 'docx';
          } else if (downloadUrl == null &&
              (type.contains('fictionbook') || lowerUrl.endsWith('.fb2'))) {
            downloadUrl = resolved;
            ext = 'fb2';
          } else if (downloadUrl == null &&
              (type.contains('text/plain') || lowerUrl.endsWith('.txt'))) {
            downloadUrl = resolved;
            ext = 'txt';
          }
        }
      }

      if (downloadUrl == null) continue;

      entries.add(
        RemoteBookEntry(
          id: '${source.id}_${id.hashCode}',
          title: title.trim(),
          author: author.trim(),
          summary: summary.replaceAll(RegExp(r'<[^>]*>'), '').trim(),
          coverUrl: coverUrl,
          downloadUrl: downloadUrl,
          formatExtension: ext,
          sourceId: source.id,
          sourceName: source.name,
        ),
      );
    }

    return entries;
  }

  static List<RemoteBookEntry> parseCustomJson(
    String jsonText,
    BookSource source, {
    required Uri baseUri,
  }) {
    final decoded = jsonDecode(jsonText);
    final rawList = source.listPath.trim().isEmpty
        ? decoded
        : _readDotPath(decoded, source.listPath);
    if (rawList is! List) return const [];

    final entries = <RemoteBookEntry>[];
    var idx = 0;
    for (final item in rawList) {
      idx++;
      if (item is! Map) continue;
      final title = _readDotPath(item, source.titleKey)?.toString().trim() ?? '';
      final rawDl =
          _readDotPath(item, source.downloadUrlKey)?.toString().trim() ?? '';
      if (title.isEmpty || rawDl.isEmpty) continue;

      final author =
          _readDotPath(item, source.authorKey)?.toString().trim() ?? '未知作者';
      final rawCover = _readDotPath(item, source.coverKey)?.toString().trim();
      final fmtRaw =
          _readDotPath(item, source.formatKey)?.toString().toLowerCase().trim();
      final ext = (fmtRaw != null && fmtRaw.isNotEmpty)
          ? fmtRaw.replaceAll('.', '')
          : _guessExtension(rawDl);

      entries.add(
        RemoteBookEntry(
          id: '${source.id}_$idx',
          title: title,
          author: author.isEmpty ? '未知作者' : author,
          coverUrl: (rawCover != null && rawCover.isNotEmpty)
              ? baseUri.resolve(rawCover).toString()
              : null,
          downloadUrl: baseUri.resolve(rawDl).toString(),
          formatExtension: ext,
          sourceId: source.id,
          sourceName: source.name,
        ),
      );
    }
    return entries;
  }

  static dynamic _readDotPath(dynamic root, String path) {
    dynamic cur = root;
    for (final seg in path.split('.')) {
      if (seg.isEmpty) continue;
      if (cur is Map && cur.containsKey(seg)) {
        cur = cur[seg];
      } else if (cur is List) {
        final idx = int.tryParse(seg);
        if (idx != null && idx >= 0 && idx < cur.length) {
          cur = cur[idx];
        } else {
          return null;
        }
      } else {
        return null;
      }
    }
    return cur;
  }

  static String _guessExtension(String url) {
    final lower = url.toLowerCase().split('?').first;
    for (final ext in const [
      'epub',
      'azw3',
      'mobi',
      'azw',
      'pdf',
      'docx',
      'cbz',
      'cbr',
      'cb7',
      'cbt',
      'zip',
      'txt',
      'fb2',
      'md',
      'html',
      'rtf',
      'gif',
      'webp',
      'apng',
    ]) {
      if (lower.endsWith('.$ext')) return ext;
    }
    return 'epub';
  }

  static String? _firstChildText(XmlElement el, String localName) {
    for (final child in el.childElements) {
      if (child.name.local == localName) {
        final txt = child.innerText.trim();
        if (txt.isNotEmpty) return txt;
      }
    }
    return null;
  }
}
