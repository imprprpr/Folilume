import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';

import '../../core/models/book.dart';
import '../../core/motion/folilume_motion.dart';
import '../../core/platform/brightness_service.dart';
import '../../core/theme/paper_theme.dart';
import '../library/library_providers.dart';
import 'reader_session.dart';
import 'widgets/reader_control_panel.dart';

/// High-performance PDFium-powered PDF reader with immersive mode and
/// pull-down settings sheet (Kraft/Warm/Dark paper color filtering & brightness).
class PdfReaderScreen extends ConsumerStatefulWidget {
  const PdfReaderScreen({super.key, this.session, required this.book});

  final ReaderSession? session;
  final BookItem book;

  @override
  ConsumerState<PdfReaderScreen> createState() => _PdfReaderScreenState();
}

class _PdfReaderScreenState extends ConsumerState<PdfReaderScreen> {
  final _controller = PdfViewerController();
  bool _showChrome = false;
  int _currentPage = 1;
  int _totalPages = 1;
  bool _ready = false;

  late final ReaderSession _session =
      widget.session ??
      ReaderSession(widget.book, library: ref.read(libraryProvider.notifier));

  @override
  void initState() {
    super.initState();
    _currentPage = _session.page + 1;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      BrightnessService.instance.applyReaderBrightness(
        ref.read(settingsProvider).brightness,
      );
    });
  }

  @override
  void dispose() {
    BrightnessService.instance.resetReaderBrightness();
    super.dispose();
  }

  void _saveProgress(int page, int total) {
    if (total <= 0) return;
    _session.checkpoint(
      location: ReadingLocation(
        kind: LocationKind.pdf,
        revision: widget.book.fileHash,
        page: page - 1,
      ),
      progress: (page / total).clamp(0.0, 1.0),
      currentPage: page,
      chapterTitle: '第 $page / $total 页',
    );
  }

  void _openSettingsSheet() {
    setState(() => _showChrome = false);
    showReaderSettingsSheet(context, showTypographyControls: false);
  }

  @override
  Widget build(BuildContext context) {
    final paperPresetId = ref.watch(
      settingsProvider.select((s) => s.paperPresetId),
    );
    final paper = PaperPreset.fromId(paperPresetId);
    final scheme = Theme.of(context).colorScheme;

    Widget pdfWidget = PdfViewer.file(
      widget.book.filePath,
      controller: _controller,
      initialPageNumber: _currentPage,
      params: PdfViewerParams(
        backgroundColor: paper.background,
        onViewerReady: (document, controller) {
          if (!mounted) return;
          setState(() {
            _totalPages = document.pages.length;
            if (_totalPages > 0) {
              _currentPage = _currentPage.clamp(1, _totalPages);
            }
          });
          _ready = true;
          _saveProgress(_currentPage, document.pages.length);
        },
        onPageChanged: (pageNumber) {
          if (pageNumber == null || !mounted || !_ready) return;
          setState(() => _currentPage = pageNumber);
          _saveProgress(pageNumber, _totalPages);
        },
      ),
    );

    if (paper.mediaColorMatrix != null) {
      pdfWidget = ColorFiltered(
        colorFilter: ColorFilter.matrix(paper.mediaColorMatrix!),
        child: pdfWidget,
      );
    }

    return Scaffold(
      backgroundColor: paper.background,
      body: ScopedReadingLightingOverlay(
        child: Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                onTap: () => setState(() => _showChrome = !_showChrome),
                child: pdfWidget,
              ),
            ),

            // Top Slim Bar (zero GPU blur overhead when hidden)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: FluidOverlayBar(
                visible: _showChrome,
                fromTop: true,
                backgroundColor: scheme.surfaceContainerLowest.withValues(
                  alpha: 0.90,
                ),
                borderColor: scheme.outlineVariant.withValues(alpha: 0.35),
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
                          icon: const Icon(Icons.arrow_back_rounded),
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
                                style: Theme.of(context).textTheme.titleSmall
                                    ?.copyWith(fontWeight: FontWeight.w700),
                              ),
                              Text(
                                'PDF · 第 $_currentPage / $_totalPages 页',
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ),
                        if (MediaQuery.sizeOf(context).width >= 520)
                          FilledButton.tonalIcon(
                            onPressed: _openSettingsSheet,
                            icon: const Icon(Icons.tune_rounded, size: 17),
                            label: const Text(
                              '纸质与亮度',
                              maxLines: 1,
                              softWrap: false,
                            ),
                          )
                        else
                          IconButton(
                            tooltip: '纸质与亮度',
                            onPressed: _openSettingsSheet,
                            icon: const Icon(Icons.tune_rounded),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),

            // Quiet floating pill when immersed (smooth scale/fade)
            Positioned(
              right: 14,
              bottom: 14,
              child: SafeArea(
                top: false,
                child: AnimatedScale(
                  scale: _showChrome ? 0.8 : 1.0,
                  duration: FolilumeMotion.shortDuration,
                  curve: FolilumeMotion.emphasizedDecelerate,
                  child: AnimatedOpacity(
                    opacity: _showChrome ? 0.0 : 1.0,
                    duration: FolilumeMotion.microDuration,
                    child: IgnorePointer(
                      ignoring: _showChrome,
                      child: FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          backgroundColor: scheme.surfaceContainerLowest
                              .withValues(alpha: 0.85),
                        ),
                        onPressed: () => setState(() => _showChrome = true),
                        icon: const Icon(Icons.tune_rounded, size: 16),
                        label: Text('$_currentPage / $_totalPages'),
                      ),
                    ),
                  ),
                ),
              ),
            ),

            // Bottom Compact Page Scrubber
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: FluidOverlayBar(
                visible: _showChrome,
                fromTop: false,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(24),
                ),
                backgroundColor: scheme.surfaceContainerLowest.withValues(
                  alpha: 0.92,
                ),
                borderColor: scheme.outlineVariant.withValues(alpha: 0.45),
                child: SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        Text(
                          '页码',
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                        Expanded(
                          child: Slider(
                            value: _currentPage
                                .clamp(1, _totalPages)
                                .toDouble(),
                            min: 1,
                            max: _totalPages.clamp(1, 999999).toDouble(),
                            onChanged: _totalPages > 1
                                ? (v) {
                                    final target = v.round();
                                    setState(() => _currentPage = target);
                                    if (_controller.isReady) {
                                      _controller.goToPage(pageNumber: target);
                                    }
                                  }
                                : null,
                          ),
                        ),
                        Text('$_currentPage / $_totalPages'),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
