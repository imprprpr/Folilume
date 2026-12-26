import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/widgets/input_dialog.dart';
import '../../core/models/book_source.dart';
import '../library/library_providers.dart';

IconData iconForSourceType(BookSourceType type) {
  return switch (type) {
    BookSourceType.opds => Icons.rss_feed_rounded,
    BookSourceType.customJson => Icons.code_rounded,
    BookSourceType.legadoJs => Icons.auto_awesome_mosaic_outlined,
    BookSourceType.gutendex => Icons.public_rounded,
  };
}

Future<List<String>?> showPickCollectionDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  final library = ref.read(libraryProvider);
  final selected = <String>{
    if (library.collections.isNotEmpty) library.collections.first,
  };

  final result = await showInputDialog<List<String>>(
    context: context,
    builder: (ctx, dialogRef, fields) {
      final newColCtrl = fields.controller('newColCtrl');
      return StatefulBuilder(
        builder: (ctx, setModalState) {
          final currentCols = dialogRef.read(libraryProvider).collections;
          return AlertDialog(
            title: const Text('选择要加入的收藏夹'),
            content: SizedBox(
              width: 380,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final col in currentCols)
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
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: newColCtrl,
                          decoration: const InputDecoration(
                            hintText: '新建收藏夹名称…',
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonal(
                        onPressed: () async {
                          final name = newColCtrl.text.trim();
                          if (name.isEmpty) return;
                          await dialogRef
                              .read(libraryProvider.notifier)
                              .createCollection(name);
                          if (!ctx.mounted ||
                              ModalRoute.of(ctx)?.isCurrent != true) {
                            return;
                          }
                          newColCtrl.clear();
                          setModalState(() => selected.add(name));
                        },
                        child: const Text('新建'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, selected.toList()),
                child: const Text('确认收藏'),
              ),
            ],
          );
        },
      );
    },
  );

  return result;
}
