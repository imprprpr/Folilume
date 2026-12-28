import 'package:material_ui/material_ui.dart';

import '../../core/models/book_source.dart';
import '../../core/motion/folilume_motion.dart';
import '../../core/sources/image_request_headers.dart';
import '../../core/sources/scoped_network_image.dart';

class RemoteBookGridTile extends StatelessWidget {
  const RemoteBookGridTile({
    super.key,
    required this.entry,
    required this.isDownloading,
    required this.onAddToShelf,
    required this.onAddToCollection,
    this.imageHeaders,
    this.imageRequest,
  });

  final RemoteBookEntry entry;
  final bool isDownloading;
  final VoidCallback onAddToShelf;
  final VoidCallback onAddToCollection;
  final Map<String, String>? imageHeaders;
  final ResolvedImageRequest? imageRequest;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final badge = entry.isOnlineManga
        ? '在线漫画'
        : entry.formatExtension.toUpperCase();
    return FolilumeSpringPressable(
      borderRadius: BorderRadius.circular(16),
      pressedScale: 0.955,
      hoverScale: 1.022,
      enableHaptics: true,
      onTap: isDownloading ? null : onAddToShelf,
      onLongPress: isDownloading ? null : onAddToCollection,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: RepaintBoundary(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: ColoredBox(
                  color: scheme.surfaceContainerHigh,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (entry.coverUrl != null)
                        Image(
                          image: buildScopedImageProvider(
                            imageRequest ??
                                ImageRequestHeaders.resolve(
                                  imageUrl: entry.coverUrl!,
                                  fallbackSourceId: entry.sourceId,
                                  perImageHeaders: imageHeaders,
                                ),
                            cacheWidth: 340,
                          ),
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                          filterQuality: FilterQuality.medium,
                          frameBuilder: (ctx, child, frame, wasSync) {
                            if (wasSync) return child;
                            return Stack(
                              fit: StackFit.expand,
                              children: [
                                FallbackRemoteCover(
                                  title: entry.title,
                                  format: badge,
                                ),
                                AnimatedOpacity(
                                  opacity: frame == null ? 0.0 : 1.0,
                                  duration: FolilumeMotion.shortDuration,
                                  curve: FolilumeMotion.emphasizedDecelerate,
                                  child: child,
                                ),
                              ],
                            );
                          },
                          errorBuilder: (_, _, _) => FallbackRemoteCover(
                            title: entry.title,
                            format: badge,
                          ),
                        )
                      else
                        FallbackRemoteCover(title: entry.title, format: badge),
                      Positioned(
                        right: 6,
                        bottom: 6,
                        child: Material(
                          color: scheme.primaryContainer.withValues(
                            alpha: 0.94,
                          ),
                          shape: const CircleBorder(),
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: isDownloading ? null : onAddToShelf,
                            child: Padding(
                              padding: const EdgeInsets.all(7),
                              child: isDownloading
                                  ? const SizedBox(
                                      width: 15,
                                      height: 15,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : Icon(
                                      Icons.add_rounded,
                                      size: 16,
                                      color: scheme.onPrimaryContainer,
                                    ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 7),
          Text(
            entry.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(fontWeight: FontWeight.w600, height: 1.25),
          ),
          const SizedBox(height: 2),
          Text(
            entry.author,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class RemoteBookCard extends StatelessWidget {
  const RemoteBookCard({
    super.key,
    required this.entry,
    required this.isDownloading,
    required this.onAddToShelf,
    this.onAddToCollection,
    this.imageHeaders,
    this.imageRequest,
  });

  final RemoteBookEntry entry;
  final bool isDownloading;
  final VoidCallback onAddToShelf;
  final VoidCallback? onAddToCollection;
  final Map<String, String>? imageHeaders;
  final ResolvedImageRequest? imageRequest;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final badge = entry.isOnlineManga
        ? '在线漫画'
        : entry.formatExtension.toUpperCase();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            RepaintBoundary(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: ColoredBox(
                  color: scheme.surfaceContainerHigh,
                  child: SizedBox(
                    width: 68,
                    height: 98,
                    child: entry.coverUrl != null
                        ? Image(
                            image: buildScopedImageProvider(
                              imageRequest ??
                                  ImageRequestHeaders.resolve(
                                    imageUrl: entry.coverUrl!,
                                    fallbackSourceId: entry.sourceId,
                                    perImageHeaders: imageHeaders,
                                  ),
                              cacheWidth: 220,
                            ),
                            fit: BoxFit.cover,
                            gaplessPlayback: true,
                            filterQuality: FilterQuality.medium,
                            frameBuilder: (ctx, child, frame, wasSync) {
                              if (wasSync) return child;
                              return Stack(
                                fit: StackFit.expand,
                                children: [
                                  FallbackRemoteCover(
                                    title: entry.title,
                                    format: badge,
                                  ),
                                  AnimatedOpacity(
                                    opacity: frame == null ? 0.0 : 1.0,
                                    duration: FolilumeMotion.shortDuration,
                                    curve: FolilumeMotion.emphasizedDecelerate,
                                    child: child,
                                  ),
                                ],
                              );
                            },
                            errorBuilder: (_, _, _) => FallbackRemoteCover(
                              title: entry.title,
                              format: badge,
                            ),
                          )
                        : FallbackRemoteCover(
                            title: entry.title,
                            format: badge,
                          ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.primaryContainer,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          entry.isOnlineManga
                              ? '在线漫画'
                              : entry.formatExtension.toUpperCase(),
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: scheme.onPrimaryContainer,
                          ),
                        ),
                      ),
                      if (entry.language.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Text(
                          entry.language,
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    entry.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    entry.author,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  if (entry.summary.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      entry.summary,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.85),
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: isDownloading ? null : onAddToShelf,
                        icon: isDownloading
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : Icon(
                                entry.isOnlineManga
                                    ? Icons.add_rounded
                                    : Icons.download_rounded,
                                size: 16,
                              ),
                        label: Text(isDownloading ? '处理中…' : '加入书架'),
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                      ),
                      if (onAddToCollection != null) ...[
                        const SizedBox(width: 6),
                        IconButton.outlined(
                          visualDensity: VisualDensity.compact,
                          tooltip: '收入收藏夹',
                          onPressed: isDownloading ? null : onAddToCollection,
                          icon: const Icon(
                            Icons.star_outline_rounded,
                            size: 18,
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class FallbackRemoteCover extends StatelessWidget {
  const FallbackRemoteCover({
    super.key,
    required this.title,
    required this.format,
  });

  final String title;
  final String format;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [scheme.primary, scheme.tertiary],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            format,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 10,
              fontWeight: FontWeight.w600,
            ),
          ),
          Text(
            title,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}
