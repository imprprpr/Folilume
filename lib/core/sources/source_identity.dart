import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models/book.dart';
import '../models/book_source.dart';
import '../storage/library_store.dart';
import '../storage/safe_index.dart';
import 'legado_rule_normalizer.dart';
import 'source_cookie_store.dart';

/// Deterministic permanent source identity, canonical URL/rule fingerprinting,
/// and domain-decoupled work key helpers (M1).
class SourceIdentity {
  SourceIdentity._();

  static final RegExp _volatileQueryKey = RegExp(
    r'^(token|access_token|refresh_token|auth|authorization|key|api[_-]?key|secret|cookie|session|sid|sig|signature|timestamp|ts|nonce|page|p|q|query|keyword|searchKey|_)$',
    caseSensitive: false,
  );

  /// Ephemeral tracking/auth query keys safe to strip from work & chapter URLs
  /// (B03, H04). Never strips business identifiers like `key`, `id`, `p`, `q`,
  /// `query`, `page`, `cid`, `mid`, `tag`, or repeated parameters so distinct
  /// works and distinct chapters never collapse.
  static final RegExp _volatileWorkQueryKey = RegExp(
    r'^(token|access_token|refresh_token|auth|authorization|api[_-]?key|apikey|secret|cookie|session|sid|sig|sign|signature|timestamp|ts|nonce|expires|x-amz-signature|x-amz-credential|x-amz-security-token|x-amz-date|x-amz-expires|x-amz-algorithm|x-amz-signedheaders|utm_source|utm_medium|utm_campaign|utm_term|utm_content|fbclid|gclid|_t)$',
    caseSensitive: false,
  );

  static final RegExp _volatileRuleKey = RegExp(
    r'^(bookSourceName|bookSourceGroup|bookSourceComment|customOrder|weight|lastUpdateTime|respondTime|enabled|enable|enabledExplore|cookieHeader|httpCookie|authUsername|authPassword|loginUrl|loginUi|loginCheckJs|header)$',
    caseSensitive: false,
  );

  /// Normalizes a source URL while preserving meaningful business path and
  /// non-volatile query parameters (e.g. `?lang=zh` or `?site=jp`).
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

  /// Parses raw query string while preserving EXACT parameter and repeated-value
  /// order (e.g. `tag=1&tag=2` != `tag=2&tag=1`), stripping only keys matching
  /// [stripKey].
  static String _filterOrderedQuery(String rawQuery, RegExp stripKey) {
    if (rawQuery.isEmpty) return '';
    final kept = <String>[];
    for (final segment in rawQuery.split('&')) {
      if (segment.isEmpty) continue;
      final eq = segment.indexOf('=');
      final rawKey = eq >= 0 ? segment.substring(0, eq) : segment;
      final rawVal = eq >= 0 ? segment.substring(eq + 1) : '';
      String decodedKey;
      String decodedVal;
      try {
        decodedKey = Uri.decodeQueryComponent(rawKey);
      } catch (_) {
        decodedKey = rawKey;
      }
      try {
        decodedVal = Uri.decodeQueryComponent(rawVal);
      } catch (_) {
        decodedVal = rawVal;
      }
      if (stripKey.hasMatch(decodedKey)) continue;
      kept.add(
        eq >= 0
            ? '${Uri.encodeQueryComponent(decodedKey)}=${Uri.encodeQueryComponent(decodedVal)}'
            : Uri.encodeQueryComponent(decodedKey),
      );
    }
    return kept.isEmpty ? '' : '?${kept.join('&')}';
  }

  /// Extracts a stable, origin-scoped work identifier preserving scheme, host,
  /// non-default port, path, ALL business query parameters (including `key`, `p`,
  /// `q`, `query`, `page`), and exact order of repeated query parameters while
  /// stripping ONLY proven ephemeral auth/tracking tokens (B03).
  static String extractWorkKey(String rawBookUrl) {
    final trimmed = rawBookUrl.trim();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return trimmed;

    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    final includePort =
        uri.hasPort &&
        !((scheme == 'http' && uri.port == 80) ||
            (scheme == 'https' && uri.port == 443));
    final portPart = includePort ? ':${uri.port}' : '';

    var path = uri.path.trim();
    if (path.length > 1 && path.endsWith('/')) {
      path = path.replaceAll(RegExp(r'/+$'), '');
    }

    final queryPart = _filterOrderedQuery(uri.query, _volatileWorkQueryKey);
    return '$scheme://$host$portPart$path$queryPart';
  }

  /// Chapter-dedicated URL canonicalization preserving scheme, host, non-default
  /// port, path, ALL business query parameters (`p`, `page`, `key`, `q`, `query`,
  /// `cid`, `id`, repeated params) in their exact order while stripping ONLY
  /// ephemeral auth/signature/tracking query params (H04).
  /// Supports both absolute and relative chapter URLs.
  static String normalizeChapterUrl(String rawChapterUrl) {
    final trimmed = rawChapterUrl.trim();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return trimmed;

    var path = uri.path.trim();
    if (path.length > 1 && path.endsWith('/')) {
      path = path.replaceAll(RegExp(r'/+$'), '');
    }
    final queryPart = _filterOrderedQuery(uri.query, _volatileWorkQueryKey);

    if (!uri.hasScheme || uri.host.isEmpty) {
      return '$path$queryPart';
    }

    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    final includePort =
        uri.hasPort &&
        !((scheme == 'http' && uri.port == 80) ||
            (scheme == 'https' && uri.port == 443));
    final portPart = includePort ? ':${uri.port}' : '';
    return '$scheme://$host$portPart$path$queryPart';
  }

  /// Rewrites the scheme/host/port of [oldBookUrl] onto [newBaseUrl] while
  /// keeping the path, query, and fragment intact.
  static String rewriteUrlOrigin(String oldBookUrl, String newBaseUrl) {
    final oldUri = Uri.tryParse(oldBookUrl.trim());
    final newBase = Uri.tryParse(newBaseUrl.trim());
    if (oldUri == null ||
        newBase == null ||
        !newBase.hasScheme ||
        newBase.host.isEmpty) {
      return oldBookUrl;
    }
    return Uri(
      scheme: newBase.scheme,
      host: newBase.host,
      port: newBase.hasPort ? newBase.port : null,
      path: oldUri.path,
      query: oldUri.hasQuery ? oldUri.query : null,
      fragment: oldUri.hasFragment ? oldUri.fragment : null,
    ).toString();
  }

  /// Computes a stable SHA-256 fingerprint of structural rule semantics
  /// (order-independent JSON canonicalization excluding volatile metadata/creds).
  static String computeRuleSignature({
    required BookSourceType type,
    String ruleJson = '',
    String searchUrlTemplate = '',
    String listPath = '',
    String titleKey = '',
    String authorKey = '',
    String downloadUrlKey = '',
  }) {
    if (type == BookSourceType.legadoJs && ruleJson.trim().isNotEmpty) {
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
      } catch (_) {
        // Fall back to raw trimmed rule string digest.
      }
      return sha256
          .convert(utf8.encode(ruleJson.trim()))
          .toString()
          .substring(0, 16);
    }
    final feature =
        '${type.id}|${normalizeCanonicalUrl(searchUrlTemplate)}|$listPath|$titleKey|$authorKey|$downloadUrlKey';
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

