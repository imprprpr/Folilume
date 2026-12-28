import 'dart:ui' show PointerDeviceKind;

import 'package:material_ui/material_ui.dart';

import '../../core/models/book_source.dart';
import '../../core/motion/folilume_motion.dart';
import '../../core/sources/image_request_headers.dart';
import '../../core/sources/source_cookie_store.dart';
import 'discover_providers.dart';

import 'source_actions.dart';
import 'remote_book_cards.dart';

/// Clearly bounded section card for ONE book source's global search results.
/// Books inside scroll smoothly from right to left (horizontal carousel) when
/// results exceed the viewport width.
class SourceSearchCarouselSection extends StatefulWidget {
  const SourceSearchCarouselSection({
    super.key,
    required this.section,
    required this.downloadingIds,
    required this.isDesktop,
    this.globalDefaultUserAgent = '',
    this.cookieStore,
    this.sessionRevision = 0,
    required this.onOpenHome,
    required this.onAddToShelf,
    required this.onAddToCollection,
  });

  final SourceSearchSectionState section;
  final Set<String> downloadingIds;
  final bool isDesktop;
  final String globalDefaultUserAgent;
  final SourceCookieStore? cookieStore;
  final int sessionRevision;
  final VoidCallback onOpenHome;
  final ValueChanged<RemoteBookEntry> onAddToShelf;
  final ValueChanged<RemoteBookEntry> onAddToCollection;

  @override
  State<SourceSearchCarouselSection> createState() =>
      _SourceSearchCarouselSectionState();
}

class _SourceSearchCarouselSectionState
    extends State<SourceSearchCarouselSection> {
  final _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollBy(double delta) {
    if (!_scrollController.hasClients) return;
    final max = _scrollController.position.maxScrollExtent;
    final target = (_scrollController.offset + delta).clamp(0.0, max);
    _scrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 300),
      curve: FolilumeMotion.emphasizedDecelerate,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final source = widget.section.source;
    final items = widget.section.results;

    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.only(top: 12, bottom: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Distinct Per-Source Header Divider
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(
                children: [
                  Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      iconForSourceType(source.type),
                      size: 17,
                      color: scheme.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                source.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.titleSmall
                                    ?.copyWith(fontWeight: FontWeight.w700),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.secondaryContainer,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                '${items.length} 本',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: scheme.onSecondaryContainer,
                                ),
                              ),
                            ),
                          ],
                        ),
                        Text(
                          '${source.effectiveParentGroup} · ${source.displayDomain}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  if (widget.isDesktop && items.length > 3) ...[
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '向左查看',
                      onPressed: () => _scrollBy(-320),
                      icon: const Icon(Icons.chevron_left_rounded, size: 20),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '向右滑动更多',
                      onPressed: () => _scrollBy(320),
                      icon: const Icon(Icons.chevron_right_rounded, size: 20),
                    ),
                  ],
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    onPressed: widget.onOpenHome,
                    child: const Text('首页', maxLines: 1, softWrap: false),
                  ),
                ],
              ),
            ),

            if (items.length > 2)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 6, 14, 2),
                child: Row(
                  children: [
                    Icon(
                      Icons.swipe_left_rounded,
                      size: 13,
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '从右向左滑动查看更多同源相关书籍',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
                      ),
                    ),
                  ],
                ),
              ),

            const SizedBox(height: 8),

            // Horizontal Swipeable Book Strip (supports touch + mouse + trackpad drag)
            SizedBox(
              height: 236,
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(context).copyWith(
                  dragDevices: const {
                    PointerDeviceKind.touch,
                    PointerDeviceKind.mouse,
                    PointerDeviceKind.trackpad,
                    PointerDeviceKind.stylus,
                  },
                ),
                child: ListView.separated(
                  controller: _scrollController,
                  scrollDirection: Axis.horizontal,
                  scrollCacheExtent: const ScrollCacheExtent.viewport(1.0),
                  physics: const BouncingScrollPhysics(),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  itemCount: items.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 12),
                  itemBuilder: (context, index) {
                    final entry = items[index];
                    return SizedBox(
                      width: 120,
                      child: RemoteBookGridTile(
                        entry: entry,
                        isDownloading: widget.downloadingIds.contains(entry.id),
                        imageRequest: entry.coverUrl == null
                            ? null
                            : ImageRequestHeaders.resolve(
                                imageUrl: entry.coverUrl!,
                                source: source,
                                globalDefaultUserAgent:
                                    widget.globalDefaultUserAgent,
                                cookieStore: widget.cookieStore,
                                sessionRevision: widget.sessionRevision,
                              ),
                        onAddToShelf: () => widget.onAddToShelf(entry),
                        onAddToCollection: () =>
                            widget.onAddToCollection(entry),
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
