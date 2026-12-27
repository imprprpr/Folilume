import 'dart:convert';
import 'dart:io';

import '../models/book_source.dart';
import 'legado_rule_normalizer.dart';
import 'source_identity.dart';

/// Parsed entry preview shown to the user before batch-importing sources.
class ImportedSourcePreview {
  const ImportedSourcePreview({
    required this.source,
    required this.group,
    required this.hasUnsupportedScriptRules,
    this.usesScriptEngine = false,
  });

  final BookSource source;
  final String group;

  /// Legacy flag kept for API compatibility. Entries carrying Legado JS/Jsoup
  /// rules are now executed by the built-in Rhino engine, so this is false.
  final bool hasUnsupportedScriptRules;

  /// True when the entry is a `BookSourceType.legadoJs` web manga source whose
  /// rules are interpreted by Android Rhino + org.jsoup.Jsoup at runtime.
  final bool usesScriptEngine;
}

/// Codec for importing & exporting book sources in both plain JSON and
/// Base64 + Zlib compressed `.txt` packages.
class SourceImportExport {
  const SourceImportExport._();

  /// Decodes either plain JSON (array or single object) or Base64 + Zlib text.
  static List<ImportedSourcePreview> parseRawPayload(
    String rawInput, {
    String? overrideParentGroup,
  }) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('输入内容为空');
    }

    String jsonText;
    if (trimmed.startsWith('[') || trimmed.startsWith('{')) {
      jsonText = trimmed;
    } else {
      jsonText = _tryDecodeBase64Zlib(trimmed);
    }

    final decoded = jsonDecode(jsonText);
    final rawList = decoded is List
        ? decoded
        : (decoded is Map ? [decoded] : const <dynamic>[]);

    final previews = <ImportedSourcePreview>[];

    for (final item in rawList) {
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);

      // 1. Native Lumina Read BookSource JSON
      if (map.containsKey('baseUrl') && map.containsKey('type')) {
        final src = BookSource.fromJson(map);
        if (src.baseUrl.trim().isEmpty) continue;
        var ruleJson = src.ruleJson;
        if (src.type == BookSourceType.legadoJs && ruleJson.trim().isNotEmpty) {
          try {
            final decoded = jsonDecode(ruleJson);
            if (decoded is Map) {
              ruleJson = jsonEncode(
                LegadoRuleNormalizer.normalize(
                  Map<String, dynamic>.from(decoded),
                ),
              );
            }
          } catch (_) {
            // Keep the original rules; the engine reports invalid JSON clearly.
          }
        }
        final resolvedGroup =
            (overrideParentGroup != null &&
                overrideParentGroup.trim().isNotEmpty)
            ? overrideParentGroup.trim()
            : src.effectiveParentGroup;
        final computedMatchKey = SourceIdentity.computeMatchKeyFor(
          type: src.type,
          baseUrl: src.baseUrl,
          searchUrlTemplate: src.searchUrlTemplate,
          ruleJson: ruleJson,
          listPath: src.listPath,
          titleKey: src.titleKey,
          authorKey: src.authorKey,
          downloadUrlKey: src.downloadUrlKey,
        );
        final stableId =
            (src.id.trim().isEmpty ||
                SourceIdentity.isLegacyGeneratedId(src.id))
            ? SourceIdentity.computePermanentId(
                type: src.type,
                baseUrl: src.baseUrl,
                searchUrlTemplate: src.searchUrlTemplate,
                ruleJson: ruleJson,
                listPath: src.listPath,
                titleKey: src.titleKey,
                authorKey: src.authorKey,
                downloadUrlKey: src.downloadUrlKey,
              )
            : src.id.trim();
        final mergedLegacy = <String>{
          ...src.legacyIds,
          if (src.id.trim().isNotEmpty && src.id.trim() != stableId)
            src.id.trim(),
        }.toList(growable: false);
        previews.add(
          ImportedSourcePreview(
            source: BookSource(
              id: stableId,
              name: src.name,
              description: src.description,
              type: src.type,
              baseUrl: src.baseUrl,
              searchUrlTemplate: src.searchUrlTemplate,
              parentGroup: resolvedGroup,
              enabled: src.enabled,
              listPath: src.listPath,
              titleKey: src.titleKey,
              authorKey: src.authorKey,
              coverKey: src.coverKey,
              downloadUrlKey: src.downloadUrlKey,
              formatKey: src.formatKey,
              userAgent: src.userAgent,
              cookieHeader: src.cookieHeader,
              authUsername: src.authUsername,
              authPassword: src.authPassword,
              rateLimitDownload: src.rateLimitDownload,
              muteNotifications: src.muteNotifications,
              ruleJson: ruleJson,
              legacyIds: mergedLegacy,
              matchKey: computedMatchKey,
              configVersion: src.configVersion,
            ),
            group: resolvedGroup,
            hasUnsupportedScriptRules: false,
            usesScriptEngine: src.type == BookSourceType.legadoJs,
          ),
        );
        continue;
      }

      // 2. Generic / Legado-style JSON fields (bookSourceName, bookSourceUrl, etc.)
      final name = (map['bookSourceName'] ?? map['name'] ?? '')
          .toString()
          .trim();
      final url = (map['bookSourceUrl'] ?? map['url'] ?? map['baseUrl'] ?? '')
          .toString()
          .trim();
      if (name.isEmpty || url.isEmpty) continue;

      final rawGroup = (map['bookSourceGroup'] ?? map['group'] ?? '')
          .toString()
          .trim();
      final resolvedGroup =
          (overrideParentGroup != null && overrideParentGroup.trim().isNotEmpty)
          ? overrideParentGroup.trim()
          : (rawGroup.isNotEmpty ? rawGroup : BookSource.defaultParentGroup);
      final ua = (map['httpUserAgent'] ?? map['userAgent'] ?? '')
          .toString()
          .trim();
      final enabled = map['enable'] is bool
          ? map['enable'] as bool
          : (map['enabled'] is bool ? map['enabled'] as bool : true);

      final rawSearch =
          (map['ruleSearchUrl'] ??
                  map['searchUrl'] ??
                  map['searchUrlTemplate'] ??
                  '')
              .toString()
              .trim();

      final hasLegacyScripts = _containsLegacyScraperRules(map);
      final normalizedSearch = hasLegacyScripts
          ? rawSearch
          : _normalizeSearchUrl(url, rawSearch);
      final inferredType = hasLegacyScripts
          ? BookSourceType.legadoJs
          : _inferSourceType(url, map);
      final finalSearch = hasLegacyScripts
          ? (rawSearch.isNotEmpty ? rawSearch : url)
          : normalizedSearch;
      final normalizedRuleJson = hasLegacyScripts
          ? jsonEncode(LegadoRuleNormalizer.normalize(map))
          : '';
      final externalId = (map['id'] ?? '').toString().trim();
      final computedMatchKey = SourceIdentity.computeMatchKeyFor(
        type: inferredType,
        baseUrl: url,
        searchUrlTemplate: finalSearch,
        ruleJson: normalizedRuleJson,
      );
      final stableId =
          (externalId.isNotEmpty &&
              !SourceIdentity.isLegacyGeneratedId(externalId))
          ? externalId
          : SourceIdentity.computePermanentId(
              type: inferredType,
              baseUrl: url,
              searchUrlTemplate: finalSearch,
              ruleJson: normalizedRuleJson,
            );
      final legacyIds = <String>[
        if (externalId.isNotEmpty && externalId != stableId) externalId,
      ];

      previews.add(
        ImportedSourcePreview(
          source: BookSource(
            id: stableId,
            name: name,
            description: hasLegacyScripts
                ? '$resolvedGroup · Rhino JS/Jsoup 网页漫画源'
                : '$resolvedGroup · 批量导入',
            type: inferredType,
            baseUrl: url,
            searchUrlTemplate: finalSearch,
            parentGroup: resolvedGroup,
            enabled: enabled,
            userAgent: ua,
            cookieHeader: (map['cookieHeader'] ?? map['httpCookie'] ?? '')
                .toString()
                .trim(),
            ruleJson: normalizedRuleJson,
            legacyIds: legacyIds,
            matchKey: computedMatchKey,
          ),
          group: resolvedGroup,
          hasUnsupportedScriptRules: false,
          usesScriptEngine: hasLegacyScripts,
        ),
      );
    }

    if (previews.isEmpty) {
      throw const FormatException('未在文件中识别到有效的书源条目');
    }

    return previews;
  }

  // Never serialize the local credential fields into a portable package.
  static final _privateKey = RegExp(
    r'cookie|authorization|password|passwd|username|token|secret|api.?key|session|credential|signature',
    caseSensitive: false,
  );

  static bool _requiresReview(String value) {
    if (RegExp(
      r'https?://[^/\s]*@|@js:|<js>|javascript:|\bfunction\s*\(|=>|/api/opds/[^/?]+/',
      caseSensitive: false,
    ).hasMatch(value)) {
      return true;
    }
    if (_privateKey.hasMatch(value) && RegExp(r'[:=]').hasMatch(value)) {
      return true;
    }
    final url = Uri.tryParse(value);
    if (url != null &&
        (url.userInfo.isNotEmpty ||
            url.queryParameters.keys.any(_privateKey.hasMatch))) {
      return true;
    }
    return false;
  }

  static Object? _cleanRule(Object? value) {
    if (value is Map) {
      return {
        for (final entry in value.entries)
          if (!_privateKey.hasMatch(entry.key as String))
            entry.key: _cleanRule(entry.value),
      };
    }
    if (value is List) return value.map(_cleanRule).toList();
    if (value is String && _requiresReview(value)) {
      throw const FormatException('规则含脚本或可能的私密参数，请检查后再分享');
    }
    return value;
  }

  static Map<String, dynamic> shareFields(BookSource s) {
    final fields = <String, dynamic>{
      'id': s.id,
      'name': s.name,
      'description': s.description,
      'type': s.type.id,
      'baseUrl': s.baseUrl,
      'searchUrlTemplate': s.searchUrlTemplate,
      'parentGroup': s.effectiveParentGroup,
      'enabled': s.enabled,
      'listPath': s.listPath,
      'titleKey': s.titleKey,
      'authorKey': s.authorKey,
      'coverKey': s.coverKey,
      'downloadUrlKey': s.downloadUrlKey,
      'formatKey': s.formatKey,
      'userAgent': s.userAgent,
      'rateLimitDownload': s.rateLimitDownload,
      'muteNotifications': s.muteNotifications,
      if (s.legacyIds.isNotEmpty) 'legacyIds': s.legacyIds,
      if (s.matchKey.isNotEmpty) 'matchKey': s.matchKey,
      if (s.configVersion != 1) 'configVersion': s.configVersion,
    };
    if (fields.values.whereType<String>().any(_requiresReview)) {
      throw const FormatException('书源含可能的私密参数，请检查后再分享');
    }
    if (s.type == BookSourceType.legadoJs && s.ruleJson.trim().isNotEmpty) {
      fields['ruleJson'] = jsonEncode(_cleanRule(jsonDecode(s.ruleJson)));
    }
    return fields;
  }

  /// Exports Lumina Read sources as compact Base64 + Zlib text (easy to copy/share).
  static String encodeToCompactPackage(List<BookSource> sources) {
    final jsonStr = jsonEncode(sources.map(shareFields).toList());
    final compressed = zlib.encode(utf8.encode(jsonStr));
    return base64Encode(compressed);
  }

  /// Exports Lumina Read sources as human-readable formatted JSON.
  static String encodeToPrettyJson(List<BookSource> sources) {
    return const JsonEncoder.withIndent('  ')
        .convert(sources.map(shareFields).toList());
  }

  static String _tryDecodeBase64Zlib(String b64) {
    final clean = b64.replaceAll(RegExp(r'\s+'), '');
    final rawBytes = base64Decode(clean);
    try {
      final inflated = zlib.decode(rawBytes);
      return utf8.decode(inflated, allowMalformed: true);
    } catch (_) {
      // Fallback: plain Base64-encoded UTF-8 JSON without zlib
      return utf8.decode(rawBytes, allowMalformed: true);
    }
  }

  static bool _containsLegacyScraperRules(Map<String, dynamic> map) {
    for (final entry in map.entries) {
      final k = entry.key;
      final v = entry.value?.toString() ?? '';
      if (k.startsWith('rule') && v.trim().isNotEmpty) {
        return true;
      }
      if (v.contains('@js:') ||
          v.contains('org.jsoup') ||
          v.contains('java.put') ||
          v.contains('java.get')) {
        return true;
      }
    }
    return false;
  }

  static String _normalizeSearchUrl(String baseUrl, String rawSearch) {
    if (rawSearch.isEmpty || rawSearch.contains('@js:')) return baseUrl;
    final clean = rawSearch
        .split('@')
        .first
        .replaceAll('searchKey', '{query}')
        .replaceAll('{{key}}', '{query}')
        .trim();
    if (clean.isEmpty) return baseUrl;
    final baseUri = Uri.tryParse(baseUrl);
    if (baseUri != null && !clean.startsWith('http')) {
      try {
        return baseUri
            .resolve(clean)
            .toString()
            .replaceAll(RegExp('%7Bquery%7D', caseSensitive: false), '{query}');
      } catch (_) {
        // Search templates may start with JSON bodies or `{{key}}` and are
        // not relative URIs; keep the original template instead of aborting
        // the whole batch import.
        return clean;
      }
    }
    return clean;
  }

  static BookSourceType _inferSourceType(String url, Map<String, dynamic> map) {
    if (map.keys.any((k) => k.startsWith('rule'))) {
      return BookSourceType.legadoJs;
    }
    final lower = url.toLowerCase();
    if (lower.contains('gutendex')) return BookSourceType.gutendex;
    if (lower.contains('opds') ||
        lower.endsWith('.atom') ||
        lower.endsWith('.xml')) {
      return BookSourceType.opds;
    }
    if (map.containsKey('listPath') || map.containsKey('downloadUrlKey')) {
      return BookSourceType.customJson;
    }
    return BookSourceType.opds;
  }
}
