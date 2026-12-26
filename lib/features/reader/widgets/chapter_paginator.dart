import 'package:material_ui/material_ui.dart';

import '../../../core/parsers/book_content.dart';

/// Represents one measured screen-sized page of reflowable content blocks.
class ChapterPage {
  const ChapterPage({
    required this.pageIndex,
    required this.blocks,
    this.isFirstPageOfChapter = false,
    this.isIllustrationPlatePage = false,
  });

  final int pageIndex;
  final List<ContentBlock> blocks;
  final bool isFirstPageOfChapter;
  final bool isIllustrationPlatePage;
}

/// Line-accurate paginator using Flutter's [TextPainter] so long paragraphs break
/// cleanly across page boundaries with zero vertical overflow.
class ChapterPaginator {
  const ChapterPaginator._();

  static TextStyle buildBodyStyle({
    required Color color,
    required double fontSize,
    required double lineHeight,
    required bool useSerifFont,
  }) {
    return TextStyle(
      color: color,
      fontSize: fontSize,
      height: lineHeight,
      fontFamily: useSerifFont ? 'SimSun' : null,
      fontFamilyFallback: useSerifFont
          ? const [
              'Songti SC',
              'Noto Serif CJK SC',
              'STSong',
              'Georgia',
              'serif',
            ]
          : const [
              'Microsoft YaHei UI',
              'PingFang SC',
              'Noto Sans CJK SC',
              'sans-serif',
            ],
    );
  }

  // Reserve the same space in the measuring and rendering passes.
  static double inlineHeight(ContentBlock block, double width, double height) {
    final ratio = block.aspectRatio;
    final natural = ratio != null && ratio > 0 ? width / ratio : height * .45;
    final cap = (height * (block.isWideSpread ? .54 : .60)).clamp(160.0, 520.0);
    final caption = block.caption?.trim().isNotEmpty == true ? 44.0 : 0.0;
    final desired = block.isSmallOrnament
        ? (block.imageHeight?.toDouble() ?? 96).clamp(48.0, 128.0)
        : natural.clamp(140.0, cap);
    return (desired + caption).clamp(1.0, (height - 74).clamp(1.0, height));
  }

  static List<ChapterPage> paginate({
    required BookChapter chapter,
    required double maxWidth,
    required double maxHeight,
    required double fontSize,
    required double lineHeight,
    required bool useSerifFont,
    required TextDirection textDirection,
  }) {
    if (maxWidth <= 40 || maxHeight <= 80) {
      return [
        ChapterPage(
          pageIndex: 0,
          blocks: chapter.blocks,
          isFirstPageOfChapter: true,
        ),
      ];
    }

    final bodyStyle = buildBodyStyle(
      color: Colors.black,
      fontSize: fontSize,
      lineHeight: lineHeight,
      useSerifFont: useSerifFont,
    );

    final pages = <ChapterPage>[];
    var currentBlocks = <ContentBlock>[];
    // Reserve small header space on page 0 for chapter indicator
    var usedHeight = 46.0;

    void finishPage() {
      if (currentBlocks.isEmpty) return;
      pages.add(
        ChapterPage(
          pageIndex: pages.length,
          blocks: List<ContentBlock>.from(currentBlocks),
          isFirstPageOfChapter: pages.isEmpty,
        ),
      );
      currentBlocks = <ContentBlock>[];
      usedHeight = 0.0;
    }

    double measureText(String text, TextStyle style, double width) {
      final tp = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: textDirection,
      )..layout(maxWidth: width);
      final h = tp.height;
      tp.dispose();
      return h;
    }

