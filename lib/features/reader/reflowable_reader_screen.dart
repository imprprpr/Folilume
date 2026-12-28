import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';
import '../../core/motion/folilume_motion.dart';
import '../../core/parsers/book_content.dart';
import '../../core/parsers/lazy_reflowable_book.dart';
import '../../core/parsers/media_format_utils.dart';
import '../../core/platform/brightness_service.dart';
import '../../core/platform/media_save_service.dart';
import '../../core/theme/paper_theme.dart';
import '../library/library_providers.dart';
import 'widgets/chapter_paginator.dart';
import 'reader_session.dart';
import 'text_position.dart';
import 'widgets/reader_control_panel.dart';
import 'widgets/realistic_page_turn_view.dart';

/// Unified immersive reader for EPUB 2/3, TXT (auto UTF-8/GBK), and FB2 books.
/// Supports 3 reading modes: Realistic Paper Curl, Smooth Slide, and Vertical Scroll.
class ReflowableReaderScreen extends ConsumerStatefulWidget {
  const ReflowableReaderScreen({
    super.key,
    this.session,
    required this.book,
    this.target,
  });
  final BookmarkEntry? target;

  // A bookmark is an explicit destination. Legacy pageIndex is zero-based.
  int get initialChapter => target?.chapterIndex ?? book.currentChapterIndex;
  int get initialPage =>
      (target?.pageIndex ?? (book.currentPage - 1)).clamp(0, 99999);
  double? get initialScroll =>
      target == null ? book.scrollFraction : target!.scrollFraction;

  final ReaderSession? session;
  final BookItem book;

  @override
  ConsumerState<ReflowableReaderScreen> createState() =>
      _ReflowableReaderScreenState();
}

