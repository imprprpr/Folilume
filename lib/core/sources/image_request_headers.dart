import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/book_source.dart';
import 'source_auth_policy.dart';
import 'source_cookie_store.dart';
import 'source_identity.dart';
import 'user_agent_resolver.dart';

/// Unified resolved image fetch descriptor used across remote covers,
/// bookshelf covers, manga pages, prefetch, and retries (N5).
@immutable
class ResolvedImageRequest {
  const ResolvedImageRequest({
    required this.url,
    required this.headers,
    required this.cacheScope,
    this.credentialOrigin,
    this.requireHttpsForCredentials = false,
    this.forbidBasicAuth = false,
  });

  final String url;
  final Map<String, String> headers;

  /// Cache isolation scope incorporating source identity, session revision,
  /// and retry attempt so switching sources or refreshing sessions never
  /// serves stale or cross-source cached images for identical URLs.
  final String cacheScope;

  /// Exact origin (`scheme://host[:port]`) allowed to receive `Cookie` or
  /// `Authorization` headers across hops and redirects. When null, defaults
  /// to [url]'s own origin.
  final String? credentialOrigin;

  /// When true, `Cookie` and `Authorization` are stripped on any non-HTTPS hop.
  final bool requireHttpsForCredentials;

  /// When true, HTTP `Basic` Authorization is unconditionally stripped.
  final bool forbidBasicAuth;

  /// Returns case-insensitively deduplicated headers safe to send to [hopUri],
  /// stripping `Cookie` and `Authorization` whenever [hopUri] leaves the
  /// allowed origin, switches port, downgrades HTTPS -> HTTP, or after an
  /// earlier redirect already crossed origins ([stripCredentials]).
  Map<String, String> headersForHop(
    Uri hopUri, {
    bool stripCredentials = false,
  }) => ImageRequestHeaders.sanitizeHeadersForHop(
    headers: headers,
    initialUrl: url,
    hopUri: hopUri,
    credentialOrigin: credentialOrigin,
    requireHttpsForCredentials: requireHttpsForCredentials,
    forbidBasicAuth: forbidBasicAuth,
    stripCredentials: stripCredentials,
  );
}

/// Single source of truth for building image HTTP headers across:
/// - Discover & SourceHome remote covers
/// - Bookshelf online manga covers (live source resolution + legacy fallback)
/// - Online manga pages, prefetch, and failure retries
class ImageRequestHeaders {
  const ImageRequestHeaders._();

  static const defaultAccept =
      'image/avif,image/webp,image/apng,image/*,*/*;q=0.8';

  // These headers describe the representation, never the source account.
  // Unknown names (including custom API keys) stay at their original origin.
  static bool isPublicHeader(String name) => const {
    'accept',
    'accept-language',
    'accept-encoding',
    'user-agent',
  }.contains(name.trim().toLowerCase());

  static void _retainPublicImageHeaders(Map<String, String> headers) {
    headers.removeWhere((name, value) {
      if (name.toLowerCase() != 'referer') return !isPublicHeader(name);
      final uri = Uri.tryParse(value);
      return uri == null ||
          !const {'http', 'https'}.contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment;
    });
  }

  static int _effectivePort(Uri uri) {
    if (uri.hasPort) return uri.port;
    return uri.scheme.toLowerCase() == 'https' ? 443 : 80;
  }

  static bool _isSameHostDifferentPort(Uri? a, Uri? b) {
    if (a == null || b == null || a.host.isEmpty || b.host.isEmpty) {
      return false;
    }
    return a.host.toLowerCase() == b.host.toLowerCase() &&
        _effectivePort(a) != _effectivePort(b);
  }

  static bool _isHttpsDowngrade(Uri? from, Uri? to) {
    if (from == null || to == null) return false;
    return from.scheme.toLowerCase() == 'https' &&
        to.scheme.toLowerCase() != 'https';
  }

