import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../models/book_source.dart';
import 'request_scheduler.dart';
import 'source_identity.dart';

/// Immutable session/lifecycle snapshot bound synchronously BEFORE a source
/// operation is enqueued or awaits its first async boundary (A · P1-01).
class SourceOperationScope {
  const SourceOperationScope({
    required this.sourceId,
    required this.startEpoch,
    required this.accountKey,
    required this.enforcePersistedScope,
    required this.isTemporaryPreview,
    required this.token,
    required this.validate,
    required this.validateLifecycle,
  });

  final String sourceId;
  final int startEpoch;
  final String accountKey;
  final bool enforcePersistedScope;
  final bool isTemporaryPreview;
  final RequestToken token;

  /// Throws [RequestCancelledException] or [TimeoutException] if the operation
  /// token was cancelled/expired, the source's session epoch changed, or its
  /// persisted enabled/account scope became invalid.
  final void Function() validate;

  /// Validates cancellation, session epoch, and persisted enabled/account
  /// scope WITHOUT throwing on this child token's own sub-budget expiry.
  final void Function() validateLifecycle;
}

/// Identifies specialized custom-JSON adapters that use their own protocol
/// and session authentication flow rather than generic REST + HTTP Basic Auth.
enum SpecialSourceEngine { zlibrary }

/// Authentication strategy bound to a [BookSource].
enum SourceAuthMode {
  /// No credentials configured.
  none,

  /// Standard HTTP Basic Authorization on same-origin requests.
  basicAuth,

  /// Explicit session-based login (e.g. Z-Library eAPI remix cookies).
  /// Never falls back to HTTP Basic Authorization on API or image requests.
  sessionLogin,
}

/// Thrown when a source request violates transport/origin security invariants
/// (e.g., plaintext HTTP credential submission, protocol downgrade, or
/// cross-origin redirect on an authenticated endpoint).
class SourceSecurityException implements Exception {
  const SourceSecurityException(this.message);

  final String message;

  @override
  String toString() => 'SourceSecurityException: $message';
}

/// Pure, stateless, side-effect-free recognition, authentication, endpoint
/// validation, and secret redaction policy shared across [BookSourceService],
/// dedicated source adapters, and [ImageRequestHeaders].
class SourceAuthPolicy {
  const SourceAuthPolicy._();

  /// Strict allowlist of legacy Z-Library apex domains used ONLY when a
  /// legacy customJson source omits `ruleJson.engine` AND explicitly points
  /// its same-origin `searchUrlTemplate` to `/eapi/book/...`.
  static const Set<String> _legacyZLibraryDomains = {
    'z-library.ec',
    'z-library.sk',
    'z-library.se',
    'z-library.rs',
    'z-library.gs',
    'z-library.do',
    'z-library.fm',
    'z-library.id',
    'z-lib.org',
    'singlelogin.re',
    'singlelogin.se',
  };

  static final RegExp _urlRegex = RegExp(
    r'''https?://[^\s\)\]\}>"']+''',
    caseSensitive: false,
  );
  static final RegExp _bearerBasicRegex = RegExp(
    r'\b(Basic|Bearer)\s+[A-Za-z0-9+/=._\-]{6,}',
    caseSensitive: false,
  );
  static final RegExp _headerSecretRegex = RegExp(
    r'\b(Authorization|Cookie|Set-Cookie|X-Auth-Token|X-Api-Key)\s*:\s*[^\r\n]+',
    caseSensitive: false,
  );
  static final RegExp _quotedSecretRegex = RegExp(
    r'''(["'](?:password|passwd|pwd|secret|token|remix_userkey|remix_userid|cookie|authorization|email)["']\s*:\s*)(["'])([^"']+)\2''',
    caseSensitive: false,
  );
  static final RegExp _kvSecretRegex = RegExp(
    r'''\b(password|passwd|pwd|secret|token|access_token|refresh_token|api_key|apikey|remix_userkey|remix_userid|cookie|sig|signature|x-amz-signature)=([^\s&;,)"']+)''',
    caseSensitive: false,
  );

  /// Safely parses `source.ruleJson` into a JSON object map.
  /// Returns `null` when empty, non-object, or malformed JSON.
  static Map<String, dynamic>? tryParseRuleConfig(BookSource? source) {
    if (source == null) return null;
    final raw = source.ruleJson.trim();
    if (raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
    } catch (_) {
      // Malformed ruleJson must never trigger special-adapter routing.
    }
    return null;
  }

