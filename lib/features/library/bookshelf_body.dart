import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/widgets/input_dialog.dart';
import '../../core/models/book.dart';
import '../../core/motion/folilume_motion.dart';
import '../../core/theme/app_theme.dart';
import '../../core/theme/paper_theme.dart';
import '../manga/manga_follow_provider.dart';
import '../manga/offline_download_provider.dart';
import 'library_providers.dart';

import 'bookshelf_cards.dart';

class BookshelfBody extends ConsumerWidget {
  const BookshelfBody({
    super.key,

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
    this.onOpenOfflineChapter,
    required this.onOpenDiscover,
    this.isSelectionMode = false,
    this.selectedIds = const <String>{},
    this.onEnterSelection,
    this.onToggleSelection,
    this.onSelectAll,
    this.onExitSelection,
  });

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
  final void Function(BookItem book, {String? chapterId, String? chapterKey})?
  onOpenOfflineChapter;
  final VoidCallback onOpenDiscover;
  final bool isSelectionMode;
  final Set<String> selectedIds;
  final ValueChanged<String>? onEnterSelection;
  final ValueChanged<String>? onToggleSelection;
  final ValueChanged<List<String>>? onSelectAll;
  final VoidCallback? onExitSelection;

  Future<void> _promptCreateCollection(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final created = await showInputDialog<String>(
      context: context,
      builder: (ctx, dialogRef, fields) {
        final ctrl = fields.controller('ctrl');
        return AlertDialog(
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
        );
      },
    );

    if (context.mounted && created != null && created.isNotEmpty) {
      await ref.read(libraryProvider.notifier).createCollection(created);
    }
  }

  Future<void> _batchAssignCollections(
    BuildContext context,
    WidgetRef ref,
    Set<String> targetIds,
    List<String> collections,
  ) async {
    if (targetIds.isEmpty) return;
    final picked = <String>{};
    final chosen = await showDialog<List<String>>(
      context: context,
      builder: (dCtx) => StatefulBuilder(
        builder: (dCtx, setModalState) => AlertDialog(
          scrollable: true,
          title: Text('整理 ${targetIds.length} 本到收藏夹'),
          content: collections.isEmpty
              ? const Text('暂无收藏夹，请先在顶部新建一个收藏夹。')
              : Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final col in collections)
                      FilterChip(
                        label: Text(col),
                        selected: picked.contains(col),
                        onSelected: (v) {
                          setModalState(() {
                            if (v) {
                              picked.add(col);
                            } else {
                              picked.remove(col);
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
              onPressed: picked.isEmpty
                  ? null
                  : () => Navigator.pop(dCtx, picked.toList()),
              child: const Text('确认添加'),
            ),
          ],
        ),
      ),
    );
    if (!context.mounted || chosen == null || chosen.isEmpty) return;
    final count = await ref
        .read(libraryProvider.notifier)
        .addBooksToCollections(targetIds, chosen);
    onExitSelection?.call();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text('已将 $count 本书目加入收藏夹：${chosen.join("、")}'),
      ),
    );
  }

