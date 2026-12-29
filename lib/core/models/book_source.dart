import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../sources/user_agent_resolver.dart';

enum BookSourceType {
  gutendex('gutendex', 'Gutendex JSON API'),
  opds('opds', 'OPDS 开放书源 (XML/Atom)'),
  customJson('custom_json', '自定义 JSON 书源'),
  legadoJs('legado_js', 'JS/Jsoup 网页漫画书源');

  const BookSourceType(this.id, this.label);
  final String id;
  final String label;

  static BookSourceType fromId(String? id) {
    return BookSourceType.values.firstWhere(
      (t) => t.id == id,
      orElse: () => BookSourceType.opds,
    );
  }
}

@immutable
class BookSource {
  const BookSource({
    required this.id,
    required this.name,
    required this.description,
    required this.type,
    required this.baseUrl,
    required this.searchUrlTemplate,
    this.parentGroup = defaultParentGroup,
    this.enabled = true,
    this.listPath = 'results',
    this.titleKey = 'title',
    this.authorKey = 'author',
    this.coverKey = 'cover',
    this.downloadUrlKey = 'download_url',
    this.formatKey = 'format',
    this.userAgent = '',
    this.cookieHeader = '',
    this.authUsername = '',
    this.authPassword = '',
    this.rateLimitDownload = false,
    this.muteNotifications = false,
    this.ruleJson = '',
    this.legacyIds = const [],
    this.matchKey = '',
    this.configVersion = 1,
  });

  static const defaultParentGroup = '默认父书源';
  static const defaultUserAgent =
      'Folilume/1.0 (Flutter; Windows/macOS/Android) AppleWebKit/537.36';

  final String id;
  final String name;
  final String description;
  final BookSourceType type;
  final String baseUrl;
  final String searchUrlTemplate;
  final String parentGroup;
  final bool enabled;

  // Custom JSON extraction rules (dot-notation supported)
  final String listPath;
  final String titleKey;
  final String authorKey;
  final String coverKey;
  final String downloadUrlKey;
  final String formatKey;

  // Per-source network & behavior settings
  final String userAgent;
  final String cookieHeader;
  final String authUsername;
  final String authPassword;
  final bool rateLimitDownload;
  final bool muteNotifications;

  /// 原始 Legado 书源 JSON（含 ruleSearch / ruleBookInfo / ruleToc / ruleContent）。
  /// 仅 `BookSourceType.legadoJs` 使用，由 Android 侧 Rhino + Jsoup 引擎执行。
  final String ruleJson;

  /// Historical source IDs merged or migrated into this permanent source ID (M1).
  final List<String> legacyIds;

  /// Canonical mutable matching fingerprint (type + normalized origin/path + rule sig).
  final String matchKey;

  /// Monotonically incremented configuration revision for update/merge tracking.
  final int configVersion;

  /// Resolves this source's effective User-Agent and the layer it came from:
  /// `requestExplicit > sourceOverride > ruleBuiltIn > globalDefault > appBuiltIn`.
  ResolvedUserAgent resolveUserAgent({
    String globalDefault = '',
    Map<String, String>? requestHeaders,
    Map<String, dynamic>? decodedRules,
  }) => UserAgentResolver.resolve(
    source: this,
    globalDefault: globalDefault,
    requestHeaders: requestHeaders,
    decodedRules: decodedRules,
  );

  String effectiveUserAgentFor({String globalDefault = ''}) =>
      resolveUserAgent(globalDefault: globalDefault).value;

  String get effectiveUserAgent => effectiveUserAgentFor();

  String get effectiveParentGroup =>
      parentGroup.trim().isEmpty ? defaultParentGroup : parentGroup.trim();

  String get displayDomain {
    final uri = Uri.tryParse(baseUrl);
    if (uri != null && uri.host.isNotEmpty) {
      return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
    }
    return baseUrl;
  }

  /// Builds HTTP request headers for this source using layered UA resolution.
  Map<String, String> buildRequestHeaders({
    String globalDefault = '',
    Map<String, String>? extraHeaders,
  }) {
    final resolvedUa = resolveUserAgent(
      globalDefault: globalDefault,
      requestHeaders: extraHeaders,
    );
    final headers = <String, String>{
      'User-Agent': resolvedUa.value,
      'Accept':
          'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
    };
    if (cookieHeader.trim().isNotEmpty) {
      headers['Cookie'] = cookieHeader.trim();
    }
    if (authUsername.trim().isNotEmpty) {
      final raw = '${authUsername.trim()}:$authPassword';
      headers['Authorization'] = 'Basic ${base64Encode(utf8.encode(raw))}';
    }
    if (baseUrl.trim().isNotEmpty) {
      headers['Referer'] = baseUrl.trim();
    }
    if (extraHeaders != null && extraHeaders.isNotEmpty) {
      for (final entry in extraHeaders.entries) {
        final key = entry.key.trim();
        final value = entry.value.trim();
        if (key.isEmpty || value.isEmpty) continue;
        if (key.toLowerCase() == 'user-agent') continue;
        headers.removeWhere((k, _) => k.toLowerCase() == key.toLowerCase());
        headers[key] = value;
      }
    }
    return headers;
  }

  /// HTTP 请求头（内置漫画引擎与图片阅读共用；未传入全局默认 UA 时按基线行为解析）。
  Map<String, String> get requestHeaders => buildRequestHeaders();

