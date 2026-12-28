import 'dart:async';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';
import '../../core/motion/folilume_motion.dart';
import '../../core/theme/app_theme.dart';
import '../../core/update/app_update_provider.dart';
import '../discover/discover_providers.dart';
import '../discover/discover_screen.dart';
import '../reader/reader_router.dart';
import '../update/app_update_dialog.dart';
import 'library_providers.dart';

import 'appearance_tab.dart';
import 'bookmarks_tab.dart';
import 'bookshelf_body.dart';
import 'wallpaper_backdrop.dart';

class LibraryScreen extends ConsumerStatefulWidget {
  const LibraryScreen({super.key});

  @override
  ConsumerState<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends ConsumerState<LibraryScreen> {
  int _navIndex = 0; // 0: 书架, 1: 发现, 2: 漫画, 3: 书签, 4: 外观
  bool _isDragging = false;
  bool _selectionMode = false;
  final Set<String> _selectedBookIds = <String>{};
  final _searchController = TextEditingController();
  final _shelfSearchFocus = FocusNode();
  final _comicSearchFocus = FocusNode();
  Timer? _silentUpdateTimer;

  @override
  void initState() {
    super.initState();
    _silentUpdateTimer = Timer(const Duration(seconds: 3), () async {
      if (!mounted) return;
      final result = await ref
          .read(appUpdateProvider.notifier)
          .checkForUpdates(silent: true);
      if (mounted && result != null && result.hasUpdate) {
        await showAppUpdateDialog(context);
      }
    });
  }

  void _enterSelectionMode(String bookId) {
    _dismissSearchFocus();
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    HapticFeedback.mediumImpact();
    setState(() {
      _selectionMode = true;
      _selectedBookIds
        ..clear()
        ..add(bookId);
    });
  }

  void _toggleBookSelection(String bookId) {
    HapticFeedback.selectionClick();
    setState(() {
      if (!_selectedBookIds.add(bookId)) {
        _selectedBookIds.remove(bookId);
      }
    });
  }

  void _selectAllBooks(List<String> ids) {
    HapticFeedback.selectionClick();
    setState(() {
      _selectedBookIds
        ..clear()
        ..addAll(ids);
    });
  }

  void _exitSelectionMode() {
    if (!_selectionMode && _selectedBookIds.isEmpty) return;
    setState(() {
      _selectionMode = false;
      _selectedBookIds.clear();
    });
  }

  @override
  void dispose() {
    _silentUpdateTimer?.cancel();
    _searchController.dispose();
    _shelfSearchFocus.dispose();
    _comicSearchFocus.dispose();
    super.dispose();
  }

  void _dismissSearchFocus() {
    _shelfSearchFocus.unfocus();
    _comicSearchFocus.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
  }

  Future<void> _handleImportPaths(
    List<String> paths, {
    bool isDrop = false,
  }) async {
    if (paths.isEmpty) return;
    final report = await ref
        .read(libraryProvider.notifier)
        .importPathsDetailed(paths);
    if (!mounted) return;
    final parts = <String>[
      if (report.addedCount > 0) '新增 ${report.addedCount}',
      if (report.repairedCount > 0) '修复 ${report.repairedCount}',
      if (report.duplicateCount > 0) '重复 ${report.duplicateCount}',
      if (report.skippedCount > 0) '跳过 ${report.skippedCount}',
      if (report.failedCount > 0) '失败 ${report.failedCount}',
      if (report.cancelledCount > 0) '取消 ${report.cancelledCount}',
    ];
    final prefix = isDrop ? '拖放导入' : '批量导入';
    final summary = parts.isEmpty
        ? '$prefix完成：无变更'
        : '$prefix：${parts.join(" · ")}';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(summary),
        action: report.hasFailures
            ? SnackBarAction(
                label: '重试失败项',
                onPressed: () {
                  if (!mounted) return;
                  unawaited(_handleImportPaths(report.failedPaths));
                },
              )
            : null,
      ),
    );
  }

  Future<void> _pickAndImportFiles() async {
    _dismissSearchFocus();
    final files = await FilePicker.pickFiles(
      dialogTitle: '选择要导入的电子书或漫画',
      type: FileType.custom,
      allowedExtensions: BookFormat.supportedExtensions,
    );
    if (files.isEmpty) return;
    final paths = files.map((f) => f.path).whereType<String>().toList();
    if (paths.isEmpty) return;
    await _handleImportPaths(paths);
  }

  Future<void> _openBook(
    BookItem book, [
    BookmarkEntry? target,
    String? initialChapterId,
    String? initialChapterKey,
  ]) async {
    _dismissSearchFocus();
    ref.read(libraryProvider.notifier).markBookOpened(book.id);
    await Navigator.of(context).push(
      FolilumeReaderRoute<void>(
        builder: (_) => ReaderRouter(
          bookId: book.id,
          target: target,
          initialChapterId: initialChapterId,
          initialChapterKey: initialChapterKey,
        ),
      ),
    );
    if (mounted) {
      _dismissSearchFocus();
    }
  }

  void _onNavSelected(int i) {
    if (i == _navIndex) return;
    _dismissSearchFocus();
    if (_selectionMode) {
      _selectionMode = false;
      _selectedBookIds.clear();
    }
    if (_navIndex == 1 && i != 1) {
      ref
          .read(discoverProvider.notifier)
          .cancelActiveSearch(reason: 'leave_discover_tab');
    }
    HapticFeedback.selectionClick();
    setState(() => _navIndex = i);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(storageNoticeProvider, (_, message) {
      if (message != null) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
      }
    });

    // Select only fields used by the shell so reader brightness/font tweaks
    // never trigger rebuilds of the mounted bookshelf behind the reader route.
    final (
      darkMode,
      accentSeedId,
      customAccentColorValue,
      hasWallpaper,
      paperPresetId,
      pageTurnMode,
    ) = ref.watch(
      settingsProvider.select(
        (s) => (
          s.darkMode,
          s.accentSeedId,
          s.customAccentColorValue,
          s.hasCustomWallpaper,
          s.paperPresetId,
          s.pageTurnMode,
        ),
      ),
    );
    final accent = AppAccentSeed.fromId(accentSeedId);
    final customSeedColor = customAccentColorValue != null
        ? Color(customAccentColorValue)
        : null;
    final gradientColors = FolilumeTheme.gradientColorsFor(
      accent,
      customSeedColor,
    );
    final scheme = Theme.of(context).colorScheme;
    final width = MediaQuery.sizeOf(context).width;
    final isDesktop = width >= 760;
    final showMobileFab =
        !isDesktop && !_selectionMode && (_navIndex == 0 || _navIndex == 2);

    return PopScope(
      canPop: !_selectionMode,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selectionMode) {
          _exitSelectionMode();
        }
      },
      child: DropTarget(
        onDragEntered: (_) => setState(() => _isDragging = true),
        onDragExited: (_) => setState(() => _isDragging = false),
        onDragDone: (details) async {
          setState(() => _isDragging = false);
          final paths = details.files.map((f) => f.path).toList();
          await _handleImportPaths(paths, isDrop: true);
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            // Custom wallpaper backdrop sits behind the transparent Scaffold
            const WallpaperBackdropLayer(),
            Scaffold(
              backgroundColor: hasWallpaper ? Colors.transparent : null,
              body: Stack(
                children: [
                  Row(
                    children: [
                      if (isDesktop)
                        NavigationRail(
                          selectedIndex: _navIndex,
                          onDestinationSelected: _onNavSelected,
                          leading: Padding(
                            padding: const EdgeInsets.only(top: 14, bottom: 18),
                            child: Column(
                              children: [
                                AnimatedContainer(
                                  duration: const Duration(milliseconds: 300),
                                  width: 42,
                                  height: 42,
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(14),
                                    gradient: LinearGradient(
                                      begin: Alignment.topLeft,
                                      end: Alignment.bottomRight,
                                      colors: gradientColors,
                                    ),
                                  ),
                                  alignment: Alignment.center,
                                  child: const Text(
                                    'L',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 18,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 16),
                                FloatingActionButton.small(
                                  heroTag: 'import_rail_fab',
                                  elevation: 0,
                                  onPressed: _pickAndImportFiles,
                                  tooltip: '导入电子书或漫画',
                                  child: const Icon(Icons.add_rounded),
                                ),
                              ],
                            ),
                          ),
                          destinations: const [
                            NavigationRailDestination(
                              icon: Icon(Icons.auto_stories_outlined),
                              selectedIcon: Icon(Icons.auto_stories_rounded),
                              label: Text('书架'),
                            ),
                            NavigationRailDestination(
                              icon: Icon(Icons.explore_outlined),
                              selectedIcon: Icon(Icons.explore_rounded),
                              label: Text('发现'),
                            ),
                            NavigationRailDestination(
                              icon: Icon(Icons.grid_view_outlined),
                              selectedIcon: Icon(Icons.grid_view_rounded),
                              label: Text('漫画'),
                            ),
                            NavigationRailDestination(
                              icon: Icon(Icons.bookmarks_outlined),
                              selectedIcon: Icon(Icons.bookmarks_rounded),
                              label: Text('书签'),
                            ),
                            NavigationRailDestination(
                              icon: Icon(Icons.palette_outlined),
                              selectedIcon: Icon(Icons.palette_rounded),
                              label: Text('外观'),
                            ),
                          ],
                        ),
                      Expanded(
                        child: SafeArea(
                          child: FluidTabSwitcher(
                            currentIndex: _navIndex,
                            itemCount: 5,
                            tabBuilder: (context, tabIndex) =>
                                switch (tabIndex) {
                                  1 => const DiscoverScreen(),
                                  3 => BookmarksTab(onOpenBook: _openBook),
                                  4 => const AppearanceTab(),
                                  _ => BookshelfBody(
                                    darkMode: darkMode,
                                    paperPresetId: paperPresetId,
                                    pageTurnMode: pageTurnMode,
                                    accent: accent,
                                    gradientColors: gradientColors,
                                    isDesktop: isDesktop,
                                    isComicTab: tabIndex == 2,
                                    searchController: _searchController,
                                    searchFocus: tabIndex == 2
                                        ? _comicSearchFocus
                                        : _shelfSearchFocus,
                                    isSelectionMode:
                                        _selectionMode && tabIndex == _navIndex,
                                    selectedIds: _selectedBookIds,
                                    onEnterSelection: _enterSelectionMode,
                                    onToggleSelection: _toggleBookSelection,
                                    onSelectAll: _selectAllBooks,
                                    onExitSelection: _exitSelectionMode,
                                    onImport: _pickAndImportFiles,
                                    onOpenBook: _openBook,
                                    onOpenOfflineChapter: (
                                      book, {
                                      String? chapterId,
                                      String? chapterKey,
                                    }) => _openBook(
                                      book,
                                      null,
                                      chapterId,
                                      chapterKey,
                                    ),
                                    onOpenDiscover: () => _onNavSelected(1),
                                  ),
                                },
                          ),
                        ),
                      ),
                    ],
                  ),
                  Positioned.fill(
                    child: IgnorePointer(
                      ignoring: !_isDragging,
                      child: AnimatedOpacity(
                        opacity: _isDragging ? 1.0 : 0.0,
                        duration: FolilumeMotion.shortDuration,
                        curve: FolilumeMotion.emphasizedDecelerate,
                        child: Container(
                          color: scheme.surface.withValues(alpha: 0.90),
                          child: Center(
                            child: AnimatedScale(
                              scale: _isDragging ? 1.0 : 0.92,
                              duration: FolilumeMotion.shortDuration,
                              curve: FolilumeMotion.emphasizedDecelerate,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 36,
                                  vertical: 28,
                                ),
                                decoration: BoxDecoration(
                                  color: scheme.surfaceContainerLowest,
                                  borderRadius: BorderRadius.circular(28),
                                  border: Border.all(
                                    color: scheme.primary,
                                    width: 2,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: gradientColors.first.withValues(
                                        alpha: 0.22,
                                      ),
                                      blurRadius: 32,
                                    ),
                                  ],
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.upload_file_rounded,
                                      size: 46,
                                      color: scheme.primary,
                                    ),
                                    const SizedBox(height: 12),
                                    Text(
                                      '松开即可导入到 Folilume 书库',
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleMedium,
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      '支持 EPUB · MOBI/AZW3 · PDF · TXT · DOCX · MD · CBZ/CBR/CB7/CBT · GIF/WebP/APNG',
                                      textAlign: TextAlign.center,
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
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              floatingActionButton: isDesktop
                  ? null
                  : AnimatedScale(
                      scale: showMobileFab ? 1.0 : 0.72,
                      duration: FolilumeMotion.shortDuration,
                      curve: FolilumeMotion.emphasizedDecelerate,
                      child: AnimatedOpacity(
                        opacity: showMobileFab ? 1.0 : 0.0,
                        duration: FolilumeMotion.microDuration,
                        child: IgnorePointer(
                          ignoring: !showMobileFab,
                          child: FloatingActionButton.extended(
                            elevation: 1,
                            onPressed: _pickAndImportFiles,
                            icon: const Icon(Icons.add_rounded),
                            label: const Text('导入'),
                          ),
                        ),
                      ),
                    ),
              bottomNavigationBar: isDesktop
                  ? null
                  : DecoratedBox(
                      decoration: BoxDecoration(
                        border: Border(
                          top: BorderSide(
                            color: scheme.outlineVariant.withValues(
                              alpha: 0.35,
                            ),
                            width: 0.75,
                          ),
                        ),
                      ),
                      child: NavigationBar(
                        selectedIndex: _navIndex,
                        onDestinationSelected: _onNavSelected,
                        destinations: const [
                          NavigationDestination(
                            icon: Icon(Icons.auto_stories_outlined),
                            selectedIcon: Icon(Icons.auto_stories_rounded),
                            label: '书架',
                          ),
                          NavigationDestination(
                            icon: Icon(Icons.explore_outlined),
                            selectedIcon: Icon(Icons.explore_rounded),
                            label: '发现',
                          ),
                          NavigationDestination(
                            icon: Icon(Icons.grid_view_outlined),
                            selectedIcon: Icon(Icons.grid_view_rounded),
                            label: '漫画',
                          ),
                          NavigationDestination(
                            icon: Icon(Icons.bookmarks_outlined),
                            selectedIcon: Icon(Icons.bookmarks_rounded),
                            label: '书签',
                          ),
                          NavigationDestination(
                            icon: Icon(Icons.palette_outlined),
                            selectedIcon: Icon(Icons.palette_rounded),
                            label: '外观',
                          ),
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
