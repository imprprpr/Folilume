import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';
import 'library_providers.dart';
import 'widgets/book_cover_art.dart';

class BookmarksTab extends ConsumerWidget {
  const BookmarksTab({super.key, required this.onOpenBook});

  final void Function(BookItem, BookmarkEntry) onOpenBook;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final books = ref.watch(libraryProvider.select((s) => s.books));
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
