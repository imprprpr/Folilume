import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';
import '../../core/motion/folilume_motion.dart';
import '../../core/theme/app_theme.dart';
import 'widgets/book_cover_art.dart';

class ContinueReadingCard extends StatelessWidget {
  const ContinueReadingCard({
    super.key,
    required this.book,
    required this.paperName,
    required this.pageTurnLabel,
    required this.gradientColors,
    required this.isDesktop,
    required this.onContinue,
    this.onLongPress,
  });

  final BookItem book;
  final String paperName;
  final String pageTurnLabel;
  final List<Color> gradientColors;
  final bool isDesktop;
  final VoidCallback onContinue;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pct = (book.progress * 100).round();

    return FolilumeSpringPressable(
      onTap: onContinue,
      onLongPress: onLongPress,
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

class BookGridCard extends StatelessWidget {
  const BookGridCard({
    super.key,
    required this.book,
    required this.allCollections,
    required this.onTap,
    required this.onToggleFavorite,
    required this.onUpdateCollections,
    required this.onDelete,
    this.selectionMode = false,
    this.selected = false,
    this.onEnterSelection,
    this.isFollowed = false,
    this.onToggleFollow,
  });

  final BookItem book;
  final List<String> allCollections;
  final VoidCallback onTap;
  final VoidCallback onToggleFavorite;
  final ValueChanged<List<String>> onUpdateCollections;
  final VoidCallback onDelete;
  final bool selectionMode;
  final bool selected;
  final VoidCallback? onEnterSelection;
  final bool isFollowed;
  final VoidCallback? onToggleFollow;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pct = (book.progress * 100).round();

    return FolilumeSpringPressable(
      borderRadius: BorderRadius.circular(18),
      pressedScale: 0.955,
      hoverScale: 1.022,
      enableHaptics: true,
      onTap: onTap,
      onLongPress: selectionMode
          ? onTap
          : (onEnterSelection ?? () => _showActions(context)),
      child: AnimatedScale(
        scale: selectionMode && selected ? 0.96 : 1.0,
        duration: FolilumeMotion.microDuration,
        curve: FolilumeMotion.emphasizedDecelerate,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: AnimatedContainer(
                duration: FolilumeMotion.microDuration,
                curve: FolilumeMotion.emphasizedDecelerate,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(16),
                  border: selectionMode && selected
                      ? Border.all(color: scheme.primary, width: 2.5)
                      : null,
                  boxShadow: [
                    BoxShadow(
                      color: selectionMode && selected
                          ? scheme.primary.withValues(alpha: 0.24)
                          : Colors.black.withValues(alpha: 0.08),
                      blurRadius: selectionMode && selected ? 14 : 12,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    BookCoverArt(book: book, borderRadius: 14),
                    if (selectionMode && selected)
                      DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(14),
                          color: scheme.primary.withValues(alpha: 0.16),
                        ),
                      ),
                    if (selectionMode)
                      Positioned(
                        top: 8,
                        left: 8,
                        child: AnimatedContainer(
                          duration: FolilumeMotion.microDuration,
                          width: 24,
                          height: 24,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: selected
                                ? scheme.primary
                                : Colors.black.withValues(alpha: 0.45),
                            border: Border.all(
                              color: selected
                                  ? scheme.primary
                                  : Colors.white.withValues(alpha: 0.90),
                              width: 1.8,
                            ),
                          ),
                          child: selected
                              ? Icon(
                                  Icons.check_rounded,
                                  size: 15,
                                  color: scheme.onPrimary,
                                )
                              : null,
                        ),
                      ),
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
                            bottom: Radius.circular(14),
                          ),
                          child: LinearProgressIndicator(
                            value: book.progress,
                            minHeight: 3.5,
                            backgroundColor: Colors.black.withValues(
                              alpha: 0.28,
                            ),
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
                if (!selectionMode)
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
              if (book.isOnlineManga && onToggleFollow != null)
                ListTile(
                  leading: Icon(
                    isFollowed
                        ? Icons.bookmark_remove_rounded
                        : Icons.notifications_active_outlined,
                  ),
                  title: Text(isFollowed ? '取消关注追更' : '关注追更'),
                  subtitle: Text(
                    isFollowed ? '取消关注不会删除书目、书签或离线章节' : '追踪目录新增章节与未读状态',
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    onToggleFollow!();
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
                  if (context.mounted && result != null) {
                    onUpdateCollections(result);
                  }
                },
              ),
              if (onEnterSelection != null)
                ListTile(
                  leading: const Icon(Icons.checklist_rounded),
                  title: const Text('批量选择管理'),
                  subtitle: const Text('长按任意书籍或漫画也可直接进入多选'),
                  onTap: () {
                    Navigator.pop(ctx);
                    onEnterSelection!();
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

class EmptyShelfState extends StatelessWidget {
  const EmptyShelfState({
    super.key,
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
            if (!isComicTab && !hasAnyBooks)
              Image.asset(
                scheme.brightness == Brightness.dark
                    ? 'assets/brand/folilume-dark.png'
                    : 'assets/brand/folilume-light.png',
                width: 60,
                height: 60,
                excludeFromSemantics: true,
              )
            else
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
                  : (hasAnyBooks ? '当前筛选下暂无书籍' : '欢迎来到 Folilume'),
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
