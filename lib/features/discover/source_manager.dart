import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/widgets/input_dialog.dart';
import '../../core/models/book_source.dart';
import '../../core/sources/source_identity.dart';
import '../../core/storage/storage_manager_service.dart';
import 'book_source_detail_screen.dart';
import 'discover_providers.dart';

import 'source_transfer.dart';
import 'source_editor.dart';

enum SingleSourceDeleteOutcome { cancelled, disabled, rebound, deleted }

String formatSourceImpactNotice(SourceImpactReport impact) {
  final parts = <String>[];
  if (impact.affectedBooks.isNotEmpty) {
    parts.add('关联书架作品 ${impact.affectedBooks.length} 本');
  }
  if (impact.inGlobalSearchPreset) {
    parts.add('已被全局搜索预设引用');
  }
  if (impact.affectedFollowCount > 0) {
    parts.add('关联追更 ${impact.affectedFollowCount} 本');
  }
  if (impact.offlineChapterCount > 0) {
    parts.add(
      '离线章节 ${impact.offlineChapterCount} 章（${StorageUsageBreakdown.formatBytes(impact.offlineBytes)}）',
    );
  }
  if (parts.isEmpty) {
    return '\n\n影响范围：当前无关联书架作品、追更或离线章节。\n删除书源不会删除书架书目、书签、进度或离线成品。';
  }
  return '\n\n影响范围：${parts.join(' · ')}。\n删除书源不会删除书架书目、书签、进度或离线成品。';
}

/// Shared UI entry point for rebinding books/follows/presets/offline metadata
/// from [fromSource] to another target source (M01). Cancelling performs 0 writes.
Future<SourceRebindReport?> showSourceRebindDialog(
  BuildContext context,
  WidgetRef ref,
  BookSource fromSource,
) async {
  final allSources = ref.read(bookSourcesProvider);
  final candidates = allSources
      .where((s) => s.id != fromSource.id)
      .toList(growable: false);
  if (candidates.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('暂无其他目标书源可供重绑，请先导入或新增目标书源')),
    );
    return null;
  }
  final impact = await ref
      .read(bookSourcesProvider.notifier)
      .computeDeleteImpact({fromSource.id});
  if (!context.mounted) return null;

  var selectedTargetId = candidates.first.id;
  var rewriteDomain = true;
  var removeOld = false;

  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setModalState) => AlertDialog(
        title: Text('迁移 / 重绑书源「${fromSource.name}」'),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '将关联的书架作品、全局搜索预设、追更与公开离线引用迁移到新书源（原阅读进度、书签和受限账号离线文件均安全保留）。${formatSourceImpactNotice(impact)}',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: selectedTargetId,
                  decoration: const InputDecoration(
                    labelText: '目标书源',
                    isDense: true,
                  ),
                  items: [
                    for (final c in candidates)
                      DropdownMenuItem(
                        value: c.id,
                        child: Text(
                          '${c.name} (${c.displayDomain})',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (v) {
                    if (v != null) setModalState(() => selectedTargetId = v);
                  },
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text('同时重写关联书目域名'),
                  subtitle: const Text('原 URL 会记入别名表，便于旧书签与去重命中原书'),
                  value: rewriteDomain,
                  onChanged: (v) => setModalState(() => rewriteDomain = v),
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text('迁移后删除旧书源'),
                  value: removeOld,
                  onChanged: (v) => setModalState(() => removeOld = v),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认重绑'),
          ),
        ],
      ),
    ),
  );

  if (confirmed != true || !context.mounted) return null;
  final target = candidates.firstWhere((s) => s.id == selectedTargetId);
  final report = await ref
      .read(bookSourcesProvider.notifier)
      .rebindSource(
        fromSourceId: fromSource.id,
        toSource: target,
        rewriteBookUrlDomain: rewriteDomain,
        removeOldSource: removeOld,
      );
  if (!context.mounted) return report;
  if (report != null) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '已将「${fromSource.name}」重绑至「${target.name}」：迁移书目 ${report.migratedBookCount} 本${report.presetUpdated ? ' · 全局搜索预设已同步' : ''}',
        ),
      ),
    );
  }
  return report;
}

