import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../manga/manga_follow.dart';
import '../models/book_source.dart';
import '../models/manga.dart';
import '../parsers/media_format_utils.dart';
import '../sources/image_request_headers.dart';
import '../sources/request_scheduler.dart';
import '../sources/source_cookie_store.dart';
import '../sources/source_identity.dart';
import '../storage/library_store.dart';
import '../storage/media_cache_budget.dart';
import '../storage/safe_index.dart';

enum OfflineTaskStatus {
  queued('queued', '等待中'),
  running('running', '下载中'),
  pausedByUser('paused', '已暂停'),
  waitingNetwork('waiting_network', '等待网络'),
  waitingAuth('waiting_auth', '等待重新授权'),
  waitingSpace('waiting_space', '存储空间不足'),
  failed('failed', '下载失败'),
  completed('completed', '已完成'),
  cancelled('cancelled', '已取消');

  const OfflineTaskStatus(this.id, this.label);
  final String id;
  final String label;

  static OfflineTaskStatus fromId(String? id) => OfflineTaskStatus.values
      .firstWhere((s) => s.id == id, orElse: () => OfflineTaskStatus.queued);

  bool get isActive =>
      this == OfflineTaskStatus.queued || this == OfflineTaskStatus.running;
}

/// Authorization & access classification for offline comic content (H06).
enum OfflineAccessPolicy {
  /// Publicly accessible content requiring no user account or session cookie.
  publicContent('public', '公开内容'),

  /// Account/session-scoped content bound to an opaque origin+account scope key.
  accountScoped('account_scoped', '账号授权内容'),

  /// Unknown authorization scope — neither download nor unverified read is allowed.
  unknown('unknown', '授权状态未知');

  const OfflineAccessPolicy(this.id, this.label);
  final String id;
  final String label;

  static OfflineAccessPolicy fromId(
    String? id, {
    OfflineAccessPolicy fallback = OfflineAccessPolicy.publicContent,
  }) => OfflineAccessPolicy.values.firstWhere(
    (p) => p.id == id,
    orElse: () => fallback,
  );
}

enum OfflineAuthDecisionStatus {
  allowed,
  deniedAuthRequired,
  deniedAccountMismatch,
  deniedSourceDisabled,
  deniedPolicyUnknown,
  deniedCrossDomainRebind,
}

@immutable
class OfflineAuthDecision {
  const OfflineAuthDecision({
    required this.status,
    required this.reason,
    this.policy = OfflineAccessPolicy.unknown,
    this.authScopeKey = '',
  });

  final OfflineAuthDecisionStatus status;
  final String reason;
  final OfflineAccessPolicy policy;
  final String authScopeKey;

  bool get isAllowed => status == OfflineAuthDecisionStatus.allowed;
}

/// Thrown when an offline read, download, or repair attempt violates H06
/// account/origin authorization isolation. Never deletes original files.
class OfflineAuthDeniedException extends StateError {
  OfflineAuthDeniedException(this.decision) : super(decision.reason);

  final OfflineAuthDecision decision;
}

/// Evaluates download & offline-read authorization without ever storing raw
/// credentials, cookies, or usernames on disk (H06).
class OfflineAuthScope {
  OfflineAuthScope._();

  static bool ruleDeclaresLogin(String ruleJson) {
    final trimmed = ruleJson.trim();
    if (trimmed.isEmpty) return false;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final loginUrl = decoded['loginUrl']?.toString().trim() ?? '';
        final loginUi = decoded['loginUi']?.toString().trim() ?? '';
        return loginUrl.isNotEmpty || loginUi.isNotEmpty;
      }
    } catch (_) {}
    return false;
  }

  static bool hasActiveCredentials(
    BookSource source,
    SourceCookieStore? cookieStore,
  ) {
    if (source.cookieHeader.trim().isNotEmpty) return true;
    if (source.authUsername.trim().isNotEmpty) return true;
    if (source.authPassword.trim().isNotEmpty) return true;
    if (cookieStore != null && cookieStore.hasRuntimeSession(source.id)) {
      return true;
    }
    return false;
  }

  static bool isAccountScopedSource(
    BookSource source,
    SourceCookieStore? cookieStore,
  ) =>
      hasActiveCredentials(source, cookieStore) ||
      ruleDeclaresLogin(source.ruleJson);

  static String canonicalOrigin(String baseUrl) {
    final uri = Uri.tryParse(baseUrl.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return baseUrl.trim().toLowerCase();
    }
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    final port = uri.hasPort
        ? uri.port
        : (scheme == 'https' ? 443 : (scheme == 'http' ? 80 : 0));
    final isDefault =
        (scheme == 'https' && port == 443) || (scheme == 'http' && port == 80);
    return isDefault || port == 0 ? '$scheme://$host' : '$scheme://$host:$port';
  }

  /// Computes an opaque, zero-secret SHA-256 scope key binding an account/session
  /// to a canonical origin (`scheme://host[:port]`).
  static String computeScopeKey(
    BookSource source,
    SourceCookieStore? cookieStore,
  ) {
    final origin = canonicalOrigin(source.baseUrl);
    final username = source.authUsername.trim().toLowerCase();
    final String accountPart;
    if (username.isNotEmpty) {
      accountPart = 'user:$username';
    } else {
      final uri = Uri.tryParse(source.baseUrl.trim());
      final liveCookie =
          (cookieStore != null && uri != null && uri.host.isNotEmpty)
          ? cookieStore.cookieHeaderFor(source: source, uri: uri).trim()
          : source.cookieHeader.trim();
      final effectiveCookie = liveCookie.isNotEmpty
          ? liveCookie
          : source.cookieHeader.trim();
      if (effectiveCookie.isNotEmpty) {
        accountPart = 'cookie:$effectiveCookie';
      } else if (source.authPassword.trim().isNotEmpty) {
        accountPart = 'pwd:${source.authPassword.trim()}';
      } else {
        accountPart = 'anonymous';
      }
    }
    final digest = sha256
        .convert(utf8.encode('$origin|$accountPart'))
        .toString();
    return 'scope_${digest.substring(0, 24)}';
  }

  /// Evaluates whether downloading from [source] is permitted right now.
  static OfflineAuthDecision evaluateDownloadAccess({
    required BookSource? source,
    SourceCookieStore? cookieStore,
    OfflineAccessPolicy? explicitPolicy,
  }) {
    if (explicitPolicy == OfflineAccessPolicy.unknown) {
      return const OfflineAuthDecision(
        status: OfflineAuthDecisionStatus.deniedPolicyUnknown,
        reason: '当前内容授权范围未知，已拒绝盲目离线下载',
        policy: OfflineAccessPolicy.unknown,
      );
    }
    if (source == null) {
      return const OfflineAuthDecision(
        status: OfflineAuthDecisionStatus.deniedPolicyUnknown,
        reason: '原书源不存在或授权状态未知，无法离线下载',
        policy: OfflineAccessPolicy.unknown,
      );
    }
    if (!source.enabled) {
      return OfflineAuthDecision(
        status: OfflineAuthDecisionStatus.deniedSourceDisabled,
        reason: '对应书源已停用，禁止发起离线下载',
        policy: isAccountScopedSource(source, cookieStore)
            ? OfflineAccessPolicy.accountScoped
            : OfflineAccessPolicy.publicContent,
      );
    }

    final requiresAccount =
        explicitPolicy == OfflineAccessPolicy.accountScoped ||
        isAccountScopedSource(source, cookieStore);
    if (!requiresAccount) {
      return const OfflineAuthDecision(
        status: OfflineAuthDecisionStatus.allowed,
        reason: '公开内容，允许离线下载',
        policy: OfflineAccessPolicy.publicContent,
      );
    }

    if (!hasActiveCredentials(source, cookieStore)) {
      return const OfflineAuthDecision(
        status: OfflineAuthDecisionStatus.deniedAuthRequired,
        reason: '该受限书源尚未登录或授权已失效，请先登录后再下载',
        policy: OfflineAccessPolicy.accountScoped,
      );
    }

    final scopeKey = computeScopeKey(source, cookieStore);
    return OfflineAuthDecision(
      status: OfflineAuthDecisionStatus.allowed,
      reason: '账号授权有效，允许离线下载',
      policy: OfflineAccessPolicy.accountScoped,
      authScopeKey: scopeKey,
    );
  }

  /// Evaluates whether an already downloaded [manifest] may be read offline under
  /// the current [source] and [cookieStore] state. Never deletes files on denial!
  static OfflineAuthDecision evaluateOfflineReadAccess({
    required OfflineChapterManifest manifest,
    required BookSource? source,
    SourceCookieStore? cookieStore,
  }) {
    if (manifest.accessPolicy == OfflineAccessPolicy.publicContent) {
      return const OfflineAuthDecision(
        status: OfflineAuthDecisionStatus.allowed,
        reason: '公开离线成品，允许离线阅读',
        policy: OfflineAccessPolicy.publicContent,
      );
    }
    if (manifest.accessPolicy == OfflineAccessPolicy.unknown) {
      return const OfflineAuthDecision(
        status: OfflineAuthDecisionStatus.deniedPolicyUnknown,
        reason: '离线成品缺少授权证明，已进入待确认保护状态（原文件已保留未删除，请核验书源或确认公开后阅读）',
        policy: OfflineAccessPolicy.unknown,
      );
    }
    if (manifest.authFrozen) {
      return OfflineAuthDecision(
        status: OfflineAuthDecisionStatus.deniedCrossDomainRebind,
        reason: manifest.authFrozenReason?.isNotEmpty == true
            ? manifest.authFrozenReason!
            : '书源已跨域重绑或作用域变更，原账号离线成品已冻结保护，不会归属新账号（原文件未删除）',
        policy: OfflineAccessPolicy.accountScoped,
        authScopeKey: manifest.authScopeKey,
      );
    }
    if (source == null) {
      return OfflineAuthDecision(
        status: OfflineAuthDecisionStatus.deniedAuthRequired,
        reason: '原受限书源缺失，无法核验账号授权（离线文件已保留未删除）',
        policy: OfflineAccessPolicy.accountScoped,
        authScopeKey: manifest.authScopeKey,
      );
    }
    if (!source.enabled) {
      return OfflineAuthDecision(
        status: OfflineAuthDecisionStatus.deniedSourceDisabled,
        reason: '对应受限书源已停用，需重新启用并核验账号后阅读（离线文件已保留未删除）',
        policy: OfflineAccessPolicy.accountScoped,
        authScopeKey: manifest.authScopeKey,
      );
    }
    if (!hasActiveCredentials(source, cookieStore)) {
      return OfflineAuthDecision(
        status: OfflineAuthDecisionStatus.deniedAuthRequired,
        reason: '当前账号已退出或授权已过期，请重新登录后查看（离线文件已保留未删除）',
        policy: OfflineAccessPolicy.accountScoped,
        authScopeKey: manifest.authScopeKey,
      );
    }
    final currentScope = computeScopeKey(source, cookieStore);
    if (manifest.authScopeKey.isNotEmpty &&
        currentScope != manifest.authScopeKey) {
      return OfflineAuthDecision(
        status: OfflineAuthDecisionStatus.deniedAccountMismatch,
        reason: '当前登录账号或站点与下载该章时不一致，已拒绝跨账号读取（原账号离线文件未删除）',
        policy: OfflineAccessPolicy.accountScoped,
        authScopeKey: manifest.authScopeKey,
      );
    }
    return OfflineAuthDecision(
      status: OfflineAuthDecisionStatus.allowed,
      reason: '账号授权核验通过，允许离线阅读',
      policy: OfflineAccessPolicy.accountScoped,
      authScopeKey: manifest.authScopeKey,
    );
  }
}

/// Thrown only when tests request a simulated mid-download process crash (M3-B).
class OfflineSimulatedCrashException implements Exception {
  const OfflineSimulatedCrashException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// One verified physical comic page stored under `vault/offline/...`.
/// Never persists credentials, cookies, authorization headers, or signed URLs.
@immutable
class OfflinePageRecord {
  const OfflinePageRecord({
    required this.pageIndex,
    required this.relativePath,
    required this.sizeBytes,
    required this.sha256Hex,
    this.mimeType = 'image/png',
    this.etag,
    this.verified = true,
  });

  final int pageIndex;
  final String relativePath;
  final int sizeBytes;
  final String sha256Hex;
  final String mimeType;
  final String? etag;
  final bool verified;

  Map<String, dynamic> toJson() => {
    'pageIndex': pageIndex,
    'relativePath': relativePath,
    'sizeBytes': sizeBytes,
    'sha256Hex': sha256Hex,
    'mimeType': mimeType,
    if (etag != null && etag!.isNotEmpty) 'etag': etag,
    'verified': verified,
  };

  factory OfflinePageRecord.fromJson(Map<String, dynamic> json) =>
      OfflinePageRecord(
        pageIndex: (json['pageIndex'] as num?)?.toInt() ?? 0,
        relativePath: json['relativePath'] as String? ?? '',
        sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
        sha256Hex: json['sha256Hex'] as String? ?? '',
        mimeType: json['mimeType'] as String? ?? 'image/png',
        etag: (json['etag'] as String?)?.trim().isNotEmpty == true
            ? (json['etag'] as String).trim()
            : null,
        verified: json['verified'] as bool? ?? false,
      );
}

/// Integrity classification for an offline chapter on disk (H05).
enum OfflineIntegrityState {
  complete('complete', '完整可读'),
  partial('partial', '部分缺失或损坏'),
  missingAll('missing_all', '全部缺失');

  const OfflineIntegrityState(this.id, this.label);
  final String id;
  final String label;

  static OfflineIntegrityState fromId(
    String? id, {
    OfflineIntegrityState fallback = OfflineIntegrityState.complete,
  }) => OfflineIntegrityState.values.firstWhere(
    (s) => s.id == id,
    orElse: () => fallback,
  );
}

@immutable
class OfflineIntegrityReport {
  const OfflineIntegrityReport({
    required this.healthyPages,
    required this.missingPages,
    required this.corruptedPages,
  });

  final List<int> healthyPages;
  final List<int> missingPages;
  final List<int> corruptedPages;

  bool get isHealthy =>
      missingPages.isEmpty && corruptedPages.isEmpty && healthyPages.isNotEmpty;

  OfflineIntegrityState get integrityState {
    if (healthyPages.isEmpty &&
        (missingPages.isNotEmpty || corruptedPages.isNotEmpty)) {
      return OfflineIntegrityState.missingAll;
    }
    if (missingPages.isNotEmpty || corruptedPages.isNotEmpty) {
      return OfflineIntegrityState.partial;
    }
    return OfflineIntegrityState.complete;
  }
}

/// Completed or partially-intact offline chapter manifest persisted in `offline_manifests.json`.
@immutable
class OfflineChapterManifest {
  const OfflineChapterManifest({
    required this.bookId,
    required this.sourceId,
    required this.chapterId,
    required this.chapterTitle,
    required this.chapterUrl,
    required this.chapterKey,
    this.chapterKeyAliases = const [],
    required this.contentVersion,
    this.orderIndex = 0,
    this.totalBookChapters,
    required this.totalPages,
    required this.totalBytes,
    required this.completedAt,
    required this.pages,
    this.completed = true,
    this.integrityState = OfflineIntegrityState.complete,
    this.accessPolicy = OfflineAccessPolicy.publicContent,
    this.authScopeKey = '',
    this.authFrozen = false,
    this.authFrozenReason,
  });

  final String bookId;
  final String sourceId;
  final String chapterId;
  final String chapterTitle;
  final String chapterUrl;
  final String chapterKey;

  /// One-way SHA-256 key aliases (raw signed URL key + canonical/sanitized URL key)
  /// so signed URLs and sanitized offline URLs always resolve to this manifest (H09).
  final List<String> chapterKeyAliases;
  final int contentVersion;
  final int orderIndex;

  /// Total chapters in the full manga TOC at download time so offline subset
  /// reading never overwrites full-book chapter index or progress (H09).
  final int? totalBookChapters;
  final int totalPages;
  final int totalBytes;
  final DateTime completedAt;
  final List<OfflinePageRecord> pages;
  final bool completed;
  final OfflineIntegrityState integrityState;
  final OfflineAccessPolicy accessPolicy;
  final String authScopeKey;
  final bool authFrozen;
  final String? authFrozenReason;

  String get manifestKey =>
      (accessPolicy == OfflineAccessPolicy.accountScoped &&
          authScopeKey.isNotEmpty)
      ? '$bookId|$chapterId|$authScopeKey'
      : '$bookId|$chapterId';

  /// Strong chapter lookup keys (ID, chapterKey, URL & normalized URL hashes)
  /// excluding title-only hashes so duplicate-titled chapters never cross-match.
  Set<String> get strongLookupKeys {
    final titleHash = chapterTitle.trim().isNotEmpty
        ? sha256.convert(utf8.encode(chapterTitle.trim())).toString()
        : '';
    final keys = <String>{
      if (chapterId.isNotEmpty) chapterId,
      if (chapterKey.isNotEmpty && chapterKey != titleHash) chapterKey,
      ...chapterKeyAliases.where((k) => k.isNotEmpty && k != titleHash),
    };
    if (chapterUrl.trim().isNotEmpty) {
      keys.add(sha256.convert(utf8.encode(chapterUrl.trim())).toString());
      final stripped = _stripSensitiveQuery(chapterUrl);
      if (stripped.isNotEmpty) {
        keys.add(sha256.convert(utf8.encode(stripped)).toString());
      }
      final canon = SourceIdentity.normalizeChapterUrl(chapterUrl);
      if (canon.isNotEmpty) {
        keys.add(sha256.convert(utf8.encode(canon)).toString());
      }
    }
    return keys;
  }

  String? get titleLookupKey => chapterTitle.trim().isNotEmpty
      ? sha256.convert(utf8.encode(chapterTitle.trim())).toString()
      : null;

  Set<String> get allLookupKeys {
    final keys = strongLookupKeys;
    final tk = titleLookupKey;
    if (tk != null) {
      keys.add(tk);
    }
    if (chapterKey.isNotEmpty) {
      keys.add(chapterKey);
    }
    return keys;
  }

  bool matchesKey(String key) {
    final trimmed = key.trim();
    if (trimmed.isEmpty) return false;
    return allLookupKeys.contains(trimmed);
  }

  Future<OfflineIntegrityReport> verifyFilesOnDisk(Directory vaultRoot) async {
    final healthy = <int>[];
    final missing = <int>[];
    final corrupted = <int>[];
    final pageByIndex = <int, OfflinePageRecord>{
      for (final pg in pages) pg.pageIndex: pg,
    };
    final expectedCount = totalPages > 0 ? totalPages : pages.length;

    for (var idx = 0; idx < expectedCount; idx++) {
      final page = pageByIndex[idx];
      if (page == null) {
        missing.add(idx);
        continue;
      }
      final abs = _safeResolve(vaultRoot, page.relativePath);
      if (abs == null) {
        corrupted.add(idx);
        continue;
      }
      final f = File(abs);
      if (!await f.exists()) {
        missing.add(idx);
        continue;
      }
      final len = await f.length();
      if (len <= 0 || (page.sizeBytes > 0 && len != page.sizeBytes)) {
        corrupted.add(idx);
        continue;
      }
      final hash = await LibraryStore.computeFileSha256(f);
      if (page.sha256Hex.isNotEmpty && hash != page.sha256Hex) {
        corrupted.add(idx);
        continue;
      }
      // H05: Structural decodability check rejects header-only fake images!
      final bytes = await f.readAsBytes();
      if (!await _canDecodeOfflineImage(bytes)) {
        corrupted.add(idx);
        continue;
      }
      healthy.add(idx);
    }

    return OfflineIntegrityReport(
      healthyPages: healthy,
      missingPages: missing,
      corruptedPages: corrupted,
    );
  }

