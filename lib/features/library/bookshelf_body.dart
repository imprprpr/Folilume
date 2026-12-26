import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/widgets/input_dialog.dart';
import '../../core/models/book.dart';
import '../../core/motion/lumina_motion.dart';
import '../../core/theme/app_theme.dart';
import '../../core/theme/paper_theme.dart';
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
    required this.onOpenDiscover,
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
  final VoidCallback onOpenDiscover;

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

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    // Filter per-tab independently so Bookshelf <-> Comic tab crossfades never
    // flash the wrong dataset on the outgoing tab.
    final library = ref.watch(libraryProvider);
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
              child: ContinueReadingCard(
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
            child: EmptyShelfState(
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
                return BookGridCard(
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
