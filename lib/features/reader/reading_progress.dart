import 'dart:async';

import '../../core/models/book.dart';

/// One checkpoint schedule per library. A successful index commit also
/// persists the pending progress, so the owner calls markSaved after it.
class ReadingProgress {
  ReadingProgress(this.flush);
  final Future<void> Function() flush;
  Timer? _idle;
  Timer? _deadline;
  bool _pending = false;
  bool get pending => _pending;

  void markSaved() {
    _pending = false;
    _idle?.cancel();
    _deadline?.cancel();
    _deadline = null;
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
    _idle?.cancel();
    _pending = true;
    _idle = Timer(const Duration(milliseconds: 700), flush);
    _deadline ??= Timer(const Duration(seconds: 5), () {
      _deadline = null;
      flush();
    });
    return books.map((b) {
      if (b.id != bookId) return b;
      return b.copyWith(
        progress: progress.clamp(0.0, 1.0),
        currentChapterIndex: currentChapterIndex ?? b.currentChapterIndex,
        currentPage: currentPage ?? b.currentPage,
        location: location,
        clearLocation: location == null,
        scrollFraction: scrollFraction,
        clearScrollFraction: scrollFraction == null,
        chapterTitle: chapterTitle ?? b.chapterTitle,
        lastOpenedAt: DateTime.now(),
      );
    }).toList();
  }
}