  /// Computes a mutable matching fingerprint combining type, canonical base URL
  /// (with meaningful path/params), and structural rule signature.
  static String computeMatchKeyFor({
    required BookSourceType type,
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
      type: type,
      ruleJson: ruleJson,
      searchUrlTemplate: searchUrlTemplate,
      listPath: listPath,
      titleKey: titleKey,
      authorKey: authorKey,
      downloadUrlKey: downloadUrlKey,
    );
    return '${type.id}|$canonUrl|$ruleSig';
  }

  static String computeMatchKey(BookSource source) {
    if (source.matchKey.trim().isNotEmpty) return source.matchKey.trim();
    return computeMatchKeyFor(
      type: source.type,
      baseUrl: source.baseUrl,
      searchUrlTemplate: source.searchUrlTemplate,
      ruleJson: source.ruleJson,
      listPath: source.listPath,
      titleKey: source.titleKey,
      authorKey: source.authorKey,
      downloadUrlKey: source.downloadUrlKey,
    );
  }

  /// Mints an order-independent, process-stable permanent source ID (`src_<16hex>`).
  /// Never uses Dart `String.hashCode` or batch position counters.
  static String computePermanentId({
    required BookSourceType type,
    required String baseUrl,
    String searchUrlTemplate = '',
    String ruleJson = '',
    String listPath = 'results',
    String titleKey = 'title',
    String authorKey = 'author',
    String downloadUrlKey = 'download_url',
    String salt = '',
  }) {
    final key = computeMatchKeyFor(
      type: type,
      baseUrl: baseUrl,
      searchUrlTemplate: searchUrlTemplate,
      ruleJson: ruleJson,
      listPath: listPath,
      titleKey: titleKey,
      authorKey: authorKey,
      downloadUrlKey: downloadUrlKey,
    );
    final payload = salt.isEmpty ? key : '$key|salt:$salt';
    final hex = sha256.convert(utf8.encode(payload)).toString();
    return 'src_${hex.substring(0, 16)}';
  }

  /// Allocates a collision-free permanent ID when saving as a distinct copy.
  static String allocateDistinctId(BookSource source, Set<String> usedIds) {
    var nonce = 1;
    while (true) {
      final candidate = computePermanentId(
        type: source.type,
        baseUrl: source.baseUrl,
        searchUrlTemplate: source.searchUrlTemplate,
        ruleJson: source.ruleJson,
        listPath: source.listPath,
        titleKey: source.titleKey,
        authorKey: source.authorKey,
        downloadUrlKey: source.downloadUrlKey,
        salt: 'copy_$nonce',
      );
      if (!usedIds.contains(candidate)) {
        usedIds.add(candidate);
        return candidate;
      }
      nonce++;
    }
  }

  static bool isLegacyGeneratedId(String id) => id.startsWith('imp_');

  static int _effectivePort(Uri uri) {
    if (uri.hasPort) return uri.port;
    if (uri.scheme.toLowerCase() == 'https') return 443;
    if (uri.scheme.toLowerCase() == 'http') return 80;
    return uri.port;
  }

  static bool hasSameOriginHost(String urlA, String urlB) {
    final a = Uri.tryParse(urlA.trim());
    final b = Uri.tryParse(urlB.trim());
    if (a == null ||
        b == null ||
        !a.hasScheme ||
        !b.hasScheme ||
        a.host.isEmpty ||
        b.host.isEmpty) {
      return urlA.trim().toLowerCase() == urlB.trim().toLowerCase();
    }
    return a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
        a.host.toLowerCase() == b.host.toLowerCase() &&
        _effectivePort(a) == _effectivePort(b);
  }

  /// Evaluates and sanitizes credential ownership when a [BookSource] transitions
  /// from [previous] to [next] (B01).
  ///
  /// Each credential (`cookieHeader`, `authUsername`, `authPassword`) is checked
  /// independently so changing origin (host/scheme/port) or account subject NEVER
  /// lets a stale password, Cookie, or Basic Auth credential follow the new subject —
  /// even when another credential (e.g. Cookie) was modified simultaneously.
  static ({
    BookSource source,
    bool originChanged,
    bool accountChanged,
    bool credentialChanged,
  })
  sanitizeCredentialTransition({
    required BookSource previous,
    required BookSource next,
    bool clearCredentialsExplicitly = false,
  }) {
    final originChanged = !hasSameOriginHost(previous.baseUrl, next.baseUrl);
    final prevUser = previous.authUsername.trim();
    final nextUser = next.authUsername.trim();
    final prevCookie = previous.cookieHeader.trim();
    final nextCookie = next.cookieHeader.trim();
    final prevPass = previous.authPassword;
    final nextPass = next.authPassword;

    final userSwitched =
        prevUser.isNotEmpty && nextUser.isNotEmpty && prevUser != nextUser;
    final userAddedOverSession =
        prevUser.isEmpty &&
        nextUser.isNotEmpty &&
        (prevCookie.isNotEmpty || prevPass.isNotEmpty);
    final userCleared = prevUser.isNotEmpty && nextUser.isEmpty;
    final accountChanged = userSwitched || userAddedOverSession || userCleared;

    final rawCredentialChanged =
        prevCookie != nextCookie ||
        prevUser != nextUser ||
        prevPass != nextPass;

    var effective = next;
    if (clearCredentialsExplicitly) {
      effective = next.copyWith(
        cookieHeader: '',
        authUsername: '',
        authPassword: '',
      );
    } else if (originChanged) {
      // Every credential independently checked: never carry over unchanged old values.
      effective = next.copyWith(
        cookieHeader: nextCookie == prevCookie ? '' : next.cookieHeader,
        authUsername: nextUser == prevUser ? '' : next.authUsername,
        authPassword: nextPass == prevPass ? '' : next.authPassword,
      );
    } else if (accountChanged) {
      // Same origin, different subject (A->B, cookie-only->B, or logout):
      // independently strip ANY credential that still matches the old subject,
      // regardless of whether another credential was changed simultaneously.
      effective = next.copyWith(
        cookieHeader: nextCookie == prevCookie ? '' : next.cookieHeader,
        authPassword: nextPass == prevPass ? '' : next.authPassword,
      );
    }

    final finalCredentialChanged =
        rawCredentialChanged ||
        effective.cookieHeader != previous.cookieHeader ||
        effective.authUsername != previous.authUsername ||
        effective.authPassword != previous.authPassword;

    return (
      source: effective,
      originChanged: originChanged,
      accountChanged: accountChanged,
      credentialChanged: finalCredentialChanged,
    );
  }

