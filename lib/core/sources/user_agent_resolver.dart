import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/book_source.dart';

/// Identifies which configuration layer supplied the active User-Agent.
///
/// Precedence from highest to lowest (whitespace-only values are treated as unset):
/// 1. [requestExplicit]: Explicit `User-Agent` header on a single request.
/// 2. [sourceOverride]: Per-source independent `BookSource.userAgent`.
/// 3. [ruleBuiltIn]: Built-in UA declared inside a source's rule JSON
///    (`httpUserAgent` or `header` / `headers` `User-Agent`).
/// 4. [globalDefault]: User-configured global default UA in `ReaderSettings`.
/// 5. [appBuiltIn]: Application built-in default UA (`BookSource.defaultUserAgent`).
enum UserAgentLayer {
  requestExplicit('单次请求显式头'),
  sourceOverride('书源独立设置'),
  ruleBuiltIn('规则内置 UA'),
  globalDefault('用户全局默认'),
  appBuiltIn('应用内置默认');

  const UserAgentLayer(this.label);
  final String label;
}

@immutable
class ResolvedUserAgent {
  const ResolvedUserAgent({required this.value, required this.layer});

  final String value;
  final UserAgentLayer layer;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ResolvedUserAgent &&
          value == other.value &&
          layer == other.layer;

  @override
  int get hashCode => Object.hash(value, layer);

  @override
  String toString() => 'ResolvedUserAgent(${layer.name}: $value)';
}

/// Deterministic, stateless N1/N2 User-Agent resolver shared across Dart HTTP
/// requests, native engine payloads, cover requests, and settings UI.
class UserAgentResolver {
  const UserAgentResolver._();

  /// Trims whitespace; blank/whitespace-only values return `''` (unset).
  static String normalize(String? raw) => raw?.trim() ?? '';

  /// Resolves the global User-Agent shown in Settings (`globalDefault` -> `appBuiltIn`).
  static ResolvedUserAgent resolveGlobal(String? globalDefault) {
    final normalizedGlobal = normalize(globalDefault);
    if (normalizedGlobal.isNotEmpty) {
      return ResolvedUserAgent(
        value: normalizedGlobal,
        layer: UserAgentLayer.globalDefault,
      );
    }
    return const ResolvedUserAgent(
      value: BookSource.defaultUserAgent,
      layer: UserAgentLayer.appBuiltIn,
    );
  }

  /// Resolves the effective User-Agent following the locked 5-layer precedence:
  /// `requestExplicit > sourceOverride > ruleBuiltIn > globalDefault > appBuiltIn`.
  static ResolvedUserAgent resolve({
    BookSource? source,
    String? globalDefault,
    Map<String, String>? requestHeaders,
    Map<String, dynamic>? decodedRules,
  }) {
    final reqUa = extractHeaderUserAgent(requestHeaders);
    if (reqUa.isNotEmpty) {
      return ResolvedUserAgent(
        value: reqUa,
        layer: UserAgentLayer.requestExplicit,
      );
    }

    final sourceUa = normalize(source?.userAgent);
    if (sourceUa.isNotEmpty) {
      return ResolvedUserAgent(
        value: sourceUa,
        layer: UserAgentLayer.sourceOverride,
      );
    }

    if (source != null || decodedRules != null) {
      final ruleUa = extractRuleUserAgent(
        ruleJson: source?.ruleJson,
        decodedRules: decodedRules,
      );
      if (ruleUa.isNotEmpty) {
        return ResolvedUserAgent(
          value: ruleUa,
          layer: UserAgentLayer.ruleBuiltIn,
        );
      }
    }

    return resolveGlobal(globalDefault);
  }

  /// Resolves what User-Agent [source] will fall back to if its independent
  /// `source.userAgent` is cleared (`ruleBuiltIn > globalDefault > appBuiltIn`).
  static ResolvedUserAgent resolveFallbackForSource(
    BookSource source, {
    String? globalDefault,
  }) {
    final ruleUa = extractRuleUserAgent(ruleJson: source.ruleJson);
    if (ruleUa.isNotEmpty) {
      return ResolvedUserAgent(
        value: ruleUa,
        layer: UserAgentLayer.ruleBuiltIn,
      );
    }
    return resolveGlobal(globalDefault);
  }

  /// Finds a non-blank `User-Agent` value in [headers] (case-insensitive).
  static String extractHeaderUserAgent(Map<String, String>? headers) {
    if (headers == null || headers.isEmpty) return '';
    for (final entry in headers.entries) {
      if (entry.key.trim().toLowerCase() == 'user-agent') {
        final value = normalize(entry.value);
        if (value.isNotEmpty) return value;
      }
    }
    return '';
  }

  /// Extracts a built-in User-Agent from Legado/scraper rule JSON.
  ///
  /// Checks `httpUserAgent` first, then `header` / `headers` (`User-Agent` key,
  /// case-insensitive, supporting Map, JSON string, or `Key: Value` lines).
  static String extractRuleUserAgent({
    String? ruleJson,
    Map<String, dynamic>? decodedRules,
  }) {
    Map<String, dynamic>? rules = decodedRules;
    if (rules == null) {
      final raw = normalize(ruleJson);
      if (raw.isEmpty) return '';
      try {
        final parsed = jsonDecode(raw);
        if (parsed is Map) {
          rules = Map<String, dynamic>.from(parsed);
        }
      } catch (_) {
        return '';
      }
    }
    if (rules == null || rules.isEmpty) return '';

    final direct = normalize(rules['httpUserAgent']?.toString());
    if (direct.isNotEmpty) return direct;

    for (final field in const ['header', 'headers']) {
      final extracted = _extractUserAgentFromRawHeaders(rules[field]);
      if (extracted.isNotEmpty) return extracted;
    }
    return '';
  }

  static String _extractUserAgentFromRawHeaders(dynamic raw) {
    if (raw == null) return '';
    if (raw is Map) {
      for (final entry in raw.entries) {
        if (entry.key.toString().trim().toLowerCase() == 'user-agent') {
          final value = normalize(entry.value?.toString());
          if (value.isNotEmpty) return value;
        }
      }
      return '';
    }
    final text = normalize(raw.toString());
    if (text.isEmpty) return '';
    if (text.startsWith('{')) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          return _extractUserAgentFromRawHeaders(decoded);
        }
      } catch (_) {
        return '';
      }
    }
    for (final line in text.split('\n')) {
      final idx = line.indexOf(':');
      if (idx <= 0) continue;
      final key = line.substring(0, idx).trim().toLowerCase();
      if (key == 'user-agent') {
        final value = normalize(line.substring(idx + 1));
        if (value.isNotEmpty) return value;
      }
    }
    return '';
  }
}
