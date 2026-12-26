import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';
import '../../core/motion/lumina_motion.dart';
import '../../core/parsers/media_format_utils.dart';
import '../../core/theme/app_theme.dart';
import '../../core/theme/paper_theme.dart';
import '../discover/discover_screen.dart';
import '../reader/reader_router.dart';
import 'library_providers.dart';
import 'widgets/book_cover_art.dart';

class LibraryScreen extends ConsumerStatefulWidget {
  const LibraryScreen({super.key});

  @override
  ConsumerState<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends ConsumerState<LibraryScreen> {
  int _navIndex = 0; // 0: 书架, 1: 发现, 2: 漫画, 3: 书签, 4: 外观
  bool _isDragging = false;
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _pickAndImportFiles() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: '选择要导入的电子书或漫画',
      type: FileType.custom,
      allowedExtensions: BookFormat.supportedExtensions,
    );
    if (files.isEmpty) return;
    final paths = files.map((f) => f.path).whereType<String>().toList();
    if (paths.isEmpty) return;
    final count = await ref.read(libraryProvider.notifier).importPaths(paths);
    if (!mounted || count < 0) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(count > 0 ? '已导入 $count 本书籍到 Lumina 书库' : '文件已存在或格式暂不支持'),
      ),
    );
  }

  void _openBook(BookItem book, [BookmarkEntry? target]) {
    Navigator.of(context).push(
      LuminaReaderRoute<void>(
        builder: (_) => ReaderRouter(bookId: book.id, target: target),
      ),
    );
  }

  void _onNavSelected(int i) {
    if (i == _navIndex) return;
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
    final library = ref.watch(libraryProvider);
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
    final gradientColors = LuminaTheme.gradientColorsFor(
      accent,
      customSeedColor,
    );
    final scheme = Theme.of(context).colorScheme;
    final width = MediaQuery.sizeOf(context).width;
    final isDesktop = width >= 760;
    final showMobileFab = !isDesktop && (_navIndex == 0 || _navIndex == 2);

    return DropTarget(
      onDragEntered: (_) => setState(() => _isDragging = true),
      onDragExited: (_) => setState(() => _isDragging = false),
      onDragDone: (details) async {
        setState(() => _isDragging = false);
        final paths = details.files.map((f) => f.path).toList();
        final count = await ref
            .read(libraryProvider.notifier)
            .importPaths(paths);
        if (!context.mounted || count < 0) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              count > 0 ? '拖放导入成功：新增 $count 本' : '拖放的文件已在书库或格式不受支持',
            ),
          ),
        );
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Custom wallpaper backdrop sits behind the transparent Scaffold
          const _WallpaperBackdropLayer(),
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
                          tabBuilder: (context, tabIndex) => switch (tabIndex) {
                            1 => const DiscoverScreen(),
                            3 => _BookmarksTab(
                              books: library.books,
                              onOpenBook: _openBook,
                            ),
                            4 => const _AppearanceTab(),
                            _ => _BookshelfBody(
                              library: library,
                              darkMode: darkMode,
                              paperPresetId: paperPresetId,
                              pageTurnMode: pageTurnMode,
                              accent: accent,
                              gradientColors: gradientColors,
                              isDesktop: isDesktop,
                              isComicTab: tabIndex == 2,
                              searchController: _searchController,
                              searchFocus: _searchFocus,
                              onImport: _pickAndImportFiles,
                              onOpenBook: _openBook,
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
                      duration: LuminaMotion.shortDuration,
                      curve: LuminaMotion.emphasizedDecelerate,
                      child: Container(
                        color: scheme.surface.withValues(alpha: 0.90),
                        child: Center(
                          child: AnimatedScale(
                            scale: _isDragging ? 1.0 : 0.92,
                            duration: LuminaMotion.shortDuration,
                            curve: LuminaMotion.emphasizedDecelerate,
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
                                    '松开即可导入到 Lumina 书库',
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleMedium,
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    '支持 EPUB · MOBI/AZW3 · PDF · TXT · DOCX · MD · CBZ/CBR/CB7/CBT · GIF/WebP/APNG',
                                    textAlign: TextAlign.center,
                                    style: Theme.of(context).textTheme.bodySmall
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
                    duration: LuminaMotion.shortDuration,
                    curve: LuminaMotion.emphasizedDecelerate,
                    child: AnimatedOpacity(
                      opacity: showMobileFab ? 1.0 : 0.0,
                      duration: LuminaMotion.microDuration,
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
                          color: scheme.outlineVariant.withValues(alpha: 0.35),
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
    );
  }
}

/// Isolated wallpaper layer that reacts ONLY to wallpaper path, opacity, and
/// blur so sliding backdrop sliders never rebuilds the books or tabs above it.
class _WallpaperBackdropLayer extends ConsumerWidget {
  const _WallpaperBackdropLayer();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (path, opacity, blur) = ref.watch(
      settingsProvider.select(
        (s) => (s.customBackgroundPath, s.backgroundOpacity, s.backgroundBlur),
      ),
    );
    final scheme = Theme.of(context).colorScheme;
    if (path == null || path.trim().isEmpty) {
      return ColoredBox(color: scheme.surface);
    }

    final isAnim = MediaFormatUtils.isLikelyAnimatedPath(path);
    Widget switchedWallpaper = AnimatedSwitcher(
      duration: const Duration(milliseconds: 380),
      switchInCurve: LuminaMotion.emphasizedDecelerate,
      switchOutCurve: LuminaMotion.emphasizedAccelerate,
      child: SizedBox.expand(
        key: ValueKey<String>('wp_$path'),
        child: Image.file(
          File(path),
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          cacheWidth: isAnim ? null : 1440,
          gaplessPlayback: true,
          filterQuality: FilterQuality.medium,
          errorBuilder: (_, _, _) => ColoredBox(color: scheme.surface),
        ),
      ),
    );

    if (blur > 0.2) {
      switchedWallpaper = ImageFiltered(
        imageFilter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
        child: switchedWallpaper,
      );
    }

    return RepaintBoundary(
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: scheme.surface),
          switchedWallpaper,
          // Smart readability veil derived from the active Monet color scheme
          AnimatedContainer(
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
            color: scheme.surface.withValues(
              alpha: (1.0 - opacity).clamp(0.15, 0.88),
            ),
          ),
        ],
      ),
    );
  }
}