  /// Returns true ONLY when [local] and [incoming] share the exact same HTTP
  /// origin (`scheme + host + effectivePort`) AND do not switch accounts (B01).
  static bool isSameCredentialScope(BookSource local, BookSource incoming) {
    final targetBase = incoming.baseUrl.trim().isNotEmpty
        ? incoming.baseUrl
        : local.baseUrl;
    if (!hasSameOriginHost(local.baseUrl, targetBase)) return false;
    final localUser = local.authUsername.trim();
    final nextUser = incoming.authUsername.trim();
    if (localUser.isNotEmpty && nextUser.isNotEmpty && localUser != nextUser) {
      return false;
    }
    return true;
  }
}

/// Persistent `legacyId -> permanentId` mapping table (`source_identity.json`).
@immutable
class SourceIdentityMap {
  const SourceIdentityMap({
    this.schemaVersion = currentSchemaVersion,
    this.aliases = const <String, String>{},
  });

  static const int currentSchemaVersion = 1;

  final int schemaVersion;
  final Map<String, String> aliases;

  /// Resolves [sourceId] transitively to its current permanent ID with cycle guard.
  String resolve(String sourceId) {
    var cur = sourceId.trim();
    if (cur.isEmpty) return cur;
    final visited = <String>{cur};
    while (aliases.containsKey(cur)) {
      final next = aliases[cur]!.trim();
      if (next.isEmpty || !visited.add(next)) break;
      cur = next;
    }
    return cur;
  }

  SourceIdentityMap withAlias(String legacyId, String permanentId) {
    final oldTrim = legacyId.trim();
    final newTrim = permanentId.trim();
    if (oldTrim.isEmpty || newTrim.isEmpty || oldTrim == newTrim) return this;
    final next = Map<String, String>.from(aliases);
    next[oldTrim] = newTrim;
    // Flatten existing chains pointing to oldTrim so lookups stay O(1).
    for (final entry in aliases.entries) {
      if (entry.value == oldTrim && entry.key != newTrim) {
        next[entry.key] = newTrim;
      }
    }
    return SourceIdentityMap(schemaVersion: schemaVersion, aliases: next);
  }

  /// Value-equal comparison of the complete alias table (H12).
  /// Never compare only `.length`, which misses equal-length repointing.
  bool sameAliasesAs(SourceIdentityMap other) {
    if (aliases.length != other.aliases.length) return false;
    for (final entry in aliases.entries) {
      if (other.aliases[entry.key] != entry.value) return false;
    }
    return true;
  }

  Map<String, dynamic> toJson() => {'v': schemaVersion, 'aliases': aliases};

  factory SourceIdentityMap.fromJson(Map<String, dynamic> json) {
    final v = (json['v'] as num?)?.toInt() ?? 1;
    if (v > currentSchemaVersion) {
      throw FormatException('不支持的书源身份映射格式版本：$v');
    }
    final rawAliases = json['aliases'];
    final map = <String, String>{};
    if (rawAliases is Map) {
      rawAliases.forEach((k, val) {
        final ks = k.toString().trim();
        final vs = val?.toString().trim() ?? '';
        if (ks.isNotEmpty && vs.isNotEmpty && ks != vs) {
          map[ks] = vs;
        }
      });
    }
    return SourceIdentityMap(schemaVersion: v, aliases: map);
  }
}

/// Atomic `.bak`-backed storage for `source_identity.json`.
class SourceIdentityStore {
  SourceIdentityStore(this.store);

  final LibraryStore store;

  late final _index = SafeIndex<SourceIdentityMap>(
    _file,
    (raw) => [
      SourceIdentityMap.fromJson(jsonDecode(raw) as Map<String, dynamic>),
    ],
  );

  bool get recovered => _index.recovered;

  Future<File> _file() async {
    final vault = await store.vaultDirectory();
    return File(p.join(vault.path, 'source_identity.json'));
  }

  Future<SourceIdentityMap> load() => store.serial(() async {
    final rows = await _index.read();
    return rows.isEmpty ? const SourceIdentityMap() : rows.first;
  });

  Future<void> save(SourceIdentityMap map) =>
      store.serial(() => _index.write(jsonEncode(map.toJson())));
}

enum SourceImportClassification {
  newSource('新增'),
  identical('相同'),
  update('可更新'),
  conflict('冲突'),
  invalid('无效');

  const SourceImportClassification(this.label);
  final String label;
}

enum SourceImportAction {
  addNew('新增导入'),
  updateExisting('更新覆盖'),
  merge('合并字段'),
  saveAsNew('另存新源'),
  skip('跳过');

  const SourceImportAction(this.label);
  final String label;
}

@immutable
class SourceFieldDiff {
  const SourceFieldDiff({
    required this.field,
    required this.label,
    required this.localValue,
    required this.incomingValue,
  });

  final String field;
  final String label;
  final String localValue;
  final String incomingValue;
}

@immutable
class SourceMatchCandidate {
  const SourceMatchCandidate({required this.existing, required this.reason});

  final BookSource existing;
  final String reason;
}

@immutable
class SourceImportPlanItem {
  const SourceImportPlanItem({
    required this.index,
    required this.incoming,
    required this.classification,
    required this.defaultAction,
    this.matchedExisting,
    this.candidates = const [],
    this.fieldDiffs = const [],
    this.reason = '',
  });

  final int index;
  final BookSource incoming;
  final SourceImportClassification classification;
  final SourceImportAction defaultAction;
  final BookSource? matchedExisting;
  final List<SourceMatchCandidate> candidates;
  final List<SourceFieldDiff> fieldDiffs;
  final String reason;
}

@immutable
class SourceImportPlan {
  const SourceImportPlan({required this.items});

  final List<SourceImportPlanItem> items;

  int countOf(SourceImportClassification c) =>
      items.where((i) => i.classification == c).length;

  int get newCount => countOf(SourceImportClassification.newSource);
  int get identicalCount => countOf(SourceImportClassification.identical);
  int get updateCount => countOf(SourceImportClassification.update);
  int get conflictCount => countOf(SourceImportClassification.conflict);
  int get invalidCount => countOf(SourceImportClassification.invalid);
}

/// Field-keep direction when updating or merging an incoming source into an
/// existing local source (M01). Credential isolation (B01) is enforced
/// identically under both policies.
class SourceMergeFieldPolicy {
  const SourceMergeFieldPolicy._(this.label, this.prefersLocal, this.fields);

  static const preferIncoming = SourceMergeFieldPolicy._('优先新包规则', false, {});
  static const preferLocal = SourceMergeFieldPolicy._('优先保留本地规则', true, {});

  factory SourceMergeFieldPolicy.custom(
    SourceMergeFieldPolicy fallback,
    Map<String, bool> fields,
  ) => SourceMergeFieldPolicy._(
    '逐字段合并',
    fallback.prefersLocal,
    Map.unmodifiable(fields),
  );

  final String label;
  final bool prefersLocal;
  final Map<String, bool> fields;
}

@immutable
class SourceImportApplyResult {
  const SourceImportApplyResult({
    required this.sources,
    required this.aliasMap,
    required this.addedCount,
    required this.updatedCount,
    required this.savedAsNewCount,
    required this.skippedCount,
    required this.invalidCount,
    required this.sessionInvalidatedSourceIds,
  });

