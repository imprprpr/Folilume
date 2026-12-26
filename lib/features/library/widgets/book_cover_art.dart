import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../../core/models/book.dart';

/// Displays an extracted cover image or a refined Google editorial typographic cover.
/// Avoids sync filesystem checks in [build] and caps decoded image dimensions via
/// [cacheWidth] for silky 120fps grid scrolling.
class BookCoverArt extends StatelessWidget {
  const BookCoverArt({
    super.key,
    required this.book,
    this.borderRadius = 14,
    this.showBadge = true,
    this.decodeWidth = 360,
  });

  final BookItem book;
  final double borderRadius;
  final bool showBadge;
  final int decodeWidth;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final localCover = book.coverPath;
    final remoteCover = book.remoteCoverUrl;
    final localIsAnim =
        localCover != null &&
        (book.format == BookFormat.animatedMedia ||
            localCover.toLowerCase().endsWith('.gif') ||
            localCover.toLowerCase().endsWith('.apng'));
    final remoteIsAnim =
        remoteCover != null &&
        (remoteCover.toLowerCase().split('?').first.endsWith('.gif') ||
            remoteCover.toLowerCase().split('?').first.endsWith('.apng'));

    return RepaintBoundary(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(borderRadius),
        child: ColoredBox(
          color: scheme.surfaceContainerHigh,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (localCover != null && localCover.isNotEmpty)
                Image.file(
                  File(localCover),
                  fit: BoxFit.cover,
                  cacheWidth: localIsAnim ? null : decodeWidth,
                  gaplessPlayback: true,
                  filterQuality: FilterQuality.medium,
                  frameBuilder: (ctx, child, frame, wasSync) {
                    if (wasSync) return child;
                    return Stack(
                      fit: StackFit.expand,
                      children: [
                        if (frame == null) _GeneratedCover(book: book),
                        AnimatedOpacity(
                          opacity: frame == null ? 0.0 : 1.0,
                          duration: const Duration(milliseconds: 180),
                          curve: Curves.easeOut,
                          child: child,
                        ),
                      ],
                    );
                  },
                  errorBuilder: (_, _, _) => _GeneratedCover(book: book),
                )
              else if (remoteCover != null && remoteCover.trim().isNotEmpty)
                Image.network(
                  remoteCover,
                  fit: BoxFit.cover,
                  cacheWidth: remoteIsAnim ? null : decodeWidth,
                  gaplessPlayback: true,
                  filterQuality: FilterQuality.medium,
                  headers: book.remoteHeaders.isEmpty
                      ? null
                      : book.remoteHeaders,
                  frameBuilder: (ctx, child, frame, wasSync) {
                    if (wasSync) return child;
                    return Stack(
                      fit: StackFit.expand,
                      children: [
                        _GeneratedCover(book: book),
                        AnimatedOpacity(
                          opacity: frame == null ? 0.0 : 1.0,
                          duration: const Duration(milliseconds: 220),
                          curve: Curves.easeOut,
                          child: child,
                        ),
                      ],
                    );
                  },
                  errorBuilder: (_, _, _) => _GeneratedCover(book: book),
                )
              else
                _GeneratedCover(book: book),
              if (showBadge)
                Positioned(
                  top: 7,
                  left: 7,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.52),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      book.format.badge,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.2,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GeneratedCover extends StatelessWidget {
  const _GeneratedCover({required this.book});

  final BookItem book;

  @override
  Widget build(BuildContext context) {
    final base = book.accentColor;
    final hsl = HSLColor.fromColor(base);
    final lighter = hsl
        .withHue((hsl.hue + 18) % 360)
        .withLightness((hsl.lightness + 0.14).clamp(0.0, 0.85))
        .toColor();
    final darker = hsl
        .withLightness((hsl.lightness - 0.14).clamp(0.08, 1.0))
        .toColor();

    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [darker, base, lighter],
        ),
      ),
      padding: const EdgeInsets.all(12),
      child: LayoutBuilder(
        builder: (context, size) {
          if (size.maxWidth < 50 ||
              size.maxHeight < MediaQuery.textScalerOf(context).scale(80)) {
            return const Center(
              child: FittedBox(
                child: Icon(Icons.menu_book_rounded, color: Colors.white),
              ),
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Text(
                book.title,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                  height: 1.25,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                book.author,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.82),
                  fontSize: 11.5,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
