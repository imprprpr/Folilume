import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/book.dart';
import 'safe_index.dart';

/// High-frequency reading progress record stored separately from the
/// low-frequency book catalog (`library_index.json`) keyed by stable `bookId`.
@immutable
class ReadingProgressRecord {
  const ReadingProgressRecord({
    required this.bookId,
    required this.progress,
    required this.currentChapterIndex,
    required this.currentPage,
    this.scrollFraction,
    this.chapterTitle,
    this.location,
    this.lastOpenedAt,
    required this.updatedAtMicros,
  });

  factory ReadingProgressRecord.fromBook(
    BookItem book, {
    int? updatedAtMicros,
  }) => ReadingProgressRecord(
    bookId: book.id,
    progress: book.progress,
    currentChapterIndex: book.currentChapterIndex,
    currentPage: book.currentPage,
    scrollFraction: book.scrollFraction,
    chapterTitle: book.chapterTitle,
    location: book.location,
    lastOpenedAt: book.lastOpenedAt,
    updatedAtMicros:
        updatedAtMicros ??
        book.lastOpenedAt?.microsecondsSinceEpoch ??
        DateTime.now().microsecondsSinceEpoch,
  );

  factory ReadingProgressRecord.fromJson(Map<String, dynamic> json) {
    final id = json['bookId'] as String? ?? '';
    if (id.isEmpty) {
      throw const FormatException('进度记录缺少 bookId');
    }
    return ReadingProgressRecord(
      bookId: id,
      progress: ((json['progress'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0),
      currentChapterIndex: (json['currentChapterIndex'] as num?)?.toInt() ?? 0,
      currentPage: (json['currentPage'] as num?)?.toInt() ?? 1,
      scrollFraction: (json['scrollFraction'] as num?)?.toDouble(),
      chapterTitle: json['chapterTitle'] as String?,
      location: ReadingLocation.parse(json['location']),
      lastOpenedAt: json['lastOpenedAt'] != null
          ? DateTime.tryParse(json['lastOpenedAt'] as String)
          : null,
      updatedAtMicros: (json['updatedAtMicros'] as num?)?.toInt() ?? 0,
    );
  }

  final String bookId;
  final double progress;
  final int currentChapterIndex;
  final int currentPage;
  final double? scrollFraction;
  final String? chapterTitle;
  final ReadingLocation? location;
  final DateTime? lastOpenedAt;
  final int updatedAtMicros;

  Map<String, dynamic> toJson() => {
    'bookId': bookId,
    'progress': progress,
    'currentChapterIndex': currentChapterIndex,
    'currentPage': currentPage,
    if (scrollFraction != null) 'scrollFraction': scrollFraction,
    if (chapterTitle != null) 'chapterTitle': chapterTitle,
    if (location != null) 'location': location!.toJson(),
    if (lastOpenedAt != null) 'lastOpenedAt': lastOpenedAt!.toIso8601String(),
    'updatedAtMicros': updatedAtMicros,
  };

  /// Merges this high-frequency progress record onto a low-frequency catalog
  /// [book] if this record is at least as recent as the catalog's timestamp.
  /// Catalog-owned fields (title, bookmarks, collections, favorites, cover) are
  /// never overwritten.
  BookItem applyTo(BookItem book) {
    final catalogMicros = book.lastOpenedAt?.microsecondsSinceEpoch ?? 0;
    if (updatedAtMicros < catalogMicros) {
      return book;
    }
    return book.copyWith(
      progress: progress,
      currentChapterIndex: currentChapterIndex,
      currentPage: currentPage,
      scrollFraction: scrollFraction,
      clearScrollFraction: scrollFraction == null,
      chapterTitle: chapterTitle ?? book.chapterTitle,
      location: location,
      clearLocation: location == null,
      lastOpenedAt: lastOpenedAt ?? book.lastOpenedAt,
    );
  }
}

@immutable
class ReadingProgressSnapshot {
  const ReadingProgressSnapshot({
    this.schemaVersion = 1,
    this.records = const {},
    this.deletedIds = const {},
  });

  final int schemaVersion;
  final Map<String, ReadingProgressRecord> records;
  final Set<String> deletedIds;
}

/// Crash-safe, serially-queued store for `reading_progress.json`.
/// Mirrors [SafeIndex] guarantees:
/// - Validates JSON before rotating `.bak` and atomically replacing primary;
/// - Recovers from `.bak` while preserving `.damaged-*`;
/// - Never silently resets to empty when both primary and `.bak` are corrupt.
class ReadingProgressStore {
  ReadingProgressStore(this.resolve);

  static const int currentSchemaVersion = 1;
  static const int _maxDeletedTombstones = 2000;

  final Future<File> Function() resolve;
  final _queue = SerialQueue();

  bool recovered = false;
  int writeCount = 0;
  int lastWriteBytes = 0;
  int totalWriteBytes = 0;
  int backupWriteBytes = 0;

  ReadingProgressSnapshot? _cache;

  Future<ReadingProgressSnapshot> load() => _queue.run(_loadUnlocked);

  Future<ReadingProgressSnapshot> peek() =>
      _queue.run(() => _loadUnlocked(repair: false));
  Future<ReadingProgressSnapshot> _loadUnlocked({bool repair = true}) async {
    final file = await resolve();
    final backup = File('${file.path}.bak');
    final exists = await file.exists();
    if (!exists && !await backup.exists()) {
      const empty = ReadingProgressSnapshot();
      if (repair) _cache = empty;
      return empty;
    }
    if (exists) {
      try {
        final raw = utf8.decode(await file.readAsBytes());
        final parsed = _decodeSnapshot(raw);
        if (repair) _cache = parsed;
        return parsed;
      } on FileSystemException {
        rethrow;
      } catch (_) {
        if (!await backup.exists()) rethrow;
      }
    }
    final raw = await backup.readAsString();
    final parsed = _decodeSnapshot(raw);
    if (!repair) return parsed;
    if (exists) {
      await file.copy(
        '${file.path}.damaged-${DateTime.now().microsecondsSinceEpoch}',
      );
    }
    await _replace(file, raw);
    recovered = true;
    _cache = parsed;
    return parsed;
  }

  /// Upserts only dirty progress records and commits `reading_progress.json`.
  /// Ignores any record whose `bookId` is in `deletedIds` so stale async
  /// callbacks can never resurrect a deleted book's progress.
  Future<void> upsertMany(Map<String, ReadingProgressRecord> dirty) =>
      _queue.run(() async {
        if (dirty.isEmpty) return;
        final base = _cache ?? await _loadUnlocked();
        final nextRecords = Map<String, ReadingProgressRecord>.from(
          base.records,
        );
        var changed = false;
        for (final entry in dirty.entries) {
          if (base.deletedIds.contains(entry.key)) continue;
          final existing = nextRecords[entry.key];
          if (existing == null ||
              entry.value.updatedAtMicros >= existing.updatedAtMicros) {
            nextRecords[entry.key] = entry.value;
            changed = true;
          }
        }
        if (!changed) return;
        final next = ReadingProgressSnapshot(
          schemaVersion: currentSchemaVersion,
          records: nextRecords,
          deletedIds: base.deletedIds,
        );
        await _writeUnlocked(next);
      });

  /// Marks [bookIds] as deleted and removes their progress records.
  Future<void> removeBooks(Iterable<String> bookIds) => _queue.run(() async {
    final ids = bookIds.where((id) => id.isNotEmpty).toSet();
    if (ids.isEmpty) return;
    final base = _cache ?? await _loadUnlocked();
    final nextRecords = Map<String, ReadingProgressRecord>.from(base.records)
      ..removeWhere((k, _) => ids.contains(k));
    final nextDeleted = <String>{...base.deletedIds, ...ids};
    while (nextDeleted.length > _maxDeletedTombstones) {
      nextDeleted.remove(nextDeleted.first);
    }
    final next = ReadingProgressSnapshot(
      schemaVersion: currentSchemaVersion,
      records: nextRecords,
      deletedIds: nextDeleted,
    );
    await _writeUnlocked(next);
  });

  /// Clears a tombstone when a previously deleted book is explicitly re-imported.
  Future<void> unmarkDeleted(Iterable<String> bookIds) => _queue.run(() async {
    final ids = bookIds.where((id) => id.isNotEmpty).toSet();
    if (ids.isEmpty) return;
    final base = _cache ?? await _loadUnlocked();
    if (base.deletedIds.intersection(ids).isEmpty) return;
    final nextDeleted = Set<String>.from(base.deletedIds)..removeAll(ids);
    final next = ReadingProgressSnapshot(
      schemaVersion: currentSchemaVersion,
      records: base.records,
      deletedIds: nextDeleted,
    );
    await _writeUnlocked(next);
  });

  /// Replaces the entire progress store atomically (used by P5 restore).
  Future<void> replaceAll(ReadingProgressSnapshot snapshot) =>
      _queue.run(() => _writeUnlocked(snapshot));

  void invalidateCache() {
    _cache = null;
  }

  Future<void> _writeUnlocked(ReadingProgressSnapshot snapshot) async {
    final file = await resolve();
    final backup = File('${file.path}.bak');
    final encoded = encodeSnapshot(snapshot);
    // Validate round-trip before touching disk.
    _decodeSnapshot(encoded);

    if (await file.exists()) {
      final previous = await file.readAsString();
      _decodeSnapshot(previous);
      if (previous == encoded) {
        _cache = snapshot;
        return;
      }
      await _replace(backup, previous);
      backupWriteBytes += utf8.encode(previous).length;
    } else if (await backup.exists()) {
      throw StateError('进度索引缺失，请先恢复备份');
    }

    await _replace(file, encoded);
    final bytesLen = utf8.encode(encoded).length;
    writeCount++;
    lastWriteBytes = bytesLen;
    totalWriteBytes += bytesLen;
    _cache = snapshot;
  }

  Future<void> _replace(File file, String raw) async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(raw, flush: true);
    await tmp.rename(file.path);
  }

  static String encodeSnapshot(ReadingProgressSnapshot snapshot) => jsonEncode({
    'v': snapshot.schemaVersion,
    'records': {
      for (final e in snapshot.records.entries) e.key: e.value.toJson(),
    },
    'deletedIds': snapshot.deletedIds.toList(),
  });

  static ReadingProgressSnapshot decodeBackup(String raw) {
    final snapshot = _decodeSnapshot(raw);
    if (snapshot.schemaVersion > currentSchemaVersion) {
      throw const FormatException('不支持的进度版本');
    }
    return snapshot;
  }

  static ReadingProgressSnapshot _decodeSnapshot(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('进度索引格式错误');
    }
    final v = (decoded['v'] as num?)?.toInt();
    if (v == null || v < 1) {
      throw const FormatException('进度索引版本号无效');
    }
    final rawRecords = decoded['records'];
    if (rawRecords is! Map) {
      throw const FormatException('进度索引 records 异常');
    }
    final records = <String, ReadingProgressRecord>{};
    for (final entry in rawRecords.entries) {
      final key = entry.key.toString();
      final val = entry.value;
      if (val is! Map<String, dynamic>) {
        throw const FormatException('单条进度记录损坏');
      }
      records[key] = ReadingProgressRecord.fromJson(val);
    }
    final rawDeleted = decoded['deletedIds'] as List<dynamic>? ?? const [];
    final deletedIds = rawDeleted.map((e) => e.toString()).toSet();
    return ReadingProgressSnapshot(
      schemaVersion: v,
      records: records,
      deletedIds: deletedIds,
    );
  }
}
