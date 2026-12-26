import 'dart:async';

import '../../core/models/book.dart';

/// One checkpoint schedule per library. Tracks only the specific `bookId`s
/// with unsaved progress so high-frequency page turns never rewrite the full
/// low-frequency catalog (`library_index.json`).
class ReadingProgress {
  ReadingProgress(this.flush);
  final Future<void> Function() flush;
  Timer? _idle;
  Timer? _deadline;
  bool _pending = false;
  final Set<String> _dirtyBookIds = <String>{};

  bool get pending => _pending;
  Set<String> get dirtyBookIds => Set<String>.unmodifiable(_dirtyBookIds);

  void markSaved({Iterable<String>? savedBookIds}) {
    if (savedBookIds == null) {
      _dirtyBookIds.clear();
    } else {
      _dirtyBookIds.removeAll(savedBookIds);
    }
    if (_dirtyBookIds.isEmpty) {
      _pending = false;
      _idle?.cancel();
      _deadline?.cancel();
      _deadline = null;
    }
  }

  /// Drops pending progress for deleted books so stale checkpoints cannot
  /// resurrect them.
  void discardBooks(Iterable<String> bookIds) {
    _dirtyBookIds.removeAll(bookIds);
    if (_dirtyBookIds.isEmpty) {
      _pending = false;
      _idle?.cancel();
      _deadline?.cancel();
      _deadline = null;
    }
  }

  List<BookItem> record(
    List<BookItem> books, {
    required String bookId,
    required double progress,
    int? currentChapterIndex,
    int? currentPage,
    double? scrollFraction,
    String? chapterTitle,
    ReadingLocation? location,
  }) {
    var matched = false;
    final now = DateTime.now();
    final updated = books.map((b) {
      if (b.id != bookId) return b;
      matched = true;
      return b.copyWith(
        progress: progress.clamp(0.0, 1.0),
        currentChapterIndex: currentChapterIndex ?? b.currentChapterIndex,
        currentPage: currentPage ?? b.currentPage,
        location: location,
        clearLocation: location == null,
        scrollFraction: scrollFraction,
        clearScrollFraction: scrollFraction == null,
        chapterTitle: chapterTitle ?? b.chapterTitle,
        lastOpenedAt: now,
      );
    }).toList();

    if (!matched) return books;

    _idle?.cancel();
    _pending = true;
    _dirtyBookIds.add(bookId);
    _idle = Timer(const Duration(milliseconds: 700), flush);
    _deadline ??= Timer(const Duration(seconds: 5), () {
      _deadline = null;
      flush();
    });
    return updated;
  }
}