  static final RegExp _singleDnsLabelRegex = RegExp(
    r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
  );

  /// Classifies whether [source] belongs to a specialized adapter.
  ///
  /// Priority:
  /// 1. Explicit `ruleJson["engine"]` key:
  ///    - If `ruleJson` is non-empty and malformed (or not a JSON object),
  ///      returns `null` (never guesses).
  ///    - If the `"engine"` key is PRESENT at all, ONLY an exact string value
  ///      `"zlibrary"` (case-insensitive, trimmed) routes to the specialized
  ///      adapter. Empty string `""`, whitespace, `null`, non-string values,
  ///      or any other engine name MUST stay on the ordinary customJson path
  ///      and NEVER fall back to legacy heuristics (E · P1-04).
  /// 2. Strict legacy compatibility ONLY when `ruleJson` has NO `"engine"` key:
  ///    requires an `https://` `baseUrl` (no userinfo, valid port) whose host
  ///    is an exact allowlisted apex domain OR a single-label direct subdomain
  ///    (rejecting multi-level subdomains such as `a.b.z-lib.org`) AND a
  ///    same-origin `searchUrlTemplate` whose path starts with `/eapi/book/`.
  static SpecialSourceEngine? detectSpecialEngine(BookSource? source) {
    if (source == null || source.type != BookSourceType.customJson) {
      return null;
    }

    final rawRule = source.ruleJson.trim();
    if (rawRule.isNotEmpty) {
      final config = tryParseRuleConfig(source);
      if (config == null) {
        // Corrupted or non-object ruleJson must stay on ordinary path.
        return null;
      }
      if (config.containsKey('engine')) {
        final rawEngine = config['engine'];
        if (rawEngine is String &&
            rawEngine.trim().toLowerCase() == 'zlibrary') {
          return SpecialSourceEngine.zlibrary;
        }
        // Any other value (`""`, whitespace, `null`, non-string, other engine)
        // explicitly opts out of legacy heuristic routing.
        return null;
      }
    }

    return _matchesStrictLegacyZLibrary(source)
        ? SpecialSourceEngine.zlibrary
        : null;
  }

  static bool isZLibrarySource(BookSource? source) =>
      detectSpecialEngine(source) == SpecialSourceEngine.zlibrary;

  static bool _isStrictLegacyZLibraryHost(String host) {
    for (final domain in _legacyZLibraryDomains) {
      if (host == domain) return true;
      final suffix = '.$domain';
      if (host.endsWith(suffix)) {
        final prefix = host.substring(0, host.length - suffix.length);
        // Single-label direct subdomain ONLY: no nested dots (`a.b.z-lib.org`).
        if (!prefix.contains('.') && _singleDnsLabelRegex.hasMatch(prefix)) {
          return true;
        }
      }
    }
    return false;
  }

  static bool _matchesStrictLegacyZLibrary(BookSource source) {
    final baseUri = Uri.tryParse(source.baseUrl.trim());
    if (baseUri == null ||
        baseUri.scheme.toLowerCase() != 'https' ||
        baseUri.host.isEmpty ||
        baseUri.userInfo.isNotEmpty ||
        (baseUri.hasPort && (baseUri.port < 1 || baseUri.port > 65535))) {
      return false;
    }
    final host = baseUri.host.toLowerCase();
    if (!_isStrictLegacyZLibraryHost(host)) return false;

    final rawSearch = source.searchUrlTemplate.trim();
    if (rawSearch.isEmpty || rawSearch.startsWith('//')) return false;
    final parsedSearch = Uri.tryParse(rawSearch);
    if (parsedSearch == null ||
        parsedSearch.userInfo.isNotEmpty ||
        parsedSearch.pathSegments.any((seg) => seg == '..')) {
      return false;
    }

    if (parsedSearch.hasScheme) {
      if (parsedSearch.scheme.toLowerCase() != 'https' ||
          !SourceIdentity.hasSameOriginHost(
            baseUri.toString(),
            parsedSearch.toString(),
          )) {
        return false;
      }
      return parsedSearch.path.toLowerCase().startsWith('/eapi/book/');
    }

    return parsedSearch.path.toLowerCase().startsWith('/eapi/book/');
  }

  /// Resolves the active authentication strategy for [source].
  static SourceAuthMode authModeFor(BookSource? source) {
    if (source == null) return SourceAuthMode.none;
    if (isZLibrarySource(source)) return SourceAuthMode.sessionLogin;
    if (source.authUsername.trim().isNotEmpty) {
      return SourceAuthMode.basicAuth;
    }
    return SourceAuthMode.none;
  }