class _BookshelfBody extends ConsumerWidget {
  const _BookshelfBody({
    required this.library,
    required this.darkMode,
    required this.paperPresetId,
    required this.pageTurnMode,
    required this.accent,
    required this.gradientColors,
    required this.isDesktop,
    required this.isComicTab,
    required this.searchController,
    required this.searchFocus,
    required this.onImport,
    required this.onOpenBook,
    required this.onOpenDiscover,
  });

  final LibraryState library;
  final bool darkMode;
  final String paperPresetId;
  final PageTurnMode pageTurnMode;
  final AppAccentSeed accent;
  final List<Color> gradientColors;
  final bool isDesktop;
  final bool isComicTab;
  final TextEditingController searchController;
  final FocusNode searchFocus;
  final VoidCallback onImport;
  final ValueChanged<BookItem> onOpenBook;
  final VoidCallback onOpenDiscover;

  Future<void> _promptCreateCollection(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final ctrl = TextEditingController();
    final created = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新建收藏夹'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '输入收藏夹名称，如“必读经典”'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (created != null && created.isNotEmpty) {
      await ref.read(libraryProvider.notifier).createCollection(created);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    // Filter per-tab independently so Bookshelf <-> Comic tab crossfades never
    // flash the wrong dataset on the outgoing tab.
    final q = library.searchQuery.trim().toLowerCase();
    final books = isComicTab
        ? library.books.where((b) {
            if (!b.format.isComic) return false;
            if (q.isEmpty) return true;
            return b.title.toLowerCase().contains(q) ||
                b.author.toLowerCase().contains(q) ||
                b.format.badge.toLowerCase().contains(q);
          }).toList()
        : library.filteredBooks;
    final lastBook = library.lastReadBook;
    final paper = PaperPreset.fromId(paperPresetId);
    final favCount = library.books.where((b) => b.isFavorite).length;
    final hPad = isDesktop ? 24.0 : 16.0;

    return CustomScrollView(
      scrollCacheExtent: const ScrollCacheExtent.viewport(1.2),
      physics: const BouncingScrollPhysics(
        parent: AlwaysScrollableScrollPhysics(),
      ),
      slivers: [
        // Compact, airy top search bar + single-row filter strip
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.fromLTRB(hPad, 14, hPad, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: ListenableBuilder(
                        listenable: searchFocus,
                        builder: (context, child) {
                          final focused = searchFocus.hasFocus;
                          return AnimatedContainer(
                            duration: const Duration(milliseconds: 220),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(999),
                              boxShadow: focused
                                  ? [
                                      BoxShadow(
                                        color: gradientColors[1].withValues(
                                          alpha: 0.24,
                                        ),
                                        blurRadius: 16,
                                      ),
                                    ]
                                  : const [],
                            ),
                            child: child,
                          );
                        },
                        child: TextField(
                          controller: searchController,
                          focusNode: searchFocus,
                          onChanged: (v) => ref
                              .read(libraryProvider.notifier)
                              .setSearchQuery(v),
                          decoration: LuminaTheme.searchPillDecoration(
                            context,
                            hintText: isComicTab
                                ? '搜索本地 CBZ 或在线漫画…'
                                : '搜索书名、作者或格式…',
                            prefixIcon: Icon(
                              Icons.search_rounded,
                              color: scheme.primary,
                              size: 20,
                            ),
                            suffixIcon: library.searchQuery.isNotEmpty
                                ? IconButton(
                                    icon: const Icon(
                                      Icons.close_rounded,
                                      size: 18,
                                    ),
                                    onPressed: () {
                                      searchController.clear();
                                      ref
                                          .read(libraryProvider.notifier)
                                          .setSearchQuery('');
                                    },
                                  )
                                : null,
                          ),
                        ),
                      ),
                    ),
                    if (isDesktop) ...[
                      const SizedBox(width: 10),
                      FilledButton.icon(
                        onPressed: library.isImporting ? null : onImport,
                        icon: library.isImporting
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.upload_file_rounded, size: 18),
                        label: const Text('导入书籍'),
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 14,
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(width: 8),
                    IconButton.filledTonal(
                      tooltip: darkMode ? '切换浅色外观' : '切换深色外观',
                      onPressed: () {
                        HapticFeedback.selectionClick();
                        ref
                            .read(settingsProvider.notifier)
                            .setDarkMode(!darkMode);
                      },
                      icon: FluidIconSwitcher(
                        icon: darkMode
                            ? Icons.light_mode_rounded
                            : Icons.dark_mode_rounded,
                        size: 20,
                      ),
                    ),
                  ],
                ),

                // Single clean filter row (Collections + compact Format dropdown)
                if (!isComicTab) ...[
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              ChoiceChip(
                                visualDensity: VisualDensity.compact,
                                label: Text('全部 (${library.books.length})'),
                                selected:
                                    !library.favoritesOnly &&
                                    library.selectedCollection == null &&
                                    library.formatFilter == null,
                                onSelected: (_) {
                                  ref
                                      .read(libraryProvider.notifier)
                                      .setSelectedCollection(null);
                                  ref
                                      .read(libraryProvider.notifier)
                                      .setFormatFilter(null);
                                },
                              ),
                              const SizedBox(width: 8),
                              ChoiceChip(
                                visualDensity: VisualDensity.compact,
                                avatar: const Icon(
                                  Icons.star_rounded,
                                  size: 15,
                                ),
                                label: Text('收藏 ($favCount)'),
                                selected: library.favoritesOnly,
                                onSelected: (v) => ref
                                    .read(libraryProvider.notifier)
                                    .setFavoritesOnly(v),
                              ),
                              const SizedBox(width: 8),
                              for (final col in library.collections) ...[
                                ChoiceChip(
                                  visualDensity: VisualDensity.compact,
                                  label: Text(col),
                                  selected: library.selectedCollection == col,
                                  onSelected: (v) => ref
                                      .read(libraryProvider.notifier)
                                      .setSelectedCollection(v ? col : null),
                                ),
                                const SizedBox(width: 8),
                              ],
                              ActionChip(
                                visualDensity: VisualDensity.compact,
                                avatar: const Icon(Icons.add_rounded, size: 15),
                                label: const Text('新建'),
                                onPressed: () =>
                                    _promptCreateCollection(context, ref),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      PopupMenuButton<BookFormat?>(
                        tooltip: '按格式筛选',
                        initialValue: library.formatFilter,
                        onSelected: (fmt) => ref
                            .read(libraryProvider.notifier)
                            .setFormatFilter(fmt),
                        itemBuilder: (ctx) => [
                          PopupMenuItem<BookFormat?>(
                            value: null,
                            child: Row(
                              children: [
                                Icon(
                                  library.formatFilter == null
                                      ? Icons.check_rounded
                                      : Icons.all_inclusive_rounded,
                                  size: 18,
                                ),
                                const SizedBox(width: 10),
                                const Text('全部格式'),
                              ],
                            ),
                          ),
                          const PopupMenuDivider(),
                          for (final fmt in BookFormat.values)
                            PopupMenuItem<BookFormat?>(
                              value: fmt,
                              child: Row(
                                children: [
                                  Icon(
                                    library.formatFilter == fmt
                                        ? Icons.check_rounded
                                        : (fmt.isComic
                                              ? Icons.collections_outlined
                                              : Icons.description_outlined),
                                    size: 18,
                                  ),
                                  const SizedBox(width: 10),
                                  Text(fmt.badge),
                                ],
                              ),
                            ),
                        ],
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 11,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: library.formatFilter != null
                                ? scheme.primaryContainer
                                : scheme.surfaceContainerLow,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: library.formatFilter != null
                                  ? Colors.transparent
                                  : scheme.outlineVariant.withValues(
                                      alpha: 0.35,
                                    ),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.filter_list_rounded,
                                size: 16,
                                color: library.formatFilter != null
                                    ? scheme.onPrimaryContainer
                                    : scheme.onSurfaceVariant,
                              ),
                              if (library.formatFilter != null) ...[
                                const SizedBox(width: 4),
                                Text(
                                  library.formatFilter!.badge,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: scheme.onPrimaryContainer,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),

        // Continue Reading Hero Card (hidden in Comic tab or when filtering)
        if (!isComicTab &&
            lastBook != null &&
            library.searchQuery.isEmpty &&
            !library.favoritesOnly &&
            library.selectedCollection == null &&
            library.formatFilter == null)
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 16),
              child: _ContinueReadingCard(
                book: lastBook,
                paperName: paper.name,
                pageTurnLabel: pageTurnMode.label,
                gradientColors: gradientColors,
                isDesktop: isDesktop,
                onContinue: () => onOpenBook(lastBook),
              ),
            ),
          ),

        // Loading / Empty / Book Grid
        if (library.isLoading)
          const SliverFillRemaining(
            child: Center(child: CircularProgressIndicator()),
          )
        else if (library.statusMessage != null && library.books.isEmpty)
          SliverFillRemaining(
            child: Center(child: Text(library.statusMessage!)),
          )
        else if (books.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: _EmptyShelfState(
              hasAnyBooks: library.books.isNotEmpty,
              isComicTab: isComicTab,
              accent: accent,
              onImport: onImport,
              onOpenDiscover: onOpenDiscover,
            ),
          )
        else ...[
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(hPad, 2, hPad, 10),
              child: Row(
                children: [
                  Text(
                    isComicTab
                        ? '漫画书架 (${books.length})'
                        : (library.selectedCollection ??
                              (library.favoritesOnly
                                  ? '我的收藏 (${books.length})'
                                  : '全部藏书 (${books.length})')),
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const Spacer(),
                  if (isDesktop)
                    Text(
                      '支持拖放文件导入',
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, isDesktop ? 32 : 88),
            sliver: SliverGrid(
              gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: isDesktop ? 176 : 168,
                mainAxisSpacing: 16,
                crossAxisSpacing: 14,
                childAspectRatio: 0.59,
              ),
              delegate: SliverChildBuilderDelegate((context, index) {
                final book = books[index];
                return _BookGridCard(
                  book: book,
                  allCollections: library.collections,
                  onTap: () => onOpenBook(book),
                  onToggleFavorite: () => ref
                      .read(libraryProvider.notifier)
                      .toggleFavorite(book.id),
                  onUpdateCollections: (cols) => ref
                      .read(libraryProvider.notifier)
                      .setBookCollections(book.id, cols),
                  onDelete: () =>
                      ref.read(libraryProvider.notifier).deleteBook(book),
                );
              }, childCount: books.length),
            ),
          ),
        ],
      ],
    );
  }
}