    for (final block in chapter.blocks) {
      if (block.type == ContentBlockType.divider) {
        const h = 32.0;
        if (usedHeight + h > maxHeight && currentBlocks.isNotEmpty) {
          finishPage();
        }
        currentBlocks.add(block);
        usedHeight += h;
        continue;
      }

      if (block.type == ContentBlockType.image) {
        if (block.imageBytes == null || block.imageBytes!.isEmpty) continue;
        // Full-page portrait inserts / color plates (彩插 / 整页插图) get a
        // dedicated centered plate page just like a printed light novel.
        if (block.isBookPlate) {
          if (currentBlocks.isNotEmpty) {
            finishPage();
          }
          pages.add(
            ChapterPage(
              pageIndex: pages.length,
              blocks: [block],
              isFirstPageOfChapter: pages.isEmpty,
              isIllustrationPlatePage: true,
            ),
          );
          usedHeight = 0.0;
          continue;
        }

        final totalH = inlineHeight(block, maxWidth, maxHeight) + 28.0;
        if (usedHeight + totalH > maxHeight && currentBlocks.isNotEmpty) {
          finishPage();
        }
        currentBlocks.add(block);
        usedHeight += totalH;
        continue;
      }

      if (block.type == ContentBlockType.heading1 ||
          block.type == ContentBlockType.heading2 ||
          block.type == ContentBlockType.heading3) {
        final mult = block.type == ContentBlockType.heading1
            ? 1.44
            : block.type == ContentBlockType.heading2
            ? 1.24
            : 1.12;
        final style = bodyStyle.copyWith(
          fontSize: fontSize * mult,
          fontWeight: FontWeight.w700,
          height: 1.38,
        );
        final h = measureText(block.text, style, maxWidth) + 28;
        if (usedHeight + h > maxHeight && currentBlocks.isNotEmpty) {
          finishPage();
        }
        currentBlocks.add(block);
        usedHeight += h;
        continue;
      }

      if (block.type == ContentBlockType.quote) {
        final h =
            measureText(
              block.text,
              bodyStyle.copyWith(fontStyle: FontStyle.italic),
              (maxWidth - 32).clamp(1, maxWidth),
            ) +
            36;
        if (usedHeight + h > maxHeight && currentBlocks.isNotEmpty) {
          finishPage();
        }
        currentBlocks.add(block);
        usedHeight += h;
        continue;
      }

      // Keep the source text intact. Indentation belongs to the first visual
      // fragment only. Measure a bounded window instead of the whole suffix.
      const paragraphGap = 13.0;
      final text = block.text;
      final clusters = text.characters.iterator;
      var start = 0;
      var end = 0;
      final boundaries = <int>[];
      while (start < text.length) {
        final available = maxHeight - usedHeight;
        if (currentBlocks.isNotEmpty &&
            available < fontSize * lineHeight + paragraphGap) {
          finishPage();
          continue;
        }
        while (end < text.length && end - start < 2048 && clusters.moveNext()) {
          end += clusters.current.length;
          boundaries.add(end);
        }
        final prefix = (start == 0 && !block.centered) ? '　　' : '';
        final painter = TextPainter(
          text: TextSpan(
            text: prefix + text.substring(start, end),
            style: bodyStyle,
          ),
          textDirection: textDirection,
        )..layout(maxWidth: maxWidth);
        final lines = painter.computeLineMetrics();
        var height = 0.0;
        var fits = 0;
        for (final line in lines) {
          if (height + line.height + paragraphGap > available) break;
          height += line.height;
          fits++;
        }
        if (fits == 0 && currentBlocks.isNotEmpty) {
          painter.dispose();
          finishPage();
          continue;
        }
        var limit = end;
        if (fits < lines.length && lines.isNotEmpty) {
          final line = lines[fits == 0 ? 0 : fits - 1];
          final middle = Offset(
            line.left + line.width / 2,
            line.baseline - line.ascent / 2,
          );
          final range = painter.getLineBoundary(
            painter.getPositionForOffset(middle),
          );
          limit = start + range.end - prefix.length;
        }
        painter.dispose();
        // Even a viewport shorter than one line consumes a whole grapheme.
        final cut = boundaries.lastWhere(
          (b) => b <= limit,
          orElse: () => boundaries.first,
        );
        currentBlocks.add(
          ContentBlock(
            type: ContentBlockType.paragraph,
            text: text.substring(start, cut),
            indent: start == 0 && !block.centered,
            centered: block.centered,
          ),
        );
        boundaries.removeRange(0, boundaries.indexOf(cut) + 1);
        start = cut;
        usedHeight += height + paragraphGap;
        if (start < text.length || fits == 0) finishPage();
      }
    }

    finishPage();

    if (pages.isEmpty) {
      pages.add(
        ChapterPage(
          pageIndex: 0,
          blocks: chapter.blocks,
          isFirstPageOfChapter: true,
        ),
      );
    }

    return pages;
  }
}