  BookSource copyWith({
    String? id,
    String? name,
    String? description,
    BookSourceType? type,
    String? baseUrl,
    String? searchUrlTemplate,
    String? parentGroup,
    bool? enabled,
    String? listPath,
    String? titleKey,
    String? authorKey,
    String? coverKey,
    String? downloadUrlKey,
    String? formatKey,
    String? userAgent,
    String? cookieHeader,
    String? authUsername,
    String? authPassword,
    bool? rateLimitDownload,
    bool? muteNotifications,
    String? ruleJson,
    List<String>? legacyIds,
    String? matchKey,
    int? configVersion,
  }) {
    return BookSource(
      id: id ?? this.id,
      name: name ?? this.name,
      description: description ?? this.description,
      type: type ?? this.type,
      baseUrl: baseUrl ?? this.baseUrl,
      searchUrlTemplate: searchUrlTemplate ?? this.searchUrlTemplate,
      parentGroup: parentGroup ?? this.parentGroup,
      enabled: enabled ?? this.enabled,
      listPath: listPath ?? this.listPath,
      titleKey: titleKey ?? this.titleKey,
      authorKey: authorKey ?? this.authorKey,
      coverKey: coverKey ?? this.coverKey,
      downloadUrlKey: downloadUrlKey ?? this.downloadUrlKey,
      formatKey: formatKey ?? this.formatKey,
      userAgent: userAgent ?? this.userAgent,
      cookieHeader: cookieHeader ?? this.cookieHeader,
      authUsername: authUsername ?? this.authUsername,
      authPassword: authPassword ?? this.authPassword,
      rateLimitDownload: rateLimitDownload ?? this.rateLimitDownload,
      muteNotifications: muteNotifications ?? this.muteNotifications,
      ruleJson: ruleJson ?? this.ruleJson,
      legacyIds: legacyIds ?? this.legacyIds,
      matchKey: matchKey ?? this.matchKey,
      configVersion: configVersion ?? this.configVersion,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'description': description,
    'type': type.id,
    'baseUrl': baseUrl,
    'searchUrlTemplate': searchUrlTemplate,
    'parentGroup': effectiveParentGroup,
    'enabled': enabled,
    'listPath': listPath,
    'titleKey': titleKey,
    'authorKey': authorKey,
    'coverKey': coverKey,
    'downloadUrlKey': downloadUrlKey,
    'formatKey': formatKey,
    'userAgent': userAgent,
    'cookieHeader': cookieHeader,
    'authUsername': authUsername,
    'authPassword': authPassword,
    'rateLimitDownload': rateLimitDownload,
    'muteNotifications': muteNotifications,
    'ruleJson': ruleJson,
    if (legacyIds.isNotEmpty) 'legacyIds': legacyIds,
    if (matchKey.isNotEmpty) 'matchKey': matchKey,
    if (configVersion != 1) 'configVersion': configVersion,
  };

  factory BookSource.fromJson(Map<String, dynamic> json) => BookSource(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '自定义书源',
    description: json['description'] as String? ?? '',
    type: BookSourceType.fromId(json['type'] as String?),
    baseUrl: json['baseUrl'] as String? ?? '',
    searchUrlTemplate: json['searchUrlTemplate'] as String? ?? '',
    parentGroup: (json['parentGroup'] as String?)?.trim().isNotEmpty == true
        ? (json['parentGroup'] as String).trim()
        : defaultParentGroup,
    enabled: json['enabled'] as bool? ?? true,
    listPath: json['listPath'] as String? ?? 'results',
    titleKey: json['titleKey'] as String? ?? 'title',
    authorKey: json['authorKey'] as String? ?? 'author',
    coverKey: json['coverKey'] as String? ?? 'cover',
    downloadUrlKey: json['downloadUrlKey'] as String? ?? 'download_url',
    formatKey: json['formatKey'] as String? ?? 'format',
    userAgent: json['userAgent'] as String? ?? '',
    cookieHeader: json['cookieHeader'] as String? ?? '',
    authUsername: json['authUsername'] as String? ?? '',
    authPassword: json['authPassword'] as String? ?? '',
    rateLimitDownload: json['rateLimitDownload'] as bool? ?? false,
    muteNotifications: json['muteNotifications'] as bool? ?? false,
    ruleJson: json['ruleJson'] as String? ?? '',
    legacyIds: (json['legacyIds'] as List<dynamic>? ?? const [])
        .whereType<String>()
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false),
    matchKey: (json['matchKey'] as String?)?.trim() ?? '',
    configVersion: (json['configVersion'] as num?)?.toInt() ?? 1,
  );
}

@immutable
class RemoteBookEntry {
  const RemoteBookEntry({
    required this.id,
    required this.title,
    required this.author,
    required this.downloadUrl,
    required this.sourceId,
    required this.sourceName,
    this.summary = '',
    this.coverUrl,
    this.sourceEpoch,
    this.formatExtension = 'epub',
    this.language = '',
  });

  final String id;
  final String title;
  final String author;
  final String downloadUrl;
  final String sourceId;
  final String sourceName;
  final String summary;
  final String? coverUrl;
  final String formatExtension;
  final String language;

  /// In-memory provenance only. A recreated source must not inherit old results.
  final int? sourceEpoch;

  RemoteBookEntry forEpoch(int epoch) => RemoteBookEntry(
    id: id,
    title: title,
    author: author,
    downloadUrl: downloadUrl,
    sourceId: sourceId,
    sourceName: sourceName,
    summary: summary,
    coverUrl: coverUrl,
    formatExtension: formatExtension,
    language: language,
    sourceEpoch: epoch,
  );

  /// 在线漫画书源条目：点击“加入书架”后直接进入内置阅读页，无需下载 CBZ。
  bool get isOnlineManga => formatExtension.toLowerCase() == 'manga';
}
