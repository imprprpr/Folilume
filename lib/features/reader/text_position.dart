import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';
import '../../core/parsers/book_content.dart';

typedef TextHit = ({int chapter, int block, int start, int end});

/// Cache only the current block's grapheme boundaries during scrolling.
class TextPositionIndex {
  String? _text;
  final _ends = <int>[];
  int boundary(String text, int offset, {bool roundUp = false}) {
    if (offset <= 0) return 0;
    if (offset >= text.length) return text.length;
    if (!identical(text, _text)) {
      _text = text;
      _ends.clear();
      _ends.add(0);
      for (final cluster in text.characters) {
        _ends.add(_ends.last + cluster.length);
      }
    }
    var lo = 0, hi = _ends.length - 1;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (_ends[mid] < offset) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return _ends[lo] == offset || roundUp ? _ends[lo] : _ends[lo - 1];
  }

  ReadingLocation anchor(
    BookChapter chapter,
    String revision,
    String key,
    int block,
    int offset,
  ) {
    final b = chapter.blocks[block];
    final start = boundary(b.text, offset);
    final context = b.text.isEmpty
        ? b.caption ?? ''
        : b.text.substring(start, boundary(b.text, start + 64, roundUp: true));
    return ReadingLocation(
      kind: LocationKind.text,
      revision: revision,
      chapterKey: key,
      block: block,
      offset: start,
      context: context,
    );
  }

  static Iterable<TextHit> search(
    List<BookChapter> chapters,
    String query,
  ) sync* {
    if (query.trim().isEmpty) return;
    final pattern = RegExp(
      RegExp.escape(query.trim()),
      caseSensitive: false,
      unicode: true,
    );
    final index = TextPositionIndex();
    for (final (c, chapter) in chapters.indexed) {
      for (final (i, b) in chapter.blocks.indexed) {
        for (final match in pattern.allMatches(b.text)) {
          yield (
            chapter: c,
            block: i,
            start: index.boundary(b.text, match.start),
            end: index.boundary(b.text, match.end, roundUp: true),
          );
        }
      }
    }
  }
}

/// Coordinates are measured from the laid-out paragraph, including column
/// position and text scaling. Image/divider blocks have no text offset.
class ScrollTextIndex {
  final keys = <GlobalKey>[];
  final selected = <int, int>{};
  void reset(int count) {
    selected.clear();
    keys.clear();
    keys.addAll(List.generate(count, (_) => GlobalKey()));
  }

  RenderBox? box(int i) {
    final render = keys[i].currentContext?.findRenderObject();
    return render is RenderBox && render.attached && render.hasSize
        ? render
        : null;
  }

  RenderParagraph? paragraph(RenderObject render) {
    if (render is RenderParagraph) return render;
    RenderParagraph? result;
    render.visitChildren((child) {
      result ??= paragraph(child);
    });
    return result;
  }

  int indent(ContentBlock b) =>
      b.type == ContentBlockType.paragraph && !b.centered ? 2 : 0;
  // Measure relative to the scroll viewport. The route can still be scaled
  // or translated by its opening transition when the first frame is laid out.
  Offset _inViewport(RenderBox box, [Offset point = Offset.zero]) =>
      box.localToGlobal(point, ancestor: RenderAbstractViewport.maybeOf(box));
  double? top(BookChapter chapter, ReadingLocation location) {
    if (location.block >= keys.length) return null;
    final b = box(location.block);
    if (b == null) return null;
    final p = paragraph(b);
    if (p == null) return _inViewport(b).dy;
    final offset = location.offset + indent(chapter.blocks[location.block]);
    final caret = p.getOffsetForCaret(TextPosition(offset: offset), Rect.zero);
    return _inViewport(p, caret).dy;
  }

  (int, int)? first(BookChapter chapter, double y, {int? prefer}) {
    final count = keys.length;
    final mid = (count / 2).ceil();
    final right =
        prefer != null &&
        prefer >= mid &&
        mid < count &&
        box(mid) != null &&
        box(0) != null &&
        box(mid)!.localToGlobal(Offset.zero).dx >
            box(0)!.localToGlobal(Offset.zero).dx + 40;
    for (var n = 0; n < count; n++) {
      final i = right ? (n + mid) % count : n;
      final b = box(i);
      if (b == null || _inViewport(b).dy + b.size.height <= y) {
        continue;
      }
      final p = paragraph(b);
      if (p == null || _inViewport(p).dy >= y) return (i, 0);
      final pos = p.getPositionForOffset(Offset(0, y + 1 - _inViewport(p).dy));
      final offset = pos.offset - indent(chapter.blocks[i]);
      return (i, offset.clamp(0, chapter.blocks[i].text.length));
    }
    return count == 0 ? null : (count - 1, 0);
  }
}

class TrackedSelection extends StatefulWidget {
  const TrackedSelection({
    super.key,
    required this.index,
    required this.block,
    required this.child,
  });
  final ScrollTextIndex index;
  final int block;
  final Widget child;
  @override
  State<TrackedSelection> createState() => _TrackedSelectionState();
}

class _TrackedSelectionState extends State<TrackedSelection> {
  final notifier = SelectionListenerNotifier();
  @override
  void initState() {
    super.initState();
    notifier.addListener(_update);
  }

  void _update() {
    if (!notifier.registered) return;
    final range = notifier.selection.range;
    if (range == null || range.startOffset == range.endOffset) {
      widget.index.selected.remove(widget.block);
    } else {
      widget.index.selected[widget.block] = range.startOffset < range.endOffset
          ? range.startOffset
          : range.endOffset;
    }
  }

  @override
  void dispose() {
    notifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      SelectionListener(selectionNotifier: notifier, child: widget.child);
}
