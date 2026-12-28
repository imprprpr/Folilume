import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book_source.dart';
import '../../core/theme/app_theme.dart';
import 'discover_providers.dart';

/// Multi-select bottom sheet letting the user configure their preset sources
/// for Global Concurrent Search, grouped by Parent Source (父书源).
class GlobalSearchPresetSheet extends ConsumerStatefulWidget {
  const GlobalSearchPresetSheet({super.key});

  @override
  ConsumerState<GlobalSearchPresetSheet> createState() =>
      _GlobalSearchPresetSheetState();
}

class _GlobalSearchPresetSheetState
    extends ConsumerState<GlobalSearchPresetSheet> {
  final _filterCtrl = TextEditingController();

  @override
  void dispose() {
    _filterCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final enabledSources = ref
        .watch(bookSourcesProvider)
        .where((s) => s.enabled)
        .toList();
    final savedIds = ref.watch(globalSearchPresetProvider);
    final presetNotifier = ref.read(globalSearchPresetProvider.notifier);
    final resolution = resolveGlobalSearchTargetsDetailed(
      enabledSources,
      savedIds,
      presetConfigured: presetNotifier.configured,
      isLoading: presetNotifier.isLoading,
      loadFailed: presetNotifier.loadFailed,
    );
    final effectiveTargets = resolution.targets;
    final effectiveIds = effectiveTargets.map((s) => s.id).toSet();
    final scheme = Theme.of(context).colorScheme;
    final q = _filterCtrl.text.trim().toLowerCase();

    final filtered = q.isEmpty
        ? enabledSources
        : enabledSources
              .where(
                (s) =>
                    s.name.toLowerCase().contains(q) ||
                    s.effectiveParentGroup.toLowerCase().contains(q) ||
                    s.displayDomain.toLowerCase().contains(q),
              )
              .toList();

    final grouped = <String, List<BookSource>>{};
    for (final s in filtered) {
      grouped.putIfAbsent(s.effectiveParentGroup, () => []).add(s);
    }
    final groupNames = grouped.keys.toList();

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.74,
      minChildSize: 0.45,
      maxChildSize: 0.92,
      builder: (context, scrollController) => Padding(
        padding: const EdgeInsets.fromLTRB(18, 0, 18, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '全局并发搜索预设书源',
                        style: Theme.of(context).textTheme.titleLarge
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        switch (resolution.status) {
                          GlobalSearchPresetStatus.loading => '正在载入搜索预设…',
                          GlobalSearchPresetStatus.loadFailed =>
                            '预设读取失败 · 勾选书源或点击「恢复默认」以修复',
                          GlobalSearchPresetStatus.unconfiguredDefault =>
                            '当前默认并发前 ${effectiveTargets.length} 个启用书源 · 勾选后将自动保存预设',
                          GlobalSearchPresetStatus.explicitlyCleared =>
                            '已清空预设（全局搜索将发出 0 个请求）· 可重新勾选或「恢复默认」',
                          GlobalSearchPresetStatus.allInvalid =>
                            '原预设的 ${resolution.invalidIds.length} 个书源已全部失效（已阻止发请求）· 请重选或恢复默认',
                          GlobalSearchPresetStatus.configuredPartial =>
                            '有效 ${effectiveIds.length} 个 · 失效 ${resolution.invalidIds.length} 个（仅搜有效项）',
                          GlobalSearchPresetStatus.configuredValid =>
                            '已预设 ${effectiveIds.length} / ${enabledSources.length} 个书源参与全局并发搜索',
                        },
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color:
                              resolution.status ==
                                      GlobalSearchPresetStatus.allInvalid ||
                                  resolution.status ==
                                      GlobalSearchPresetStatus.loadFailed
                              ? scheme.error
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () => Navigator.pop(context),
                  child: const Text('完成'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _filterCtrl,
              onChanged: (_) => setState(() {}),
              decoration: FolilumeTheme.searchPillDecoration(
                context,
                hintText: '筛选书源或父书源名称…',
                prefixIcon: const Icon(Icons.search_rounded, size: 19),
                suffixIcon: _filterCtrl.text.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.close_rounded, size: 17),
                        onPressed: () {
                          _filterCtrl.clear();
                          setState(() {});
                        },
                      )
                    : null,
              ),
            ),
            const SizedBox(height: 10),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  ActionChip(
                    visualDensity: VisualDensity.compact,
                    label: const Text('推荐前 5 个'),
                    onPressed: () => presetNotifier.setSources(
                      enabledSources.take(5).map((s) => s.id),
                    ),
                  ),
                  const SizedBox(width: 8),
                  ActionChip(
                    visualDensity: VisualDensity.compact,
                    label: Text('全选启用 (${enabledSources.length})'),
                    onPressed: () => presetNotifier.setSources(
                      enabledSources.map((s) => s.id),
                    ),
                  ),
                  const SizedBox(width: 8),
                  ActionChip(
                    visualDensity: VisualDensity.compact,
                    label: const Text('清空预设'),
                    onPressed: presetNotifier.clearExplicitly,
                  ),
                  const SizedBox(width: 8),
                  ActionChip(
                    visualDensity: VisualDensity.compact,
                    label: const Text('恢复默认'),
                    onPressed: presetNotifier.resetToDefault,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Expanded(
              child: groupNames.isEmpty
                  ? Center(
                      child: Text(
                        '没有匹配的已启用书源',
                        style: Theme.of(context).textTheme.bodyMedium
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    )
                  : ListView.separated(
                      controller: scrollController,
                      itemCount: groupNames.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (context, gIdx) {
                        final groupName = groupNames[gIdx];
                        final children = grouped[groupName]!;
                        final selectedInGroup = children
                            .where((s) => effectiveIds.contains(s.id))
                            .length;
                        final allChecked = selectedInGroup == children.length;

                        return Card(
                          clipBehavior: Clip.antiAlias,
                          child: ExpansionTile(
                            initiallyExpanded:
                                groupNames.length <= 3 || gIdx == 0,
                            leading: Checkbox(
                              value: allChecked
                                  ? true
                                  : (selectedInGroup == 0 ? false : null),
                              tristate: true,
                              onChanged: (_) async {
                                // Ensure baseline IDs exist before toggling group
                                if (!presetNotifier.configured &&
                                    savedIds.isEmpty) {
                                  await presetNotifier.setSources(effectiveIds);
                                }
                                await presetNotifier.toggleGroup(
                                  groupName,
                                  enabledSources,
                                );
                              },
                            ),
                            title: Text(
                              groupName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            subtitle: Text(
                              '已选 $selectedInGroup / ${children.length}',
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                            children: [
                              for (final s in children)
                                CheckboxListTile(
                                  dense: true,
                                  value: effectiveIds.contains(s.id),
                                  title: Text(
                                    s.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    '${s.type.label} · ${s.displayDomain}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  onChanged: (_) async {
                                    if (!presetNotifier.configured &&
                                        savedIds.isEmpty) {
                                      final next = Set<String>.from(
                                        effectiveIds,
                                      );
                                      if (!next.add(s.id)) next.remove(s.id);
                                      await presetNotifier.setSources(next);
                                    } else {
                                      await presetNotifier.toggleSource(s.id);
                                    }
                                  },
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
