import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/widgets/input_dialog.dart';
import '../../core/models/book_source.dart';
import 'book_source_detail_screen.dart';
import 'discover_providers.dart';

import 'source_transfer.dart';
import 'source_editor.dart';

/// Parent-Source grouped manager with clean single-row controls, custom naming,
/// batch multi-select deletion, direct Parent Source deletion, and batch import/export.
class BookSourceManagerSheet extends ConsumerStatefulWidget {
  const BookSourceManagerSheet({super.key});

  @override
  ConsumerState<BookSourceManagerSheet> createState() =>
      _BookSourceManagerSheetState();
}

class _BookSourceManagerSheetState
    extends ConsumerState<BookSourceManagerSheet> {
  bool _batchMode = false;
  final Set<String> _selectedIds = <String>{};

  List<String> _collectAllParentGroups(
    List<String> savedGroups,
    List<BookSource> sources,
  ) {
    final ordered = <String>[];
    for (final g in savedGroups) {
      if (g.trim().isNotEmpty && !ordered.contains(g.trim())) {
        ordered.add(g.trim());
      }
    }
    for (final s in sources) {
      final g = s.effectiveParentGroup;
      if (!ordered.contains(g)) ordered.add(g);
    }
    return ordered;
  }

  Future<void> _promptCreateParentGroup() async {
    final name = await showInputDialog<String>(
      context: context,
      builder: (ctx, dialogRef, fields) {
        final ctrl = fields.controller('ctrl');
        return AlertDialog(
          title: const Text('新建父书源'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(
              hintText: '输入自定义父书源名称（如：漫画库 / 轻小说）',
            ),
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

    if (mounted && name != null && name.isNotEmpty) {
      await ref.read(parentGroupsProvider.notifier).ensureGroup(name);
    }
  }

  Future<void> _promptRenameParentGroup(String oldName) async {
    final nextName = await showInputDialog<String>(
      context: context,
      builder: (ctx, dialogRef, fields) {
        final ctrl = fields.controller('ctrl', text: oldName);
        return AlertDialog(
          title: const Text('重命名父书源'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(labelText: '新的父书源名称'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );

    if (mounted &&
        nextName != null &&
        nextName.isNotEmpty &&
        nextName != oldName) {
      await ref
          .read(bookSourcesProvider.notifier)
          .renameParentGroup(oldName, nextName);
    }
  }

  Future<void> _confirmDeleteParentGroup(
    String groupName,
    int childCount,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除父书源'),
        content: Text(
          childCount > 0
              ? '确定直接删除父书源「$groupName」以及其下属的 $childCount 条子书源吗？此操作不可撤销。'
              : '确定删除空父书源「$groupName」吗？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('彻底删除'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final removed = await ref
        .read(bookSourcesProvider.notifier)
        .removeParentGroup(groupName);
    if (!mounted || removed < 0) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已删除父书源「$groupName」（共移出 $removed 条子书源）')),
    );
  }

  Future<void> _confirmBatchDelete() async {
    if (_selectedIds.isEmpty) return;
    final count = _selectedIds.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('批量删除书源'),
        content: Text('确定删除已勾选的 $count 条书源吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('删除 ($count)'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final removed = await ref
        .read(bookSourcesProvider.notifier)
        .removeSources(Set<String>.from(_selectedIds));
    if (!mounted || removed < 0) return;
    setState(() {
      _selectedIds.clear();
      _batchMode = false;
    });
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已批量删除 $removed 条书源')));
  }

  @override
  Widget build(BuildContext context) {
    final sources = ref.watch(bookSourcesProvider);
    final savedGroups = ref.watch(parentGroupsProvider);
    final notifier = ref.read(bookSourcesProvider.notifier);
    final scheme = Theme.of(context).colorScheme;
    final allGroups = _collectAllParentGroups(savedGroups, sources);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.78,
      minChildSize: 0.48,
      maxChildSize: 0.94,
      builder: (context, scrollController) => Padding(
        padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Single clean header row
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _batchMode ? '批量管理（已选 ${_selectedIds.length}）' : '书源管理',
                        style: Theme.of(context).textTheme.titleLarge
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        '${allGroups.length} 个父书源 · ${sources.length} 条子书源',
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                if (!_batchMode) ...[
                  FilledButton.icon(
                    onPressed: () => showImportMenu(ref, context, allGroups),
                    icon: const Icon(Icons.file_upload_outlined, size: 17),
                    label: const Text('导入'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                  const SizedBox(width: 6),
                  FilledButton.tonalIcon(
                    onPressed: () =>
                        showAddSourceDialog(ref, context, allGroups),
                    icon: const Icon(Icons.add_rounded, size: 17),
                    label: const Text('新增'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: '更多管理操作',
                    onSelected: (action) {
                      switch (action) {
                        case 'new_parent':
                          _promptCreateParentGroup();
                        case 'batch_delete':
                          setState(() {
                            _batchMode = true;
                            _selectedIds.clear();
                          });
                        case 'export':
                          exportSourcesToClipboard(context, sources);
                      }
                    },
                    itemBuilder: (_) => [
                      const PopupMenuItem(
                        value: 'new_parent',
                        child: ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.create_new_folder_outlined),
                          title: Text('新建父书源'),
                        ),
                      ),
                      if (sources.isNotEmpty)
                        const PopupMenuItem(
                          value: 'batch_delete',
                          child: ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(Icons.checklist_rounded),
                            title: Text('批量删除书源'),
                          ),
                        ),
                      if (sources.isNotEmpty)
                        const PopupMenuItem(
                          value: 'export',
                          child: ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(Icons.ios_share_rounded),
                            title: Text('分享书源（不含登录信息）'),
                          ),
                        ),
                    ],
                  ),
                ] else ...[
                  TextButton(
                    onPressed: () {
                      setState(() {
                        if (_selectedIds.length == sources.length) {
                          _selectedIds.clear();
                        } else {
                          _selectedIds
                            ..clear()
                            ..addAll(sources.map((s) => s.id));
                        }
                      });
                    },
                    child: Text(
                      _selectedIds.length == sources.length ? '取消全选' : '全选',
                    ),
                  ),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      backgroundColor: scheme.error,
                      foregroundColor: scheme.onError,
                    ),
                    onPressed: _selectedIds.isEmpty
                        ? null
                        : _confirmBatchDelete,
                    icon: const Icon(Icons.delete_outline_rounded, size: 17),
                    label: Text('删除 (${_selectedIds.length})'),
                  ),
                  IconButton(
                    tooltip: '退出批量模式',
                    onPressed: () => setState(() {
                      _batchMode = false;
                      _selectedIds.clear();
                    }),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ],
            ),

            const SizedBox(height: 12),

            // Grouped Parent Sources List
            Expanded(
              child: allGroups.isEmpty
                  ? Center(
                      child: Text(
                        '还没有任何父书源或书源。\n点击右上角「导入」或「新增」开始配置。',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                          height: 1.6,
                        ),
                      ),
                    )
                  : ListView.separated(
                      controller: scrollController,
                      itemCount: allGroups.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (context, gIdx) {
                        final groupName = allGroups[gIdx];
                        final children = sources
                            .where((s) => s.effectiveParentGroup == groupName)
                            .toList();
                        final selectedInGroup = children
                            .where((s) => _selectedIds.contains(s.id))
                            .length;
                        final allInGroupSelected =
                            children.isNotEmpty &&
                            selectedInGroup == children.length;

                        return Card(
                          clipBehavior: Clip.antiAlias,
                          child: ExpansionTile(
                            // Keep lists tidy when user has many groups
                            initiallyExpanded:
                                allGroups.length <= 3 || gIdx == 0,
                            leading: _batchMode
                                ? Checkbox(
                                    tristate: true,
                                    value: children.isEmpty
                                        ? false
                                        : (allInGroupSelected
                                              ? true
                                              : (selectedInGroup > 0
                                                    ? null
                                                    : false)),
                                    onChanged: children.isEmpty
                                        ? null
                                        : (v) {
                                            setState(() {
                                              if (allInGroupSelected) {
                                                for (final c in children) {
                                                  _selectedIds.remove(c.id);
                                                }
                                              } else {
                                                for (final c in children) {
                                                  _selectedIds.add(c.id);
                                                }
                                              }
                                            });
                                          },
                                  )
                                : Icon(
                                    Icons.folder_rounded,
                                    color: scheme.primary,
                                  ),
                            title: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    groupName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: scheme.surfaceContainerHigh,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    '${children.length}',
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelSmall,
                                  ),
                                ),
                              ],
                            ),
                            trailing: _batchMode
                                ? const Icon(Icons.expand_more_rounded)
                                : Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      IconButton(
                                        visualDensity: VisualDensity.compact,
                                        tooltip: '重命名父书源',
                                        onPressed: () =>
                                            _promptRenameParentGroup(groupName),
                                        icon: const Icon(
                                          Icons.edit_outlined,
                                          size: 18,
                                        ),
                                      ),
                                      IconButton(
                                        visualDensity: VisualDensity.compact,
                                        tooltip: '直接删除父书源（含全部子书源）',
                                        onPressed: () =>
                                            _confirmDeleteParentGroup(
                                              groupName,
                                              children.length,
                                            ),
                                        icon: Icon(
                                          Icons.delete_outline_rounded,
                                          size: 19,
                                          color: scheme.error,
                                        ),
                                      ),
                                    ],
                                  ),
                            children: [
                              if (children.isEmpty)
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    16,
                                    0,
                                    16,
                                    12,
                                  ),
                                  child: Align(
                                    alignment: Alignment.centerLeft,
                                    child: Text(
                                      '该父书源下暂无子书源，新增或导入时可归入此分组。',
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall
                                          ?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                          ),
                                    ),
                                  ),
                                )
                              else
                                for (final s in children)
                                  _batchMode
                                      ? CheckboxListTile(
                                          dense: true,
                                          value: _selectedIds.contains(s.id),
                                          onChanged: (v) {
                                            setState(() {
                                              if (v == true) {
                                                _selectedIds.add(s.id);
                                              } else {
                                                _selectedIds.remove(s.id);
                                              }
                                            });
                                          },
                                          title: Text(
                                            s.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          subtitle: Text(
                                            s.displayDomain,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        )
                                      : ListTile(
                                          dense: true,
                                          title: Text(
                                            s.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                          subtitle: Text(
                                            '${s.type.label} · ${s.displayDomain}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          onTap: () {
                                            Navigator.of(context).push(
                                              MaterialPageRoute<void>(
                                                builder: (_) =>
                                                    BookSourceDetailScreen(
                                                      sourceId: s.id,
                                                    ),
                                              ),
                                            );
                                          },
                                          trailing: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Switch(
                                                value: s.enabled,
                                                onChanged: (v) => notifier
                                                    .toggleEnabled(s.id, v),
                                              ),
                                              const Icon(
                                                Icons.chevron_right_rounded,
                                                size: 18,
                                              ),
                                            ],
                                          ),
                                        ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