  final List<BookSource> sources;
  final SourceIdentityMap aliasMap;
  final int addedCount;
  final int updatedCount;
  final int savedAsNewCount;
  final int skippedCount;
  final int invalidCount;
  final Set<String> sessionInvalidatedSourceIds;
}

/// Classifies incoming sources against existing permanent identities and applies
/// explicit user decisions without ever auto-merging ambiguous conflicts or
/// clobbering existing credentials with empty incoming fields.
class SourceImportPlanner {
  SourceImportPlanner._();

  static SourceImportPlan plan({
    required List<BookSource> existing,
    required List<BookSource> incoming,
    SourceIdentityMap aliasMap = const SourceIdentityMap(),
  }) {
    final byId = <String, BookSource>{for (final s in existing) s.id: s};
    final byLegacy = <String, List<BookSource>>{};
    final byMatchKey = <String, List<BookSource>>{};
    final byName = <String, List<BookSource>>{};
    final byCanonUrl = <String, List<BookSource>>{};

    for (final s in existing) {
      for (final leg in s.legacyIds) {
        byLegacy.putIfAbsent(leg, () => []).add(s);
      }
      final mk = SourceIdentity.computeMatchKey(s);
      byMatchKey.putIfAbsent(mk, () => []).add(s);
      byName.putIfAbsent(s.name.trim().toLowerCase(), () => []).add(s);
      final cu = SourceIdentity.normalizeCanonicalUrl(s.baseUrl);
      if (cu.isNotEmpty) {
        byCanonUrl.putIfAbsent(cu, () => []).add(s);
      }
    }

    // Track incoming duplicates within the same batch using canonical matchKey.
    final seenInBatch = <String, BookSource>{};
    final items = <SourceImportPlanItem>[];

    for (var i = 0; i < incoming.length; i++) {
      final raw = incoming[i];
      if (raw.baseUrl.trim().isEmpty || raw.name.trim().isEmpty) {
        items.add(
          SourceImportPlanItem(
            index: i,
            incoming: raw,
            classification: SourceImportClassification.invalid,
            defaultAction: SourceImportAction.skip,
            reason: '缺少书源名称或有效地址',
          ),
        );
        continue;
      }

      final incomingMatchKey = SourceIdentity.computeMatchKey(raw);
      final normalizedIncoming = raw.copyWith(matchKey: incomingMatchKey);

      // 1. Exact permanent ID or alias table lookup.
      BookSource? trustedMatch;
      final resolvedId = aliasMap.resolve(normalizedIncoming.id);
      if (resolvedId.isNotEmpty && byId.containsKey(resolvedId)) {
        trustedMatch = byId[resolvedId];
      } else if (byLegacy.containsKey(normalizedIncoming.id) &&
          byLegacy[normalizedIncoming.id]!.length == 1) {
        trustedMatch = byLegacy[normalizedIncoming.id]!.single;
      }

      if (trustedMatch != null) {
        final diffs = diffSources(trustedMatch, normalizedIncoming);
        final isSame = diffs.isEmpty;
        final sameCredScope = SourceIdentity.isSameCredentialScope(
          trustedMatch,
          normalizedIncoming,
        );
        if (!sameCredScope) {
          // B01: Same ID with different host/scheme/port/account MUST NEVER
          // silently auto-update or inherit old credentials!
          items.add(
            SourceImportPlanItem(
              index: i,
              incoming: normalizedIncoming,
              classification: SourceImportClassification.conflict,
              defaultAction: SourceImportAction.saveAsNew,
              matchedExisting: trustedMatch,
              candidates: [
                SourceMatchCandidate(
                  existing: trustedMatch,
                  reason: '同 ID 但目标域名/协议/端口或账号已变更，禁止沿用旧凭据',
                ),
              ],
              fieldDiffs: diffs,
              reason: '同 ID 跨源或跨账号变更，已阻断自动更新（确认更新将清空旧凭据并清理会话）',
            ),
          );
          continue;
        }
        items.add(
          SourceImportPlanItem(
            index: i,
            incoming: normalizedIncoming,
            classification: isSame
                ? SourceImportClassification.identical
                : SourceImportClassification.update,
            defaultAction: isSame
                ? SourceImportAction.skip
                : SourceImportAction.updateExisting,
            matchedExisting: trustedMatch,
            candidates: [
              SourceMatchCandidate(
                existing: trustedMatch,
                reason: '永久 ID/历史别名匹配',
              ),
            ],
            fieldDiffs: diffs,
            reason: isSame ? '与现有书源完全一致' : '匹配现有永久 ID，可安全更新',
          ),
        );
        continue;
      }

      // 2. Canonical matchKey lookup (type + normalized origin/path + rule signature).
      final mkHits = byMatchKey[incomingMatchKey] ?? const <BookSource>[];
      if (mkHits.length == 1) {
        final target = mkHits.single;
        final diffs = diffSources(target, normalizedIncoming);
        final isSame = diffs.isEmpty;
        items.add(
          SourceImportPlanItem(
            index: i,
            incoming: normalizedIncoming,
            classification: isSame
                ? SourceImportClassification.identical
                : SourceImportClassification.update,
            defaultAction: isSame
                ? SourceImportAction.skip
                : SourceImportAction.updateExisting,
            matchedExisting: target,
            candidates: [
              SourceMatchCandidate(existing: target, reason: '规则与站点特征一致'),
            ],
            fieldDiffs: diffs,
            reason: isSame ? '与现有书源完全一致' : '站点与规则特征匹配，可更新现有书源',
          ),
        );
        continue;
      }
      if (mkHits.length > 1) {
        items.add(
          SourceImportPlanItem(
            index: i,
            incoming: normalizedIncoming,
            classification: SourceImportClassification.conflict,
            defaultAction: SourceImportAction.saveAsNew,
            candidates: [
              for (final h in mkHits)
                SourceMatchCandidate(existing: h, reason: '多个现有书源具有相同特征'),
            ],
            reason: '命中 ${mkHits.length} 个候选书源，禁止自动合并，请手动决策',
          ),
        );
        continue;
      }

      // 3. Same-name or same-URL candidate check: NEVER auto-merge!
      final candidateMap = <String, SourceMatchCandidate>{};
      final nameHits =
          byName[normalizedIncoming.name.trim().toLowerCase()] ?? const [];
      for (final hit in nameHits) {
        candidateMap[hit.id] = SourceMatchCandidate(
          existing: hit,
          reason: '同名但来源地址或规则不同',
        );
      }
      final urlHits =
          byCanonUrl[SourceIdentity.normalizeCanonicalUrl(
            normalizedIncoming.baseUrl,
          )] ??
          const [];
      for (final hit in urlHits) {
        candidateMap.putIfAbsent(
          hit.id,
          () => SourceMatchCandidate(existing: hit, reason: '同地址但规则特征不同'),
        );
      }

      if (candidateMap.isNotEmpty) {
        final cands = candidateMap.values.toList();
        items.add(
          SourceImportPlanItem(
            index: i,
            incoming: normalizedIncoming,
            classification: SourceImportClassification.conflict,
            defaultAction: SourceImportAction.saveAsNew,
            matchedExisting: cands.length == 1 ? cands.first.existing : null,
            candidates: cands,
            fieldDiffs: cands.length == 1
                ? diffSources(cands.first.existing, normalizedIncoming)
                : const [],
            reason: cands.length == 1
                ? '${cands.first.reason}，需确认是否更新或另存'
                : '存在 ${cands.length} 个相似候选书源，禁止自动合并',
          ),
        );
        continue;
      }

      // 4. Intra-batch duplicate check.
      if (seenInBatch.containsKey(incomingMatchKey)) {
        items.add(
          SourceImportPlanItem(
            index: i,
            incoming: normalizedIncoming,
            classification: SourceImportClassification.identical,
            defaultAction: SourceImportAction.skip,
            reason: '与当前批次内前序条目重复',
          ),
        );
        continue;
      }
      seenInBatch[incomingMatchKey] = normalizedIncoming;

      items.add(
        SourceImportPlanItem(
          index: i,
          incoming: normalizedIncoming,
          classification: SourceImportClassification.newSource,
          defaultAction: SourceImportAction.addNew,
          reason: '新书源，将分配永久 ID',
        ),
      );
    }

    return SourceImportPlan(items: items);
  }

