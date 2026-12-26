import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import '../../core/models/book.dart';
import '../../core/motion/lumina_motion.dart';
import '../../core/parsers/comic_parser.dart';
import '../../core/platform/brightness_service.dart';
import '../../core/theme/paper_theme.dart';
import '../library/library_providers.dart';
import 'widgets/reader_control_panel.dart';

/// Universal comic archive & animated media reader supporting CBZ/ZIP,
/// CBT/TAR/TGZ/TBZ2/TXZ/ZST, CBR/RAR, CB7/7Z, and animated GIF/WebP/APNG.
class ComicReaderScreen extends ConsumerStatefulWidget {
  const ComicReaderScreen({super.key, required this.book});

  final BookItem book;

  @override
  ConsumerState<ComicReaderScreen> createState() => _ComicReaderScreenState();
}

class _ComicReaderScreenState extends ConsumerState<ComicReaderScreen> {
  ComicArchiveBook? _comic;
  String? _error;
  int _pageIndex = 0;
  bool _showChrome = false;
  late PageController _pageController;

  @override
  void initState() {
    super.initState();
    _pageIndex = (widget.book.currentPage - 1).clamp(0, 999999);
    _pageController = PageController(initialPage: _pageIndex);
    _loadComic();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      BrightnessService.instance
          .applyReaderBrightness(ref.read(settingsProvider).brightness);
    });
  }

  @override
  void dispose() {
    _pageController.dispose();
    BrightnessService.instance.resetReaderBrightness();
    super.dispose();
  }

  Future<void> _loadComic() async {
    try {
      final parsed = await ComicArchiveBook.parseFile(
        widget.book.filePath,
        fallbackTitle: widget.book.title,
      );
      if (!mounted) return;
      final maxIdx = (parsed.pageCount - 1).clamp(0, 999999);
      final safeIdx = _pageIndex.clamp(0, maxIdx);
      setState(() {
        _comic = parsed;
        _pageIndex = safeIdx;
      });
      _saveProgress(safeIdx);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '漫画/动图解析失败：$e');
    }
  }

  void _saveProgress(int pageIndex) {
    final comic = _comic;
    if (comic == null || comic.pageCount == 0) return;
    final pageNum = pageIndex + 1;
    ref.read(libraryProvider.notifier).updateBookProgress(
          bookId: widget.book.id,
          progress: (pageNum / comic.pageCount).clamp(0.0, 1.0),
          currentPage: pageNum,
          chapterTitle: '第 $pageNum / ${comic.pageCount} 页',
        );
  }

  void _jumpToPage(int index, {required bool isDouble}) {
    final comic = _comic;
    if (comic == null || comic.pageCount == 0) return;
    final clamped = index.clamp(0, comic.pageCount - 1);
    setState(() => _pageIndex = clamped);
    _saveProgress(clamped);

    if (_pageController.hasClients) {
      final targetSlot = isDouble ? clamped ~/ 2 : clamped;
      _pageController.jumpToPage(targetSlot);
    }
  }

  void _stepPage(int direction, {required bool isDouble}) {
    final comic = _comic;
    if (comic == null || comic.pageCount <= 1) return;
    if (_showChrome) setState(() => _showChrome = false);

    final currentSlot = isDouble ? (_pageIndex ~/ 2) : _pageIndex;
    final maxSlot =
        isDouble ? ((comic.pageCount - 1) ~/ 2) : (comic.pageCount - 1);
    final nextSlot = (currentSlot + direction).clamp(0, maxSlot);
    if (nextSlot == currentSlot) return;

    HapticFeedback.selectionClick();
    if (_pageController.hasClients) {
      _pageController.animateToPage(
        nextSlot,
        duration: const Duration(milliseconds: 240),
        curve: LuminaMotion.emphasizedDecelerate,
      );
    } else {
      _jumpToPage(isDouble ? nextSlot * 2 : nextSlot, isDouble: isDouble);
    }
  }

  void _handleCanvasTapUp(
    TapUpDetails details, {
    required double width,
    required ComicLayoutMode layout,
    required bool rtl,
    required bool isDouble,
  }) {
    final comic = _comic;
    if (layout == ComicLayoutMode.webtoonStrip ||
        comic == null ||
        comic.pageCount <= 1) {
      setState(() => _showChrome = !_showChrome);
      return;
    }

    final x = details.localPosition.dx;
    if (x < width * 0.28) {
      _stepPage(rtl ? 1 : -1, isDouble: isDouble);
    } else if (x > width * 0.72) {
      _stepPage(rtl ? -1 : 1, isDouble: isDouble);
    } else {
      setState(() => _showChrome = !_showChrome);
    }
  }

  void _openComicSettingsSheet() {
    setState(() => _showChrome = false);
    showReaderSettingsSheet(
      context,
      showTypographyControls: false,
      extraSection: Consumer(
        builder: (context, ref, _) {
          final settings = ref.watch(settingsProvider);
          final notifier = ref.read(settingsProvider.notifier);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '漫画排版与翻页',
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
              const SizedBox(height: 8),
              LuminaSegmentedControl<ComicLayoutMode>(
                height: 40,
                options: const [
                  LuminaSegmentOption(
                    value: ComicLayoutMode.single,
                    icon: Icons.crop_portrait_rounded,
                    label: '单页',
                  ),
                  LuminaSegmentOption(
                    value: ComicLayoutMode.doublePage,
                    icon: Icons.menu_book_rounded,
                    label: '双页',
                  ),
                  LuminaSegmentOption(
                    value: ComicLayoutMode.webtoonStrip,
                    icon: Icons.view_day_outlined,
                    label: '条漫',
                  ),
                ],
                selected: settings.comicLayout,
                onChanged: notifier.setComicLayout,
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilterChip(
                    avatar: const Icon(Icons.swap_horiz_rounded, size: 16),
                    label: Text(
                      settings.comicRtl ? '日漫 (右→左)' : '常规 (左→右)',
                    ),
                    selected: settings.comicRtl,
                    onSelected: notifier.setComicRtl,
                  ),
                  FilterChip(
                    avatar: const Icon(Icons.auto_fix_high_rounded, size: 16),
                    label: const Text('套用下方纸质护眼滤镜'),
                    selected: settings.comicApplyPaperTint,
                    onSelected: notifier.setComicApplyPaperTint,
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final (paperPresetId, comicLayout, comicRtl, comicApplyPaperTint) =
        ref.watch(
      settingsProvider.select(
        (s) => (
          s.paperPresetId,
          s.comicLayout,
          s.comicRtl,
          s.comicApplyPaperTint,
        ),
      ),
    );
    final paper = PaperPreset.fromId(paperPresetId);
    final width = MediaQuery.sizeOf(context).width;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final decodeWidth = (width * dpr * 1.4).round().clamp(720, 2400);
    final darkChromeTheme = ThemeData.dark(useMaterial3: true).copyWith(
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF4285F4),
        brightness: Brightness.dark,
      ),
    );
    final darkScheme = darkChromeTheme.colorScheme;
    final effectiveLayout =
        comicLayout == ComicLayoutMode.doublePage && width < 720
            ? ComicLayoutMode.single
            : comicLayout;
    final isDouble = effectiveLayout == ComicLayoutMode.doublePage;
    final comic = _comic;

    Widget wrapPaperFilter(Widget child) {
      if (!comicApplyPaperTint || paper.mediaColorMatrix == null) {
        return child;
      }
      return ColorFiltered(
        colorFilter: ColorFilter.matrix(paper.mediaColorMatrix!),
        child: child,
      );
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowRight): () {
          _stepPage(comicRtl ? -1 : 1, isDouble: isDouble);
        },
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
          _stepPage(comicRtl ? 1 : -1, isDouble: isDouble);
        },
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            setState(() => _showChrome = !_showChrome),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: const Color(0xFF121316),
          body: ScopedReadingLightingOverlay(
            child: Stack(
              children: [
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTapUp: (details) => _handleCanvasTapUp(
                      details,
                      width: width,
                      layout: effectiveLayout,
                      rtl: comicRtl,
                      isDouble: isDouble,
                    ),
                    child: _error != null
                        ? Center(
                            child: Text(
                              _error!,
                              style: const TextStyle(color: Colors.white70),
                            ),
                          )
                        : comic == null
                            ? const Center(child: CircularProgressIndicator())
                            : comic.pageCount == 0
                                ? const Center(
                                    child: Text(
                                      '压缩包内未找到图片页面',
                                      style: TextStyle(color: Colors.white70),
                                    ),
                                  )
                                : wrapPaperFilter(
                                    _buildComicViewport(
                                      comic: comic,
                                      layout: effectiveLayout,
                                      rtl: comicRtl,
                                      decodeWidth: decodeWidth,
                                    ),
                                  ),
                  ),
                ),

                // Top Slim Dark Frosted Bar (unmounts BackdropFilter when hidden)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: Theme(
                    data: darkChromeTheme,
                    child: FluidOverlayBar(
                      visible: _showChrome,
                      fromTop: true,
                      backgroundColor:
                          const Color(0xFF181B22).withValues(alpha: 0.90),
                      borderColor: Colors.white.withValues(alpha: 0.08),
                      child: SafeArea(
                        bottom: false,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          child: Row(
                            children: [
                              IconButton(
                                onPressed: () => Navigator.pop(context),
                                icon: const Icon(
                                  Icons.arrow_back_rounded,
                                  color: Colors.white,
                                ),
                              ),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      widget.book.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: darkChromeTheme
                                          .textTheme.titleSmall
                                          ?.copyWith(
                                        fontWeight: FontWeight.w700,
                                        color: Colors.white,
                                      ),
                                    ),
                                    Text(
                                      comic == null
                                          ? '加载内容中…'
                                          : '第 ${_pageIndex + 1} / ${comic.pageCount} 页 · ${effectiveLayout.label}${comic.isPageAnimated(_pageIndex) ? ' · 动图' : ''}',
                                      style: darkChromeTheme
                                          .textTheme.bodySmall
                                          ?.copyWith(
                                        color: darkScheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (width >= 520)
                                FilledButton.tonalIcon(
                                  onPressed: _openComicSettingsSheet,
                                  icon: const Icon(
                                    Icons.tune_rounded,
                                    size: 17,
                                  ),
                                  label: const Text('漫画与滤镜'),
                                )
                              else
                                IconButton(
                                  tooltip: '漫画与滤镜',
                                  onPressed: _openComicSettingsSheet,
                                  icon: const Icon(Icons.tune_rounded),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),

                // Bottom Dark Frosted Page Scrubber
                Positioned(
                  bottom: 0,
                  left: 0,
                  right: 0,
                  child: Theme(
                    data: darkChromeTheme,
                    child: FluidOverlayBar(
                      visible: _showChrome,
                      fromTop: false,
                      borderRadius: const BorderRadius.vertical(
                        top: Radius.circular(24),
                      ),
                      backgroundColor:
                          const Color(0xFF181B22).withValues(alpha: 0.92),
                      borderColor: Colors.white.withValues(alpha: 0.08),
                      child: SafeArea(
                        top: false,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 8,
                          ),
                          child: comic != null && comic.pageCount > 1
                              ? Row(
                                  children: [
                                    Text(
                                      '${_pageIndex + 1}',
                                      style:
                                          darkChromeTheme.textTheme.labelMedium,
                                    ),
                                    Expanded(
                                      child: Slider(
                                        value: _pageIndex
                                            .clamp(0, comic.pageCount - 1)
                                            .toDouble(),
                                        min: 0,
                                        max: (comic.pageCount - 1).toDouble(),
                                        onChanged: (v) => _jumpToPage(
                                          v.round(),
                                          isDouble: isDouble,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      '${comic.pageCount}',
                                      style:
                                          darkChromeTheme.textTheme.labelMedium,
                                    ),
                                  ],
                                )
                              : const SizedBox.shrink(),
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
    );
  }

  Widget _buildPageMemoryImage(
    Uint8List bytes, {
    required bool isAnimated,
    required BoxFit fit,
    required int decodeWidth,
  }) {
    // Skip cacheWidth on GIF / Animated WebP / APNG so Flutter's native
    // multi-frame codec plays all frames smoothly without freezing!
    final img = Image.memory(
      bytes,
      fit: fit,
      cacheWidth: isAnimated ? null : decodeWidth,
      gaplessPlayback: true,
      filterQuality: FilterQuality.medium,
    );
    if (!isAnimated) return img;
    return Stack(
      alignment: Alignment.center,
      children: [
        img,
        Positioned(
          top: 12,
          right: 12,
          child: IgnorePointer(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.56),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.18),
                ),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.motion_photos_on_rounded,
                    size: 13,
                    color: Colors.white,
                  ),
                  SizedBox(width: 4),
                  Text(
                    '动图',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildComicViewport({
    required ComicArchiveBook comic,
    required ComicLayoutMode layout,
    required bool rtl,
    required int decodeWidth,
  }) {
    if (layout == ComicLayoutMode.webtoonStrip) {
      return ListView.builder(
        scrollCacheExtent: const ScrollCacheExtent.viewport(2.0),
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        padding: const EdgeInsets.symmetric(vertical: 48),
        itemCount: comic.pageCount,
        itemBuilder: (context, index) {
          final bytes = comic.pageBytes(index);
          if (bytes == null) return const SizedBox.shrink();
          return RepaintBoundary(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 840),
                child: _buildPageMemoryImage(
                  bytes,
                  isAnimated: comic.isPageAnimated(index),
                  fit: BoxFit.fitWidth,
                  decodeWidth: decodeWidth,
                ),
              ),
            ),
          );
        },
      );
    }

    if (layout == ComicLayoutMode.doublePage) {
      final spreadCount = (comic.pageCount / 2).ceil();
      return PageView.builder(
        controller: _pageController,
        reverse: rtl,
        physics: const BouncingScrollPhysics(),
        itemCount: spreadCount,
        onPageChanged: (slot) {
          final idx = (slot * 2).clamp(0, comic.pageCount - 1);
          setState(() => _pageIndex = idx);
          _saveProgress(idx);
        },
        itemBuilder: (context, slot) {
          final firstIdx = slot * 2;
          final secondIdx = firstIdx + 1;
          final firstBytes = comic.pageBytes(firstIdx);
          final secondBytes =
              secondIdx < comic.pageCount ? comic.pageBytes(secondIdx) : null;

          final pages = rtl
              ? <(int, Uint8List?)>[
                  (secondIdx, secondBytes),
                  (firstIdx, firstBytes),
                ]
              : <(int, Uint8List?)>[
                  (firstIdx, firstBytes),
                  (secondIdx, secondBytes),
                ];

          return RepaintBoundary(
            child: InteractiveViewer(
              minScale: 1.0,
              maxScale: 3.5,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      for (final (idx, b) in pages)
                        if (b != null)
                          Flexible(
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 3),
                              child: _buildPageMemoryImage(
                                b,
                                isAnimated: comic.isPageAnimated(idx),
                                fit: BoxFit.contain,
                                decodeWidth: (decodeWidth * 0.65).round(),
                              ),
                            ),
                          ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      );
    }

    return PageView.builder(
      controller: _pageController,
      reverse: rtl,
      physics: const BouncingScrollPhysics(),
      itemCount: comic.pageCount,
      onPageChanged: (idx) {
        setState(() => _pageIndex = idx);
        _saveProgress(idx);
      },
      itemBuilder: (context, index) {
        final bytes = comic.pageBytes(index);
        if (bytes == null) return const SizedBox.shrink();
        return RepaintBoundary(
          child: InteractiveViewer(
            minScale: 1.0,
            maxScale: 4.0,
            child: Center(
              child: _buildPageMemoryImage(
                bytes,
                isAnimated: comic.isPageAnimated(index),
                fit: BoxFit.contain,
                decodeWidth: decodeWidth,
              ),
            ),
          ),
        );
      },
    );
  }
}
