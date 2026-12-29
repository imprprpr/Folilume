import 'dart:io' show HttpDate;

import 'package:flutter/foundation.dart';

import '../models/book_source.dart';

/// Origin of a cookie entry within a source's isolated session store.
enum CookieOrigin { manual, server, script }

@immutable
class StoredCookie {
  const StoredCookie({
    required this.sourceId,
    required this.name,
    required this.value,
    required this.domain,
    required this.hostOnly,
    required this.path,
    required this.secure,
    required this.origin,
    this.expiresAt,
    this.deleted = false,
  });

  final String sourceId;
  final String name;
  final String value;

  /// Lowercase domain without leading dot.
  final String domain;
  final bool hostOnly;
  final String path;
  final bool secure;
  final CookieOrigin origin;
  final DateTime? expiresAt;

  /// Tombstone set when a server/script explicitly logs out or expires a cookie
  /// so a stale manual cookie with the same name is not silently re-sent.
  final bool deleted;

  bool isExpired(DateTime now) => expiresAt != null && !expiresAt!.isAfter(now);

  bool matches(Uri uri, {DateTime? now}) {
    if (deleted) return false;
    final clock = now ?? DateTime.now();
    if (isExpired(clock)) return false;
    if (secure && uri.scheme.toLowerCase() != 'https') return false;
    if (!domainMatches(uri.host)) return false;
    return pathMatches(uri.path);
  }

  bool domainMatches(String requestHost) {
    final host = requestHost.trim().toLowerCase();
    if (host.isEmpty || domain.isEmpty) return false;
    if (hostOnly) return host == domain;
    return host == domain || host.endsWith('.$domain');
  }

  bool pathMatches(String requestPath) {
    final req = requestPath.isEmpty ? '/' : requestPath;
    if (req == path) return true;
    if (req.startsWith(path)) {
      if (path.endsWith('/')) return true;
      return req.length > path.length && req[path.length] == '/';
    }
    return false;
  }
}

/// Per-source RFC 6265 cookie session store (N3).
///
/// - Strictly isolates cookies by `sourceId` (two sources on the same domain
///   never share login sessions).
/// - Distinguishes `manual` (`BookSource.cookieHeader`), `server` (`Set-Cookie`),
///   and `script` cookies.
/// - Enforces domain, hostOnly, path, scheme (`Secure`), and expiration/logout
///   so cross-domain requests and redirects never leak unrelated credentials.
class SourceCookieStore {
  SourceCookieStore({DateTime Function()? clock, this.onSessionChanged})
    : _clock = clock ?? DateTime.now;

  final void Function(String sourceId)? onSessionChanged;
  final DateTime Function() _clock;
  final Map<String, List<StoredCookie>> _runtimeBySource =
      <String, List<StoredCookie>>{};
  final Map<String, int> _sessionEpochBySource = <String, int>{};

  /// Monotonically increasing epoch per source incremented on [clearSession]
  /// so late-arriving HTTP responses from an older account/session cannot
  /// write stale cookies back into the new session (B01).
  int sessionEpoch(String sourceId) => _sessionEpochBySource[sourceId] ?? 0;

  /// Splits a combined HTTP `set-cookie` header string (where `package:http`
  /// joins multiple `Set-Cookie` headers with `, `) without breaking `Expires`
  /// timestamps like `Wed, 21 Oct 2026 07:28:00 GMT`.
  static List<String> splitSetCookieHeader(String? rawHeader) {
    if (rawHeader == null || rawHeader.trim().isEmpty) return const [];
    final parts = rawHeader.split(RegExp(r',(?=\s*[^;=,\s]+=)'));
    return parts.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
  }

  /// Parses manual `BookSource.cookieHeader` (`k1=v1; k2=v2`) bound host-only
  /// to the source's `baseUrl` host so it never leaks to unrelated domains.
  static List<StoredCookie> parseManualCookies(BookSource source) {
    final raw = source.cookieHeader.trim();
    if (raw.isEmpty) return const [];
    final baseUri = Uri.tryParse(source.baseUrl.trim());
    final host = baseUri?.host.trim().toLowerCase() ?? '';
    if (host.isEmpty) return const [];

    final out = <StoredCookie>[];
    final seenNames = <String>{};
    for (final part in raw.split(';')) {
      final trimmed = part.trim();
      if (trimmed.isEmpty) continue;
      final eq = trimmed.indexOf('=');
      if (eq <= 0) continue;
      final name = trimmed.substring(0, eq).trim();
      final value = trimmed.substring(eq + 1).trim();
      if (name.isEmpty) continue;
      final lower = name.toLowerCase();
      if (lower == 'domain' ||
          lower == 'path' ||
          lower == 'expires' ||
          lower == 'max-age' ||
          lower == 'samesite' ||
          lower == 'secure' ||
          lower == 'httponly') {
        continue;
      }
      if (!seenNames.add(name)) {
        out.removeWhere((c) => c.name == name);
      }
      out.add(
        StoredCookie(
          sourceId: source.id,
          name: name,
          value: value,
          domain: host,
          hostOnly: true,
          path: '/',
          secure: baseUri?.scheme.toLowerCase() == 'https',
          origin: CookieOrigin.manual,
        ),
      );
    }
    return out;
  }