/// Unified single-source delete dialog showing full [SourceImpactReport] and
/// offering Cancel / Disable / Rebind / Delete (preserving all user records, M01).
Future<SingleSourceDeleteOutcome> showSingleSourceDeleteDialog(
  BuildContext context,
  WidgetRef ref,
  BookSource source,
) async {
  final impact = await ref
      .read(bookSourcesProvider.notifier)
      .computeDeleteImpact({source.id});
  if (!context.mounted) return SingleSourceDeleteOutcome.cancelled;
  final hasOtherSources = ref
      .read(bookSourcesProvider)
      .any((s) => s.id != source.id);

  final choice = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('删除或处理书源'),
      content: Text(
        '确定处理书源「${source.name}」吗？${formatSourceImpactNotice(impact)}',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, 'cancel'),
          child: const Text('取消'),
        ),
        if (source.enabled)
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'disable'),
            child: const Text('仅停用'),
          ),
        if (hasOtherSources)
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'rebind'),
            child: const Text('迁移/重绑'),
          ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(ctx).colorScheme.error,
            foregroundColor: Theme.of(ctx).colorScheme.onError,
          ),
          onPressed: () => Navigator.pop(ctx, 'delete'),
          child: const Text('删除（保留记录）'),
        ),
      ],
    ),
  );

  if (!context.mounted || choice == null || choice == 'cancel') {
    return SingleSourceDeleteOutcome.cancelled;
  }
  if (choice == 'disable') {
    await ref.read(bookSourcesProvider.notifier).toggleEnabled(source.id, false);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已停用书源「${source.name}」并停止关联请求')),
      );
    }
    return SingleSourceDeleteOutcome.disabled;
  }
  if (choice == 'rebind') {
    final rep = await showSourceRebindDialog(context, ref, source);
    return rep != null
        ? SingleSourceDeleteOutcome.rebound
        : SingleSourceDeleteOutcome.cancelled;
  }
  await ref.read(bookSourcesProvider.notifier).removeSource(source.id);
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已删除书源「${source.name}」（书架、进度、书签与离线成品均已保留）')),
    );
  }
  return SingleSourceDeleteOutcome.deleted;
}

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

  String _buildImpactNotice(SourceImpactReport impact) =>
      formatSourceImpactNotice(impact);

  Future<void> _confirmDeleteParentGroup(
    String groupName,
    int childCount,
  ) async {
    final sources = ref.read(bookSourcesProvider);
    final childIds = sources
        .where((s) => s.effectiveParentGroup == groupName)
        .map((s) => s.id)
        .toSet();
    final impact = await ref
        .read(bookSourcesProvider.notifier)
        .computeDeleteImpact(childIds);
    if (!mounted) return;
    final impactText = _buildImpactNotice(impact);
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除父书源'),
        content: Text(
          (childCount > 0
                  ? '确定处理父书源「$groupName」及其下属 $childCount 条子书源吗？'
                  : '确定删除空父书源「$groupName」吗？') +
              impactText,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: const Text('取消'),
          ),
          if (childIds.isNotEmpty)
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'disable'),
              child: const Text('仅停用全部'),
            ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, 'delete'),
            child: const Text('删除（保留记录）'),
          ),
        ],
      ),
    );
    if (!mounted || choice == null || choice == 'cancel') return;
    if (choice == 'disable') {
      final notifier = ref.read(bookSourcesProvider.notifier);
      for (final id in childIds) {
        await notifier.toggleEnabled(id, false);
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已停用父书源「$groupName」下 ${childIds.length} 条书源')),
      );
      return;
    }
    final removed = await ref
        .read(bookSourcesProvider.notifier)
        .removeParentGroup(groupName);
    if (!mounted || removed < 0) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已删除父书源「$groupName」（共移出 $removed 条子书源，书架记录已保留）')),
    );
  }

  Future<void> _confirmBatchDelete() async {
    if (_selectedIds.isEmpty) return;
    final count = _selectedIds.length;
    final targetIds = Set<String>.from(_selectedIds);
    final impact = await ref
        .read(bookSourcesProvider.notifier)
        .computeDeleteImpact(targetIds);
    if (!mounted) return;
    final impactText = _buildImpactNotice(impact);
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('批量删除书源'),
        content: Text('确定处理已勾选的 $count 条书源吗？$impactText'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'disable'),
            child: const Text('仅停用'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, 'delete'),
            child: Text('删除 ($count)'),
          ),
        ],
      ),
    );
    if (!mounted || choice == null || choice == 'cancel') return;
    if (choice == 'disable') {
      final notifier = ref.read(bookSourcesProvider.notifier);
      for (final id in targetIds) {
        await notifier.toggleEnabled(id, false);
      }
      if (!mounted) return;
      setState(() {
        _selectedIds.clear();
        _batchMode = false;
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已停用 $count 条书源')));
      return;
    }
    final removed = await ref
        .read(bookSourcesProvider.notifier)
        .removeSources(targetIds);
    if (!mounted || removed < 0) return;
    setState(() {
      _selectedIds.clear();
      _batchMode = false;
    });
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已批量删除 $removed 条书源（书架记录已保留）')));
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
                                              PopupMenuButton<String>(
                                                tooltip: '书源操作',
                                                icon: const Icon(
                                                  Icons.more_vert_rounded,
                                                  size: 18,
                                                ),
                                                onSelected: (act) {
                                                  if (act == 'rebind') {
                                                    showSourceRebindDialog(
                                                      context,
                                                      ref,
                                                      s,
                                                    );
                                                  } else if (act == 'delete') {
                                                    showSingleSourceDeleteDialog(
                                                      context,
                                                      ref,
                                                      s,
                                                    );
                                                  }
                                                },
                                                itemBuilder: (_) => const [
                                                  PopupMenuItem(
                                                    value: 'rebind',
                                                    child: Text('迁移 / 重绑书源'),
                                                  ),
                                                  PopupMenuItem(
                                                    value: 'delete',
                                                    child: Text('删除此书源…'),
                                                  ),
                                                ],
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
