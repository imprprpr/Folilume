import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models/book.dart';
import '../models/book_source.dart';
import '../models/manga.dart';
import '../sources/request_scheduler.dart';
import '../sources/source_identity.dart';
import '../storage/library_store.dart';
import '../storage/safe_index.dart';

/// Explicit chapter read states (M2).
/// Prefetch, download, TOC refresh, and skipping chapters never promote a
/// chapter to [read]; legacy chapters without evidence stay [unknown].
enum ChapterReadState {
  unknown('unknown', '未知'),
  unread('unread', '未读'),
  reading('reading', '阅读中'),
  read('read', '已读');

  const ChapterReadState(this.id, this.label);
  final String id;
  final String label;

  static ChapterReadState fromId(String? id) => ChapterReadState.values
      .firstWhere((s) => s.id == id, orElse: () => ChapterReadState.unknown);
}

/// Completeness proof attached to a fetched manga TOC snapshot (H10).
enum TocCompleteness {
  /// Caller/parser did not provide an explicit pagination completeness proof.
  unknown('unknown'),

  /// Caller proved all TOC pages succeeded (complete snapshot).
  confirmedComplete('confirmed_complete'),

  /// Caller knows pagination stopped early or more pages remain.
  partial('partial');

  const TocCompleteness(this.id);
  final String id;
}

/// Structured result for a TOC fetch carrying completeness evidence (H10).
@immutable
class MangaTocFetchResult {
  const MangaTocFetchResult({
    required this.chapters,
    this.completeness = TocCompleteness.unknown,
    this.hasMorePages = false,
    this.errorMessage,
  });

  final List<MangaChapter> chapters;
  final TocCompleteness completeness;
  final bool hasMorePages;
  final String? errorMessage;
}

/// Thrown when a paginated TOC only partially succeeded so callers never
/// overwrite the last known complete snapshot (M2-E).
class PartialTocException implements Exception {
  const PartialTocException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Stable chapter record persisted inside `manga_follows.json`.
@immutable
class TrackedChapter {
  const TrackedChapter({
    required this.internalId,
    this.sourceChapterId,
    required this.title,
    required this.url,
    this.urlAliases = const [],
    this.legacyKeys = const [],
    required this.orderIndex,
    this.readState = ChapterReadState.unknown,
    this.removed = false,
    this.firstSeenVersion = 1,
    this.lastSeenVersion = 1,
  });

  final String internalId;
  final String? sourceChapterId;
  final String title;
  final String url;
  final List<String> urlAliases;
  final List<String> legacyKeys;
  final int orderIndex;
  final ChapterReadState readState;
  final bool removed;
  final int firstSeenVersion;
  final int lastSeenVersion;

  static String computeKey(String raw) =>
      sha256.convert(utf8.encode(raw)).toString();

  static String mintInternalId({
    required String bookId,
    String? sourceChapterId,
    required String url,
    required String title,
    int disambiguator = 0,
  }) {
    final seed =
        '$bookId|${sourceChapterId ?? ''}|${url.trim()}|${title.trim()}|$disambiguator';
    final hex = sha256.convert(utf8.encode(seed)).toString();
    return 'ch_${hex.substring(0, 16)}';
  }

  bool matchesChapterKey(String savedKey) {
    if (savedKey.isEmpty) return false;
    if (internalId == savedKey) return true;
    if (sourceChapterId != null &&
        sourceChapterId!.isNotEmpty &&
        sourceChapterId == savedKey) {
      return true;
    }
    if (legacyKeys.contains(savedKey)) return true;
    if (url.isNotEmpty) {
      if (computeKey(url) == savedKey) return true;
      final canon = SourceIdentity.normalizeChapterUrl(url);
      if (canon.isNotEmpty && computeKey(canon) == savedKey) return true;
    }
    if (title.isNotEmpty && computeKey(title) == savedKey) return true;
    for (final alias in urlAliases) {
      if (alias.isEmpty) continue;
      if (computeKey(alias) == savedKey) return true;
      final canon = SourceIdentity.normalizeChapterUrl(alias);
      if (canon.isNotEmpty && computeKey(canon) == savedKey) return true;
    }
    return false;
  }

  TrackedChapter copyWith({
    String? sourceChapterId,
    String? title,
    String? url,
    List<String>? urlAliases,
    List<String>? legacyKeys,
    int? orderIndex,
    ChapterReadState? readState,
    bool? removed,
    int? firstSeenVersion,
    int? lastSeenVersion,
  }) {
    return TrackedChapter(
      internalId: internalId,
      sourceChapterId: sourceChapterId ?? this.sourceChapterId,
      title: title ?? this.title,
      url: url ?? this.url,
      urlAliases: urlAliases ?? this.urlAliases,
      legacyKeys: legacyKeys ?? this.legacyKeys,
      orderIndex: orderIndex ?? this.orderIndex,
      readState: readState ?? this.readState,
      removed: removed ?? this.removed,
      firstSeenVersion: firstSeenVersion ?? this.firstSeenVersion,
      lastSeenVersion: lastSeenVersion ?? this.lastSeenVersion,
    );
  }

  Map<String, dynamic> toJson() => {
    'internalId': internalId,
    if (sourceChapterId != null && sourceChapterId!.isNotEmpty)
      'sourceChapterId': sourceChapterId,
    'title': title,
    'url': url,
    if (urlAliases.isNotEmpty) 'urlAliases': urlAliases,
    if (legacyKeys.isNotEmpty) 'legacyKeys': legacyKeys,
    'orderIndex': orderIndex,
    'readState': readState.id,
    if (removed) 'removed': true,
    'firstSeenVersion': firstSeenVersion,
    'lastSeenVersion': lastSeenVersion,
  };

  factory TrackedChapter.fromJson(Map<String, dynamic> json) => TrackedChapter(
    internalId: json['internalId'] as String? ?? '',
    sourceChapterId:
        (json['sourceChapterId'] as String?)?.trim().isNotEmpty == true
        ? (json['sourceChapterId'] as String).trim()
        : null,
    title: json['title'] as String? ?? '',
    url: json['url'] as String? ?? '',
    urlAliases: (json['urlAliases'] as List<dynamic>? ?? const [])
        .whereType<String>()
        .toList(growable: false),
    legacyKeys: (json['legacyKeys'] as List<dynamic>? ?? const [])
        .whereType<String>()
        .toList(growable: false),
    orderIndex: (json['orderIndex'] as num?)?.toInt() ?? 0,
    readState: ChapterReadState.fromId(json['readState'] as String?),
    removed: json['removed'] as bool? ?? false,
    firstSeenVersion: (json['firstSeenVersion'] as num?)?.toInt() ?? 1,
    lastSeenVersion: (json['lastSeenVersion'] as num?)?.toInt() ?? 1,
  );
}

/// Represents an ambiguous match when duplicate-titled chapters lack reliable
/// IDs and their URLs changed simultaneously (M2-D). Never guesses or merges.
@immutable
class AmbiguousChapterMatch {
  const AmbiguousChapterMatch({
    required this.existingChapterId,
    required this.existingTitle,
    required this.existingUrl,
    required this.candidates,
  });

  final String existingChapterId;
  final String existingTitle;
  final String existingUrl;
  final List<MangaChapter> candidates;

  Map<String, dynamic> toJson() => {
    'existingChapterId': existingChapterId,
    'existingTitle': existingTitle,
    'existingUrl': existingUrl,
    'candidates': candidates.map((c) => c.toMap()).toList(),
  };

  factory AmbiguousChapterMatch.fromJson(Map<String, dynamic> json) =>
      AmbiguousChapterMatch(
        existingChapterId: json['existingChapterId'] as String? ?? '',
        existingTitle: json['existingTitle'] as String? ?? '',
        existingUrl: json['existingUrl'] as String? ?? '',
        candidates: (json['candidates'] as List<dynamic>? ?? const [])
            .whereType<Map>()
            .map(MangaChapter.fromMap)
            .toList(growable: false),
      );
}

/// User authorization state for follow-update notifications (M02).
enum FollowNotificationPermission {
  notRequested('未授权'),
  granted('已允许'),
  denied('已拒绝');

  const FollowNotificationPermission(this.label);
  final String label;

  static FollowNotificationPermission fromName(String? raw) =>
      FollowNotificationPermission.values.firstWhere(
        (e) => e.name == raw,
        orElse: () => FollowNotificationPermission.notRequested,
      );
}

/// Persistent delivery status of a followed manga's update notifications (M02).
enum FollowNotificationDeliveryStatus {
  idle('空闲'),
  pending('待发送'),
  delivered('已发送'),
  failed('发送失败'),
  denied('权限未允许');

  const FollowNotificationDeliveryStatus(this.label);
  final String label;

  static FollowNotificationDeliveryStatus fromName(String? raw) =>
      FollowNotificationDeliveryStatus.values.firstWhere(
        (e) => e.name == raw,
        orElse: () => FollowNotificationDeliveryStatus.idle,
      );
}

/// Deduplicated update alert event keyed by `(bookId, chapterInternalId)`.
@immutable
class FollowNotificationEvent {
  const FollowNotificationEvent({
    required this.eventId,
    required this.bookId,
    required this.bookTitle,
    required this.chapterInternalId,
    required this.chapterTitle,
    required this.createdAt,
  });

  final String eventId;
  final String bookId;
  final String bookTitle;
  final String chapterInternalId;
  final String chapterTitle;
  final DateTime createdAt;

  Map<String, dynamic> toJson() => {
    'eventId': eventId,
    'bookId': bookId,
    'bookTitle': bookTitle,
    'chapterInternalId': chapterInternalId,
    'chapterTitle': chapterTitle,
    'createdAt': createdAt.toIso8601String(),
  };

