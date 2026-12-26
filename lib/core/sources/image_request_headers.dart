import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/book_source.dart';
import 'source_cookie_store.dart';
import 'user_agent_resolver.dart';

/// Unified resolved image fetch descriptor used across remote covers,
/// bookshelf covers, manga pages, prefetch, and retries (N5).
@immutable
class ResolvedImageRequest {
  const ResolvedImageRequest({
    required this.url,
    required this.headers,
    required this.cacheScope,
  });

  final String url;
  final Map<String, String> headers;

  /// Cache isolation scope incorporating source identity, session revision,
  /// and retry attempt so switching sources or refreshing sessions never
  /// serves stale or cross-source cached images for identical URLs.
  final String cacheScope;
}

/// Single source of truth for building image HTTP headers across:
/// - Discover & SourceHome remote covers
/// - Bookshelf online manga covers (live source resolution + legacy fallback)
/// - Online manga pages, prefetch, and failure retries
class ImageRequestHeaders {
  const ImageRequestHeaders._();

  static const defaultAccept =
      'image/avif,image/webp,image/apng,image/*,*/*;q=0.8';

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
    final baseUri = source != null ? Uri.tryParse(source.baseUrl.trim()) : null;
    final sameOriginHost =
        imageUri != null &&
        baseUri != null &&
        imageUri.host.isNotEmpty &&
        baseUri.host.isNotEmpty &&
        imageUri.host.toLowerCase() == baseUri.host.toLowerCase();

    final headers = <String, String>{};

    // 1. If the original source is gone (legacy BookItem), start with safe
    //    non-credential headers from the stored snapshot.
    if (source == null && legacySnapshotHeaders != null) {
      final snapshotReferer = _findHeader(legacySnapshotHeaders, 'referer');
      final snapshotHost = snapshotReferer != null
          ? Uri.tryParse(snapshotReferer)?.host.toLowerCase()
          : null;
      final snapshotSameHost =
          imageUri != null &&
          snapshotHost != null &&
          snapshotHost.isNotEmpty &&
          imageUri.host.toLowerCase() == snapshotHost;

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

    // 6. Domain/path/expiry-scoped Cookie & same-host Basic Auth (N3/N5).
    if (source != null) {
      if (_findHeader(headers, 'cookie') == null &&
          imageUri != null &&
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
          source.authUsername.trim().isNotEmpty) {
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
    final cacheScope =
        retryAttempt > 0
        ? '$scopeSourceId|r$sessionRevision|a$retryAttempt'
        : '$scopeSourceId|r$sessionRevision';

    return ResolvedImageRequest(
      url: trimmedUrl,
      headers: headers,
      cacheScope: cacheScope,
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
    target.removeWhere((existing, _) => existing.toLowerCase() == k.toLowerCase());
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
