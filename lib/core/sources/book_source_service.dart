import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';
import '../models/book_source.dart';
import '../parsers/media_format_utils.dart';
import 'image_request_headers.dart';
import 'manga_source_engine.dart';
import 'request_scheduler.dart';
import 'source_cookie_store.dart';
import 'source_identity.dart';
import 'user_agent_resolver.dart';

/// Raw HTTP snapshot returned by [BookSourceService.fetchRawForDiagnostics]
/// so N7 diagnostics can inspect status codes, headers, and bodies directly.
@immutable
class DiagnosticHttpSnapshot {
  const DiagnosticHttpSnapshot({
    required this.statusCode,
    required this.bodyBytes,
    required this.contentType,
    required this.finalUri,
  });

  final int statusCode;
  final Uint8List bodyBytes;
  final String contentType;
  final Uri finalUri;
}

/// Result of probing a cover image URL using unified N5 image headers.
@immutable
class DiagnosticImageProbe {
  const DiagnosticImageProbe({
    required this.statusCode,
    required this.contentType,
    required this.byteLength,
    required this.looksLikeImage,
  });

  final int statusCode;
  final String contentType;
  final int byteLength;
  final bool looksLikeImage;

  bool get isOk =>
      statusCode >= 200 &&
      statusCode < 300 &&
      (contentType.toLowerCase().startsWith('image/') || looksLikeImage);
}

/// Standards-based book source client supporting:
/// - Gutendex (Project Gutenberg public-domain JSON API)
/// - OPDS 1.2 Atom XML catalogs (Calibre, Kavita, Komga, Standard Ebooks, etc.)
/// - User-defined custom JSON book source rules
class BookSourceService {
  BookSourceService({
    http.Client? client,
    String Function()? globalUserAgentProvider,
    MangaSourceEngine? mangaEngine,
    SourceCookieStore? cookieStore,
    SourceRequestScheduler? scheduler,
    Future<bool> Function()? ensureNetworkAllowed,
  }) : _client = client ?? http.Client(),
       _globalUserAgentProvider = globalUserAgentProvider,
       _cookieStore = cookieStore ?? SourceCookieStore(),
       _scheduler = scheduler ?? SourceRequestScheduler(),
       _ensureNetworkAllowed = ensureNetworkAllowed,
       _mangaEngine =
           mangaEngine ??
           MangaSourceEngine(
             globalUserAgentProvider: globalUserAgentProvider,
             ensureNetworkAllowed: ensureNetworkAllowed,
           );

  final http.Client _client;
  final String Function()? _globalUserAgentProvider;
  final SourceCookieStore _cookieStore;
  final SourceRequestScheduler _scheduler;
  final Future<bool> Function()? _ensureNetworkAllowed;
  final MangaSourceEngine _mangaEngine;

  SourceCookieStore get cookieStore => _cookieStore;
  SourceRequestScheduler get scheduler => _scheduler;
  MangaSourceEngine get mangaEngine => _mangaEngine;

  /// Clears runtime session cookies for [sourceId] without touching manual config.
  void clearSession(String sourceId) => _cookieStore.clearSession(sourceId);

  @visibleForTesting
  Map<String, String> buildHeadersForTest(
    BookSource? source, {
    Uri? targetUri,
    Map<String, String>? extraHeaders,
  }) => _headersForSource(
    source,
    targetUri: targetUri,
    extraHeaders: extraHeaders,
  );

