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
    this.physicalPage = 0,
    this.fraction = 0,
    this.onStripPosition,
    this.onScroll,
  });

  final int physicalPage;
  final double fraction;
  final void Function(int page, double fraction)? onStripPosition;
  static int slot(int physical, ComicLayoutMode layout) =>
      layout == ComicLayoutMode.doublePage ? physical ~/ 2 : physical;
  static int physical(int slot, ComicLayoutMode layout) =>
      layout == ComicLayoutMode.doublePage ? slot * 2 : slot;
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
      return _Strip(view: this);
    }
    final spread = layout == ComicLayoutMode.doublePage;
    final stride = spread ? 2 : 1;
    final pages = PageView.builder(
      // A controller swap must also discard the old ScrollPosition. Otherwise
      // the previous single-page index is clamped as if it were a spread slot.
      key: ObjectKey(controller),
      controller: controller,
      reverse: rtl,
      physics: const BouncingScrollPhysics(),
      itemCount: (pageCount + stride - 1) ~/ stride,
      onPageChanged: (index) {
        if (slot(physicalPage, layout) != index || onStripPosition == null) {
          onPageChanged(physical(index, layout));
        }
      },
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

/// Mount the saved image at scroll offset zero. Preceding pages grow upward
/// so that unknown image heights do not require decoding the whole chapter.
class _Strip extends StatefulWidget {
  const _Strip({required this.view});
  final ComicViewport view;
  @override
  State<_Strip> createState() => _StripState();
}

class _StripState extends State<_Strip> {
  final scroll = ScrollController(keepScrollOffset: false);
  final keys = <int, GlobalKey>{};
  late int origin, active;
  late double fraction;
  bool pending = false, correcting = false, reading = false;
  ComicViewport get view => widget.view;
  @override
  void initState() {
    super.initState();
    _reset();
  }

  void _reset() {
    origin = active = view.physicalPage.clamp(
      0,
      view.pageCount > 0 ? view.pageCount - 1 : 0,
    );
    fraction = view.fraction;
    _schedule();
  }

  @override
  void didUpdateWidget(_Strip old) {
    super.didUpdateWidget(old);
    if (view.physicalPage != old.view.physicalPage &&
        view.physicalPage != active) {
      _reset();
    } else if (view.physicalPage == active &&
        view.fraction != old.view.fraction &&
        view.fraction != fraction) {
      fraction = view.fraction;
      _schedule();
    }
  }

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  void _schedule() {
    if (pending) return;
    pending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      pending = false;
      if (!mounted ||
          reading ||
          !scroll.hasClients ||
          scroll.position.isScrollingNotifier.value) {
        return;
      }
      final box = keys[active]?.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) return;
      final dy = box
          .localToGlobal(Offset.zero, ancestor: context.findRenderObject())
          .dy;
      final pos = scroll.position;
      final inset = active == 0 && fraction == 0 ? 48.0 : 0.0;
      final target = (pos.pixels + dy + box.size.height * fraction - inset)
          .clamp(pos.minScrollExtent, pos.maxScrollExtent);
      if ((target - pos.pixels).abs() > .5) {
        correcting = true;
        scroll.jumpTo(target);
        correcting = false;
      }
    });
  }

  // Scroll notifications precede layout. Read physical image bounds only once
  // per frame, after slivers have updated their paint offsets.
  void _afterScroll() {
    if (reading || correcting) return;
    reading = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      reading = false;
      _capture();
    });
  }

  void _capture() {
    if (correcting || !mounted) return;
    keys.removeWhere((_, k) => k.currentContext == null);
    for (final entry in keys.entries) {
      final box = entry.value.currentContext?.findRenderObject();
      if (box is! RenderBox ||
          !box.attached ||
          !box.hasSize ||
          box.size.height <= 0) {
        continue;
      }
      final y = box
          .localToGlobal(Offset.zero, ancestor: context.findRenderObject())
          .dy;
      if (y > 0 && entry.key != 0 || y + box.size.height <= 0) continue;
      final ratio = (-y / box.size.height).clamp(0.0, 1.0);
      if (active == entry.key && (ratio - fraction).abs() < .0001) return;
      active = entry.key;
      fraction = ratio;
      if (view.onStripPosition != null) {
        view.onStripPosition!(active, fraction);
      } else {
        view.onPageChanged(active);
      }
      break;
    }
  }

  Widget _image(int i) {
    final image = view.imageBuilder(i, BoxFit.fitWidth);
    return SizeChangedLayoutNotifier(
      child: RepaintBoundary(
        key: keys.putIfAbsent(i, () => GlobalKey()),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 840),
            child: image ?? const SizedBox.shrink(),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final center = ValueKey(origin);
    return NotificationListener<SizeChangedLayoutNotification>(
      onNotification: (_) {
        _schedule();
        return false;
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n.depth == 0 &&
              (n is ScrollUpdateNotification || n is ScrollEndNotification)) {
            _afterScroll();
          }
          return false;
        },
        child: CustomScrollView(
          key: center,
          controller: scroll,
          center: center,
          scrollCacheExtent: const ScrollCacheExtent.viewport(2),
          physics: const BouncingScrollPhysics(
            parent: AlwaysScrollableScrollPhysics(),
          ),
          slivers: [
            const SliverToBoxAdapter(child: SizedBox(height: 48)),
            if (origin > 0)
              SliverList.builder(
                itemCount: origin,
                itemBuilder: (_, i) => _image(origin - 1 - i),
              ),
            SliverList.builder(
              key: center,
              itemCount: view.pageCount - origin,
              itemBuilder: (_, i) => _image(origin + i),
            ),
            if (view.footer != null)
              SliverToBoxAdapter(child: Builder(builder: view.footer!)),
            const SliverToBoxAdapter(child: SizedBox(height: 48)),
          ],
        ),
      ),
    );
  }
}
