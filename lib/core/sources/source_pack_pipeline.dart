import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'legado_rule_normalizer.dart';

/// Tool version stamped into every M5 source-pack report.
const String sourcePackToolVersion = '1.7.0+15';

/// Export visibility mode (M5 strictly separates public share vs private backup).
enum SourcePackExportMode {
  share('share'),
  private('private');

  const SourcePackExportMode(this.id);
  final String id;

  static SourcePackExportMode? tryParse(String raw) {
    final lower = raw.trim().toLowerCase();
    for (final m in values) {
      if (m.id == lower) return m;
    }
    return null;
  }
}

/// Detected container encoding of the raw input payload.
enum SourcePackInputFormat {
  jsonArray('json_array'),
  jsonObject('json_object'),
  base64Zlib('base64_zlib'),
  base64Json('base64_json');

  const SourcePackInputFormat(this.id);
  final String id;
}

class SourcePackSemanticDiff {
  const SourcePackSemanticDiff({
    required this.field,
    required this.before,
    required this.after,
  });

  final String field;
  final String before;
  final String after;

  Map<String, dynamic> toJson() => {
    'field': field,
    'before': before,
    'after': after,
  };
}

class SourcePackReplayOutcome {
  const SourcePackReplayOutcome({
    required this.executed,
    required this.passed,
    this.httpStatus,
    this.summary = '',
  });

  final bool executed;
  final bool passed;
  final int? httpStatus;
  final String summary;

  Map<String, dynamic> toJson() => {
    'executed': executed,
    'passed': passed,
    if (httpStatus != null) 'httpStatus': httpStatus,
    'summary': summary,
  };
}

class SourcePackItemReport {
  const SourcePackItemReport({
    required this.index,
    required this.id,
    required this.matchKey,
    required this.name,
    required this.type,
    required this.status,
    required this.reasons,
    required this.semanticDiffs,
    required this.preservedUnknownFields,
    required this.hasScripts,
    this.replay,
  });

  final int index;
  final String id;
  final String matchKey;
  final String name;
  final String type;
  final String
  status; // exported | duplicate | conflict | invalid | share_excluded
  final List<String> reasons;
  final List<SourcePackSemanticDiff> semanticDiffs;
  final List<String> preservedUnknownFields;
  final bool hasScripts;
  final SourcePackReplayOutcome? replay;

  Map<String, dynamic> toJson() => {
    'index': index,
    'id': id,
    'matchKey': matchKey,
    'name': name,
    'type': type,
    'status': status,
    'reasons': reasons,
    'semanticDiffs': semanticDiffs.map((d) => d.toJson()).toList(),
    'preservedUnknownFields': preservedUnknownFields,
    'hasScripts': hasScripts,
    if (replay != null) 'replay': replay!.toJson(),
  };
}

class SourcePackPipelineResult {
  const SourcePackPipelineResult({
    required this.inputLabel,
    required this.license,
    required this.toolVersion,
    required this.inputSha256,
    required this.detectedFormat,
    required this.mode,
    required this.dryRun,
    required this.exportedSources,
    required this.items,
    required this.totalInput,
    required this.validCount,
    required this.exportedCount,
    required this.duplicateCount,
    required this.conflictCount,
    required this.invalidCount,
    required this.shareExcludedCount,
    required this.replayPassedCount,
    required this.replayFailedCount,
    required this.replaySkippedCount,
  });

  final String inputLabel;
  final String license;
  final String toolVersion;
  final String inputSha256;
  final SourcePackInputFormat detectedFormat;
  final SourcePackExportMode mode;
  final bool dryRun;
  final List<Map<String, dynamic>> exportedSources;
  final List<SourcePackItemReport> items;
  final int totalInput;
  final int validCount;
  final int exportedCount;
  final int duplicateCount;
  final int conflictCount;
  final int invalidCount;
  final int shareExcludedCount;
  final int replayPassedCount;
  final int replayFailedCount;
  final int replaySkippedCount;

  Map<String, dynamic> toReportJson() => {
    'toolVersion': toolVersion,
    'inputLabel': inputLabel,
    'license': license,
    'inputSha256': inputSha256,
    'detectedFormat': detectedFormat.id,
    'mode': mode.id,
    'dryRun': dryRun,
    'stats': {
      'totalInput': totalInput,
      'validCount': validCount,
      'exportedCount': exportedCount,
      'duplicateCount': duplicateCount,
      'conflictCount': conflictCount,
      'invalidCount': invalidCount,
      'shareExcludedCount': shareExcludedCount,
      'replayPassedCount': replayPassedCount,
      'replayFailedCount': replayFailedCount,
      'replaySkippedCount': replaySkippedCount,
    },
    'items': items.map((e) => e.toJson()).toList(),
  };
}

/// Optional fixed-response replay hook (e.g. local loopback mock server).
typedef SourceReplayProbe = Future<SourcePackReplayOutcome> Function(
  Map<String, dynamic> sourceJson,
);