  /// Computes meaningful field diffs between [local] and [incoming].
  /// Empty incoming credentials or blank optional fields are NOT treated as
  /// destructive removals unless explicitly cleared.
  static List<SourceFieldDiff> diffSources(
    BookSource local,
    BookSource incoming,
  ) {
    final diffs = <SourceFieldDiff>[];
    void cmp(
      String field,
      String label,
      String a,
      String b, {
      bool skipIfBlankB = false,
    }) {
      final at = a.trim();
      final bt = b.trim();
      if (skipIfBlankB && bt.isEmpty) return;
      if (at != bt) {
        diffs.add(
          SourceFieldDiff(
            field: field,
            label: label,
            localValue: at,
            incomingValue: bt,
          ),
        );
      }
    }

    cmp('name', '名称', local.name, incoming.name, skipIfBlankB: true);
    cmp('baseUrl', '地址', local.baseUrl, incoming.baseUrl, skipIfBlankB: true);
    cmp(
      'searchUrlTemplate',
      '搜索模板',
      local.searchUrlTemplate,
      incoming.searchUrlTemplate,
      skipIfBlankB: true,
    );
    cmp(
      'description',
      '说明',
      local.description,
      incoming.description,
      skipIfBlankB: true,
    );
    cmp(
      'userAgent',
      'User-Agent',
      local.userAgent,
      incoming.userAgent,
      skipIfBlankB: true,
    );
    cmp(
      'ruleJson',
      '规则定义',
      local.ruleJson,
      incoming.ruleJson,
      skipIfBlankB: true,
    );
    final localRules = _ruleMap(local.ruleJson);
    final incomingRules = _ruleMap(incoming.ruleJson);
    if (localRules != null && incomingRules != null) {
      for (final (field, label) in const [
        ('ruleSearch', '搜索规则'),
        ('ruleToc', '目录规则'),
        ('ruleBookInfo', '详情规则'),
        ('ruleContent', '正文规则'),
      ]) {
        if (!incomingRules.containsKey(field)) continue;
        cmp(
          'ruleJson.$field',
          label,
          jsonEncode(localRules[field]),
          jsonEncode(incomingRules[field]),
        );
      }
    }
    if (local.type == BookSourceType.customJson ||
        incoming.type == BookSourceType.customJson) {
      cmp(
        'listPath',
        '列表路径',
        local.listPath,
        incoming.listPath,
        skipIfBlankB: true,
      );
      cmp(
        'titleKey',
        '标题字段',
        local.titleKey,
        incoming.titleKey,
        skipIfBlankB: true,
      );
      cmp(
        'downloadUrlKey',
        '下载字段',
        local.downloadUrlKey,
        incoming.downloadUrlKey,
        skipIfBlankB: true,
      );
    }
    return diffs;
  }

  /// Applies user (or default) decisions to produce the updated source list
  /// and alias map without mutating inputs.
  static SourceImportApplyResult applyDecisions({
    required List<BookSource> existing,
    required SourceImportPlan plan,
    Map<int, SourceImportAction> overrides = const {},
    Map<int, String> conflictTargetIds = const {},
    Map<int, SourceMergeFieldPolicy> fieldPolicies = const {},
    String? targetParentGroup,
    SourceIdentityMap aliasMap = const SourceIdentityMap(),
    bool clearCredentialsExplicitly = false,
  }) {
    final list = List<BookSource>.from(existing);
    final usedIds = <String>{for (final s in existing) s.id};
    var nextAliases = aliasMap;
    var added = 0;
    var updated = 0;
    var savedAsNew = 0;
    var skipped = 0;
    var invalid = 0;
    final invalidatedSessions = <String>{};
    final overrideGroup = targetParentGroup?.trim();

    for (final item in plan.items) {
      if (item.classification == SourceImportClassification.invalid) {
        invalid++;
        continue;
      }
      final action = overrides[item.index] ?? item.defaultAction;
      if (action == SourceImportAction.skip) {
        skipped++;
        continue;
      }

      var incoming = item.incoming;
      if (overrideGroup != null && overrideGroup.isNotEmpty) {
        incoming = incoming.copyWith(parentGroup: overrideGroup);
      }

      if (action == SourceImportAction.addNew) {
        var permanentId = incoming.id.trim();
        if (permanentId.isEmpty ||
            SourceIdentity.isLegacyGeneratedId(permanentId) ||
            usedIds.contains(permanentId)) {
          final candidate = SourceIdentity.computePermanentId(
            type: incoming.type,
            baseUrl: incoming.baseUrl,
            searchUrlTemplate: incoming.searchUrlTemplate,
            ruleJson: incoming.ruleJson,
            listPath: incoming.listPath,
            titleKey: incoming.titleKey,
            authorKey: incoming.authorKey,
            downloadUrlKey: incoming.downloadUrlKey,
          );
          permanentId = usedIds.contains(candidate)
              ? SourceIdentity.allocateDistinctId(incoming, usedIds)
              : candidate;
        }
        usedIds.add(permanentId);
        final legacyIds = <String>[
          ...incoming.legacyIds,
          if (incoming.id.trim().isNotEmpty &&
              incoming.id.trim() != permanentId)
            incoming.id.trim(),
        ];
        if (incoming.id.trim().isNotEmpty &&
            incoming.id.trim() != permanentId) {
          nextAliases = nextAliases.withAlias(incoming.id.trim(), permanentId);
        }
        list.insert(
          0,
          incoming.copyWith(
            id: permanentId,
            legacyIds: legacyIds.toSet().toList(growable: false),
            matchKey: SourceIdentity.computeMatchKey(incoming),
          ),
        );
        added++;
        continue;
      }

      if (action == SourceImportAction.saveAsNew) {
        final distinctId = SourceIdentity.allocateDistinctId(incoming, usedIds);
        list.insert(
          0,
          incoming.copyWith(
            id: distinctId,
            legacyIds: const [],
            matchKey: SourceIdentity.computeMatchKey(incoming),
          ),
        );
        savedAsNew++;
        continue;
      }

      if (action == SourceImportAction.updateExisting ||
          action == SourceImportAction.merge) {
        final targetId =
            conflictTargetIds[item.index] ?? item.matchedExisting?.id;
        final slot = targetId == null
            ? -1
            : list.indexWhere((s) => s.id == targetId);
        if (slot < 0) {
          skipped++;
          continue;
        }
        final local = list[slot];
        final fieldPolicy =
            fieldPolicies[item.index] ??
            (action == SourceImportAction.merge
                ? SourceMergeFieldPolicy.preferLocal
                : SourceMergeFieldPolicy.preferIncoming);
        final merged = _mergeIntoLocal(
          local: local,
          incoming: incoming,
          clearCredentialsExplicitly: clearCredentialsExplicitly,
          fieldPolicy: fieldPolicy,
        );
        if (incoming.id.trim().isNotEmpty && incoming.id.trim() != local.id) {
          nextAliases = nextAliases.withAlias(incoming.id.trim(), local.id);
        }
        if (!SourceIdentity.hasSameOriginHost(local.baseUrl, merged.baseUrl) ||
            local.authUsername != merged.authUsername ||
            local.authPassword != merged.authPassword ||
            local.cookieHeader != merged.cookieHeader ||
            local.userAgent != merged.userAgent) {
          invalidatedSessions.add(local.id);
        }
        list[slot] = merged;
        updated++;
      }
    }

    return SourceImportApplyResult(
      sources: list,
      aliasMap: nextAliases,
      addedCount: added,
      updatedCount: updated,
      savedAsNewCount: savedAsNew,
      skippedCount: skipped,
      invalidCount: invalid,
      sessionInvalidatedSourceIds: invalidatedSessions,
    );
  }