class _ReflowableReaderScreenState
    extends ConsumerState<ReflowableReaderScreen> {
  final _scrollController = ScrollController(keepScrollOffset: false);
  final _index = TextPositionIndex();
  final _scrollIndex = ScrollTextIndex();
  List<String> _keys = const [];
  ReadingLocation? _anchor;
  TextHit? _hit;
  String? _scrollLayout;
  bool _restoring = false;
  double _top = 0;
  bool _capturePending = false;
  String? _selection;
  ReadingLocation? _selectedAnchor;
  double? _legacyFraction;

  ReadingLocation _at(int block, int offset) => _index.anchor(
    _activeChapter!,
    widget.book.fileHash,
    _keys[_chapterIndex],
    block,
    offset,
  );

  void _rememberPage() {
    if (_cachedPages.isEmpty || _activeChapter == null) return;
    final ranges = _cachedPages[_pageIndexInChapter].ranges;
    _anchor = ranges.isEmpty
        ? null
        : _at(ranges.first.block, ranges.first.start);
  }

  void _readScroll() {
    final chapter = _activeChapter;
    if (chapter == null) return;
    final pos = _scrollIndex.first(chapter, _top, prefer: _anchor?.block);
    if (pos != null) _anchor = _at(pos.$1, pos.$2);
  }

  void _layoutScroll(BookChapter chapter, ReaderSettings settings) {
    final size = MediaQuery.sizeOf(context);
    _top = MediaQuery.paddingOf(context).top + 28;
    final key =
        '$_chapterIndex|$size|$_top|${settings.fontSize}|${settings.lineHeight}|${settings.useSerifFont}|${settings.twoColumnDesktop}|${MediaQuery.textScalerOf(context)}|${Directionality.of(context)}';
    if (key == _scrollLayout) return;
    _paginationCacheKey = null;
    _selection = null;
    _selectedAnchor = null;
    _scrollLayout = key;
    _restoring = true;
    _lastReportedScroll = null;
    _scrollIndex.reset(chapter.blocks.length);
    if (_anchor == null && _legacyFraction == null && _pageIndexInChapter > 0) {
      // An old paginated checkpoint has no layout metadata. Approximate its
      // original source range with today's layout before entering scroll mode.
      final padding = MediaQuery.paddingOf(context);
      final pages = ChapterPaginator.paginate(
        chapter: chapter,
        maxWidth: (size.width - (size.width >= 760 ? 112 : 44)).clamp(
          120.0,
          720.0,
        ),
        maxHeight: (size.height - padding.vertical - 72).clamp(160.0, 2000.0),
        fontSize: settings.fontSize,
        lineHeight: settings.lineHeight,
        useSerifFont: settings.useSerifFont,
        textDirection: Directionality.of(context),
      );
      final r = pages[_pageIndexInChapter.clamp(0, pages.length - 1)]
          .ranges
          .firstOrNull;
      if (r != null) _anchor = _at(r.block, r.start);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _scrollLayout != key || !_scrollController.hasClients) {
        return;
      }
      final pos = _scrollController.position;
      final y = _anchor == null ? null : _scrollIndex.top(chapter, _anchor!);
      final target = y == null
          ? pos.maxScrollExtent * (_legacyFraction ?? 0)
          : pos.pixels + y - _top;
      _scrollController.jumpTo(target.clamp(0.0, pos.maxScrollExtent));
      _legacyFraction = null;
      _restoring = false;
      if (_anchor == null) _readScroll();
      _persistProgress();
    });
  }

  void _rememberSelection(String? text) {
    final chapter = _activeChapter;
    if (chapter == null || text == null || text.trim().isEmpty) {
      return;
    }
    for (final i in _scrollIndex.selected.keys.toList()..sort()) {
      _selection = text;
      _selectedAnchor = _at(
        i,
        _scrollIndex.selected[i]! - _scrollIndex.indent(chapter.blocks[i]),
      );
      break;
    }
  }

  final _scaffoldKey = GlobalKey<ScaffoldState>();
  final _pageTurnKey = GlobalKey<RealisticPageTurnViewState>();

  LazyReflowableBook? _book;
  BookChapter? _activeChapter;
  int _chapterLoadGen = 0;
  String? _error;
  int _chapterIndex = 0;
  int _pageIndexInChapter = 0;
  bool _jumpToLastPageOnChapterLoad = false;

  // Pagination memoization cache so curl/slide animations stay at 120fps
  String? _paginationCacheKey;
  List<ChapterPage> _cachedPages = const [];

  bool _respectBookmarkMode = true;
  double? _lastReportedScroll;
  bool _showChrome = false;
  Offset? _pointerDownPos;
  DateTime? _pointerDownTime;
  String _lastLightPaperId = 'kraft';

  late final ReaderSession _session =
      widget.session ??
      ReaderSession(
        widget.book,
        target: widget.target,
        library: ref.read(libraryProvider.notifier),
      );

  @override
  void initState() {
    super.initState();
    _legacyFraction = _session.fraction;
    _chapterIndex = _session.chapter;
    _pageIndexInChapter = _session.page;
    _scrollController.addListener(_onScroll);
    _loadBook();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final settings = ref.read(settingsProvider);
      if (!PaperPreset.fromId(settings.paperPresetId).isDark) {
        _lastLightPaperId = settings.paperPresetId;
      }
      BrightnessService.instance.applyReaderBrightness(settings.brightness);
    });
  }

  @override
  void dispose() {
    _chapterLoadGen++;
    unawaited(_book?.close());
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    BrightnessService.instance.resetReaderBrightness();
    super.dispose();
  }

  double? get _scrollFraction {
    if (!_scrollController.hasClients) return null;
    final pos = _scrollController.position;
    if (!pos.hasContentDimensions || pos.maxScrollExtent <= 0) return 0.0;
    return (pos.pixels / pos.maxScrollExtent).clamp(0.0, 1.0);
  }

  void _onScroll() {
    if (_restoring || _scrollLayout == null || _activeChapter == null) return;
    final fraction = _scrollFraction;
    if (fraction != null &&
        (_lastReportedScroll == null ||
            (fraction - _lastReportedScroll!).abs() >= 0.001 ||
            fraction == 1 ||
            fraction == 0)) {
      _lastReportedScroll = fraction;
      _selection = null;
      _selectedAnchor = null;
      if (!_capturePending) {
        _capturePending = true;
        final layout = _scrollLayout;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _capturePending = false;
          if (!mounted ||
              layout != _scrollLayout ||
              _restoring ||
              !_scrollController.hasClients) {
            return;
          }
          _readScroll();
          _persistProgress();
        });
      }
    }
    if (_showChrome &&
        _scrollController.hasClients &&
        _scrollController.position.isScrollingNotifier.value) {
      setState(() => _showChrome = false);
    }
  }

  Future<void> _loadBook() async {
    try {
      final book = await LazyReflowableBook.openFile(
        path: widget.book.filePath,
        format: widget.book.format,
        fallbackTitle: widget.book.title,
      );

      if (!mounted) {
        unawaited(book.close());
        return;
      }
      if (book.chapterCount == 0) {
        unawaited(book.close());
        throw const FormatException('未找到可阅读的章节');
      }
      _keys = [for (final desc in book.toc) ReaderSession.key(desc.title)];
      final saved = _session.location;
      final safeIndex = ReaderSession.resolveChapter(
        _keys,
        saved?.chapterKey,
        _chapterIndex,
      );
      final gen = ++_chapterLoadGen;
      final firstChapter = await book.loadChapter(safeIndex);
      if (!mounted || gen != _chapterLoadGen) {
        unawaited(book.close());
        return;
      }
      setState(() {
        _book = book;
        _activeChapter = firstChapter;
        _chapterIndex = safeIndex;
        _paginationCacheKey = null;
        if (saved != null && saved.block < firstChapter.blocks.length) {
          _anchor = _at(saved.block, saved.offset);
        }
      });
      unawaited(
        book.prefetchNeighbors(
          safeIndex,
          radius: 1,
          isStale: () => !mounted || gen != _chapterLoadGen,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '解析书籍失败：$e');
    }
  }

  void _goToChapter(int index, {bool startAtLastPage = false, TextHit? hit}) {
    final book = _book;
    if (book == null || book.chapterCount == 0) return;
    final clamped = index.clamp(0, book.chapterCount - 1);
    final gen = ++_chapterLoadGen;
    final cached = book.getCachedChapter(clamped);
    if (cached != null) {
      setState(() {
        _chapterIndex = clamped;
        _activeChapter = cached;
        _pageIndexInChapter = 0;
        _jumpToLastPageOnChapterLoad = startAtLastPage;
        _paginationCacheKey = null;
        _scrollLayout = null;
        _legacyFraction = null;
        _selection = null;
        _selectedAnchor = null;
        _hit = hit;
        _anchor = hit == null ? null : _at(hit.block, hit.start);
      });
      unawaited(
        book.prefetchNeighbors(
          clamped,
          radius: 1,
          isStale: () => !mounted || gen != _chapterLoadGen,
        ),
      );
      return;
    }

    setState(() {
      _chapterIndex = clamped;
      _activeChapter = null;
      _pageIndexInChapter = 0;
      _jumpToLastPageOnChapterLoad = startAtLastPage;
      _paginationCacheKey = null;
      _scrollLayout = null;
      _legacyFraction = null;
      _selection = null;
      _selectedAnchor = null;
      _hit = hit;
      _anchor = null;
    });
    unawaited(
      book
          .loadChapter(clamped)
          .then((loaded) {
            if (!mounted || gen != _chapterLoadGen) return;
            setState(() {
              _activeChapter = loaded;
              if (hit != null && hit.block < loaded.blocks.length) {
                _anchor = _at(hit.block, hit.start);
              }
            });
            unawaited(
              book.prefetchNeighbors(
                clamped,
                radius: 1,
                isStale: () => !mounted || gen != _chapterLoadGen,
              ),
            );
          })
          .catchError((Object e) {
            if (!mounted || gen != _chapterLoadGen) return;
            setState(() => _error = '章节加载失败：$e');
          }),
    );
  }

  void _persistProgress({int? totalChapterPages}) {
    final book = _book;
    final chapter = _activeChapter;
    if (book == null || chapter == null || book.chapterCount == 0) return;
    final chapterFraction = (totalChapterPages != null && totalChapterPages > 0)
        ? (_pageIndexInChapter + 1) / totalChapterPages
        : _scrollFraction ?? 0.0;
    final pct = ((_chapterIndex + chapterFraction) / book.chapterCount).clamp(
      0.0,
      1.0,
    );
    _session.checkpoint(
      location: _anchor,
      progress: pct,
      currentChapterIndex: _chapterIndex,
      currentPage: _pageIndexInChapter + 1,
      scrollFraction: totalChapterPages == null ? _scrollFraction : null,
      chapterTitle: chapter.title,
    );
  }

  Future<void> _bookmarkCurrentChapter() async {
    final chapter = _activeChapter;
    if (chapter == null) return;
    final saved = await ref
        .read(libraryProvider.notifier)
        .addBookmark(
          bookId: widget.book.id,
          chapterIndex: _chapterIndex,
          pageIndex: _pageIndexInChapter,
          scrollFraction: _scrollFraction,
          label: chapter.title,
          location: _selectedAnchor ?? _anchor,
          excerpt:
              _selection ??
              (_anchor?.context.isNotEmpty == true
                  ? _anchor!.context
                  : chapter.title),
        );
    _selection = null;
    _selectedAnchor = null;
    if (!mounted || !saved) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text('已添加书签：${chapter.title}'),
      ),
    );
  }

  void _toggleQuickNightPaper() {
    final settings = ref.read(settingsProvider);
    final current = PaperPreset.fromId(settings.paperPresetId);
    final notifier = ref.read(settingsProvider.notifier);
    if (current.isDark) {
      notifier.setPaperPreset(_lastLightPaperId);
    } else {
      _lastLightPaperId = current.id;
      notifier.setPaperPreset(PaperPreset.softDark.id);
    }
  }

  void _openSettingsSheet() {
    setState(() => _showChrome = false);
    showReaderSettingsSheet(
      context,
      showTypographyControls: true,
      showTwoColumnToggle: true,
    );
  }

  void _openSearchDialog() {
    final book = _book;
    if (book == null) return;
    setState(() => _showChrome = false);
    showDialog<void>(
      context: context,
      builder: (ctx) => _BookSearchDialog(
        book: book,
        onSelectChapter: (hit) {
          Navigator.pop(ctx);
          _goToChapter(hit.chapter, hit: hit);
        },
      ),
    );
  }

  List<ChapterPage> _getOrComputePages({
    required BookChapter chapter,
    required double maxWidth,
    required double maxHeight,
    required ReaderSettings settings,
    required TextDirection textDirection,
  }) {
    final key =
        '${chapter.index}|${maxWidth.round()}|${maxHeight.round()}|${settings.fontSize}|${settings.lineHeight}|${settings.useSerifFont}|$textDirection|${settings.twoColumnDesktop}';
    if (_paginationCacheKey == key && _cachedPages.isNotEmpty) {
      return _cachedPages;
    }

    final pages = ChapterPaginator.paginate(
      chapter: chapter,
      maxWidth: maxWidth,
      maxHeight: maxHeight,
      fontSize: settings.fontSize,
      lineHeight: settings.lineHeight,
      useSerifFont: settings.useSerifFont,
      textDirection: textDirection,
    );

    _scrollLayout = null;
    _selection = null;
    _selectedAnchor = null;
    _restoring = false;
    _paginationCacheKey = key;
    _cachedPages = pages;

    if (_jumpToLastPageOnChapterLoad) {
      _jumpToLastPageOnChapterLoad = false;
      _pageIndexInChapter = math.max(0, pages.length - 1);
    } else if (_anchor != null) {
      _pageIndexInChapter = ChapterPage.locate(
        pages,
        _anchor!.block,
        _anchor!.offset,
      );
    } else if (_legacyFraction != null) {
      _pageIndexInChapter = (_legacyFraction!.clamp(0, 1) * (pages.length - 1))
          .round();
    } else if (_pageIndexInChapter >= pages.length) {
      _pageIndexInChapter = math.max(0, pages.length - 1);
    }
    _legacyFraction = null;
    if (_anchor == null) _rememberPage();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          _paginationCacheKey == key &&
          identical(_cachedPages, pages) &&
          !_scrollController.hasClients) {
        _persistProgress(totalChapterPages: pages.length);
      }
    });
    return pages;
  }

  @override
  Widget build(BuildContext context) {
    // Exclude brightness/warmLight here so sliding brightness never rebuilds
    // the paginated book body or recomputes layout; ScopedReadingLightingOverlay handles it.
    final (
      paperPresetId,
      fontSize,
      lineHeight,
      useSerifFont,
      twoColumnDesktop,
      preferredMode,
    ) = ref.watch(
      settingsProvider.select(
        (s) => (
          s.paperPresetId,
          s.fontSize,
          s.lineHeight,
          s.useSerifFont,
          s.twoColumnDesktop,
          s.pageTurnMode,
        ),
      ),
    );
    ref.listen(settingsProvider.select((s) => s.pageTurnMode), (_, _) {
      _respectBookmarkMode = false;
    });
    var pageTurnMode = preferredMode;
    if (_respectBookmarkMode &&
        widget.target != null &&
        _session.location == null) {
      if (widget.initialScroll != null) {
        pageTurnMode = PageTurnMode.scroll;
      } else if (widget.initialPage > 0 &&
          preferredMode == PageTurnMode.scroll) {
        pageTurnMode = PageTurnMode.slide;
      }
    }
    final settings = ref
        .read(settingsProvider)
        .copyWith(
          paperPresetId: paperPresetId,
          fontSize: fontSize,
          lineHeight: lineHeight,
          useSerifFont: useSerifFont,
          twoColumnDesktop: twoColumnDesktop,
          pageTurnMode: pageTurnMode,
        );
    final paper = PaperPreset.fromId(paperPresetId);
    final scheme = Theme.of(context).colorScheme;
    final width = MediaQuery.sizeOf(context).width;
    final book = _book;
    final chapter = _activeChapter;
    final totalChapters = book?.chapterCount ?? 0;
    final isPaginated = pageTurnMode != PageTurnMode.scroll;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowRight): () {
          if (isPaginated) {
            _pageTurnKey.currentState?.turnNextPage();
          } else {
            _goToChapter(_chapterIndex + 1);
          }
        },
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
          if (isPaginated) {
            _pageTurnKey.currentState?.turnPrevPage();
          } else {
            _goToChapter(_chapterIndex - 1);
          }
        },
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            setState(() => _showChrome = !_showChrome),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          key: _scaffoldKey,
          drawer: Drawer(
            width: 320,
            child: SafeArea(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 12, 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                widget.book.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.titleMedium
                                    ?.copyWith(fontWeight: FontWeight.w700),
                              ),
                              Text(
                                book == null ? '加载目录中…' : '共 $totalChapters 章',
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          onPressed: () => Navigator.pop(context),
                          icon: const Icon(Icons.close_rounded),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: book == null
                        ? const Center(child: CircularProgressIndicator())
                        : ListView.builder(
                            padding: const EdgeInsets.all(8),
                            itemCount: totalChapters,
                            itemBuilder: (context, i) {
                              final c = book.toc[i];
                              final selected = i == _chapterIndex;
                              return ListTile(
                                dense: true,
                                selected: selected,
                                selectedTileColor: scheme.primaryContainer,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14),
                                ),
                                title: Text(
                                  c.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: selected
                                        ? FontWeight.w700
                                        : FontWeight.w400,
                                  ),
                                ),
                                onTap: () {
                                  Navigator.pop(context);
                                  _goToChapter(i);
                                },
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          ),
          body: ScopedReadingLightingOverlay(
            child: PaperBackground(
              preset: paper,
              child: Stack(
                children: [
                  // Main reading canvas (Scroll vs Smooth Slide vs Realistic Curl)
                  Positioned.fill(
                    child: _error != null
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(24),
                              child: Text(
                                _error!,
                                style: TextStyle(color: paper.foreground),
                              ),
                            ),
                          )
                        : chapter == null
                        ? Center(
                            child: CircularProgressIndicator(
                              color: paper.accent,
                            ),
                          )
                        : isPaginated
                        ? _buildPaginatedBody(
                            chapter: chapter,
                            totalChapters: totalChapters,
                            paper: paper,
                            settings: settings,
                          )
                        : _buildScrollBody(
                            chapter: chapter,
                            totalChapters: totalChapters,
                            paper: paper,
                            settings: settings,
                            width: width,
                          ),
                  ),

                  // Minimal quiet footer status while immersed (smooth fade)
                  if (!isPaginated && chapter != null)
                    Positioned(
                      left: 20,
                      right: 20,
                      bottom: 10,
                      child: SafeArea(
                        top: false,
                        child: IgnorePointer(
                          child: AnimatedOpacity(
                            opacity: _showChrome ? 0.0 : 1.0,
                            duration: FolilumeMotion.microDuration,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Text(
                                    chapter.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: paper.mutedForeground.withValues(
                                        alpha: 0.72,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Text(
                                  '${_chapterIndex + 1} / $totalChapters · 轻点呼出菜单',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: paper.mutedForeground.withValues(
                                      alpha: 0.68,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),

                  // Top Floating Slim Bar (zero GPU blur cost when hidden)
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
                      borderColor: scheme.outlineVariant.withValues(
                        alpha: 0.35,
                      ),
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
                                tooltip: '返回书架',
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
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleSmall
                                          ?.copyWith(
                                            fontWeight: FontWeight.w700,
                                          ),
                                    ),
                                    if (chapter != null)
                                      Text(
                                        '${chapter.title} · ${settings.pageTurnMode.label}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall
                                            ?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                            ),
                                      ),
                                  ],
                                ),
                              ),
                              IconButton(
                                tooltip: '书内搜索',
                                onPressed: _openSearchDialog,
                                icon: const Icon(Icons.search_rounded),
                              ),
                              IconButton(
                                tooltip: '添加书签',
                                onPressed: _bookmarkCurrentChapter,
                                icon: const Icon(Icons.bookmark_add_outlined),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),

                  // Bottom Compact Floating Action Bar (zero GPU blur cost when hidden)
                  Positioned(
                    bottom: 0,
                    left: 0,
                    right: 0,
                    child: FluidOverlayBar(
                      visible: _showChrome,
                      fromTop: false,
                      blurSigma: 18,
                      borderRadius: const BorderRadius.vertical(
                        top: Radius.circular(24),
                      ),
                      backgroundColor: scheme.surfaceContainerLowest.withValues(
                        alpha: 0.92,
                      ),
                      borderColor: scheme.outlineVariant.withValues(
                        alpha: 0.45,
                      ),
                      child: SafeArea(
                        top: false,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
                          child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 720),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (book != null && totalChapters > 1)
                                    Row(
                                      children: [
                                        IconButton(
                                          visualDensity: VisualDensity.compact,
                                          tooltip: '上一章',
                                          onPressed: _chapterIndex > 0
                                              ? () => _goToChapter(
                                                  _chapterIndex - 1,
                                                )
                                              : null,
                                          icon: const Icon(
                                            Icons.chevron_left_rounded,
                                          ),
                                        ),
                                        Expanded(
                                          child: Slider(
                                            value: _chapterIndex.toDouble(),
                                            min: 0,
                                            max: (totalChapters - 1).toDouble(),
                                            divisions: totalChapters - 1,
                                            label:
                                                book.toc[_chapterIndex].title,
                                            onChanged: (v) =>
                                                _goToChapter(v.round()),
                                          ),
                                        ),
                                        IconButton(
                                          visualDensity: VisualDensity.compact,
                                          tooltip: '下一章',
                                          onPressed:
                                              _chapterIndex < totalChapters - 1
                                              ? () => _goToChapter(
                                                  _chapterIndex + 1,
                                                )
                                              : null,
                                          icon: const Icon(
                                            Icons.chevron_right_rounded,
                                          ),
                                        ),
                                      ],
                                    ),
                                  Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceEvenly,
                                    children: [
                                      _MiniBarAction(
                                        icon: Icons.toc_rounded,
                                        label: '目录',
                                        onTap: () {
                                          setState(() => _showChrome = false);
                                          _scaffoldKey.currentState
                                              ?.openDrawer();
                                        },
                                      ),
                                      _MiniBarAction(
                                        icon: paper.isDark
                                            ? Icons.light_mode_outlined
                                            : Icons.dark_mode_outlined,
                                        label: paper.isDark ? '日间' : '夜间',
                                        onTap: _toggleQuickNightPaper,
                                      ),
                                      _MiniBarAction(
                                        icon: Icons.tune_rounded,
                                        label: '翻页与外观',
                                        highlighted: true,
                                        onTap: _openSettingsSheet,
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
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
    );
  }

  Widget _buildPaginatedBody({
    required BookChapter chapter,
    required int totalChapters,
    required PaperPreset paper,
    required ReaderSettings settings,
  }) {
    final safePad = MediaQuery.paddingOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final hPad = constraints.maxWidth >= 760 ? 56.0 : 22.0;
        final topPad = safePad.top + 34.0;
        final bottomPad = safePad.bottom + 38.0;
        final usableW = math
            .min(constraints.maxWidth - hPad * 2, 720.0)
            .clamp(120.0, 900.0);
        final usableH = (constraints.maxHeight - topPad - bottomPad).clamp(
          160.0,
          2000.0,
        );

        final pages = _getOrComputePages(
          chapter: chapter,
          maxWidth: usableW,
          maxHeight: usableH,
          settings: settings,
          textDirection: Directionality.of(context),
        );

        final safePage = _pageIndexInChapter
            .clamp(0, math.max(0, pages.length - 1))
            .toInt();

        final selection = ScrollTextIndex();
        return SelectionArea(
          onSelectionChanged: (content) {
            final text = content?.plainText;
            if (text == null ||
                text.trim().isEmpty ||
                selection.selected.isEmpty ||
                !identical(_cachedPages, pages) ||
                safePage != _pageIndexInChapter) {
              return;
            }
            final page = pages[safePage];
            final i = selection.selected.keys.reduce(math.min);
            final range = page.ranges[i];
            final indent =
                page.blocks[i].type == ContentBlockType.paragraph &&
                    page.blocks[i].indent
                ? 2
                : 0;
            _selection = text;
            _selectedAnchor = _at(
              range.block,
              range.start + math.max(0, selection.selected[i]! - indent),
            );
          },
          child: RealisticPageTurnView(
            key: _pageTurnKey,
            mode: settings.pageTurnMode,
            paper: paper,
            pageCount: pages.length,
            currentPage: safePage,
            onCenterTap: () => setState(() => _showChrome = !_showChrome),
            onPageChanged: (newPage) {
              if (!mounted ||
                  !identical(_cachedPages, pages) ||
                  _scrollLayout != null) {
                return;
              }
              setState(() {
                if (newPage != _pageIndexInChapter) {
                  _pageIndexInChapter = newPage;
                  _rememberPage();
                  _selection = null;
                  _selectedAnchor = null;
                }
                if (_showChrome) _showChrome = false;
              });
              _persistProgress(totalChapterPages: pages.length);
            },
            onRequestNextChapter: _chapterIndex < totalChapters - 1
                ? () => _goToChapter(_chapterIndex + 1, startAtLastPage: false)
                : null,
            onRequestPrevChapter: _chapterIndex > 0
                ? () => _goToChapter(_chapterIndex - 1, startAtLastPage: true)
                : null,
            pageBuilder: (ctx, pageIdx) {
              final page = pages[pageIdx.clamp(0, pages.length - 1)];
              final surface = _SingleBookPageView(
                chapter: chapter,
                page: page,
                hit: _hit,
                selection: selection,
                pageCount: pages.length,
                chapterIndex: _chapterIndex,
                totalChapters: totalChapters,
                paper: paper,
                settings: settings,
                topPad: topPad,
                bottomPad: bottomPad,
                horizontalPad: hPad,
                usableWidth: usableW,
                usableHeight: usableH,
              );
              return pageIdx == safePage
                  ? surface
                  : SelectionContainer.disabled(child: surface);
            },
          ),
        );
      },
    );
  }

  Widget _buildScrollBody({
    required BookChapter chapter,
    required int totalChapters,
    required PaperPreset paper,
    required ReaderSettings settings,
    required double width,
  }) {
    _layoutScroll(chapter, settings);
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        _pointerDownPos = e.position;
        _pointerDownTime = DateTime.now();
      },
      onPointerUp: (e) {
        final downPos = _pointerDownPos;
        final downTime = _pointerDownTime;
        _pointerDownPos = null;
        _pointerDownTime = null;
        if (downPos == null || downTime == null) return;
        final moved = (e.position - downPos).distance;
        final elapsed = DateTime.now().difference(downTime);
        if (moved < 10 && elapsed.inMilliseconds < 280) {
          setState(() => _showChrome = !_showChrome);
        }
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onVerticalDragUpdate: (details) {
          if (details.globalPosition.dx < width * 0.16) {
            final currentBrightness = ref.read(settingsProvider).brightness;
            final delta = -details.delta.dy / 360;
            final next = (currentBrightness + delta).clamp(0.10, 1.0);
            ref.read(settingsProvider.notifier).setBrightness(next);
            BrightnessService.instance.applyReaderBrightness(next);
          }
        },
        child: _ChapterReadingView(
          hit: _hit,
          index: _scrollIndex,
          onSelect: _rememberSelection,
          chapter: chapter,
          totalChapters: totalChapters,
          paper: paper,
          settings: settings,
          scrollController: _scrollController,
          onPrev: _chapterIndex > 0
              ? () => _goToChapter(_chapterIndex - 1)
              : null,
          onNext: _chapterIndex < totalChapters - 1
              ? () => _goToChapter(_chapterIndex + 1)
              : null,
        ),
      ),
    );
  }
}

Widget _markedText(
  TextHit? hit,
  int block,
  int sourceStart,
  String raw,
  String display, {
  required TextStyle style,
  TextAlign? textAlign,
}) {
  if (hit == null ||
      hit.block != block ||
      hit.end <= sourceStart ||
      hit.start >= sourceStart + raw.length) {
    return Text(display, style: style, textAlign: textAlign);
  }
  final prefix = display.length - raw.length;
  final start = prefix + (hit.start - sourceStart).clamp(0, raw.length);
  final end = prefix + (hit.end - sourceStart).clamp(0, raw.length);
  return Text.rich(
    TextSpan(
      children: [
        TextSpan(text: display.substring(0, start)),
        TextSpan(
          text: display.substring(start, end),
          style: const TextStyle(backgroundColor: Color(0x80FFC107)),
        ),
        TextSpan(text: display.substring(end)),
      ],
    ),
    style: style,
    textAlign: textAlign,
  );
}

class _SingleBookPageView extends StatelessWidget {
  const _SingleBookPageView({
    required this.chapter,
    required this.page,
    required this.hit,
    required this.selection,
    required this.pageCount,
    required this.chapterIndex,
    required this.totalChapters,
    required this.paper,
    required this.settings,
    required this.topPad,
    required this.bottomPad,
    required this.horizontalPad,
    required this.usableWidth,
    required this.usableHeight,
  });

  final BookChapter chapter;
  final ScrollTextIndex selection;
  final ChapterPage page;
  final TextHit? hit;
  final int pageCount;
  final int chapterIndex;
  final int totalChapters;
  final PaperPreset paper;
  final ReaderSettings settings;
  final double topPad;
  final double bottomPad;
  final double horizontalPad;
  final double usableWidth;
  final double usableHeight;

  @override
  Widget build(BuildContext context) {
    final baseStyle = ChapterPaginator.buildBodyStyle(
      color: paper.foreground,
      fontSize: settings.fontSize,
      lineHeight: settings.lineHeight,
      useSerifFont: settings.useSerifFont,
    );

    return Stack(
      fit: StackFit.expand,
      children: [
        // Running Top Header
        Positioned(
          top: MediaQuery.paddingOf(context).top + 8,
          left: horizontalPad,
          right: horizontalPad,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Text(
                chapter.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: paper.mutedForeground.withValues(alpha: 0.72),
                ),
              ),
            ),
          ),
        ),

        // Exact Page Content
        Padding(
          padding: EdgeInsets.fromLTRB(
            horizontalPad,
            topPad,
            horizontalPad,
            bottomPad,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: page.isIllustrationPlatePage && page.blocks.length == 1
                  ? Center(
                      child: _IllustrationPlateWidget(
                        block: page.blocks.first,
                        paper: paper,
                        maxHeight: (usableHeight * 0.90).clamp(1.0, 960.0),
                        isDedicatedPlate: true,
                        isPaginated: true,
                      ),
                    )
                  : ClipRect(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (page.isFirstPageOfChapter &&
                              !chapter.isIllustrationOnly) ...[
                            Text(
                              '${chapterIndex + 1} / $totalChapters · ${chapter.title}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                letterSpacing: 0.6,
                                color: paper.mutedForeground,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Divider(
                              color: paper.mutedForeground.withValues(
                                alpha: 0.2,
                              ),
                              height: 1,
                            ),
                            const SizedBox(height: 16),
                          ],
                          for (final (i, b) in page.blocks.indexed)
                            TrackedSelection(
                              index: selection,
                              block: i,
                              child: _buildBlockWidget(
                                context,
                                b,
                                baseStyle,
                                page.ranges[i],
                              ),
                            ),
                        ],
                      ),
                    ),
            ),
          ),
        ),

        // Running Bottom Footer (Page number + chapter indicator)
        Positioned(
          left: horizontalPad,
          right: horizontalPad,
          bottom: MediaQuery.paddingOf(context).bottom + 10,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '第 ${chapterIndex + 1}/$totalChapters 章',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: paper.mutedForeground.withValues(alpha: 0.72),
                    ),
                  ),
                  Text(
                    '${page.pageIndex + 1} / $pageCount',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: paper.mutedForeground.withValues(alpha: 0.76),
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

  Widget _buildBlockWidget(
    BuildContext context,
    ContentBlock b,
    TextStyle baseStyle,
    SourceRange range,
  ) {
    switch (b.type) {
      case ContentBlockType.heading1:
        return Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 14),
          child: SizedBox(
            width: double.infinity,
            child: _markedText(
              hit,
              range.block,
              range.start,
              b.text,
              b.text,
              textAlign: b.centered ? TextAlign.center : TextAlign.start,
              style: baseStyle.copyWith(
                fontSize: settings.fontSize * 1.44,
                fontWeight: FontWeight.w700,
                height: 1.38,
              ),
            ),
          ),
        );
      case ContentBlockType.heading2:
        return Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 12),
          child: SizedBox(
            width: double.infinity,
            child: _markedText(
              hit,
              range.block,
              range.start,
              b.text,
              b.text,
              textAlign: b.centered ? TextAlign.center : TextAlign.start,
              style: baseStyle.copyWith(
                fontSize: settings.fontSize * 1.24,
                fontWeight: FontWeight.w700,
                height: 1.38,
              ),
            ),
          ),
        );
      case ContentBlockType.heading3:
        return Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 8),
          child: SizedBox(
            width: double.infinity,
            child: _markedText(
              hit,
              range.block,
              range.start,
              b.text,
              b.text,
              textAlign: b.centered ? TextAlign.center : TextAlign.start,
              style: baseStyle.copyWith(
                fontSize: settings.fontSize * 1.12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        );
      case ContentBlockType.quote:
        return Container(
          margin: const EdgeInsets.symmetric(vertical: 8),
          padding: const EdgeInsets.fromLTRB(14, 8, 10, 8),
          decoration: BoxDecoration(
            border: Border(left: BorderSide(color: paper.accent, width: 3)),
            color: paper.foreground.withValues(alpha: 0.04),
          ),
          child: _markedText(
            hit,
            range.block,
            range.start,
            b.text,
            b.text,
            style: baseStyle.copyWith(
              color: paper.mutedForeground,
              fontStyle: FontStyle.italic,
            ),
          ),
        );
      case ContentBlockType.divider:
        return _SceneDividerWidget(paper: paper, verticalPadding: 10);
      case ContentBlockType.image:
        if (b.imageBytes == null) return const SizedBox.shrink();
        final maxH = ChapterPaginator.inlineHeight(
          b,
          usableWidth,
          usableHeight,
        );
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: _IllustrationPlateWidget(
            block: b,
            paper: paper,
            maxHeight: maxH,
            isPaginated: true,
          ),
        );
      case ContentBlockType.paragraph:
        return Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: SizedBox(
            width: double.infinity,
            child: _markedText(
              hit,
              range.block,
              range.start,
              b.text,
              b.indent ? '　　${b.text}' : b.text,
              textAlign: b.centered ? TextAlign.center : TextAlign.justify,
              style: baseStyle,
            ),
          ),
        );
    }
  }
}