  /// Sanitizes [headers] for a specific HTTP hop [hopUri] (initial request or
  /// redirect target), deduplicating header names case-insensitively and
  /// enforcing strict origin/port/HTTPS credential isolation (B · P1-03).
  static Map<String, String> sanitizeHeadersForHop({
    required Map<String, String>? headers,
    required String initialUrl,
    required Uri hopUri,
    String? credentialOrigin,
    bool requireHttpsForCredentials = false,
    bool forbidBasicAuth = false,
    bool stripCredentials = false,
  }) {
    final sanitized = <String, String>{};
    if (headers != null && headers.isNotEmpty) {
      for (final entry in headers.entries) {
        _putIgnoreCase(sanitized, entry.key, entry.value);
      }
    }
    if (forbidBasicAuth) {
      final existingAuth = _findHeader(sanitized, 'authorization');
      if (existingAuth != null &&
          existingAuth.toLowerCase().startsWith('basic ')) {
        sanitized.removeWhere((k, _) => k.toLowerCase() == 'authorization');
      }
    }

    final initialUri = Uri.tryParse(initialUrl.trim());
    final hopScheme = hopUri.scheme.toLowerCase();
    final validHttpHop =
        hopUri.hasScheme &&
        (hopScheme == 'http' || hopScheme == 'https') &&
        hopUri.host.isNotEmpty;
    final allowedOrigin =
        credentialOrigin != null && credentialOrigin.trim().isNotEmpty
        ? credentialOrigin.trim()
        : initialUrl.trim();
    final allowedOriginUri = Uri.tryParse(allowedOrigin);

    var allowCreds = !stripCredentials && validHttpHop;
    if (allowCreds && requireHttpsForCredentials && hopScheme != 'https') {
      allowCreds = false;
    }
    if (allowCreds && _isHttpsDowngrade(initialUri, hopUri)) {
      allowCreds = false;
    }
    if (allowCreds && _isHttpsDowngrade(allowedOriginUri, hopUri)) {
      allowCreds = false;
    }
    if (allowCreds &&
        !SourceIdentity.hasSameOriginHost(allowedOrigin, hopUri.toString())) {
      allowCreds = false;
    }
    if (allowCreds &&
        initialUri != null &&
        initialUri.hasScheme &&
        initialUri.host.isNotEmpty &&
        !SourceIdentity.hasSameOriginHost(
          initialUri.toString(),
          hopUri.toString(),
        )) {
      allowCreds = false;
    }

    if (!allowCreds) {
      _retainPublicImageHeaders(sanitized);
    }
    return sanitized;
  }