  OfflineChapterManifest copyWith({
    String? sourceId,
    String? chapterTitle,
    String? chapterUrl,
    List<String>? chapterKeyAliases,
    int? orderIndex,
    int? totalBookChapters,
    int? totalBytes,
    List<OfflinePageRecord>? pages,
    bool? completed,
    OfflineIntegrityState? integrityState,
    OfflineAccessPolicy? accessPolicy,
    String? authScopeKey,
    bool? authFrozen,
    String? authFrozenReason,
    bool clearAuthFrozenReason = false,
  }) => OfflineChapterManifest(
    bookId: bookId,
    sourceId: sourceId ?? this.sourceId,
    chapterId: chapterId,
    chapterTitle: chapterTitle ?? this.chapterTitle,
    chapterUrl: chapterUrl ?? this.chapterUrl,
    chapterKey: chapterKey,
    chapterKeyAliases: chapterKeyAliases ?? this.chapterKeyAliases,
    contentVersion: contentVersion,
    orderIndex: orderIndex ?? this.orderIndex,
    totalBookChapters: totalBookChapters ?? this.totalBookChapters,
    totalPages: totalPages,
    totalBytes: totalBytes ?? this.totalBytes,
    completedAt: completedAt,
    pages: pages ?? this.pages,
    completed: completed ?? this.completed,
    integrityState: integrityState ?? this.integrityState,
    accessPolicy: accessPolicy ?? this.accessPolicy,
    authScopeKey: authScopeKey ?? this.authScopeKey,
    authFrozen: authFrozen ?? this.authFrozen,
    authFrozenReason: clearAuthFrozenReason
        ? null
        : (authFrozenReason ?? this.authFrozenReason),
  );

  Map<String, dynamic> toJson() => {
    'bookId': bookId,
    'sourceId': sourceId,
    'chapterId': chapterId,
    'chapterTitle': chapterTitle,
    'chapterUrl': chapterUrl,
    'chapterKey': chapterKey,
    if (chapterKeyAliases.isNotEmpty) 'chapterKeyAliases': chapterKeyAliases,
    'contentVersion': contentVersion,
    'orderIndex': orderIndex,
    if (totalBookChapters != null) 'totalBookChapters': totalBookChapters,
    'totalPages': totalPages,
    'totalBytes': totalBytes,
    'completedAt': completedAt.toIso8601String(),
    'pages': pages.map((p) => p.toJson()).toList(),
    'completed': completed,
    'integrityState': integrityState.id,
    'accessPolicy': accessPolicy.id,
    if (authScopeKey.isNotEmpty) 'authScopeKey': authScopeKey,
    if (authFrozen) 'authFrozen': true,
    if (authFrozenReason != null && authFrozenReason!.isNotEmpty)
      'authFrozenReason': authFrozenReason,
  };