  /// Returns `true` ONLY when [source] is permitted to derive HTTP Basic
  /// `Authorization` headers from `authUsername`/`authPassword`.
  static bool allowsBasicAuth(BookSource? source) =>
      authModeFor(source) == SourceAuthMode.basicAuth;

  /// Returns `true` when [targetUri] shares the exact scheme, host, and
  /// effective port with [source.baseUrl]. For session-login sources, also
  /// mandates `https://`.
  static bool allowsSameOriginCredentials(BookSource source, Uri targetUri) {
    if (!targetUri.hasScheme || targetUri.host.isEmpty) return false;
    if (!SourceIdentity.hasSameOriginHost(
      source.baseUrl,
      targetUri.toString(),
    )) {
      return false;
    }
    if (authModeFor(source) == SourceAuthMode.sessionLogin &&
        targetUri.scheme.toLowerCase() != 'https') {
      return false;
    }
    return true;
  }

  /// Validates that [source.baseUrl] is a strict HTTPS origin without embedded
  /// userinfo or invalid ports, then resolves [rawEndpoint] and guarantees the
  /// resulting URI stays on the EXACT same HTTPS scheme, host, and effective
  /// port (rejecting plaintext HTTP, protocol-relative URLs, path traversal,
  /// cross-origin absolute URLs, and port switches before any packet is sent).
  static Uri resolveHttpsSameOriginEndpoint(
    BookSource source,
    String rawEndpoint, {
    required String endpointLabel,
  }) {
    final baseUri = requireHttpsOrigin(source.baseUrl, label: '书源地址');
    final trimmed = rawEndpoint.trim();
    if (trimmed.isEmpty) {
      throw SourceSecurityException('$endpointLabel 路径为空');
    }
    if (trimmed.startsWith('//')) {
      throw SourceSecurityException('$endpointLabel 不允许协议相对地址');
    }
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null) {
      throw SourceSecurityException('$endpointLabel 地址格式无效');
    }
    if (parsed.userInfo.isNotEmpty) {
      throw SourceSecurityException('$endpointLabel 不允许内嵌账号凭据');
    }
    if (parsed.pathSegments.any((seg) => seg == '..')) {
      throw SourceSecurityException('$endpointLabel 路径包含非法越界段');
    }

    Uri resolved;
    if (parsed.hasScheme) {
      if (parsed.scheme.toLowerCase() != 'https') {
        throw SourceSecurityException('$endpointLabel 仅允许 HTTPS 安全传输');
      }
      if (parsed.hasPort && (parsed.port < 1 || parsed.port > 65535)) {
        throw SourceSecurityException('$endpointLabel 端口无效');
      }
      resolved = parsed;
    } else {
      final normalizedBase = baseUri.path.endsWith('/')
          ? baseUri
          : baseUri.replace(path: '${baseUri.path}/');
      final relative = trimmed.startsWith('/') ? trimmed : '/$trimmed';
      resolved = normalizedBase.resolve(relative);
    }