class _ContinueReadingCard extends StatelessWidget {
  const _ContinueReadingCard({
    required this.book,
    required this.paperName,
    required this.pageTurnLabel,
    required this.gradientColors,
    required this.isDesktop,
    required this.onContinue,
  });

  final BookItem book;
  final String paperName;
  final String pageTurnLabel;
  final List<Color> gradientColors;
  final bool isDesktop;
  final VoidCallback onContinue;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pct = (book.progress * 100).round();

    return LuminaSpringPressable(
      onTap: onContinue,
      pressedScale: 0.982,
      hoverScale: 1.008,
      borderRadius: BorderRadius.circular(20),
      enableHaptics: true,
      child: Card(
        clipBehavior: Clip.antiAlias,
        child: Stack(
          children: [
            Positioned(
              right: -36,
              top: -36,
              child: Container(
                width: 200,
                height: 200,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      gradientColors[1].withValues(alpha: 0.16),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.all(isDesktop ? 18 : 14),
              child: Row(
                children: [
                  SizedBox(
                    width: isDesktop ? 76 : 64,
                    height: isDesktop ? 106 : 90,
                    child: BookCoverArt(
                      book: book,
                      borderRadius: 12,
                      showBadge: false,
                    ),
                  ),
                  SizedBox(width: isDesktop ? 18 : 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: LinearGradient(
                                  colors: gradientColors,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                '继续阅读 · $paperName · $pageTurnLabel',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(
                                      color: scheme.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 5),
                        Text(
                          book.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              (isDesktop
                                      ? Theme.of(context).textTheme.titleLarge
                                      : Theme.of(context).textTheme.titleMedium)
                                  ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          book.chapterTitle.isNotEmpty
                              ? '${book.author} · ${book.chapterTitle}'
                              : '${book.author} · ${book.format.badge}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(999),
                                child: LinearProgressIndicator(
                                  value: book.progress.clamp(0.02, 1.0),
                                  minHeight: 5,
                                  backgroundColor: scheme.surfaceContainerHigh,
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Text(
                              '$pct%',
                              style: Theme.of(context).textTheme.labelSmall
                                  ?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  if (isDesktop)
                    FilledButton.tonal(
                      onPressed: onContinue,
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 12,
                        ),
                      ),
                      child: const Text('继续阅读'),
                    )
                  else
                    Icon(
                      Icons.chevron_right_rounded,
                      color: scheme.onSurfaceVariant,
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

class _BookGridCard extends StatelessWidget {
  const _BookGridCard({
    required this.book,
    required this.allCollections,
    required this.onTap,
    required this.onToggleFavorite,
    required this.onUpdateCollections,
    required this.onDelete,
  });

  final BookItem book;
  final List<String> allCollections;
  final VoidCallback onTap;
  final VoidCallback onToggleFavorite;
  final ValueChanged<List<String>> onUpdateCollections;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pct = (book.progress * 100).round();

    return LuminaSpringPressable(
      borderRadius: BorderRadius.circular(18),
      pressedScale: 0.955,
      hoverScale: 1.022,
      enableHaptics: true,
      onTap: onTap,
      onLongPress: () => _showActions(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.08),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  BookCoverArt(book: book, borderRadius: 16),
                  if (book.isFavorite)
                    Positioned(
                      top: 7,
                      right: 7,
                      child: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.50),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.star_rounded,
                          size: 13,
                          color: Color(0xFFFFCA28),
                        ),
                      ),
                    ),
                  if (book.progress > 0.005)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: ClipRRect(
                        borderRadius: const BorderRadius.vertical(
                          bottom: Radius.circular(16),
                        ),
                        child: LinearProgressIndicator(
                          value: book.progress,
                          minHeight: 3.5,
                          backgroundColor: Colors.black.withValues(alpha: 0.28),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Text(
                  book.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              SizedBox(
                width: 24,
                height: 24,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  iconSize: 16,
                  tooltip: '更多操作',
                  onPressed: () => _showActions(context),
                  icon: Icon(
                    Icons.more_vert_rounded,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: Text(
                  book.author,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
              if (pct > 0)
                Text(
                  '$pct%',
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
            ],
          ),
        ],
      ),
    );
  }

  void _showActions(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.menu_book_rounded),
                title: Text('打开《${book.title}》'),
                subtitle: Text(
                  book.format == BookFormat.onlineManga
                      ? '${book.format.badge} · ${book.author}'
                      : '${book.format.badge} · ${(book.fileSize / 1024).toStringAsFixed(0)} KB',
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  onTap();
                },
              ),
              ListTile(
                leading: Icon(
                  book.isFavorite
                      ? Icons.star_rounded
                      : Icons.star_outline_rounded,
                  color: book.isFavorite ? const Color(0xFFFFB300) : null,
                ),
                title: Text(book.isFavorite ? '取消收藏' : '加入收藏'),
                onTap: () {
                  Navigator.pop(ctx);
                  onToggleFavorite();
                },
              ),
              ListTile(
                leading: const Icon(Icons.folder_copy_outlined),
                title: const Text('整理到收藏夹…'),
                subtitle: book.collections.isEmpty
                    ? const Text('未分组')
                    : Text(book.collections.join(' · ')),
                onTap: () async {
                  Navigator.pop(ctx);
                  final selected = Set<String>.from(book.collections);
                  final result = await showDialog<List<String>>(
                    context: context,
                    builder: (dCtx) => StatefulBuilder(
                      builder: (dCtx, setModalState) => AlertDialog(
                        title: Text('《${book.title}》所属收藏夹'),
                        content: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final col in allCollections)
                              FilterChip(
                                label: Text(col),
                                selected: selected.contains(col),
                                onSelected: (v) {
                                  setModalState(() {
                                    if (v) {
                                      selected.add(col);
                                    } else {
                                      selected.remove(col);
                                    }
                                  });
                                },
                              ),
                          ],
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dCtx),
                            child: const Text('取消'),
                          ),
                          FilledButton(
                            onPressed: () =>
                                Navigator.pop(dCtx, selected.toList()),
                            child: const Text('保存'),
                          ),
                        ],
                      ),
                    ),
                  );
                  if (result != null) onUpdateCollections(result);
                },
              ),
              ListTile(
                leading: Icon(
                  Icons.delete_outline_rounded,
                  color: Theme.of(ctx).colorScheme.error,
                ),
                title: Text(
                  '从书库移出',
                  style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  onDelete();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyShelfState extends StatelessWidget {
  const _EmptyShelfState({
    required this.hasAnyBooks,
    required this.isComicTab,
    required this.accent,
    required this.onImport,
    required this.onOpenDiscover,
  });

  final bool hasAnyBooks;
  final bool isComicTab;
  final AppAccentSeed accent;
  final VoidCallback onImport;
  final VoidCallback onOpenDiscover;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 440),
        margin: const EdgeInsets.all(24),
        padding: const EdgeInsets.all(28),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLowest,
          borderRadius: BorderRadius.circular(28),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.36),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 60,
              height: 60,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(20),
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: accent.gradientColors,
                ),
              ),
              child: Icon(
                isComicTab
                    ? Icons.grid_view_rounded
                    : Icons.auto_stories_rounded,
                color: Colors.white,
                size: 30,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              isComicTab
                  ? '漫画书架还是空的'
                  : (hasAnyBooks ? '当前筛选下暂无书籍' : '欢迎来到 Lumina Read'),
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              isComicTab
                  ? '支持导入 CBZ / CBR / CB7 / CBT 漫画包、GIF / WebP / APNG 动图，或在「发现」页收藏在线漫画。'
                  : (hasAnyBooks
                        ? '试试切换收藏夹、清空格式筛选或更换关键词。'
                        : '拖放本地电子书、漫画包或动图到窗口，也可在「发现」页配置书源搜索。\n支持 EPUB · MOBI/AZW3 · PDF · DOCX · MD · HTML · TXT · CBZ/CBR/CB7/CBT · GIF/WebP/APNG'),
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: scheme.onSurfaceVariant, height: 1.5),
            ),
            const SizedBox(height: 22),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: onImport,
                  icon: const Icon(Icons.upload_file_rounded, size: 18),
                  label: const Text('导入本地文件'),
                ),
                FilledButton.tonalIcon(
                  onPressed: onOpenDiscover,
                  icon: const Icon(Icons.explore_rounded, size: 18),
                  label: const Text('去发现找书'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _BookmarksTab extends ConsumerWidget {
  const _BookmarksTab({required this.books, required this.onOpenBook});

  final List<BookItem> books;
  final void Function(BookItem, BookmarkEntry) onOpenBook;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final all = <(BookItem, BookmarkEntry)>[];
    for (final b in books) {
      for (final m in b.bookmarks) {
        all.add((b, m));
      }
    }
    all.sort((a, b) => b.$2.createdAt.compareTo(a.$2.createdAt));

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '书签与摘录',
            style: Theme.of(context).textTheme.headlineSmall
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 14),
          Expanded(
            child: all.isEmpty
                ? Center(
                    child: Text(
                      '暂无书签，在阅读页轻点正文呼出菜单后即可添加书签。',
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: all.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, index) {
                      final (book, mark) = all[index];
                      return Card(
                        child: ListTile(
                          leading: SizedBox(
                            width: 38,
                            height: 52,
                            child: BookCoverArt(
                              book: book,
                              borderRadius: 8,
                              showBadge: false,
                            ),
                          ),
                          title: Text(
                            '${book.title} · ${mark.label}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            mark.excerpt,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: IconButton(
                            icon: const Icon(Icons.delete_outline_rounded),
                            onPressed: () => ref
                                .read(libraryProvider.notifier)
                                .removeBookmark(book.id, mark.id),
                          ),
                          onTap: () => onOpenBook(book, mark),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _AppearanceTab extends ConsumerStatefulWidget {
  const _AppearanceTab();

  @override
  ConsumerState<_AppearanceTab> createState() => _AppearanceTabState();
}

class _AppearanceTabState extends ConsumerState<_AppearanceTab> {
  bool _pickingWallpaper = false;

  Future<void> _pickWallpaper() async {
    if (_pickingWallpaper) return;
    setState(() => _pickingWallpaper = true);
    try {
      final files = await FilePicker.pickFiles(
        dialogTitle: '选择自定义主题壁纸（支持静态图与动图）',
        type: FileType.custom,
        allowedExtensions: const [
          'jpg',
          'jpeg',
          'png',
          'webp',
          'gif',
          'apng',
          'bmp',
          'heic',
          'heif',
        ],
      );
      if (files.isEmpty) return;
      final picked = files.first;
      final path = picked.path;
      if (path == null || path.isEmpty) return;
      final bytes = await File(path).readAsBytes();
      if (bytes.isEmpty) return;

      final extraction = await ref
          .read(settingsProvider.notifier)
          .applyCustomWallpaper(bytes: bytes, filename: picked.name);
      if (!mounted) return;
      final autoOn = ref.read(settingsProvider).autoThemeFromWallpaper;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            autoOn
                ? '已应用壁纸，并自动提取 ${extraction.palette.length} 种主题配色（已启用最佳主色）'
                : '已应用自定义壁纸',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('导入壁纸失败：$e')));
    } finally {
      if (mounted) setState(() => _pickingWallpaper = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final notifier = ref.read(settingsProvider.notifier);
    final activePaper = PaperPreset.fromId(settings.paperPresetId);
    final scheme = Theme.of(context).colorScheme;
    final hasWallpaper = settings.hasCustomWallpaper;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 36),
          children: [
            Text(
              '视觉与阅读外观',
              style: Theme.of(context).textTheme.headlineSmall
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            Text(
              'Google AI-Era 视觉语言 · 自定义壁纸智能取色与纸质材质',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 18),

            // Custom Wallpaper + Automatic Monet Color Matching Card
            Card(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.wallpaper_rounded,
                          size: 20,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '个性壁纸与智能主题取色',
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                        if (hasWallpaper)
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: notifier.clearCustomWallpaper,
                            icon: const Icon(Icons.close_rounded, size: 16),
                            label: const Text(
                              '移除',
                              maxLines: 1,
                              softWrap: false,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),

                    // Interactive Wallpaper Preview Banner
                    LuminaSpringPressable(
                      borderRadius: BorderRadius.circular(18),
                      pressedScale: 0.985,
                      hoverScale: 1.006,
                      enableHaptics: true,
                      onTap: _pickingWallpaper ? null : _pickWallpaper,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(18),
                        child: Container(
                          height: 156,
                          width: double.infinity,
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerHigh,
                            border: Border.all(
                              color: scheme.primary.withValues(alpha: 0.25),
                            ),
                            borderRadius: BorderRadius.circular(18),
                          ),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              if (hasWallpaper)
                                Image.file(
                                  File(settings.customBackgroundPath!),
                                  fit: BoxFit.cover,
                                  cacheWidth:
                                      MediaFormatUtils.isLikelyAnimatedPath(
                                        settings.customBackgroundPath!,
                                      )
                                      ? null
                                      : 800,
                                  gaplessPlayback: true,
                                  errorBuilder: (_, _, _) => Container(
                                    color: scheme.surfaceContainerHigh,
                                  ),
                                )
                              else
                                DecoratedBox(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.topLeft,
                                      end: Alignment.bottomRight,
                                      colors: [
                                        scheme.primaryContainer,
                                        scheme.tertiaryContainer,
                                      ],
                                    ),
                                  ),
                                ),
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: [
                                      Colors.transparent,
                                      Colors.black.withValues(
                                        alpha: hasWallpaper ? 0.62 : 0.16,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              Positioned(
                                left: 16,
                                right: 16,
                                bottom: 14,
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            hasWallpaper
                                                ? '自定义壁纸生效中'
                                                : '点击上传背景',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: hasWallpaper
                                                  ? Colors.white
                                                  : scheme.onPrimaryContainer,
                                              fontSize: 15,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            hasWallpaper
                                                ? '点击更换图片 · 自动匹配整套 Material 3 主题配色'
                                                : '支持 JPG · PNG · WebP · GIF 动态壁纸，自动提取最佳主题色',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: hasWallpaper
                                                  ? Colors.white.withValues(
                                                      alpha: 0.84,
                                                    )
                                                  : scheme.onPrimaryContainer
                                                        .withValues(
                                                          alpha: 0.78,
                                                        ),
                                              fontSize: 12,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    FilledButton.tonalIcon(
                                      onPressed: _pickingWallpaper
                                          ? null
                                          : _pickWallpaper,
                                      icon: _pickingWallpaper
                                          ? const SizedBox(
                                              width: 15,
                                              height: 15,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                              ),
                                            )
                                          : const Icon(
                                              Icons.add_photo_alternate_rounded,
                                              size: 17,
                                            ),
                                      label: Text(
                                        hasWallpaper ? '更换' : '选图',
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                      style: FilledButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),

                    const SizedBox(height: 12),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('随壁纸自动匹配主题配色'),
                      subtitle: const Text('更换背景图时，自动识别画面主色调并同步切换全套按钮与卡片配色'),
                      value: settings.autoThemeFromWallpaper,
                      onChanged: notifier.setAutoThemeFromWallpaper,
                    ),

                    // Extracted Wallpaper Monet Palette Swatches
                    if (settings.wallpaperPalette.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        '已从当前壁纸提取的匹配配色（点选可切换备选主色）',
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          for (
                            int i = 0;
                            i < settings.wallpaperPalette.length;
                            i++
                          )
                            Builder(
                              builder: (context) {
                                final argb = settings.wallpaperPalette[i];
                                final color = Color(argb);
                                final isSelected =
                                    settings.customAccentColorValue == argb;
                                return LuminaSpringPressable(
                                  borderRadius: BorderRadius.circular(999),
                                  pressedScale: 0.90,
                                  hoverScale: 1.08,
                                  enableHaptics: true,
                                  onTap: () =>
                                      notifier.setCustomAccentColor(argb),
                                  child: AnimatedContainer(
                                    duration: LuminaMotion.shortDuration,
                                    width: 40,
                                    height: 40,
                                    decoration: BoxDecoration(
                                      color: color,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: isSelected
                                            ? scheme.onSurface
                                            : Colors.white.withValues(
                                                alpha: 0.55,
                                              ),
                                        width: isSelected ? 2.6 : 1.4,
                                      ),
                                      boxShadow: [
                                        BoxShadow(
                                          color: color.withValues(alpha: 0.36),
                                          blurRadius: isSelected ? 10 : 4,
                                        ),
                                      ],
                                    ),
                                    child: isSelected
                                        ? const Icon(
                                            Icons.check_rounded,
                                            size: 20,
                                            color: Colors.white,
                                          )
                                        : null,
                                  ),
                                );
                              },
                            ),
                        ],
                      ),
                    ],

                    // Live Backdrop Opacity & Blur Controls when wallpaper is active
                    if (hasWallpaper) ...[
                      const Divider(height: 24),
                      Row(
                        children: [
                          SizedBox(
                            width: 78,
                            child: Text(
                              '壁纸显露度',
                              maxLines: 1,
                              softWrap: false,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                          Expanded(
                            child: Slider(
                              value: settings.backgroundOpacity.clamp(
                                0.15,
                                0.85,
                              ),
                              min: 0.15,
                              max: 0.85,
                              onChanged: notifier.setBackgroundOpacity,
                            ),
                          ),
                          SizedBox(
                            width: 42,
                            child: Text(
                              '${(settings.backgroundOpacity * 100).round()}%',
                              textAlign: TextAlign.right,
                              style: Theme.of(context).textTheme.labelSmall,
                            ),
                          ),
                        ],
                      ),
                      Row(
                        children: [
                          SizedBox(
                            width: 78,
                            child: Text(
                              '背景柔和模糊',
                              maxLines: 1,
                              softWrap: false,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                          Expanded(
                            child: Slider(
                              value: settings.backgroundBlur.clamp(0.0, 18.0),
                              min: 0.0,
                              max: 18.0,
                              onChanged: notifier.setBackgroundBlur,
                            ),
                          ),
                          SizedBox(
                            width: 42,
                            child: Text(
                              settings.backgroundBlur.toStringAsFixed(0),
                              textAlign: TextAlign.right,
                              style: Theme.of(context).textTheme.labelSmall,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),

            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('应用深色模式'),
                      subtitle: const Text('调整书架与工具栏外壳为低眩光深色'),
                      value: settings.darkMode,
                      onChanged: notifier.setDarkMode,
                    ),
                    const Divider(height: 24),
                    Text(
                      '默认阅读翻页方式',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 10),
                    LuminaSegmentedControl<PageTurnMode>(
                      options: const [
                        LuminaSegmentOption(
                          value: PageTurnMode.curl,
                          icon: Icons.auto_stories_outlined,
                          label: '仿真翻页',
                        ),
                        LuminaSegmentOption(
                          value: PageTurnMode.slide,
                          icon: Icons.swipe_left_outlined,
                          label: '平滑翻页',
                        ),
                        LuminaSegmentOption(
                          value: PageTurnMode.scroll,
                          icon: Icons.swap_vert_rounded,
                          label: '直屏滚动',
                        ),
                      ],
                      selected: settings.pageTurnMode,
                      onChanged: notifier.setPageTurnMode,
                    ),
                    const Divider(height: 28),
                    Text(
                      '预设动态光谱主题色',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final seed in AppAccentSeed.values)
                          ChoiceChip(
                            avatar: Container(
                              width: 15,
                              height: 15,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: LinearGradient(
                                  colors: seed.gradientColors,
                                ),
                              ),
                            ),
                            label: Text(seed.label),
                            selected:
                                settings.customAccentColorValue == null &&
                                settings.accentSeedId == seed.id,
                            onSelected: (_) => notifier.setAccentSeed(seed.id),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '默认阅读纸质预设',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final preset in PaperPreset.presets)
                          LuminaSpringPressable(
                            borderRadius: BorderRadius.circular(999),
                            pressedScale: 0.94,
                            hoverScale: 1.03,
                            enableHaptics: true,
                            onTap: () => notifier.setPaperPreset(preset.id),
                            child: AnimatedContainer(
                              duration: LuminaMotion.shortDuration,
                              curve: LuminaMotion.emphasizedDecelerate,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 13,
                                vertical: 7,
                              ),
                              decoration: BoxDecoration(
                                color: preset.background,
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: activePaper.id == preset.id
                                      ? scheme.primary
                                      : preset.mutedForeground.withValues(
                                          alpha: 0.3,
                                        ),
                                  width: activePaper.id == preset.id ? 2 : 1,
                                ),
                              ),
                              child: Text(
                                preset.name,
                                style: TextStyle(
                                  color: preset.foreground,
                                  fontWeight: activePaper.id == preset.id
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(18),
                      child: SizedBox(
                        height: 112,
                        child: PaperBackground(
                          preset: activePaper,
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  '纸质预览 · ${activePaper.name}',
                                  style: TextStyle(
                                    color: activePaper.mutedForeground,
                                    fontSize: 12,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  '“在三维空间里看起来有内外之分，但在拓扑学上，克莱因瓶其实只有一个面。”',
                                  style: TextStyle(
                                    color: activePaper.foreground,
                                    fontSize: 15,
                                    height: 1.6,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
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