  factory OfflineChapterManifest.fromJson(Map<String, dynamic> json) {
    final completed = json['completed'] as bool? ?? false;
    return OfflineChapterManifest(
      bookId: json['bookId'] as String? ?? '',
      sourceId: json['sourceId'] as String? ?? '',
      chapterId: json['chapterId'] as String? ?? '',
      chapterTitle: json['chapterTitle'] as String? ?? '',
      chapterUrl: json['chapterUrl'] as String? ?? '',
      chapterKey: json['chapterKey'] as String? ?? '',
      chapterKeyAliases:
          (json['chapterKeyAliases'] as List<dynamic>? ?? const [])
              .whereType<String>()
              .toList(growable: false),
      contentVersion: (json['contentVersion'] as num?)?.toInt() ?? 1,
      orderIndex: (json['orderIndex'] as num?)?.toInt() ?? 0,
      totalBookChapters: (json['totalBookChapters'] as num?)?.toInt(),
      totalPages: (json['totalPages'] as num?)?.toInt() ?? 0,
      totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
      completedAt:
          DateTime.tryParse(json['completedAt'] as String? ?? '') ??
          DateTime.now(),
      pages: (json['pages'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(OfflinePageRecord.fromJson)
          .toList(growable: false),
      completed: completed,
      integrityState: OfflineIntegrityState.fromId(
        json['integrityState'] as String?,
        fallback: completed
            ? OfflineIntegrityState.complete
            : OfflineIntegrityState.partial,
      ),
      accessPolicy: OfflineAccessPolicy.fromId(
        json['accessPolicy'] as String?,
        fallback: OfflineAccessPolicy.unknown,
      ),
      authScopeKey: json['authScopeKey'] as String? ?? '',
      authFrozen: json['authFrozen'] as bool? ?? false,
      authFrozenReason: json['authFrozenReason'] as String?,
    );
  }
}

@immutable
class OfflineManifestSnapshot {
  const OfflineManifestSnapshot({
    this.schemaVersion = currentSchemaVersion,
    this.manifests = const <String, OfflineChapterManifest>{},
  });

  static const int currentSchemaVersion = 1;

  final int schemaVersion;
  final Map<String, OfflineChapterManifest> manifests;

  OfflineChapterManifest? find(
    String bookId,
    String chapterId, {
    String? authScopeKey,
  }) {
    final scope = authScopeKey?.trim() ?? '';
    if (scope.isNotEmpty) {
      final scoped = manifests['$bookId|$chapterId|$scope'];
      if (scoped != null) return scoped;
      final legacy = manifests['$bookId|$chapterId'];
      if (legacy != null &&
          (legacy.authScopeKey == scope || legacy.authScopeKey.isEmpty)) {
        return legacy;
      }
      return null;
    }
    final direct = manifests['$bookId|$chapterId'];
    if (direct != null) return direct;
    for (final m in manifests.values) {
      if (m.bookId == bookId && m.chapterId == chapterId) return m;
    }
    return null;
  }

  List<OfflineChapterManifest> findAll(String bookId, String chapterId) =>
      manifests.values
          .where((m) => m.bookId == bookId && m.chapterId == chapterId)
          .toList(growable: false);

  List<OfflineChapterManifest> chaptersForBook(
    String bookId, {
    bool includePartial = false,
  }) {
    final list = manifests.values
        .where(
          (m) =>
              m.bookId == bookId &&
              (m.completed ||
                  (includePartial &&
                      m.integrityState == OfflineIntegrityState.partial)),
        )
        .toList();
    list.sort((a, b) {
      final ord = a.orderIndex.compareTo(b.orderIndex);
      return ord != 0 ? ord : a.chapterId.compareTo(b.chapterId);
    });
    return list;
  }

  Map<String, dynamic> toJson() => {
    'v': schemaVersion,
    'manifests': {for (final e in manifests.entries) e.key: e.value.toJson()},
  };

  factory OfflineManifestSnapshot.fromJson(Map<String, dynamic> json) {
    final v = (json['v'] as num?)?.toInt() ?? 1;
    if (v > currentSchemaVersion) {
      throw FormatException('不支持的离线清单格式版本：$v');
    }
    final raw = json['manifests'];
    final map = <String, OfflineChapterManifest>{};
    if (raw is Map) {
      raw.forEach((k, value) {
        if (value is Map) {
          final m = OfflineChapterManifest.fromJson(
            Map<String, dynamic>.from(value),
          );
          if (m.bookId.isNotEmpty && m.chapterId.isNotEmpty) {
            map[m.manifestKey] = m;
          }
        }
      });
    }
    return OfflineManifestSnapshot(schemaVersion: v, manifests: map);
  }
}

class OfflineManifestStore {
  OfflineManifestStore(this.store);

  final LibraryStore store;

  late final _index = SafeIndex<OfflineManifestSnapshot>(
    _file,
    (raw) => [
      OfflineManifestSnapshot.fromJson(jsonDecode(raw) as Map<String, dynamic>),
    ],
  );

  bool get recovered => _index.recovered;

  Future<File> _file() async {
    final vault = await store.vaultDirectory();
    return File(p.join(vault.path, 'offline_manifests.json'));
  }

  Future<OfflineManifestSnapshot> load() => store.serial(() async {
    final rows = await _index.read();
    return rows.isEmpty ? const OfflineManifestSnapshot() : rows.first;
  });

  Future<void> save(OfflineManifestSnapshot snapshot) =>
      store.serial(() => _index.write(jsonEncode(snapshot.toJson())));
}

/// Persistent download task record (`offline_queue.json`).
/// Never stores passwords, cookies, authorization headers, or signed image URLs.
@immutable
class OfflineDownloadTask {
  const OfflineDownloadTask({
    required this.taskKey,
    required this.bookId,
    required this.bookTitle,
    required this.sourceId,
    required this.chapterId,
    required this.chapterTitle,
    required this.chapterUrl,
    required this.chapterKey,
    this.chapterKeyAliases = const [],
    this.contentVersion = 1,
    this.orderIndex = 0,
    this.totalBookChapters,
    this.status = OfflineTaskStatus.queued,
    this.totalPages,
    this.verifiedPages = const <int, OfflinePageRecord>{},
    this.failedPageReasons = const <int, String>{},
    this.retryCount = 0,
    this.lastError,
    this.accessPolicy = OfflineAccessPolicy.publicContent,
    this.authScopeKey = '',
    this.authFrozen = false,
    this.authFrozenReason,
    required this.updatedAt,
  });

  final String taskKey;
  final String bookId;
  final String bookTitle;
  final String sourceId;
  final String chapterId;
  final String chapterTitle;
  final String chapterUrl;
  final String chapterKey;
  final List<String> chapterKeyAliases;
  final int contentVersion;
  final int orderIndex;
  final int? totalBookChapters;
  final OfflineTaskStatus status;

  /// Null when total page count is not yet known so UI never renders fake 100%.
  final int? totalPages;
  final Map<int, OfflinePageRecord> verifiedPages;
  final Map<int, String> failedPageReasons;
  final int retryCount;
  final String? lastError;
  final OfflineAccessPolicy accessPolicy;
  final String authScopeKey;
  final bool authFrozen;
  final String? authFrozenReason;
  final DateTime updatedAt;

  /// Derives a stable, position-independent chapter ID so prepending/reordering
  /// chapters NEVER collides on `ch_$orderIndex` or re-downloads moved chapters (H04).
  static String resolveStableChapterId({
    required String bookId,
    required MangaChapter chapter,
    MangaFollowRecord? followRecord,
    String? explicitChapterId,
  }) {
    final explicit = explicitChapterId?.trim() ?? '';
    if (explicit.isNotEmpty) return explicit;

    if (followRecord != null) {
      final sid = chapter.id?.trim() ?? '';
      final canonUrl = SourceIdentity.normalizeChapterUrl(chapter.url);
      for (final tc in followRecord.chapters) {
        if (sid.isNotEmpty && tc.sourceChapterId == sid) return tc.internalId;
        if (canonUrl.isNotEmpty) {
          if (SourceIdentity.normalizeChapterUrl(tc.url) == canonUrl) {
            return tc.internalId;
          }
          for (final a in tc.urlAliases) {
            if (SourceIdentity.normalizeChapterUrl(a) == canonUrl) {
              return tc.internalId;
            }
          }
        }
      }
    }

    final srcId = chapter.id?.trim() ?? '';
    if (srcId.isNotEmpty) return srcId;

    final canonUrl = SourceIdentity.normalizeChapterUrl(chapter.url);
    final seed = canonUrl.isNotEmpty
        ? '$bookId|url:$canonUrl'
        : '$bookId|title:${chapter.title.trim()}';
    final hex = sha256.convert(utf8.encode(seed)).toString();
    return 'ch_${hex.substring(0, 16)}';
  }

  static String computeTaskKey({
    required String bookId,
    required String sourceId,
    required String chapterId,
    int contentVersion = 1,
    String authScopeKey = '',
  }) => sha256
      .convert(
        utf8.encode(
          authScopeKey.isEmpty
              ? '$bookId|$sourceId|$chapterId|v$contentVersion'
              : '$bookId|$sourceId|$chapterId|v$contentVersion|$authScopeKey',
        ),
      )
      .toString()
      .substring(0, 20);

  /// Returns null when total page count is unknown rather than faking 100%.
  double? get progressFraction {
    final total = totalPages;
    if (total == null || total <= 0) return null;
    if (status == OfflineTaskStatus.completed) return 1.0;
    return (verifiedPages.length / total).clamp(0.0, 0.99);
  }

  int get verifiedBytes =>
      verifiedPages.values.fold<int>(0, (sum, p) => sum + p.sizeBytes);

  OfflineDownloadTask copyWith({
    String? sourceId,
    int? orderIndex,
    int? totalBookChapters,
    List<String>? chapterKeyAliases,
    OfflineTaskStatus? status,
    int? totalPages,
    Map<int, OfflinePageRecord>? verifiedPages,
    Map<int, String>? failedPageReasons,
    int? retryCount,
    String? lastError,
    bool clearLastError = false,
    OfflineAccessPolicy? accessPolicy,
    String? authScopeKey,
    bool? authFrozen,
    String? authFrozenReason,
    bool clearAuthFrozenReason = false,
    DateTime? updatedAt,
  }) => OfflineDownloadTask(
    taskKey: taskKey,
    bookId: bookId,
    bookTitle: bookTitle,
    sourceId: sourceId ?? this.sourceId,
    chapterId: chapterId,
    chapterTitle: chapterTitle,
    chapterUrl: chapterUrl,
    chapterKey: chapterKey,
    chapterKeyAliases: chapterKeyAliases ?? this.chapterKeyAliases,
    contentVersion: contentVersion,
    orderIndex: orderIndex ?? this.orderIndex,
    totalBookChapters: totalBookChapters ?? this.totalBookChapters,
    status: status ?? this.status,
    totalPages: totalPages ?? this.totalPages,
    verifiedPages: verifiedPages ?? this.verifiedPages,
    failedPageReasons: failedPageReasons ?? this.failedPageReasons,
    retryCount: retryCount ?? this.retryCount,
    lastError: clearLastError ? null : (lastError ?? this.lastError),
    accessPolicy: accessPolicy ?? this.accessPolicy,
    authScopeKey: authScopeKey ?? this.authScopeKey,
    authFrozen: authFrozen ?? this.authFrozen,
    authFrozenReason: clearAuthFrozenReason
        ? null
        : (authFrozenReason ?? this.authFrozenReason),
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, dynamic> toJson() => {
    'taskKey': taskKey,
    'bookId': bookId,
    'bookTitle': bookTitle,
    'sourceId': sourceId,
    'chapterId': chapterId,
    'chapterTitle': chapterTitle,
    'chapterUrl': _stripSensitiveQuery(chapterUrl),
    'chapterKey': chapterKey,
    if (chapterKeyAliases.isNotEmpty) 'chapterKeyAliases': chapterKeyAliases,
    'contentVersion': contentVersion,
    'orderIndex': orderIndex,
    if (totalBookChapters != null) 'totalBookChapters': totalBookChapters,
    'status': status.id,
    if (totalPages != null) 'totalPages': totalPages,
    'verifiedPages': {
      for (final e in verifiedPages.entries) e.key.toString(): e.value.toJson(),
    },
    if (failedPageReasons.isNotEmpty)
      'failedPageReasons': {
        for (final e in failedPageReasons.entries) e.key.toString(): e.value,
      },
    'retryCount': retryCount,
    if (lastError != null && lastError!.isNotEmpty) 'lastError': lastError,
    'accessPolicy': accessPolicy.id,
    if (authScopeKey.isNotEmpty) 'authScopeKey': authScopeKey,
    if (authFrozen) 'authFrozen': true,
    if (authFrozenReason != null && authFrozenReason!.isNotEmpty)
      'authFrozenReason': authFrozenReason,
    'updatedAt': updatedAt.toIso8601String(),
  };

  factory OfflineDownloadTask.fromJson(Map<String, dynamic> json) {
    final verified = <int, OfflinePageRecord>{};
    final rawVer = json['verifiedPages'];
    if (rawVer is Map) {
      rawVer.forEach((k, v) {
        final idx = int.tryParse(k.toString());
        if (idx != null && v is Map) {
          verified[idx] = OfflinePageRecord.fromJson(
            Map<String, dynamic>.from(v),
          );
        }
      });
    }
    final failed = <int, String>{};
    final rawFail = json['failedPageReasons'];
    if (rawFail is Map) {
      rawFail.forEach((k, v) {
        final idx = int.tryParse(k.toString());
        if (idx != null && v != null) failed[idx] = v.toString();
      });
    }
    return OfflineDownloadTask(
      taskKey: json['taskKey'] as String? ?? '',
      bookId: json['bookId'] as String? ?? '',
      bookTitle: json['bookTitle'] as String? ?? '',
      sourceId: json['sourceId'] as String? ?? '',
      chapterId: json['chapterId'] as String? ?? '',
      chapterTitle: json['chapterTitle'] as String? ?? '',
      chapterUrl: json['chapterUrl'] as String? ?? '',
      chapterKey: json['chapterKey'] as String? ?? '',
      chapterKeyAliases:
          (json['chapterKeyAliases'] as List<dynamic>? ?? const [])
              .whereType<String>()
              .toList(growable: false),
      contentVersion: (json['contentVersion'] as num?)?.toInt() ?? 1,
      orderIndex: (json['orderIndex'] as num?)?.toInt() ?? 0,
      totalBookChapters: (json['totalBookChapters'] as num?)?.toInt(),
      status: OfflineTaskStatus.fromId(json['status'] as String?),
      totalPages: (json['totalPages'] as num?)?.toInt(),
      verifiedPages: verified,
      failedPageReasons: failed,
      retryCount: (json['retryCount'] as num?)?.toInt() ?? 0,
      lastError: json['lastError'] as String?,
      accessPolicy: OfflineAccessPolicy.fromId(
        json['accessPolicy'] as String?,
        fallback: OfflineAccessPolicy.unknown,
      ),
      authScopeKey: json['authScopeKey'] as String? ?? '',
      authFrozen: json['authFrozen'] as bool? ?? false,
      authFrozenReason: json['authFrozenReason'] as String?,
      updatedAt:
          DateTime.tryParse(json['updatedAt'] as String? ?? '') ??
          DateTime.now(),
    );
  }
}

@immutable
class OfflineQueueSnapshot {
  const OfflineQueueSnapshot({
    this.schemaVersion = currentSchemaVersion,
    this.tasks = const <String, OfflineDownloadTask>{},
  });

  static const int currentSchemaVersion = 1;

  final int schemaVersion;
  final Map<String, OfflineDownloadTask> tasks;

  Map<String, dynamic> toJson() => {
    'v': schemaVersion,
    'tasks': {for (final e in tasks.entries) e.key: e.value.toJson()},
  };

  factory OfflineQueueSnapshot.fromJson(Map<String, dynamic> json) {
    final v = (json['v'] as num?)?.toInt() ?? 1;
    if (v > currentSchemaVersion) {
      throw FormatException('不支持的下载队列格式版本：$v');
    }
    final raw = json['tasks'];
    final map = <String, OfflineDownloadTask>{};
    if (raw is Map) {
      raw.forEach((k, value) {
        if (value is Map) {
          final task = OfflineDownloadTask.fromJson(
            Map<String, dynamic>.from(value),
          );
          if (task.taskKey.isNotEmpty) map[task.taskKey] = task;
        }
      });
    }
    return OfflineQueueSnapshot(schemaVersion: v, tasks: map);
  }
}

class OfflineQueueStore {
  OfflineQueueStore(this.store);

  final LibraryStore store;

  late final _index = SafeIndex<OfflineQueueSnapshot>(
    _file,
    (raw) => [
      OfflineQueueSnapshot.fromJson(jsonDecode(raw) as Map<String, dynamic>),
    ],
  );

  bool get recovered => _index.recovered;

  Future<File> _file() async {
    final vault = await store.vaultDirectory();
    return File(p.join(vault.path, 'offline_queue.json'));
  }

  Future<OfflineQueueSnapshot> load() => store.serial(() async {
    final rows = await _index.read();
    return rows.isEmpty ? const OfflineQueueSnapshot() : rows.first;
  });

  Future<void> save(OfflineQueueSnapshot snapshot) =>
      store.serial(() => _index.write(jsonEncode(snapshot.toJson())));
}

@immutable
class OfflineRepairReport {
  const OfflineRepairReport({
    required this.repairedPages,
    required this.failedPages,
  });

  final List<int> repairedPages;
  final Map<int, String> failedPages;
}

typedef OfflinePageListResolver = Future<List<MangaImage>> Function(
  OfflineDownloadTask task,
  RequestToken token,
);

@immutable
class OfflineBookCleanupPreview {
  const OfflineBookCleanupPreview({
    required this.bookId,
    required this.bookTitle,
    required this.chapterCount,
    required this.estimatedBytes,
    this.activeTaskCount = 0,
    this.tempBytes = 0,
  });

  final String bookId;
  final String bookTitle;
  final int chapterCount;
  final int estimatedBytes;
  final int activeTaskCount;
  final int tempBytes;

  int get totalEstimatedReclaimBytes => estimatedBytes + tempBytes;
}

@immutable
class OfflineDeleteReport {
  const OfflineDeleteReport({
    required this.reclaimedBytes,
    required this.deletedFiles,
    this.rejectedPaths = const [],
    this.skippedInUsePaths = const [],
    this.skippedSharedPaths = const [],
  });

  final int reclaimedBytes;
  final int deletedFiles;
  final List<String> rejectedPaths;
  final List<String> skippedInUsePaths;
  final List<String> skippedSharedPaths;

  bool get hasAnomalies =>
      rejectedPaths.isNotEmpty ||
      skippedInUsePaths.isNotEmpty ||
      skippedSharedPaths.isNotEmpty;
}

/// Persistent offline manga download queue, chunked verified storage,
/// conditional HTTP Range resume, single-page repair, and capacity accounting.
class OfflineDownloadManager {
  OfflineDownloadManager({
    required this.store,
    required this.pageListResolver,
    required this.sourceLookup,
    http.Client? httpClient,
    SourceRequestScheduler? scheduler,
    this.cookieStore,
    String Function()? globalUserAgentProvider,
    this.availableSpaceProvider,
    this.minFreeSpaceMarginBytes = 64 * 1024,
    this.maxRetriesPerPage = 2,
    this.maxPageBytes = 32 * 1024 * 1024,
    this.chunkIdleTimeout = const Duration(seconds: 20),
    this.onTaskChanged,
    this.ensureNetworkAllowed,
    @visibleForTesting this.fileRenamer,
  }) : _http = httpClient ?? http.Client(),
       _scheduler = scheduler ?? SourceRequestScheduler(),
       _globalUa = globalUserAgentProvider;

  final LibraryStore store;
  final OfflinePageListResolver pageListResolver;
  final BookSource? Function(String sourceId) sourceLookup;
  final http.Client _http;
  final SourceRequestScheduler _scheduler;
  final SourceCookieStore? cookieStore;
  final String Function()? _globalUa;
  final Future<int?> Function()? availableSpaceProvider;
  final int minFreeSpaceMarginBytes;
  final int maxRetriesPerPage;
  final int maxPageBytes;
  final Duration chunkIdleTimeout;
  final void Function(OfflineDownloadTask task)? onTaskChanged;
  final Future<bool> Function()? ensureNetworkAllowed;
  final Future<void> Function(File from, String toPath)? fileRenamer;

  late final OfflineManifestStore manifestStore = OfflineManifestStore(store);
  late final OfflineQueueStore queueStore = OfflineQueueStore(store);

  final Map<String, RequestToken> _activeTokens = <String, RequestToken>{};
  final Map<String, String> _activeTokenSourceByKey = <String, String>{};
  final Map<String, Set<RequestToken>> _activeRepairTokensBySource =
      <String, Set<RequestToken>>{};
  final Map<String, int> _sourceAuthEpochs = <String, int>{};
  final Map<String, Future<OfflineDownloadTask>> _runningTasks =
      <String, Future<OfflineDownloadTask>>{};
  final Set<String> _cancelledKeys = <String>{};
  final List<void Function(OfflineDownloadTask task)> _taskListeners =
      <void Function(OfflineDownloadTask task)>[];
  int _reservedBytes = 0;

  int _sourceAuthEpoch(String sourceId) => _sourceAuthEpochs[sourceId] ?? 0;

  Future<bool> _isNetworkAllowed() async {
    if (ensureNetworkAllowed == null) return true;
    try {
      return await ensureNetworkAllowed!();
    } catch (_) {
      return false;
    }
  }

  void addTaskListener(void Function(OfflineDownloadTask task) listener) {
    if (!_taskListeners.contains(listener)) _taskListeners.add(listener);
  }

  void removeTaskListener(void Function(OfflineDownloadTask task) listener) {
    _taskListeners.remove(listener);
  }

  void _emitTaskChanged(OfflineDownloadTask task) {
    onTaskChanged?.call(task);
    for (final listener in List<void Function(OfflineDownloadTask)>.from(
      _taskListeners,
    )) {
      listener(task);
    }
  }

  /// Reconciles persisted queue & manifests against actual files on disk on startup (H05, H08):
  /// - Running tasks become queued with all strictly verified pages retained (zero re-download).
  /// - User-paused tasks stay pausedByUser until explicitly resumed.
  /// - Manifests missing ANY page or containing tampered/undecodable pages are downgraded to
  ///   `completed: false, integrityState: partial` (and matching completed task downgraded to `failed`).
  /// - Ghost manifests with zero existing files are removed.
  Future<void> recoverOnStartup() => store.serial(() async {
    final vault = await store.vaultDirectory();

    // 1. Reconcile manifests strictly against actual files, lengths, digests & decodability (H05).
    final mSnap = await manifestStore.load();
    var mChanged = false;
    final nextManifests = <String, OfflineChapterManifest>{};
    final brokenManifestByKey = <String, OfflineIntegrityReport>{};
    for (final entry in mSnap.manifests.entries) {
      final m = entry.value;
      final report = await m.verifyFilesOnDisk(vault);
      if (report.healthyPages.isEmpty && m.totalPages > 0) {
        mChanged = true;
        brokenManifestByKey[entry.key] = report;
        continue; // Drop ghost manifest with zero valid files on disk.
      }
      if (!report.isHealthy) {
        brokenManifestByKey[entry.key] = report;
        if (m.completed || m.integrityState != OfflineIntegrityState.partial) {
          mChanged = true;
        }
        nextManifests[entry.key] = m.copyWith(
          completed: false,
          integrityState: OfflineIntegrityState.partial,
        );
      } else {
        if (!m.completed ||
            m.integrityState != OfflineIntegrityState.complete) {
          mChanged = true;
          nextManifests[entry.key] = m.copyWith(
            completed: true,
            integrityState: OfflineIntegrityState.complete,
          );
        } else {
          nextManifests[entry.key] = m;
        }
      }
    }
    if (mChanged) {
      await manifestStore.save(
        OfflineManifestSnapshot(manifests: nextManifests),
      );
    }

    // 2. Reconcile queue tasks against disk & downgraded manifests.
    final qSnap = await queueStore.load();
    var qChanged = false;
    final nextTasks = <String, OfflineDownloadTask>{};
    for (final entry in qSnap.tasks.entries) {
      var task = entry.value;
      final keptVerified = <int, OfflinePageRecord>{};
      for (final pe in task.verifiedPages.entries) {
        final abs = _safeResolve(vault, pe.value.relativePath);
        if (abs == null) continue;
        final f = File(abs);
        if (await f.exists()) {
          final len = await f.length();
          if (len > 0 &&
              (pe.value.sizeBytes <= 0 || len == pe.value.sizeBytes)) {
            final hash = await LibraryStore.computeFileSha256(f);
            if (hash == pe.value.sha256Hex) {
              final bytes = await f.readAsBytes();
              if (MediaFormatUtils.isStructurallyValidImageBytes(bytes)) {
                keptVerified[pe.key] = pe.value;
              }
            }
          }
        }
      }
      if (keptVerified.length != task.verifiedPages.length) {
        task = task.copyWith(verifiedPages: keptVerified);
        qChanged = true;
      }
      if (task.status == OfflineTaskStatus.running) {
        task = task.copyWith(
          status: OfflineTaskStatus.queued,
          updatedAt: DateTime.now(),
        );
        qChanged = true;
      } else if (task.status == OfflineTaskStatus.completed) {
        final scopedMKey =
            (task.accessPolicy == OfflineAccessPolicy.accountScoped &&
                task.authScopeKey.isNotEmpty)
            ? '${task.bookId}|${task.chapterId}|${task.authScopeKey}'
            : '${task.bookId}|${task.chapterId}';
        final broken =
            brokenManifestByKey[scopedMKey] ??
            brokenManifestByKey['${task.bookId}|${task.chapterId}'];
        final expectedCount = task.totalPages ?? task.verifiedPages.length;
        if (broken != null ||
            (expectedCount > 0 && keptVerified.length < expectedCount)) {
          final badPages = <int, String>{
            for (final idx in broken?.missingPages ?? const <int>[])
              idx: '离线文件缺失',
            for (final idx in broken?.corruptedPages ?? const <int>[])
              idx: '离线图片校验或解码失败',
          };
          task = task.copyWith(
            status: OfflineTaskStatus.failed,
            verifiedPages: keptVerified,
            failedPageReasons: badPages,
            lastError:
                '检测到 ${badPages.isEmpty ? (expectedCount - keptVerified.length) : badPages.length} 页离线文件缺失或损坏，需修复',
            updatedAt: DateTime.now(),
          );
          qChanged = true;
        }
      }
      nextTasks[entry.key] = task;
    }
    if (qChanged) {
      await queueStore.save(OfflineQueueSnapshot(tasks: nextTasks));
    }
  });

  /// Schedules and executes only tasks explicitly allowed to continue (`queued`),
  /// never auto-resuming `pausedByUser`, `waitingAuth`, `waitingSpace`, `cancelled`,
  /// or `completed` tasks, and emitting 0 requests when [offlineModeOnly] is true (H08).
  Future<List<OfflineDownloadTask>> runPendingQueue({
    bool offlineModeOnly = false,
    RequestToken? token,
  }) async {
    if (offlineModeOnly || !await _isNetworkAllowed()) return const [];
    final snap = await queueStore.load();
    final queued =
        snap.tasks.values
            .where((t) => t.status == OfflineTaskStatus.queued && !t.authFrozen)
            .toList()
          ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
    final results = <OfflineDownloadTask>[];
    for (final t in queued) {
      if (token?.isCancelled ?? false) break;
      if (!await _isNetworkAllowed()) break;
      results.add(await runTask(t.taskKey, parentToken: token));
    }
    return results;
  }

  /// Idempotently enqueues a chapter download (deduped by bookId+sourceId+chapterId+contentVersion+authScopeKey).
  /// Runs inside `store.serial` so concurrent enqueues never clobber each other (H03, H04, H06).
  Future<OfflineDownloadTask> enqueueChapter({
    required String bookId,
    required String bookTitle,
    required String sourceId,
    required String chapterId,
    required String chapterTitle,
    required String chapterUrl,
    String? chapterKey,
    int contentVersion = 1,
    int orderIndex = 0,
    int? totalBookChapters,
    bool forceContentRefresh = false,
    OfflineAccessPolicy? accessPolicy,
  }) => store.serial(() async {
    final source = sourceLookup(sourceId);
    final auth = OfflineAuthScope.evaluateDownloadAccess(
      source: source,
      cookieStore: cookieStore,
      explicitPolicy: accessPolicy,
    );

    final effScopeKey = auth.policy == OfflineAccessPolicy.accountScoped
        ? auth.authScopeKey
        : '';
    final mSnap = await manifestStore.load();
    final existingManifest = mSnap.find(
      bookId,
      chapterId,
      authScopeKey: effScopeKey,
    );
    var effectiveVersion = contentVersion;
    if (forceContentRefresh &&
        existingManifest != null &&
        effectiveVersion <= existingManifest.contentVersion) {
      effectiveVersion = existingManifest.contentVersion + 1;
    }

    final taskKey = OfflineDownloadTask.computeTaskKey(
      bookId: bookId,
      sourceId: sourceId,
      chapterId: chapterId,
      contentVersion: effectiveVersion,
      authScopeKey: effScopeKey,
    );
    _cancelledKeys.remove(taskKey);
    final snap = await queueStore.load();
    final existing = snap.tasks[taskKey];

    // H09: Compute all one-way SHA-256 aliases (raw signed URL + stripped/canonical URL)
    // so offline reads NEVER miss signed-URL chapters!
    final effKey = (chapterKey != null && chapterKey.isNotEmpty)
        ? chapterKey
        : sha256
              .convert(
                utf8.encode(chapterUrl.isNotEmpty ? chapterUrl : chapterTitle),
              )
              .toString();
    final keyAliases = _computeChapterKeyAliases(
      chapterKey: effKey,
      chapterUrl: chapterUrl,
      chapterTitle: chapterTitle,
      existingAliases: existingManifest?.chapterKeyAliases ?? const [],
    );

    // H04: Guard against legacy weak/ambiguous chapter ID collisions!
    // If an existing manifest shares the explicit chapterId but points to a
    // genuinely different business chapter URL (not matched by normalized URL
    // or aliases) and this is NOT an intentional forceContentRefresh, preserve
    // the old finished manifest untouched and surface a confirmation error!
    final incomingNormUrl = SourceIdentity.normalizeChapterUrl(chapterUrl);
    final existingNormUrl = existingManifest != null
        ? SourceIdentity.normalizeChapterUrl(existingManifest.chapterUrl)
        : '';
    final legacyIdCollision =
        !forceContentRefresh &&
        existingManifest != null &&
        incomingNormUrl.isNotEmpty &&
        existingNormUrl.isNotEmpty &&
        incomingNormUrl != existingNormUrl &&
        !existingManifest.matchesKey(effKey);
    if (legacyIdCollision) {
      final conflictTask = OfflineDownloadTask(
        taskKey: OfflineDownloadTask.computeTaskKey(
          bookId: bookId,
          sourceId: sourceId,
          chapterId: '${chapterId}_conflict',
          contentVersion: effectiveVersion,
          authScopeKey: effScopeKey,
        ),
        bookId: bookId,
        bookTitle: bookTitle,
        sourceId: sourceId,
        chapterId: chapterId,
        chapterTitle: chapterTitle,
        chapterUrl: chapterUrl,
        chapterKey: effKey,
        chapterKeyAliases: keyAliases,
        contentVersion: effectiveVersion,
        orderIndex: orderIndex,
        totalBookChapters: totalBookChapters ?? existing?.totalBookChapters,
        status: OfflineTaskStatus.failed,
        lastError: '检测到旧章节 ID 存在歧义冲突（目标地址与已缓存章节不同），已保留旧离线成品，请确认后再单独下载',
        authFrozen: true,
        accessPolicy: auth.policy,
        authScopeKey: effScopeKey,
        updatedAt: DateTime.now(),
      );
      final next = Map<String, OfflineDownloadTask>.from(snap.tasks)
        ..[conflictTask.taskKey] = conflictTask;
      await queueStore.save(OfflineQueueSnapshot(tasks: next));
      _emitTaskChanged(conflictTask);
      return conflictTask;
    }

    // H04: If the same chapter already has a healthy completed manifest at this
    // contentVersion and compatible auth scope, update only its display orderIndex
    // and key aliases without re-downloading!
    if (auth.isAllowed &&
        !forceContentRefresh &&
        existingManifest != null &&
        existingManifest.completed &&
        existingManifest.contentVersion == effectiveVersion &&
        !existingManifest.authFrozen &&
        existingManifest.authScopeKey == effScopeKey) {
      final vault = await store.vaultDirectory();
      final integrity = await existingManifest.verifyFilesOnDisk(vault);
      if (integrity.isHealthy) {
        if (existingManifest.orderIndex != orderIndex ||
            existingManifest.chapterTitle != chapterTitle ||
            existingManifest.totalBookChapters !=
                (totalBookChapters ?? existingManifest.totalBookChapters) ||
            keyAliases.length != existingManifest.chapterKeyAliases.length) {
          final updatedManifest = existingManifest.copyWith(
            orderIndex: orderIndex,
            chapterTitle: chapterTitle,
            totalBookChapters:
                totalBookChapters ?? existingManifest.totalBookChapters,
            chapterKeyAliases: keyAliases,
          );
          final nextM = Map<String, OfflineChapterManifest>.from(
            mSnap.manifests,
          )..[existingManifest.manifestKey] = updatedManifest;
          await manifestStore.save(OfflineManifestSnapshot(manifests: nextM));
        }
        if (existing != null &&
            existing.status == OfflineTaskStatus.completed) {
          if (existing.orderIndex != orderIndex) {
            final updatedTask = existing.copyWith(
              orderIndex: orderIndex,
              totalBookChapters:
                  totalBookChapters ?? existing.totalBookChapters,
              chapterKeyAliases: keyAliases,
              updatedAt: DateTime.now(),
            );
            final next = Map<String, OfflineDownloadTask>.from(snap.tasks)
              ..[taskKey] = updatedTask;
            await queueStore.save(OfflineQueueSnapshot(tasks: next));
            return updatedTask;
          }
          return existing;
        }
      }
    }

    if (existing != null && existing.status.isActive && auth.isAllowed) {
      return existing;
    }

    final task = OfflineDownloadTask(
      taskKey: taskKey,
      bookId: bookId,
      bookTitle: bookTitle,
      sourceId: sourceId,
      chapterId: chapterId,
      chapterTitle: chapterTitle,
      chapterUrl: chapterUrl,
      chapterKey: effKey,
      chapterKeyAliases: keyAliases,
      contentVersion: effectiveVersion,
      orderIndex: orderIndex,
      totalBookChapters: totalBookChapters ?? existing?.totalBookChapters,
      status: auth.isAllowed
          ? OfflineTaskStatus.queued
          : OfflineTaskStatus.waitingAuth,
      verifiedPages:
          (existing != null &&
              existing.contentVersion == effectiveVersion &&
              existing.authScopeKey == effScopeKey)
          ? existing.verifiedPages
          : const {},
      lastError: auth.isAllowed ? null : auth.reason,
      accessPolicy: auth.policy,
      authScopeKey: effScopeKey,
      authFrozen: !auth.isAllowed,
      authFrozenReason: auth.isAllowed ? null : auth.reason,
      updatedAt: DateTime.now(),
    );
    final next = Map<String, OfflineDownloadTask>.from(snap.tasks)
      ..[taskKey] = task;
    await queueStore.save(OfflineQueueSnapshot(tasks: next));
    _emitTaskChanged(task);
    return task;
  });

  Future<void> pauseTask(String taskKey) => store.serial(() async {
    _activeTokens.remove(taskKey)?.cancel(reason: 'user_paused');
    final snap = await queueStore.load();
    final task = snap.tasks[taskKey];
    if (task == null || task.status == OfflineTaskStatus.completed) return;
    final updated = task.copyWith(
      status: OfflineTaskStatus.pausedByUser,
      updatedAt: DateTime.now(),
    );
    await _saveTask(updated);
  });

  Future<void> resumeTask(String taskKey) => store.serial(() async {
    _cancelledKeys.remove(taskKey);
    final snap = await queueStore.load();
    final task = snap.tasks[taskKey];
    if (task == null ||
        task.status == OfflineTaskStatus.completed ||
        task.authFrozen) {
      return;
    }
    final updated = task.copyWith(
      status: OfflineTaskStatus.queued,
      clearLastError: true,
      updatedAt: DateTime.now(),
    );
    await _saveTask(updated);
  });

  Future<void> cancelTask(String taskKey) => store.serial(() async {
    _cancelledKeys.add(taskKey);
    _activeTokens.remove(taskKey)?.cancel(reason: 'user_cancelled');
    _activeTokenSourceByKey.remove(taskKey);
    final snap = await queueStore.load();
    final task = snap.tasks[taskKey];
    final vault = await store.vaultDirectory();
    final tmpDir = _tempDirFor(
      vault,
      taskKey,
      authScopeKey: task?.authScopeKey ?? '',
    );
    if (await tmpDir.exists() && !MediaCacheBudget.busy(tmpDir.path)) {
      try {
        await tmpDir.delete(recursive: true);
      } catch (_) {}
    }
    if (task == null) return;
    await _saveTask(
      task.copyWith(
        status: OfflineTaskStatus.cancelled,
        updatedAt: DateTime.now(),
      ),
    );
  });

  /// Executes [taskKey] single-flight (concurrent calls for the same [taskKey]
  /// coalesce onto the active future so pages are never downloaded twice, H03).
  Future<OfflineDownloadTask> runTask(
    String taskKey, {
    RequestToken? parentToken,
    @visibleForTesting int? abortAfterPageWithPartialNext,
  }) {
    final inFlight = _runningTasks[taskKey];
    if (inFlight != null) return inFlight;
    final future = _runTaskTracked(
      taskKey,
      parentToken: parentToken,
      abortAfterPageWithPartialNext: abortAfterPageWithPartialNext,
    );
    _runningTasks[taskKey] = future;
    return future;
  }

  Future<OfflineDownloadTask> _runTaskTracked(
    String taskKey, {
    RequestToken? parentToken,
    int? abortAfterPageWithPartialNext,
  }) async {
    try {
      return await _runTaskImpl(
        taskKey,
        parentToken: parentToken,
        abortAfterPageWithPartialNext: abortAfterPageWithPartialNext,
      );
    } finally {
      _runningTasks.remove(taskKey);
    }
  }

  Future<OfflineDownloadTask> _runTaskImpl(
    String taskKey, {
    RequestToken? parentToken,
    @visibleForTesting int? abortAfterPageWithPartialNext,
  }) async {
    final snap = await queueStore.load();
    final initial = snap.tasks[taskKey];
    if (initial == null) throw StateError('未找到下载任务：$taskKey');
    var task = initial;
    if (task.status == OfflineTaskStatus.cancelled ||
        _cancelledKeys.contains(taskKey)) {
      return task;
    }
    if (task.status == OfflineTaskStatus.completed || task.authFrozen) {
      return task;
    }

    // H09: Never start any network download while explicit offline mode is active
    // or offline preference hydration is still pending/failed.
    if (!await _isNetworkAllowed()) {
      task = task.copyWith(
        status: OfflineTaskStatus.waitingNetwork,
        lastError: '当前处于离线模式，已禁止发起离线下载请求',
        updatedAt: DateTime.now(),
      );
      await _saveTask(task);
      return task;
    }

    // H06: Enforce authorization scope & account isolation BEFORE any network call!
    final liveSource = sourceLookup(task.sourceId);
    final authDecision = OfflineAuthScope.evaluateDownloadAccess(
      source: liveSource,
      cookieStore: cookieStore,
      explicitPolicy: task.accessPolicy == OfflineAccessPolicy.unknown
          ? OfflineAccessPolicy.unknown
          : (task.accessPolicy == OfflineAccessPolicy.accountScoped
                ? OfflineAccessPolicy.accountScoped
                : null),
    );
    if (!authDecision.isAllowed) {
      task = task.copyWith(
        status: OfflineTaskStatus.waitingAuth,
        lastError: authDecision.reason,
        updatedAt: DateTime.now(),
      );
      await _saveTask(task);
      return task;
    }
    if (task.accessPolicy == OfflineAccessPolicy.accountScoped &&
        task.authScopeKey.isNotEmpty &&
        authDecision.authScopeKey != task.authScopeKey) {
      const reason = '当前登录账号或站点与创建任务时不一致，已禁止以新账号继续原任务';
      task = task.copyWith(
        status: OfflineTaskStatus.waitingAuth,
        authFrozen: true,
        authFrozenReason: reason,
        lastError: reason,
        updatedAt: DateTime.now(),
      );
      await _saveTask(task);
      return task;
    }
    final effectiveAccessPolicy = authDecision.policy;
    final effectiveAuthScopeKey =
        effectiveAccessPolicy == OfflineAccessPolicy.accountScoped
        ? authDecision.authScopeKey
        : '';
    final startAuthEpoch = _sourceAuthEpoch(task.sourceId);

    bool isAuthStillValidSync() {
      if (_cancelledKeys.contains(taskKey)) return false;
      if (_sourceAuthEpoch(task.sourceId) != startAuthEpoch) return false;
      final nowSource = sourceLookup(task.sourceId);
      final recheck = OfflineAuthScope.evaluateDownloadAccess(
        source: nowSource,
        cookieStore: cookieStore,
        explicitPolicy: effectiveAccessPolicy,
      );
      if (!recheck.isAllowed) return false;
      if (effectiveAccessPolicy == OfflineAccessPolicy.accountScoped &&
          recheck.authScopeKey != effectiveAuthScopeKey) {
        return false;
      }
      return true;
    }

    final token =
        parentToken?.createChild(suffix: taskKey) ??
        RequestToken(
          taskId: 'offline_$taskKey',
          groupId: 'source_${task.sourceId}',
        );
    _activeTokens[taskKey] = token;
    _activeTokenSourceByKey[taskKey] = task.sourceId;

    final vault = await store.vaultDirectory();
    final tmpDir = _tempDirFor(
      vault,
      taskKey,
      authScopeKey: effectiveAuthScopeKey,
    );
    final finalDir = _chapterDirFor(
      vault,
      bookId: task.bookId,
      chapterId: task.chapterId,
      contentVersion: task.contentVersion,
      authScopeKey: effectiveAuthScopeKey,
    );
    Future<OfflineDownloadTask> abortOnLateInvalidation() async {
      final latest = (await queueStore.load()).tasks[taskKey];
      if (latest != null &&
          (latest.authFrozen ||
              latest.status == OfflineTaskStatus.waitingAuth ||
              latest.status == OfflineTaskStatus.cancelled)) {
        return latest;
      }
      const reason = '书源凭据或作用域在下载过程中已变更，已拒绝迟到响应写回';
      final frozen = (latest ?? task).copyWith(
        status: OfflineTaskStatus.waitingAuth,
        authFrozen: true,
        authFrozenReason: reason,
        lastError: reason,
        updatedAt: DateTime.now(),
      );
      await _saveTask(frozen);
      return frozen;
    }

    // H08: Pre-check disk space BEFORE creating temp dirs or calling
    // pageListResolver so low/unknown storage makes 0 outbound requests!
    final preCheckReserve = minFreeSpaceMarginBytes + maxPageBytes;
    final knownTotalPages = task.totalPages ?? 0;
    if (availableSpaceProvider != null &&
        (knownTotalPages <= 0 || task.verifiedPages.length < knownTotalPages)) {
      final avail = await availableSpaceProvider!();
      if (avail == null || (avail - _reservedBytes) < preCheckReserve) {
        task = task.copyWith(
          status: OfflineTaskStatus.waitingSpace,
          lastError: avail == null
              ? '暂时无法核验可用存储空间，请检查后继续'
              : '可用存储空间不足（含并发预留），请清理缓存后继续',
          updatedAt: DateTime.now(),
        );
        await _saveTask(task);
        if (identical(_activeTokens[taskKey], token)) {
          _activeTokens.remove(taskKey);
          _activeTokenSourceByKey.remove(taskKey);
        }
        return task;
      }
    }

    try {
      if ([tmpDir, finalDir].any(
        (dir) =>
            _resolveStrictOfflinePath(
              vault,
              p.relative(dir.path, from: vault.path),
            ) ==
            null,
      )) {
        throw StateError('下载目录超出离线空间或包含链接');
      }
      await tmpDir.create(recursive: true);
      await finalDir.create(recursive: true);
      MediaCacheBudget.track(tmpDir);
      task = task.copyWith(
        status: OfflineTaskStatus.running,
        clearLastError: true,
        updatedAt: DateTime.now(),
      );
      await _saveTask(task);

      // H08: Classify pageListResolver exceptions cleanly so tasks NEVER stay stuck in running!
      late final List<MangaImage> images;
      try {
        images = await _scheduler.run<List<MangaImage>>(
          sourceId: task.sourceId.isEmpty ? '_offline' : task.sourceId,
          priority: RequestPriority.background,
          token: token,
          action: () => pageListResolver(task, token),
        );
      } on RequestCancelledException {
        rethrow;
      } on OfflineSimulatedCrashException {
        rethrow;
      } catch (e) {
        if (token.isCancelled || _cancelledKeys.contains(taskKey)) {
          return (await queueStore.load()).tasks[taskKey] ?? task;
        }
        if (!isAuthStillValidSync()) {
          return await abortOnLateInvalidation();
        }
        final classified = _classifyResolverError(e);
        task = task.copyWith(
          status: classified.status,
          lastError: classified.message,
          updatedAt: DateTime.now(),
        );
        await _saveTask(task);
        return task;
      }
      if (token.isCancelled || _cancelledKeys.contains(taskKey)) {
        return (await queueStore.load()).tasks[taskKey] ?? task;
      }
      if (!isAuthStillValidSync()) {
        return await abortOnLateInvalidation();
      }
      if (!await _isNetworkAllowed()) {
        task = task.copyWith(
          status: OfflineTaskStatus.waitingNetwork,
          lastError: '已切换至离线模式，下载已中止',
          updatedAt: DateTime.now(),
        );
        await _saveTask(task);
        return task;
      }
      if (images.isEmpty) {
        task = task.copyWith(
          status: OfflineTaskStatus.failed,
          lastError: '章节未解析到图片',
          updatedAt: DateTime.now(),
        );
        await _saveTask(task);
        return task;
      }

      task = task.copyWith(
        totalPages: images.length,
        updatedAt: DateTime.now(),
      );
      await _saveTask(task);

      final verified = Map<int, OfflinePageRecord>.from(task.verifiedPages);
      final failedReasons = Map<int, String>.from(task.failedPageReasons);
      var retryCount = task.retryCount;

      for (var i = 0; i < images.length; i++) {
        if (token.isCancelled || _cancelledKeys.contains(taskKey)) {
          return (await queueStore.load()).tasks[taskKey] ?? task;
        }
        if (!isAuthStillValidSync()) {
          return await abortOnLateInvalidation();
        }
        if (!await _isNetworkAllowed()) {
          task = task.copyWith(
            status: OfflineTaskStatus.waitingNetwork,
            verifiedPages: verified,
            failedPageReasons: failedReasons,
            lastError: '已切换至离线模式，下载已中止',
            updatedAt: DateTime.now(),
          );
          await _saveTask(task);
          return task;
        }
        // Already verified on disk -> ZERO extra downloads!
        final existingPage = verified[i];
        if (existingPage != null) {
          final abs = _safeResolve(vault, existingPage.relativePath);
          if (abs != null && await File(abs).exists()) {
            failedReasons.remove(i);
            continue;
          }
          verified.remove(i);
        }

        // H08: Check space budget accounting for concurrent active reservations!
        final pageReserve = minFreeSpaceMarginBytes + maxPageBytes;
        if (availableSpaceProvider != null) {
          final avail = await availableSpaceProvider!();
          if (avail == null || (avail - _reservedBytes) < pageReserve) {
            task = task.copyWith(
              status: OfflineTaskStatus.waitingSpace,
              verifiedPages: verified,
              failedPageReasons: failedReasons,
              lastError: avail == null
                  ? '暂时无法核验可用存储空间，请检查后继续'
                  : '可用存储空间不足（含并发预留），请清理缓存后继续',
              updatedAt: DateTime.now(),
            );
            await _saveTask(task);
            return task;
          }
        }

        // Simulated abrupt crash after N verified pages + half-written page N (M3-B).
        if (abortAfterPageWithPartialNext != null &&
            i == abortAfterPageWithPartialNext) {
          await _writePartialForCrashSimulation(
            image: images[i],
            source: sourceLookup(task.sourceId),
            partFile: File(p.join(tmpDir.path, 'p${_pad(i)}.part')),
            token: token,
          );
          task = task.copyWith(
            verifiedPages: verified,
            updatedAt: DateTime.now(),
          );
          await _saveTask(task);
          throw OfflineSimulatedCrashException('模拟在第 ${i + 1} 页写入一半时进程中断');
        }

        _reservedBytes += pageReserve;
        late final _SinglePageDownloadResult pageOutcome;
        try {
          pageOutcome = await _downloadSinglePage(
            task: task,
            pageIndex: i,
            image: images[i],
            vault: vault,
            tmpDir: tmpDir,
            finalDir: finalDir,
            token: token,
          );
        } finally {
          _reservedBytes = (_reservedBytes - pageReserve).clamp(0, 1 << 60);
        }

        retryCount += pageOutcome.retriesUsed;

        if (token.isCancelled || _cancelledKeys.contains(taskKey)) {
          return (await queueStore.load()).tasks[taskKey] ?? task;
        }
        if (!isAuthStillValidSync()) {
          return await abortOnLateInvalidation();
        }

        if (pageOutcome.authRequired) {
          task = task.copyWith(
            status: OfflineTaskStatus.waitingAuth,
            verifiedPages: verified,
            failedPageReasons: {...failedReasons, i: pageOutcome.error!},
            retryCount: retryCount,
            lastError: pageOutcome.error,
            updatedAt: DateTime.now(),
          );
          await _saveTask(task);
          return task;
        }
        if (pageOutcome.networkOffline) {
          task = task.copyWith(
            status: OfflineTaskStatus.waitingNetwork,
            verifiedPages: verified,
            failedPageReasons: {...failedReasons, i: pageOutcome.error!},
            retryCount: retryCount,
            lastError: pageOutcome.error,
            updatedAt: DateTime.now(),
          );
          await _saveTask(task);
          return task;
        }
        if (pageOutcome.spaceExhausted) {
          task = task.copyWith(
            status: OfflineTaskStatus.waitingSpace,
            verifiedPages: verified,
            failedPageReasons: {...failedReasons, i: pageOutcome.error!},
            retryCount: retryCount,
            lastError: pageOutcome.error,
            updatedAt: DateTime.now(),
          );
          await _saveTask(task);
          return task;
        }
        if (pageOutcome.record != null) {
          verified[i] = pageOutcome.record!;
          failedReasons.remove(i);
          task = task.copyWith(
            verifiedPages: verified,
            failedPageReasons: failedReasons,
            retryCount: retryCount,
            updatedAt: DateTime.now(),
          );
          await _saveTask(task);
        } else {
          failedReasons[i] = pageOutcome.error ?? '下载失败';
        }
      }

      if (failedReasons.isNotEmpty || verified.length != images.length) {
        task = task.copyWith(
          status: OfflineTaskStatus.failed,
          verifiedPages: verified,
          failedPageReasons: failedReasons,
          retryCount: retryCount,
          lastError: '有 ${failedReasons.length} 页下载失败，可单独重试失败项',
          updatedAt: DateTime.now(),
        );
        await _saveTask(task);
        return task;
      }

      // Final existence + digest verification before publishing manifest!
      final orderedPages = [
        for (var i = 0; i < images.length; i++) verified[i]!,
      ];
      final totalBytes = orderedPages.fold<int>(0, (s, p) => s + p.sizeBytes);
      final manifest = OfflineChapterManifest(
        bookId: task.bookId,
        sourceId: task.sourceId,
        chapterId: task.chapterId,
        chapterTitle: task.chapterTitle,
        chapterUrl: _stripSensitiveQuery(task.chapterUrl),
        chapterKey: task.chapterKey,
        chapterKeyAliases: _computeChapterKeyAliases(
          chapterKey: task.chapterKey,
          chapterUrl: task.chapterUrl,
          chapterTitle: task.chapterTitle,
          existingAliases: task.chapterKeyAliases,
        ),
        contentVersion: task.contentVersion,
        orderIndex: task.orderIndex,
        totalBookChapters: task.totalBookChapters,
        totalPages: orderedPages.length,
        totalBytes: totalBytes,
        completedAt: DateTime.now(),
        pages: orderedPages,
        completed: true,
        integrityState: OfflineIntegrityState.complete,
        accessPolicy: effectiveAccessPolicy,
        authScopeKey: effectiveAuthScopeKey,
      );
      final integrity = await manifest.verifyFilesOnDisk(vault);
      if (!integrity.isHealthy) {
        task = task.copyWith(
          status: OfflineTaskStatus.failed,
          verifiedPages: verified,
          lastError:
              '落盘复核失败，缺少或损坏页：${integrity.missingPages + integrity.corruptedPages}',
          updatedAt: DateTime.now(),
        );
        await _saveTask(task);
        return task;
      }

      // Guard against late publish after cancellation or credential/origin switch!
      if (_cancelledKeys.contains(taskKey) || token.isCancelled) {
        return (await queueStore.load()).tasks[taskKey] ?? task;
      }
      if (!isAuthStillValidSync()) {
        return await abortOnLateInvalidation();
      }

      // Atomic manifest switch: old contentVersion stays readable until this
      // exact save succeeds (H04). Also re-verify auth & frozen state inside
      // serial transaction so late-arriving responses NEVER publish or overwrite!
      OfflineChapterManifest? supersededManifest;
      var abortedAtPublish = false;
      await store.serial(() async {
        final freshQ = await queueStore.load();
        final freshTask = freshQ.tasks[taskKey];
        if (!isAuthStillValidSync() ||
            token.isCancelled ||
            _cancelledKeys.contains(taskKey) ||
            (freshTask != null &&
                (freshTask.authFrozen ||
                    freshTask.status == OfflineTaskStatus.waitingAuth ||
                    freshTask.status == OfflineTaskStatus.cancelled))) {
          abortedAtPublish = true;
          return;
        }
        final mSnap = await manifestStore.load();
        final prev = mSnap.manifests[manifest.manifestKey];
        if (prev != null && prev.contentVersion != manifest.contentVersion) {
          supersededManifest = prev;
        }
        final nextManifests = Map<String, OfflineChapterManifest>.from(
          mSnap.manifests,
        )..[manifest.manifestKey] = manifest;
        await manifestStore.save(
          OfflineManifestSnapshot(manifests: nextManifests),
        );
      });
      if (abortedAtPublish) {
        return await abortOnLateInvalidation();
      }

      // Best-effort cleanup of superseded version directory ONLY when idle.
      if (supersededManifest != null) {
        final prevDir = _chapterDirFor(
          vault,
          bookId: supersededManifest!.bookId,
          chapterId: supersededManifest!.chapterId,
          contentVersion: supersededManifest!.contentVersion,
          authScopeKey: supersededManifest!.authScopeKey,
        );
        if (await prevDir.exists() && !MediaCacheBudget.busy(prevDir.path)) {
          try {
            await prevDir.delete(recursive: true);
          } catch (_) {}
        }
      }

      task = task.copyWith(
        status: OfflineTaskStatus.completed,
        verifiedPages: verified,
        failedPageReasons: const {},
        retryCount: retryCount,
        clearLastError: true,
        updatedAt: DateTime.now(),
      );
      await _saveTask(task);

      // Clean temp dir after successful publish.
      try {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      } catch (_) {}

      return task;
    } on RequestCancelledException {
      return (await queueStore.load()).tasks[taskKey] ?? task;
    } on OfflineSimulatedCrashException {
      rethrow;
    } catch (e) {
      if (token.isCancelled || _cancelledKeys.contains(taskKey)) {
        return (await queueStore.load()).tasks[taskKey] ?? task;
      }
      if (!isAuthStillValidSync()) {
        return abortOnLateInvalidation();
      }
      // H08: Never leave task stuck in running on unexpected runtime errors!
      final classified = _classifyResolverError(e);
      task = task.copyWith(
        status: classified.status,
        lastError: classified.message,
        updatedAt: DateTime.now(),
      );
      await _saveTask(task);
      return task;
    } finally {
      MediaCacheBudget.release(tmpDir);
      if (identical(_activeTokens[taskKey], token)) {
        _activeTokens.remove(taskKey);
        _activeTokenSourceByKey.remove(taskKey);
      }
    }
  }

  /// Explicitly confirms authorization for a legacy manifest that lacked an
  /// `accessPolicy` field (`OfflineAccessPolicy.unknown`, H06).
  /// - When [confirmPublic] is true, marks the manifest as `publicContent`.
  /// - When [confirmPublic] is false, binds it to the currently verified active
  ///   account scope of its source (refusing if credentials are missing).
  Future<OfflineChapterManifest> confirmLegacyManifestAccess({
    required String bookId,
    required String chapterId,
    required bool confirmPublic,
  }) => store.serial(() async {
    final mSnap = await manifestStore.load();
    final existing = mSnap.find(bookId, chapterId);
    if (existing == null) {
      throw StateError('未找到离线章节清单');
    }
    if (existing.accessPolicy != OfflineAccessPolicy.unknown) {
      return existing;
    }
    late final OfflineChapterManifest updated;
    if (confirmPublic) {
      updated = existing.copyWith(
        accessPolicy: OfflineAccessPolicy.publicContent,
        authScopeKey: '',
        authFrozen: false,
        clearAuthFrozenReason: true,
      );
    } else {
      final liveSource = sourceLookup(existing.sourceId);
      final decision = OfflineAuthScope.evaluateDownloadAccess(
        source: liveSource,
        cookieStore: cookieStore,
        explicitPolicy: OfflineAccessPolicy.accountScoped,
      );
      if (!decision.isAllowed) {
        throw OfflineAuthDeniedException(decision);
      }
      updated = existing.copyWith(
        accessPolicy: OfflineAccessPolicy.accountScoped,
        authScopeKey: decision.authScopeKey,
        authFrozen: false,
        clearAuthFrozenReason: true,
      );
    }
    final nextMap = Map<String, OfflineChapterManifest>.from(mSnap.manifests)
      ..remove(existing.manifestKey)
      ..[updated.manifestKey] = updated;
    await manifestStore.save(OfflineManifestSnapshot(manifests: nextMap));
    return updated;
  });

  /// Repairs ONLY missing or corrupted pages of a previously downloaded chapter (M3-D, H06).
  /// Strictly enforces explicit offline mode and account/origin authorization BEFORE
  /// any parser or HTTP request, isolates temp/staging by auth scope, and re-verifies
  /// authorization before committing any page or manifest changes.
  Future<OfflineRepairReport> repairChapter({
    required String bookId,
    required String chapterId,
    String? authScopeKey,
    RequestToken? token,
    @visibleForTesting Future<void> Function()? beforeCommitHook,
  }) async {
    if (!await _isNetworkAllowed()) {
      throw OfflineModeBlockedException('当前处于离线模式，已禁止发起修复请求');
    }
    final vault = await store.vaultDirectory();
    final mSnap = await manifestStore.load();
    OfflineChapterManifest? manifest;
    if (authScopeKey != null && authScopeKey.trim().isNotEmpty) {
      manifest = mSnap.find(bookId, chapterId, authScopeKey: authScopeKey);
    } else {
      final candidates = mSnap.findAll(bookId, chapterId);
      if (candidates.length == 1) {
        manifest = candidates.first;
      } else if (candidates.length > 1) {
        // Prefer the manifest authorized under the current active source scope.
        for (final c in candidates) {
          final dec = OfflineAuthScope.evaluateOfflineReadAccess(
            manifest: c,
            source: sourceLookup(c.sourceId),
            cookieStore: cookieStore,
          );
          if (dec.isAllowed) {
            manifest = c;
            break;
          }
        }
        manifest ??= candidates.first;
      }
    }
    if (manifest == null) {
      throw StateError('未找到离线章节清单');
    }

    // H06: Strict pre-flight authorization check BEFORE parser & HTTP!
    OfflineAuthDecision checkRepairAuth() {
      final liveSource = sourceLookup(manifest!.sourceId);
      final readDecision = OfflineAuthScope.evaluateOfflineReadAccess(
        manifest: manifest,
        source: liveSource,
        cookieStore: cookieStore,
      );
      if (!readDecision.isAllowed) return readDecision;

      final dlDecision = OfflineAuthScope.evaluateDownloadAccess(
        source: liveSource,
        cookieStore: cookieStore,
        explicitPolicy: manifest.accessPolicy,
      );
      if (!dlDecision.isAllowed) return dlDecision;

      if (manifest.accessPolicy == OfflineAccessPolicy.accountScoped &&
          manifest.authScopeKey.isNotEmpty &&
          dlDecision.authScopeKey != manifest.authScopeKey) {
        return OfflineAuthDecision(
          status: OfflineAuthDecisionStatus.deniedAccountMismatch,
          reason: '当前登录账号与该离线章节所属账号不一致，已拒绝修复（原文件及清单归属未改变）',
          policy: OfflineAccessPolicy.accountScoped,
          authScopeKey: manifest.authScopeKey,
        );
      }
      return dlDecision;
    }

    final initialAuth = checkRepairAuth();
    if (!initialAuth.isAllowed) {
      throw OfflineAuthDeniedException(initialAuth);
    }

    final integrity = await manifest.verifyFilesOnDisk(vault);
    final toFix = <int>{
      ...integrity.missingPages,
      ...integrity.corruptedPages,
    }.toList()..sort();
    if (toFix.isEmpty) {
      return const OfflineRepairReport(repairedPages: [], failedPages: {});
    }

    final reservePerPage = minFreeSpaceMarginBytes + maxPageBytes;
    Future<String?> spaceError() async {
      final probe = availableSpaceProvider;
      if (probe == null) return null;
      final available = await probe();
      if (available == null) return '暂时无法核验可用存储空间，请检查后重试修复';
      return available - _reservedBytes < reservePerPage
          ? '可用存储空间不足，请清理缓存后重试修复'
          : null;
    }

    final initialSpaceError = await spaceError();
    if (initialSpaceError != null) {
      return OfflineRepairReport(
        repairedPages: const [],
        failedPages: {for (final page in toFix) page: initialSpaceError},
      );
    }

    final authorizationAfterProbe = checkRepairAuth();
    if (!authorizationAfterProbe.isAllowed) {
      throw OfflineAuthDeniedException(authorizationAfterProbe);
    }
    if (!await _isNetworkAllowed()) {
      throw OfflineModeBlockedException('已切换至离线模式，修复已中止');
    }

    final startAuthEpoch = _sourceAuthEpoch(manifest.sourceId);
    final reqToken =
        token ??
        RequestToken(
          timeout: const Duration(seconds: 45),
          groupId: 'source_${manifest.sourceId}',
        );
    final repairSet = _activeRepairTokensBySource.putIfAbsent(
      manifest.sourceId,
      () => <RequestToken>{},
    );
    repairSet.add(reqToken);

    final scopedKey = manifest.accessPolicy == OfflineAccessPolicy.accountScoped
        ? manifest.authScopeKey
        : '';
    final stubTask = OfflineDownloadTask(
      taskKey: OfflineDownloadTask.computeTaskKey(
        bookId: bookId,
        sourceId: manifest.sourceId,
        chapterId: chapterId,
        contentVersion: manifest.contentVersion,
        authScopeKey: scopedKey,
      ),
      bookId: bookId,
      bookTitle: '',
      sourceId: manifest.sourceId,
      chapterId: chapterId,
      chapterTitle: manifest.chapterTitle,
      chapterUrl: manifest.chapterUrl,
      chapterKey: manifest.chapterKey,
      contentVersion: manifest.contentVersion,
      accessPolicy: manifest.accessPolicy,
      authScopeKey: scopedKey,
      updatedAt: DateTime.now(),
    );

    final tmpDir = _tempDirFor(
      vault,
      '${stubTask.taskKey}_repair',
      authScopeKey: scopedKey,
    );
    final stageDir = Directory(p.join(tmpDir.path, 'stage'));
    final finalDir = _resolveExistingOrTargetFinalDir(vault, manifest);
    await tmpDir.create(recursive: true);
    await stageDir.create(recursive: true);
    MediaCacheBudget.track(tmpDir);

    final repaired = <int>[];
    final failed = <int, String>{};
    final stagedRecords = <int, OfflinePageRecord>{};
    var stagedBytes = 0;

    try {
      final images = await pageListResolver(stubTask, reqToken);
      if (reqToken.isCancelled ||
          _sourceAuthEpoch(manifest.sourceId) != startAuthEpoch) {
        throw OfflineAuthDeniedException(
          const OfflineAuthDecision(
            status: OfflineAuthDecisionStatus.deniedAccountMismatch,
            reason: '修复期间账号或书源会话已变更，已中止并拒绝写回',
            policy: OfflineAccessPolicy.accountScoped,
          ),
        );
      }
      final midAuth = checkRepairAuth();
      if (!midAuth.isAllowed) {
        throw OfflineAuthDeniedException(midAuth);
      }

      for (final idx in toFix) {
        if (!await _isNetworkAllowed()) {
          throw OfflineModeBlockedException('已切换至离线模式，修复已中止');
        }
        if (reqToken.isCancelled ||
            _sourceAuthEpoch(manifest.sourceId) != startAuthEpoch) {
          throw OfflineAuthDeniedException(
            const OfflineAuthDecision(
              status: OfflineAuthDecisionStatus.deniedAccountMismatch,
              reason: '修复期间账号或书源会话已变更，已中止并拒绝写回',
              policy: OfflineAccessPolicy.accountScoped,
            ),
          );
        }
        final pageAuth = checkRepairAuth();
        if (!pageAuth.isAllowed) {
          throw OfflineAuthDeniedException(pageAuth);
        }
        if (idx < 0 || idx >= images.length) {
          failed[idx] = '页码超出目录范围';
          continue;
        }
        // Download into isolated stageDir first so finalDir stays untouched if
        // account switches or logs out before commit!
        final pageSpaceError = await spaceError();
        if (pageSpaceError != null) {
          failed[idx] = pageSpaceError;
          continue;
        }
        _reservedBytes += reservePerPage;
        late final _SinglePageDownloadResult res;
        try {
          res = await _downloadSinglePage(
            task: stubTask,
            pageIndex: idx,
            image: images[idx],
            vault: vault,
            tmpDir: tmpDir,
            finalDir: stageDir,
            token: reqToken,
          );
        } finally {
          _reservedBytes -= reservePerPage;
        }
        if (res.record != null) {
          stagedBytes += res.record!.sizeBytes;
          _reservedBytes += res.record!.sizeBytes;
          stagedRecords[idx] = res.record!;
        } else {
          failed[idx] = res.error ?? '修复失败';
        }
      }

      if (beforeCommitHook != null) {
        await beforeCommitHook();
      }

      // Atomic pre-commit authorization re-verification inside store.serial!
      await store.serial(() async {
        if (!await _isNetworkAllowed()) {
          throw OfflineModeBlockedException('提交前已进入离线模式，已取消写回');
        }
        if (reqToken.isCancelled ||
            _sourceAuthEpoch(manifest!.sourceId) != startAuthEpoch) {
          throw OfflineAuthDeniedException(
            const OfflineAuthDecision(
              status: OfflineAuthDecisionStatus.deniedAccountMismatch,
              reason: '提交修复前检测到账号切换或会话失效，已拒绝写回（原文件与清单归属不变）',
              policy: OfflineAccessPolicy.accountScoped,
            ),
          );
        }
        final preCommitAuth = checkRepairAuth();
        if (!preCommitAuth.isAllowed) {
          throw OfflineAuthDeniedException(preCommitAuth);
        }

        final freshM = await manifestStore.load();
        final latestManifest = freshM.manifests[manifest!.manifestKey];
        if (latestManifest == null ||
            latestManifest.authScopeKey != manifest.authScopeKey ||
            latestManifest.accessPolicy != manifest.accessPolicy) {
          throw OfflineAuthDeniedException(
            const OfflineAuthDecision(
              status: OfflineAuthDecisionStatus.deniedAccountMismatch,
              reason: '离线清单归属已变更，已拒绝提交修复结果',
              policy: OfflineAccessPolicy.accountScoped,
            ),
          );
        }

        await finalDir.create(recursive: true);
        final updatedPages = List<OfflinePageRecord>.from(latestManifest.pages);
        for (final entry in stagedRecords.entries) {
          final idx = entry.key;
          final rec = entry.value;
          final stagedAbs = _safeResolve(vault, rec.relativePath);
          if (stagedAbs == null) continue;
          final stagedFile = File(stagedAbs);
          if (!await stagedFile.exists()) continue;
          final destName = p.basename(stagedAbs);
          final destPath = p.join(finalDir.path, destName);
          if (await File(destPath).exists()) {
            await File(destPath).delete();
          }
          await stagedFile.rename(destPath);
          final relPath = p
              .relative(destPath, from: vault.path)
              .replaceAll('\\', '/');
          final promoted = OfflinePageRecord(
            pageIndex: rec.pageIndex,
            relativePath: relPath,
            sizeBytes: rec.sizeBytes,
            sha256Hex: rec.sha256Hex,
            mimeType: rec.mimeType,
            etag: rec.etag,
            verified: rec.verified,
          );
          final slot = updatedPages.indexWhere((p) => p.pageIndex == idx);
          if (slot >= 0) {
            updatedPages[slot] = promoted;
          } else {
            updatedPages.add(promoted);
          }
          repaired.add(idx);
        }
        repaired.sort();
        updatedPages.sort((a, b) => a.pageIndex.compareTo(b.pageIndex));
        final nextTotalBytes = updatedPages.fold<int>(
          0,
          (sum, item) => sum + item.sizeBytes,
        );
        final candidateManifest = latestManifest.copyWith(
          pages: updatedPages,
          totalBytes: nextTotalBytes,
        );
        final postIntegrity = await candidateManifest.verifyFilesOnDisk(vault);
        final nextManifest = candidateManifest.copyWith(
          completed: postIntegrity.isHealthy,
          integrityState: postIntegrity.integrityState,
        );
        final nextMap = Map<String, OfflineChapterManifest>.from(
          freshM.manifests,
        )..[latestManifest.manifestKey] = nextManifest;
        await manifestStore.save(OfflineManifestSnapshot(manifests: nextMap));

        // Sync queue task status cleanly when repair restores 100% integrity (H05).
        final freshQ = await queueStore.load();
        var qDirty = false;
        final nextQ = Map<String, OfflineDownloadTask>.from(freshQ.tasks);
        freshQ.tasks.forEach((tk, t) {
          if (t.bookId == bookId &&
              t.chapterId == chapterId &&
              t.contentVersion == latestManifest.contentVersion &&
              t.authScopeKey == latestManifest.authScopeKey) {
            qDirty = true;
            nextQ[tk] = t.copyWith(
              status: postIntegrity.isHealthy
                  ? OfflineTaskStatus.completed
                  : OfflineTaskStatus.failed,
              verifiedPages: {
                for (final pg in updatedPages)
                  if (postIntegrity.healthyPages.contains(pg.pageIndex))
                    pg.pageIndex: pg,
              },
              failedPageReasons: failed,
              clearLastError: postIntegrity.isHealthy,
              lastError: postIntegrity.isHealthy ? null : '仍有部分页修复失败',
              updatedAt: DateTime.now(),
            );
          }
        });
        if (qDirty) {
          await queueStore.save(OfflineQueueSnapshot(tasks: nextQ));
        }
      });
      return OfflineRepairReport(repairedPages: repaired, failedPages: failed);
    } finally {
      _reservedBytes -= stagedBytes;
      repairSet.remove(reqToken);
      if (repairSet.isEmpty) {
        _activeRepairTokensBySource.remove(manifest.sourceId);
      }
      MediaCacheBudget.release(tmpDir);
      try {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  Directory _resolveExistingOrTargetFinalDir(
    Directory vault,
    OfflineChapterManifest manifest,
  ) {
    for (final pg in manifest.pages) {
      final abs = _safeResolve(vault, pg.relativePath);
      if (abs != null) {
        final parent = File(abs).parent;
        if (parent.existsSync()) return parent;
      }
    }
    return _chapterDirFor(
      vault,
      bookId: manifest.bookId,
      chapterId: manifest.chapterId,
      contentVersion: manifest.contentVersion,
      authScopeKey: manifest.authScopeKey,
    );
  }

  /// Removes a single offline chapter's owned files and manifest without
  /// touching book originals, covers, indexes, symlinks, shared pages, or
  /// actively used files (B02).
  Future<int> deleteOfflineChapter(String bookId, String chapterId) async {
    final report = await deleteOfflineChapterDetailed(bookId, chapterId);
    return report.reclaimedBytes;
  }

  /// Detailed B02-safe chapter cleanup returning reclaimed bytes and any
  /// rejected/in-use/shared anomalous paths.
  Future<OfflineDeleteReport> deleteOfflineChapterDetailed(
    String bookId,
    String chapterId, {
    String? authScopeKey,
  }) => store.serial(() async {
    final vault = await store.vaultDirectory();
    final mSnap = await manifestStore.load();
    final manifest = mSnap.find(bookId, chapterId, authScopeKey: authScopeKey);
    final key = manifest?.manifestKey ?? '$bookId|$chapterId';
    var reclaimed = 0;
    var deletedFiles = 0;
    final rejectedPaths = <String>[];
    final skippedInUsePaths = <String>[];
    final skippedSharedPaths = <String>[];

    // Cancel any active queue task for this chapter first.
    final qSnap = await queueStore.load();
    final nextTasks = Map<String, OfflineDownloadTask>.from(qSnap.tasks);
    final matchingTasks = qSnap.tasks.values
        .where(
          (t) =>
              t.bookId == bookId &&
              t.chapterId == chapterId &&
              (authScopeKey == null || t.authScopeKey == authScopeKey),
        )
        .toList();
    for (final t in matchingTasks) {
      final tk = t.taskKey;
      _cancelledKeys.add(tk);
      _activeTokens.remove(tk)?.cancel(reason: 'chapter_deleted');
      _activeTokenSourceByKey.remove(tk);
      final tmp = _tempDirFor(vault, tk, authScopeKey: t.authScopeKey);
      var retained = false;
      if (await tmp.exists()) {
        if (MediaCacheBudget.busy(tmp.path) ||
            _resolveStrictOfflinePath(
                  vault,
                  p.relative(tmp.path, from: vault.path),
                ) ==
                null) {
          skippedInUsePaths.add(p.relative(tmp.path, from: vault.path));
          retained = true;
        } else {
          try {
            var bytes = 0;
            var files = 0;
            await for (final entry in tmp.list(
              recursive: true,
              followLinks: false,
            )) {
              if (entry is File) {
                bytes += await entry.length();
                files++;
              }
            }
            await tmp.delete(recursive: true);
            reclaimed += bytes;
            deletedFiles += files;
          } on FileSystemException {
            rejectedPaths.add(
              'delete_failed:${p.relative(tmp.path, from: vault.path)}',
            );
            retained = true;
          }
        }
      }
      if (retained) {
        nextTasks[tk] = t.copyWith(
          status: OfflineTaskStatus.cancelled,
          updatedAt: DateTime.now(),
        );
      } else {
        nextTasks.remove(tk);
      }
    }
    if (matchingTasks.isNotEmpty) {
      await queueStore.save(OfflineQueueSnapshot(tasks: nextTasks));
    }

    if (manifest != null) {
      // Collect protected canonical paths:
      // 1. All library originals & covers (NEVER touch!)
      final protectedOriginals = <String>{};
      try {
        final books = await store.loadBooks();
        for (final b in books) {
          for (final raw in [b.filePath, b.coverPath]) {
            if (raw == null || raw.trim().isEmpty) continue;
            protectedOriginals.add(p.canonicalize(raw));
          }
        }
      } catch (_) {
        return const OfflineDeleteReport(
          reclaimedBytes: 0,
          deletedFiles: 0,
          rejectedPaths: ['无法读取书库，已停止清理'],
        );
      }

      // 2. All pages referenced by OTHER manifests or OTHER queue tasks.
      final sharedCanonicalPaths = <String>{};
      for (final entry in mSnap.manifests.entries) {
        if (entry.key == key) continue;
        for (final otherPage in entry.value.pages) {
          final abs = _resolveStrictOfflinePath(vault, otherPage.relativePath);
          if (abs != null) sharedCanonicalPaths.add(p.canonicalize(abs));
        }
      }
      for (final otherTask in nextTasks.values) {
        for (final vp in otherTask.verifiedPages.values) {
          final abs = _resolveStrictOfflinePath(vault, vp.relativePath);
          if (abs != null) sharedCanonicalPaths.add(p.canonicalize(abs));
        }
      }

      // Compute allowed owned chapter directories (scoped hash dir + unscoped + legacy sanitized dir).
      final ownedDirs = <String>{
        p.canonicalize(
          _chapterDirFor(
            vault,
            bookId: manifest.bookId,
            chapterId: manifest.chapterId,
            contentVersion: manifest.contentVersion,
            authScopeKey: manifest.authScopeKey,
          ).path,
        ),
        if (manifest.authScopeKey.isNotEmpty)
          p.canonicalize(
            _chapterDirFor(
              vault,
              bookId: manifest.bookId,
              chapterId: manifest.chapterId,
              contentVersion: manifest.contentVersion,
            ).path,
          ),
        p.canonicalize(
          _legacyChapterDirFor(
            vault,
            bookId: manifest.bookId,
            chapterId: manifest.chapterId,
            contentVersion: manifest.contentVersion,
          ).path,
        ),
      };

      for (final page in manifest.pages) {
        final check = _resolveOwnedDeletableFile(
          vault: vault,
          relativePath: page.relativePath,
          ownedChapterDirs: ownedDirs,
          protectedOriginals: protectedOriginals,
          sharedPaths: sharedCanonicalPaths,
        );
        switch (check.status) {
          case _OfflinePathCheckStatus.allowed:
            final f = File(check.resolvedPath!);
            try {
              if (await f.exists()) {
                final length = await f.length();
                await f.delete();
                reclaimed += length;
                deletedFiles++;
              }
            } on FileSystemException {
              rejectedPaths.add('delete_failed:${page.relativePath}');
            }
          case _OfflinePathCheckStatus.shared:
            skippedSharedPaths.add(page.relativePath);
            rejectedPaths.add('shared:${page.relativePath}');
          case _OfflinePathCheckStatus.inUse:
            skippedInUsePaths.add(page.relativePath);
            rejectedPaths.add('in_use:${page.relativePath}');
          case _OfflinePathCheckStatus.rejected:
            rejectedPaths.add('${check.reason}:${page.relativePath}');
        }
      }

      // Remove empty owned chapter directory if no files remain.
      for (final dirPath in ownedDirs) {
        final d = Directory(dirPath);
        if (await d.exists() && !MediaCacheBudget.busy(d.path)) {
          try {
            if (await d.list().isEmpty) {
              await d.delete();
            }
          } catch (_) {}
        }
      }

      final nextManifests = Map<String, OfflineChapterManifest>.from(
        mSnap.manifests,
      );
      if (rejectedPaths.isEmpty) {
        nextManifests.remove(key);
      } else if (deletedFiles > 0) {
        nextManifests[key] = manifest.copyWith(
          completed: false,
          integrityState: OfflineIntegrityState.partial,
        );
      }
      await manifestStore.save(
        OfflineManifestSnapshot(manifests: nextManifests),
      );
    }
    return OfflineDeleteReport(
      reclaimedBytes: reclaimed,
      deletedFiles: deletedFiles,
      rejectedPaths: List<String>.unmodifiable(rejectedPaths),
      skippedInUsePaths: List<String>.unmodifiable(skippedInUsePaths),
      skippedSharedPaths: List<String>.unmodifiable(skippedSharedPaths),
    );
  });

  /// Previews exact offline chapters, owned bytes, and idle temporary staging
  /// bytes for [bookId] before per-book cleanup (M03).
  Future<OfflineBookCleanupPreview> previewBookCleanup(String bookId) async {
    final vault = await store.vaultDirectory();
    final mSnap = await manifestStore.load();
    final qSnap = await queueStore.load();
    final bookManifests = mSnap.manifests.values
        .where((m) => m.bookId == bookId)
        .toList(growable: false);
    final bookTasks = qSnap.tasks.values
        .where((t) => t.bookId == bookId)
        .toList(growable: false);

    var ownedBytes = 0;
    for (final m in bookManifests) {
      for (final pg in m.pages) {
        final abs = _resolveStrictOfflinePath(vault, pg.relativePath);
        if (abs != null) {
          final f = File(abs);
          if (await f.exists()) {
            ownedBytes += await f.length();
          }
        }
      }
    }

    var activeCount = 0;
    var tempBytes = 0;
    for (final t in bookTasks) {
      if (t.status == OfflineTaskStatus.running ||
          t.status == OfflineTaskStatus.queued) {
        activeCount++;
      }
      final tmpDir = _tempDirFor(
        vault,
        t.taskKey,
        authScopeKey: t.authScopeKey,
      );
      if (await tmpDir.exists()) {
        try {
          await for (final e in tmpDir.list(
            recursive: true,
            followLinks: false,
          )) {
            if (e is File) tempBytes += await e.length();
          }
        } catch (_) {}
      }
    }

    final title = bookTasks.isNotEmpty
        ? bookTasks.first.bookTitle
        : (bookManifests.isNotEmpty
              ? bookManifests.first.chapterTitle
              : bookId);

    return OfflineBookCleanupPreview(
      bookId: bookId,
      bookTitle: title,
      chapterCount: bookManifests.length,
      estimatedBytes: ownedBytes,
      activeTaskCount: activeCount,
      tempBytes: tempBytes,
    );
  }

  /// Removes all offline chapters and tasks belonging ONLY to [bookId],
  /// returning exact reclaimed bytes and any B02 anomaly reports, without
  /// touching original books or any other book's concurrent downloads (M03).
  Future<OfflineDeleteReport> deleteOfflineBookDetailed(
    String bookId,
  ) => store.serial(() async {
    final vault = await store.vaultDirectory();
    final mSnap = await manifestStore.load();
    final qSnap = await queueStore.load();
    final chapters = mSnap.manifests.values
        .where((m) => m.bookId == bookId)
        .toList(growable: false);
    var reclaimed = 0;
    var deletedFiles = 0;
    final rejected = <String>[];
    final skippedInUse = <String>[];
    final skippedShared = <String>[];

    for (final chapter in chapters) {
      final rep = await deleteOfflineChapterDetailed(
        bookId,
        chapter.chapterId,
        authScopeKey: chapter.authScopeKey,
      );
      reclaimed += rep.reclaimedBytes;
      deletedFiles += rep.deletedFiles;
      rejected.addAll(rep.rejectedPaths);
      skippedInUse.addAll(rep.skippedInUsePaths);
      skippedShared.addAll(rep.skippedSharedPaths);
    }

    final handled = chapters.map((m) => (m.chapterId, m.authScopeKey)).toSet();
    for (final task in qSnap.tasks.values.where((t) => t.bookId == bookId)) {
      if (!handled.add((task.chapterId, task.authScopeKey))) continue;
      final rep = await deleteOfflineChapterDetailed(
        bookId,
        task.chapterId,
        authScopeKey: task.authScopeKey,
      );
      reclaimed += rep.reclaimedBytes;
      deletedFiles += rep.deletedFiles;
      rejected.addAll(rep.rejectedPaths);
      skippedInUse.addAll(rep.skippedInUsePaths);
      skippedShared.addAll(rep.skippedSharedPaths);
    }

    // Remove empty owned book directory under vault/offline/<bookHash> safely.
    final bookDir = Directory(p.join(vault.path, 'offline', _dirKey(bookId)));
    if (await bookDir.exists() && !MediaCacheBudget.busy(bookDir.path)) {
      try {
        if (await bookDir.list().isEmpty) {
          await bookDir.delete();
        }
      } catch (_) {}
    }

    return OfflineDeleteReport(
      reclaimedBytes: reclaimed,
      deletedFiles: deletedFiles,
      rejectedPaths: List<String>.unmodifiable(rejected),
      skippedInUsePaths: List<String>.unmodifiable(skippedInUse),
      skippedSharedPaths: List<String>.unmodifiable(skippedShared),
    );
  });

  /// Removes all offline chapters belonging to [bookId] without touching the book itself.
  Future<int> deleteOfflineBook(String bookId) async {
    final rep = await deleteOfflineBookDetailed(bookId);
    return rep.reclaimedBytes;
  }

  /// Freezes in-flight tasks & repairs for [sourceId] when credentials change,
  /// logout occurs, or source is disabled (B01, H06). Never deletes completed
  /// offline files and never affects unrelated sources/accounts.
  Future<void> freezeTasksForSource(
    String sourceId, {
    required String reason,
  }) async {
    // Synchronously bump epoch & cancel all active download/repair tokens FIRST
    // so late-arriving responses are rejected immediately even before serial IO!
    _sourceAuthEpochs[sourceId] = _sourceAuthEpoch(sourceId) + 1;
    final activeKeys = _activeTokenSourceByKey.entries
        .where((e) => e.value == sourceId)
        .map((e) => e.key)
        .toList(growable: false);
    for (final k in activeKeys) {
      _activeTokens.remove(k)?.cancel(reason: 'auth_frozen');
      _activeTokenSourceByKey.remove(k);
    }
    final repairTokens = _activeRepairTokensBySource.remove(sourceId);
    if (repairTokens != null) {
      for (final rt in repairTokens) {
        rt.cancel(reason: 'auth_frozen');
      }
    }

    await store.serial(() async {
      final qSnap = await queueStore.load();
      var qChanged = false;
      final nextQ = <String, OfflineDownloadTask>{};
      qSnap.tasks.forEach((k, t) {
        if (t.sourceId == sourceId &&
            t.status != OfflineTaskStatus.completed &&
            t.status != OfflineTaskStatus.cancelled) {
          _activeTokens.remove(k)?.cancel(reason: 'auth_frozen');
          _activeTokenSourceByKey.remove(k);
          qChanged = true;
          final frozenTask = t.copyWith(
            status: OfflineTaskStatus.waitingAuth,
            authFrozen: true,
            authFrozenReason: reason,
            lastError: reason,
            updatedAt: DateTime.now(),
          );
          nextQ[k] = frozenTask;
          _emitTaskChanged(frozenTask);
        } else {
          nextQ[k] = t;
        }
      });
      if (qChanged) {
        await queueStore.save(OfflineQueueSnapshot(tasks: nextQ));
      }
    });
  }

  /// Rebinds references after a confirmed source migration while enforcing strict
  /// account/origin isolation for restricted content (H06):
  /// - Public manifests safely migrate `sourceId` to [toSource.id].
  /// - Account-scoped manifests with a different origin or account are NEVER
  ///   reassigned to [toSource] and NEVER deleted; they stay under original
  ///   `sourceId`/`authScopeKey` with `authFrozen: true`.
  /// - Active/restricted queue tasks are cancelled and frozen in `waitingAuth`.
  Future<void> migrateSourceReferences(
    String fromSourceId,
    BookSource toSource,
  ) => store.serial(() async {
    final toScopeKey =
        OfflineAuthScope.hasActiveCredentials(toSource, cookieStore)
        ? OfflineAuthScope.computeScopeKey(toSource, cookieStore)
        : '';

    final mSnap = await manifestStore.load();
    var mChanged = false;
    final nextM = <String, OfflineChapterManifest>{};
    mSnap.manifests.forEach((k, m) {
      if (m.sourceId != fromSourceId) {
        nextM[k] = m;
        return;
      }
      if (m.accessPolicy == OfflineAccessPolicy.publicContent) {
        mChanged = true;
        nextM[k] = m.copyWith(sourceId: toSource.id);
      } else if (m.accessPolicy == OfflineAccessPolicy.accountScoped &&
          m.authScopeKey.isNotEmpty &&
          toScopeKey == m.authScopeKey &&
          toSource.enabled) {
        mChanged = true;
        nextM[k] = m.copyWith(
          sourceId: toSource.id,
          authFrozen: false,
          clearAuthFrozenReason: true,
        );
      } else {
        // Different origin/account or logged out: NEVER reassign ownership to
        // new account/source and NEVER delete original account's offline files!
        mChanged = true;
        nextM[k] = m.copyWith(
          authFrozen: true,
          authFrozenReason: '书源已跨域或更换账号重绑，原账号离线成品已冻结保护，不会归属新账号（原文件未删除）',
        );
      }
    });
    if (mChanged) {
      await manifestStore.save(OfflineManifestSnapshot(manifests: nextM));
    }

    final qSnap = await queueStore.load();
    var qChanged = false;
    final nextQ = <String, OfflineDownloadTask>{};
    qSnap.tasks.forEach((k, t) {
      if (t.sourceId != fromSourceId) {
        nextQ[k] = t;
        return;
      }
      _activeTokens.remove(k)?.cancel(reason: 'source_migrated');
      if (t.accessPolicy == OfflineAccessPolicy.publicContent) {
        qChanged = true;
        nextQ[k] = t.copyWith(
          sourceId: toSource.id,
          status: t.status.isActive ? OfflineTaskStatus.waitingAuth : t.status,
          lastError: t.status.isActive ? '书源已重绑，请确认后继续下载' : t.lastError,
        );
      } else {
        // Account-scoped task: freeze without reassigning to new account!
        qChanged = true;
        const reason = '书源或账号作用域已变更，旧账号下载任务已冻结，不会以新账号继续';
        nextQ[k] = t.copyWith(
          status: t.status == OfflineTaskStatus.completed
              ? t.status
              : OfflineTaskStatus.waitingAuth,
          authFrozen: true,
          authFrozenReason: reason,
          lastError: t.status == OfflineTaskStatus.completed
              ? t.lastError
              : reason,
          updatedAt: DateTime.now(),
        );
      }
    });
    if (qChanged) {
      await queueStore.save(OfflineQueueSnapshot(tasks: nextQ));
    }
  });

  Future<({int chapterCount, int bytes})> countImpactBySources(
    Set<String> sourceIds,
  ) async {
    final mSnap = await manifestStore.load();
    var count = 0;
    var bytes = 0;
    for (final m in mSnap.manifests.values) {
      if (m.completed && sourceIds.contains(m.sourceId)) {
        count++;
        bytes += m.totalBytes;
      }
    }
    return (chapterCount: count, bytes: bytes);
  }

  Future<void> _writePartialForCrashSimulation({
    required MangaImage image,
    required BookSource? source,
    required File partFile,
    required RequestToken token,
  }) async {
    final resolved = ImageRequestHeaders.resolve(
      imageUrl: image.url,
      source: source,
      perImageHeaders: image.headers,
      cookieStore: cookieStore,
      globalDefaultUserAgent: _globalUa?.call() ?? '',
    );
    final req = http.Request('GET', Uri.parse(resolved.url))
      ..headers.addAll(resolved.headers);
    final resp = await http.Response.fromStream(await _http.send(req));
    final half = (resp.bodyBytes.length ~/ 2).clamp(1, resp.bodyBytes.length);
    await partFile.writeAsBytes(resp.bodyBytes.sublist(0, half), flush: true);
    final etag = resp.headers['etag'];
    final lastMod = resp.headers['last-modified'];
    if (etag != null && etag.isNotEmpty) {
      await File('${partFile.path}.etag').writeAsString(etag, flush: true);
    }
    await _writePartMeta(
      File('${partFile.path}.meta.json'),
      etag: etag,
      lastModified: lastMod,
      totalLength: resp.bodyBytes.length,
    );
  }

  Future<_SinglePageDownloadResult> _downloadSinglePage({
    required OfflineDownloadTask task,
    required int pageIndex,
    required MangaImage image,
    required Directory vault,
    required Directory tmpDir,
    required Directory finalDir,
    required RequestToken token,
  }) async {
    final source = sourceLookup(task.sourceId);
    final resolved = ImageRequestHeaders.resolve(
      imageUrl: image.url,
      source: source,
      perImageHeaders: image.headers,
      cookieStore: cookieStore,
      globalDefaultUserAgent: _globalUa?.call() ?? '',
    );

    final partFile = File(p.join(tmpDir.path, 'p${_pad(pageIndex)}.part'));
    final etagFile = File('${partFile.path}.etag');
    final metaFile = File('${partFile.path}.meta.json');

    Future<void> discardPartial() async {
      for (final f in [partFile, etagFile, metaFile]) {
        try {
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }

    var attempts = 0;
    while (true) {
      attempts++;
      try {
        final result = await _scheduler.run<_SinglePageDownloadResult>(
          sourceId: task.sourceId.isEmpty ? '_offline' : task.sourceId,
          priority: RequestPriority.background,
          rateLimited: source?.rateLimitDownload ?? false,
          token: token,
          action: () async {
            var existingPartLen = await partFile.exists()
                ? await partFile.length()
                : 0;
            final meta = await _readPartMeta(
              metaFile,
              legacyEtagFile: etagFile,
            );
            final validator = meta.strongValidator;

            // H07: Only send Range + If-Range when we have a reliable strong
            // validator on disk! Without a validator, discard unverified partial
            // bytes for THIS single page only and fetch cleanly from byte 0.
            var sentRange = false;
            if (existingPartLen > 0 && validator == null) {
              await discardPartial();
              existingPartLen = 0;
            }

            var currentUri = Uri.parse(resolved.url);
            var strippedByRedirect = false;
            late http.StreamedResponse streamed;
            const maxRedirects = 6;
            for (var hop = 0; ; hop++) {
              final hopHeaders = resolved.headersForHop(
                currentUri,
                stripCredentials: strippedByRedirect,
              );
              final req =
                  http.AbortableRequest(
                      'GET',
                      currentUri,
                      abortTrigger: token.onCancelled,
                    )
                    ..followRedirects = false
                    ..headers.addAll(hopHeaders);
              if (existingPartLen > 0 && validator != null) {
                req.headers['Range'] = 'bytes=$existingPartLen-';
                req.headers['If-Range'] = validator;
                sentRange = true;
              }

              streamed = await _http
                  .send(req)
                  .timeout(const Duration(seconds: 25));
              final hopCode = streamed.statusCode;
              final location = streamed.headers['location']?.trim();
              final isRedirect =
                  hopCode == 301 ||
                  hopCode == 302 ||
                  hopCode == 303 ||
                  hopCode == 307 ||
                  hopCode == 308;
              if (isRedirect &&
                  location != null &&
                  location.isNotEmpty &&
                  hop < maxRedirects) {
                await streamed.stream.drain<void>();
                final nextUri = currentUri.resolve(location);
                final nextScheme = nextUri.scheme.toLowerCase();
                if (nextScheme != 'http' && nextScheme != 'https') {
                  return _SinglePageDownloadResult.fatal(
                    '不支持的重定向协议：$nextScheme',
                    retriesUsed: attempts - 1,
                  );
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
              break;
            }
            final code = streamed.statusCode;

            if (code == 401 || code == 403) {
              await streamed.stream.drain<void>();
              return _SinglePageDownloadResult.auth(
                'HTTP $code 授权失效，请重新登录',
                retriesUsed: attempts - 1,
              );
            }
            if (code == 416) {
              // H07: Range not satisfiable -> discard ONLY this page's partial
              // and retry cleanly from byte 0!
              await streamed.stream.drain<void>();
              await discardPartial();
              return _SinglePageDownloadResult.retryable(
                'HTTP 416 断点偏移失效，已舍弃残片重新下载该页',
                retriesUsed: attempts - 1,
              );
            }
            if (code == 429 || (code >= 500 && code < 600)) {
              await streamed.stream.drain<void>();
              return _SinglePageDownloadResult.retryable(
                'HTTP $code 服务端限流或异常',
                retriesUsed: attempts - 1,
              );
            }
            if (code != 200 && code != 206) {
              await streamed.stream.drain<void>();
              return _SinglePageDownloadResult.fatal(
                'HTTP $code 下载失败',
                retriesUsed: attempts - 1,
              );
            }

            final respEtag = streamed.headers['etag']?.trim();
            final respLastMod = streamed.headers['last-modified']?.trim();
            final respContentRange = streamed.headers['content-range']?.trim();
            final respContentLen = streamed.contentLength;

            // H08: Reject oversized Content-Length before streaming to disk!
            if (respContentLen != null && respContentLen > maxPageBytes) {
              await streamed.stream.drain<void>();
              await discardPartial();
              return _SinglePageDownloadResult.fatal(
                '单页图片体积超出上限 ($respContentLen > $maxPageBytes)',
                retriesUsed: attempts - 1,
              );
            }

            var appendMode = false;
            int? expectedFinalTotal;
            int? expectedRangeLength;

            if (code == 206) {
              // H07: Strictly verify Content-Range start, end, total AND ETag!
              final parsedRange = _parseContentRange(respContentRange);
              final etagMismatch =
                  meta.etag != null &&
                  meta.etag!.isNotEmpty &&
                  respEtag != null &&
                  respEtag.isNotEmpty &&
                  respEtag != meta.etag;
              final totalMismatch =
                  parsedRange != null &&
                  parsedRange.total != null &&
                  meta.totalLength != null &&
                  parsedRange.total != meta.totalLength;
              if (!sentRange ||
                  existingPartLen <= 0 ||
                  parsedRange == null ||
                  parsedRange.start != existingPartLen ||
                  parsedRange.end < parsedRange.start ||
                  parsedRange.total == null ||
                  parsedRange.end >= parsedRange.total! ||
                  (streamed.contentLength != null &&
                      streamed.contentLength !=
                          parsedRange.end - parsedRange.start + 1) ||
                  etagMismatch ||
                  (meta.lastModified != null &&
                      respLastMod != null &&
                      meta.lastModified != respLastMod) ||
                  totalMismatch) {
                await streamed.stream.drain<void>();
                await discardPartial();
                return _SinglePageDownloadResult.retryable(
                  '206 Content-Range 或版本验证不符，已舍弃残片重下该页',
                  retriesUsed: attempts - 1,
                );
              }
              if (parsedRange.total != null &&
                  parsedRange.total! > maxPageBytes) {
                await streamed.stream.drain<void>();
                await discardPartial();
                return _SinglePageDownloadResult.fatal(
                  '单页图片总大小超出上限 (${parsedRange.total} > $maxPageBytes)',
                  retriesUsed: attempts - 1,
                );
              }
              appendMode = true;
              expectedFinalTotal = parsedRange.total;
              expectedRangeLength = parsedRange.end - parsedRange.start + 1;
            } else {
              // HTTP 200 OK (including If-Range mismatch returning full fresh body):
              // Overwrite .part from byte 0 and persist fresh validator BEFORE streaming body (H07)!
              appendMode = false;
              expectedFinalTotal =
                  (respContentLen != null && respContentLen >= 0)
                  ? respContentLen
                  : null;
              await _writePartMeta(
                metaFile,
                etag: respEtag,
                lastModified: respLastMod,
                totalLength: expectedFinalTotal,
              );
              if (respEtag != null && respEtag.isNotEmpty) {
                await etagFile.writeAsString(respEtag, flush: true);
              } else if (await etagFile.exists()) {
                await etagFile.delete();
              }
            }

            final baseLen = appendMode ? existingPartLen : 0;
            final sink = partFile.openWrite(
              mode: appendMode ? FileMode.append : FileMode.writeOnly,
            );
            var receivedThisHop = 0;
            var exceededMaxBytes = false;
            try {
              await for (final chunk in streamed.stream.timeout(
                chunkIdleTimeout,
              )) {
                if (token.isCancelled) {
                  throw RequestCancelledException(
                    taskId: token.taskId,
                    reason: token.cancelReason,
                  );
                }
                if (baseLen + receivedThisHop + chunk.length > maxPageBytes) {
                  exceededMaxBytes = true;
                  break;
                }
                sink.add(chunk);
                await sink.flush();
                receivedThisHop += chunk.length;
              }
              await sink.flush();
            } finally {
              await sink.close();
            }

            if (exceededMaxBytes) {
              await discardPartial();
              return _SinglePageDownloadResult.fatal(
                '单页图片流体积超出上限（>$maxPageBytes 字节）',
                retriesUsed: attempts - 1,
              );
            }

            if (respContentLen != null &&
                respContentLen >= 0 &&
                receivedThisHop != respContentLen) {
              return _SinglePageDownloadResult.retryable(
                '响应长度不完整 ($receivedThisHop / $respContentLen)',
                retriesUsed: attempts - 1,
              );
            }

            if (expectedRangeLength != null &&
                receivedThisHop != expectedRangeLength) {
              await discardPartial();
              return _SinglePageDownloadResult.retryable(
                '206 区间长度与实际响应不符，已舍弃残片',
                retriesUsed: attempts - 1,
              );
            }
            final finalLen = await partFile.length();
            if (finalLen <= 0) {
              await discardPartial();
              return _SinglePageDownloadResult.fatal(
                '返回空字节，拒绝落盘',
                retriesUsed: attempts - 1,
              );
            }
            if (expectedFinalTotal != null && finalLen != expectedFinalTotal) {
              await discardPartial();
              return _SinglePageDownloadResult.retryable(
                '文件总长度校验不符 ($finalLen / $expectedFinalTotal)',
                retriesUsed: attempts - 1,
              );
            }

            final contentType = (streamed.headers['content-type'] ?? '')
                .toLowerCase();
            final bytes = await partFile.readAsBytes();
            if (contentType.contains('text/html') ||
                !await _canDecodeOfflineImage(bytes)) {
              await discardPartial();
              return _SinglePageDownloadResult.fatal(
                '响应内容非图片格式或无法解码（疑似错误页、截断或伪图片头）',
                retriesUsed: attempts - 1,
              );
            }

            final ext = _extFromBytesOrMime(bytes, contentType);
            final targetFile = File(
              p.join(finalDir.path, 'p${_pad(pageIndex)}.$ext'),
            );
            final hash = await LibraryStore.computeFileSha256(partFile);
            try {
              if (await targetFile.exists()) await targetFile.delete();
              if (fileRenamer != null) {
                await fileRenamer!(partFile, targetFile.path);
              } else {
                await partFile.rename(targetFile.path);
              }
              if (await etagFile.exists()) await etagFile.delete();
              if (await metaFile.exists()) await metaFile.delete();
            } catch (e) {
              return _SinglePageDownloadResult.fatal(
                '写入或重命名失败：$e',
                retriesUsed: attempts - 1,
              );
            }

            final relPath = p.relative(targetFile.path, from: vault.path);
            return _SinglePageDownloadResult.ok(
              OfflinePageRecord(
                pageIndex: pageIndex,
                relativePath: relPath,
                sizeBytes: finalLen,
                sha256Hex: hash,
                mimeType: contentType.isEmpty ? 'image/$ext' : contentType,
                etag: respEtag ?? meta.etag,
                verified: true,
              ),
              retriesUsed: attempts - 1,
            );
          },
        );

        if (!result.shouldRetry || attempts > maxRetriesPerPage) {
          return result;
        }
        await Future<void>.delayed(Duration(milliseconds: 50 * attempts));
      } on RequestCancelledException {
        rethrow;
      } on SocketException catch (e) {
        if (attempts > maxRetriesPerPage) {
          return _SinglePageDownloadResult.networkOffline(
            '网络连接中断，等待网络恢复：$e',
            retriesUsed: attempts - 1,
          );
        }
        await Future<void>.delayed(Duration(milliseconds: 50 * attempts));
      } on HandshakeException catch (e) {
        if (attempts > maxRetriesPerPage) {
          return _SinglePageDownloadResult.networkOffline(
            '网络握手失败，等待网络恢复：$e',
            retriesUsed: attempts - 1,
          );
        }
        await Future<void>.delayed(Duration(milliseconds: 50 * attempts));
      } on TimeoutException catch (e) {
        if (attempts > maxRetriesPerPage) {
          return _SinglePageDownloadResult.fatal(
            '慢流读取超时，已终止：$e',
            retriesUsed: attempts - 1,
          );
        }
        await Future<void>.delayed(Duration(milliseconds: 50 * attempts));
      } on FileSystemException catch (e) {
        final msg = e.toString().toLowerCase();
        if (msg.contains('no space') || msg.contains('disk full')) {
          return _SinglePageDownloadResult.space(
            '磁盘空间不足：$e',
            retriesUsed: attempts - 1,
          );
        }
        if (attempts > maxRetriesPerPage) {
          return _SinglePageDownloadResult.fatal(
            '存储异常：$e',
            retriesUsed: attempts - 1,
          );
        }
      } on http.ClientException catch (e) {
        // Real mid-stream TCP abort/reset lands here (leaving partial bytes + .meta.json intact for Range resume!).
        final msg = e.toString().toLowerCase();
        final isOffline =
            msg.contains('socketexception') ||
            msg.contains('connection refused') ||
            msg.contains('拒绝网络连接') ||
            msg.contains('errno = 1225') ||
            msg.contains('errno = 111') ||
            msg.contains('failed host lookup') ||
            msg.contains('network is unreachable') ||
            msg.contains('no route to host');
        if (attempts > maxRetriesPerPage) {
          return isOffline
              ? _SinglePageDownloadResult.networkOffline(
                  '网络连接不可用，等待网络恢复：$e',
                  retriesUsed: attempts - 1,
                )
              : _SinglePageDownloadResult.fatal(
                  '下载流异常中断：$e',
                  retriesUsed: attempts - 1,
                );
        }
        await Future<void>.delayed(Duration(milliseconds: 50 * attempts));
      } catch (e) {
        if (attempts > maxRetriesPerPage) {
          return _SinglePageDownloadResult.fatal(
            '网络异常：$e',
            retriesUsed: attempts - 1,
          );
        }
        await Future<void>.delayed(Duration(milliseconds: 50 * attempts));
      }
    }
  }

  static ({OfflineTaskStatus status, String message}) _classifyResolverError(
    Object error,
  ) {
    final msg = error.toString().replaceFirst('Exception: ', '');
    final lower = msg.toLowerCase();
    if (error is SocketException ||
        error is HandshakeException ||
        lower.contains('failed host lookup') ||
        lower.contains('network is unreachable') ||
        lower.contains('connection refused') ||
        lower.contains('socketexception') ||
        lower.contains('断网') ||
        lower.contains('offline')) {
      return (
        status: OfflineTaskStatus.waitingNetwork,
        message: '网络不可用，等待网络恢复：$msg',
      );
    }
    if (lower.contains('401') ||
        lower.contains('403') ||
        lower.contains('unauthorized') ||
        lower.contains('授权') ||
        lower.contains('登录')) {
      return (
        status: OfflineTaskStatus.waitingAuth,
        message: '授权失效，请重新登录：$msg',
      );
    }
    if (lower.contains('no space') || lower.contains('disk full')) {
      return (status: OfflineTaskStatus.waitingSpace, message: '可用存储空间不足：$msg');
    }
    return (status: OfflineTaskStatus.failed, message: '取页或下载失败：$msg');
  }

  static List<String> _computeChapterKeyAliases({
    required String chapterKey,
    required String chapterUrl,
    required String chapterTitle,
    List<String> existingAliases = const [],
  }) {
    final set = <String>{
      ...existingAliases.where((e) => e.isNotEmpty),
      if (chapterKey.isNotEmpty) chapterKey,
    };
    if (chapterUrl.trim().isNotEmpty) {
      set.add(sha256.convert(utf8.encode(chapterUrl.trim())).toString());
      final stripped = _stripSensitiveQuery(chapterUrl);
      if (stripped.isNotEmpty) {
        set.add(sha256.convert(utf8.encode(stripped)).toString());
      }
      final canon = SourceIdentity.normalizeChapterUrl(chapterUrl);
      if (canon.isNotEmpty) {
        set.add(sha256.convert(utf8.encode(canon)).toString());
      }
    }
    if (chapterTitle.trim().isNotEmpty) {
      set.add(sha256.convert(utf8.encode(chapterTitle.trim())).toString());
    }
    return set.toList(growable: false);
  }

  static Future<void> _writePartMeta(
    File metaFile, {
    String? etag,
    String? lastModified,
    int? totalLength,
  }) async {
    final payload = <String, dynamic>{
      if (etag != null && etag.isNotEmpty) 'etag': etag,
      if (lastModified != null && lastModified.isNotEmpty)
        'lastModified': lastModified,
      if (totalLength != null && totalLength >= 0) 'totalLength': totalLength,
    };
    await metaFile.writeAsString(jsonEncode(payload), flush: true);
  }

  static Future<_PartResumeMeta> _readPartMeta(
    File metaFile, {
    required File legacyEtagFile,
  }) async {
    String? etag;
    String? lastModified;
    int? totalLength;
    if (await metaFile.exists()) {
      try {
        final raw = jsonDecode(await metaFile.readAsString());
        if (raw is Map) {
          final e = raw['etag']?.toString().trim();
          final lm = raw['lastModified']?.toString().trim();
          final tl = (raw['totalLength'] as num?)?.toInt();
          if (e != null && e.isNotEmpty) etag = e;
          if (lm != null && lm.isNotEmpty) lastModified = lm;
          if (tl != null && tl >= 0) totalLength = tl;
        }
      } catch (_) {}
    }
    if ((etag == null || etag.isEmpty) && await legacyEtagFile.exists()) {
      try {
        final e = (await legacyEtagFile.readAsString()).trim();
        if (e.isNotEmpty) etag = e;
      } catch (_) {}
    }
    return _PartResumeMeta(
      etag: etag,
      lastModified: lastModified,
      totalLength: totalLength,
    );
  }

  static ({int start, int end, int? total})? _parseContentRange(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final m = RegExp(
      r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
      caseSensitive: false,
    ).firstMatch(raw.trim());
    if (m == null) return null;
    final start = int.tryParse(m.group(1)!);
    final end = int.tryParse(m.group(2)!);
    final totalStr = m.group(3)!;
    final total = totalStr == '*' ? null : int.tryParse(totalStr);
    if (start == null || end == null) return null;
    return (start: start, end: end, total: total);
  }

  Future<void> _saveTask(OfflineDownloadTask task) => store.serial(() async {
    final snap = await queueStore.load();
    final previous = snap.tasks[task.taskKey];
    if (previous == null) return;
    if (previous.status == OfflineTaskStatus.cancelled &&
        _cancelledKeys.contains(task.taskKey) &&
        task.status != OfflineTaskStatus.cancelled) {
      return;
    }
    if (previous.authFrozen &&
        !task.authFrozen &&
        task.status != OfflineTaskStatus.cancelled) {
      return;
    }
    final next = Map<String, OfflineDownloadTask>.from(snap.tasks)
      ..[task.taskKey] = task;
    await queueStore.save(OfflineQueueSnapshot(tasks: next));
    _emitTaskChanged(task);
  });

  Directory _tempDirFor(
    Directory vault,
    String taskKey, {
    String authScopeKey = '',
  }) {
    final key = RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(taskKey)
        ? taskKey
        : _dirKey(taskKey);
    final prefix = authScopeKey.isEmpty
        ? '.tmp-'
        : '.tmp-${_dirKey(authScopeKey).substring(0, 10)}-';
    return Directory(p.join(vault.path, 'offline', '$prefix$key'));
  }

  /// Collision-free deterministic chapter storage directory under `vault/offline/`
  /// isolated by [authScopeKey] for account-scoped restricted content (B02, H06).
  Directory _chapterDirFor(
    Directory vault, {
    required String bookId,
    required String chapterId,
    required int contentVersion,
    String authScopeKey = '',
  }) => authScopeKey.isEmpty
      ? Directory(
          p.join(
            vault.path,
            'offline',
            _dirKey(bookId),
            _dirKey(chapterId),
            'v$contentVersion',
          ),
        )
      : Directory(
          p.join(
            vault.path,
            'offline',
            _dirKey(bookId),
            _dirKey(chapterId),
            's_${_dirKey(authScopeKey)}',
            'v$contentVersion',
          ),
        );

  /// Legacy v1.7.0 sanitized directory retained only for read/cleanup compatibility
  /// strictly inside `vault/offline/`.
  Directory _legacyChapterDirFor(
    Directory vault, {
    required String bookId,
    required String chapterId,
    required int contentVersion,
  }) => Directory(
    p.join(
      vault.path,
      'offline',
      _safeSeg(bookId),
      _safeSeg(chapterId),
      'v$contentVersion',
    ),
  );

  @visibleForTesting
  Directory chapterDirectoryForTest(
    Directory vault, {
    required String bookId,
    required String chapterId,
    int contentVersion = 1,
    String authScopeKey = '',
  }) => _chapterDirFor(
    vault,
    bookId: bookId,
    chapterId: chapterId,
    contentVersion: contentVersion,
    authScopeKey: authScopeKey,
  );

  static String _dirKey(String raw) =>
      sha256.convert(utf8.encode(raw)).toString().substring(0, 24);

  static String _pad(int i) => i.toString().padLeft(4, '0');

  static String _safeSeg(String raw) =>
      raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');

  static String _extFromBytesOrMime(Uint8List bytes, String mime) {
    if (bytes.length >= 4 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'jpg';
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46) {
      return 'gif';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45) {
      return 'webp';
    }
    if (mime.contains('jpeg') || mime.contains('jpg')) return 'jpg';
    if (mime.contains('webp')) return 'webp';
    if (mime.contains('gif')) return 'gif';
    return 'png';
  }
}

class _PartResumeMeta {
  const _PartResumeMeta({this.etag, this.lastModified, this.totalLength});

  final String? etag;
  final String? lastModified;
  final int? totalLength;

  String? get strongValidator {
    final e = etag?.trim() ?? '';
    if (e.isNotEmpty && !e.startsWith('W/') && !e.startsWith('w/')) return e;
    final lm = lastModified?.trim() ?? '';
    if (lm.isNotEmpty) return lm;
    return null;
  }
}

class _SinglePageDownloadResult {
  const _SinglePageDownloadResult._({
    this.record,
    this.error,
    this.shouldRetry = false,
    this.authRequired = false,
    this.networkOffline = false,
    this.spaceExhausted = false,
    required this.retriesUsed,
  });

  factory _SinglePageDownloadResult.ok(
    OfflinePageRecord record, {
    required int retriesUsed,
  }) => _SinglePageDownloadResult._(record: record, retriesUsed: retriesUsed);

  factory _SinglePageDownloadResult.auth(
    String error, {
    required int retriesUsed,
  }) => _SinglePageDownloadResult._(
    error: error,
    authRequired: true,
    retriesUsed: retriesUsed,
  );

  factory _SinglePageDownloadResult.networkOffline(
    String error, {
    required int retriesUsed,
  }) => _SinglePageDownloadResult._(
    error: error,
    networkOffline: true,
    retriesUsed: retriesUsed,
  );

  factory _SinglePageDownloadResult.space(
    String error, {
    required int retriesUsed,
  }) => _SinglePageDownloadResult._(
    error: error,
    spaceExhausted: true,
    retriesUsed: retriesUsed,
  );

  factory _SinglePageDownloadResult.retryable(
    String error, {
    required int retriesUsed,
  }) => _SinglePageDownloadResult._(
    error: error,
    shouldRetry: true,
    retriesUsed: retriesUsed,
  );

  factory _SinglePageDownloadResult.fatal(
    String error, {
    required int retriesUsed,
  }) => _SinglePageDownloadResult._(error: error, retriesUsed: retriesUsed);

  final OfflinePageRecord? record;
  final String? error;
  final bool shouldRetry;
  final bool authRequired;
  final bool networkOffline;
  final bool spaceExhausted;
  final int retriesUsed;
}

enum OfflinePageReadStatus { readable, missing, corrupted, accessDenied }

@immutable
class OfflinePageReadResult {
  const OfflinePageReadResult({required this.status, this.bytes, this.message});

  final OfflinePageReadStatus status;
  final Uint8List? bytes;
  final String? message;

  bool get isReadable => status == OfflinePageReadStatus.readable;
}

enum OfflineChapterResolutionKind { matched, missingLocally, legacyFallback }

@immutable
class OfflineChapterResolution {
  const OfflineChapterResolution({
    required this.kind,
    this.chapterIndex,
    this.preservesSavedPosition = false,
  });

  final OfflineChapterResolutionKind kind;
  final int? chapterIndex;
  final bool preservesSavedPosition;
}

/// Strictly local-first offline reader loader. Guarantees ZERO network calls
/// when reading downloaded chapters in offline / airplane mode (M3-C, H06).
class OfflineReaderResolver {
  OfflineReaderResolver(this.store, {this.sourceLookup, this.cookieStore});

  final LibraryStore store;
  final BookSource? Function(String sourceId)? sourceLookup;
  final SourceCookieStore? cookieStore;
  late final OfflineManifestStore _manifestStore = OfflineManifestStore(store);

  Future<List<OfflineChapterManifest>> loadOfflineChapters(
    String bookId, {
    bool includePartial = false,
  }) async {
    final snap = await _manifestStore.load();
    return snap.chaptersForBook(bookId, includePartial: includePartial);
  }

  /// Evaluates H06 read authorization for an offline chapter manifest.
  OfflineAuthDecision checkReadAccess(
    OfflineChapterManifest manifest, {
    BookSource? source,
    SourceCookieStore? cookieStoreOverride,
  }) {
    final effectiveSource = source ?? sourceLookup?.call(manifest.sourceId);
    return OfflineAuthScope.evaluateOfflineReadAccess(
      manifest: manifest,
      source: effectiveSource,
      cookieStore: cookieStoreOverride ?? cookieStore,
    );
  }

  /// Returns only offline chapters for [bookId] that are currently authorized
  /// to read, plus any denied/frozen manifests with explicit reasons (never deletes!).
  Future<
    ({
      List<OfflineChapterManifest> readable,
      Map<String, OfflineAuthDecision> denied,
    })
  >
  loadAuthorizedOfflineChapters(
    String bookId, {
    BookSource? Function(String sourceId)? sourceLookupOverride,
    SourceCookieStore? cookieStoreOverride,
  }) async {
    final all = await loadOfflineChapters(bookId);
    final readable = <OfflineChapterManifest>[];
    final denied = <String, OfflineAuthDecision>{};
    final lookup = sourceLookupOverride ?? sourceLookup;
    final cookies = cookieStoreOverride ?? cookieStore;
    for (final m in all) {
      final decision = OfflineAuthScope.evaluateOfflineReadAccess(
        manifest: m,
        source: lookup?.call(m.sourceId),
        cookieStore: cookies,
      );
      if (decision.isAllowed) {
        readable.add(m);
      } else {
        denied[m.manifestKey] = decision;
      }
    }
    return (readable: readable, denied: denied);
  }

  /// Resolves which offline chapter to open while strictly preventing silent
  /// subset-index jumps when an explicit chapter key or saved bookmark target
  /// is not downloaded locally (H11).
  OfflineChapterResolution resolveOfflineChapterTarget(
    List<OfflineChapterManifest> chapters, {
    String? explicitChapterId,
    String? explicitChapterKey,
    String? savedChapterKey,
    required int fallbackIndex,
    MangaFollowRecord? followRecord,
    Map<String, String> legacyChapterKeys = const <String, String>{},
  }) {
    if (chapters.isEmpty) {
      return const OfflineChapterResolution(
        kind: OfflineChapterResolutionKind.missingLocally,
      );
    }

    final expId = explicitChapterId?.trim() ?? '';
    final expKey = explicitChapterKey?.trim() ?? '';
    final savedKey = savedChapterKey?.trim() ?? '';

    Set<String> expandStrongKeys(String raw) {
      final out = <String>{};
      if (raw.isEmpty) return out;
      out.add(raw);
      final mapped = legacyChapterKeys[raw]?.trim() ?? '';
      if (mapped.isNotEmpty) out.add(mapped);
      if (followRecord != null) {
        for (final tc in [
          ...followRecord.chapters,
          ...followRecord.removedChapters,
        ]) {
          final titleHash = tc.title.trim().isNotEmpty
              ? TrackedChapter.computeKey(tc.title.trim())
              : '';
          if (tc.internalId == raw ||
              tc.sourceChapterId == raw ||
              tc.matchesChapterKey(raw)) {
            out.add(tc.internalId);
            if (tc.sourceChapterId != null && tc.sourceChapterId!.isNotEmpty) {
              out.add(tc.sourceChapterId!);
            }
            for (final lk in tc.legacyKeys) {
              if (lk.isNotEmpty && lk != titleHash) out.add(lk);
            }
            if (tc.url.isNotEmpty) {
              out.add(TrackedChapter.computeKey(tc.url));
              final norm = SourceIdentity.normalizeChapterUrl(tc.url);
              if (norm.isNotEmpty) out.add(TrackedChapter.computeKey(norm));
            }
            for (final a in tc.urlAliases) {
              if (a.isNotEmpty) {
                out.add(TrackedChapter.computeKey(a));
                final norm = SourceIdentity.normalizeChapterUrl(a);
                if (norm.isNotEmpty) out.add(TrackedChapter.computeKey(norm));
              }
            }
          }
        }
      }
      return out;
    }

    int findByKeys(Set<String> strongKeys, String rawKey) {
      if (strongKeys.isEmpty && rawKey.isEmpty) return -1;
      // Pass 1: Strong ID / URL / non-title alias match (never confuses dup titles).
      for (var i = 0; i < chapters.length; i++) {
        final sk = chapters[i].strongLookupKeys;
        for (final k in strongKeys) {
          if (sk.contains(k)) return i;
        }
      }
      // Pass 2: Legacy title-only key fallback ONLY when the raw key itself is
      // a title hash AND matches a UNIQUE chapter (no duplicate titles).
      if (rawKey.isNotEmpty) {
        final titleHits = <int>[];
        for (var i = 0; i < chapters.length; i++) {
          if (chapters[i].titleLookupKey == rawKey) {
            titleHits.add(i);
          }
        }
        if (titleHits.length == 1) {
          if (followRecord != null) {
            final matchingTitleCount =
                [...followRecord.chapters, ...followRecord.removedChapters]
                    .where(
                      (tc) =>
                          TrackedChapter.computeKey(tc.title.trim()) == rawKey,
                    )
                    .length;
            if (matchingTitleCount > 1) return -1;
          }
          return titleHits.single;
        }
      }
      return -1;
    }

    final savedExpanded = expandStrongKeys(savedKey);

    // 1. Explicit target chapter (e.g. tapped from DownloadsSheet or Bookmark).
    if (expId.isNotEmpty || expKey.isNotEmpty) {
      final expExpanded = <String>{
        ...expandStrongKeys(expId),
        ...expandStrongKeys(expKey),
      };
      final idx = findByKeys(expExpanded, expKey.isNotEmpty ? expKey : expId);
      if (idx >= 0) {
        final m = chapters[idx];
        final sameAsSaved = savedExpanded.isNotEmpty
            ? savedExpanded.any(m.strongLookupKeys.contains)
            : (m.orderIndex == fallbackIndex);
        return OfflineChapterResolution(
          kind: OfflineChapterResolutionKind.matched,
          chapterIndex: idx,
          preservesSavedPosition: sameAsSaved,
        );
      }
      // Explicit target is NOT downloaded locally -> NEVER silently jump!
      return const OfflineChapterResolution(
        kind: OfflineChapterResolutionKind.missingLocally,
      );
    }

    // 2. Saved chapter key from reading location or bookmark.
    if (savedKey.isNotEmpty) {
      final idx = findByKeys(savedExpanded, savedKey);
      if (idx >= 0) {
        return OfflineChapterResolution(
          kind: OfflineChapterResolutionKind.matched,
          chapterIndex: idx,
          preservesSavedPosition: true,
        );
      }
      // Saved chapter key is NOT downloaded locally -> NEVER jump to C09!
      return const OfflineChapterResolution(
        kind: OfflineChapterResolutionKind.missingLocally,
      );
    }

    // 3. Truly keyless legacy record (or brand-new first open): safe fallback.
    for (var i = 0; i < chapters.length; i++) {
      if (chapters[i].orderIndex == fallbackIndex) {
        return OfflineChapterResolution(
          kind: OfflineChapterResolutionKind.legacyFallback,
          chapterIndex: i,
          preservesSavedPosition: true,
        );
      }
    }
    final safeIdx = fallbackIndex.clamp(0, chapters.length - 1);
    return OfflineChapterResolution(
      kind: OfflineChapterResolutionKind.legacyFallback,
      chapterIndex: safeIdx,
      preservesSavedPosition: chapters[safeIdx].orderIndex == fallbackIndex,
    );
  }

  int resolveOfflineChapterIndex(
    List<OfflineChapterManifest> chapters, {
    required String? savedChapterKey,
    required int fallbackIndex,
  }) {
    if (chapters.isEmpty) return 0;
    final key = savedChapterKey?.trim() ?? '';
    if (key.isNotEmpty) {
      for (var i = 0; i < chapters.length; i++) {
        if (chapters[i].matchesKey(key)) {
          return i;
        }
      }
    }
    // Also match full-book orderIndex if fallbackIndex corresponds to an exact downloaded chapter!
    for (var i = 0; i < chapters.length; i++) {
      if (chapters[i].orderIndex == fallbackIndex) {
        return i;
      }
    }
    return fallbackIndex.clamp(0, chapters.length - 1);
  }

  Future<OfflinePageReadResult> readOfflinePage(
    OfflineChapterManifest manifest,
    int pageIndex,
  ) async {
    final access = checkReadAccess(manifest);
    if (!access.isAllowed) {
      return OfflinePageReadResult(
        status: OfflinePageReadStatus.accessDenied,
        message: access.reason,
      );
    }
    final page = manifest.pages.cast<OfflinePageRecord?>().firstWhere(
      (p) => p?.pageIndex == pageIndex,
      orElse: () => null,
    );
    if (page == null) {
      return const OfflinePageReadResult(
        status: OfflinePageReadStatus.missing,
        message: '该页未在离线清单中',
      );
    }
    final vault = await store.vaultDirectory();
    final abs = _safeResolve(vault, page.relativePath);
    if (abs == null) {
      return const OfflinePageReadResult(
        status: OfflinePageReadStatus.corrupted,
        message: '离线路径越界或损坏',
      );
    }
    final f = File(abs);
    if (!await f.exists()) {
      return const OfflinePageReadResult(
        status: OfflinePageReadStatus.missing,
        message: '该页离线文件缺失，可跳过或联网修复',
      );
    }
    final len = await f.length();
    if (len <= 0 || (page.sizeBytes > 0 && len != page.sizeBytes)) {
      return const OfflinePageReadResult(
        status: OfflinePageReadStatus.corrupted,
        message: '该页文件长度异常，可跳过或联网修复',
      );
    }
    final bytes = await f.readAsBytes();
    if (bytes.isEmpty || !await _canDecodeOfflineImage(bytes)) {
      return const OfflinePageReadResult(
        status: OfflinePageReadStatus.corrupted,
        message: '该页图片无法解码或已损坏，可跳过或联网修复',
      );
    }
    if (page.sha256Hex.isNotEmpty &&
        sha256.convert(bytes).toString() != page.sha256Hex) {
      return const OfflinePageReadResult(
        status: OfflinePageReadStatus.corrupted,
        message: '该页摘要校验不符，可跳过或联网修复',
      );
    }
    final recheck = checkReadAccess(manifest);
    if (!recheck.isAllowed) {
      return OfflinePageReadResult(
        status: OfflinePageReadStatus.accessDenied,
        message: recheck.reason,
      );
    }
    return OfflinePageReadResult(
      status: OfflinePageReadStatus.readable,
      bytes: bytes,
    );
  }
}

enum _OfflinePathCheckStatus { allowed, shared, inUse, rejected }

class _OfflinePathCheck {
  const _OfflinePathCheck._(this.status, {this.resolvedPath, this.reason = ''});

  final _OfflinePathCheckStatus status;
  final String? resolvedPath;
  final String reason;
}

/// Strictly resolves [relativePath] inside `vault/offline/`, rejecting absolute
/// paths, traversal, and symlinks (B02).
String? _resolveStrictOfflinePath(Directory vaultRoot, String relativePath) {
  final trimmed = relativePath.trim();
  if (trimmed.isEmpty || p.isAbsolute(trimmed)) return null;
  final normalizedRel = trimmed.replaceAll('\\', '/');
  if (normalizedRel.startsWith('/') ||
      normalizedRel.split('/').contains('..') ||
      !(normalizedRel == 'offline' || normalizedRel.startsWith('offline/'))) {
    return null;
  }
  final offlineRoot = p.canonicalize(
    p.join(vaultRoot.absolute.path, 'offline'),
  );
  if (FileSystemEntity.typeSync(offlineRoot, followLinks: false) ==
      FileSystemEntityType.link) {
    return null;
  }
  final candidate = p.canonicalize(p.join(vaultRoot.absolute.path, trimmed));
  if (!p.isWithin(offlineRoot, candidate)) return null;

  // Reject symlinks on the target or any intermediate directory inside offline/.
  final relWithinOffline = p.relative(candidate, from: offlineRoot);
  var cur = offlineRoot;
  for (final seg in p.split(relWithinOffline)) {
    cur = p.join(cur, seg);
    if (FileSystemEntity.typeSync(cur, followLinks: false) ==
        FileSystemEntityType.link) {
      return null;
    }
  }
  if (File(candidate).existsSync()) {
    try {
      final realOffline = Directory(offlineRoot).resolveSymbolicLinksSync();
      final realTarget = File(candidate).resolveSymbolicLinksSync();
      if (!p.isWithin(realOffline, realTarget)) return null;
    } catch (_) {
      return null;
    }
  }
  return candidate;
}

_OfflinePathCheck _resolveOwnedDeletableFile({
  required Directory vault,
  required String relativePath,
  required Set<String> ownedChapterDirs,
  required Set<String> protectedOriginals,
  required Set<String> sharedPaths,
}) {
  final candidate = _resolveStrictOfflinePath(vault, relativePath);
  if (candidate == null) {
    return const _OfflinePathCheck._(
      _OfflinePathCheckStatus.rejected,
      reason: 'outside_offline_or_symlink',
    );
  }
  final canon = p.canonicalize(candidate);
  if (protectedOriginals.contains(canon)) {
    return const _OfflinePathCheck._(
      _OfflinePathCheckStatus.rejected,
      reason: 'protected_original',
    );
  }
  if (sharedPaths.contains(canon)) {
    return const _OfflinePathCheck._(
      _OfflinePathCheckStatus.shared,
      reason: 'referenced_by_other',
    );
  }
  if (MediaCacheBudget.busy(canon)) {
    return const _OfflinePathCheck._(
      _OfflinePathCheckStatus.inUse,
      reason: 'in_use',
    );
  }
  // Enforce that the file lies inside this chapter's own directory!
  final owned = ownedChapterDirs.any((dir) => p.isWithin(dir, canon));
  if (!owned) {
    return const _OfflinePathCheck._(
      _OfflinePathCheckStatus.rejected,
      reason: 'not_owned_by_chapter',
    );
  }
  return _OfflinePathCheck._(
    _OfflinePathCheckStatus.allowed,
    resolvedPath: canon,
  );
}

Future<bool> _canDecodeOfflineImage(Uint8List bytes) async {
  if (!MediaFormatUtils.isStructurallyValidImageBytes(bytes)) return false;
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final width = descriptor.width;
    final height = descriptor.height;
    if (width <= 0 || height <= 0 || width * height > 64 * 1024 * 1024) {
      return false;
    }
    codec = await descriptor.instantiateCodec(
      targetWidth: width >= height ? width.clamp(1, 2048) : null,
      targetHeight: height > width ? height.clamp(1, 2048) : null,
    );
    final frame = await codec.getNextFrame();
    frame.image.dispose();
    return true;
  } catch (_) {
    return false;
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}

String? _safeResolve(Directory vaultRoot, String relativePath) =>
    _resolveStrictOfflinePath(vaultRoot, relativePath);

String _stripSensitiveQuery(String rawUrl) {
  final trimmed = rawUrl.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return rawUrl;
  final secretParam = RegExp(
    r'^(token|access_token|refresh_token|auth|authorization|signature|sig|sign|api[_-]?key|apikey|secret|cookie|session|sid|expires|password|pwd|x-amz-signature|x-amz-credential|x-amz-security-token|x-amz-date|x-amz-expires|x-amz-algorithm|x-amz-signedheaders|x-goog-signature|x-goog-credential|ossaccesskeyid)$',
    caseSensitive: false,
  );
  var stripped = uri.userInfo.isNotEmpty;
  final kept = <String>[];
  if (uri.query.isNotEmpty) {
    for (final segment in uri.query.split('&')) {
      if (segment.isEmpty) continue;
      final eq = segment.indexOf('=');
      final rawKey = eq >= 0 ? segment.substring(0, eq) : segment;
      String decodedKey;
      try {
        decodedKey = Uri.decodeQueryComponent(rawKey);
      } catch (_) {
        decodedKey = rawKey;
      }
      if (secretParam.hasMatch(decodedKey)) {
        stripped = true;
      } else {
        kept.add(segment);
      }
    }
  }
  if (!stripped) return rawUrl;
  final portPart = uri.hasPort ? ':${uri.port}' : '';
  final qPart = kept.isEmpty ? '' : '?${kept.join('&')}';
  final fragPart = uri.hasFragment ? '#${uri.fragment}' : '';
  return '${uri.scheme}://${uri.host}$portPart${uri.path}$qPart$fragPart';
}