    if (resolved.scheme.toLowerCase() != 'https' ||
        resolved.host.isEmpty ||
        resolved.userInfo.isNotEmpty ||
        !SourceIdentity.hasSameOriginHost(
          baseUri.toString(),
          resolved.toString(),
        )) {
      throw SourceSecurityException(
        '$endpointLabel 必须与配置的 HTTPS 书源保持同源（协议、域名与端口一致）',
      );
    }
    return resolved;
  }

  /// Validates that [rawBaseUrl] is a strict HTTPS origin (`https://host[:port]`).
  static Uri requireHttpsOrigin(String rawBaseUrl, {String label = '目标地址'}) {
    final trimmed = rawBaseUrl.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw SourceSecurityException('$label 缺少有效的 HTTPS 地址');
    }
    if (uri.scheme.toLowerCase() != 'https') {
      throw SourceSecurityException('$label 拒绝明文 ${uri.scheme.toUpperCase()}，仅允许 HTTPS');
    }
    if (uri.userInfo.isNotEmpty) {
      throw SourceSecurityException('$label 不允许内嵌账号凭据');
    }
    if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) {
      throw SourceSecurityException('$label 端口无效');
    }
    return uri;
  }

  /// Validates a redirect or second-hop file download URI for a session-login
  /// source. Enforces HTTPS (rejecting downgrade to HTTP or non-HTTP schemes).
  /// When [allowCrossOriginPublicCdn] is false, also enforces exact same-origin.
  static ({Uri uri, bool isSameOrigin}) validateSessionTargetUri(
    Uri candidate, {
    required Uri baseOriginUri,
    required bool allowCrossOriginPublicCdn,
    required String label,
  }) {
    if (!candidate.hasScheme || candidate.host.isEmpty) {
      throw SourceSecurityException('$label 地址无效');
    }
    if (candidate.scheme.toLowerCase() != 'https') {
      throw SourceSecurityException(
        '$label 拒绝降级为明文 ${candidate.scheme.toUpperCase()} 传输',
      );
    }
    if (candidate.userInfo.isNotEmpty) {
      throw SourceSecurityException('$label 不允许包含 URL 凭据');
    }
    if (candidate.hasPort && (candidate.port < 1 || candidate.port > 65535)) {
      throw SourceSecurityException('$label 端口无效');
    }
    final isSameOrigin = SourceIdentity.hasSameOriginHost(
      baseOriginUri.toString(),
      candidate.toString(),
    );
    if (!isSameOrigin && !allowCrossOriginPublicCdn) {
      throw SourceSecurityException('$label 拒绝跨源重定向或非预期目标');
    }
    return (uri: candidate, isSameOrigin: isSameOrigin);
  }

  /// Computes a non-reversible fingerprint representing the exact account &
  /// origin scope of [source] so in-flight auth responses can be rejected if
  /// the account or origin changed mid-flight.
  static String accountFingerprint(BookSource source) {
    final origin = SourceIdentity.normalizeCanonicalUrl(source.baseUrl);
    final user = source.authUsername.trim().toLowerCase();
    final passHash = sha256.convert(utf8.encode(source.authPassword)).toString();
    final cookieHash = sha256
        .convert(utf8.encode(source.cookieHeader.trim()))
        .toString();
    return sha256
        .convert(utf8.encode('${source.id}|$origin|$user|$passHash|$cookieHash'))
        .toString();
  }

  /// Redacts passwords, cookies, tokens, signed URL queries, and echoed
  /// credentials from exception messages and logs.
  static String redactSensitiveText(
    String rawText, {
    BookSource? source,
    Iterable<String> extraSecrets = const [],
  }) {
    var out = rawText;

    // 1. Strip userinfo and query strings from any embedded URLs.
    out = out.replaceAllMapped(_urlRegex, (m) {
      final raw = m.group(0) ?? '';
      final u = Uri.tryParse(raw);
      if (u == null || !u.hasScheme || u.host.isEmpty) return '[URL已脱敏]';
      final portPart = u.hasPort ? ':${u.port}' : '';
      final queryPart = u.hasQuery ? '?[已脱敏]' : '';
      return '${u.scheme}://${u.host}$portPart${u.path}$queryPart';
    });

    // 2. Redact known source credentials and extra secrets verbatim.
    final secrets = <String>[
      ...extraSecrets,
      if (source != null) ...[
        source.authUsername,
        source.authPassword,
        source.cookieHeader,
        if (source.authUsername.trim().isNotEmpty &&
            source.authPassword.isNotEmpty)
          base64Encode(
            utf8.encode('${source.authUsername.trim()}:${source.authPassword}'),
          ),
      ],
    ];
    if (source != null && source.cookieHeader.trim().isNotEmpty) {
      for (final part in source.cookieHeader.split(';')) {
        final pair = part.trim();
        if (pair.isEmpty) continue;
        secrets.add(pair);
        final eq = pair.indexOf('=');
        if (eq > 0) {
          secrets.add(pair.substring(eq + 1).trim());
        }
      }
    }
    for (final secret in secrets) {
      final trimmed = secret.trim();
      if (trimmed.length >= 2) {
        out = out.replaceAll(trimmed, '[已脱敏]');
      }
    }

    // 3. Redact generic header, bearer/basic, JSON, and kv secret patterns.
    out = out.replaceAllMapped(
      _headerSecretRegex,
      (m) => '${m.group(1)}: [已脱敏]',
    );
    out = out.replaceAllMapped(
      _bearerBasicRegex,
      (m) => '${m.group(1)} [已脱敏]',
    );
    out = out.replaceAllMapped(
      _quotedSecretRegex,
      (m) => '${m.group(1)}${m.group(2)}[已脱敏]${m.group(2)}',
    );
    out = out.replaceAllMapped(
      _kvSecretRegex,
      (m) => '${m.group(1)}=[已脱敏]',
    );

    return out.replaceAll(RegExp(r'\s+'), ' ').trim();
  }
}
