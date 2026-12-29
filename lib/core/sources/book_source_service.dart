import 'dart:async';
import 'dart:convert';
import 'dart:io' hide BytesBuilder;
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';
import '../models/book_source.dart';
import '../parsers/media_format_utils.dart';
import 'adapters/book_payload_validator.dart';
import 'adapters/zlibrary_source_adapter.dart';
import 'image_request_headers.dart';
import 'manga_source_engine.dart';
import 'request_scheduler.dart';
import 'source_auth_policy.dart';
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
/// - Isolated specialized adapters under `lib/core/sources/adapters/`
class BookSourceService {
  BookSourceService({
    http.Client? client,
    String Function()? globalUserAgentProvider,
    MangaSourceEngine? mangaEngine,
    SourceCookieStore? cookieStore,
    SourceRequestScheduler? scheduler,
    Future<bool> Function()? ensureNetworkAllowed,
    bool Function(String sourceId)? hasPersistedSource,
    bool Function(String sourceId, String expectedAccountKey)?
        isSessionScopeValid,
  }) : _client = client ?? http.Client(),
       _globalUserAgentProvider = globalUserAgentProvider,
       _cookieStore = cookieStore ?? SourceCookieStore(),
       _scheduler = scheduler ?? SourceRequestScheduler(),
       _ensureNetworkAllowed = ensureNetworkAllowed,
       _hasPersistedSource = hasPersistedSource,
       _isSessionScopeValid = isSessionScopeValid,
       _mangaEngine =
           mangaEngine ??
           MangaSourceEngine(
             globalUserAgentProvider: globalUserAgentProvider,
             ensureNetworkAllowed: ensureNetworkAllowed,
           ) {
    _zLibraryAdapter = ZLibrarySourceAdapter(
      cookieStore: _cookieStore,
      sendRequest: _sendForAdapter,
      hasPersistedSource: hasPersistedSource,
      isSessionScopeValid: isSessionScopeValid,
    );
  }

  final http.Client _client;
  final String Function()? _globalUserAgentProvider;
  final SourceCookieStore _cookieStore;
  final SourceRequestScheduler _scheduler;
  final Future<bool> Function()? _ensureNetworkAllowed;
  final bool Function(String sourceId)? _hasPersistedSource;
  final bool Function(String sourceId, String expectedAccountKey)?
      _isSessionScopeValid;
  final MangaSourceEngine _mangaEngine;
  late final ZLibrarySourceAdapter _zLibraryAdapter;

  final Map<String, Set<_TrackedTokenEntry>> _activeTokensBySource =
      <String, Set<_TrackedTokenEntry>>{};
  final Set<String> _deletedSourceIds = <String>{};

  SourceCookieStore get cookieStore => _cookieStore;
  SourceRequestScheduler get scheduler => _scheduler;
  MangaSourceEngine get mangaEngine => _mangaEngine;

  /// Clears runtime session cookies for [sourceId] without touching manual
  /// config and cancels all queued & in-flight Dart requests bound to
  /// [sourceId] so stale responses cannot restore sessions or update UI
  /// (A · P1-01).
  void clearSession(String sourceId) {
    _cookieStore.clearSession(sourceId);
    cancelRequestsForSource(sourceId, reason: 'session_cleared');
  }

  /// Marks [sourceId] as deleted, bumps its session epoch, and immediately
  /// cancels all queued & in-flight requests so old tasks cannot run or revive.
  void markSourceDeleted(String sourceId) {
    final trimmed = sourceId.trim();
    if (trimmed.isEmpty) return;
    _deletedSourceIds.add(trimmed);
    _cookieStore.clearSession(trimmed);
    cancelRequestsForSource(trimmed, reason: 'source_deleted');
  }

  /// Notifies the service that [sourceId] was freshly added (including
  /// recreating a previously deleted ID). Clears its tombstone while bumping
  /// epoch and cancelling any lingering pre-add tasks so old queued requests
  /// can NEVER resurrect under the recreated ID.
  void notifySourceAdded(String sourceId) {
    final trimmed = sourceId.trim();
    if (trimmed.isEmpty) return;
    _deletedSourceIds.remove(trimmed);
    _cookieStore.clearSession(trimmed);
    cancelRequestsForSource(trimmed, reason: 'source_recreated');
  }

  /// Cancels all active queued & in-flight Dart requests tracked for [sourceId]
  /// (e.g. when disabling, deleting, or switching accounts on a source).
  void cancelRequestsForSource(
    String sourceId, {
    String reason = 'source_changed',
  }) {
    final trimmed = sourceId.trim();
    if (trimmed.isEmpty) return;
    final entries = _activeTokensBySource.remove(trimmed);
    if (entries == null || entries.isEmpty) return;
    for (final entry in List<_TrackedTokenEntry>.from(entries)) {
      entry.token.cancel(reason: reason);
    }
  }

  _TrackedTokenEntry? _registerSourceToken(
    String? sourceId,
    RequestToken token,
  ) {
    final key = sourceId?.trim() ?? '';
    if (key.isEmpty) return null;
    final entry = _TrackedTokenEntry(key, token);
    _activeTokensBySource
        .putIfAbsent(key, () => <_TrackedTokenEntry>{})
        .add(entry);
    return entry;
  }

