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
    if (legacyKeys.contains(savedKey)) return true;
    if (url.isNotEmpty && computeKey(url) == savedKey) return true;
    if (title.isNotEmpty && computeKey(title) == savedKey) return true;
    for (final alias in urlAliases) {
      if (alias.isNotEmpty && computeKey(alias) == savedKey) return true;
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
    this.notificationsEnabled = false,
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

  /// User-controlled notification toggle (off by default until opted in).
  final bool notificationsEnabled;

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
    bool? notificationsEnabled,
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
      notificationsEnabled: notificationsEnabled ?? this.notificationsEnabled,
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
    'notificationsEnabled': notificationsEnabled,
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
    notificationsEnabled: json['notificationsEnabled'] as bool? ?? false,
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
  });

  final MangaFollowRecord record;
  final bool isInitialBaseline;
  final List<String> newChapterIds;
  final List<String> removedChapterIds;
  final List<AmbiguousChapterMatch> ambiguousMatches;
  final List<FollowNotificationEvent> pendingNotifications;
}

/// Pure, deterministic chapter identity matching & TOC diff engine (M2-A..M2-F).
class MangaChapterDiffEngine {
  MangaChapterDiffEngine._();

  static const int maxNotifiedEvents = 500;

  static MangaChapterDiffOutcome applySnapshot({
    required MangaFollowRecord existing,
    required List<MangaChapter> incoming,
    DateTime? now,
  }) {
    final clock = now ?? DateTime.now();
    // Deduplicate incoming chapters by identity (sourceChapterId -> normalized URL).
    final deduped = <MangaChapter>[];
    final seenIdentities = <String>{};
    for (final ch in incoming) {
      final sid = ch.id?.trim() ?? '';
      final urlKey = SourceIdentity.normalizeCanonicalUrl(ch.url);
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
      final u = SourceIdentity.normalizeCanonicalUrl(prev.url);
      if (u.isNotEmpty) byCanonUrl[u] = prev;
      for (final a in prev.urlAliases) {
        final au = SourceIdentity.normalizeCanonicalUrl(a);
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

    // Pass 2: Canonical URL / URL alias match (M2-A, M2-B).
    for (var i = 0; i < deduped.length; i++) {
      if (matchedIncomingIndexes.contains(i)) continue;
      final ch = deduped[i];
      final cu = SourceIdentity.normalizeCanonicalUrl(ch.url);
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

    // Build deduplicated notification events ONLY for genuinely new chapters
    // when user opted in to notifications.
    final alreadyNotified = existing.notifiedEventIds.toSet();
    final pendingAlerts = <FollowNotificationEvent>[];
    final nextNotified = List<String>.from(existing.notifiedEventIds);
    if (existing.notificationsEnabled) {
      for (final cid in newIds) {
        final eventId = '${existing.bookId}:$cid';
        if (alreadyNotified.add(eventId)) {
          final ch = normalizedActive.firstWhere((c) => c.internalId == cid);
          pendingAlerts.add(
            FollowNotificationEvent(
              eventId: eventId,
              bookId: existing.bookId,
              bookTitle: existing.bookTitle,
              chapterInternalId: cid,
              chapterTitle: ch.title,
              createdAt: clock,
            ),
          );
          nextNotified.add(eventId);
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
      if (prev.title.trim().isNotEmpty) TrackedChapter.computeKey(prev.title),
      if (incoming.url.trim().isNotEmpty)
        TrackedChapter.computeKey(incoming.url),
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

@immutable
class MangaFollowRefreshResult {
  const MangaFollowRefreshResult({
    required this.record,
    required this.succeeded,
    this.staleDiscarded = false,
    this.cancelled = false,
    this.newChapterCount = 0,
    this.notifications = const [],
    this.errorMessage,
  });

  final MangaFollowRecord record;
  final bool succeeded;
  final bool staleDiscarded;
  final bool cancelled;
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

/// Manages manga following, background chapter refresh with per-source backoff,
/// out-of-order generation guards, read states, and notification deduplication.
class MangaFollowService {
  MangaFollowService({
    required this.store,
    required this.followStore,
    required this.tocFetcher,
    SourceRequestScheduler? scheduler,
    DateTime Function()? clock,
    this.onNotificationsEmitted,
  }) : _scheduler = scheduler ?? SourceRequestScheduler(),
       _clock = clock ?? DateTime.now;

  final LibraryStore store;
  final MangaFollowStore followStore;
  final FollowTocFetcher tocFetcher;
  final SourceRequestScheduler _scheduler;
  final DateTime Function() _clock;
  final void Function(List<FollowNotificationEvent> events)?
  onNotificationsEmitted;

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
      final chapters = await _scheduler.run<List<MangaChapter>>(
        sourceId: current.sourceId.isEmpty ? '_follow' : current.sourceId,
        priority: RequestPriority.background,
        token: reqToken,
        action: () => tocFetcher(current, reqToken),
      );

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
      );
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
