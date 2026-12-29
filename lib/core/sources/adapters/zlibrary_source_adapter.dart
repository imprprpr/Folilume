import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../models/book_source.dart';
import '../request_scheduler.dart';
import '../source_auth_policy.dart';
import '../source_cookie_store.dart';
import 'book_payload_validator.dart';

/// Unified transport callback injected by [BookSourceService] so adapters share
/// the exact same UA, CookieStore, offline guard, abortable request lifecycle,
/// redirect validation, and remaining timeout budget without re-entering the
/// scheduler queue.
typedef AdapterHttpSender = Future<({http.Response response, Uri finalUri})>
    Function({
      required String method,
      required Uri uri,
      BookSource? source,
      Map<String, String>? extraHeaders,
      String? body,
      required Duration defaultTimeout,
      required RequestToken token,
      required bool allowRetry,
      required bool followRedirects,
      required bool stripSourceCredentials,
      required bool forceSecureCookies,
      int? expectedSessionEpoch,
      void Function()? validateScope,
      void Function(Uri nextUri)? onBeforeRedirect,
      int? maxResponseBytes,
    });

/// Dedicated adapter isolating Z-Library eAPI configuration, session login,
/// list parsing, bounded detail format enrichment, and verified file download
/// from [BookSourceService].
///
/// Architectural guarantees:
/// - Does NOT own a separate [SourceRequestScheduler]; callers acquire a single
///   scheduler slot at the [BookSourceService] boundary to prevent capacity-1
///   queue self-deadlock.
/// - Stores runtime cookies exclusively in the injected [SourceCookieStore]
///   with `secure: true` and strict `expectedEpoch` guards (A · P1-01, D · P1-02).
/// - Enforces HTTPS same-origin endpoints for all credentialed/API calls and
///   strips all source credentials when fetching public cross-origin CDNs.
/// - Validates direct and two-hop downloaded book files via
///   [BookPayloadValidator] (C · P2-01).
/// - Shares the caller's remaining [RequestToken] deadline across login, search,
///   bounded enrichment, and download without swallowing cancellation, timeout,
///   or offline exceptions (F · P2-02).
class ZLibrarySourceAdapter {
  ZLibrarySourceAdapter({
    required this.cookieStore,
    required this.sendRequest,
    this.hasPersistedSource,
    this.isSessionScopeValid,
  });

  final SourceCookieStore cookieStore;
  final AdapterHttpSender sendRequest;
  final bool Function(String sourceId)? hasPersistedSource;
  final bool Function(String sourceId, String expectedAccountKey)?
      isSessionScopeValid;

  static const int _defaultMaxDetailEnrichment = 8;
  static const int _maxAllowedDetailEnrichment = 12;
  static const int _rateLimitedMaxDetailEnrichment = 4;
  static const int _detailEnrichmentConcurrency = 3;
  static const Duration _minRemainingBudgetForEnrichment = Duration(
    milliseconds: 1200,
  );