class _MiniBarAction extends StatelessWidget {
  const _MiniBarAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.highlighted = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return FolilumeSpringPressable(
      borderRadius: BorderRadius.circular(999),
      pressedScale: 0.93,
      hoverScale: 1.03,
      enableHaptics: true,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: highlighted
            ? BoxDecoration(
                color: scheme.primaryContainer,
                borderRadius: BorderRadius.circular(999),
              )
            : null,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              FluidIconSwitcher(
                icon: icon,
                size: 18,
                color: highlighted
                    ? scheme.onPrimaryContainer
                    : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: highlighted ? FontWeight.w600 : FontWeight.w500,
                  color: highlighted
                      ? scheme.onPrimaryContainer
                      : scheme.onSurface,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChapterReadingView extends StatelessWidget {
  const _ChapterReadingView({
    required this.chapter,
    required this.totalChapters,
    required this.paper,
    required this.settings,
    required this.scrollController,
    required this.index,
    required this.hit,
    required this.onSelect,
    this.onPrev,
    this.onNext,
  });

  final BookChapter chapter;
  final int totalChapters;
  final PaperPreset paper;
  final ReaderSettings settings;
  final ScrollController scrollController;
  final ScrollTextIndex index;
  final TextHit? hit;
  final ValueChanged<String?> onSelect;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final useTwoCols = settings.twoColumnDesktop && width >= 920;
    final baseStyle = ChapterPaginator.buildBodyStyle(
      color: paper.foreground,
      fontSize: settings.fontSize,
      lineHeight: settings.lineHeight,
      useSerifFont: settings.useSerifFont,
    );

    Widget buildBlock(ContentBlock b, int blockIndex) {
      switch (b.type) {
        case ContentBlockType.heading1:
          return Padding(
            padding: const EdgeInsets.only(top: 12, bottom: 18),
            child: _markedText(
              hit,
              blockIndex,
              0,
              b.text,
              b.text,
              style: baseStyle.copyWith(
                fontSize: settings.fontSize * 1.48,
                fontWeight: FontWeight.w700,
                height: 1.35,
              ),
            ),
          );
        case ContentBlockType.heading2:
          return Padding(
            padding: const EdgeInsets.only(top: 16, bottom: 14),
            child: _markedText(
              hit,
              blockIndex,
              0,
              b.text,
              b.text,
              style: baseStyle.copyWith(
                fontSize: settings.fontSize * 1.28,
                fontWeight: FontWeight.w700,
                height: 1.4,
              ),
            ),
          );
        case ContentBlockType.heading3:
          return Padding(
            padding: const EdgeInsets.only(top: 14, bottom: 10),
            child: _markedText(
              hit,
              blockIndex,
              0,
              b.text,
              b.text,
              style: baseStyle.copyWith(
                fontSize: settings.fontSize * 1.12,
                fontWeight: FontWeight.w600,
              ),
            ),
          );
        case ContentBlockType.quote:
          return Container(
            margin: const EdgeInsets.symmetric(vertical: 12),
            padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
            decoration: BoxDecoration(
              border: Border(left: BorderSide(color: paper.accent, width: 3)),
              color: paper.foreground.withValues(alpha: 0.04),
            ),
            child: _markedText(
              hit,
              blockIndex,
              0,
              b.text,
              b.text,
              style: baseStyle.copyWith(
                color: paper.mutedForeground,
                fontStyle: FontStyle.italic,
              ),
            ),
          );
        case ContentBlockType.divider:
          return _SceneDividerWidget(paper: paper, verticalPadding: 16);
        case ContentBlockType.image:
          if (b.imageBytes == null) return const SizedBox.shrink();
          final screenH = MediaQuery.sizeOf(context).height;
          final double maxH = b.isSmallOrnament
              ? 140.0
              : b.isBookPlate
              ? (screenH * 0.78).clamp(320.0, 900.0)
              : (screenH * 0.62).clamp(240.0, 620.0);
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 18),
            child: _IllustrationPlateWidget(
              block: b,
              paper: paper,
              maxHeight: maxH,
              isDedicatedPlate: b.isBookPlate,
            ),
          );
        case ContentBlockType.paragraph:
          return Padding(
            padding: const EdgeInsets.only(bottom: 14),
            child: SizedBox(
              width: double.infinity,
              child: _markedText(
                hit,
                blockIndex,
                0,
                b.text,
                b.centered ? b.text : '　　${b.text}',
                textAlign: b.centered ? TextAlign.center : TextAlign.justify,
                style: baseStyle,
              ),
            ),
          );
      }
    }

    final blocks = List.generate(
      chapter.blocks.length,
      (i) => KeyedSubtree(
        key: index.keys[i],
        child: TrackedSelection(
          index: index,
          block: i,
          child: buildBlock(chapter.blocks[i], i),
        ),
      ),
    );
    Widget contentBody;
    if (useTwoCols && blocks.length >= 4) {
      final mid = (blocks.length / 2).ceil();
      contentBody = Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: blocks.sublist(0, mid),
            ),
          ),
          const SizedBox(width: 48),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: blocks.sublist(mid),
            ),
          ),
        ],
      );
    } else {
      contentBody = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: blocks,
      );
    }

    return SelectionArea(
      onSelectionChanged: (s) => onSelect(s?.plainText),
      child: SingleChildScrollView(
        controller: scrollController,
        padding: EdgeInsets.fromLTRB(
          width >= 760 ? 56 : 22,
          MediaQuery.paddingOf(context).top + 28,
          width >= 760 ? 56 : 22,
          72,
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: useTwoCols ? 1120 : 720),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${chapter.index + 1} / $totalChapters · ${chapter.title}',
                  style: TextStyle(
                    fontSize: 12,
                    letterSpacing: 0.6,
                    color: paper.mutedForeground,
                  ),
                ),
                const SizedBox(height: 12),
                Divider(
                  color: paper.mutedForeground.withValues(alpha: 0.2),
                  height: 1,
                ),
                const SizedBox(height: 22),
                contentBody,
                const SizedBox(height: 36),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    if (onPrev != null)
                      OutlinedButton.icon(
                        onPressed: onPrev,
                        style: OutlinedButton.styleFrom(
                          foregroundColor: paper.foreground,
                          side: BorderSide(
                            color: paper.mutedForeground.withValues(
                              alpha: 0.35,
                            ),
                          ),
                        ),
                        icon: const Icon(Icons.chevron_left_rounded),
                        label: const Text('上一章'),
                      )
                    else
                      const SizedBox.shrink(),
                    if (onNext != null)
                      FilledButton.icon(
                        onPressed: onNext,
                        style: FilledButton.styleFrom(
                          backgroundColor: paper.accent,
                          foregroundColor: Colors.white,
                        ),
                        iconAlignment: IconAlignment.end,
                        icon: const Icon(Icons.chevron_right_rounded),
                        label: const Text('下一章'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _BookSearchDialog extends StatefulWidget {
  const _BookSearchDialog({required this.book, required this.onSelectChapter});

  final LazyReflowableBook book;
  final ValueChanged<TextHit> onSelectChapter;

  @override
  State<_BookSearchDialog> createState() => _BookSearchDialogState();
}

class _BookSearchDialogState extends State<_BookSearchDialog> {
  String _query = '';
  final List<LazySearchHit> _hits = <LazySearchHit>[];
  bool _searching = false;
  SearchCancelToken? _token;
  StreamSubscription<List<LazySearchHit>>? _sub;

  @override
  void dispose() {
    _cancelSearch();
    super.dispose();
  }

  void _cancelSearch() {
    _token?.cancel();
    _token = null;
    unawaited(_sub?.cancel());
    _sub = null;
  }

  void _startSearch(String value) {
    _cancelSearch();
    final q = value.trim();
    setState(() {
      _query = value;
      _hits.clear();
      _searching = q.isNotEmpty;
    });
    if (q.isEmpty) return;
    final token = SearchCancelToken();
    _token = token;
    _sub = widget.book
        .searchAcrossChapters(q, token: token, batchSize: 8, maxResults: 60)
        .listen(
          (batch) {
            if (!mounted || token.isCancelled) return;
            setState(() => _hits.addAll(batch));
          },
          onDone: () {
            if (!mounted || token.isCancelled) return;
            setState(() => _searching = false);
          },
          onError: (_) {
            if (!mounted || token.isCancelled) return;
            setState(() => _searching = false);
          },
        );
  }

  @override
  Widget build(BuildContext context) {
    final q = _query.trim();

    return AlertDialog(
      title: Row(
        children: [
          const Expanded(child: Text('书内全文搜索')),
          if (_searching)
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
        ],
      ),
      content: SizedBox(
        width: 440,
        height: 360,
        child: Column(
          children: [
            TextField(
              autofocus: true,
              decoration: const InputDecoration(
                hintText: '输入关键词搜索全书章节…',
                prefixIcon: Icon(Icons.search_rounded),
              ),
              onChanged: _startSearch,
            ),
            const SizedBox(height: 12),
            Expanded(
              child: q.isEmpty
                  ? const Center(child: Text('输入任意关键词快速定位章节'))
                  : _hits.isEmpty && !_searching
                  ? const Center(child: Text('未找到匹配内容'))
                  : ListView.builder(
                      itemCount: _hits.length,
                      itemBuilder: (_, i) {
                        final entry = _hits[i];
                        return ListTile(
                          title: Text(
                            entry.chapterTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            entry.snippet,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () {
                            _cancelSearch();
                            widget.onSelectChapter(entry.hit);
                          },
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        if (_searching)
          TextButton(
            onPressed: () {
              _cancelSearch();
              setState(() => _searching = false);
            },
            child: const Text('停止搜索'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

/// Editorial light-novel scene break divider (`── ◇ ──`).
class _SceneDividerWidget extends StatelessWidget {
  const _SceneDividerWidget({required this.paper, this.verticalPadding = 14});

  final PaperPreset paper;
  final double verticalPadding;

  @override
  Widget build(BuildContext context) {
    final lineColor = paper.mutedForeground.withValues(alpha: 0.24);
    final glyphColor = paper.mutedForeground.withValues(alpha: 0.52);
    return Padding(
      padding: EdgeInsets.symmetric(vertical: verticalPadding),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          SizedBox(width: 48, child: Divider(color: lineColor, height: 1)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Text(
              '◇',
              style: TextStyle(fontSize: 11, color: glyphColor, height: 1.0),
            ),
          ),
          SizedBox(width: 48, child: Divider(color: lineColor, height: 1)),
        ],
      ),
    );
  }
}

/// True-color light-novel illustration plate supporting full-page inserts,
/// double-page spreads, captions, and tap-to-zoom full-screen lightbox.
class _IllustrationPlateWidget extends StatelessWidget {
  const _IllustrationPlateWidget({
    required this.block,
    required this.paper,
    required this.maxHeight,
    this.isDedicatedPlate = false,
    this.isPaginated = false,
  });

  final ContentBlock block;
  final PaperPreset paper;
  final double maxHeight;
  final bool isDedicatedPlate;

  /// In paginated (curl/slide) mode, keep single-taps on the image body
  /// transparent to page-turn & center-menu zones; open the zoom lightbox via
  /// the dedicated zoom pill or double-tap so edge taps always turn pages.
  final bool isPaginated;

  void _openLightbox(BuildContext context) {
    final bytes = block.imageBytes;
    if (bytes == null || bytes.isEmpty) return;
    showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭插图预览',
      barrierColor: Colors.black.withValues(alpha: 0.92),
      transitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (ctx, _, _) =>
          _IllustrationLightboxView(bytes: bytes, caption: block.caption),
      transitionBuilder: (_, anim, _, child) => FadeTransition(
        opacity: CurvedAnimation(parent: anim, curve: Curves.easeOut),
        child: child,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bytes = block.imageBytes;
    if (bytes == null || bytes.isEmpty) return const SizedBox.shrink();

    final isAnim = MediaFormatUtils.isAnimatedImageBytes(bytes);
    final caption = block.caption;
    final hasCaption = caption != null && caption.isNotEmpty;
    final showZoomBadge = !block.isSmallOrnament;
    final captionReserve = hasCaption ? 44.0 : 0.0;
    final effectiveImageMaxH = (maxHeight - captionReserve).clamp(1.0, 960.0);

    final ratio = block.aspectRatio;
    final baseImage = Image.memory(
      bytes,
      fit: BoxFit.contain,
      gaplessPlayback: true,
      cacheWidth: isAnim ? null : 1440,
      filterQuality: FilterQuality.medium,
      errorBuilder: (_, _, _) => const SizedBox.shrink(),
    );
    final sizedImage = ratio != null && ratio > 0
        ? AspectRatio(aspectRatio: ratio, child: baseImage)
        : baseImage;

    final imageChild = ConstrainedBox(
      constraints: BoxConstraints(maxHeight: effectiveImageMaxH),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: paper.mutedForeground.withValues(alpha: 0.16),
          ),
          boxShadow: paper.isDark || block.isSmallOrnament
              ? null
              : [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.08),
                    blurRadius: isDedicatedPlate ? 16 : 10,
                    offset: const Offset(0, 4),
                  ),
                ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Stack(
            alignment: Alignment.center,
            children: [
              sizedImage,
              if (showZoomBadge)
                Positioned(
                  right: 10,
                  bottom: 10,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _openLightbox(context),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.62),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.16),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.zoom_in_rounded,
                            size: 14,
                            color: Colors.white,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            block.isWideSpread ? '跨页插图' : '查看大图',
                            style: const TextStyle(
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
          ),
        ),
      ),
    );

    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (block.isSmallOrnament || isPaginated)
            imageChild
          else
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _openLightbox(context),
              child: imageChild,
            ),
          if (hasCaption) ...[
            const SizedBox(height: 8),
            Text(
              caption,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.4,
                color: paper.mutedForeground,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _IllustrationLightboxView extends StatefulWidget {
  const _IllustrationLightboxView({required this.bytes, this.caption});

  final Uint8List bytes;
  final String? caption;

  @override
  State<_IllustrationLightboxView> createState() =>
      _IllustrationLightboxViewState();
}

class _IllustrationLightboxViewState extends State<_IllustrationLightboxView> {
  final _transformCtrl = TransformationController();

  @override
  void dispose() {
    _transformCtrl.dispose();
    super.dispose();
  }

  void _toggleDoubleTapZoom() {
    final zoomed = _transformCtrl.value.getMaxScaleOnAxis() > 1.2;
    _transformCtrl.value = zoomed
        ? Matrix4.identity()
        : (Matrix4.identity()..scaleByDouble(2.2, 2.2, 1.0, 1.0));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Stack(
        fit: StackFit.expand,
        children: [
          GestureDetector(
            onDoubleTap: _toggleDoubleTapZoom,
            child: InteractiveViewer(
              transformationController: _transformCtrl,
              minScale: 1.0,
              maxScale: 4.5,
              child: Center(
                child: Image.memory(
                  widget.bytes,
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                  filterQuality: FilterQuality.high,
                ),
              ),
            ),
          ),
          Positioned(
            top: MediaQuery.paddingOf(context).top + 12,
            right: 14,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton.filledTonal(
                  style: IconButton.styleFrom(
                    backgroundColor: Colors.black.withValues(alpha: 0.6),
                    foregroundColor: Colors.white,
                  ),
                  tooltip: '保存插图',
                  onPressed: () async {
                    final res = await MediaSaveService.instance.saveImageBytes(
                      bytes: widget.bytes,
                      suggestedName: widget.caption?.trim().isNotEmpty == true
                          ? widget.caption!.trim()
                          : 'illustration_${DateTime.now().millisecondsSinceEpoch}',
                    );
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        behavior: SnackBarBehavior.floating,
                        content: Text(res.message),
                      ),
                    );
                  },
                  icon: const Icon(Icons.download_rounded),
                ),
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  style: IconButton.styleFrom(
                    backgroundColor: Colors.black.withValues(alpha: 0.6),
                    foregroundColor: Colors.white,
                  ),
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
          ),
          if (widget.caption != null && widget.caption!.isNotEmpty)
            Positioned(
              left: 20,
              right: 20,
              bottom: MediaQuery.paddingOf(context).bottom + 20,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.66),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    widget.caption!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      height: 1.4,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