  static ResolvedImageRequest resolve({
    required String imageUrl,
    BookSource? source,
    String? fallbackSourceId,
    String globalDefaultUserAgent = '',
    SourceCookieStore? cookieStore,
    Map<String, String>? perImageHeaders,
    Map<String, String>? legacySnapshotHeaders,
    String? referer,
    int sessionRevision = 0,
    int retryAttempt = 0,
  }) {
    final trimmedUrl = imageUrl.trim();
    final imageUri = Uri.tryParse(trimmedUrl);
    final sourceBaseUri = source != null
        ? Uri.tryParse(source.baseUrl.trim())
        : null;
    final sameOriginHost =
        source != null &&
        imageUri != null &&
        imageUri.hasScheme &&
        imageUri.host.isNotEmpty &&
        SourceIdentity.hasSameOriginHost(source.baseUrl, trimmedUrl);
    final isSessionSource =
        source != null &&
        SourceAuthPolicy.authModeFor(source) == SourceAuthMode.sessionLogin;

    final headers = <String, String>{};
    String? snapshotCredentialOrigin;

    // 1. If the original source is gone (legacy BookItem), start with safe
    //    non-credential headers from the stored snapshot.
    if (source == null && legacySnapshotHeaders != null) {
      final snapshotReferer = _findHeader(legacySnapshotHeaders, 'referer');
      final snapshotSameHost =
          imageUri != null &&
          imageUri.hasScheme &&
          snapshotReferer != null &&
          SourceIdentity.hasSameOriginHost(snapshotReferer, trimmedUrl);
      if (snapshotSameHost) {
        snapshotCredentialOrigin = snapshotReferer;
      }

      for (final entry in legacySnapshotHeaders.entries) {
        final k = entry.key.trim();
        final v = entry.value.trim();
        if (k.isEmpty || v.isEmpty) continue;
        final lower = k.toLowerCase();
        if (lower == 'user-agent' ||
            lower == 'content-type' ||
            lower == 'content-length') {
          continue;
        }
        if ((lower == 'cookie' || lower == 'authorization') &&
            !snapshotSameHost) {
          continue;
        }
        _putIgnoreCase(headers, k, v);
      }
    }

    // 2. Preserve per-image dedicated headers (e.g. page-specific Referer,
    //    signed tokens, or domain-filtered Cookie from Android MangaWebEngine).
    if (perImageHeaders != null) {
      for (final entry in perImageHeaders.entries) {
        final k = entry.key.trim();
        final v = entry.value.trim();
        if (k.isEmpty || v.isEmpty) continue;
        final lower = k.toLowerCase();
        if (lower == 'user-agent' ||
            lower == 'content-type' ||
            lower == 'content-length') {
          continue;
        }
        _putIgnoreCase(headers, k, v);
      }
    }

    // 3. Layered User-Agent (N1/N2): per-image > source > rule > global > app.
    final snapshotUa = source == null
        ? _findHeader(legacySnapshotHeaders, 'user-agent')
        : null;
    final resolvedUa = UserAgentResolver.resolve(
      source: source,
      globalDefault: globalDefaultUserAgent.trim().isNotEmpty
          ? globalDefaultUserAgent
          : snapshotUa,
      requestHeaders: perImageHeaders,
    );
    _putIgnoreCase(headers, 'User-Agent', resolvedUa.value);

    // 4. Accept header (preserve per-image override if supplied).
    if (_findHeader(headers, 'accept') == null) {
      _putIgnoreCase(headers, 'Accept', defaultAccept);
    }

    // 5. Referer: per-image > explicit arg > source.baseUrl > legacy snapshot.
    if (_findHeader(headers, 'referer') == null) {
      final effectiveReferer = _firstNonEmpty([
        referer,
        source?.baseUrl,
        _findHeader(legacySnapshotHeaders, 'referer'),
      ]);
      if (effectiveReferer != null) {
        _putIgnoreCase(headers, 'Referer', effectiveReferer);
      }
    }

    // 6. Domain/path/expiry-scoped Cookie & shared auth-policy Basic Auth (N3/N5/B · P1-03).
    if (source != null) {
      final allowSessionCredentials =
          isSessionSource &&
          imageUri != null &&
          SourceAuthPolicy.allowsSameOriginCredentials(source, imageUri);

      if (isSessionSource) {
        // Session-login sources must NEVER carry Basic Authorization, and must
        // NEVER carry Cookie/Authorization on cross-origin, cross-port,
        // sibling-subdomain, or non-HTTPS image URLs (and must NOT re-fill
        // Cookie from cookieStore after stripping!).
        final existingAuth = _findHeader(headers, 'authorization');
        if (existingAuth != null &&
            existingAuth.toLowerCase().startsWith('basic ')) {
          headers.removeWhere((k, _) => k.toLowerCase() == 'authorization');
        }
        if (!allowSessionCredentials) {
          _retainPublicImageHeaders(headers);
        }
      } else {
        // Non-session sources still must not leak Authorization cross-origin /
        // cross-port, nor downgrade HTTPS source credentials to HTTP or cross-port.
        if (!sameOriginHost) {
          headers.removeWhere((k, _) => k.toLowerCase() == 'authorization');
        }
        if (_isHttpsDowngrade(sourceBaseUri, imageUri) ||
            _isSameHostDifferentPort(sourceBaseUri, imageUri)) {
          _retainPublicImageHeaders(headers);
        }
      }

      final allowCookieLookup = isSessionSource
          ? allowSessionCredentials
          : (imageUri != null &&
                imageUri.host.isNotEmpty &&
                !_isHttpsDowngrade(sourceBaseUri, imageUri) &&
                !_isSameHostDifferentPort(sourceBaseUri, imageUri));

      if (allowCookieLookup &&
          _findHeader(headers, 'cookie') == null &&
          imageUri.host.isNotEmpty) {
        final cookie = cookieStore != null
            ? cookieStore.cookieHeaderFor(source: source, uri: imageUri)
            : SourceCookieStore().cookieHeaderFor(
                source: source,
                uri: imageUri,
              );
        if (cookie.isNotEmpty) {
          _putIgnoreCase(headers, 'Cookie', cookie);
        }
      }
      if (_findHeader(headers, 'authorization') == null &&
          sameOriginHost &&
          SourceAuthPolicy.allowsBasicAuth(source)) {
        final raw = '${source.authUsername.trim()}:${source.authPassword}';
        _putIgnoreCase(
          headers,
          'Authorization',
          'Basic ${base64Encode(utf8.encode(raw))}',
        );
      }
    }

    final scopeSourceId =
        source?.id ??
        (fallbackSourceId != null && fallbackSourceId.trim().isNotEmpty
            ? fallbackSourceId.trim()
            : 'legacy');
    final cacheScope = retryAttempt > 0
        ? '$scopeSourceId|r$sessionRevision|a$retryAttempt'
        : '$scopeSourceId|r$sessionRevision';

    final credentialOrigin = isSessionSource
        ? source.baseUrl.trim()
        : (source != null && sameOriginHost
              ? source.baseUrl.trim()
              : (snapshotCredentialOrigin ?? trimmedUrl));
    final requireHttpsForCredentials =
        isSessionSource ||
        (sourceBaseUri?.scheme.toLowerCase() == 'https') ||
        (imageUri?.scheme.toLowerCase() == 'https');

    return ResolvedImageRequest(
      url: trimmedUrl,
      headers: headers,
      cacheScope: cacheScope,
      credentialOrigin: credentialOrigin,
      requireHttpsForCredentials: requireHttpsForCredentials,
      forbidBasicAuth: isSessionSource,
    );
  }

  static String? _findHeader(Map<String, String>? headers, String lowerName) {
    if (headers == null || headers.isEmpty) return null;
    for (final entry in headers.entries) {
      if (entry.key.trim().toLowerCase() == lowerName) {
        final v = entry.value.trim();
        if (v.isNotEmpty) return v;
      }
    }
    return null;
  }

  static void _putIgnoreCase(
    Map<String, String> target,
    String key,
    String value,
  ) {
    final k = key.trim();
    final v = value.trim();
    if (k.isEmpty || v.isEmpty) return;
    target.removeWhere(
      (existing, _) => existing.toLowerCase() == k.toLowerCase(),
    );
    target[k] = v;
  }

  static String? _firstNonEmpty(List<String?> candidates) {
    for (final c in candidates) {
      final trimmed = c?.trim() ?? '';
      if (trimmed.isNotEmpty) return trimmed;
    }
    return null;
  }
}