  /// Searches or browses the Z-Library eAPI catalog under [token]'s budget.
  Future<List<RemoteBookEntry>> searchOrBrowse(
    BookSource source, {
    required String query,
    required RequestToken token,
    SourceOperationScope? operationScope,
    bool isTemporaryPreview = false,
  }) async {
    token.throwIfCancelled();
    token.throwIfTimedOut();

    final startEpoch =
        operationScope?.startEpoch ?? cookieStore.sessionEpoch(source.id);
    final accountKey =
        operationScope?.accountKey ??
        SourceAuthPolicy.accountFingerprint(source);
    final enforcePersistedScope =
        operationScope?.enforcePersistedScope ??
        (!isTemporaryPreview &&
            (hasPersistedSource != null || isSessionScopeValid != null));
    void validateScope() {
      if (operationScope != null) {
        operationScope.validate();
        return;
      }
      _assertSessionUnchanged(
        source: source,
        startEpoch: startEpoch,
        accountKey: accountKey,
        enforcePersistedScope: enforcePersistedScope,
        token: token,
      );
    }

    validateScope();
    final baseOrigin = SourceAuthPolicy.requireHttpsOrigin(
      source.baseUrl,
      label: 'Z-Library 书源地址',
    );
    final config = SourceAuthPolicy.tryParseRuleConfig(source) ?? const {};
    final trimmed = query.trim();
    final maxEntries = _intConfig(
      config,
      'homeLimit',
      trimmed.isEmpty ? 12 : 30,
      max: 100,
    );

    if (_hasConfiguredCredentials(source)) {
      await _ensureSession(
        source,
        baseOrigin: baseOrigin,
        token: token,
        startEpoch: startEpoch,
        accountKey: accountKey,
        enforcePersistedScope: enforcePersistedScope,
        validateScope: validateScope,
        strict: true,
      );
    }

    validateScope();

    if (trimmed.isEmpty) {
      final popularUri = SourceAuthPolicy.resolveHttpsSameOriginEndpoint(
        source,
        (config['popularPath'] ?? '/eapi/book/most-popular').toString(),
        endpointLabel: 'Z-Library 热门接口',
      );
      final uri = popularUri.replace(
        queryParameters: {
          ...popularUri.queryParameters,
          'page': '1',
          'limit': '$maxEntries',
        },
      );
      final detailed = await sendRequest(
        method: 'GET',
        uri: uri,
        source: source,
        defaultTimeout: const Duration(seconds: 30),
        token: token,
        allowRetry: false,
        followRedirects: true,
        stripSourceCredentials: false,
        forceSecureCookies: true,
        expectedSessionEpoch: startEpoch,
        validateScope: validateScope,
        onBeforeRedirect: (nextUri) {
          validateScope();
          SourceAuthPolicy.validateSessionTargetUri(
            nextUri,
            baseOriginUri: baseOrigin,
            allowCrossOriginPublicCdn: false,
            label: 'Z-Library 热门接口重定向',
          );
        },
      );
      validateScope();
      return _parseBooks(
        detailed.response,
        source: source,
        baseOrigin: baseOrigin,
        baseUri: detailed.finalUri,
        config: config,
        maxEntries: maxEntries,
        startEpoch: startEpoch,
        accountKey: accountKey,
        enforcePersistedScope: enforcePersistedScope,
        validateScope: validateScope,
        token: token,
      );
    }

    final searchUri = SourceAuthPolicy.resolveHttpsSameOriginEndpoint(
      source,
      (config['searchPath'] ?? '/eapi/book/search').toString(),
      endpointLabel: 'Z-Library 搜索接口',
    );
    final response = await _postForm(
      searchUri,
      source: source,
      baseOrigin: baseOrigin,
      fields: {
        'message': trimmed,
        'limit': '$maxEntries',
        'page': '1',
      },
      startEpoch: startEpoch,
      accountKey: accountKey,
      enforcePersistedScope: enforcePersistedScope,
      validateScope: validateScope,
      token: token,
    );
    return _parseBooks(
      response,
      source: source,
      baseOrigin: baseOrigin,
      baseUri: searchUri,
      config: config,
      maxEntries: maxEntries,
      startEpoch: startEpoch,
      accountKey: accountKey,
      enforcePersistedScope: enforcePersistedScope,
      validateScope: validateScope,
      token: token,
    );
  }