  Map<String, String> _headersForSource(
    BookSource? source, {
    Uri? targetUri,
    Map<String, String>? extraHeaders,
  }) {
    final globalUa = _globalUserAgentProvider?.call() ?? '';
    final resolvedUa = UserAgentResolver.resolve(
      source: source,
      globalDefault: globalUa,
      requestHeaders: extraHeaders,
    );
    final headers = <String, String>{
      'User-Agent': resolvedUa.value,
      'Accept': 'application/json, application/atom+xml, application/xml, */*',
    };
    if (source != null) {
      final effectiveUri =
          targetUri ?? Uri.tryParse(source.baseUrl.trim()) ?? Uri();
      if (effectiveUri.host.isNotEmpty) {
        final cookie = _cookieStore.cookieHeaderFor(
          source: source,
          uri: effectiveUri,
        );
        if (cookie.isNotEmpty) {
          headers['Cookie'] = cookie;
        }
      }
      if (source.authUsername.trim().isNotEmpty &&
          _isSameOriginHost(source.baseUrl, effectiveUri)) {
        final raw = '${source.authUsername.trim()}:${source.authPassword}';
        headers['Authorization'] = 'Basic ${base64Encode(utf8.encode(raw))}';
      }
    }
    if (extraHeaders != null && extraHeaders.isNotEmpty) {
      for (final entry in extraHeaders.entries) {
        final key = entry.key.trim();
        final value = entry.value.trim();
        if (key.isEmpty || value.isEmpty) continue;
        if (key.toLowerCase() == 'user-agent') continue;
        headers.removeWhere((k, _) => k.toLowerCase() == key.toLowerCase());
        headers[key] = value;
      }
    }
    return headers;
  }

  static bool _isSameOriginHost(String baseUrl, Uri targetUri) {
    if (!targetUri.hasScheme || targetUri.host.isEmpty) return false;
    return SourceIdentity.hasSameOriginHost(baseUrl, targetUri.toString());
  }

  static bool _isRetryableStatus(int code) =>
      code == 429 || code == 502 || code == 503 || code == 504;

  static Duration? _parseRetryAfter(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final trimmed = raw.trim();
    final seconds = int.tryParse(trimmed);
    if (seconds != null) {
      return Duration(seconds: seconds.clamp(0, 60));
    }
    try {
      final date = HttpDate.parse(trimmed);
      final diff = date.difference(DateTime.now());
      return diff.isNegative ? Duration.zero : diff;
    } catch (_) {
      return null;
    }
  }

  /// Sends a cancellable GET request while managing redirects and bounded
  /// transient retries (N3/N4/N6):
  /// 1. Uses [http.AbortableRequest] tied to [token] so cancelling immediately
  ///    aborts the underlying socket;
  /// 2. Enforces remaining deadline budget on every hop;
  /// 3. Captures `Set-Cookie` per source and strips cross-domain credentials;
  /// 4. Applies bounded exponential backoff on retryable GET failures (429/5xx).
  Future<http.Response> _getWithSession(
    Uri uri, {
    BookSource? source,
    Map<String, String>? extraHeaders,
    required Duration timeout,
    RequestToken? token,
    bool allowRetry = true,
  }) async {
    final result = await _getWithSessionDetailed(
      uri,
      source: source,
      extraHeaders: extraHeaders,
      timeout: timeout,
      token: token,
      allowRetry: allowRetry,
    );
    return result.response;
  }

  Future<({http.Response response, Uri finalUri})> _getWithSessionDetailed(
    Uri uri, {
    BookSource? source,
    Map<String, String>? extraHeaders,
    required Duration timeout,
    RequestToken? token,
    bool allowRetry = true,
  }) async {
    if (_ensureNetworkAllowed != null && !(await _ensureNetworkAllowed())) {
      throw OfflineModeBlockedException();
    }
    final effectiveToken = token ?? RequestToken(timeout: timeout);

    for (var attempt = 0; ; attempt++) {
      effectiveToken.throwIfCancelled();
      effectiveToken.throwIfTimedOut();

      try {
        final detailed = await _getWithRedirectsOnce(
          uri,
          source: source,
          extraHeaders: extraHeaders,
          defaultTimeout: timeout,
          token: effectiveToken,
        );
        final response = detailed.response;

        if (allowRetry && _isRetryableStatus(response.statusCode)) {
          final delay = _scheduler.computeRetryDelay(
            attemptIndex: attempt,
            token: effectiveToken,
            retryAfter: _parseRetryAfter(response.headers['retry-after']),
          );
          if (delay != null) {
            _scheduler.recordRetry();
            await effectiveToken.sleep(delay);
            continue;
          }
        }
        return detailed;
      } on RequestCancelledException {
        rethrow;
      } on http.RequestAbortedException {
        throw RequestCancelledException(
          taskId: effectiveToken.taskId,
          reason: effectiveToken.cancelReason,
        );
      } catch (e) {
        if (effectiveToken.isCancelled) {
          throw RequestCancelledException(
            taskId: effectiveToken.taskId,
            reason: effectiveToken.cancelReason,
          );
        }
        final isTransient =
            e is SocketException ||
            e is HttpException ||
            e is http.ClientException;
        if (allowRetry && isTransient) {
          final delay = _scheduler.computeRetryDelay(
            attemptIndex: attempt,
            token: effectiveToken,
          );
          if (delay != null) {
            _scheduler.recordRetry();
            await effectiveToken.sleep(delay);
            continue;
          }
        }
        rethrow;
      }
    }
  }