  static Map<String, dynamic>? _ruleMap(String raw) {
    try {
      final value = jsonDecode(raw);
      return value is Map<String, dynamic> ? value : null;
    } on FormatException {
      return null;
    }
  }

  static BookSource _mergeIntoLocal({
    required BookSource local,
    required BookSource incoming,
    required bool clearCredentialsExplicitly,
    SourceMergeFieldPolicy fieldPolicy = SourceMergeFieldPolicy.preferIncoming,
  }) {
    String pickNonEmpty(String next, String fallback) =>
        next.trim().isNotEmpty ? next : fallback;

    String pickField(String field, String incomingVal, String localVal) {
      final explicit = fieldPolicy.fields[field];
      if (explicit != null) return explicit ? localVal : incomingVal;
      return fieldPolicy.prefersLocal
          ? pickNonEmpty(localVal, incomingVal)
          : pickNonEmpty(incomingVal, localVal);
    }

    final updatedBaseUrl = pickField(
      'baseUrl',
      incoming.baseUrl,
      local.baseUrl,
    );
    // B01: Strictly enforce per-credential isolation across origin/scheme/port
    // and account transitions. Each credential is checked independently.
    final sameOrigin = SourceIdentity.hasSameOriginHost(
      local.baseUrl,
      updatedBaseUrl,
    );
    final localUser = local.authUsername.trim();
    final incomingUser = incoming.authUsername.trim();
    final localCookie = local.cookieHeader.trim();
    final incomingCookie = incoming.cookieHeader.trim();
    final userSwitched =
        incomingUser.isNotEmpty &&
        localUser.isNotEmpty &&
        incomingUser != localUser;
    final userAddedOverSession =
        localUser.isEmpty &&
        incomingUser.isNotEmpty &&
        (localCookie.isNotEmpty || local.authPassword.trim().isNotEmpty);
    final accountChanged = userSwitched || userAddedOverSession;

    late final String nextCookie;
    late final String nextUser;
    late final String nextPass;
    if (clearCredentialsExplicitly) {
      nextCookie = '';
      nextUser = '';
      nextPass = '';
    } else if (!sameOrigin) {
      // Never inherit local credentials across host/scheme/port changes.
      nextCookie = incomingCookie == localCookie ? '' : incoming.cookieHeader;
      nextUser = incomingUser == localUser ? '' : incoming.authUsername;
      nextPass = incoming.authPassword == local.authPassword
          ? ''
          : incoming.authPassword;
    } else if (accountChanged) {
      // Never inherit local password or cookie onto a different username.
      nextUser = incoming.authUsername;
      nextCookie = incomingCookie == localCookie ? '' : incoming.cookieHeader;
      nextPass = incoming.authPassword == local.authPassword
          ? ''
          : incoming.authPassword;
    } else {
      nextCookie = pickField(
        'cookieHeader',
        incoming.cookieHeader,
        local.cookieHeader,
      );
      nextUser = pickField(
        'authUsername',
        incoming.authUsername,
        local.authUsername,
      );
      nextPass = pickField(
        'authPassword',
        incoming.authPassword,
        local.authPassword,
      );
    }

    final mergedLegacy = <String>{
      ...local.legacyIds,
      ...incoming.legacyIds,
      if (incoming.id.trim().isNotEmpty && incoming.id.trim() != local.id)
        incoming.id.trim(),
    }.toList(growable: false);

    final updatedSearch = pickField(
      'searchUrlTemplate',
      incoming.searchUrlTemplate,
      local.searchUrlTemplate,
    );
    var updatedRule = pickField('ruleJson', incoming.ruleJson, local.ruleJson);
    if (fieldPolicy.fields.keys.any((key) => key.startsWith('ruleJson.'))) {
      final selectedRules = _ruleMap(updatedRule);
      if (selectedRules != null) {
        final incomingRules = _ruleMap(incoming.ruleJson);
        final localRules = _ruleMap(local.ruleJson);
        for (final entry in fieldPolicy.fields.entries) {
          if (!entry.key.startsWith('ruleJson.')) continue;
          final key = entry.key.substring('ruleJson.'.length);
          if (!const {
            'ruleSearch',
            'ruleToc',
            'ruleContent',
            'ruleBookInfo',
          }.contains(key)) {
            continue;
          }
          final selected = entry.value ? localRules : incomingRules;
          if (selected?.containsKey(key) == true) {
            selectedRules[key] = selected![key];
          } else {
            selectedRules.remove(key);
          }
        }
        updatedRule = jsonEncode(selectedRules);
      }
    }
    final updatedType = fieldPolicy.prefersLocal ? local.type : incoming.type;
    final updatedListPath = pickField(
      'listPath',
      incoming.listPath,
      local.listPath,
    );
    final updatedTitleKey = pickField(
      'titleKey',
      incoming.titleKey,
      local.titleKey,
    );
    final updatedAuthorKey = pickField(
      'authorKey',
      incoming.authorKey,
      local.authorKey,
    );
    final updatedDownloadUrlKey = pickField(
      'downloadUrlKey',
      incoming.downloadUrlKey,
      local.downloadUrlKey,
    );

    return local.copyWith(
      name: pickField('name', incoming.name, local.name),
      description: pickField(
        'description',
        incoming.description,
        local.description,
      ),
      type: updatedType,
      baseUrl: updatedBaseUrl,
      searchUrlTemplate: updatedSearch,
      parentGroup: pickField(
        'parentGroup',
        incoming.parentGroup,
        local.parentGroup,
      ),
      listPath: updatedListPath,
      titleKey: updatedTitleKey,
      authorKey: updatedAuthorKey,
      coverKey: pickField('coverKey', incoming.coverKey, local.coverKey),
      downloadUrlKey: updatedDownloadUrlKey,
      formatKey: pickField('formatKey', incoming.formatKey, local.formatKey),
      userAgent: pickField('userAgent', incoming.userAgent, local.userAgent),
      cookieHeader: nextCookie,
      authUsername: nextUser,
      authPassword: nextPass,
      ruleJson: updatedRule,
      legacyIds: mergedLegacy,
      matchKey: SourceIdentity.computeMatchKeyFor(
        type: updatedType,
        baseUrl: updatedBaseUrl,
        searchUrlTemplate: updatedSearch,
        ruleJson: updatedRule,
        listPath: updatedListPath,
        titleKey: updatedTitleKey,
        authorKey: updatedAuthorKey,
        downloadUrlKey: updatedDownloadUrlKey,
      ),
      configVersion: local.configVersion + 1,
    );
  }
}