  /// Attaches an external caller [token] (such as an end-to-end download +
  /// import transaction in [DiscoverNotifier]) to [sourceId]'s lifecycle so
  /// `clearSession`, `disable`, `delete`, or account switches cancel it
  /// immediately across async boundaries (F · P2-02).
  void Function() attachSourceLifecycleToken(
    String? sourceId,
    RequestToken token,
  ) {
    final entry = _registerSourceToken(sourceId, token);
    return () => _unregisterSourceToken(entry);
  }

  void _unregisterSourceToken(_TrackedTokenEntry? entry) {
    if (entry == null) return;
    final current = _activeTokensBySource[entry.sourceId];
    current?.remove(entry);
    if (current != null && current.isEmpty) {
      _activeTokensBySource.remove(entry.sourceId);
    }
  }

  Future<T> _trackSourceToken<T>(
    String? sourceId,
    RequestToken token,
    Future<T> Function() body,
  ) async {
    final entry = _registerSourceToken(sourceId, token);
    try {
      return await body();
    } finally {
      _unregisterSourceToken(entry);
    }
  }

  /// Synchronously binds source identity, session epoch, account fingerprint,
  /// persistence scope, and an operation-scoped child [RequestToken] BEFORE the
  /// first `await` or scheduler enqueue (A · P1-01).
  SourceOperationScope _captureOperationScope(
    BookSource source, {
    required RequestToken? callerToken,
    required Duration defaultTimeout,
    required bool isTemporaryPreview,
  }) {
    final opToken = callerToken != null
        ? callerToken.createChild()
        : RequestToken(timeout: defaultTimeout);
    final sourceId = source.id.trim();
    final startEpoch = _cookieStore.sessionEpoch(sourceId);
    final accountKey = SourceAuthPolicy.accountFingerprint(source);
    final isSessionSource =
        SourceAuthPolicy.authModeFor(source) == SourceAuthMode.sessionLogin;
    final hasPersistenceHooks =
        _hasPersistedSource != null || _isSessionScopeValid != null;
    final wasDeleted = _deletedSourceIds.contains(sourceId);

    // Explicitly distinguish temporary previews from persisted sources:
    // - Session-login sources ALWAYS enforce persistence hooks unless explicitly
    //   marked `isTemporaryPreview: true` (a deleted source must NEVER masquerade
    //   as an unsaved preview).
    // - Ordinary sources enforce persistence when currently persisted or marked
    //   deleted, preserving standalone ad-hoc OPDS/JSON invocations in callers
    //   without a source store.
    final enforcePersistedScope =
        !isTemporaryPreview &&
        hasPersistenceHooks &&
        (isSessionSource ||
            wasDeleted ||
            (_hasPersistedSource?.call(sourceId) ?? false));

    void validateLifecycle() {
      opToken.throwIfCancelled();
      if (isSessionSource && _cookieStore.sessionEpoch(sourceId) != startEpoch) {
        throw RequestCancelledException(
          taskId: opToken.taskId,
          reason: '会话已清理或变更，已放弃过期操作',
        );
      }
      if (!isTemporaryPreview && _deletedSourceIds.contains(sourceId)) {
        throw RequestCancelledException(
          taskId: opToken.taskId,
          reason: '书源已删除，已中止旧操作',
        );
      }
      if (enforcePersistedScope) {
        if (_hasPersistedSource != null && !_hasPersistedSource(sourceId)) {
          throw RequestCancelledException(
            taskId: opToken.taskId,
            reason: '书源已不存在，已中止旧操作',
          );
        }
        if (_isSessionScopeValid != null &&
            !_isSessionScopeValid(sourceId, accountKey)) {
          throw RequestCancelledException(
            taskId: opToken.taskId,
            reason: '书源状态或账号已变更，已中止旧操作',
          );
        }
      }
    }

    void validate() {
      validateLifecycle();
      opToken.throwIfTimedOut();
    }

    return SourceOperationScope(
      sourceId: sourceId,
      startEpoch: startEpoch,
      accountKey: accountKey,
      enforcePersistedScope: enforcePersistedScope,
      isTemporaryPreview: isTemporaryPreview,
      token: opToken,
      validate: validate,
      validateLifecycle: validateLifecycle,
    );
  }

  @visibleForTesting
  Map<String, String> buildHeadersForTest(
    BookSource? source, {
    Uri? targetUri,
    Map<String, String>? extraHeaders,
    bool stripSourceCredentials = false,
  }) => _headersForSource(
    source,
    targetUri: targetUri,
    extraHeaders: extraHeaders,
    stripSourceCredentials: stripSourceCredentials,
  );