  /// Resolves a Z-Library book file endpoint (direct bytes or two-hop JSON
  /// `downloadLink` including HTTPS public CDNs without forwarding source
  /// credentials) and validates the downloaded book file before returning.
  Future<Uint8List> downloadBytes(
    String rawUrl, {
    required BookSource source,
    required RequestToken token,
    String? expectedExtension,
    SourceOperationScope? operationScope,
    bool isTemporaryPreview = false,
  }) async {
    token.throwIfCancelled();
    token.throwIfTimedOut();

    final startEpoch =
        operationScope?.startEpoch ?? cookieStore.sessionEpoch(source.id);
    final accountKey =
        operationScope?.accountKey ??
        SourceAuthPolicy.accountFingerprint(source);
    final enforcePersistedScope =
        operationScope?.enforcePersistedScope ??
        (!isTemporaryPreview &&
            (hasPersistedSource != null || isSessionScopeValid != null));
    void validateScope() {
      if (operationScope != null) {
        operationScope.validate();
        return;
      }
      _assertSessionUnchanged(
        source: source,
        startEpoch: startEpoch,
        accountKey: accountKey,
        enforcePersistedScope: enforcePersistedScope,
        token: token,
      );
    }

    validateScope();
    final baseOrigin = SourceAuthPolicy.requireHttpsOrigin(
      source.baseUrl,
      label: 'Z-Library 书源地址',
    );

    final firstHopUri = SourceAuthPolicy.resolveHttpsSameOriginEndpoint(
      source,
      rawUrl,
      endpointLabel: 'Z-Library 下载接口',
    );

    var authenticated = _hasAuthCookie(
      cookieStore.cookieHeaderFor(source: source, uri: baseOrigin),
    );
    if (!authenticated) {
      final hasCredentials = _hasConfiguredCredentials(source);
      authenticated = await _ensureSession(
        source,
        baseOrigin: baseOrigin,
        token: token,
        startEpoch: startEpoch,
        accountKey: accountKey,
        enforcePersistedScope: enforcePersistedScope,
        validateScope: validateScope,
        strict: hasCredentials,
      );
      if (!authenticated) {
        throw Exception(
          'Z-Library 下载需要登录：请在书源详情填写邮箱/密码，'
          '或在 Cookies 中设置 remix_userid 与 remix_userkey',
        );
      }
    }

    validateScope();

    final firstDetailed = await sendRequest(
      method: 'GET',
      uri: firstHopUri,
      source: source,
      defaultTimeout: const Duration(seconds: 45),
      token: token,
      allowRetry: false,
      followRedirects: true,
      stripSourceCredentials: false,
      forceSecureCookies: true,
      expectedSessionEpoch: startEpoch,
      validateScope: validateScope,
      maxResponseBytes: BookPayloadValidator.defaultMaxBytes,
      onBeforeRedirect: (nextUri) {
        validateScope();
        // First hop may either stay same-origin or redirect directly to a
        // public HTTPS CDN; validate HTTPS strictly (no downgrade).
        SourceAuthPolicy.validateSessionTargetUri(
          nextUri,
          baseOriginUri: baseOrigin,
          allowCrossOriginPublicCdn: true,
          label: 'Z-Library 下载重定向',
        );
      },
    );

    validateScope();

    final response = firstDetailed.response;
    if (response.statusCode == 206) {
      throw const InvalidBookPayloadException(
        '下载返回了分段响应 (HTTP 206 Partial Content)，非完整电子书文件',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Z-Library 下载接口失败 (HTTP ${response.statusCode})');
    }

    final bytes = response.bodyBytes;
    final contentType = (response.headers['content-type'] ?? '').toLowerCase();
    if (contentType.contains('json') || _looksLikeJsonBytes(bytes)) {
      dynamic decoded;
      try {
        decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
      } catch (_) {
        throw const InvalidBookPayloadException('Z-Library 下载接口返回无效 JSON');
      }
      final link = _findDownloadLink(decoded);
      if (link == null || link.isEmpty) {
        final message = _safeErrorMessage(decoded, source: source);
        final suffix = message == '未知错误' ? '' : '：$message';
        throw InvalidBookPayloadException('Z-Library 未返回文件下载地址$suffix');
      }

      final candidateUri = firstDetailed.finalUri.resolve(link);
      final target = SourceAuthPolicy.validateSessionTargetUri(
        candidateUri,
        baseOriginUri: baseOrigin,
        allowCrossOriginPublicCdn: true,
        label: 'Z-Library 文件下载地址',
      );

      final inferredExtFromLink =
          expectedExtension ?? _extractExtensionFromUri(target.uri);

      final fileDetailed = await sendRequest(
        method: 'GET',
        uri: target.uri,
        source: target.isSameOrigin ? source : null,
        defaultTimeout: const Duration(seconds: 45),
        token: token,
        allowRetry: false,
        followRedirects: true,
        // Critical D · P1-02 rule: cross-origin public file CDNs NEVER receive
        // source cookies, auth headers, Origin, or private source headers!
        stripSourceCredentials: !target.isSameOrigin,
        forceSecureCookies: target.isSameOrigin,
        expectedSessionEpoch: target.isSameOrigin ? startEpoch : null,
        validateScope: validateScope,
        maxResponseBytes: BookPayloadValidator.defaultMaxBytes,
        onBeforeRedirect: (nextUri) {
          validateScope();
          SourceAuthPolicy.validateSessionTargetUri(
            nextUri,
            baseOriginUri: baseOrigin,
            allowCrossOriginPublicCdn: true,
            label: 'Z-Library 文件重定向',
          );
        },
      );

      validateScope();

      final fileResponse = fileDetailed.response;
      await BookPayloadValidator.validateAsync(
        bytes: fileResponse.bodyBytes,
        statusCode: fileResponse.statusCode,
        contentType: fileResponse.headers['content-type'] ?? '',
        expectedExtension:
            inferredExtFromLink ??
            _extractExtensionFromUri(fileDetailed.finalUri),
        contentDisposition: fileResponse.headers['content-disposition'],
        declaredContentLength: int.tryParse(
          fileResponse.headers['content-length'] ?? '',
        ),
        contentRange: fileResponse.headers['content-range'],
        contentEncoding: fileResponse.headers['content-encoding'],
      );
      validateScope();
      return fileResponse.bodyBytes;
    }

    // Direct binary/book payload response (also validated identically!).
    await BookPayloadValidator.validateAsync(
      bytes: bytes,
      statusCode: response.statusCode,
      contentType: response.headers['content-type'] ?? '',
      expectedExtension:
          expectedExtension ?? _extractExtensionFromUri(firstDetailed.finalUri),
      contentDisposition: response.headers['content-disposition'],
      declaredContentLength: int.tryParse(
        response.headers['content-length'] ?? '',
      ),
      contentRange: response.headers['content-range'],
      contentEncoding: response.headers['content-encoding'],
    );
    validateScope();
    return bytes;
  }

  Future<bool> _ensureSession(
    BookSource source, {
    required Uri baseOrigin,
    required RequestToken token,
    required int startEpoch,
    required String accountKey,
    required bool enforcePersistedScope,
    required void Function() validateScope,
    required bool strict,
  }) async {
    validateScope();

    final currentCookie = cookieStore.cookieHeaderFor(
      source: source,
      uri: baseOrigin,
    );
    if (_hasAuthCookie(currentCookie)) return true;

    if (!_hasConfiguredCredentials(source)) {
      if (strict) {
        throw Exception(
          'Z-Library 下载需要登录：请在书源详情填写邮箱/密码，'
          '或在 Cookies 中设置 remix_userid 与 remix_userkey',
        );
      }
      return false;
    }

    final loginUri = SourceAuthPolicy.resolveHttpsSameOriginEndpoint(
      source,
      '/eapi/user/login',
      endpointLabel: 'Z-Library 登录接口',
    );

    try {
      final response = await _postForm(
        loginUri,
        source: source,
        baseOrigin: baseOrigin,
        fields: {
          'email': source.authUsername.trim(),
          'password': source.authPassword,
        },
        startEpoch: startEpoch,
        accountKey: accountKey,
        enforcePersistedScope: enforcePersistedScope,
        validateScope: validateScope,
        token: token,
      );

      // Re-verify session epoch, account identity, and cancellation AFTER
      // response arrival and BEFORE parsing or persisting ANY cookie (A · P1-01).
      validateScope();

      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
      final payload = decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : const <String, dynamic>{};
      final success = payload['success'];
      final user = payload['user'];
      if ((success == 1 || success == '1') && user is Map) {
        final userId = user['id']?.toString().trim() ?? '';
        final userKey = user['remix_userkey']?.toString().trim() ?? '';
        if (userId.isNotEmpty && userKey.isNotEmpty) {
          validateScope();
          cookieStore.setScriptCookie(
            source.id,
            baseOrigin,
            'remix_userid=$userId; remix_userkey=$userKey',
            expectedEpoch: startEpoch,
            secure: true,
          );
          // Double-check after write in case clearSession raced concurrently.
          validateScope();
          return true;
        }
      }
      if (strict) {
        throw Exception(
          'Z-Library 登录失败：${_safeErrorMessage(payload, source: source)}',
        );
      }
      return false;
    } on RequestCancelledException {
      rethrow;
    } on TimeoutException {
      rethrow;
    } on OfflineModeBlockedException {
      rethrow;
    } on SourceSecurityException {
      rethrow;
    } catch (_) {
      if (strict) rethrow;
      return false;
    }
  }

  Future<http.Response> _postForm(
    Uri uri, {
    required BookSource source,
    required Uri baseOrigin,
    required Map<String, String> fields,
    required int startEpoch,
    required String accountKey,
    required bool enforcePersistedScope,
    required void Function() validateScope,
    required RequestToken token,
    Duration defaultTimeout = const Duration(seconds: 30),
  }) async {
    SourceAuthPolicy.validateSessionTargetUri(
      uri,
      baseOriginUri: baseOrigin,
      allowCrossOriginPublicCdn: false,
      label: 'Z-Library 接口',
    );
    validateScope();

    final encodedBody = fields.entries
        .map(
          (entry) =>
              '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}',
        )
        .join('&');

    final detailed = await sendRequest(
      method: 'POST',
      uri: uri,
      source: source,
      extraHeaders: {
        'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
        'Accept': 'application/json',
        'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
        'Origin': '${uri.scheme}://${uri.authority}',
        'Referer': '${uri.scheme}://${uri.authority}/',
      },
      body: encodedBody,
      defaultTimeout: defaultTimeout,
      token: token,
      allowRetry: false,
      followRedirects: false,
      stripSourceCredentials: false,
      forceSecureCookies: true,
      expectedSessionEpoch: startEpoch,
      validateScope: validateScope,
    );

    validateScope();

    final response = detailed.response;
    if (response.statusCode >= 300 && response.statusCode < 400) {
      throw const SourceSecurityException('Z-Library 认证接口拒绝非预期重定向响应');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      String? apiError;
      try {
        apiError = _safeErrorMessage(
          jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true)),
          source: source,
        );
      } catch (_) {}
      final knownError =
          apiError != null && apiError.isNotEmpty && apiError != '未知错误';
      if (knownError && apiError.toLowerCase().contains('access denied')) {
        throw Exception(
          'Z-Library eAPI 拒绝未登录请求：请在书源详情填写 Z-Library 邮箱/密码，'
          '或在 Cookies 中设置 remix_userid 与 remix_userkey '
          '（$apiError）',
        );
      }
      final suffix = knownError ? '：$apiError' : '';
      throw Exception('Z-Library 请求失败 (HTTP ${response.statusCode})$suffix');
    }
    return response;
  }

  Future<List<RemoteBookEntry>> _parseBooks(
    http.Response response, {
    required BookSource source,
    required Uri baseOrigin,
    required Uri baseUri,
    required Map<String, dynamic> config,
    required int maxEntries,
    required int startEpoch,
    required String accountKey,
    required bool enforcePersistedScope,
    required void Function() validateScope,
    required RequestToken token,
  }) async {
    validateScope();

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Z-Library 响应错误 (HTTP ${response.statusCode})');
    }
    dynamic decoded;
    try {
      decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
    } catch (_) {
      throw Exception('Z-Library 返回内容不是 JSON');
    }
    final books = _findBooks(decoded);
    if (books == null) {
      if (decoded is Map && _isErrorPayload(decoded)) {
        throw Exception(
          'Z-Library 搜索失败：${_safeErrorMessage(decoded, source: source)}',
        );
      }
      return const [];
    }

    final parsedItems = <_ParsedZLibItem>[];
    final missingFormatKeys = <String, ({String id, String hash})>{};

    for (final raw in books.take(maxEntries)) {
      if (raw is! Map) continue;
      final map = Map<String, dynamic>.from(raw);
      final title = (map['title'] ?? map['name'] ?? '').toString().trim();
      var id = (map['id'] ?? '').toString().trim();
      var hash = (map['hash'] ?? map['book_hash'] ?? '').toString().trim();
      final href = (map['href'] ?? map['url'] ?? '').toString().trim();
      final match = RegExp(r'/book/(\d+)/([^/?#]+)').firstMatch(href);
      if (id.isEmpty && match != null) id = match.group(1)!;
      if (hash.isEmpty && match != null) hash = match.group(2)!;
      if (title.isEmpty || id.isEmpty || hash.isEmpty) continue;

      final extension = (map['extension'] ?? map['format'] ?? '')
          .toString()
          .toLowerCase()
          .replaceAll('.', '')
          .trim();
      if (extension.isEmpty) {
        final pairKey = '$id|$hash';
        missingFormatKeys.putIfAbsent(pairKey, () => (id: id, hash: hash));
      }

      parsedItems.add(
        _ParsedZLibItem(
          id: id,
          hash: hash,
          title: title,
          href: href,
          extension: extension,
          coverRaw:
              (map['cover'] ?? map['coverUrl'] ?? map['thumbnail'] ?? '')
                  .toString()
                  .trim(),
          author: (map['author'] ?? map['authors'] ?? '').toString().trim(),
          year: (map['year'] ?? '').toString().trim(),
          language: (map['language'] ?? '').toString().trim(),
          size: (map['filesize'] ?? map['size'] ?? '').toString().trim(),
        ),
      );
    }

    // Bounded, deduplicated, small-concurrency detail enrichment so missing
    // formats never amplify into 100 sequential requests or mask cancellation.
    final resolvedExtensions = <String, String>{};
    if (missingFormatKeys.isNotEmpty) {
      final capDefault = source.rateLimitDownload
          ? _rateLimitedMaxDetailEnrichment
          : _defaultMaxDetailEnrichment;
      final capMax = source.rateLimitDownload
          ? _rateLimitedMaxDetailEnrichment
          : _maxAllowedDetailEnrichment;
      final maxDetailCalls = _intConfig(
        config,
        'maxDetailEnrichment',
        capDefault,
        min: 0,
        max: capMax,
      );
      final targets = missingFormatKeys.entries
          .take(maxDetailCalls)
          .toList(growable: false);
      if (targets.isNotEmpty && _hasBudgetForEnrichment(token)) {
        await _enrichMissingFormats(
          targets: targets,
          resolvedExtensions: resolvedExtensions,
          source: source,
          baseOrigin: baseOrigin,
          startEpoch: startEpoch,
          accountKey: accountKey,
          enforcePersistedScope: enforcePersistedScope,
          validateScope: validateScope,
          token: token,
        );
      }
    }

    validateScope();

    final entries = <RemoteBookEntry>[];
    for (final item in parsedItems) {
      var extension = item.extension;
      if (extension.isEmpty) {
        extension = resolvedExtensions['${item.id}|${item.hash}'] ?? '';
      }
      if (extension.isEmpty) {
        extension = _guessExtension(item.href);
      }

      String? resolvedCover;
      if (item.coverRaw.isNotEmpty) {
        try {
          resolvedCover = baseUri.resolve(item.coverRaw).toString();
        } catch (_) {
          resolvedCover = item.coverRaw;
        }
      }

      final summary = [
        item.year,
        item.language,
        item.size,
      ].where((value) => value.isNotEmpty).join(' · ');

      final endpoint = SourceAuthPolicy.resolveHttpsSameOriginEndpoint(
        source,
        '/eapi/book/${Uri.encodeComponent(item.id)}/${Uri.encodeComponent(item.hash)}/file',
        endpointLabel: 'Z-Library 书籍下载接口',
      );

      entries.add(
        RemoteBookEntry(
          id: '${source.id}_${item.id}_${item.hash}_$extension',
          title: item.title,
          author: item.author.isEmpty ? '未知作者' : item.author,
          summary: summary,
          coverUrl: resolvedCover,
          downloadUrl: endpoint.toString(),
          formatExtension: extension,
          sourceId: source.id,
          sourceName: source.name,
          language: item.language,
        ),
      );
    }

    return entries;
  }

  Future<void> _enrichMissingFormats({
    required List<MapEntry<String, ({String id, String hash})>> targets,
    required Map<String, String> resolvedExtensions,
    required BookSource source,
    required Uri baseOrigin,
    required int startEpoch,
    required String accountKey,
    required bool enforcePersistedScope,
    required void Function() validateScope,
    required RequestToken token,
  }) async {
    final workerCount = source.rateLimitDownload
        ? 1
        : (targets.length < _detailEnrichmentConcurrency
              ? targets.length
              : _detailEnrichmentConcurrency);
    var nextIndex = 0;
    Object? fatalError;
    StackTrace? fatalStack;
    final batchToken = token.createChild(suffix: 'zlib_detail');

    Future<void> runWorker() async {
      while (true) {
        if (fatalError != null || batchToken.isCancelled) return;
        try {
          validateScope();
        } on RequestCancelledException catch (e, st) {
          fatalError ??= e;
          fatalStack ??= st;
          batchToken.cancel(reason: e.reason);
          return;
        } on TimeoutException catch (e, st) {
          fatalError ??= e;
          fatalStack ??= st;
          batchToken.cancel(reason: 'timeout');
          return;
        }
        if (!_hasBudgetForEnrichment(token)) return;

        final idx = nextIndex++;
        if (idx >= targets.length) return;
        final pair = targets[idx];

        try {
          final ext = await _fetchBookExtension(
            source,
            baseOrigin: baseOrigin,
            id: pair.value.id,
            hash: pair.value.hash,
            startEpoch: startEpoch,
            accountKey: accountKey,
            enforcePersistedScope: enforcePersistedScope,
            validateScope: validateScope,
            token: batchToken,
          );
          if (ext != null && ext.isNotEmpty) {
            resolvedExtensions[pair.key] = ext;
          }
        } on RequestCancelledException catch (e, st) {
          fatalError ??= e;
          fatalStack ??= st;
          batchToken.cancel(reason: e.reason);
          return;
        } on TimeoutException catch (e, st) {
          // Only treat as fatal when the caller's overall token budget expired.
          if (token.remainingTimeout == Duration.zero) {
            fatalError ??= e;
            fatalStack ??= st;
            batchToken.cancel(reason: 'timeout');
            return;
          }
        } on OfflineModeBlockedException catch (e, st) {
          fatalError ??= e;
          fatalStack ??= st;
          batchToken.cancel(reason: 'offline');
          return;
        } on SourceSecurityException catch (e, st) {
          fatalError ??= e;
          fatalStack ??= st;
          batchToken.cancel(reason: 'security');
          return;
        } catch (_) {
          // Individual 404/malformed detail payloads fall back to href guess.
        }
      }
    }

    await Future.wait(List.generate(workerCount, (_) => runWorker()));
    if (fatalError != null) {
      Error.throwWithStackTrace(fatalError!, fatalStack ?? StackTrace.current);
    }
  }

  Future<String?> _fetchBookExtension(
    BookSource source, {
    required Uri baseOrigin,
    required String id,
    required String hash,
    required int startEpoch,
    required String accountKey,
    required bool enforcePersistedScope,
    required void Function() validateScope,
    required RequestToken token,
  }) async {
    validateScope();
    final detailUri = SourceAuthPolicy.resolveHttpsSameOriginEndpoint(
      source,
      '/eapi/book/${Uri.encodeComponent(id)}/${Uri.encodeComponent(hash)}',
      endpointLabel: 'Z-Library 书籍详情接口',
    );
    final detailed = await sendRequest(
      method: 'GET',
      uri: detailUri,
      source: source,
      defaultTimeout: const Duration(seconds: 6),
      token: token,
      allowRetry: false,
      followRedirects: true,
      stripSourceCredentials: false,
      forceSecureCookies: true,
      expectedSessionEpoch: startEpoch,
      validateScope: validateScope,
      onBeforeRedirect: (nextUri) {
        validateScope();
        SourceAuthPolicy.validateSessionTargetUri(
          nextUri,
          baseOriginUri: baseOrigin,
          allowCrossOriginPublicCdn: false,
          label: 'Z-Library 书籍详情重定向',
        );
      },
    );
    validateScope();
    final response = detailed.response;
    if (response.statusCode < 200 || response.statusCode >= 300) return null;
    final decoded = jsonDecode(
      utf8.decode(response.bodyBytes, allowMalformed: true),
    );
    final book = decoded is Map ? decoded['book'] : null;
    if (book is Map) {
      final extension = (book['extension'] ?? book['format'] ?? '')
          .toString()
          .toLowerCase()
          .replaceAll('.', '')
          .trim();
      if (extension.isNotEmpty) return extension;
    }
    return null;
  }

  bool _hasBudgetForEnrichment(RequestToken token) {
    final rem = token.remainingTimeout;
    if (rem == null) return true;
    return rem >= _minRemainingBudgetForEnrichment;
  }

  void _assertSessionUnchanged({
    required BookSource source,
    required int startEpoch,
    required String accountKey,
    required bool enforcePersistedScope,
    required RequestToken token,
  }) {
    token.throwIfCancelled();
    token.throwIfTimedOut();
    if (cookieStore.sessionEpoch(source.id) != startEpoch) {
      throw RequestCancelledException(
        taskId: token.taskId,
        reason: '会话已清理或变更，已放弃过期响应',
      );
    }
    final validator = isSessionScopeValid;
    if (enforcePersistedScope) {
      if (hasPersistedSource != null && !hasPersistedSource!(source.id)) {
        throw RequestCancelledException(
          taskId: token.taskId,
          reason: '书源已不存在，已中止旧请求',
        );
      }
      if (validator != null && !validator(source.id, accountKey)) {
        throw RequestCancelledException(
          taskId: token.taskId,
          reason: '书源状态或账号已变更，已中止旧请求',
        );
      }
    }
  }

  static bool _isPlaceholderCredential(String value) {
    final lower = value.trim().toLowerCase();
    return lower.isEmpty ||
        lower.startsWith('your_') ||
        lower.startsWith('your ') ||
        lower.startsWith('replace_') ||
        lower == 'changeme';
  }

  static bool _hasConfiguredCredentials(BookSource source) {
    return !_isPlaceholderCredential(source.authUsername) &&
        !_isPlaceholderCredential(source.authPassword);
  }

  static bool _hasAuthCookie(String cookie) {
    return RegExp(
          r'(?:^|;\s*)remix_userid=[^;]+',
          caseSensitive: false,
        ).hasMatch(cookie) &&
        RegExp(
          r'(?:^|;\s*)remix_userkey=[^;]+',
          caseSensitive: false,
        ).hasMatch(cookie);
  }

  static int _intConfig(
    Map<String, dynamic> config,
    String key,
    int fallback, {
    int min = 1,
    int max = 100,
  }) {
    final raw = config[key];
    if (raw == null) return fallback.clamp(min, max);
    final value = int.tryParse(raw.toString());
    if (value == null) return fallback.clamp(min, max);
    if (min > 0 && value <= 0) return fallback.clamp(min, max);
    return value.clamp(min, max);
  }

  static List<dynamic>? _findBooks(dynamic root) {
    if (root is List) return root;
    if (root is Map) {
      final books = root['books'];
      if (books is List) return books;
      for (final key in const ['data', 'result', 'response', 'content']) {
        final found = _findBooks(root[key]);
        if (found != null) return found;
      }
    } else if (root is String) {
      try {
        return _findBooks(jsonDecode(root));
      } catch (_) {}
    }
    return null;
  }

  static bool _isErrorPayload(Map<dynamic, dynamic> map) {
    final success = map['success'];
    final error = map['error'] ?? map['message'];
    return success == 0 ||
        success == '0' ||
        (error is String && error.trim().isNotEmpty);
  }

  static String _safeErrorMessage(dynamic value, {BookSource? source}) {
    String raw = '未知错误';
    if (value is Map) {
      final error = value['error'] ?? value['message'] ?? value['msg'];
      if (error is String && error.trim().isNotEmpty) {
        raw = error.trim();
      } else if (error is Map) {
        final nested = error['message'] ?? error['msg'];
        if (nested is String && nested.trim().isNotEmpty) {
          raw = nested.trim();
        }
      }
    }
    if (raw == '未知错误') return raw;
    return SourceAuthPolicy.redactSensitiveText(raw, source: source);
  }

  static String? _findDownloadLink(dynamic value) {
    if (value is Map) {
      for (final key in const [
        'downloadLink',
        'download_link',
        'downloadUrl',
        'download_url',
        'link',
        'url',
      ]) {
        final raw = value[key];
        if (raw is String && raw.trim().isNotEmpty) return raw.trim();
      }
      for (final child in value.values) {
        final found = _findDownloadLink(child);
        if (found != null) return found;
      }
    } else if (value is List) {
      for (final child in value) {
        final found = _findDownloadLink(child);
        if (found != null) return found;
      }
    }
    return null;
  }

  static bool _looksLikeJsonBytes(Uint8List bytes) {
    if (bytes.isEmpty) return false;
    final text = utf8
        .decode(bytes.take(128).toList(), allowMalformed: true)
        .trimLeft();
    return text.startsWith('{') || text.startsWith('[');
  }

  static String? _extractExtensionFromUri(Uri uri) {
    final lower = uri.path.toLowerCase();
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
    ]) {
      if (lower.endsWith('.$ext')) return ext;
    }
    return null;
  }

  static String _guessExtension(String url) {
    final lower = url.toLowerCase().split('?').first;
    // Z-Library book detail hrefs end in `.html` (web page slug, not book format);
    // never treat `.html` page links as an HTML book format fallback.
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
      'rtf',
      'gif',
      'webp',
      'apng',
    ]) {
      if (lower.endsWith('.$ext')) return ext;
    }
    return 'epub';
  }
}

class _ParsedZLibItem {
  const _ParsedZLibItem({
    required this.id,
    required this.hash,
    required this.title,
    required this.href,
    required this.extension,
    required this.coverRaw,
    required this.author,
    required this.year,
    required this.language,
    required this.size,
  });

  final String id;
  final String hash;
  final String title;
  final String href;
  final String extension;
  final String coverRaw;
  final String author;
  final String year;
  final String language;
  final String size;
}