  Future<({http.Response response, Uri finalUri})> _getWithRedirectsOnce(
    Uri uri, {
    BookSource? source,
    Map<String, String>? extraHeaders,
    required Duration defaultTimeout,
    required RequestToken token,
  }) async {
    var currentUri = uri;
    const maxRedirects = 5;

    for (var hop = 0; hop <= maxRedirects; hop++) {
      token.throwIfCancelled();
      final rem = token.remainingTimeout;
      if (rem != null && rem <= Duration.zero) {
        throw TimeoutException('请求已超过剩余预算时间');
      }
      final hopTimeout = rem != null && rem < defaultTimeout
          ? rem
          : defaultTimeout;

      final request = http.AbortableRequest(
        'GET',
        currentUri,
        abortTrigger: token.onCancelled,
      )
        ..followRedirects = false
        ..headers.addAll(
          _headersForSource(
            source,
            targetUri: currentUri,
            extraHeaders: extraHeaders,
          ),
        );

      final startEpoch = source != null
          ? _cookieStore.sessionEpoch(source.id)
          : null;
      final streamed = await _client.send(request).timeout(hopTimeout);
      final response = await http.Response.fromStream(
        streamed,
      ).timeout(hopTimeout);
      token.throwIfCancelled();

      if (source != null) {
        final rawSetCookie = response.headers['set-cookie'];
        if (rawSetCookie != null && rawSetCookie.isNotEmpty) {
          _cookieStore.saveFromSetCookieHeaders(
            source.id,
            currentUri,
            SourceCookieStore.splitSetCookieHeader(rawSetCookie),
            expectedEpoch: startEpoch,
          );
        }
      }

      final isRedirect =
          response.statusCode == 301 ||
          response.statusCode == 302 ||
          response.statusCode == 303 ||
          response.statusCode == 307 ||
          response.statusCode == 308;
      final location = response.headers['location']?.trim();
      if (isRedirect &&
          location != null &&
          location.isNotEmpty &&
          hop < maxRedirects) {
        currentUri = currentUri.resolve(location);
        continue;
      }
      return (response: response, finalUri: currentUri);
    }

    throw Exception('重定向次数过多');
  }

  /// Fetches raw status, content-type, and body bytes for N7 diagnostics
  /// without throwing on non-2xx responses so callers can classify 401/403/404/5xx.
  Future<DiagnosticHttpSnapshot> fetchRawForDiagnostics(
    Uri uri, {
    required BookSource source,
    Map<String, String>? extraHeaders,
    RequestToken? token,
    Duration timeout = const Duration(seconds: 15),
    bool allowRetry = false,
  }) {
    return _scheduler.run(
      sourceId: source.id,
      priority: RequestPriority.interactive,
      rateLimited: source.rateLimitDownload,
      token: token,
      action: () async {
        final detailed = await _getWithSessionDetailed(
          uri,
          source: source,
          extraHeaders: extraHeaders,
          timeout: timeout,
          token: token,
          allowRetry: allowRetry,
        );
        return DiagnosticHttpSnapshot(
          statusCode: detailed.response.statusCode,
          bodyBytes: detailed.response.bodyBytes,
          contentType: detailed.response.headers['content-type'] ?? '',
          finalUri: detailed.finalUri,
        );
      },
    );
  }