/// Fault injection points used exclusively in M1-D atomic rollback tests.
enum MigrationFaultPoint {
  afterAliasWrite,
  afterSourcesWrite,
  afterBooksWrite,
  afterPresetWrite,
}

/// Impact preview calculated before disabling or deleting one or more sources.
@immutable
class SourceImpactReport {
  const SourceImpactReport({
    required this.sourceIds,
    required this.affectedBooks,
    required this.inGlobalSearchPreset,
    this.affectedFollowCount = 0,
    this.offlineChapterCount = 0,
    this.offlineBytes = 0,
  });

  final Set<String> sourceIds;
  final List<BookItem> affectedBooks;
  final bool inGlobalSearchPreset;
  final int affectedFollowCount;
  final int offlineChapterCount;
  final int offlineBytes;

  bool get hasReferences =>
      affectedBooks.isNotEmpty ||
      inGlobalSearchPreset ||
      affectedFollowCount > 0 ||
      offlineChapterCount > 0;
}

@immutable
class SourceRebindReport {
  const SourceRebindReport({
    required this.fromSourceId,
    required this.toSourceId,
    required this.migratedBookCount,
    required this.presetUpdated,
    required this.requiresReauth,
    required this.domainChanged,
    required this.accountChanged,
  });

  final String fromSourceId;
  final String toSourceId;
  final int migratedBookCount;
  final bool presetUpdated;
  final bool requiresReauth;
  final bool domainChanged;
  final bool accountChanged;
}

/// Cross-store migration hook for M2 follows and M3 offline manifests/queue.
typedef ExtraSourceMigrationHook = Future<void> Function(
  String fromSourceId,
  BookSource toSource,
);

/// Extra impact counters supplied by M2 follows and M3 offline downloads.
typedef ExtraSourceImpactProvider =
    Future<({int followCount, int offlineChapters, int offlineBytes})> Function(
      Set<String> sourceIds,
    );

/// Transactional source reference migration, rebinding, impact preview, and
/// account/domain isolation service (M1).
class SourceMigrationService {
  SourceMigrationService({
    required this.store,
    this.cookieStore,
    this.onSessionInvalidated,
    this.onCancelSourceRequests,
    this.extraMigrationHooks = const [],
    this.extraImpactProvider,
  });

  final LibraryStore store;
  final SourceCookieStore? cookieStore;
  final void Function(String sourceId)? onSessionInvalidated;
  final void Function(String sourceId)? onCancelSourceRequests;
  final List<ExtraSourceMigrationHook> extraMigrationHooks;
  final ExtraSourceImpactProvider? extraImpactProvider;

  late final SourceIdentityStore identityStore = SourceIdentityStore(store);

  Future<SourceImpactReport> computeImpact({
    required Set<String> sourceIds,
  }) async {
    if (sourceIds.isEmpty) {
      return const SourceImpactReport(
        sourceIds: <String>{},
        affectedBooks: [],
        inGlobalSearchPreset: false,
      );
    }
    final aliasMap = await identityStore.load();
    final expanded = <String>{
      ...sourceIds,
      for (final id in sourceIds) aliasMap.resolve(id),
    };
    final books = await store.loadBooks();
    final affectedBooks = books
        .where((b) {
          if (!b.isOnlineManga) return false;
          final sid = b.sourceId?.trim() ?? '';
          return expanded.contains(sid) ||
              expanded.contains(aliasMap.resolve(sid));
        })
        .toList(growable: false);

    final presetIds = await store.loadGlobalSearchSourceIds();
    final inPreset = presetIds.any(
      (id) => expanded.contains(id) || expanded.contains(aliasMap.resolve(id)),
    );

    var followCount = 0;
    var offlineChapters = 0;
    var offlineBytes = 0;
    if (extraImpactProvider != null) {
      final extra = await extraImpactProvider!(expanded);
      followCount = extra.followCount;
      offlineChapters = extra.offlineChapters;
      offlineBytes = extra.offlineBytes;
    }

    return SourceImpactReport(
      sourceIds: expanded,
      affectedBooks: affectedBooks,
      inGlobalSearchPreset: inPreset,
      affectedFollowCount: followCount,
      offlineChapterCount: offlineChapters,
      offlineBytes: offlineBytes,
    );
  }