  /// Saves `Set-Cookie` headers returned by [responseUri] into [sourceId]'s
  /// isolated session store. Handles `Max-Age=0` / past `Expires` logouts and
  /// rejects cookies targeting unrelated domains.
  void saveFromSetCookieHeaders(
    String sourceId,
    Uri responseUri,
    Iterable<String> setCookieHeaders, {
    CookieOrigin origin = CookieOrigin.server,
    int? expectedEpoch,
    bool forceSecure = false,
  }) {
    final now = _clock();
    final host = responseUri.host.trim().toLowerCase();
    if (sourceId.isEmpty || host.isEmpty) return;
    if (expectedEpoch != null && sessionEpoch(sourceId) != expectedEpoch) {
      return;
    }

    for (final raw in setCookieHeaders) {
      final parsed = _parseSetCookie(
        sourceId: sourceId,
        responseUri: responseUri,
        raw: raw,
        origin: origin,
        now: now,
        forceSecure: forceSecure,
      );
      if (parsed == null) continue;
      _upsertRuntimeCookie(parsed, now);
    }
  }

  /// Stores a script-written cookie (`Set-Cookie` format or `k=v; k2=v2`) for
  /// [sourceId] scoped to [uri]. Defaults [secure] to `true` whenever [uri]
  /// uses HTTPS so session tokens cannot leak over plaintext HTTP (D · P1-02).
  void setScriptCookie(
    String sourceId,
    Uri uri,
    String rawCookie, {
    int? expectedEpoch,
    bool? secure,
  }) {
    final trimmed = rawCookie.trim();
    if (sourceId.isEmpty || trimmed.isEmpty) return;
    if (expectedEpoch != null && sessionEpoch(sourceId) != expectedEpoch) {
      return;
    }
    final now = _clock();
    final effectiveSecure = secure ?? (uri.scheme.toLowerCase() == 'https');

    // Detect if rawCookie carries cookie attributes (Set-Cookie style)
    final hasAttributes = RegExp(
      r';\s*(domain|path|expires|max-age|secure|httponly|samesite)\b',
      caseSensitive: false,
    ).hasMatch(trimmed);
    if (hasAttributes) {
      final parsed = _parseSetCookie(
        sourceId: sourceId,
        responseUri: uri,
        raw: trimmed,
        origin: CookieOrigin.script,
        now: now,
        forceSecure: effectiveSecure,
      );
      if (parsed != null) {
        _upsertRuntimeCookie(parsed, now);
      }
      return;
    }

    final host = uri.host.trim().toLowerCase();
    if (host.isEmpty) return;
    for (final segment in trimmed.split(';')) {
      final item = segment.trim();
      final eq = item.indexOf('=');
      if (eq <= 0) continue;
      final name = item.substring(0, eq).trim();
      final value = item.substring(eq + 1).trim();
      if (name.isEmpty) continue;
      _upsertRuntimeCookie(
        StoredCookie(
          sourceId: sourceId,
          name: name,
          value: value,
          domain: host,
          hostOnly: true,
          path: '/',
          secure: effectiveSecure,
          origin: CookieOrigin.script,
        ),
        now,
      );
    }
  }

  /// Builds the `Cookie` request header for [uri] within [source]'s isolated
  /// session. Returns `''` when no cookies match [uri].
  String cookieHeaderFor({BookSource? source, required Uri uri}) {
    if (source == null || source.id.isEmpty) return '';
    final now = _clock();
    final runtime = _runtimeBySource[source.id];
    if (runtime != null) {
      runtime.removeWhere((c) => !c.deleted && c.isExpired(now));
    }

    final matching = <StoredCookie>[];
    final shadowedByRuntime = <String>{};

    if (runtime != null) {
      for (final c in runtime) {
        if (c.deleted) {
          if (c.domainMatches(uri.host) && c.pathMatches(uri.path)) {
            shadowedByRuntime.add(c.name);
          }
          continue;
        }
        if (c.matches(uri, now: now)) {
          matching.add(c);
          shadowedByRuntime.add(c.name);
        }
      }
    }

    for (final manual in parseManualCookies(source)) {
      if (shadowedByRuntime.contains(manual.name)) continue;
      if (manual.matches(uri, now: now)) {
        matching.add(manual);
      }
    }

    if (matching.isEmpty) return '';
    // RFC 6265: longer paths first
    matching.sort((a, b) => b.path.length.compareTo(a.path.length));
    return matching.map((c) => '${c.name}=${c.value}').join('; ');
  }

  /// Clears runtime (`server` & `script`) cookies and logout tombstones for
  /// [sourceId] and bumps its session epoch so late responses cannot restore
  /// stale cookies. Does not mutate `BookSource.cookieHeader`.
  void clearSession(String sourceId) {
    final trimmed = sourceId.trim();
    if (trimmed.isEmpty) return;
    _sessionEpochBySource[trimmed] = sessionEpoch(trimmed) + 1;
    _runtimeBySource.remove(trimmed);
  }