/// Pure-Dart M5 rule adaptation pipeline:
/// `detectFormat -> normalize -> dedupeAndConflict -> validate -> replay -> export`.
///
/// Guarantees:
/// - Never executes untrusted scripts while parsing or normalizing;
/// - Preserves unknown fields and script bodies verbatim;
/// - Produces the exact same deterministic `src_<16hex>` permanent ID and
///   `matchKey` as [SourceIdentity] regardless of input order or batch splits;
/// - Double normalization is strictly idempotent;
/// - Separates `share` (public sanitized) from `private` (full backup) outputs.
class SourcePackPipeline {
  const SourcePackPipeline._();

  static final RegExp _volatileQueryKey = RegExp(
    r'^(token|access_token|refresh_token|auth|authorization|key|api[_-]?key|secret|cookie|session|sid|sig|signature|timestamp|ts|nonce|page|p|q|query|keyword|searchKey|_)$',
    caseSensitive: false,
  );

  static final RegExp _volatileRuleKey = RegExp(
    r'^(bookSourceName|bookSourceGroup|bookSourceComment|customOrder|weight|lastUpdateTime|respondTime|enabled|enable|enabledExplore|cookieHeader|httpCookie|authUsername|authPassword|loginUrl|loginUi|loginCheckJs|header)$',
    caseSensitive: false,
  );

  static final RegExp _privateKey = RegExp(
    r'cookie|authorization|password|passwd|username|token|secret|api.?key|session|credential|signature',
    caseSensitive: false,
  );

  static const Set<String> _knownFolilumeFields = {
    'id',
    'name',
    'description',
    'type',
    'baseUrl',
    'searchUrlTemplate',
    'parentGroup',
    'enabled',
    'listPath',
    'titleKey',
    'authorKey',
    'coverKey',
    'downloadUrlKey',
    'formatKey',
    'userAgent',
    'cookieHeader',
    'authUsername',
    'authPassword',
    'rateLimitDownload',
    'muteNotifications',
    'ruleJson',
    'legacyIds',
    'matchKey',
    'configVersion',
  };

  static const Set<String> _knownLegadoFields = {
    'id',
    'bookSourceName',
    'name',
    'bookSourceUrl',
    'url',
    'baseUrl',
    'bookSourceGroup',
    'group',
    'bookSourceType',
    'bookSourceComment',
    'httpUserAgent',
    'userAgent',
    'enable',
    'enabled',
    'enabledExplore',
    'customOrder',
    'weight',
    'lastUpdateTime',
    'respondTime',
    'header',
    'cookieHeader',
    'httpCookie',
    'loginUrl',
    'loginUi',
    'loginCheckJs',
    'searchUrl',
    'ruleSearchUrl',
    'exploreUrl',
    'ruleFindUrl',
    'ruleSearch',
    'ruleExplore',
    'ruleBookInfo',
    'ruleToc',
    'ruleContent',
    'ruleSearchList',
    'ruleSearchName',
    'ruleSearchAuthor',
    'ruleSearchCoverUrl',
    'ruleSearchNoteUrl',
    'ruleSearchKind',
    'ruleSearchLastChapter',
    'ruleSearchIntroduce',
    'ruleBookName',
    'ruleBookAuthor',
    'ruleCoverUrl',
    'ruleIntroduce',
    'ruleBookKind',
    'ruleBookLastChapter',
    'ruleChapterUrl',
    'ruleChapterList',
    'ruleChapterName',
    'ruleContentUrl',
    'ruleChapterUrlNext',
    'ruleBookContent',
    'ruleContentUrlNext',
    'ruleFindList',
    'ruleFindName',
    'ruleFindAuthor',
    'ruleFindCoverUrl',
    'ruleFindNoteUrl',
    'ruleFindKind',
    'ruleFindLastChapter',
    'ruleFindIntroduce',
  };