  Map<String, String> _headersForSource(
    BookSource? source, {
    Uri? targetUri,
    Map<String, String>? extraHeaders,
    bool stripSourceCredentials = false,
  }) {
    final globalUa = _globalUserAgentProvider?.call() ?? '';
    final resolvedUa = UserAgentResolver.resolve(
      source: stripSourceCredentials ? null : source,
      globalDefault: globalUa,
      requestHeaders: extraHeaders,
    );
    final headers = <String, String>{
      'User-Agent': resolvedUa.value,
      'Accept': 'application/json, application/atom+xml, application/xml, */*',
    };
    final isSessionSource =
        source != null &&
        SourceAuthPolicy.authModeFor(source) == SourceAuthMode.sessionLogin;
    if (source != null && !stripSourceCredentials) {
      final effectiveUri =
          targetUri ?? Uri.tryParse(source.baseUrl.trim()) ?? Uri();
      final sourceBaseUri = Uri.tryParse(source.baseUrl.trim());
      final sameOrigin = SourceAuthPolicy.allowsSameOriginCredentials(
        source,
        effectiveUri,
      );
      final isHttpsDowngrade =
          sourceBaseUri != null &&
          sourceBaseUri.scheme.toLowerCase() == 'https' &&
          effectiveUri.scheme.toLowerCase() != 'https';
      final isSameHostCrossPort =
          sourceBaseUri != null &&
          sourceBaseUri.host.isNotEmpty &&
          effectiveUri.host.isNotEmpty &&
          sourceBaseUri.host.toLowerCase() ==
              effectiveUri.host.toLowerCase() &&
          (sourceBaseUri.hasPort
                  ? sourceBaseUri.port
                  : (sourceBaseUri.scheme.toLowerCase() == 'https'
                        ? 443
                        : 80)) !=
              (effectiveUri.hasPort
                  ? effectiveUri.port
                  : (effectiveUri.scheme.toLowerCase() == 'https' ? 443 : 80));

      final allowCookieLookup = isSessionSource
          ? sameOrigin
          : (effectiveUri.host.isNotEmpty &&
                !isHttpsDowngrade &&
                !isSameHostCrossPort);
      if (allowCookieLookup) {
        final cookie = _cookieStore.cookieHeaderFor(
          source: source,
          uri: effectiveUri,
        );
        if (cookie.isNotEmpty) {
          headers['Cookie'] = cookie;
        }
      }
      if (SourceAuthPolicy.allowsBasicAuth(source) && sameOrigin) {
        final raw = '${source.authUsername.trim()}:${source.authPassword}';
        headers['Authorization'] = 'Basic ${base64Encode(utf8.encode(raw))}';
      }
    }
    if (extraHeaders != null && extraHeaders.isNotEmpty) {
      final effectiveUri = targetUri ?? Uri();
      final stripCredsFromExtra =
          stripSourceCredentials ||
          (isSessionSource &&
              !SourceAuthPolicy.allowsSameOriginCredentials(
                source,
                effectiveUri,
              ));
      for (final entry in extraHeaders.entries) {
        final key = entry.key.trim();
        final value = entry.value.trim();
        if (key.isEmpty || value.isEmpty) continue;
        final lower = key.toLowerCase();
        if (lower == 'user-agent') continue;
        if (isSessionSource &&
            lower == 'authorization' &&
            value.toLowerCase().startsWith('basic ')) {
          continue;
        }
        if (stripCredsFromExtra &&
            (lower == 'cookie' ||
                lower == 'authorization' ||
                lower == 'origin' ||
                lower == 'referer')) {
          continue;
        }
        headers.removeWhere((k, _) => k.toLowerCase() == lower);
        headers[key] = value;
      }
    }
    return headers;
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

  Future<({http.Response response, Uri finalUri})> _sendForAdapter({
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
  }) => _sendWithSessionDetailed(
    method: method,
    uri: uri,
    source: source,
    extraHeaders: extraHeaders,
    body: body,
    timeout: defaultTimeout,
    token: token,
    allowRetry: allowRetry,
    followRedirects: followRedirects,
    stripSourceCredentials: stripSourceCredentials,
    forceSecureCookies: forceSecureCookies,
    expectedSessionEpoch: expectedSessionEpoch,
    validateScope: validateScope,
    onBeforeRedirect: onBeforeRedirect,
    maxResponseBytes: maxResponseBytes,
  );

  /// Sends a cancellable GET request while managing redirects and bounded
  /// transient retries (N3/N4/N6).
  Future<http.Response> _getWithSession(
    Uri uri, {
    BookSource? source,
    Map<String, String>? extraHeaders,
    required Duration timeout,
    RequestToken? token,
    bool allowRetry = true,
    int? expectedSessionEpoch,
    void Function()? validateScope,
  }) async {
    final result = await _getWithSessionDetailed(
      uri,
      source: source,
      extraHeaders: extraHeaders,
      timeout: timeout,
      token: token,
      allowRetry: allowRetry,
      expectedSessionEpoch: expectedSessionEpoch,
      validateScope: validateScope,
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
    int? expectedSessionEpoch,
    void Function()? validateScope,
    int? maxResponseBytes,
  }) => _sendWithSessionDetailed(
    method: 'GET',
    uri: uri,
    source: source,
    extraHeaders: extraHeaders,
    timeout: timeout,
    token: token,
    allowRetry: allowRetry,
    followRedirects: true,
    stripSourceCredentials: false,
    forceSecureCookies: false,
    expectedSessionEpoch: expectedSessionEpoch,
    validateScope: validateScope,
    maxResponseBytes: maxResponseBytes,
  );

  /// Unified cancellable, deadline-aware HTTP transport for both GET and POST
  /// across core [BookSourceService] and all specialized adapters (N3/N4/N6/F):
  /// 1. Enforces offline mode before every attempt and every redirect hop;
  /// 2. Uses [http.AbortableRequest] wired to BOTH [RequestToken.onCancelled]
  ///    and a shared deadline timer so real sockets abort immediately on either
  ///    cancellation or timeout;
  /// 3. Shares remaining [RequestToken] deadline across send + chunked stream
  ///    read + redirects (never granting duplicate fixed timeouts per stage);
  /// 4. Guards cookie persistence with `expectedEpoch` and optional `forceSecure`;
  /// 5. Applies bounded exponential backoff on retryable GET failures only.
  Future<({http.Response response, Uri finalUri})> _sendWithSessionDetailed({
    required String method,
    required Uri uri,
    BookSource? source,
    Map<String, String>? extraHeaders,
    String? body,
    required Duration timeout,
    RequestToken? token,
    bool allowRetry = true,
    bool followRedirects = true,
    bool stripSourceCredentials = false,
    bool forceSecureCookies = false,
    int? expectedSessionEpoch,
    void Function()? validateScope,
    void Function(Uri nextUri)? onBeforeRedirect,
    int? maxResponseBytes,
  }) async {
    final effectiveToken = token ?? RequestToken(timeout: timeout);

    return _trackSourceToken(source?.id, effectiveToken, () async {
      if (_ensureNetworkAllowed != null && !(await _ensureNetworkAllowed())) {
        throw OfflineModeBlockedException();
      }
      for (var attempt = 0; ; attempt++) {
        effectiveToken.throwIfCancelled();
        effectiveToken.throwIfTimedOut();
        validateScope?.call();
        if (_ensureNetworkAllowed != null && !(await _ensureNetworkAllowed())) {
          throw OfflineModeBlockedException();
        }
        validateScope?.call();

        try {
          final detailed = await _sendWithRedirectsOnce(
            method: method,
            uri: uri,
            source: source,
            extraHeaders: extraHeaders,
            body: body,
            defaultTimeout: timeout,
            token: effectiveToken,
            followRedirects: followRedirects,
            stripSourceCredentials: stripSourceCredentials,
            forceSecureCookies: forceSecureCookies,
            expectedSessionEpoch: expectedSessionEpoch,
            validateScope: validateScope,
            onBeforeRedirect: onBeforeRedirect,
            maxResponseBytes: maxResponseBytes,
          );
          final response = detailed.response;

          if (allowRetry &&
              method == 'GET' &&
              _isRetryableStatus(response.statusCode)) {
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
        } on TimeoutException {
          rethrow;
        } on OfflineModeBlockedException {
          rethrow;
        } on SourceSecurityException {
          rethrow;
        } on InvalidBookPayloadException {
          rethrow;
        } on http.RequestAbortedException {
          if (effectiveToken.isCancelled) {
            throw RequestCancelledException(
              taskId: effectiveToken.taskId,
              reason: effectiveToken.cancelReason,
            );
          }
          throw TimeoutException('请求已超过剩余预算时间');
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
          if (allowRetry && method == 'GET' && isTransient) {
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
    });
  }

  static Duration _requireBudget(RequestToken token, Duration cap) {
    final rem = token.remainingTimeout;
    if (rem == null) return cap;
    if (rem <= Duration.zero) {
      throw TimeoutException('请求已超过剩余预算时间');
    }
    return rem < cap ? rem : cap;
  }

  Future<({http.Response response, Uri finalUri})> _sendWithRedirectsOnce({
    required String method,
    required Uri uri,
    BookSource? source,
    Map<String, String>? extraHeaders,
    String? body,
    required Duration defaultTimeout,
    required RequestToken token,
    required bool followRedirects,
    required bool stripSourceCredentials,
    required bool forceSecureCookies,
    int? expectedSessionEpoch,
    void Function()? validateScope,
    void Function(Uri nextUri)? onBeforeRedirect,
    int? maxResponseBytes,
  }) async {
    var currentUri = uri;
    var currentMethod = method;
    var currentBody = body;
    var currentStripCreds = stripSourceCredentials;
    const maxRedirects = 5;

    for (var hop = 0; hop <= maxRedirects; hop++) {
      token.throwIfCancelled();
      validateScope?.call();
      if (_ensureNetworkAllowed != null && !(await _ensureNetworkAllowed())) {
        throw OfflineModeBlockedException();
      }
      validateScope?.call();
      final sendBudget = _requireBudget(token, defaultTimeout);

      final hopAbort = Completer<void>();
      var timedOutByTimer = false;
      void onTokenCancel() {
        if (!hopAbort.isCompleted) hopAbort.complete();
      }

      token.addOnCancel(onTokenCancel);
      final deadlineTimer = Timer(sendBudget, () {
        timedOutByTimer = true;
        if (!hopAbort.isCompleted) hopAbort.complete();
      });

      try {
        final request =
            http.AbortableRequest(
                currentMethod,
                currentUri,
                abortTrigger: hopAbort.future,
              )
              ..followRedirects = false
              ..headers.addAll(
                _headersForSource(
                  source,
                  targetUri: currentUri,
                  extraHeaders: extraHeaders,
                  stripSourceCredentials: currentStripCreds,
                ),
              );
        if (currentBody != null) {
          request.body = currentBody;
        }

        final startEpoch =
            expectedSessionEpoch ??
            (source != null ? _cookieStore.sessionEpoch(source.id) : null);

        final streamed = await _raceAbortOrTimeout(
          _client.send(request),
          token: token,
          timeout: sendBudget,
          isTimedOut: () => timedOutByTimer,
        );

        final streamBudget = _requireBudget(token, defaultTimeout);
        final responseBytes = await _readStreamBytesBounded(
          streamed,
          token: token,
          timeout: streamBudget,
          maxBytes: maxResponseBytes,
          onAbort: () {
            if (!hopAbort.isCompleted) hopAbort.complete();
          },
        );
        final response = http.Response.bytes(
          responseBytes,
          streamed.statusCode,
          request: streamed.request,
          headers: streamed.headers,
          isRedirect: streamed.isRedirect,
          persistentConnection: streamed.persistentConnection,
          reasonPhrase: streamed.reasonPhrase,
        );

        token.throwIfCancelled();
        token.throwIfTimedOut();
        validateScope?.call();

        if (source != null && !currentStripCreds) {
          final rawSetCookie = response.headers['set-cookie'];
          if (rawSetCookie != null && rawSetCookie.isNotEmpty) {
            _cookieStore.saveFromSetCookieHeaders(
              source.id,
              currentUri,
              SourceCookieStore.splitSetCookieHeader(rawSetCookie),
              expectedEpoch: startEpoch,
              forceSecure: forceSecureCookies,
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
        if (followRedirects &&
            isRedirect &&
            location != null &&
            location.isNotEmpty &&
            hop < maxRedirects) {
          final nextUri = currentUri.resolve(location);
          onBeforeRedirect?.call(nextUri);
          // If a redirect moves away from the source's origin (or downgrades
          // HTTPS -> HTTP / changes port even when source == null), latch
          // credential stripping for all subsequent hops (B · P1-03).
          if ((source != null &&
                  !SourceAuthPolicy.allowsSameOriginCredentials(
                    source,
                    nextUri,
                  )) ||
              !SourceIdentity.hasSameOriginHost(
                currentUri.toString(),
                nextUri.toString(),
              ) ||
              (currentUri.scheme.toLowerCase() == 'https' &&
                  nextUri.scheme.toLowerCase() != 'https')) {
            currentStripCreds = true;
          }
          if (response.statusCode == 303 ||
              ((response.statusCode == 301 || response.statusCode == 302) &&
                  currentMethod == 'POST')) {
            currentMethod = 'GET';
            currentBody = null;
          }
          currentUri = nextUri;
          continue;
        }
        return (response: response, finalUri: currentUri);
      } on http.RequestAbortedException {
        if (token.isCancelled) {
          throw RequestCancelledException(
            taskId: token.taskId,
            reason: token.cancelReason,
          );
        }
        if (timedOutByTimer || token.remainingTimeout == Duration.zero) {
          throw TimeoutException('请求已超过剩余预算时间');
        }
        rethrow;
      } finally {
        deadlineTimer.cancel();
        token.removeOnCancel(onTokenCancel);
      }
    }

    throw Exception('重定向次数过多');
  }

  /// Races [future] against [token.onCancelled] and [timeout] so even clients
  /// that do not natively honor [AbortableRequest.abortTrigger] (such as
  /// [MockClient]) terminate immediately on cancellation or timeout (F · P2-02).
  Future<T> _raceAbortOrTimeout<T>(
    Future<T> future, {
    required RequestToken token,
    required Duration timeout,
    required bool Function() isTimedOut,
  }) async {
    token.throwIfCancelled();
    if (timeout <= Duration.zero) {
      throw TimeoutException('请求已超过剩余预算时间');
    }

    final completer = Completer<T>();
    void onCancel() {
      if (!completer.isCompleted) {
        completer.completeError(
          RequestCancelledException(
            taskId: token.taskId,
            reason: token.cancelReason,
          ),
        );
      }
    }

    token.addOnCancel(onCancel);
    final timer = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.completeError(TimeoutException('请求已超过剩余预算时间'));
      }
    });

    future.then(
      (value) {
        if (!completer.isCompleted) {
          completer.complete(value);
        }
      },
      onError: (Object err, StackTrace st) {
        if (!completer.isCompleted) {
          if (err is http.RequestAbortedException &&
              isTimedOut() &&
              !token.isCancelled) {
            completer.completeError(TimeoutException('请求已超过剩余预算时间'), st);
          } else {
            completer.completeError(err, st);
          }
        }
      },
    );

    try {
      return await completer.future;
    } finally {
      timer.cancel();
      token.removeOnCancel(onCancel);
    }
  }

  /// Reads response body chunks while enforcing cooperative cancellation,
  /// remaining deadline budget, and maximum allowed byte size on every chunk.
  Future<Uint8List> _readStreamBytesBounded(
    http.StreamedResponse streamed, {
    required RequestToken token,
    required Duration timeout,
    int? maxBytes,
    void Function()? onAbort,
  }) async {
    token.throwIfCancelled();
    if (timeout <= Duration.zero) {
      onAbort?.call();
      throw TimeoutException('响应流读取超过剩余预算时间');
    }
    final declaredLength = streamed.contentLength;
    if (maxBytes != null &&
        declaredLength != null &&
        declaredLength > maxBytes) {
      onAbort?.call();
      throw InvalidBookPayloadException(
        '下载文件体积超出允许上限（$declaredLength 字节）',
      );
    }

    final builder = BytesBuilder(copy: false);
    final completer = Completer<Uint8List>();
    StreamSubscription<List<int>>? sub;

    void finishError(Object err, [StackTrace? st]) {
      onAbort?.call();
      if (!completer.isCompleted) {
        completer.completeError(err, st);
      }
      final s = sub;
      sub = null;
      if (s != null) {
        unawaited(s.cancel());
      }
    }

    void onCancel() {
      finishError(
        RequestCancelledException(
          taskId: token.taskId,
          reason: token.cancelReason,
        ),
      );
    }

    token.addOnCancel(onCancel);
    final timer = Timer(timeout, () {
      finishError(TimeoutException('响应流读取超过剩余预算时间'));
    });

    sub = streamed.stream.listen(
      (chunk) {
        if (completer.isCompleted) return;
        if (token.isCancelled) {
          onCancel();
          return;
        }
        if (token.remainingTimeout == Duration.zero) {
          finishError(TimeoutException('响应流读取超过剩余预算时间'));
          return;
        }
        if (maxBytes != null && builder.length + chunk.length > maxBytes) {
          finishError(
            InvalidBookPayloadException(
              '下载文件体积超出允许上限（>$maxBytes 字节）',
            ),
          );
          return;
        }
        builder.add(chunk);
      },
      onError: (Object err, StackTrace st) {
        if (err is http.RequestAbortedException) {
          if (token.isCancelled) {
            finishError(
              RequestCancelledException(
                taskId: token.taskId,
                reason: token.cancelReason,
              ),
              st,
            );
          } else {
            finishError(TimeoutException('响应流读取超过剩余预算时间'), st);
          }
          return;
        }
        finishError(err, st);
      },
      onDone: () {
        if (!completer.isCompleted) {
          completer.complete(builder.takeBytes());
        }
      },
      cancelOnError: true,
    );

    try {
      return await completer.future;
    } finally {
      timer.cancel();
      token.removeOnCancel(onCancel);
      final s = sub;
      sub = null;
      if (s != null) {
        unawaited(s.cancel());
      }
    }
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
  /// headers to verify cover/page loading (Referer, UA, scoped Cookie) while
  /// enforcing manual per-hop redirect credential isolation (B · P1-03).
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

    var currentUri = Uri.parse(resolved.url);
    var strippedByRedirect = false;
    const maxRedirects = 6;

    try {
      for (var hop = 0; ; hop++) {
        effectiveToken.throwIfCancelled();
        effectiveToken.throwIfTimedOut();
        final hopTimeout = _requireBudget(effectiveToken, timeout);
        final hopHeaders = resolved.headersForHop(
          currentUri,
          stripCredentials: strippedByRedirect,
        );

        final request =
            http.AbortableRequest(
                'GET',
                currentUri,
                abortTrigger: effectiveToken.onCancelled,
              )
              ..followRedirects = false
              ..headers.addAll(hopHeaders);

        final streamed = await _raceAbortOrTimeout(
          _client.send(request),
          token: effectiveToken,
          timeout: hopTimeout,
          isTimedOut: () => effectiveToken.remainingTimeout == Duration.zero,
        );

        final code = streamed.statusCode;
        final location = streamed.headers['location']?.trim();
        final isRedirect =
            code == 301 ||
            code == 302 ||
            code == 303 ||
            code == 307 ||
            code == 308;
        if (isRedirect &&
            location != null &&
            location.isNotEmpty &&
            hop < maxRedirects) {
          await streamed.stream.drain<void>();
          final nextUri = currentUri.resolve(location);
          final nextScheme = nextUri.scheme.toLowerCase();
          if (nextScheme != 'http' && nextScheme != 'https') {
            throw SourceSecurityException('图片重定向协议非法：$nextScheme');
          }
          if (!SourceIdentity.hasSameOriginHost(
                currentUri.toString(),
                nextUri.toString(),
              ) ||
              (currentUri.scheme.toLowerCase() == 'https' &&
                  nextScheme != 'https')) {
            strippedByRedirect = true;
          }
          currentUri = nextUri;
          continue;
        }

        final streamBudget = _requireBudget(effectiveToken, timeout);
        final bytes = await _readStreamBytesBounded(
          streamed,
          token: effectiveToken,
          timeout: streamBudget,
        );
        effectiveToken.throwIfCancelled();
        return DiagnosticImageProbe(
          statusCode: streamed.statusCode,
          contentType: streamed.headers['content-type'] ?? '',
          byteLength: bytes.length,
          looksLikeImage: MediaFormatUtils.isLikelyImageBytes(bytes),
        );
      }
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
    bool isTemporaryPreview = false,
  }) async {
    final trimmed = query.trim();
    if (source.type == BookSourceType.legadoJs) {
      final scope = _captureOperationScope(
        source,
        callerToken: token,
        defaultTimeout: const Duration(seconds: 25),
        isTemporaryPreview: isTemporaryPreview,
      );
      scope.validate();
      return _trackSourceToken(source.id, scope.token, () async {
        final mangaResults = trimmed.isEmpty
            ? await _mangaEngine.explore(
                source,
                token: scope.token,
                priority: priority,
              )
            : await _mangaEngine.search(
                source,
                trimmed,
                token: scope.token,
                priority: priority,
              );
        scope.validate();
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
      });
    }

    final isZLib = SourceAuthPolicy.isZLibrarySource(source);
    final defaultTimeout = isZLib
        ? const Duration(seconds: 30)
        : const Duration(seconds: 20);
    // Synchronously capture session epoch, account fingerprint, persistence
    // scope, and register the operation token BEFORE enqueueing into the
    // scheduler so immediate clearSession/disable/delete/recreate cancels
    // queued tasks with 0 requests (A · P1-01).
    final scope = _captureOperationScope(
      source,
      callerToken: token,
      defaultTimeout: defaultTimeout,
      isTemporaryPreview: isTemporaryPreview,
    );
    scope.validate();
    final tracked = _registerSourceToken(source.id, scope.token);

    try {
      if (isZLib) {
        return await _scheduler.run(
          sourceId: source.id,
          priority: priority,
          rateLimited: source.rateLimitDownload,
          token: scope.token,
          action: () async {
            scope.validate();
            final results = await _zLibraryAdapter.searchOrBrowse(
              source,
              query: trimmed,
              token: scope.token,
              operationScope: scope,
            );
            scope.validate();
            return results;
          },
        );
      }

      final targetUrl = trimmed.isEmpty
          ? source.baseUrl
          : source.searchUrlTemplate.replaceAll(
              '{query}',
              Uri.encodeQueryComponent(trimmed),
            );
      final uri = Uri.parse(targetUrl);

      return await _scheduler.run(
        sourceId: source.id,
        priority: priority,
        rateLimited: source.rateLimitDownload,
        token: scope.token,
        action: () async {
          scope.validate();
          final response = await _getWithSession(
            uri,
            source: source,
            extraHeaders: requestHeaders,
            timeout: defaultTimeout,
            token: scope.token,
            expectedSessionEpoch: scope.startEpoch,
            validateScope: scope.validate,
          );
          scope.validate();

          if (response.statusCode < 200 || response.statusCode >= 300) {
            throw Exception('书源响应错误 (HTTP ${response.statusCode})');
          }

          final bodyText = utf8.decode(
            response.bodyBytes,
            allowMalformed: true,
          );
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
    } finally {
      _unregisterSourceToken(tracked);
    }
  }

  Future<Uint8List> downloadBytes(
    String url, {
    BookSource? source,
    Map<String, String>? requestHeaders,
    RequestToken? token,
    String? expectedExtension,
    bool isTemporaryPreview = false,
  }) async {
    final scope = source != null
        ? _captureOperationScope(
            source,
            callerToken: token,
            defaultTimeout: const Duration(seconds: 45),
            isTemporaryPreview: isTemporaryPreview,
          )
        : null;
    final effectiveToken =
        scope?.token ??
        (token != null
            ? token.createChild()
            : RequestToken(timeout: const Duration(seconds: 45)));
    if (scope != null) {
      scope.validate();
    } else {
      effectiveToken.throwIfCancelled();
      effectiveToken.throwIfTimedOut();
    }
    final tracked = source != null
        ? _registerSourceToken(source.id, effectiveToken)
        : null;

    try {
      return await _scheduler.run(
        sourceId: source?.id ?? '_download',
        priority: RequestPriority.interactive,
        rateLimited: source?.rateLimitDownload ?? false,
        token: effectiveToken,
        action: () async {
          scope?.validate();
          if (source != null && SourceAuthPolicy.isZLibrarySource(source)) {
            final bytes = await _zLibraryAdapter.downloadBytes(
              url,
              source: source,
              token: effectiveToken,
              expectedExtension: expectedExtension,
              operationScope: scope,
            );
            scope?.validate();
            return bytes;
          }
          final uri = Uri.parse(url);
          final detailed = await _getWithSessionDetailed(
            uri,
            source: source,
            extraHeaders: requestHeaders,
            timeout: const Duration(seconds: 45),
            token: effectiveToken,
            expectedSessionEpoch: scope?.startEpoch,
            validateScope: scope?.validate,
            maxResponseBytes: BookPayloadValidator.defaultMaxBytes,
          );
          scope?.validate();
          final response = detailed.response;
          if (response.statusCode == 206) {
            throw const InvalidBookPayloadException(
              '下载返回了分段响应 (HTTP 206 Partial Content)，非完整电子书文件',
            );
          }
          if (response.statusCode < 200 || response.statusCode >= 300) {
            throw Exception('下载失败 (HTTP ${response.statusCode})');
          }
          await BookPayloadValidator.validateAsync(
            bytes: response.bodyBytes,
            statusCode: response.statusCode,
            contentType: response.headers['content-type'] ?? '',
            expectedExtension:
                expectedExtension ??
                _extractExtensionFromUri(detailed.finalUri) ??
                _extractExtensionFromUri(uri),
            contentDisposition: response.headers['content-disposition'],
            declaredContentLength: int.tryParse(
              response.headers['content-length'] ?? '',
            ),
            contentRange: response.headers['content-range'],
            contentEncoding: response.headers['content-encoding'],
          );
          scope?.validate();
          return response.bodyBytes;
        },
      );
    } finally {
      _unregisterSourceToken(tracked);
    }
  }

  Future<Uint8List?> downloadOptionalCover(
    String? url, {
    BookSource? source,
    Map<String, String>? requestHeaders,
    RequestToken? token,
    Duration timeout = const Duration(seconds: 12),
    bool isTemporaryPreview = false,
  }) async {
    token?.throwIfCancelled();
    token?.throwIfTimedOut();
    if (url == null || url.trim().isEmpty) return null;

    if (_ensureNetworkAllowed != null && !(await _ensureNetworkAllowed())) {
      throw OfflineModeBlockedException();
    }
    token?.throwIfCancelled();
    token?.throwIfTimedOut();

    final coverBudgetToken = token != null
        ? token.createChild(maxTimeout: timeout)
        : RequestToken(timeout: timeout);
    final scope = source != null
        ? _captureOperationScope(
            source,
            callerToken: coverBudgetToken,
            defaultTimeout: timeout,
            isTemporaryPreview: isTemporaryPreview,
          )
        : null;
    final effectiveToken = scope?.token ?? coverBudgetToken;
    scope?.validate();
    final tracked = source != null
        ? _registerSourceToken(source.id, effectiveToken)
        : null;

    try {
      final uri = Uri.parse(url.trim());
      final isSessionSource = SourceAuthPolicy.isZLibrarySource(source);
      final stripCreds =
          source != null &&
          isSessionSource &&
          !SourceAuthPolicy.allowsSameOriginCredentials(source, uri);
      final detailed = await _sendWithSessionDetailed(
        method: 'GET',
        uri: uri,
        source: stripCreds ? null : source,
        extraHeaders: requestHeaders,
        timeout: timeout,
        token: effectiveToken,
        allowRetry: false,
        followRedirects: true,
        stripSourceCredentials: stripCreds,
        forceSecureCookies: isSessionSource && !stripCreds,
        expectedSessionEpoch: scope?.startEpoch,
        validateScope: scope?.validate,
      );
      effectiveToken.throwIfCancelled();
      token?.throwIfCancelled();
      if (token != null && token.remainingTimeout == Duration.zero) {
        throw TimeoutException('下载总体预算已耗尽，已中止封面获取');
      }
      scope?.validate();
      final code = detailed.response.statusCode;
      if (code >= 200 &&
          code < 300 &&
          code != 204 &&
          code != 206 &&
          detailed.response.bodyBytes.isNotEmpty) {
        return detailed.response.bodyBytes;
      }
      return null;
    } on RequestCancelledException {
      rethrow;
    } on OfflineModeBlockedException {
      rethrow;
    } on TimeoutException {
      token?.throwIfCancelled();
      scope?.validateLifecycle();
      if (token != null && token.remainingTimeout == Duration.zero) {
        rethrow;
      }
      if (_ensureNetworkAllowed != null && !(await _ensureNetworkAllowed())) {
        throw OfflineModeBlockedException();
      }
      // Only the optional cover's shorter sub-budget expired while the parent
      // download budget still has remaining time: degrade cleanly to no cover.
      return null;
    } catch (_) {
      token?.throwIfCancelled();
      if (effectiveToken.isCancelled) {
        throw RequestCancelledException(
          taskId: effectiveToken.taskId,
          reason: effectiveToken.cancelReason,
        );
      }
      if (token != null && token.remainingTimeout == Duration.zero) {
        throw TimeoutException('下载总体预算已耗尽，已中止封面获取');
      }
      if (_ensureNetworkAllowed != null && !(await _ensureNetworkAllowed())) {
        throw OfflineModeBlockedException();
      }
      scope?.validateLifecycle();
      return null;
    } finally {
      _unregisterSourceToken(tracked);
    }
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

      final coverUrl =
          formats['image/jpeg']?.toString() ?? formats['image/png']?.toString();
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
          _firstChildText(entry, 'summary') ??
          _firstChildText(entry, 'content') ??
          '';

      final authorEl = entry.childElements
          .cast<XmlElement?>()
          .firstWhere((e) => e?.name.local == 'author', orElse: () => null);
      final author = authorEl != null
          ? (_firstChildText(authorEl, 'name') ?? '未知作者')
          : '未知作者';

      String? downloadUrl;
      var ext = 'epub';
      String? coverUrl;

      for (final link
          in entry.childElements.where((e) => e.name.local == 'link')) {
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
              (type.contains('wordprocessingml') ||
                  lowerUrl.endsWith('.docx'))) {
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

/// Unique registration handle so nested `_trackSourceToken` calls sharing the
/// same [RequestToken] never unregister an outer operation's tracking entry.
class _TrackedTokenEntry {
  _TrackedTokenEntry(this.sourceId, this.token);

  final String sourceId;
  final RequestToken token;
}