  factory FollowNotificationEvent.fromJson(Map<String, dynamic> json) =>
      FollowNotificationEvent(
        eventId: json['eventId'] as String? ?? '',
        bookId: json['bookId'] as String? ?? '',
        bookTitle: json['bookTitle'] as String? ?? '',
        chapterInternalId: json['chapterInternalId'] as String? ?? '',
        chapterTitle: json['chapterTitle'] as String? ?? '',
        createdAt:
            DateTime.tryParse(json['createdAt'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
      );
}

enum ChapterResolutionStatus { matched, removedBySource, ambiguous, fallback }

@immutable
class ChapterResolutionResult {
  const ChapterResolutionResult({
    required this.status,
    this.chapterIndex,
    this.chapter,
  });

  final ChapterResolutionStatus status;

  /// Index within active (non-removed) chapters, or null when [removedBySource].
  final int? chapterIndex;
  final TrackedChapter? chapter;
}

/// Persistent follow & chapter tracking state for one online manga work.
@immutable
class MangaFollowRecord {
  const MangaFollowRecord({
    required this.bookId,
    required this.sourceId,
    required this.bookTitle,
    required this.remoteBookUrl,
    this.following = true,
    this.snapshotVersion = 0,
    this.lastAttemptAt,
    this.lastSuccessAt,
    this.lastError,
    this.latestChapterTitle = '',
    this.chapters = const [],
    this.removedChapters = const [],
    this.newChapterIds = const [],
    this.ambiguousMatches = const [],
    this.notifiedEventIds = const [],
    this.pendingNotifications = const [],
    this.lastNotificationStatus = FollowNotificationDeliveryStatus.idle,
    this.notificationsEnabled = false,
    this.tocPendingVerification = false,
    this.pendingMissingChapterIds = const [],
  });

  factory MangaFollowRecord.initial({
    required String bookId,
    required String sourceId,
    required String bookTitle,
    required String remoteBookUrl,
    bool notificationsEnabled = false,
  }) => MangaFollowRecord(
    bookId: bookId,
    sourceId: sourceId,
    bookTitle: bookTitle,
    remoteBookUrl: remoteBookUrl,
    following: true,
    notificationsEnabled: notificationsEnabled,
  );

  final String bookId;
  final String sourceId;
  final String bookTitle;
  final String remoteBookUrl;
  final bool following;
  final int snapshotVersion;
  final DateTime? lastAttemptAt;
  final DateTime? lastSuccessAt;
  final String? lastError;
  final String latestChapterTitle;

  /// Active chapters in the latest successful TOC display order.
  final List<TrackedChapter> chapters;

  /// Chapters explicitly omitted from a complete successful TOC snapshot (M2-F).
  final List<TrackedChapter> removedChapters;

  /// Chapters newly discovered since the previous successful snapshot.
  final List<String> newChapterIds;

  /// Unresolved ambiguous matches awaiting user confirmation (M2-D).
  final List<AmbiguousChapterMatch> ambiguousMatches;

  /// Bounded deduplication set of emitted notification event IDs.
  final List<String> notifiedEventIds;

  /// Update alerts queued awaiting permission grant or delivery retry (M02).
  final List<FollowNotificationEvent> pendingNotifications;

  /// Latest notification delivery state for this followed manga (M02).
  final FollowNotificationDeliveryStatus lastNotificationStatus;

  /// User-controlled notification toggle (off by default until opted in).
  final bool notificationsEnabled;

  /// True when the last TOC refresh returned a suspiciously truncated/partial
  /// non-empty snapshot and awaits a complete TOC to confirm (H10).
  final bool tocPendingVerification;

  /// Internal IDs of chapters absent from the last unverified TOC refresh,
  /// held for user/complete-TOC confirmation without altering [chapters] (H10).
  final List<String> pendingMissingChapterIds;

  int get newCount => newChapterIds.length;

  int get unreadCount => chapters
      .where((c) => !c.removed && c.readState == ChapterReadState.unread)
      .length;

  bool get hasUpdates => newChapterIds.isNotEmpty;

  bool get hasAmbiguities => ambiguousMatches.isNotEmpty;

  /// Resolves a saved bookmark or [ReadingLocation.chapterKey] against tracked
  /// chapters without silently jumping to an adjacent chapter when removed (M2-F).
  ChapterResolutionResult resolveBookmarkOrLocation({
    required String? savedChapterKey,
    required int fallbackIndex,
  }) {
    final key = savedChapterKey?.trim() ?? '';
    if (key.isNotEmpty) {
      // 1. Check active chapters first.
      for (var i = 0; i < chapters.length; i++) {
        if (chapters[i].matchesChapterKey(key)) {
          return ChapterResolutionResult(
            status: ChapterResolutionStatus.matched,
            chapterIndex: i,
            chapter: chapters[i],
          );
        }
      }
      // 2. Check explicitly removed chapters (M2-F) — never silently jump!
      for (final removed in removedChapters) {
        if (removed.matchesChapterKey(key)) {
          return ChapterResolutionResult(
            status: ChapterResolutionStatus.removedBySource,
            chapterIndex: null,
            chapter: removed,
          );
        }
      }
    }
    if (chapters.isEmpty) {
      return const ChapterResolutionResult(
        status: ChapterResolutionStatus.fallback,
      );
    }
    final safeIdx = fallbackIndex.clamp(0, chapters.length - 1);
    return ChapterResolutionResult(
      status: ChapterResolutionStatus.fallback,
      chapterIndex: safeIdx,
      chapter: chapters[safeIdx],
    );
  }

  MangaFollowRecord setChapterReadState(
    String chapterInternalId,
    ChapterReadState nextState, {
    bool allowDowngradeFromRead = true,
  }) {
    final nextChapters = chapters
        .map((c) {
          if (c.internalId != chapterInternalId) return c;
          if (!allowDowngradeFromRead &&
              c.readState == ChapterReadState.read &&
              nextState != ChapterReadState.read) {
            return c;
          }
          return c.copyWith(readState: nextState);
        })
        .toList(growable: false);

    final nextNew = nextState == ChapterReadState.read
        ? newChapterIds
              .where((id) => id != chapterInternalId)
              .toList(growable: false)
        : newChapterIds;

    return copyWith(chapters: nextChapters, newChapterIds: nextNew);
  }

  MangaFollowRecord copyWith({
    String? bookId,
    String? sourceId,
    String? bookTitle,
    String? remoteBookUrl,
    bool? following,
    int? snapshotVersion,
    DateTime? lastAttemptAt,
    DateTime? lastSuccessAt,
    String? lastError,
    bool clearLastError = false,
    String? latestChapterTitle,
    List<TrackedChapter>? chapters,
    List<TrackedChapter>? removedChapters,
    List<String>? newChapterIds,
    List<AmbiguousChapterMatch>? ambiguousMatches,
    List<String>? notifiedEventIds,
    List<FollowNotificationEvent>? pendingNotifications,
    FollowNotificationDeliveryStatus? lastNotificationStatus,
    bool? notificationsEnabled,
    bool? tocPendingVerification,
    List<String>? pendingMissingChapterIds,
  }) {
    return MangaFollowRecord(
      bookId: bookId ?? this.bookId,
      sourceId: sourceId ?? this.sourceId,
      bookTitle: bookTitle ?? this.bookTitle,
      remoteBookUrl: remoteBookUrl ?? this.remoteBookUrl,
      following: following ?? this.following,
      snapshotVersion: snapshotVersion ?? this.snapshotVersion,
      lastAttemptAt: lastAttemptAt ?? this.lastAttemptAt,
      lastSuccessAt: lastSuccessAt ?? this.lastSuccessAt,
      lastError: clearLastError ? null : (lastError ?? this.lastError),
      latestChapterTitle: latestChapterTitle ?? this.latestChapterTitle,
      chapters: chapters ?? this.chapters,
      removedChapters: removedChapters ?? this.removedChapters,
      newChapterIds: newChapterIds ?? this.newChapterIds,
      ambiguousMatches: ambiguousMatches ?? this.ambiguousMatches,
      notifiedEventIds: notifiedEventIds ?? this.notifiedEventIds,
      pendingNotifications: pendingNotifications ?? this.pendingNotifications,
      lastNotificationStatus:
          lastNotificationStatus ?? this.lastNotificationStatus,
      notificationsEnabled: notificationsEnabled ?? this.notificationsEnabled,
      tocPendingVerification:
          tocPendingVerification ?? this.tocPendingVerification,
      pendingMissingChapterIds:
          pendingMissingChapterIds ?? this.pendingMissingChapterIds,
    );
  }

  Map<String, dynamic> toJson() => {
    'bookId': bookId,
    'sourceId': sourceId,
    'bookTitle': bookTitle,
    'remoteBookUrl': remoteBookUrl,
    'following': following,
    'snapshotVersion': snapshotVersion,
    if (lastAttemptAt != null)
      'lastAttemptAt': lastAttemptAt!.toIso8601String(),
    if (lastSuccessAt != null)
      'lastSuccessAt': lastSuccessAt!.toIso8601String(),
    if (lastError != null && lastError!.isNotEmpty) 'lastError': lastError,
    'latestChapterTitle': latestChapterTitle,
    'chapters': chapters.map((c) => c.toJson()).toList(),
    if (removedChapters.isNotEmpty)
      'removedChapters': removedChapters.map((c) => c.toJson()).toList(),
    if (newChapterIds.isNotEmpty) 'newChapterIds': newChapterIds,
    if (ambiguousMatches.isNotEmpty)
      'ambiguousMatches': ambiguousMatches.map((a) => a.toJson()).toList(),
    if (notifiedEventIds.isNotEmpty) 'notifiedEventIds': notifiedEventIds,
    if (pendingNotifications.isNotEmpty)
      'pendingNotifications': pendingNotifications
          .map((n) => n.toJson())
          .toList(),
    if (lastNotificationStatus != FollowNotificationDeliveryStatus.idle)
      'lastNotificationStatus': lastNotificationStatus.name,
    'notificationsEnabled': notificationsEnabled,
    if (tocPendingVerification) 'tocPendingVerification': true,
    if (pendingMissingChapterIds.isNotEmpty)
      'pendingMissingChapterIds': pendingMissingChapterIds,
  };

  factory MangaFollowRecord.fromJson(
    Map<String, dynamic> json,
  ) => MangaFollowRecord(
    bookId: json['bookId'] as String? ?? '',
    sourceId: json['sourceId'] as String? ?? '',
    bookTitle: json['bookTitle'] as String? ?? '',
    remoteBookUrl: json['remoteBookUrl'] as String? ?? '',
    following: json['following'] as bool? ?? true,
    snapshotVersion: (json['snapshotVersion'] as num?)?.toInt() ?? 0,
    lastAttemptAt: json['lastAttemptAt'] != null
        ? DateTime.tryParse(json['lastAttemptAt'] as String)
        : null,
    lastSuccessAt: json['lastSuccessAt'] != null
        ? DateTime.tryParse(json['lastSuccessAt'] as String)
        : null,
    lastError: json['lastError'] as String?,
    latestChapterTitle: json['latestChapterTitle'] as String? ?? '',
    chapters: (json['chapters'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(TrackedChapter.fromJson)
        .toList(growable: false),
    removedChapters: (json['removedChapters'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(TrackedChapter.fromJson)
        .toList(growable: false),
    newChapterIds: (json['newChapterIds'] as List<dynamic>? ?? const [])
        .whereType<String>()
        .toList(growable: false),
    ambiguousMatches: (json['ambiguousMatches'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(AmbiguousChapterMatch.fromJson)
        .toList(growable: false),
    notifiedEventIds: (json['notifiedEventIds'] as List<dynamic>? ?? const [])
        .whereType<String>()
        .toList(growable: false),
    pendingNotifications:
        (json['pendingNotifications'] as List<dynamic>? ?? const [])
            .whereType<Map>()
            .map(
              (m) => FollowNotificationEvent.fromJson(
                Map<String, dynamic>.from(m),
              ),
            )
            .where((e) => e.eventId.isNotEmpty)
            .toList(growable: false),
    lastNotificationStatus: FollowNotificationDeliveryStatus.fromName(
      json['lastNotificationStatus'] as String?,
    ),
    notificationsEnabled: json['notificationsEnabled'] as bool? ?? false,
    tocPendingVerification: json['tocPendingVerification'] as bool? ?? false,
    pendingMissingChapterIds:
        (json['pendingMissingChapterIds'] as List<dynamic>? ?? const [])
            .whereType<String>()
            .toList(growable: false),
  );
}

@immutable
class MangaChapterDiffOutcome {
  const MangaChapterDiffOutcome({
    required this.record,
    required this.isInitialBaseline,
    required this.newChapterIds,
    required this.removedChapterIds,
    required this.ambiguousMatches,
    required this.pendingNotifications,
    this.suspiciousTruncation = false,
  });

  final MangaFollowRecord record;
  final bool isInitialBaseline;
  final List<String> newChapterIds;
  final List<String> removedChapterIds;
  final List<AmbiguousChapterMatch> ambiguousMatches;
  final List<FollowNotificationEvent> pendingNotifications;

  /// True when a non-empty TOC snapshot looked truncated or explicitly partial
  /// and was rejected to protect previous chapters and read states (H10).
  final bool suspiciousTruncation;
}

/// Pure, deterministic chapter identity matching & TOC diff engine (M2-A..M2-F, H10).
class MangaChapterDiffEngine {
  MangaChapterDiffEngine._();

  static const int maxNotifiedEvents = 500;

  static MangaChapterDiffOutcome applySnapshot({
    required MangaFollowRecord existing,
    required List<MangaChapter> incoming,
    DateTime? now,
    TocCompleteness completeness = TocCompleteness.unknown,
    bool hasMorePages = false,
    bool deferNotifiedRecord = false,
  }) {
    final clock = now ?? DateTime.now();
    // Deduplicate incoming chapters by identity (sourceChapterId -> normalized URL).
    final deduped = <MangaChapter>[];
    final seenIdentities = <String>{};
    for (final ch in incoming) {
      final sid = ch.id?.trim() ?? '';
      final urlKey = SourceIdentity.normalizeChapterUrl(ch.url);
      final identity = sid.isNotEmpty
          ? 'id:$sid'
          : (urlKey.isNotEmpty ? 'url:$urlKey' : 'title:${ch.title.trim()}');
      if (seenIdentities.add(identity)) {
        deduped.add(ch);
      }
    }

    final nextVersion = existing.snapshotVersion + 1;
    final isBaseline =
        existing.snapshotVersion == 0 && existing.chapters.isEmpty;

    // An incomplete first result cannot establish the baseline either.
    if (completeness == TocCompleteness.partial || hasMorePages) {
      final held = existing.copyWith(
        lastAttemptAt: clock,
        lastError: isBaseline
            ? '目录分页未完整返回（当前仅获取 ${deduped.length} 章），等待首次完整目录'
            : '目录分页未完整返回（当前仅获取 ${deduped.length} 章），已保留上次完整目录等待复核',
        tocPendingVerification: true,
      );
      return MangaChapterDiffOutcome(
        record: held,
        isInitialBaseline: false,
        newChapterIds: const [],
        removedChapterIds: const [],
        ambiguousMatches: existing.ambiguousMatches,
        pendingNotifications: const [],
        suspiciousTruncation: true,
      );
    }

    if (isBaseline) {
      final baselineChapters = <TrackedChapter>[];
      for (var i = 0; i < deduped.length; i++) {
        final ch = deduped[i];
        final keys = <String>{
          if (ch.url.trim().isNotEmpty) TrackedChapter.computeKey(ch.url),
          if (ch.title.trim().isNotEmpty) TrackedChapter.computeKey(ch.title),
        }.toList(growable: false);
        baselineChapters.add(
          TrackedChapter(
            internalId: TrackedChapter.mintInternalId(
              bookId: existing.bookId,
              sourceChapterId: ch.id,
              url: ch.url,
              title: ch.title,
              disambiguator: i,
            ),
            sourceChapterId: ch.id,
            title: ch.title,
            url: ch.url,
            legacyKeys: keys,
            orderIndex: i,
            readState: ChapterReadState.unknown,
            firstSeenVersion: nextVersion,
            lastSeenVersion: nextVersion,
          ),
        );
      }
      final updated = existing.copyWith(
        snapshotVersion: nextVersion,
        lastAttemptAt: clock,
        lastSuccessAt: clock,
        clearLastError: true,
        latestChapterTitle: baselineChapters.isNotEmpty
            ? baselineChapters.last.title
            : '',
        chapters: baselineChapters,
        newChapterIds: const [],
        ambiguousMatches: const [],
      );
      return MangaChapterDiffOutcome(
        record: updated,
        isInitialBaseline: true,
        newChapterIds: const [],
        removedChapterIds: const [],
        ambiguousMatches: const [],
        pendingNotifications: const [],
      );
    }

    // Build lookup pools from existing active + previously removed chapters.
    final allPrevious = <TrackedChapter>[
      ...existing.chapters,
      ...existing.removedChapters,
    ];
    final bySourceId = <String, TrackedChapter>{};
    final byCanonUrl = <String, TrackedChapter>{};
    final byTitle = <String, List<TrackedChapter>>{};

    for (final prev in allPrevious) {
      if (prev.sourceChapterId != null && prev.sourceChapterId!.isNotEmpty) {
        bySourceId[prev.sourceChapterId!] = prev;
      }
      final u = SourceIdentity.normalizeChapterUrl(prev.url);
      if (u.isNotEmpty) byCanonUrl[u] = prev;
      for (final a in prev.urlAliases) {
        final au = SourceIdentity.normalizeChapterUrl(a);
        if (au.isNotEmpty) byCanonUrl.putIfAbsent(au, () => prev);
      }
      byTitle.putIfAbsent(prev.title.trim(), () => []).add(prev);
    }

    final incomingTitleCounts = <String, int>{};
    for (final ch in deduped) {
      final t = ch.title.trim();
      incomingTitleCounts[t] = (incomingTitleCounts[t] ?? 0) + 1;
    }

    final matchedPrevIds = <String>{};
    final matchedIncomingIndexes = <int>{};
    final resolvedByIncomingIdx = <int, TrackedChapter>{};

    // Pass 1: Stable sourceChapterId match (M2-C).
    for (var i = 0; i < deduped.length; i++) {
      final ch = deduped[i];
      final sid = ch.id?.trim() ?? '';
      if (sid.isEmpty) continue;
      final prev = bySourceId[sid];
      if (prev != null && matchedPrevIds.add(prev.internalId)) {
        matchedIncomingIndexes.add(i);
        resolvedByIncomingIdx[i] = _mergeMatched(prev, ch, i, nextVersion);
      }
    }

    // Pass 2: Chapter-dedicated canonical URL / URL alias match (M2-A, M2-B, H04).
    for (var i = 0; i < deduped.length; i++) {
      if (matchedIncomingIndexes.contains(i)) continue;
      final ch = deduped[i];
      final cu = SourceIdentity.normalizeChapterUrl(ch.url);
      if (cu.isEmpty) continue;
      final prev = byCanonUrl[cu];
      if (prev != null && matchedPrevIds.add(prev.internalId)) {
        matchedIncomingIndexes.add(i);
        resolvedByIncomingIdx[i] = _mergeMatched(prev, ch, i, nextVersion);
      }
    }

    // Pass 3: Unique title match ONLY when unambiguous in BOTH old and new TOC.
    // Ambiguous duplicate-title chapters with changed URLs are flagged (M2-D).
    final ambiguities = <AmbiguousChapterMatch>[];
    final ambiguousIncomingIndices = <int>{};

    final unmatchedPrevByTitle = <String, List<TrackedChapter>>{};
    for (final prev in existing.chapters) {
      if (!matchedPrevIds.contains(prev.internalId)) {
        unmatchedPrevByTitle.putIfAbsent(prev.title.trim(), () => []).add(prev);
      }
    }
    final unmatchedIncByTitle = <String, List<int>>{};
    for (var i = 0; i < deduped.length; i++) {
      if (!matchedIncomingIndexes.contains(i)) {
        unmatchedIncByTitle
            .putIfAbsent(deduped[i].title.trim(), () => [])
            .add(i);
      }
    }

    for (final entry in unmatchedPrevByTitle.entries) {
      final title = entry.key;
      final prevGroup = entry.value;
      final incIndices = unmatchedIncByTitle[title] ?? const <int>[];
      if (incIndices.isEmpty) continue;

      final prevHasReliableId = prevGroup.any(
        (p) => p.sourceChapterId != null && p.sourceChapterId!.isNotEmpty,
      );
      final incHasReliableId = incIndices.any(
        (idx) => deduped[idx].id != null && deduped[idx].id!.trim().isNotEmpty,
      );

      // Unique title on both sides AND neither side has conflicting reliable IDs -> safe match.
      if (prevGroup.length == 1 &&
          incIndices.length == 1 &&
          (byTitle[title]?.length ?? 0) == 1 &&
          (incomingTitleCounts[title] ?? 0) == 1 &&
          !prevHasReliableId &&
          !incHasReliableId) {
        final prev = prevGroup.single;
        final idx = incIndices.single;
        if (matchedPrevIds.add(prev.internalId)) {
          matchedIncomingIndexes.add(idx);
          resolvedByIncomingIdx[idx] = _mergeMatched(
            prev,
            deduped[idx],
            idx,
            nextVersion,
          );
        }
      } else if (prevGroup.length > 1 || incIndices.length > 1) {
        // M2-D: Duplicate-title chapters without reliable IDs whose URLs changed.
        // Preserve original chapters untouched and surface candidates for user choice!
        final cands = [for (final idx in incIndices) deduped[idx]];
        for (final prev in prevGroup) {
          ambiguities.add(
            AmbiguousChapterMatch(
              existingChapterId: prev.internalId,
              existingTitle: prev.title,
              existingUrl: prev.url,
              candidates: cands,
            ),
          );
        }
        ambiguousIncomingIndices.addAll(incIndices);
      }
    }

    // Build next active chapter list & newly discovered chapters.
    final nextChapters = <TrackedChapter>[];
    final newIds = <String>[];

    if (ambiguities.isNotEmpty) {
      // When ambiguity exists, keep ambiguous old chapters intact so saved
      // reading locations and bookmarks are NEVER overwritten silently (M2-D).
      for (final prev in existing.chapters) {
        if (!matchedPrevIds.contains(prev.internalId) &&
            ambiguities.any((a) => a.existingChapterId == prev.internalId)) {
          matchedPrevIds.add(prev.internalId);
          nextChapters.add(prev);
        }
      }
    }

    for (var i = 0; i < deduped.length; i++) {
      if (ambiguousIncomingIndices.contains(i)) continue;
      final existingMatched = resolvedByIncomingIdx[i];
      if (existingMatched != null) {
        nextChapters.add(existingMatched);
        continue;
      }
      final ch = deduped[i];
      final keys = <String>{
        if (ch.url.trim().isNotEmpty) TrackedChapter.computeKey(ch.url),
        if (ch.title.trim().isNotEmpty) TrackedChapter.computeKey(ch.title),
      }.toList(growable: false);
      final internalId = TrackedChapter.mintInternalId(
        bookId: existing.bookId,
        sourceChapterId: ch.id,
        url: ch.url,
        title: ch.title,
        disambiguator: nextVersion * 10000 + i,
      );
      nextChapters.add(
        TrackedChapter(
          internalId: internalId,
          sourceChapterId: ch.id,
          title: ch.title,
          url: ch.url,
          legacyKeys: keys,
          orderIndex: nextChapters.length,
          readState: ChapterReadState.unread,
          firstSeenVersion: nextVersion,
          lastSeenVersion: nextVersion,
        ),
      );
      newIds.add(internalId);
    }

    // Re-index active orderIndex cleanly.
    final normalizedActive = <TrackedChapter>[
      for (var i = 0; i < nextChapters.length; i++)
        nextChapters[i].copyWith(orderIndex: i),
    ];

    // Identify chapters explicitly removed from this full snapshot (M2-F).
    final nextRemovedMap = <String, TrackedChapter>{
      for (final r in existing.removedChapters)
        if (!matchedPrevIds.contains(r.internalId)) r.internalId: r,
    };
    final newlyRemovedIds = <String>[];
    for (final prev in existing.chapters) {
      if (!matchedPrevIds.contains(prev.internalId)) {
        nextRemovedMap[prev.internalId] = prev.copyWith(removed: true);
        newlyRemovedIds.add(prev.internalId);
      }
    }

    // H10: Completeness-proof invariant!
    // Whenever ANY previously tracked chapter disappears (whether 12->3, 12->9,
    // or 12->11) WITHOUT explicit [TocCompleteness.confirmedComplete] proof,
    // hold the last verified snapshot for review with ZERO false new chapters
    // and ZERO false notifications. Additions (where newlyRemovedIds is empty)
    // still proceed normally; confirmed deletions update cleanly and preserve history.
    final unverifiedDisappearance =
        completeness != TocCompleteness.confirmedComplete &&
        newlyRemovedIds.isNotEmpty;
    if (unverifiedDisappearance) {
      final held = existing.copyWith(
        lastAttemptAt: clock,
        lastError:
            '目录缺少完整性证明且有 ${newlyRemovedIds.length} 章未出现（当前返回 ${deduped.length} 章，上次 ${existing.chapters.length} 章），已保留上次完整目录等待复核',
        tocPendingVerification: true,
        pendingMissingChapterIds: List<String>.unmodifiable(newlyRemovedIds),
      );
      return MangaChapterDiffOutcome(
        record: held,
        isInitialBaseline: false,
        newChapterIds: const [],
        removedChapterIds: const [],
        ambiguousMatches: existing.ambiguousMatches,
        pendingNotifications: const [],
        suspiciousTruncation: true,
      );
    }

    // Build deduplicated notification events ONLY for genuinely new chapters
    // when user opted in to notifications. When [deferNotifiedRecord] is true
    // (M02 delivery-confirmed mode), event IDs are held in pendingNotifications
    // and only added to notifiedEventIds AFTER delivery succeeds!
    final alreadyNotified = existing.notifiedEventIds.toSet();
    final alreadyPending = existing.pendingNotifications
        .map((e) => e.eventId)
        .toSet();
    final pendingAlerts = <FollowNotificationEvent>[];
    final nextNotified = List<String>.from(existing.notifiedEventIds);
    final nextPending = List<FollowNotificationEvent>.from(
      existing.pendingNotifications,
    );
    if (existing.notificationsEnabled) {
      for (final cid in newIds) {
        final eventId = '${existing.bookId}:$cid';
        if (!alreadyNotified.contains(eventId) &&
            !alreadyPending.contains(eventId)) {
          final ch = normalizedActive.firstWhere((c) => c.internalId == cid);
          final ev = FollowNotificationEvent(
            eventId: eventId,
            bookId: existing.bookId,
            bookTitle: existing.bookTitle,
            chapterInternalId: cid,
            chapterTitle: ch.title,
            createdAt: clock,
          );
          pendingAlerts.add(ev);
          if (deferNotifiedRecord) {
            alreadyPending.add(eventId);
            nextPending.add(ev);
          } else {
            alreadyNotified.add(eventId);
            nextNotified.add(eventId);
          }
        }
      }
      if (nextNotified.length > maxNotifiedEvents) {
        nextNotified.removeRange(0, nextNotified.length - maxNotifiedEvents);
      }
    }

    final latestTitle = normalizedActive.isNotEmpty
        ? normalizedActive.last.title
        : existing.latestChapterTitle;

    final updated = existing.copyWith(
      snapshotVersion: nextVersion,
      lastAttemptAt: clock,
      lastSuccessAt: clock,
      clearLastError: true,
      latestChapterTitle: latestTitle,
      chapters: normalizedActive,
      removedChapters: nextRemovedMap.values.toList(growable: false),
      newChapterIds: newIds,
      ambiguousMatches: ambiguities,
      notifiedEventIds: nextNotified,
      pendingNotifications: nextPending,
      lastNotificationStatus: deferNotifiedRecord && nextPending.isNotEmpty
          ? FollowNotificationDeliveryStatus.pending
          : existing.lastNotificationStatus,
      tocPendingVerification: false,
      pendingMissingChapterIds: const [],
    );

    return MangaChapterDiffOutcome(
      record: updated,
      isInitialBaseline: false,
      newChapterIds: newIds,
      removedChapterIds: newlyRemovedIds,
      ambiguousMatches: ambiguities,
      pendingNotifications: pendingAlerts,
    );
  }

  static TrackedChapter _mergeMatched(
    TrackedChapter prev,
    MangaChapter incoming,
    int orderIndex,
    int snapshotVersion,
  ) {
    final aliases = <String>{
      ...prev.urlAliases,
      if (prev.url.trim().isNotEmpty && prev.url != incoming.url) prev.url,
    }.toList(growable: false);
    final keys = <String>{
      ...prev.legacyKeys,
      if (prev.url.trim().isNotEmpty) TrackedChapter.computeKey(prev.url),
      if (prev.url.trim().isNotEmpty &&
          SourceIdentity.normalizeChapterUrl(prev.url).isNotEmpty)
        TrackedChapter.computeKey(SourceIdentity.normalizeChapterUrl(prev.url)),
      if (prev.title.trim().isNotEmpty) TrackedChapter.computeKey(prev.title),
      if (incoming.url.trim().isNotEmpty)
        TrackedChapter.computeKey(incoming.url),
      if (incoming.url.trim().isNotEmpty &&
          SourceIdentity.normalizeChapterUrl(incoming.url).isNotEmpty)
        TrackedChapter.computeKey(
          SourceIdentity.normalizeChapterUrl(incoming.url),
        ),
      if (incoming.title.trim().isNotEmpty)
        TrackedChapter.computeKey(incoming.title),
    }.toList(growable: false);
    return prev.copyWith(
      sourceChapterId: (incoming.id != null && incoming.id!.trim().isNotEmpty)
          ? incoming.id!.trim()
          : prev.sourceChapterId,
      title: incoming.title.trim().isNotEmpty ? incoming.title : prev.title,
      url: incoming.url.trim().isNotEmpty ? incoming.url : prev.url,
      urlAliases: aliases,
      legacyKeys: keys,
      orderIndex: orderIndex,
      removed: false,
      lastSeenVersion: snapshotVersion,
    );
  }
}

/// Persisted snapshot of `manga_follows.json` (`v: 1`).
@immutable
class MangaFollowSnapshot {
  const MangaFollowSnapshot({
    this.schemaVersion = currentSchemaVersion,
    this.records = const <String, MangaFollowRecord>{},
  });

  static const int currentSchemaVersion = 1;

  final int schemaVersion;
  final Map<String, MangaFollowRecord> records;

  Map<String, dynamic> toJson() => {
    'v': schemaVersion,
    'records': {
      for (final entry in records.entries) entry.key: entry.value.toJson(),
    },
  };

  factory MangaFollowSnapshot.fromJson(Map<String, dynamic> json) {
    final v = (json['v'] as num?)?.toInt() ?? 1;
    if (v > currentSchemaVersion) {
      throw FormatException('不支持的追更记录格式版本：$v');
    }
    final raw = json['records'];
    final map = <String, MangaFollowRecord>{};
    if (raw is Map) {
      raw.forEach((k, value) {
        if (value is Map) {
          final rec = MangaFollowRecord.fromJson(
            Map<String, dynamic>.from(value),
          );
          if (rec.bookId.isNotEmpty) map[rec.bookId] = rec;
        }
      });
    }
    return MangaFollowSnapshot(schemaVersion: v, records: map);
  }
}

/// Atomic `.bak`-backed storage for `manga_follows.json`.
class MangaFollowStore {
  MangaFollowStore(this.store);

  final LibraryStore store;

  late final _index = SafeIndex<MangaFollowSnapshot>(
    _file,
    (raw) => [
      MangaFollowSnapshot.fromJson(jsonDecode(raw) as Map<String, dynamic>),
    ],
  );

  bool get recovered => _index.recovered;

  Future<File> _file() async {
    final vault = await store.vaultDirectory();
    return File(p.join(vault.path, 'manga_follows.json'));
  }

  Future<MangaFollowSnapshot> load() => store.serial(() async {
    final rows = await _index.read();
    return rows.isEmpty ? const MangaFollowSnapshot() : rows.first;
  });

  Future<void> save(MangaFollowSnapshot snapshot) =>
      store.serial(() => _index.write(jsonEncode(snapshot.toJson())));
}

typedef FollowTocFetcher = Future<List<MangaChapter>> Function(
  MangaFollowRecord record,
  RequestToken token,
);

typedef FollowTocDetailedFetcher = Future<MangaTocFetchResult> Function(
  MangaFollowRecord record,
  RequestToken token,
);

@immutable
class MangaFollowRefreshResult {
  const MangaFollowRefreshResult({
    required this.record,
    required this.succeeded,
    this.staleDiscarded = false,
    this.cancelled = false,
    this.suspiciousTruncation = false,
    this.newChapterCount = 0,
    this.notifications = const [],
    this.errorMessage,
  });

  final MangaFollowRecord record;
  final bool succeeded;
  final bool staleDiscarded;
  final bool cancelled;
  final bool suspiciousTruncation;
  final int newChapterCount;
  final List<FollowNotificationEvent> notifications;
  final String? errorMessage;
}

@immutable
class MangaFollowRefreshSummary {
  const MangaFollowRefreshSummary({
    required this.totalChecked,
    required this.succeededCount,
    required this.failedCount,
    required this.totalNewChapters,
    required this.notifications,
  });

  final int totalChecked;
  final int succeededCount;
  final int failedCount;
  final int totalNewChapters;
  final List<FollowNotificationEvent> notifications;
}

typedef FollowNotificationDeliverer = Future<bool> Function(
  List<FollowNotificationEvent> events,
);

/// Manages manga following, background chapter refresh with per-source backoff,
/// out-of-order generation guards, read states, and notification deduplication.
class MangaFollowService {
  MangaFollowService({
    required this.store,
    required this.followStore,
    required this.tocFetcher,
    this.detailedTocFetcher,
    SourceRequestScheduler? scheduler,
    DateTime Function()? clock,
    this.onNotificationsEmitted,
    this.notificationDeliverer,
    this.notificationPermissionProvider,
  }) : _scheduler = scheduler ?? SourceRequestScheduler(),
       _clock = clock ?? DateTime.now;

  final LibraryStore store;
  final MangaFollowStore followStore;
  final FollowTocFetcher tocFetcher;
  final FollowTocDetailedFetcher? detailedTocFetcher;
  final SourceRequestScheduler _scheduler;
  final DateTime Function() _clock;
  final void Function(List<FollowNotificationEvent> events)?
  onNotificationsEmitted;
  final FollowNotificationDeliverer? notificationDeliverer;
  final FollowNotificationPermission Function()? notificationPermissionProvider;

  bool get _usesConfirmedDelivery =>
      notificationDeliverer != null || notificationPermissionProvider != null;

  final Map<String, int> _refreshGeneration = <String, int>{};
  final Map<String, DateTime> _sourceBackoffUntil = <String, DateTime>{};

  Future<MangaFollowRecord> followBook(
    BookItem book, {
    bool notificationsEnabled = false,
  }) => store.serial(() async {
    final snap = await followStore.load();
    final existing = snap.records[book.id];
    final nextRecord = existing != null
        ? existing.copyWith(
            following: true,
            sourceId: book.sourceId ?? existing.sourceId,
            bookTitle: book.title,
            remoteBookUrl: book.remoteBookUrl ?? existing.remoteBookUrl,
            notificationsEnabled: notificationsEnabled,
          )
        : MangaFollowRecord.initial(
            bookId: book.id,
            sourceId: book.sourceId ?? '',
            bookTitle: book.title,
            remoteBookUrl: book.remoteBookUrl ?? '',
            notificationsEnabled: notificationsEnabled,
          );
    final updated = Map<String, MangaFollowRecord>.from(snap.records)
      ..[book.id] = nextRecord;
    await followStore.save(MangaFollowSnapshot(records: updated));
    return nextRecord;
  });

  /// Stops following [bookId] without touching books, bookmarks, or offline files.
  Future<void> unfollowBook(String bookId) => store.serial(() async {
    final snap = await followStore.load();
    final existing = snap.records[bookId];
    if (existing == null) return;
    final updated = Map<String, MangaFollowRecord>.from(snap.records)
      ..[bookId] = existing.copyWith(following: false);
    await followStore.save(MangaFollowSnapshot(records: updated));
  });

  Future<void> setNotificationsEnabled(String bookId, bool enabled) =>
      store.serial(() async {
        final snap = await followStore.load();
        final existing = snap.records[bookId];
        if (existing == null) return;
        final updated = Map<String, MangaFollowRecord>.from(snap.records)
          ..[bookId] = existing.copyWith(notificationsEnabled: enabled);
        await followStore.save(MangaFollowSnapshot(records: updated));
      });

  /// Refreshes a single followed manga's TOC with generation protection so slow
  /// stale responses never overwrite newer successful snapshots (M2-E).
  Future<MangaFollowRefreshResult> refreshBook(
    String bookId, {
    RequestToken? token,
    bool bypassBackoff = true,
  }) async {
    final snap = await followStore.load();
    final current = snap.records[bookId];
    if (current == null) {
      throw StateError('该漫画尚未加入追更列表');
    }

    final gen = (_refreshGeneration[bookId] ?? 0) + 1;
    _refreshGeneration[bookId] = gen;

    final now = _clock();
    final backoffUntil = _sourceBackoffUntil[current.sourceId];
    if (!bypassBackoff && backoffUntil != null && now.isBefore(backoffUntil)) {
      final err = '来源冷却退避中，请稍后重试';
      final rec = current.copyWith(lastAttemptAt: now, lastError: err);
      await _persistIfCurrent(bookId, gen, rec);
      return MangaFollowRefreshResult(
        record: rec,
        succeeded: false,
        errorMessage: err,
      );
    }

    final reqToken =
        token ?? RequestToken(timeout: const Duration(seconds: 25));
    try {
      final fetched = await _scheduler.run<MangaTocFetchResult>(
        sourceId: current.sourceId.isEmpty ? '_follow' : current.sourceId,
        priority: RequestPriority.background,
        token: reqToken,
        action: () async {
          if (detailedTocFetcher != null) {
            return detailedTocFetcher!(current, reqToken);
          }
          final list = await tocFetcher(current, reqToken);
          return MangaTocFetchResult(
            chapters: list,
            completeness: TocCompleteness.unknown,
          );
        },
      );
      final chapters = fetched.chapters;

      if (gen != _refreshGeneration[bookId]) {
        final latest = (await followStore.load()).records[bookId] ?? current;
        return MangaFollowRefreshResult(
          record: latest,
          succeeded: false,
          staleDiscarded: true,
        );
      }
      if (reqToken.isCancelled) {
        return MangaFollowRefreshResult(
          record: current,
          succeeded: false,
          cancelled: true,
        );
      }

      if (chapters.isEmpty) {
        final err = '目录为空，已保留上次成功快照';
        final failed = current.copyWith(
          lastAttemptAt: _clock(),
          lastError: err,
        );
        await _persistIfCurrent(bookId, gen, failed);
        return MangaFollowRefreshResult(
          record: failed,
          succeeded: false,
          errorMessage: err,
        );
      }

      // Reload fresh record right before applying diff so readState edits made
      // while the request was in flight are preserved!
      final freshSnap = await followStore.load();
      if (gen != _refreshGeneration[bookId]) {
        final latest = freshSnap.records[bookId] ?? current;
        return MangaFollowRefreshResult(
          record: latest,
          succeeded: false,
          staleDiscarded: true,
        );
      }
      final base = freshSnap.records[bookId] ?? current;
      final diff = MangaChapterDiffEngine.applySnapshot(
        existing: base,
        incoming: chapters,
        now: _clock(),
        completeness: fetched.completeness,
        hasMorePages: fetched.hasMorePages,
        deferNotifiedRecord: _usesConfirmedDelivery,
      );
      if (diff.suspiciousTruncation) {
        final persisted = await _persistIfCurrent(bookId, gen, diff.record);
        if (!persisted) {
          final latest =
              (await followStore.load()).records[bookId] ?? diff.record;
          return MangaFollowRefreshResult(
            record: latest,
            succeeded: false,
            staleDiscarded: true,
          );
        }
        return MangaFollowRefreshResult(
          record: diff.record,
          succeeded: false,
          suspiciousTruncation: true,
          errorMessage: fetched.errorMessage ?? diff.record.lastError,
        );
      }
      _sourceBackoffUntil.remove(current.sourceId);

      final persisted = await _persistIfCurrent(bookId, gen, diff.record);
      if (!persisted) {
        final latest =
            (await followStore.load()).records[bookId] ?? diff.record;
        return MangaFollowRefreshResult(
          record: latest,
          succeeded: false,
          staleDiscarded: true,
        );
      }

      if (_usesConfirmedDelivery) {
        final delivered = await _deliverPendingForBook(bookId);
        final latest =
            (await followStore.load()).records[bookId] ?? diff.record;
        return MangaFollowRefreshResult(
          record: latest,
          succeeded: true,
          newChapterCount: diff.newChapterIds.length,
          notifications: delivered,
        );
      }
      if (diff.pendingNotifications.isNotEmpty) {
        onNotificationsEmitted?.call(diff.pendingNotifications);
      }
      return MangaFollowRefreshResult(
        record: diff.record,
        succeeded: true,
        newChapterCount: diff.newChapterIds.length,
        notifications: diff.pendingNotifications,
      );
    } on RequestCancelledException {
      return MangaFollowRefreshResult(
        record: current,
        succeeded: false,
        cancelled: true,
      );
    } catch (e) {
      if (gen != _refreshGeneration[bookId]) {
        final latest = (await followStore.load()).records[bookId] ?? current;
        return MangaFollowRefreshResult(
          record: latest,
          succeeded: false,
          staleDiscarded: true,
        );
      }
      final msg = e.toString().replaceFirst('Exception: ', '');
      if (msg.contains('429') || msg.contains('限流')) {
        _sourceBackoffUntil[current.sourceId] = _clock().add(
          const Duration(seconds: 30),
        );
      }
      final failed = current.copyWith(lastAttemptAt: _clock(), lastError: msg);
      await _persistIfCurrent(bookId, gen, failed);
      return MangaFollowRefreshResult(
        record: failed,
        succeeded: false,
        errorMessage: msg,
      );
    }
  }

  /// Refreshes all actively followed manga with per-source error isolation so
  /// one failing/rate-limited source never blocks other healthy sources.
  Future<MangaFollowRefreshSummary> refreshAll({
    RequestToken? token,
    bool failedOnly = false,
  }) async {
    final snap = await followStore.load();
    final targets = snap.records.values
        .where(
          (r) =>
              r.following &&
              (!failedOnly || (r.lastError != null && r.lastError!.isNotEmpty)),
        )
        .toList(growable: false);

    var ok = 0;
    var fail = 0;
    var totalNew = 0;
    final allAlerts = <FollowNotificationEvent>[];

    await Future.wait(
      targets.map((rec) async {
        final res = await refreshBook(
          rec.bookId,
          token: token?.createChild(suffix: rec.bookId),
          bypassBackoff: false,
        );
        if (res.succeeded) {
          ok++;
          totalNew += res.newChapterCount;
          allAlerts.addAll(res.notifications);
        } else if (!res.cancelled && !res.staleDiscarded) {
          fail++;
        }
      }),
    );

    return MangaFollowRefreshSummary(
      totalChecked: targets.length,
      succeededCount: ok,
      failedCount: fail,
      totalNewChapters: totalNew,
      notifications: allAlerts,
    );
  }

  /// Marks a chapter as actively opened (`reading`), never downgrading `read`.
  Future<void> markChapterOpened(String bookId, String chapterInternalId) =>
      store.serial(() async {
        final snap = await followStore.load();
        final rec = snap.records[bookId];
        if (rec == null) return;
        final next = rec.setChapterReadState(
          chapterInternalId,
          ChapterReadState.reading,
          allowDowngradeFromRead: false,
        );
        final updated = Map<String, MangaFollowRecord>.from(snap.records)
          ..[bookId] = next;
        await followStore.save(MangaFollowSnapshot(records: updated));
      });

  Future<void> markChapterRead(String bookId, String chapterInternalId) =>
      store.serial(() async {
        final snap = await followStore.load();
        final rec = snap.records[bookId];
        if (rec == null) return;
        final next = rec.setChapterReadState(
          chapterInternalId,
          ChapterReadState.read,
        );
        final updated = Map<String, MangaFollowRecord>.from(snap.records)
          ..[bookId] = next;
        await followStore.save(MangaFollowSnapshot(records: updated));
      });

  Future<void> markChapterUnread(String bookId, String chapterInternalId) =>
      store.serial(() async {
        final snap = await followStore.load();
        final rec = snap.records[bookId];
        if (rec == null) return;
        final next = rec.setChapterReadState(
          chapterInternalId,
          ChapterReadState.unread,
        );
        final updated = Map<String, MangaFollowRecord>.from(snap.records)
          ..[bookId] = next;
        await followStore.save(MangaFollowSnapshot(records: updated));
      });

  /// Resolves a live [MangaChapter] against the followed book's tracked chapters
  /// and applies [nextState] (`reading` / `read` / `unread`, M02). Returns the
  /// updated [MangaFollowRecord] if state changed, or `null` if unchanged.
  Future<MangaFollowRecord?> markChapterStateByChapter(
    String bookId,
    MangaChapter chapter,
    ChapterReadState nextState, {
    bool allowDowngradeFromRead = true,
  }) => store.serial(() async {
    final snap = await followStore.load();
    final rec = snap.records[bookId];
    if (rec == null || rec.chapters.isEmpty) return null;
    final matched = _findTrackedChapter(rec, chapter);
    if (matched == null) return null;
    if (!allowDowngradeFromRead &&
        matched.readState == ChapterReadState.read &&
        nextState != ChapterReadState.read) {
      return null;
    }
    if (matched.readState == nextState) return null;
    final next = rec.setChapterReadState(
      matched.internalId,
      nextState,
      allowDowngradeFromRead: allowDowngradeFromRead,
    );
    final updated = Map<String, MangaFollowRecord>.from(snap.records)
      ..[bookId] = next;
    await followStore.save(MangaFollowSnapshot(records: updated));
    return next;
  });

  TrackedChapter? _findTrackedChapter(
    MangaFollowRecord rec,
    MangaChapter chapter,
  ) {
    final sid = chapter.id?.trim() ?? '';
    if (sid.isNotEmpty) {
      for (final tc in rec.chapters) {
        if (tc.internalId == sid || tc.sourceChapterId == sid) return tc;
      }
    }
    final rawKey = chapter.url.trim().isNotEmpty
        ? TrackedChapter.computeKey(chapter.url.trim())
        : '';
    final canonUrl = SourceIdentity.normalizeChapterUrl(chapter.url);
    final canonKey = canonUrl.isNotEmpty
        ? TrackedChapter.computeKey(canonUrl)
        : '';
    for (final tc in rec.chapters) {
      if ((rawKey.isNotEmpty && tc.matchesChapterKey(rawKey)) ||
          (canonKey.isNotEmpty && tc.matchesChapterKey(canonKey))) {
        return tc;
      }
    }
    final title = chapter.title.trim();
    if (title.isNotEmpty) {
      final matches = rec.chapters
          .where((tc) => tc.title.trim() == title)
          .toList(growable: false);
      if (matches.length == 1) return matches.single;
    }
    return null;
  }

  /// Confirms previously held pending chapter removals for [bookId] once the
  /// user or source verifies those chapters were genuinely deleted, moving them
  /// to [MangaFollowRecord.removedChapters] while preserving read history (H10).
  Future<MangaFollowRecord?> confirmPendingRemovals(
    String bookId, {
    List<String>? expectedMissingChapterIds,
  }) => store.serial(() async {
    final snap = await followStore.load();
    final rec = snap.records[bookId];
    if (rec == null || rec.pendingMissingChapterIds.isEmpty) return rec;
    final missingSet = rec.pendingMissingChapterIds.toSet();
    if (expectedMissingChapterIds != null &&
        (missingSet.length != expectedMissingChapterIds.length ||
            !missingSet.containsAll(expectedMissingChapterIds))) {
      return rec;
    }
    final kept = <TrackedChapter>[];
    final removedMap = <String, TrackedChapter>{
      for (final r in rec.removedChapters) r.internalId: r,
    };
    for (final ch in rec.chapters) {
      if (missingSet.contains(ch.internalId)) {
        removedMap[ch.internalId] = ch.copyWith(removed: true);
      } else {
        kept.add(ch);
      }
    }
    final reindexed = <TrackedChapter>[
      for (var i = 0; i < kept.length; i++) kept[i].copyWith(orderIndex: i),
    ];
    final next = rec.copyWith(
      snapshotVersion: rec.snapshotVersion + 1,
      lastSuccessAt: _clock(),
      clearLastError: true,
      latestChapterTitle: reindexed.isNotEmpty
          ? reindexed.last.title
          : rec.latestChapterTitle,
      chapters: reindexed,
      removedChapters: removedMap.values.toList(growable: false),
      tocPendingVerification: false,
      pendingMissingChapterIds: const [],
    );
    final updated = Map<String, MangaFollowRecord>.from(snap.records)
      ..[bookId] = next;
    await followStore.save(MangaFollowSnapshot(records: updated));
    return next;
  });

  /// Collects a multi-page TOC while producing truthful completeness evidence
  /// (H10): detects last-page timeouts, empty pages, and duplicate pagination
  /// loops so partial responses NEVER claim [TocCompleteness.confirmedComplete].
  static Future<MangaTocFetchResult> collectPaginatedToc({
    required String firstPageUrl,
    required Future<({List<MangaChapter> chapters, String? nextPageUrl})>
    Function(String pageUrl, int pageIndex)
    fetchPage,
    int maxPages = 50,
  }) async {
    final visitedUrls = <String>{};
    final seenChapterKeys = <String>{};
    final collected = <MangaChapter>[];
    String? currentUrl = firstPageUrl.trim();
    var pageIndex = 0;

    while (currentUrl != null && currentUrl.isNotEmpty) {
      if (pageIndex >= maxPages) {
        return MangaTocFetchResult(
          chapters: collected,
          completeness: TocCompleteness.partial,
          hasMorePages: true,
          errorMessage: '目录分页超过最大页数限制 ($maxPages)，已保留快照等待复核',
        );
      }
      final normPageUrl = SourceIdentity.normalizeChapterUrl(currentUrl);
      if (!visitedUrls.add(normPageUrl)) {
        return MangaTocFetchResult(
          chapters: collected,
          completeness: TocCompleteness.partial,
          hasMorePages: true,
          errorMessage: '检测到目录重复分页循环（$currentUrl），无法确认目录完整',
        );
      }
      late final ({List<MangaChapter> chapters, String? nextPageUrl}) page;
      try {
        page = await fetchPage(currentUrl, pageIndex);
      } catch (e) {
        return MangaTocFetchResult(
          chapters: collected,
          completeness: TocCompleteness.partial,
          hasMorePages: true,
          errorMessage: '目录第 ${pageIndex + 1} 页获取失败：$e',
        );
      }
      if (page.chapters.isEmpty) {
        return MangaTocFetchResult(
          chapters: collected,
          completeness: TocCompleteness.partial,
          hasMorePages: page.nextPageUrl?.trim().isNotEmpty ?? false,
          errorMessage: '目录第 ${pageIndex + 1} 页返回空内容，无法确认目录完整',
        );
      }
      var addedOnThisPage = 0;
      for (final ch in page.chapters) {
        final sid = ch.id?.trim() ?? '';
        final normCh = SourceIdentity.normalizeChapterUrl(ch.url);
        final key = sid.isNotEmpty
            ? 'id:$sid'
            : (normCh.isNotEmpty ? 'url:$normCh' : 'title:${ch.title.trim()}');
        if (seenChapterKeys.add(key)) {
          collected.add(ch);
          addedOnThisPage++;
        }
      }
      final next = page.nextPageUrl?.trim();
      if (addedOnThisPage == 0 && next != null && next.isNotEmpty) {
        return MangaTocFetchResult(
          chapters: collected,
          completeness: TocCompleteness.partial,
          hasMorePages: true,
          errorMessage: '检测到目录重复分页内容且仍有下一页，无法确认目录完整',
        );
      }
      currentUrl = (next != null && next.isNotEmpty) ? next : null;
      pageIndex++;
    }

    return MangaTocFetchResult(
      chapters: collected,
      completeness: TocCompleteness.confirmedComplete,
      hasMorePages: false,
    );
  }

  /// Retries delivering queued pending notifications for [bookId] (or all
  /// followed books when [bookId] is null) once permission is granted (M02).
  Future<List<FollowNotificationEvent>> retryPendingNotifications({
    String? bookId,
  }) async {
    final snap = await followStore.load();
    final bookIds = bookId != null
        ? <String>[bookId]
        : snap.records.values
              .where((r) => r.following && r.pendingNotifications.isNotEmpty)
              .map((r) => r.bookId)
              .toList(growable: false);
    final delivered = <FollowNotificationEvent>[];
    for (final bid in bookIds) {
      delivered.addAll(await _deliverPendingForBook(bid));
    }
    return delivered;
  }

  Future<List<FollowNotificationEvent>> _deliverPendingForBook(
    String bookId,
  ) async {
    final snap = await followStore.load();
    final rec = snap.records[bookId];
    if (rec == null ||
        !rec.notificationsEnabled ||
        rec.pendingNotifications.isEmpty) {
      return const [];
    }

    final alreadyNotified = rec.notifiedEventIds.toSet();
    final toDeliver = rec.pendingNotifications
        .where((e) => !alreadyNotified.contains(e.eventId))
        .toList(growable: false);
    if (toDeliver.isEmpty) {
      await store.serial(() async {
        final cur = await followStore.load();
        final curRec = cur.records[bookId];
        if (curRec == null) return;
        final updated = Map<String, MangaFollowRecord>.from(cur.records)
          ..[bookId] = curRec.copyWith(pendingNotifications: const []);
        await followStore.save(MangaFollowSnapshot(records: updated));
      });
      return const [];
    }

    final permission =
        notificationPermissionProvider?.call() ??
        FollowNotificationPermission.granted;
    if (permission != FollowNotificationPermission.granted) {
      await store.serial(() async {
        final cur = await followStore.load();
        final curRec = cur.records[bookId];
        if (curRec == null) return;
        final updated = Map<String, MangaFollowRecord>.from(cur.records)
          ..[bookId] = curRec.copyWith(
            lastNotificationStatus:
                permission == FollowNotificationPermission.denied
                ? FollowNotificationDeliveryStatus.denied
                : FollowNotificationDeliveryStatus.pending,
          );
        await followStore.save(MangaFollowSnapshot(records: updated));
      });
      return const [];
    }

    var deliveredOk = false;
    try {
      if (notificationDeliverer != null) {
        deliveredOk = await notificationDeliverer!(toDeliver);
      } else {
        onNotificationsEmitted?.call(toDeliver);
        deliveredOk = true;
      }
    } catch (_) {
      deliveredOk = false;
    }

    if (!deliveredOk) {
      await store.serial(() async {
        final cur = await followStore.load();
        final curRec = cur.records[bookId];
        if (curRec == null) return;
        final updated = Map<String, MangaFollowRecord>.from(cur.records)
          ..[bookId] = curRec.copyWith(
            lastNotificationStatus: FollowNotificationDeliveryStatus.failed,
          );
        await followStore.save(MangaFollowSnapshot(records: updated));
      });
      return const [];
    }

    if (notificationDeliverer != null) {
      onNotificationsEmitted?.call(toDeliver);
    }

    final deliveredIds = toDeliver.map((e) => e.eventId).toSet();
    await store.serial(() async {
      final cur = await followStore.load();
      final curRec = cur.records[bookId];
      if (curRec == null) return;
      final nextNotified = List<String>.from(curRec.notifiedEventIds);
      for (final id in deliveredIds) {
        if (!nextNotified.contains(id)) nextNotified.add(id);
      }
      if (nextNotified.length > MangaChapterDiffEngine.maxNotifiedEvents) {
        nextNotified.removeRange(
          0,
          nextNotified.length - MangaChapterDiffEngine.maxNotifiedEvents,
        );
      }
      final remainingPending = curRec.pendingNotifications
          .where((e) => !deliveredIds.contains(e.eventId))
          .toList(growable: false);
      final updated = Map<String, MangaFollowRecord>.from(cur.records)
        ..[bookId] = curRec.copyWith(
          notifiedEventIds: nextNotified,
          pendingNotifications: remainingPending,
          lastNotificationStatus: FollowNotificationDeliveryStatus.delivered,
        );
      await followStore.save(MangaFollowSnapshot(records: updated));
    });
    return toDeliver;
  }

  /// Resolves an ambiguous chapter match explicitly chosen by the user (M2-D).
  Future<void> resolveAmbiguity({
    required String bookId,
    required String existingChapterId,
    required MangaChapter chosenCandidate,
  }) => store.serial(() async {
    final snap = await followStore.load();
    final rec = snap.records[bookId];
    if (rec == null) return;
    final nextChapters = rec.chapters
        .map((c) {
          if (c.internalId != existingChapterId) return c;
          final aliases = <String>{
            ...c.urlAliases,
            if (c.url.isNotEmpty && c.url != chosenCandidate.url) c.url,
          }.toList(growable: false);
          final keys = <String>{
            ...c.legacyKeys,
            if (chosenCandidate.url.isNotEmpty)
              TrackedChapter.computeKey(chosenCandidate.url),
          }.toList(growable: false);
          return c.copyWith(
            title: chosenCandidate.title,
            url: chosenCandidate.url,
            urlAliases: aliases,
            legacyKeys: keys,
          );
        })
        .toList(growable: false);

    final remainingAmbig = rec.ambiguousMatches
        .where((a) => a.existingChapterId != existingChapterId)
        .toList(growable: false);

    final updated = Map<String, MangaFollowRecord>.from(snap.records)
      ..[bookId] = rec.copyWith(
        chapters: nextChapters,
        ambiguousMatches: remainingAmbig,
      );
    await followStore.save(MangaFollowSnapshot(records: updated));
  });

  /// M1 cross-store migration hook: updates follow records when a source is rebound.
  Future<void> migrateSourceReferences(
    String fromSourceId,
    BookSource toSource,
  ) => store.serial(() async {
    final snap = await followStore.load();
    if (snap.records.isEmpty) return;
    var changed = false;
    final next = <String, MangaFollowRecord>{};
    snap.records.forEach((bookId, rec) {
      if (rec.sourceId == fromSourceId) {
        changed = true;
        next[bookId] = rec.copyWith(
          sourceId: toSource.id,
          remoteBookUrl: rec.remoteBookUrl.isNotEmpty
              ? SourceIdentity.rewriteUrlOrigin(
                  rec.remoteBookUrl,
                  toSource.baseUrl,
                )
              : rec.remoteBookUrl,
        );
      } else {
        next[bookId] = rec;
      }
    });
    if (changed) {
      await followStore.save(MangaFollowSnapshot(records: next));
    }
  });

  Future<int> countFollowedBySources(Set<String> sourceIds) async {
    final snap = await followStore.load();
    return snap.records.values
        .where((r) => r.following && sourceIds.contains(r.sourceId))
        .length;
  }

  Future<bool> _persistIfCurrent(
    String bookId,
    int gen,
    MangaFollowRecord record,
  ) => store.serial(() async {
    if (gen != _refreshGeneration[bookId]) return false;
    final snap = await followStore.load();
    if (gen != _refreshGeneration[bookId]) return false;
    final existing = snap.records[bookId];
    // Preserve any concurrent user read-state edits that occurred during network fetch!
    final mergedRecord = existing == null
        ? record
        : _mergeConcurrentReadStates(latestOnDisk: existing, incoming: record);
    final next = Map<String, MangaFollowRecord>.from(snap.records)
      ..[bookId] = mergedRecord;
    await followStore.save(MangaFollowSnapshot(records: next));
    return true;
  });

  static MangaFollowRecord _mergeConcurrentReadStates({
    required MangaFollowRecord latestOnDisk,
    required MangaFollowRecord incoming,
  }) {
    final diskById = {
      for (final c in latestOnDisk.chapters) c.internalId: c.readState,
    };
    final mergedChapters = incoming.chapters
        .map((c) {
          final diskState = diskById[c.internalId];
          if (diskState == ChapterReadState.read &&
              c.readState != ChapterReadState.read) {
            return c.copyWith(readState: ChapterReadState.read);
          }
          if (diskState == ChapterReadState.reading &&
              (c.readState == ChapterReadState.unknown ||
                  c.readState == ChapterReadState.unread)) {
            return c.copyWith(readState: ChapterReadState.reading);
          }
          return c;
        })
        .toList(growable: false);
    final readIds = {
      for (final c in mergedChapters)
        if (c.readState == ChapterReadState.read) c.internalId,
    };
    final mergedNew = incoming.newChapterIds
        .where((id) => !readIds.contains(id))
        .toList(growable: false);
    return incoming.copyWith(
      following: latestOnDisk.following,
      notificationsEnabled: latestOnDisk.notificationsEnabled,
      chapters: mergedChapters,
      newChapterIds: mergedNew,
    );
  }
}

/// Resolution status returned by [ChapterIdentityResolver] for reader/bookmark/offline
/// entry points (H11).
enum ReaderChapterResolutionKind {
  matched,
  removedBySource,
  ambiguous,
  missingOffline,
  fallback,
}

@immutable
class ReaderChapterResolution {
  const ReaderChapterResolution({
    required this.kind,
    this.chapterIndex,
    this.matchedTrackedChapter,
    this.removedTrackedChapter,
    this.ambiguousMatch,
    this.resolvedChapterKey,
    this.preservesSavedPosition = false,
    this.legacyKeyUpdates = const <String, String>{},
  });

  final ReaderChapterResolutionKind kind;
  final int? chapterIndex;
  final TrackedChapter? matchedTrackedChapter;
  final TrackedChapter? removedTrackedChapter;
  final AmbiguousChapterMatch? ambiguousMatch;
  final String? resolvedChapterKey;

  /// True when the resolved chapter is proven to be the same logical chapter as
  /// the saved position so physical page index and scroll fraction MUST be kept
  /// (never reset to 0 merely because index shifted or URL/title changed).
  final bool preservesSavedPosition;

  /// Old-key -> current-key mappings to persist back into `BookItem.legacyChapterKeys`.
  final Map<String, String> legacyKeyUpdates;
}

/// Shared chapter identity resolver unifying `MangaFollowRecord`, `BookItem.legacyChapterKeys`,
/// bookmarks, `ReaderSession`, and offline downloads (H11).
class ChapterIdentityResolver {
  ChapterIdentityResolver._();

  static String chapterKeyFor(MangaChapter chapter) =>
      TrackedChapter.computeKey(
        chapter.url.trim().isEmpty ? chapter.title : chapter.url,
      );

  static String canonicalUrlKeyFor(MangaChapter chapter) {
    final canon = SourceIdentity.normalizeChapterUrl(chapter.url);
    return canon.isEmpty ? '' : TrackedChapter.computeKey(canon);
  }

  /// Locates [tracked] inside [liveChapters] by sourceChapterId -> canonical URL/aliases
  /// -> unique title (never guessing across duplicate titles).
  static ({int? index, List<MangaChapter> duplicateTitleCandidates})
  locateTrackedInLive(
    TrackedChapter tracked,
    List<MangaChapter> liveChapters, {
    int? trackedSameTitleCount,
  }) {
    final sid = tracked.sourceChapterId?.trim() ?? '';
    if (sid.isNotEmpty) {
      for (var i = 0; i < liveChapters.length; i++) {
        if ((liveChapters[i].id?.trim() ?? '') == sid) {
          return (index: i, duplicateTitleCandidates: const []);
        }
      }
    }

    final trackedUrls = <String>{
      if (tracked.url.trim().isNotEmpty)
        SourceIdentity.normalizeChapterUrl(tracked.url),
      for (final a in tracked.urlAliases)
        if (a.trim().isNotEmpty) SourceIdentity.normalizeChapterUrl(a),
    }..removeWhere((e) => e.isEmpty);
    if (trackedUrls.isNotEmpty) {
      for (var i = 0; i < liveChapters.length; i++) {
        final cu = SourceIdentity.normalizeChapterUrl(liveChapters[i].url);
        if (cu.isNotEmpty && trackedUrls.contains(cu)) {
          return (index: i, duplicateTitleCandidates: const []);
        }
      }
    }

    final tTitle = tracked.title.trim();
    if (tTitle.isNotEmpty) {
      final matchingIndices = <int>[];
      for (var i = 0; i < liveChapters.length; i++) {
        if (liveChapters[i].title.trim() == tTitle) {
          matchingIndices.add(i);
        }
      }
      if (matchingIndices.length == 1 && (trackedSameTitleCount ?? 1) == 1) {
        final incHasConflictingId =
            (liveChapters[matchingIndices.single].id?.trim().isNotEmpty ??
                false) &&
            sid.isNotEmpty &&
            liveChapters[matchingIndices.single].id!.trim() != sid;
        if (!incHasConflictingId) {
          return (
            index: matchingIndices.single,
            duplicateTitleCandidates: const [],
          );
        }
      } else if (matchingIndices.length > 1) {
        return (
          index: null,
          duplicateTitleCandidates: [
            for (final idx in matchingIndices) liveChapters[idx],
          ],
        );
      }
    }

    return (index: null, duplicateTitleCandidates: const []);
  }

  static ReaderChapterResolution resolve({
    required List<MangaChapter> liveChapters,
    MangaFollowRecord? followRecord,
    required String? savedChapterKey,
    required int fallbackIndex,
    Map<String, String> bookLegacyChapterKeys = const <String, String>{},
    String? explicitChapterId,
    String? explicitChapterKey,
    bool isBookmarkTarget = false,
  }) {
    if (liveChapters.isEmpty) {
      return const ReaderChapterResolution(
        kind: ReaderChapterResolutionKind.fallback,
      );
    }

    final liveRawKeys = [for (final c in liveChapters) chapterKeyFor(c)];
    final liveCanonKeys = [for (final c in liveChapters) canonicalUrlKeyFor(c)];
    final savedKey = savedChapterKey?.trim() ?? '';

    // 0. Explicit target chapter (e.g., opened from OfflineDownloadsSheet, H09).
    final expId = explicitChapterId?.trim() ?? '';
    final expKey = explicitChapterKey?.trim() ?? '';
    if (expId.isNotEmpty || expKey.isNotEmpty) {
      for (var i = 0; i < liveChapters.length; i++) {
        final c = liveChapters[i];
        final idHit = expId.isNotEmpty && (c.id?.trim() ?? '') == expId;
        final keyHit =
            expKey.isNotEmpty &&
            (liveRawKeys[i] == expKey || liveCanonKeys[i] == expKey);
        if (idHit || keyHit) {
          final sameAsSaved =
              savedKey.isNotEmpty &&
              (liveRawKeys[i] == savedKey ||
                  liveCanonKeys[i] == savedKey ||
                  bookLegacyChapterKeys[savedKey] == liveRawKeys[i]);
          return ReaderChapterResolution(
            kind: ReaderChapterResolutionKind.matched,
            chapterIndex: i,
            resolvedChapterKey: liveRawKeys[i],
            preservesSavedPosition: sameAsSaved,
          );
        }
      }
      if (followRecord != null) {
        for (final tc in followRecord.chapters) {
          if ((expId.isNotEmpty &&
                  (tc.internalId == expId || tc.sourceChapterId == expId)) ||
              (expKey.isNotEmpty && tc.matchesChapterKey(expKey))) {
            final loc = locateTrackedInLive(tc, liveChapters);
            if (loc.index != null) {
              final idx = loc.index!;
              final sameAsSaved =
                  savedKey.isNotEmpty && tc.matchesChapterKey(savedKey);
              return ReaderChapterResolution(
                kind: ReaderChapterResolutionKind.matched,
                chapterIndex: idx,
                matchedTrackedChapter: tc,
                resolvedChapterKey: liveRawKeys[idx],
                preservesSavedPosition: sameAsSaved,
              );
            }
          }
        }
      }
    }

    // 1. Ambiguous match guard FIRST (H11 / M2-D): never silently pick one of
    // duplicate-title chapters whose URLs changed!
    if (savedKey.isNotEmpty && followRecord != null) {
      for (final ambig in followRecord.ambiguousMatches) {
        final ambigMatch =
            ambig.existingChapterId == savedKey ||
            (ambig.existingUrl.isNotEmpty &&
                TrackedChapter.computeKey(ambig.existingUrl) == savedKey) ||
            (ambig.existingTitle.isNotEmpty &&
                TrackedChapter.computeKey(ambig.existingTitle) == savedKey) ||
            followRecord.chapters.any(
              (tc) =>
                  tc.internalId == ambig.existingChapterId &&
                  tc.matchesChapterKey(savedKey),
            );
        if (ambigMatch) {
          return ReaderChapterResolution(
            kind: ReaderChapterResolutionKind.ambiguous,
            ambiguousMatch: ambig,
            preservesSavedPosition: false,
          );
        }
      }
    }

    // 2. Direct exact / canonical URL / book.legacyChapterKeys match in live TOC.
    if (savedKey.isNotEmpty) {
      final mapped = bookLegacyChapterKeys[savedKey]?.trim() ?? '';
      final candidates = <String>[
        savedKey,
        if (mapped.isNotEmpty && mapped != savedKey) mapped,
      ];
      for (final cand in candidates) {
        final exactIdx = liveRawKeys.indexOf(cand);
        if (exactIdx >= 0) {
          final tc = _findTrackedForLive(followRecord, liveChapters[exactIdx]);
          final newKey = liveRawKeys[exactIdx];
          return ReaderChapterResolution(
            kind: ReaderChapterResolutionKind.matched,
            chapterIndex: exactIdx,
            matchedTrackedChapter: tc,
            resolvedChapterKey: newKey,
            preservesSavedPosition: true,
            legacyKeyUpdates: _buildLegacyUpdates(
              savedKey: savedKey,
              newKey: newKey,
              tracked: tc,
            ),
          );
        }
        final canonIdx = liveCanonKeys.indexOf(cand);
        if (canonIdx >= 0) {
          final tc = _findTrackedForLive(followRecord, liveChapters[canonIdx]);
          final newKey = liveRawKeys[canonIdx];
          return ReaderChapterResolution(
            kind: ReaderChapterResolutionKind.matched,
            chapterIndex: canonIdx,
            matchedTrackedChapter: tc,
            resolvedChapterKey: newKey,
            preservesSavedPosition: true,
            legacyKeyUpdates: _buildLegacyUpdates(
              savedKey: savedKey,
              newKey: newKey,
              tracked: tc,
            ),
          );
        }
      }
    }

    // 3. Unified follow-record lookup (handles rename + re-URL + prepend + reverse + removal!).
    if (savedKey.isNotEmpty && followRecord != null) {
      final titleCounts = <String, int>{};
      for (final c in followRecord.chapters) {
        final t = c.title.trim();
        titleCounts[t] = (titleCounts[t] ?? 0) + 1;
      }
      for (final tc in followRecord.chapters) {
        if (!tc.matchesChapterKey(savedKey)) continue;
        final loc = locateTrackedInLive(
          tc,
          liveChapters,
          trackedSameTitleCount: titleCounts[tc.title.trim()] ?? 1,
        );
        if (loc.index != null) {
          final idx = loc.index!;
          final newKey = liveRawKeys[idx];
          return ReaderChapterResolution(
            kind: ReaderChapterResolutionKind.matched,
            chapterIndex: idx,
            matchedTrackedChapter: tc,
            resolvedChapterKey: newKey,
            preservesSavedPosition: true,
            legacyKeyUpdates: _buildLegacyUpdates(
              savedKey: savedKey,
              newKey: newKey,
              tracked: tc,
            ),
          );
        }
        if (loc.duplicateTitleCandidates.isNotEmpty) {
          return ReaderChapterResolution(
            kind: ReaderChapterResolutionKind.ambiguous,
            ambiguousMatch: AmbiguousChapterMatch(
              existingChapterId: tc.internalId,
              existingTitle: tc.title,
              existingUrl: tc.url,
              candidates: loc.duplicateTitleCandidates,
            ),
            preservesSavedPosition: false,
          );
        }
        return ReaderChapterResolution(
          kind: ReaderChapterResolutionKind.removedBySource,
          removedTrackedChapter: tc,
          preservesSavedPosition: false,
        );
      }

      for (final rc in followRecord.removedChapters) {
        if (!rc.matchesChapterKey(savedKey)) continue;
        final loc = locateTrackedInLive(rc, liveChapters);
        if (loc.index != null) {
          final idx = loc.index!;
          final newKey = liveRawKeys[idx];
          return ReaderChapterResolution(
            kind: ReaderChapterResolutionKind.matched,
            chapterIndex: idx,
            matchedTrackedChapter: rc,
            resolvedChapterKey: newKey,
            preservesSavedPosition: true,
            legacyKeyUpdates: _buildLegacyUpdates(
              savedKey: savedKey,
              newKey: newKey,
              tracked: rc,
            ),
          );
        }
        return ReaderChapterResolution(
          kind: ReaderChapterResolutionKind.removedBySource,
          removedTrackedChapter: rc,
          preservesSavedPosition: false,
        );
      }
    }

    // 4. Unmatched explicit chapter key: NEVER silently jump to an adjacent
    // chapter (e.g. C10) and overwrite the user's saved position!
    if (savedKey.isNotEmpty) {
      return const ReaderChapterResolution(
        kind: ReaderChapterResolutionKind.removedBySource,
        preservesSavedPosition: false,
      );
    }

    // 5. No saved chapter key (first open or pre-key legacy record).
    final safeIdx = fallbackIndex.clamp(0, liveChapters.length - 1);
    final tc = _findTrackedForLive(followRecord, liveChapters[safeIdx]);
    return ReaderChapterResolution(
      kind: ReaderChapterResolutionKind.fallback,
      chapterIndex: safeIdx,
      matchedTrackedChapter: tc,
      resolvedChapterKey: liveRawKeys[safeIdx],
      preservesSavedPosition:
          fallbackIndex >= 0 && fallbackIndex < liveChapters.length,
    );
  }

  static TrackedChapter? _findTrackedForLive(
    MangaFollowRecord? record,
    MangaChapter live,
  ) {
    if (record == null) return null;
    final sid = live.id?.trim() ?? '';
    final cu = SourceIdentity.normalizeChapterUrl(live.url);
    for (final tc in record.chapters) {
      if (sid.isNotEmpty && tc.sourceChapterId == sid) return tc;
      if (cu.isNotEmpty && SourceIdentity.normalizeChapterUrl(tc.url) == cu) {
        return tc;
      }
    }
    return null;
  }

  static Map<String, String> _buildLegacyUpdates({
    required String savedKey,
    required String newKey,
    TrackedChapter? tracked,
  }) {
    final out = <String, String>{};
    if (savedKey.isNotEmpty && savedKey != newKey) {
      out[savedKey] = newKey;
    }
    if (tracked != null) {
      if (tracked.internalId.isNotEmpty && tracked.internalId != newKey) {
        out[tracked.internalId] = newKey;
      }
      for (final lk in tracked.legacyKeys) {
        if (lk.isNotEmpty && lk != newKey) {
          out[lk] = newKey;
        }
      }
    }
    return out;
  }
}