  /// Runs the complete M5 pipeline in memory without writing to disk.
  static Future<SourcePackPipelineResult> run({
    required String rawInput,
    String inputLabel = 'inline',
    String license = 'UNSPECIFIED',
    SourcePackExportMode mode = SourcePackExportMode.share,
    bool dryRun = true,
    SourceReplayProbe? replayProbe,
  }) async {
    final inputBytes = utf8.encode(rawInput);
    final inputSha256 = sha256.convert(inputBytes).toString();

    // Stage 1: Format detection & safe decoding (no script execution!)
    final decoded = detectAndDecode(rawInput);
    final rawEntries = decoded.entries;

    // Stage 2..5: Normalize -> Dedupe & Conflict -> Validate -> Optional Replay -> Export
    final seenByMatchKey = <String, int>{};
    final seenByName = <String, String>{};
    final seenByCanonUrl = <String, String>{};

    final exported = <Map<String, dynamic>>[];
    final reports = <SourcePackItemReport>[];

    var validCount = 0;
    var duplicateCount = 0;
    var conflictCount = 0;
    var invalidCount = 0;
    var shareExcludedCount = 0;
    var replayPassedCount = 0;
    var replayFailedCount = 0;
    var replaySkippedCount = 0;

    for (var i = 0; i < rawEntries.length; i++) {
      final rawEntry = rawEntries[i];
      if (rawEntry is! Map) {
        invalidCount++;
        reports.add(
          SourcePackItemReport(
            index: i,
            id: '',
            matchKey: '',
            name: '',
            type: 'unknown',
            status: 'invalid',
            reasons: const ['条目不是有效 JSON 对象'],
            semanticDiffs: const [],
            preservedUnknownFields: const [],
            hasScripts: false,
          ),
        );
        continue;
      }

      final map = Map<String, dynamic>.from(rawEntry);
      final norm = _normalizeSingleEntry(map);
      if (norm.error != null || norm.normalized == null) {
        invalidCount++;
        reports.add(
          SourcePackItemReport(
            index: i,
            id: norm.id,
            matchKey: norm.matchKey,
            name: norm.name,
            type: norm.type,
            status: 'invalid',
            reasons: [norm.error ?? '缺少书源名称或有效地址'],
            semanticDiffs: norm.semanticDiffs,
            preservedUnknownFields: norm.unknownFields,
            hasScripts: norm.hasScripts,
          ),
        );
        continue;
      }

      final sourceMap = norm.normalized!;
      final id = sourceMap['id'] as String;
      final matchKey = sourceMap['matchKey'] as String;
      final name = sourceMap['name'] as String;
      final type = sourceMap['type'] as String;
      final baseUrl = sourceMap['baseUrl'] as String;

      // Stage 4: Structural validation
      final validationErrors = _validateStructure(sourceMap);
      if (validationErrors.isNotEmpty) {
        invalidCount++;
        reports.add(
          SourcePackItemReport(
            index: i,
            id: id,
            matchKey: matchKey,
            name: name,
            type: type,
            status: 'invalid',
            reasons: validationErrors,
            semanticDiffs: norm.semanticDiffs,
            preservedUnknownFields: norm.unknownFields,
            hasScripts: norm.hasScripts,
          ),
        );
        continue;
      }

      // Stage 3: Dedupe & conflict detection (order-independent canonical matchKey)
      if (seenByMatchKey.containsKey(matchKey)) {
        duplicateCount++;
        reports.add(
          SourcePackItemReport(
            index: i,
            id: id,
            matchKey: matchKey,
            name: name,
            type: type,
            status: 'duplicate',
            reasons: ['与第 #${seenByMatchKey[matchKey]} 项具有相同规范化特征，已去重'],
            semanticDiffs: norm.semanticDiffs,
            preservedUnknownFields: norm.unknownFields,
            hasScripts: norm.hasScripts,
          ),
        );
        continue;
      }

      final conflictReasons = <String>[];
      final lowerName = name.toLowerCase();
      final canonUrl = normalizeCanonicalUrl(baseUrl);
      if (seenByName.containsKey(lowerName) &&
          seenByName[lowerName] != matchKey) {
        conflictReasons.add('与包内已有同名书源但规则/地址不同（不自动合并）');
      }
      if (canonUrl.isNotEmpty &&
          seenByCanonUrl.containsKey(canonUrl) &&
          seenByCanonUrl[canonUrl] != matchKey) {
        conflictReasons.add('与包内已有同地址书源但规则不同（不自动合并）');
      }

      seenByMatchKey[matchKey] = i;
      seenByName.putIfAbsent(lowerName, () => matchKey);
      if (canonUrl.isNotEmpty) {
        seenByCanonUrl.putIfAbsent(canonUrl, () => matchKey);
      }
      validCount++;
      if (conflictReasons.isNotEmpty) {
        conflictCount++;
      }

      // Stage 5: Optional fixed-response replay
      SourcePackReplayOutcome? replayOutcome;
      if (replayProbe != null) {
        replayOutcome = await replayProbe(sourceMap);
        if (!replayOutcome.executed) {
          replaySkippedCount++;
        } else if (replayOutcome.passed) {
          replayPassedCount++;
        } else {
          replayFailedCount++;
        }
      } else {
        replaySkippedCount++;
      }

      // Stage 6: Export filtering (share vs private)
      final safeDiffs = mode == SourcePackExportMode.share
          ? _sanitizeDiffsForShare(norm.semanticDiffs)
          : norm.semanticDiffs;
      final safeName = mode == SourcePackExportMode.share
          ? redactSensitiveText(name)
          : name;
      List<String> sanitizeReasons(List<String> list) =>
          mode == SourcePackExportMode.share
          ? list.map(redactSensitiveText).toList(growable: false)
          : list;

      if (mode == SourcePackExportMode.share) {
        final shareRes = _prepareForShare(sourceMap);
        if (shareRes.excludedReason != null) {
          shareExcludedCount++;
          reports.add(
            SourcePackItemReport(
              index: i,
              id: id,
              matchKey: matchKey,
              name: safeName,
              type: type,
              status: 'share_excluded',
              reasons: sanitizeReasons([
                shareRes.excludedReason!,
                ...conflictReasons,
              ]),
              semanticDiffs: safeDiffs,
              preservedUnknownFields: norm.unknownFields,
              hasScripts: norm.hasScripts,
              replay: replayOutcome,
            ),
          );
          continue;
        }
        exported.add(shareRes.sanitized!);
      } else {
        exported.add(sourceMap);
      }

      reports.add(
        SourcePackItemReport(
          index: i,
          id: id,
          matchKey: matchKey,
          name: safeName,
          type: type,
          status: conflictReasons.isNotEmpty ? 'conflict' : 'exported',
          reasons: sanitizeReasons(
            conflictReasons.isEmpty
                ? const ['已通过规范化与结构校验']
                : conflictReasons,
          ),
          semanticDiffs: safeDiffs,
          preservedUnknownFields: norm.unknownFields,
          hasScripts: norm.hasScripts,
          replay: replayOutcome,
        ),
      );
    }

    return SourcePackPipelineResult(
      inputLabel: inputLabel,
      license: license,
      toolVersion: sourcePackToolVersion,
      inputSha256: inputSha256,
      detectedFormat: decoded.format,
      mode: mode,
      dryRun: dryRun,
      exportedSources: exported,
      items: reports,
      totalInput: rawEntries.length,
      validCount: validCount,
      exportedCount: exported.length,
      duplicateCount: duplicateCount,
      conflictCount: conflictCount,
      invalidCount: invalidCount,
      shareExcludedCount: shareExcludedCount,
      replayPassedCount: replayPassedCount,
      replayFailedCount: replayFailedCount,
      replaySkippedCount: replaySkippedCount,
    );
  }