  /// Whether [sourceId] currently has any active runtime session cookies.
  bool hasRuntimeSession(String sourceId) {
    final now = _clock();
    final list = _runtimeBySource[sourceId];
    if (list == null || list.isEmpty) return false;
    return list.any((c) => !c.deleted && !c.isExpired(now));
  }

  void _upsertRuntimeCookie(StoredCookie cookie, DateTime now) {
    final list = _runtimeBySource.putIfAbsent(
      cookie.sourceId,
      () => <StoredCookie>[],
    );
    final unchanged = list.any(
      (c) =>
          c.name == cookie.name &&
          c.domain == cookie.domain &&
          c.path == cookie.path &&
          c.hostOnly == cookie.hostOnly &&
          c.secure == cookie.secure &&
          c.value == cookie.value &&
          c.deleted == cookie.deleted &&
          !c.isExpired(now) &&
          !cookie.isExpired(now),
    );
    list.removeWhere(
      (c) =>
          c.name == cookie.name &&
          c.domain == cookie.domain &&
          c.path == cookie.path,
    );
    if (cookie.deleted || cookie.isExpired(now)) {
      list.add(
        StoredCookie(
          sourceId: cookie.sourceId,
          name: cookie.name,
          value: '',
          domain: cookie.domain,
          hostOnly: cookie.hostOnly,
          path: cookie.path,
          secure: false,
          origin: cookie.origin,
          deleted: true,
        ),
      );
    } else {
      list.add(cookie);
    }
    if (!unchanged) onSessionChanged?.call(cookie.sourceId);
  }

  static StoredCookie? _parseSetCookie({
    required String sourceId,
    required Uri responseUri,
    required String raw,
    required CookieOrigin origin,
    required DateTime now,
    bool forceSecure = false,
  }) {
    final segments = raw.split(';');
    if (segments.isEmpty) return null;
    final first = segments.first.trim();
    final eq = first.indexOf('=');
    if (eq <= 0) return null;

    final name = first.substring(0, eq).trim();
    final value = first.substring(eq + 1).trim();
    if (name.isEmpty) return null;

    final responseHost = responseUri.host.trim().toLowerCase();
    if (responseHost.isEmpty) return null;

    var domain = responseHost;
    var hostOnly = true;
    var path = _defaultPath(responseUri.path);
    var secure = forceSecure;
    DateTime? expiresAt;
    var explicitlyExpired = false;

    for (var i = 1; i < segments.length; i++) {
      final attr = segments[i].trim();
      if (attr.isEmpty) continue;
      final aEq = attr.indexOf('=');
      final key = (aEq > 0 ? attr.substring(0, aEq) : attr)
          .trim()
          .toLowerCase();
      final val = aEq > 0 ? attr.substring(aEq + 1).trim() : '';

      switch (key) {
        case 'domain':
          var candidate = val.toLowerCase();
          while (candidate.startsWith('.')) {
            candidate = candidate.substring(1);
          }
          if (candidate.isEmpty) continue;
          // Reject cookies attempting to target a different/unrelated domain.
          if (responseHost != candidate &&
              !responseHost.endsWith('.$candidate')) {
            return null;
          }
          domain = candidate;
          hostOnly = false;
        case 'path':
          if (val.startsWith('/')) {
            path = val;
          }
        case 'secure':
          secure = true;
        case 'max-age':
          final secs = int.tryParse(val);
          if (secs != null) {
            if (secs <= 0) {
              explicitlyExpired = true;
              expiresAt = now.subtract(const Duration(seconds: 1));
            } else {
              explicitlyExpired = false;
              expiresAt = now.add(Duration(seconds: secs));
            }
          }
        case 'expires':
          // Max-Age takes precedence over Expires per RFC 6265 §5.3
          if (expiresAt == null) {
            final parsed = _tryParseHttpDate(val);
            if (parsed != null) {
              expiresAt = parsed;
              if (!parsed.isAfter(now)) {
                explicitlyExpired = true;
              }
            }
          }
      }
    }

    return StoredCookie(
      sourceId: sourceId,
      name: name,
      value: value,
      domain: domain,
      hostOnly: hostOnly,
      path: path,
      secure: secure,
      origin: origin,
      expiresAt: expiresAt,
      deleted: explicitlyExpired,
    );
  }

  static String _defaultPath(String requestPath) {
    if (requestPath.isEmpty || !requestPath.startsWith('/')) return '/';
    final lastSlash = requestPath.lastIndexOf('/');
    if (lastSlash <= 0) return '/';
    return requestPath.substring(0, lastSlash);
  }

  static DateTime? _tryParseHttpDate(String raw) {
    if (raw.isEmpty) return null;
    try {
      return HttpDate.parse(raw);
    } catch (_) {
      return DateTime.tryParse(raw);
    }
  }
}