  /// Atomically rebinds all references from [fromSourceId] to [toSource] using
  /// [RestoreJournal] so any mid-flight failure leaves a consistent state on
  /// rollback or restart.
  Future<SourceRebindReport> rebindSource({
    required String fromSourceId,
    required BookSource toSource,
    bool rewriteBookUrlDomain = true,
    bool removeOldSource = false,
    @visibleForTesting MigrationFaultPoint? injectFault,
  }) {
    return store.exclusive(() async {
      final vault = await store.vaultDirectory();
      final sourcesBefore = await store.loadBookSources();
      final oldSource = sourcesBefore.cast<BookSource?>().firstWhere(
        (s) => s?.id == fromSourceId,
        orElse: () => null,
      );

      final domainChanged =
          oldSource == null ||
          !SourceIdentity.hasSameOriginHost(
            oldSource.baseUrl,
            toSource.baseUrl,
          );
      final accountChanged =
          oldSource != null &&
          (oldSource.authUsername != toSource.authUsername ||
              oldSource.cookieHeader != toSource.cookieHeader);
      final hadOldCreds =
          oldSource != null &&
          (oldSource.cookieHeader.trim().isNotEmpty ||
              oldSource.authUsername.trim().isNotEmpty ||
              oldSource.authPassword.trim().isNotEmpty);

      // Pause/cancel in-flight requests and clear old session BEFORE mutating state.
      onCancelSourceRequests?.call(fromSourceId);
      if (domainChanged || accountChanged) {
        cookieStore?.clearSession(fromSourceId);
        cookieStore?.clearSession(toSource.id);
      }

      final journal = await RestoreJournal.begin(vault);
      try {
        // 1. Update alias table (`source_identity.json`).
        final currentAliases = await identityStore.load();
        final nextAliases = currentAliases.withAlias(fromSourceId, toSource.id);
        await identityStore.save(nextAliases);
        if (injectFault == MigrationFaultPoint.afterAliasWrite) {
          throw StateError('模拟写入别名表后中断');
        }

        // 2. Update `book_sources.json` (attach legacyId to target; never copy old credentials!).
        final updatedSources = <BookSource>[];
        var foundTarget = false;
        for (final s in sourcesBefore) {
          if (removeOldSource && s.id == fromSourceId && s.id != toSource.id) {
            continue;
          }
          if (s.id == toSource.id) {
            foundTarget = true;
            final mergedLegacy = <String>{
              ...s.legacyIds,
              ...toSource.legacyIds,
              if (fromSourceId != toSource.id) fromSourceId,
              if (oldSource != null) ...oldSource.legacyIds,
            }.toList(growable: false);
            updatedSources.add(
              s.copyWith(
                name: toSource.name,
                baseUrl: toSource.baseUrl,
                searchUrlTemplate: toSource.searchUrlTemplate,
                ruleJson: toSource.ruleJson.isNotEmpty
                    ? toSource.ruleJson
                    : s.ruleJson,
                legacyIds: mergedLegacy,
                matchKey: SourceIdentity.computeMatchKey(toSource),
                configVersion: s.configVersion + 1,
              ),
            );
          } else {
            updatedSources.add(s);
          }
        }
        if (!foundTarget) {
          updatedSources.insert(
            0,
            toSource.copyWith(
              legacyIds: <String>{
                ...toSource.legacyIds,
                if (fromSourceId != toSource.id) fromSourceId,
              }.toList(growable: false),
              matchKey: SourceIdentity.computeMatchKey(toSource),
            ),
          );
        }
        await store.saveBookSources(updatedSources);
        if (injectFault == MigrationFaultPoint.afterSourcesWrite) {
          throw StateError('模拟写入书源后中断');
        }

        // 3. Migrate online books in `library_index.json`, preserving bookId,
        //    fileHash (and compatRevisions), title, favorite, collections, bookmarks & location.
        final books = await store.loadBooks();
        var migratedBooks = 0;
        final updatedBooks = books
            .map((book) {
              if (!book.isOnlineManga) return book;
              final bookSid = book.sourceId?.trim() ?? '';
              final matches =
                  bookSid == fromSourceId ||
                  currentAliases.resolve(bookSid) == fromSourceId;
              if (!matches) return book;
              migratedBooks++;

              final oldUrl = book.remoteBookUrl?.trim() ?? '';
              final nextUrl = (rewriteBookUrlDomain && oldUrl.isNotEmpty)
                  ? SourceIdentity.rewriteUrlOrigin(oldUrl, toSource.baseUrl)
                  : oldUrl;
              final nextAliasesList = <String>{
                ...book.urlAliases,
                if (oldUrl.isNotEmpty && oldUrl != nextUrl) oldUrl,
              }.toList(growable: false);
              final workId = nextUrl.isNotEmpty
                  ? SourceIdentity.extractWorkKey(nextUrl)
                  : (book.remoteWorkId ??
                        (oldUrl.isNotEmpty
                            ? SourceIdentity.extractWorkKey(oldUrl)
                            : null));
              final nextCompatRevisions = <String>{
                ...book.compatRevisions,
                if (book.fileHash.isNotEmpty) book.fileHash,
              }.toList(growable: false);

              return book.copyWith(
                sourceId: toSource.id,
                sourceName: toSource.name,
                remoteBookUrl: nextUrl.isNotEmpty
                    ? nextUrl
                    : book.remoteBookUrl,
                remoteWorkId: workId,
                urlAliases: nextAliasesList,
                compatRevisions: nextCompatRevisions,
                // Drop stale auth/cookie headers when crossing domain/account boundaries.
                remoteHeaders: (domainChanged || accountChanged)
                    ? const <String, String>{}
                    : book.remoteHeaders,
              );
            })
            .toList(growable: false);

        if (migratedBooks > 0) {
          await store.saveBooks(updatedBooks);
        }
        if (injectFault == MigrationFaultPoint.afterBooksWrite) {
          throw StateError('模拟写入书目后中断');
        }

        // 4. Migrate global search preset IDs.
        final presetIds = await store.loadGlobalSearchSourceIds();
        var presetUpdated = false;
        final nextPreset = <String>[];
        for (final pid in presetIds) {
          final mapped =
              (pid == fromSourceId ||
                  currentAliases.resolve(pid) == fromSourceId)
              ? toSource.id
              : pid;
          if (mapped != pid) presetUpdated = true;
          if (!nextPreset.contains(mapped)) nextPreset.add(mapped);
        }
        if (presetUpdated) {
          await store.saveGlobalSearchSourceIds(nextPreset);
        }
        if (injectFault == MigrationFaultPoint.afterPresetWrite) {
          throw StateError('模拟写入预设后中断');
        }

        // 5. Run registered M2/M3 cross-store migration hooks.
        for (final hook in extraMigrationHooks) {
          await hook(fromSourceId, toSource);
        }

        await journal.commit();

        onSessionInvalidated?.call(fromSourceId);
        onSessionInvalidated?.call(toSource.id);

        return SourceRebindReport(
          fromSourceId: fromSourceId,
          toSourceId: toSource.id,
          migratedBookCount: migratedBooks,
          presetUpdated: presetUpdated,
          requiresReauth: domainChanged || accountChanged || hadOldCreds,
          domainChanged: domainChanged,
          accountChanged: accountChanged,
        );
      } catch (_) {
        // Leave RestoreJournal pending when simulating an abrupt crash so
        // cold-restart recovery is directly exercised; normal runtime errors
        // still roll back cleanly on next open or via explicit recovery.
        if (injectFault == null) {
          await journal.rollback();
        }
        rethrow;
      }
    });
  }

  /// Removes [sourceIds] from `book_sources.json` while keeping ALL user books,
  /// bookmarks, progress, and offline files completely intact.
  Future<int> deleteSourcesKeepRecords(Set<String> sourceIds) {
    return store.exclusive(() async {
      if (sourceIds.isEmpty) return 0;
      for (final id in sourceIds) {
        onCancelSourceRequests?.call(id);
        cookieStore?.clearSession(id);
      }
      final current = await store.loadBookSources();
      final next = current.where((s) => !sourceIds.contains(s.id)).toList();
      final removed = current.length - next.length;
      if (removed > 0) {
        await store.saveBookSources(next);
        for (final id in sourceIds) {
          onSessionInvalidated?.call(id);
        }
      }
      return removed;
    });
  }
}