  /// Detects JSON array/object vs Base64+Zlib vs plain Base64 JSON and decodes safely.
  static ({SourcePackInputFormat format, List<dynamic> entries})
  detectAndDecode(String rawInput) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('输入内容为空');
    }
    String jsonText;
    SourcePackInputFormat format;
    if (trimmed.startsWith('[')) {
      format = SourcePackInputFormat.jsonArray;
      jsonText = trimmed;
    } else if (trimmed.startsWith('{')) {
      format = SourcePackInputFormat.jsonObject;
      jsonText = trimmed;
    } else {
      final clean = trimmed.replaceAll(RegExp(r'\s+'), '');
      final rawBytes = base64Decode(clean);
      try {
        final inflated = zlib.decode(rawBytes);
        jsonText = utf8.decode(inflated, allowMalformed: true);
        format = SourcePackInputFormat.base64Zlib;
      } catch (_) {
        jsonText = utf8.decode(rawBytes, allowMalformed: true);
        format = SourcePackInputFormat.base64Json;
      }
    }

    final decoded = jsonDecode(jsonText);
    if (decoded is List) {
      return (format: format, entries: decoded);
    }
    if (decoded is Map) {
      return (format: format, entries: [decoded]);
    }
    throw const FormatException('无法识别的顶层 JSON 结构（应为数组或对象）');
  }

  /// Exact mirror of [SourceIdentity.normalizeCanonicalUrl].
  static String normalizeCanonicalUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return trimmed.toLowerCase();
    }
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    final includePort =
        uri.hasPort &&
        !((scheme == 'http' && uri.port == 80) ||
            (scheme == 'https' && uri.port == 443));
    final portPart = includePort ? ':${uri.port}' : '';

    var path = uri.path;
    if (path.length > 1 && path.endsWith('/')) {
      path = path.replaceAll(RegExp(r'/+$'), '');
    }

    final keptParams = <String, List<String>>{};
    uri.queryParametersAll.forEach((k, values) {
      if (_volatileQueryKey.hasMatch(k)) return;
      final cleanVals =
          values
              .where((v) => !v.contains('{{') && !v.contains('{query}'))
              .toList()
            ..sort();
      if (cleanVals.isNotEmpty) {
        keptParams[k.toLowerCase()] = cleanVals;
      }
    });

    final sortedKeys = keptParams.keys.toList()..sort();
    final queryPart = sortedKeys.isEmpty
        ? ''
        : '?${sortedKeys.map((k) => keptParams[k]!.map((v) => '${Uri.encodeQueryComponent(k)}=${Uri.encodeQueryComponent(v)}').join('&')).join('&')}';

    return '$scheme://$host$portPart$path$queryPart';
  }

  /// Exact mirror of [SourceIdentity.computeRuleSignature].
  static String computeRuleSignature({
    required String typeId,
    String ruleJson = '',
    String searchUrlTemplate = '',
    String listPath = 'results',
    String titleKey = 'title',
    String authorKey = 'author',
    String downloadUrlKey = 'download_url',
  }) {
    if (typeId == 'legado_js' && ruleJson.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(ruleJson);
        if (decoded is Map) {
          final normalized = LegadoRuleNormalizer.normalize(
            Map<String, dynamic>.from(decoded),
          );
          final cleaned = _canonicalizeRuleNode(normalized);
          return sha256
              .convert(utf8.encode(jsonEncode(cleaned)))
              .toString()
              .substring(0, 16);
        }
      } catch (_) {}
      return sha256
          .convert(utf8.encode(ruleJson.trim()))
          .toString()
          .substring(0, 16);
    }
    final feature =
        '$typeId|${normalizeCanonicalUrl(searchUrlTemplate)}|$listPath|$titleKey|$authorKey|$downloadUrlKey';
    return sha256.convert(utf8.encode(feature)).toString().substring(0, 16);
  }

  static dynamic _canonicalizeRuleNode(dynamic node) {
    if (node is Map) {
      final keys = node.keys.map((e) => e.toString()).toList()..sort();
      final out = <String, dynamic>{};
      for (final k in keys) {
        if (_volatileRuleKey.hasMatch(k)) continue;
        final val = node[k];
        if (val == null) continue;
        if (val is String && val.trim().isEmpty) continue;
        out[k] = _canonicalizeRuleNode(val);
      }
      return out;
    }
    if (node is List) {
      return node.map(_canonicalizeRuleNode).toList();
    }
    return node;
  }

  static String computeMatchKeyFor({
    required String typeId,
    required String baseUrl,
    String searchUrlTemplate = '',
    String ruleJson = '',
    String listPath = 'results',
    String titleKey = 'title',
    String authorKey = 'author',
    String downloadUrlKey = 'download_url',
  }) {
    final canonUrl = normalizeCanonicalUrl(baseUrl);
    final ruleSig = computeRuleSignature(
      typeId: typeId,
      ruleJson: ruleJson,
      searchUrlTemplate: searchUrlTemplate,
      listPath: listPath,
      titleKey: titleKey,
      authorKey: authorKey,
      downloadUrlKey: downloadUrlKey,
    );
    return '$typeId|$canonUrl|$ruleSig';
  }

  static String computePermanentId({
    required String typeId,
    required String baseUrl,
    String searchUrlTemplate = '',
    String ruleJson = '',
    String listPath = 'results',
    String titleKey = 'title',
    String authorKey = 'author',
    String downloadUrlKey = 'download_url',
  }) {
    final key = computeMatchKeyFor(
      typeId: typeId,
      baseUrl: baseUrl,
      searchUrlTemplate: searchUrlTemplate,
      ruleJson: ruleJson,
      listPath: listPath,
      titleKey: titleKey,
      authorKey: authorKey,
      downloadUrlKey: downloadUrlKey,
    );
    return 'src_${sha256.convert(utf8.encode(key)).toString().substring(0, 16)}';
  }

  static ({
    Map<String, dynamic>? normalized,
    String id,
    String matchKey,
    String name,
    String type,
    List<SourcePackSemanticDiff> semanticDiffs,
    List<String> unknownFields,
    bool hasScripts,
    String? error,
  })
  _normalizeSingleEntry(Map<String, dynamic> map) {
    final diffs = <SourcePackSemanticDiff>[];

    // 1. Native Folilume BookSource JSON
    if (map.containsKey('baseUrl') && map.containsKey('type')) {
      final name = (map['name'] ?? '').toString().trim();
      final baseUrl = (map['baseUrl'] ?? '').toString().trim();
      final type = (map['type'] ?? 'opds').toString().trim();
      final unknown =
          map.keys.where((k) => !_knownFolilumeFields.contains(k)).toList()
            ..sort();
      if (name.isEmpty || baseUrl.isEmpty) {
        return (
          normalized: null,
          id: (map['id'] ?? '').toString(),
          matchKey: '',
          name: name,
          type: type,
          semanticDiffs: diffs,
          unknownFields: unknown,
          hasScripts: false,
          error: '缺少 name 或 baseUrl',
        );
      }

      var ruleJson = (map['ruleJson'] ?? '').toString();
      var hasScripts = false;
      final nestedUnknown = <String>[...unknown];
      if (type == 'legado_js' && ruleJson.trim().isNotEmpty) {
        try {
          final decoded = jsonDecode(ruleJson);
          if (decoded is Map) {
            final rawRule = Map<String, dynamic>.from(decoded);
            final normalizedRule = LegadoRuleNormalizer.normalize(rawRule);
            final newRuleJson = jsonEncode(normalizedRule);
            if (newRuleJson != ruleJson) {
              diffs.add(
                const SourcePackSemanticDiff(
                  field: 'ruleJson',
                  before: 'legacy/unnormalized',
                  after: 'normalized',
                ),
              );
            }
            ruleJson = newRuleJson;
            hasScripts = _containsScriptSyntax(ruleJson);
            for (final k in normalizedRule.keys) {
              if (!_knownLegadoFields.contains(k)) {
                nestedUnknown.add('ruleJson.$k');
              }
            }
          }
        } catch (e) {
          return (
            normalized: null,
            id: (map['id'] ?? '').toString(),
            matchKey: '',
            name: name,
            type: type,
            semanticDiffs: diffs,
            unknownFields: nestedUnknown,
            hasScripts: _containsScriptSyntax(ruleJson),
            error: 'ruleJson 不是有效 JSON：$e',
          );
        }
      }

      final searchUrl = (map['searchUrlTemplate'] ?? baseUrl).toString().trim();
      final listPath = (map['listPath'] ?? 'results').toString();
      final titleKey = (map['titleKey'] ?? 'title').toString();
      final authorKey = (map['authorKey'] ?? 'author').toString();
      final coverKey = (map['coverKey'] ?? 'cover').toString();
      final downloadUrlKey = (map['downloadUrlKey'] ?? 'download_url')
          .toString();
      final formatKey = (map['formatKey'] ?? 'format').toString();

      final matchKey = computeMatchKeyFor(
        typeId: type,
        baseUrl: baseUrl,
        searchUrlTemplate: searchUrl,
        ruleJson: ruleJson,
        listPath: listPath,
        titleKey: titleKey,
        authorKey: authorKey,
        downloadUrlKey: downloadUrlKey,
      );
      final rawId = (map['id'] ?? '').toString().trim();
      final stableId = (rawId.isEmpty || rawId.startsWith('imp_'))
          ? computePermanentId(
              typeId: type,
              baseUrl: baseUrl,
              searchUrlTemplate: searchUrl,
              ruleJson: ruleJson,
              listPath: listPath,
              titleKey: titleKey,
              authorKey: authorKey,
              downloadUrlKey: downloadUrlKey,
            )
          : rawId;
      if (rawId != stableId) {
        diffs.add(
          SourcePackSemanticDiff(
            field: 'id',
            before: rawId.isEmpty ? '(empty)' : rawId,
            after: stableId,
          ),
        );
      }

      final out = Map<String, dynamic>.from(map);
      out['id'] = stableId;
      out['name'] = name;
      out['type'] = type;
      out['baseUrl'] = baseUrl;
      out['searchUrlTemplate'] = searchUrl;
      out['parentGroup'] =
          (map['parentGroup'] ?? '默认分组').toString().trim().isEmpty
          ? '默认分组'
          : map['parentGroup'].toString().trim();
      out['enabled'] = map['enabled'] is bool ? map['enabled'] : true;
      out['listPath'] = listPath;
      out['titleKey'] = titleKey;
      out['authorKey'] = authorKey;
      out['coverKey'] = coverKey;
      out['downloadUrlKey'] = downloadUrlKey;
      out['formatKey'] = formatKey;
      out['ruleJson'] = ruleJson;
      out['matchKey'] = matchKey;
      if (rawId.isNotEmpty && rawId != stableId) {
        final legacy = <String>{
          if (map['legacyIds'] is List)
            ...(map['legacyIds'] as List).map((e) => e.toString()),
          rawId,
        }.toList();
        out['legacyIds'] = legacy;
      }

      nestedUnknown.sort();
      return (
        normalized: out,
        id: stableId,
        matchKey: matchKey,
        name: name,
        type: type,
        semanticDiffs: diffs,
        unknownFields: nestedUnknown,
        hasScripts: hasScripts,
        error: null,
      );
    }

    // 2. Generic / Legado-style JSON
    final name = (map['bookSourceName'] ?? map['name'] ?? '').toString().trim();
    final url = (map['bookSourceUrl'] ?? map['url'] ?? map['baseUrl'] ?? '')
        .toString()
        .trim();
    final unknown =
        map.keys.where((k) => !_knownLegadoFields.contains(k)).toList()..sort();
    if (name.isEmpty || url.isEmpty) {
      return (
        normalized: null,
        id: (map['id'] ?? '').toString(),
        matchKey: '',
        name: name,
        type: 'unknown',
        semanticDiffs: diffs,
        unknownFields: unknown,
        hasScripts: false,
        error: '缺少 bookSourceName 或 bookSourceUrl',
      );
    }

    final rawGroup = (map['bookSourceGroup'] ?? map['group'] ?? '')
        .toString()
        .trim();
    final group = rawGroup.isNotEmpty ? rawGroup : '默认分组';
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

    final hasLegacyRules = _containsLegacyScraperRules(map);
    final typeId = hasLegacyRules ? 'legado_js' : _inferType(url, map);
    final finalSearch = hasLegacyRules
        ? (rawSearch.isNotEmpty ? rawSearch : url)
        : _normalizeSearchUrl(url, rawSearch);
    if (finalSearch != rawSearch && rawSearch.isNotEmpty) {
      diffs.add(
        SourcePackSemanticDiff(
          field: 'searchUrlTemplate',
          before: rawSearch,
          after: finalSearch,
        ),
      );
    }

    final normalizedRuleMap = hasLegacyRules
        ? LegadoRuleNormalizer.normalize(map)
        : const <String, dynamic>{};
    final ruleJson = hasLegacyRules ? jsonEncode(normalizedRuleMap) : '';
    if (hasLegacyRules &&
        map['ruleSearch'] is! Map &&
        map['ruleSearchList'] != null) {
      diffs.add(
        const SourcePackSemanticDiff(
          field: 'ruleSearch',
          before: 'flat_legacy_fields',
          after: 'nested_ruleSearch (flat fields preserved)',
        ),
      );
    }

    final matchKey = computeMatchKeyFor(
      typeId: typeId,
      baseUrl: url,
      searchUrlTemplate: finalSearch,
      ruleJson: ruleJson,
    );
    final externalId = (map['id'] ?? '').toString().trim();
    final stableId = (externalId.isNotEmpty && !externalId.startsWith('imp_'))
        ? externalId
        : computePermanentId(
            typeId: typeId,
            baseUrl: url,
            searchUrlTemplate: finalSearch,
            ruleJson: ruleJson,
          );
    if (externalId != stableId) {
      diffs.add(
        SourcePackSemanticDiff(
          field: 'id',
          before: externalId.isEmpty ? '(generated)' : externalId,
          after: stableId,
        ),
      );
    }

    final cookieHeader = (map['cookieHeader'] ?? map['httpCookie'] ?? '')
        .toString()
        .trim();

    final normalized = <String, dynamic>{
      'id': stableId,
      'name': name,
      'description': hasLegacyRules
          ? '$group · Rhino JS/Jsoup 网页漫画源'
          : '$group · 批量导入',
      'type': typeId,
      'baseUrl': url,
      'searchUrlTemplate': finalSearch,
      'parentGroup': group,
      'enabled': enabled,
      'listPath': 'results',
      'titleKey': 'title',
      'authorKey': 'author',
      'coverKey': 'cover',
      'downloadUrlKey': 'download_url',
      'formatKey': 'format',
      'userAgent': ua,
      'cookieHeader': cookieHeader,
      'authUsername': '',
      'authPassword': '',
      'rateLimitDownload': false,
      'muteNotifications': false,
      'ruleJson': ruleJson,
      if (externalId.isNotEmpty && externalId != stableId)
        'legacyIds': [externalId],
      'matchKey': matchKey,
    };

    return (
      normalized: normalized,
      id: stableId,
      matchKey: matchKey,
      name: name,
      type: typeId,
      semanticDiffs: diffs,
      unknownFields: unknown,
      hasScripts: _containsScriptSyntax(ruleJson),
      error: null,
    );
  }

  static List<String> _validateStructure(Map<String, dynamic> source) {
    final errors = <String>[];
    final baseUrl = (source['baseUrl'] ?? '').toString().trim();
    final uri = Uri.tryParse(baseUrl);
    if (uri == null ||
        !uri.hasScheme ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      errors.add('baseUrl 缺少有效的 http/https 协议或主机名');
    }
    final type = (source['type'] ?? '').toString();
    if (!const {
      'gutendex',
      'opds',
      'custom_json',
      'legado_js',
    }.contains(type)) {
      errors.add('不支持的书源类型：$type');
    }
    if (type == 'legado_js') {
      final rj = (source['ruleJson'] ?? '').toString().trim();
      if (rj.isEmpty) {
        errors.add('legado_js 书源缺少 ruleJson');
      } else {
        try {
          final parsed = jsonDecode(rj);
          if (parsed is! Map) {
            errors.add('ruleJson 必须为 JSON 对象');
          }
        } catch (e) {
          errors.add('ruleJson 解析失败：$e');
        }
      }
    }
    return errors;
  }

  /// Redacts credentials, tokens, cookies, and sensitive query parameters from
  /// share-mode report text while preserving search placeholders (`{query}`, `{{key}}`) (H02).
  static String redactSensitiveText(String raw) {
    if (raw.isEmpty) return raw;
    var out = raw;
    out = out.replaceAllMapped(
      RegExp(r'https?://[^\s\)\]\}\"\x27<>]+', caseSensitive: false),
      (m) => _redactUrlPreservingPlaceholders(m.group(0) ?? ''),
    );
    out = out.replaceAllMapped(
      RegExp(
        r'(Authorization|Cookie|Set-Cookie|X-Api-Key|X-Auth-Token)\s*:\s*[^\r\n]+',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}: [已脱敏]',
    );
    out = out.replaceAllMapped(
      RegExp(
        r'''(["']?[A-Za-z0-9_-]*(?:password|passwd|pwd|token|access_token|refresh_token|api[_-]?key|apikey|secret|cookie|session|sid|auth|sig|sign|ticket|credential)[A-Za-z0-9_-]*["']?\s*[:=]\s*)(["'])([^"'\r\n]+)\2''',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}${m.group(2)}[已脱敏]${m.group(2)}',
    );
    out = out.replaceAllMapped(
      RegExp(
        r'\b([A-Za-z0-9_]*(?:password|passwd|pwd|token|access_token|refresh_token|api[_-]?key|apikey|secret|cookie|session|sid|auth|sig|sign|ticket|credential)[A-Za-z0-9_]*)\s*[:=]\s*[^&\s,;\"\x27\)\]]+',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}=[已脱敏]',
    );
    return out;
  }

  static String _redactUrlPreservingPlaceholders(String rawUrl) {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return rawUrl;
    }
    final kept = <String, List<String>>{};
    var changed = uri.userInfo.isNotEmpty;
    uri.queryParametersAll.forEach((k, vals) {
      if (_privateKey.hasMatch(k)) {
        changed = true;
      } else {
        kept[k] = vals;
      }
    });
    if (!changed) return rawUrl;
    final queryPart = kept.isEmpty
        ? ''
        : '?${kept.entries.expand((e) => e.value.map((v) => '${e.key}=$v')).join('&')}';
    final portPart = uri.hasPort ? ':${uri.port}' : '';
    return '${uri.scheme}://${uri.host}$portPart${uri.path}$queryPart';
  }

  static List<SourcePackSemanticDiff> _sanitizeDiffsForShare(
    List<SourcePackSemanticDiff> diffs,
  ) {
    return diffs
        .map(
          (d) => SourcePackSemanticDiff(
            field: d.field,
            before: redactSensitiveText(d.before),
            after: redactSensitiveText(d.after),
          ),
        )
        .toList(growable: false);
  }

  static bool _requiresShareReview(String value) {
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

  static Object? _cleanRuleForShare(Object? value) {
    if (value is Map) {
      return {
        for (final entry in value.entries)
          if (!_privateKey.hasMatch(entry.key.toString()))
            entry.key: _cleanRuleForShare(entry.value),
      };
    }
    if (value is List) return value.map(_cleanRuleForShare).toList();
    if (value is String && _requiresShareReview(value)) {
      throw const FormatException('规则含脚本或疑似私密参数，分享模式已跳过');
    }
    return value;
  }

  static ({Map<String, dynamic>? sanitized, String? excludedReason})
  _prepareForShare(Map<String, dynamic> source) {
    final out = <String, dynamic>{
      'id': source['id'],
      'name': source['name'],
      'description': source['description'],
      'type': source['type'],
      'baseUrl': source['baseUrl'],
      'searchUrlTemplate': source['searchUrlTemplate'],
      'parentGroup': source['parentGroup'],
      'enabled': source['enabled'],
      'listPath': source['listPath'],
      'titleKey': source['titleKey'],
      'authorKey': source['authorKey'],
      'coverKey': source['coverKey'],
      'downloadUrlKey': source['downloadUrlKey'],
      'formatKey': source['formatKey'],
      'userAgent': source['userAgent'] ?? '',
      'rateLimitDownload': source['rateLimitDownload'] ?? false,
      'muteNotifications': source['muteNotifications'] ?? false,
      if (source['legacyIds'] is List &&
          (source['legacyIds'] as List).isNotEmpty)
        'legacyIds': source['legacyIds'],
      if ((source['matchKey'] ?? '').toString().isNotEmpty)
        'matchKey': source['matchKey'],
    };
    if (out.values.whereType<String>().any(_requiresShareReview)) {
      return (sanitized: null, excludedReason: '书源地址或文本含疑似私密参数或脚本，分享模式已剔除');
    }
    if (source['type'] == 'legado_js') {
      final rj = (source['ruleJson'] ?? '').toString().trim();
      if (rj.isNotEmpty) {
        try {
          out['ruleJson'] = jsonEncode(_cleanRuleForShare(jsonDecode(rj)));
        } on FormatException catch (e) {
          return (sanitized: null, excludedReason: e.message);
        }
      }
    }
    return (sanitized: out, excludedReason: null);
  }

  static bool _containsLegacyScraperRules(Map<String, dynamic> map) {
    for (final entry in map.entries) {
      final k = entry.key;
      final v = entry.value?.toString() ?? '';
      if (k.startsWith('rule') && v.trim().isNotEmpty) return true;
      if (_containsScriptSyntax(v)) return true;
    }
    return false;
  }

  static bool _containsScriptSyntax(String text) =>
      text.contains('@js:') ||
      text.contains('<js>') ||
      text.contains('org.jsoup') ||
      text.contains('java.put') ||
      text.contains('java.get');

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
        return clean;
      }
    }
    return clean;
  }

  static String _inferType(String url, Map<String, dynamic> map) {
    if (map.keys.any((k) => k.startsWith('rule'))) return 'legado_js';
    final lower = url.toLowerCase();
    if (lower.contains('gutendex')) return 'gutendex';
    if (lower.contains('opds') ||
        lower.endsWith('.atom') ||
        lower.endsWith('.xml')) {
      return 'opds';
    }
    if (map.containsKey('listPath') || map.containsKey('downloadUrlKey')) {
      return 'custom_json';
    }
    return 'opds';
  }
}
