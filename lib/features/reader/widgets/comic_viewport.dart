import 'package:material_ui/material_ui.dart';

import '../../../core/models/book.dart';

/// Page callbacks always refer to physical images, never spread slots.
/// Local decoders and authenticated network requests stay in their adapters.
class ComicViewport extends StatelessWidget {
  const ComicViewport({
    super.key,
    required this.layout,
    required this.rtl,
    required this.pageCount,
    required this.controller,
    required this.onPageChanged,
    required this.imageBuilder,
    this.footer,
    this.onScroll,
  });

  final ComicLayoutMode layout;
  final bool rtl;
  final int pageCount;
  final PageController controller;
  final ValueChanged<int> onPageChanged;
  final Widget? Function(int index, BoxFit fit) imageBuilder;
  final WidgetBuilder? footer;
  final NotificationListenerCallback<ScrollNotification>? onScroll;

  @override
  Widget build(BuildContext context) {
    if (layout == ComicLayoutMode.webtoonStrip) {
      return ListView.builder(
        scrollCacheExtent: const ScrollCacheExtent.viewport(2.0),
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        padding: const EdgeInsets.symmetric(vertical: 48),
        itemCount: pageCount + (footer == null ? 0 : 1),
        itemBuilder: (context, index) {
          if (index == pageCount) return footer!(context);
          final image = imageBuilder(index, BoxFit.fitWidth);
          if (image == null) return const SizedBox.shrink();
          return RepaintBoundary(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 840),
                child: image,
              ),
            ),
          );
        },
      );
    }
    final spread = layout == ComicLayoutMode.doublePage;
    final stride = spread ? 2 : 1;
    final pages = PageView.builder(
      controller: controller,
      reverse: rtl,
      physics: const BouncingScrollPhysics(),
      itemCount: (pageCount + stride - 1) ~/ stride,
      onPageChanged: (slot) => onPageChanged(slot * stride),
      itemBuilder: (context, slot) {
        final first = slot * stride;
        final image = imageBuilder(first, BoxFit.contain);
        final Widget content;
        if (spread) {
          final second = first + 1 < pageCount
              ? imageBuilder(first + 1, BoxFit.contain)
              : null;
          final pair = [image, second];
          content = Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (final item in rtl ? pair.reversed : pair)
                  if (item != null)
                    Flexible(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 3),
                        child: item,
                      ),
                    ),
              ],
            ),
          );
        } else {
          if (image == null) return const SizedBox.shrink();
          content = image;
        }
        return RepaintBoundary(
          child: InteractiveViewer(
            minScale: 1,
            maxScale: spread ? 3.5 : 4,
            child: Center(child: content),
          ),
        );
      },
    );
    return onScroll == null
        ? pages
        : NotificationListener<ScrollNotification>(
            onNotification: onScroll,
            child: pages,
          );
  }
}