  Future<void> _batchRemoveFromCollection(
    BuildContext context,
    WidgetRef ref,
    Set<String> targetIds,
    String collectionName,
  ) async {
    if (targetIds.isEmpty) return;
    final count = await ref
        .read(libraryProvider.notifier)
        .removeBooksFromCollection(targetIds, collectionName);
    onExitSelection?.call();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text('已从「$collectionName」移出 $count 本书目（仍保留在书库）'),
      ),
    );
  }

  Future<void> _batchUnfavorite(
    BuildContext context,
    WidgetRef ref,
    Set<String> targetIds,
  ) async {
    if (targetIds.isEmpty) return;
    final count = await ref
        .read(libraryProvider.notifier)
        .setBooksFavorite(targetIds, false);
    onExitSelection?.call();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text('已取消收藏 $count 本书目'),
      ),
    );
  }

  Future<void> _batchDelete(
    BuildContext context,
    WidgetRef ref,
    Set<String> targetIds,
  ) async {
    if (targetIds.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: const Text('批量删除书目'),
        content: Text(
          '确定要删除选中的 ${targetIds.length} 本书籍或漫画吗？本地导入文件将一并从书库移除，在线漫画将从书架移出。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dCtx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dCtx).colorScheme.error,
              foregroundColor: Theme.of(dCtx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(dCtx, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (!context.mounted || confirmed != true) return;
    final deleted = await ref
        .read(libraryProvider.notifier)
        .deleteBooks(targetIds);
    onExitSelection?.call();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text('已从书库删除 $deleted 本书目'),
      ),
    );
  }

  static IconData _iconForSortMode(BookSortMode mode) {
    switch (mode) {
      case BookSortMode.recentRead:
        return Icons.history_rounded;
      case BookSortMode.addedNewest:
        return Icons.schedule_rounded;
      case BookSortMode.addedOldest:
        return Icons.update_rounded;
      case BookSortMode.titleAsc:
        return Icons.sort_by_alpha_rounded;
      case BookSortMode.progressDesc:
        return Icons.donut_large_rounded;
      case BookSortMode.authorAsc:
        return Icons.person_outline_rounded;
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final sortMode = ref.watch(
      settingsProvider.select(
        (s) => isComicTab ? s.comicSortMode : s.shelfSortMode,
      ),
    );
    // Watch only shelf-relevant slices (excluding lastSavedAt/hasUnsavedChanges/
    // lastSaveError) and reuse memoized filtered/sorted lists per state.
    final (
      books,
      lastBook,
      favCount,
      totalBookCount,
      isLoading,
      isImporting,
      searchQuery,
      formatFilter,
      selectedCollection,
      favoritesOnly,
      collections,
      statusMessage,
    ) = ref.watch(
      libraryProvider.select(
        (s) => (
          s.sortedBooksFor(isComicTab: isComicTab, sortMode: sortMode),
          s.lastReadBook,
          s.favoriteCount,
          s.books.length,
          s.isLoading,
          s.isImporting,
          s.searchQuery,
          s.formatFilter,
          s.selectedCollection,
          s.favoritesOnly,
          s.collections,
          s.statusMessage,
        ),
      ),
    );
    final library = LibraryState(
      books: books,
      collections: collections,
      isLoading: isLoading,
      isImporting: isImporting,
      searchQuery: searchQuery,
      formatFilter: formatFilter,
      selectedCollection: selectedCollection,
      favoritesOnly: favoritesOnly,
      statusMessage: statusMessage,
    );
    final paper = PaperPreset.fromId(paperPresetId);
    final hPad = isDesktop ? 24.0 : 16.0;

    final visibleIds = books.map((b) => b.id).toList();
    final activeSelectedIds = selectedIds
        .where((id) => visibleIds.contains(id))
        .toSet();
    final allVisibleSelected =
        visibleIds.isNotEmpty &&
        visibleIds.every((id) => activeSelectedIds.contains(id));

    return Stack(
      children: [
        CustomScrollView(
          scrollCacheExtent: const ScrollCacheExtent.viewport(1.2),
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          physics: const BouncingScrollPhysics(
            parent: AlwaysScrollableScrollPhysics(),
          ),
          slivers: [
            // Compact top search bar (or selection bar in multi-select mode)
            SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.fromLTRB(hPad, 14, hPad, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (isSelectionMode)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.secondaryContainer,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Row(
                          children: [
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              tooltip: '退出多选',
                              onPressed: onExitSelection,
                              icon: Icon(
                                Icons.close_rounded,
                                color: scheme.onSecondaryContainer,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                '已选择 ${activeSelectedIds.length} 项',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.titleMedium
                                    ?.copyWith(
                                      fontWeight: FontWeight.w700,
                                      color: scheme.onSecondaryContainer,
                                    ),
                              ),
                            ),
                            TextButton(
                              onPressed: visibleIds.isEmpty
                                  ? null
                                  : () => onSelectAll?.call(
                                      allVisibleSelected
                                          ? const []
                                          : visibleIds,
                                    ),
                              child: Text(
                                allVisibleSelected ? '取消全选' : '全选',
                                style: TextStyle(
                                  fontWeight: FontWeight.w700,
                                  color: scheme.onSecondaryContainer,
                                ),
                              ),
                            ),
                          ],
                        ),
                      )
                    else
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
                                              color: gradientColors[1]
                                                  .withValues(alpha: 0.24),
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
                                textInputAction: TextInputAction.search,
                                onSubmitted: (_) => searchFocus.unfocus(),
                                onTapOutside: (_) => searchFocus.unfocus(),
                                onChanged: (v) => ref
                                    .read(libraryProvider.notifier)
                                    .setSearchQuery(v),
                                decoration: FolilumeTheme.searchPillDecoration(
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
                                  : const Icon(
                                      Icons.upload_file_rounded,
                                      size: 18,
                                    ),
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
                    if (isComicTab) ...[
                      const SizedBox(height: 10),
                      Builder(
                        builder: (ctx) {
                          final followState = ref.watch(mangaFollowProvider);
                          final offlineState = ref.watch(
                            offlineDownloadProvider,
                          );
                          final followedCount = followState.records.values
                              .where((r) => r.following)
                              .length;
                          final updates = followState.totalNewUpdates;
                          final offlineCount =
                              offlineState.completedChapterCount;
                          return SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                ActionChip(
                                  visualDensity: VisualDensity.compact,
                                  avatar: Icon(
                                    updates > 0
                                        ? Icons.notifications_active_rounded
                                        : Icons.rss_feed_rounded,
                                    size: 15,
                                  ),
                                  label: Text(
                                    updates > 0
                                        ? '追更 ($followedCount · +$updates)'
                                        : '追更 ($followedCount)',
                                  ),
                                  onPressed: () {
                                    showModalBottomSheet<void>(
                                      context: context,
                                      isScrollControlled: true,
                                      showDragHandle: true,
                                      builder: (_) => MangaFollowsSheet(
                                        onOpenBook: onOpenBook,
                                      ),
                                    );
                                  },
                                ),
                                const SizedBox(width: 8),
                                ActionChip(
                                  visualDensity: VisualDensity.compact,
                                  avatar: Icon(
                                    offlineState.blocksNetwork
                                        ? Icons.airplanemode_active_rounded
                                        : Icons.download_for_offline_outlined,
                                    size: 15,
                                  ),
                                  label: Text(
                                    offlineCount > 0
                                        ? '离线 ($offlineCount章)'
                                        : '离线下载',
                                  ),
                                  onPressed: () {
                                    showModalBottomSheet<void>(
                                      context: context,
                                      isScrollControlled: true,
                                      showDragHandle: true,
                                      builder: (_) => OfflineDownloadsSheet(
                                        onOpenBook: onOpenBook,
                                        onOpenChapter: onOpenOfflineChapter,
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ],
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
                                    label: Text('全部 ($totalBookCount)'),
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
                                      selected:
                                          library.selectedCollection == col,
                                      onSelected: (v) => ref
                                          .read(libraryProvider.notifier)
                                          .setSelectedCollection(
                                            v ? col : null,
                                          ),
                                    ),
                                    const SizedBox(width: 8),
                                  ],
                                  ActionChip(
                                    visualDensity: VisualDensity.compact,
                                    avatar: const Icon(
                                      Icons.add_rounded,
                                      size: 15,
                                    ),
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

            // Continue Reading Hero Card (hidden in Comic tab, filtering, or selection)
            if (!isComicTab &&
                !isSelectionMode &&
                lastBook != null &&
                library.searchQuery.isEmpty &&
                !library.favoritesOnly &&
                library.selectedCollection == null &&
                library.formatFilter == null)
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 16),
                  child: ContinueReadingCard(
                    book: lastBook,
                    paperName: paper.name,
                    pageTurnLabel: pageTurnMode.label,
                    gradientColors: gradientColors,
                    isDesktop: isDesktop,
                    onContinue: () => onOpenBook(lastBook),
                    onLongPress: onEnterSelection == null
                        ? null
                        : () => onEnterSelection!(lastBook.id),
                  ),
                ),
              ),

            // Loading / Empty / Book Grid
            if (library.isLoading)
              const SliverFillRemaining(
                child: Center(child: CircularProgressIndicator()),
              )
            else if (library.statusMessage != null && totalBookCount == 0)
              SliverFillRemaining(
                child: Center(child: Text(library.statusMessage!)),
              )
            else if (books.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: EmptyShelfState(
                  hasAnyBooks: totalBookCount > 0,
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
                      Expanded(
                        child: Text(
                          isComicTab
                              ? '漫画书架 (${books.length})'
                              : (library.selectedCollection ??
                                    (library.favoritesOnly
                                        ? '我的收藏 (${books.length})'
                                        : '全部藏书 (${books.length})')),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall
                              ?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: scheme.onSurfaceVariant,
                              ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      if (isSelectionMode)
                        Text(
                          '点选封面多选 · 返回键退出',
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        )
                      else
                        PopupMenuButton<BookSortMode>(
                          tooltip: '排序方式',
                          initialValue: sortMode,
                          onSelected: (selectedMode) {
                            HapticFeedback.selectionClick();
                            final notifier = ref.read(
                              settingsProvider.notifier,
                            );
                            if (isComicTab) {
                              notifier.setComicSortMode(selectedMode);
                            } else {
                              notifier.setShelfSortMode(selectedMode);
                            }
                          },
                          itemBuilder: (ctx) => [
                            for (final mode in BookSortMode.values)
                              PopupMenuItem<BookSortMode>(
                                value: mode,
                                child: Row(
                                  children: [
                                    Icon(
                                      mode == sortMode
                                          ? Icons.check_rounded
                                          : _iconForSortMode(mode),
                                      size: 18,
                                      color: mode == sortMode
                                          ? scheme.primary
                                          : scheme.onSurfaceVariant,
                                    ),
                                    const SizedBox(width: 10),
                                    Text(
                                      mode.label,
                                      style: TextStyle(
                                        fontWeight: mode == sortMode
                                            ? FontWeight.w700
                                            : FontWeight.w400,
                                        color: mode == sortMode
                                            ? scheme.primary
                                            : null,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: sortMode != BookSortMode.addedNewest
                                  ? scheme.primaryContainer
                                  : scheme.surfaceContainerLow,
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: sortMode != BookSortMode.addedNewest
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
                                  Icons.sort_rounded,
                                  size: 15,
                                  color: sortMode != BookSortMode.addedNewest
                                      ? scheme.onPrimaryContainer
                                      : scheme.onSurfaceVariant,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  sortMode.shortLabel,
                                  maxLines: 1,
                                  softWrap: false,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: sortMode != BookSortMode.addedNewest
                                        ? scheme.onPrimaryContainer
                                        : scheme.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(width: 2),
                                Icon(
                                  Icons.keyboard_arrow_down_rounded,
                                  size: 15,
                                  color: sortMode != BookSortMode.addedNewest
                                      ? scheme.onPrimaryContainer
                                      : scheme.onSurfaceVariant,
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  hPad,
                  0,
                  hPad,
                  isSelectionMode ? 112 : (isDesktop ? 32 : 88),
                ),
                sliver: SliverGrid(
                  gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: isDesktop ? 176 : 168,
                    mainAxisSpacing: 16,
                    crossAxisSpacing: 14,
                    childAspectRatio: 0.59,
                  ),
                  delegate: SliverChildBuilderDelegate((context, index) {
                    final book = books[index];
                    final isSelected = activeSelectedIds.contains(book.id);
                    final isFollowed =
                        book.isOnlineManga &&
                        (ref.watch(
                          mangaFollowProvider.select(
                            (s) => s.records[book.id]?.following ?? false,
                          ),
                        ));
                    return BookGridCard(
                      book: book,
                      allCollections: library.collections,
                      selectionMode: isSelectionMode,
                      selected: isSelected,
                      isFollowed: isFollowed,
                      onToggleFollow: book.isOnlineManga
                          ? () => ref
                                .read(mangaFollowProvider.notifier)
                                .toggleFollow(book)
                          : null,
                      onEnterSelection: onEnterSelection == null
                          ? null
                          : () => onEnterSelection!(book.id),
                      onTap: isSelectionMode
                          ? () => onToggleSelection?.call(book.id)
                          : () => onOpenBook(book),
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
        ),
        if (isSelectionMode)
          Positioned(
            left: hPad,
            right: hPad,
            bottom: 14,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Material(
                  elevation: 6,
                  borderRadius: BorderRadius.circular(24),
                  color: scheme.surfaceContainerHighest,
                  shadowColor: Colors.black.withValues(alpha: 0.25),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(
                        color: scheme.outlineVariant.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 10,
                              ),
                            ),
                            onPressed: activeSelectedIds.isEmpty
                                ? null
                                : () => _batchAssignCollections(
                                    context,
                                    ref,
                                    activeSelectedIds,
                                    library.collections,
                                  ),
                            icon: const Icon(
                              Icons.folder_copy_outlined,
                              size: 17,
                            ),
                            label: const Text(
                              '收藏夹',
                              maxLines: 1,
                              softWrap: false,
                            ),
                          ),
                        ),
                        if (!isComicTab &&
                            library.selectedCollection != null) ...[
                          const SizedBox(width: 8),
                          Expanded(
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 10,
                                ),
                              ),
                              onPressed: activeSelectedIds.isEmpty
                                  ? null
                                  : () => _batchRemoveFromCollection(
                                      context,
                                      ref,
                                      activeSelectedIds,
                                      library.selectedCollection!,
                                    ),
                              icon: const Icon(
                                Icons.folder_off_outlined,
                                size: 17,
                              ),
                              label: const Text(
                                '移出此夹',
                                maxLines: 1,
                                softWrap: false,
                              ),
                            ),
                          ),
                        ] else if (!isComicTab && library.favoritesOnly) ...[
                          const SizedBox(width: 8),
                          Expanded(
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 10,
                                ),
                              ),
                              onPressed: activeSelectedIds.isEmpty
                                  ? null
                                  : () => _batchUnfavorite(
                                      context,
                                      ref,
                                      activeSelectedIds,
                                    ),
                              icon: const Icon(
                                Icons.star_border_rounded,
                                size: 17,
                              ),
                              label: const Text(
                                '取消收藏',
                                maxLines: 1,
                                softWrap: false,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 8),
                        Expanded(
                          child: FilledButton.icon(
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              backgroundColor: scheme.error,
                              foregroundColor: scheme.onError,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 10,
                              ),
                            ),
                            onPressed: activeSelectedIds.isEmpty
                                ? null
                                : () => _batchDelete(
                                    context,
                                    ref,
                                    activeSelectedIds,
                                  ),
                            icon: const Icon(
                              Icons.delete_outline_rounded,
                              size: 17,
                            ),
                            label: Text(
                              activeSelectedIds.isEmpty
                                  ? '删除'
                                  : '删除 (${activeSelectedIds.length})',
                              maxLines: 1,
                              softWrap: false,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
