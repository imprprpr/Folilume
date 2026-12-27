import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../core/models/book.dart';
import '../library/library_providers.dart';

/// A route owns one session. The library serializes checkpoints and flushes
/// in submission order. A closed route cannot submit late layout callbacks.
class ReaderSession {
  ReaderSession(this.book, {this.target, this.library});
  final BookItem book;
  final BookmarkEntry? target;
  final LibraryNotifier? library;
  bool _closed = false;
  int get chapter => target?.chapterIndex ?? book.currentChapterIndex;
  double? get fraction =>
      target == null ? book.scrollFraction : target!.scrollFraction;
  ReadingLocation? get location {
    final value = target == null ? book.location : target!.location;
    final kind = book.format.isReflowable
        ? LocationKind.text
        : book.format == BookFormat.pdf
        ? LocationKind.pdf
        : LocationKind.comic;
    final revisionOk =
        value?.revision == book.fileHash ||
        (value?.revision != null &&
            book.compatRevisions.contains(value!.revision));
    return value?.kind == kind && revisionOk ? value : null;
  }

  int get page {
    final anchor = location;
    if (anchor != null && anchor.kind != LocationKind.text) return anchor.page;
    return (target?.pageIndex ?? book.currentPage - 1).clamp(0, 0x7fffffff);
  }

  static String key(String identity) =>
      sha256.convert(utf8.encode(identity)).toString();
  static int resolveChapter(
    List<String> keys,
    String? key,
    int fallback, {
    Map<String, String> legacyKeyMap = const {},
  }) {
    if (keys.isEmpty) return 0;
    if (key != null && key.isNotEmpty) {
      final mapped = legacyKeyMap[key];
      final candidates = <String>[
        key,
        if (mapped != null && mapped.isNotEmpty && mapped != key) mapped,
      ];
      for (final candidate in candidates) {
        if (fallback >= 0 &&
            fallback < keys.length &&
            keys[fallback] == candidate) {
          return fallback;
        }
        final index = keys.indexOf(candidate);
        if (index >= 0) return index;
      }
    }
    return fallback.clamp(0, keys.length - 1);
  }

  void checkpoint({
    required ReadingLocation? location,
    required double progress,
    required int currentPage,
    required String chapterTitle,
    int currentChapterIndex = 0,
    double? scrollFraction,
  }) {
    if (_closed) return;
    library?.updateBookProgress(
      bookId: book.id,
      location: location,
      progress: progress,
      currentPage: currentPage,
      currentChapterIndex: currentChapterIndex,
      chapterTitle: chapterTitle,
      scrollFraction: scrollFraction,
    );
  }

  void flush() {
    if (!_closed) library?.flushProgress();
  }

  void close() {
    flush();
    _closed = true;
  }
}