  /// Probes an image URL with its already-resolved N5 [ResolvedImageRequest]
  /// headers to verify cover/page loading (Referer, UA, scoped Cookie).
  Future<DiagnosticImageProbe> probeImageForDiagnostics(
    ResolvedImageRequest resolved, {
    RequestToken? token,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (_ensureNetworkAllowed != null && !(await _ensureNetworkAllowed())) {
      throw OfflineModeBlockedException();
    }
    final effectiveToken = token ?? RequestToken(timeout: timeout);
    effectiveToken.throwIfCancelled();
    effectiveToken.throwIfTimedOut();
    final uri = Uri.parse(resolved.url);
    final rem = effectiveToken.remainingTimeout;
    final hopTimeout = rem != null && rem < timeout ? rem : timeout;

    final request = http.AbortableRequest(
      'GET',
      uri,
      abortTrigger: effectiveToken.onCancelled,
    )
      ..followRedirects = true
      ..headers.addAll(resolved.headers);

    try {
      final streamed = await _client.send(request).timeout(hopTimeout);
      final response = await http.Response.fromStream(
        streamed,
      ).timeout(hopTimeout);
      effectiveToken.throwIfCancelled();
      final bytes = response.bodyBytes;
      return DiagnosticImageProbe(
        statusCode: response.statusCode,
        contentType: response.headers['content-type'] ?? '',
        byteLength: bytes.length,
        looksLikeImage: MediaFormatUtils.isLikelyImageBytes(bytes),
      );
    } on http.RequestAbortedException {
      throw RequestCancelledException(
        taskId: effectiveToken.taskId,
        reason: effectiveToken.cancelReason,
      );
    }
  }

  Future<List<RemoteBookEntry>> searchOrBrowse(
    BookSource source, {
    String query = '',
    Map<String, String>? requestHeaders,
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    final trimmed = query.trim();
    if (source.type == BookSourceType.legadoJs) {
      final mangaResults = trimmed.isEmpty
          ? await _mangaEngine.explore(
              source,
              token: token,
              priority: priority,
            )
          : await _mangaEngine.search(
              source,
              trimmed,
              token: token,
              priority: priority,
            );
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

    return _scheduler.run(
      sourceId: source.id,
      priority: priority,
      rateLimited: source.rateLimitDownload,
      token: token,
      action: () async {
        final response = await _getWithSession(
          uri,
          source: source,
          extraHeaders: requestHeaders,
          timeout: const Duration(seconds: 20),
          token: token,
        );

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
      },
    );
  }

  Future<Uint8List> downloadBytes(
    String url, {
    BookSource? source,
    Map<String, String>? requestHeaders,
    RequestToken? token,
  }) async {
    return _scheduler.run(
      sourceId: source?.id ?? '_download',
      priority: RequestPriority.interactive,
      rateLimited: source?.rateLimitDownload ?? false,
      token: token,
      action: () async {
        final response = await _getWithSession(
          Uri.parse(url),
          source: source,
          extraHeaders: requestHeaders,
          timeout: const Duration(seconds: 45),
          token: token,
        );
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw Exception('下载失败 (HTTP ${response.statusCode})');
        }
        return response.bodyBytes;
      },
    );
  }

  Future<Uint8List?> downloadOptionalCover(
    String? url, {
    BookSource? source,
    Map<String, String>? requestHeaders,
    RequestToken? token,
  }) async {
    if (url == null || url.trim().isEmpty) return null;
    try {
      final response = await _getWithSession(
        Uri.parse(url),
        source: source,
        extraHeaders: requestHeaders,
        timeout: const Duration(seconds: 12),
        token: token,
        allowRetry: false,
      );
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
