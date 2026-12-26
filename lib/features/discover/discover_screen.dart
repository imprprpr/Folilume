import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book_source.dart';
import '../../core/motion/lumina_motion.dart';
import '../../core/sources/source_import_export.dart';
import '../../core/theme/app_theme.dart';
import '../library/library_providers.dart';
import 'book_source_detail_screen.dart';
import 'discover_providers.dart';

/// Book discovery & user-configurable book source browser (zero built-in sources;
/// supports Parent Source Groups, batch delete, OPDS, Custom JSON, and JS/Jsoup sources).
class DiscoverScreen extends ConsumerStatefulWidget {
  const DiscoverScreen({super.key});

  @override
  ConsumerState<DiscoverScreen> createState() => _DiscoverScreenState();
}

class _DiscoverScreenState extends ConsumerState<DiscoverScreen> {
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _triggerSearch() {
    final query = _searchController.text.trim();
    if (query.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请输入书名或关键词；浏览单个书源请切换到「单源浏览」点击进入首页')),
      );
      return;
    }
    _searchFocus.unfocus();
    ref.read(discoverProvider.notifier).search(query: query);
  }

  void _openGlobalPresetPicker() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => const _GlobalSearchPresetSheet(),
    );
  }

  Future<void> _downloadBook(
    RemoteBookEntry entry, {
    bool askCollection = false,
  }) async {
    List<String> targetCollections = const [];
    bool favorite = false;

    if (askCollection) {
      final picked = await _showPickCollectionDialog(context, ref);
      if (picked == null) return;
      targetCollections = picked;
      favorite = true;
    }

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          entry.isOnlineManga
              ? '正在添加在线漫画《${entry.title}》…'
              : '正在下载《${entry.title}》…',
        ),
      ),
    );

    try {
      final ok = await ref
          .read(discoverProvider.notifier)
          .downloadAndImport(
            entry,
            favorite: favorite,
            collections: targetCollections,
          );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ok
                ? (entry.isOnlineManga
                      ? (targetCollections.isNotEmpty
                            ? '已加入收藏夹并保存在书架：${targetCollections.join("、")}'
                            : '《${entry.title}》已加入书架，可直接在线阅读')
                      : (targetCollections.isNotEmpty
                            ? '已下载并收入收藏夹：${targetCollections.join("、")}'
                            : '《${entry.title}》已下载并加入书架'))
                : '下载完成但格式暂不支持导入',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('操作失败：$e')));
    }
  }

  void _openSourceHome(BookSource source) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => SourceHomeScreen(source: source)),
    );
  }

  void _openSourceManager() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => const _BookSourceManagerSheet(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sources = ref.watch(bookSourcesProvider);
    final enabledSources = sources.where((s) => s.enabled).toList();
    final discover = ref.watch(discoverProvider);
    final savedPresetIds = ref.watch(globalSearchPresetProvider);
    final presetTargets = resolveGlobalSearchTargets(
      enabledSources,
      savedPresetIds,
    );
    final (accentSeedId, customAccentColorValue) = ref.watch(
      settingsProvider.select(
        (s) => (s.accentSeedId, s.customAccentColorValue),
      ),
    );
    final accent = AppAccentSeed.fromId(accentSeedId);
    final gradientColors = LuminaTheme.gradientColorsFor(
      accent,
      customAccentColorValue != null ? Color(customAccentColorValue) : null,
    );
    final scheme = Theme.of(context).colorScheme;
    final isDesktop = MediaQuery.sizeOf(context).width >= 760;
    final hPad = isDesktop ? 24.0 : 16.0;

    BookSource? activeSource;
    for (final s in enabledSources) {
      if (s.id == discover.selectedSourceId) {
        activeSource = s;
        break;
      }
    }
    activeSource ??= enabledSources.isNotEmpty ? enabledSources.first : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Clean, airy top header
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, 16, hPad, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '发现',
                      style: Theme.of(context).textTheme.headlineSmall
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: _openSourceManager,
                    icon: const Icon(Icons.dns_outlined, size: 17),
                    label: Text(
                      '书源管理 (${sources.length})',
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),

              // Unified pill search bar
              ListenableBuilder(
                listenable: _searchFocus,
                builder: (context, child) {
                  return AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(999),
                      boxShadow: _searchFocus.hasFocus
                          ? [
                              BoxShadow(
                                color: gradientColors[1].withValues(
                                  alpha: 0.22,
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
                  controller: _searchController,
                  focusNode: _searchFocus,
                  enabled: enabledSources.isNotEmpty,
                  textInputAction: TextInputAction.search,
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _triggerSearch(),
                  decoration: LuminaTheme.searchPillDecoration(
                    context,
                    hintText: enabledSources.isEmpty
                        ? '请先在书源管理中添加或导入书源…'
                        : discover.globalSearchMode
                        ? '在 ${presetTargets.length} 个预设书源中并发搜索书名…'
                        : '在「${activeSource?.name ?? ''}」中搜索书名…',
                    prefixIcon: Icon(
                      discover.globalSearchMode
                          ? Icons.hub_outlined
                          : Icons.travel_explore_rounded,
                      color: scheme.primary,
                      size: 20,
                    ),
                    suffixIcon: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_searchController.text.isNotEmpty)
                          IconButton(
                            icon: const Icon(Icons.close_rounded, size: 18),
                            onPressed: () {
                              _searchController.clear();
                              setState(() {});
                            },
                          ),
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: IconButton.filledTonal(
                            visualDensity: VisualDensity.compact,
                            tooltip: '搜索',
                            onPressed: enabledSources.isEmpty
                                ? null
                                : _triggerSearch,
                            icon: const Icon(Icons.search_rounded, size: 18),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

              if (enabledSources.isNotEmpty) ...[
                const SizedBox(height: 12),
                // Mode switch: Global Concurrent Search vs Single Source Browse
                LuminaSegmentedControl<bool>(
                  height: 38,
                  options: const [
                    LuminaSegmentOption(
                      value: true,
                      icon: Icons.bolt_rounded,
                      label: '全局并发搜书',
                    ),
                    LuminaSegmentOption(
                      value: false,
                      icon: Icons.storefront_outlined,
                      label: '单源浏览',
                    ),
                  ],
                  selected: discover.globalSearchMode,
                  onChanged: (v) => ref
                      .read(discoverProvider.notifier)
                      .setGlobalSearchMode(v),
                ),
                const SizedBox(height: 10),

                if (discover.globalSearchMode)
                  // Preset global search sources strip
                  SizedBox(
                    height: 36,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      physics: const BouncingScrollPhysics(),
                      children: [
                        ActionChip(
                          visualDensity: VisualDensity.compact,
                          backgroundColor: scheme.primaryContainer,
                          side: BorderSide.none,
                          avatar: Icon(
                            Icons.tune_rounded,
                            size: 15,
                            color: scheme.onPrimaryContainer,
                          ),
                          label: Text(
                            '预设书源 (${presetTargets.length})',
                            maxLines: 1,
                            softWrap: false,
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              color: scheme.onPrimaryContainer,
                            ),
                          ),
                          onPressed: _openGlobalPresetPicker,
                        ),
                        const SizedBox(width: 8),
                        for (final s in presetTargets) ...[
                          ActionChip(
                            visualDensity: VisualDensity.compact,
                            avatar: Icon(_iconForSourceType(s.type), size: 14),
                            label: Text(s.name, maxLines: 1, softWrap: false),
                            tooltip: '点击直接进入「${s.name}」首页',
                            onPressed: () => _openSourceHome(s),
                          ),
                          const SizedBox(width: 6),
                        ],
                      ],
                    ),
                  )
                else ...[
                  // Single-source selector strip
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    physics: const BouncingScrollPhysics(),
                    child: Row(
                      children: [
                        for (final s in enabledSources) ...[
                          ChoiceChip(
                            visualDensity: VisualDensity.compact,
                            avatar: Icon(_iconForSourceType(s.type), size: 15),
                            label: Text(s.name, maxLines: 1, softWrap: false),
                            selected: activeSource?.id == s.id,
                            onSelected: (_) {
                              _searchController.clear();
                              _searchFocus.unfocus();
                              ref
                                  .read(discoverProvider.notifier)
                                  .selectSource(s.id);
                            },
                          ),
                          const SizedBox(width: 8),
                        ],
                      ],
                    ),
                  ),
                  if (activeSource != null) ...[
                    const SizedBox(height: 10),
                    LuminaSpringPressable(
                      pressedScale: 0.982,
                      hoverScale: 1.008,
                      borderRadius: BorderRadius.circular(20),
                      enableHaptics: true,
                      onTap: () => _openSourceHome(activeSource!),
                      child: Card(
                        clipBehavior: Clip.antiAlias,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 11,
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(
                                  color: scheme.primaryContainer,
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Icon(
                                  _iconForSourceType(activeSource.type),
                                  size: 20,
                                  color: scheme.onPrimaryContainer,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      activeSource.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleSmall
                                          ?.copyWith(
                                            fontWeight: FontWeight.w700,
                                          ),
                                    ),
                                    Text(
                                      '${activeSource.effectiveParentGroup} · ${activeSource.displayDomain}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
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
                              const SizedBox(width: 8),
                              FilledButton.tonalIcon(
                                onPressed: () => _openSourceHome(activeSource!),
                                icon: const Icon(Icons.home_outlined, size: 17),
                                label: const Text(
                                  '进入首页',
                                  maxLines: 1,
                                  softWrap: false,
                                ),
                                style: FilledButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 8,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ],
            ],
          ),
        ),

        // Main Results / Empty Area with silky state crossfade
        Expanded(
          child: AnimatedSwitcher(
            duration: LuminaMotion.shortDuration,
            switchInCurve: LuminaMotion.emphasizedDecelerate,
            switchOutCurve: LuminaMotion.emphasizedAccelerate,
            child: enabledSources.isEmpty
                ? Center(
                    key: const ValueKey('no_sources'),
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 420),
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
                          Icon(
                            Icons.folder_special_outlined,
                            size: 44,
                            color: scheme.primary,
                          ),
                          const SizedBox(height: 14),
                          Text(
                            sources.isEmpty ? '暂无自定义书源' : '当前没有已启用的书源',
                            style: Theme.of(context).textTheme.titleLarge
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            sources.isEmpty
                                ? '本软件不预置内置书源。前往书源管理创建父书源，支持手动添加或 .txt/.json 批量导入。'
                                : '书源管理中共有 ${sources.length} 条书源，开启任意书源后即可并发搜书或浏览首页。',
                            textAlign: TextAlign.center,
                            style: Theme.of(context).textTheme.bodyMedium
                                ?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  height: 1.5,
                                ),
                          ),
                          const SizedBox(height: 20),
                          FilledButton.icon(
                            onPressed: _openSourceManager,
                            icon: const Icon(Icons.dns_outlined, size: 18),
                            label: const Text('打开书源管理'),
                          ),
                        ],
                      ),
                    ),
                  )
                : discover.globalSearchMode
                ? _buildGlobalSearchBody(
                    discover: discover,
                    presetTargets: presetTargets,
                    scheme: scheme,
                    hPad: hPad,
                    isDesktop: isDesktop,
                  )
                : _buildSingleSourceBody(
                    discover: discover,
                    scheme: scheme,
                    hPad: hPad,
                    imageHeaders: activeSource?.requestHeaders,
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildGlobalSearchBody({
    required DiscoverState discover,
    required List<BookSource> presetTargets,
    required ColorScheme scheme,
    required double hPad,
    required bool isDesktop,
  }) {
    if (discover.globalSections.isEmpty) {
      return Center(
        key: const ValueKey('global_empty_prompt'),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 440),
          margin: const EdgeInsets.all(24),
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLowest,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.34),
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.bolt_rounded, size: 38, color: scheme.primary),
              const SizedBox(height: 10),
              Text(
                '预设多源并发搜书已就绪',
                style: Theme.of(context).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Text(
                '输入书名或漫画名，将同时向 ${presetTargets.length} 个预设书源发起并发检索；同源结果按卡片独立分隔，超出屏幕宽度时可从右向左滑动浏览更多。',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant, height: 1.5),
              ),
              const SizedBox(height: 16),
              FilledButton.tonalIcon(
                onPressed: _openGlobalPresetPicker,
                icon: const Icon(Icons.tune_rounded, size: 17),
                label: Text('自定义预设书源 (${presetTargets.length})'),
              ),
            ],
          ),
        ),
      );
    }

    final total = discover.globalSections.length;
    final completed = discover.globalCompletedCount;
    final withHits = discover.globalSections
        .where((s) => s.results.isNotEmpty)
        .toList();
    final loadingSections = discover.globalSections
        .where((s) => s.isLoading)
        .toList();
    final emptyOrFailed = discover.globalSections
        .where((s) => !s.isLoading && s.results.isEmpty)
        .toList();

    return ListView(
      key: ValueKey('global_results_${discover.query}'),
      scrollCacheExtent: const ScrollCacheExtent.viewport(1.4),
      physics: const BouncingScrollPhysics(
        parent: AlwaysScrollableScrollPhysics(),
      ),
      padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 36),
      children: [
        // Live concurrent search progress bar
        Container(
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (discover.isLoading) ...[
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 8),
                  ] else ...[
                    Icon(
                      Icons.check_circle_outline_rounded,
                      size: 16,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: Text(
                      discover.isLoading
                          ? '并发检索中（$completed / $total 个书源）· 已发现 ${discover.globalTotalHits} 本'
                          : '已完成 $total 个书源并发检索 · 共 ${withHits.length} 个书源命中 ${discover.globalTotalHits} 本',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium
                          ?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
              if (discover.isLoading && total > 0) ...[
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    value: completed / total,
                    minHeight: 3.5,
                  ),
                ),
              ],
            ],
          ),
        ),

        // Clearly separated per-source sections with right-to-left horizontal carousels
        for (final section in withHits) ...[
          _SourceSearchCarouselSection(
            section: section,
            downloadingIds: discover.downloadingIds,
            isDesktop: isDesktop,
            onOpenHome: () => _openSourceHome(section.source),
            onAddToShelf: _downloadBook,
            onAddToCollection: (entry) =>
                _downloadBook(entry, askCollection: true),
          ),
          const SizedBox(height: 14),
        ],

        // Still-searching source badges
        if (loadingSections.isNotEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '等待返回：',
                    style: Theme.of(context).textTheme.labelMedium
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  for (final s in loadingSections)
                    Chip(
                      visualDensity: VisualDensity.compact,
                      avatar: const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(strokeWidth: 1.8),
                      ),
                      label: Text(s.source.name, maxLines: 1, softWrap: false),
                    ),
                ],
              ),
            ),
          ),

        // All done but zero hits
        if (!discover.isLoading && withHits.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 36),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.search_off_rounded,
                    size: 40,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '所选 $total 个预设书源均未搜到「${discover.query}」',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 12),
                  FilledButton.tonalIcon(
                    onPressed: _openGlobalPresetPicker,
                    icon: const Icon(Icons.tune_rounded, size: 17),
                    label: const Text('更换或增加预设书源'),
                  ),
                ],
              ),
            ),
          ),

        // Quiet collapsible summary of sources with no results / errors
        if (emptyOrFailed.isNotEmpty) ...[
          const SizedBox(height: 12),
          Card(
            clipBehavior: Clip.antiAlias,
            child: ExpansionTile(
              title: Text(
                '另有 ${emptyOrFailed.length} 个书源无匹配或请求异常',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
              children: [
                for (final s in emptyOrFailed)
                  ListTile(
                    dense: true,
                    leading: Icon(
                      s.error != null
                          ? Icons.error_outline_rounded
                          : Icons.remove_circle_outline_rounded,
                      size: 18,
                      color: s.error != null
                          ? scheme.error
                          : scheme.onSurfaceVariant,
                    ),
                    title: Text(
                      s.source.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      s.error != null ? '请求异常：${s.error}' : '未找到相关书籍',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: TextButton(
                      onPressed: () => _openSourceHome(s.source),
                      child: const Text('进首页'),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSingleSourceBody({
    required DiscoverState discover,
    required ColorScheme scheme,
    required double hPad,
    Map<String, String>? imageHeaders,
  }) {
    if (discover.isLoading) {
      return const Center(
        key: ValueKey('single_loading'),
        child: CircularProgressIndicator(),
      );
    }
    if (discover.error != null) {
      return Center(
        key: const ValueKey('single_error'),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_rounded, size: 40, color: scheme.error),
              const SizedBox(height: 10),
              Text(
                discover.error!,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 14),
              FilledButton.tonal(
                onPressed: _triggerSearch,
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    if (discover.results.isEmpty) {
      return Center(
        key: const ValueKey('single_empty'),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            '输入关键词搜索，或点击上方「进入首页」浏览该书源推荐列表。',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
      );
    }
    return ListView.separated(
      key: const ValueKey('single_results'),
      scrollCacheExtent: const ScrollCacheExtent.viewport(1.2),
      physics: const BouncingScrollPhysics(
        parent: AlwaysScrollableScrollPhysics(),
      ),
      padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 32),
      itemCount: discover.results.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        final item = discover.results[index];
        final isDownloading = discover.downloadingIds.contains(item.id);
        return _RemoteBookCard(
          entry: item,
          isDownloading: isDownloading,
          imageHeaders: imageHeaders,
          onAddToShelf: () => _downloadBook(item),
          onAddToCollection: () => _downloadBook(item, askCollection: true),
        );
      },
    );
  }
}

/// Clearly bounded section card for ONE book source's global search results.
/// Books inside scroll smoothly from right to left (horizontal carousel) when
/// results exceed the viewport width.
class _SourceSearchCarouselSection extends StatefulWidget {
  const _SourceSearchCarouselSection({
    required this.section,
    required this.downloadingIds,
    required this.isDesktop,
    required this.onOpenHome,
    required this.onAddToShelf,
    required this.onAddToCollection,
  });

  final SourceSearchSectionState section;
  final Set<String> downloadingIds;
  final bool isDesktop;
  final VoidCallback onOpenHome;
  final ValueChanged<RemoteBookEntry> onAddToShelf;
  final ValueChanged<RemoteBookEntry> onAddToCollection;

  @override
  State<_SourceSearchCarouselSection> createState() =>
      _SourceSearchCarouselSectionState();
}

class _SourceSearchCarouselSectionState
    extends State<_SourceSearchCarouselSection> {
  final _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollBy(double delta) {
    if (!_scrollController.hasClients) return;
    final max = _scrollController.position.maxScrollExtent;
    final target = (_scrollController.offset + delta).clamp(0.0, max);
    _scrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 300),
      curve: LuminaMotion.emphasizedDecelerate,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final source = widget.section.source;
    final items = widget.section.results;

    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.only(top: 12, bottom: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Distinct Per-Source Header Divider
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(
                children: [
                  Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      _iconForSourceType(source.type),
                      size: 17,
                      color: scheme.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                source.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.titleSmall
                                    ?.copyWith(fontWeight: FontWeight.w700),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.secondaryContainer,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                '${items.length} 本',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: scheme.onSecondaryContainer,
                                ),
                              ),
                            ),
                          ],
                        ),
                        Text(
                          '${source.effectiveParentGroup} · ${source.displayDomain}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  if (widget.isDesktop && items.length > 3) ...[
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '向左查看',
                      onPressed: () => _scrollBy(-320),
                      icon: const Icon(Icons.chevron_left_rounded, size: 20),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '向右滑动更多',
                      onPressed: () => _scrollBy(320),
                      icon: const Icon(Icons.chevron_right_rounded, size: 20),
                    ),
                  ],
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    onPressed: widget.onOpenHome,
                    child: const Text('首页', maxLines: 1, softWrap: false),
                  ),
                ],
              ),
            ),

            if (items.length > 2)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 6, 14, 2),
                child: Row(
                  children: [
                    Icon(
                      Icons.swipe_left_rounded,
                      size: 13,
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '从右向左滑动查看更多同源相关书籍',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
                      ),
                    ),
                  ],
                ),
              ),

            const SizedBox(height: 8),

            // Horizontal Swipeable Book Strip (supports touch + mouse + trackpad drag)
            SizedBox(
              height: 236,
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(context).copyWith(
                  dragDevices: const {
                    PointerDeviceKind.touch,
                    PointerDeviceKind.mouse,
                    PointerDeviceKind.trackpad,
                    PointerDeviceKind.stylus,
                  },
                ),
                child: ListView.separated(
                  controller: _scrollController,
                  scrollDirection: Axis.horizontal,
                  scrollCacheExtent: const ScrollCacheExtent.viewport(1.0),
                  physics: const BouncingScrollPhysics(),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  itemCount: items.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 12),
                  itemBuilder: (context, index) {
                    final entry = items[index];
                    return SizedBox(
                      width: 120,
                      child: _RemoteBookGridTile(
                        entry: entry,
                        isDownloading: widget.downloadingIds.contains(entry.id),
                        imageHeaders: source.requestHeaders,
                        onAddToShelf: () => widget.onAddToShelf(entry),
                        onAddToCollection: () =>
                            widget.onAddToCollection(entry),
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Multi-select bottom sheet letting the user configure their preset sources
/// for Global Concurrent Search, grouped by Parent Source (父书源).
class _GlobalSearchPresetSheet extends ConsumerStatefulWidget {
  const _GlobalSearchPresetSheet();

  @override
  ConsumerState<_GlobalSearchPresetSheet> createState() =>
      _GlobalSearchPresetSheetState();
}

class _GlobalSearchPresetSheetState
    extends ConsumerState<_GlobalSearchPresetSheet> {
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
    final effectiveTargets = resolveGlobalSearchTargets(
      enabledSources,
      savedIds,
    );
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
                        savedIds.isEmpty
                            ? '当前默认并发前 ${effectiveTargets.length} 个启用书源 · 勾选后将自动保存预设'
                            : '已预设 ${effectiveIds.length} / ${enabledSources.length} 个书源参与全局并发搜索',
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: scheme.onSurfaceVariant),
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
              decoration: LuminaTheme.searchPillDecoration(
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
                    label: const Text('恢复默认'),
                    onPressed: presetNotifier.clear,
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
                                if (savedIds.isEmpty) {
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
                                    if (savedIds.isEmpty) {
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

IconData _iconForSourceType(BookSourceType type) {
  return switch (type) {
    BookSourceType.opds => Icons.rss_feed_rounded,
    BookSourceType.customJson => Icons.code_rounded,
    BookSourceType.legadoJs => Icons.auto_awesome_mosaic_outlined,
    BookSourceType.gutendex => Icons.public_rounded,
  };
}

Future<List<String>?> _showPickCollectionDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  final library = ref.read(libraryProvider);
  final selected = <String>{
    if (library.collections.isNotEmpty) library.collections.first,
  };
  final newColCtrl = TextEditingController();

  final result = await showDialog<List<String>>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setModalState) {
        final currentCols = ref.read(libraryProvider).collections;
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
                        await ref
                            .read(libraryProvider.notifier)
                            .createCollection(name);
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
    ),
  );
  newColCtrl.dispose();
  return result;
}

/// Clean visual browse screen for a single book/manga source (supports Cover Grid & List view).
class SourceHomeScreen extends ConsumerStatefulWidget {
  const SourceHomeScreen({super.key, required this.source});

  final BookSource source;

  @override
  ConsumerState<SourceHomeScreen> createState() => _SourceHomeScreenState();
}

class _SourceHomeScreenState extends ConsumerState<SourceHomeScreen> {
  final _searchController = TextEditingController();
  List<RemoteBookEntry> _results = const [];
  bool _isLoading = true;
  bool _gridMode = true;
  String? _error;
  String _loadedQuery = '';
  final Set<String> _downloading = <String>{};

  @override
  void initState() {
    super.initState();
    _gridMode = widget.source.type == BookSourceType.legadoJs;
    _load('');
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load(String query, {bool showLoading = true}) async {
    final trimmed = query.trim();
    setState(() {
      _loadedQuery = trimmed;
      if (showLoading) {
        _isLoading = true;
      }
      _error = null;
    });
    try {
      final list = await ref
          .read(bookSourceServiceProvider)
          .searchOrBrowse(widget.source, query: trimmed);
      if (!mounted) return;
      setState(() {
        _results = list;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _results = const [];
        _isLoading = false;
        _error = '加载失败：$e';
      });
    }
  }

  Future<void> _refresh() => _load(_loadedQuery, showLoading: false);

  Future<void> _download(
    RemoteBookEntry entry, {
    bool askCollection = false,
  }) async {
    if (_downloading.contains(entry.id)) return;
    List<String> targetCollections = const [];
    bool favorite = false;
    if (askCollection) {
      final picked = await _showPickCollectionDialog(context, ref);
      if (picked == null) return;
      targetCollections = picked;
      favorite = true;
    }

    setState(() => _downloading.add(entry.id));
    try {
      final ok = await ref
          .read(discoverProvider.notifier)
          .downloadAndImport(
            entry,
            favorite: favorite,
            collections: targetCollections,
          );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ok
                ? (targetCollections.isNotEmpty
                      ? '已收入收藏夹：${entry.title}'
                      : '已加入书架：${entry.title}')
                : '加入失败：${entry.title}',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('加入失败：$e')));
    } finally {
      if (mounted) {
        setState(() => _downloading.remove(entry.id));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: scheme.primaryContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(
                _iconForSourceType(widget.source.type),
                size: 18,
                color: scheme.onPrimaryContainer,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.source.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  Text(
                    '${widget.source.effectiveParentGroup} · ${widget.source.displayDomain}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: _gridMode ? '切换列表视图' : '切换封面网格',
            onPressed: () {
              HapticFeedback.selectionClick();
              setState(() => _gridMode = !_gridMode);
            },
            icon: FluidIconSwitcher(
              icon: _gridMode
                  ? Icons.view_list_rounded
                  : Icons.grid_view_rounded,
            ),
          ),
          IconButton(
            tooltip: '书源设置',
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      BookSourceDetailScreen(sourceId: widget.source.id),
                ),
              );
            },
            icon: const Icon(Icons.tune_rounded),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: TextField(
              controller: _searchController,
              textInputAction: TextInputAction.search,
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _load(_searchController.text),
              decoration: LuminaTheme.searchPillDecoration(
                context,
                hintText: '在 ${widget.source.name} 中搜索…',
                prefixIcon: Icon(
                  Icons.search_rounded,
                  color: scheme.primary,
                  size: 20,
                ),
                suffixIcon: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_searchController.text.isNotEmpty)
                      IconButton(
                        onPressed: () {
                          _searchController.clear();
                          setState(() {});
                          _load('');
                        },
                        icon: const Icon(Icons.close_rounded, size: 18),
                      ),
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: IconButton.filledTonal(
                        visualDensity: VisualDensity.compact,
                        onPressed: _isLoading
                            ? null
                            : () => _load(_searchController.text),
                        icon: const Icon(Icons.arrow_forward_rounded, size: 18),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Expanded(
            child: AnimatedSwitcher(
              duration: LuminaMotion.shortDuration,
              switchInCurve: LuminaMotion.emphasizedDecelerate,
              switchOutCurve: LuminaMotion.emphasizedAccelerate,
              child: _buildBody(scheme),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildResultsHeader(ColorScheme scheme) {
    final label = _loadedQuery.isEmpty ? '首页推荐' : '搜索「$_loadedQuery」';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Row(
        children: [
          Expanded(
            child: AnimatedSwitcher(
              duration: LuminaMotion.shortDuration,
              switchInCurve: LuminaMotion.emphasizedDecelerate,
              switchOutCurve: LuminaMotion.emphasizedAccelerate,
              child: Align(
                key: ValueKey(label),
                alignment: Alignment.centerLeft,
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
            decoration: BoxDecoration(
              color: scheme.secondaryContainer,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              '${_results.length} 本',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: scheme.onSecondaryContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(ColorScheme scheme) {
    if (_isLoading) {
      return const _SourceHomeSkeleton(key: ValueKey('loading'));
    }
    if (_error != null) {
      return Center(
        key: const ValueKey('error'),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_rounded, size: 42, color: scheme.error),
              const SizedBox(height: 10),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 14),
              FilledButton.tonal(
                onPressed: () => _load(_searchController.text),
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    if (_results.isEmpty) {
      return Center(
        key: const ValueKey('empty'),
        child: Text(
          _loadedQuery.isEmpty ? '该首页暂未解析到内容\n可直接使用上方搜索栏搜索该图源' : '没有找到相关结果',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(color: scheme.onSurfaceVariant, height: 1.5),
        ),
      );
    }

    final header = _buildResultsHeader(scheme);

    if (_gridMode) {
      return Column(
        key: const ValueKey('grid'),
        children: [
          header,
          Expanded(
            child: RefreshIndicator(
              onRefresh: _refresh,
              child: GridView.builder(
                scrollCacheExtent: const ScrollCacheExtent.viewport(1.4),
                physics: const BouncingScrollPhysics(
                  parent: AlwaysScrollableScrollPhysics(),
                ),
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 172,
                  mainAxisSpacing: 16,
                  crossAxisSpacing: 12,
                  childAspectRatio: 0.57,
                ),
                itemCount: _results.length,
                itemBuilder: (context, index) {
                  final entry = _results[index];
                  return _RemoteBookGridTile(
                    entry: entry,
                    isDownloading: _downloading.contains(entry.id),
                    imageHeaders: widget.source.requestHeaders,
                    onAddToShelf: () => _download(entry),
                    onAddToCollection: () =>
                        _download(entry, askCollection: true),
                  );
                },
              ),
            ),
          ),
        ],
      );
    }

    return Column(
      key: const ValueKey('list'),
      children: [
        header,
        Expanded(
          child: RefreshIndicator(
            onRefresh: _refresh,
            child: ListView.separated(
              scrollCacheExtent: const ScrollCacheExtent.viewport(1.4),
              physics: const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
              itemCount: _results.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: (context, index) {
                final entry = _results[index];
                return _RemoteBookCard(
                  entry: entry,
                  isDownloading: _downloading.contains(entry.id),
                  imageHeaders: widget.source.requestHeaders,
                  onAddToShelf: () => _download(entry),
                  onAddToCollection: () =>
                      _download(entry, askCollection: true),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _SourceHomeSkeleton extends StatefulWidget {
  const _SourceHomeSkeleton({super.key});

  @override
  State<_SourceHomeSkeleton> createState() => _SourceHomeSkeletonState();
}

class _SourceHomeSkeletonState extends State<_SourceHomeSkeleton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat(reverse: true);
  late final Animation<double> _opacity = Tween<double>(
    begin: 0.32,
    end: 0.78,
  ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeInOut));

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return FadeTransition(
      opacity: _opacity,
      child: GridView.builder(
        padding: const EdgeInsets.fromLTRB(16, 24, 16, 32),
        physics: const NeverScrollableScrollPhysics(),
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 172,
          mainAxisSpacing: 16,
          crossAxisSpacing: 12,
          childAspectRatio: 0.57,
        ),
        itemCount: 8,
        itemBuilder: (_, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
            ),
            const SizedBox(height: 7),
            Container(
              width: double.infinity,
              height: 12,
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(6),
              ),
            ),
            const SizedBox(height: 4),
            Container(
              width: 64,
              height: 10,
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(5),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RemoteBookGridTile extends StatelessWidget {
  const _RemoteBookGridTile({
    required this.entry,
    required this.isDownloading,
    required this.onAddToShelf,
    required this.onAddToCollection,
    this.imageHeaders,
  });

  final RemoteBookEntry entry;
  final bool isDownloading;
  final VoidCallback onAddToShelf;
  final VoidCallback onAddToCollection;
  final Map<String, String>? imageHeaders;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final badge = entry.isOnlineManga
        ? '在线漫画'
        : entry.formatExtension.toUpperCase();
    return LuminaSpringPressable(
      borderRadius: BorderRadius.circular(16),
      pressedScale: 0.955,
      hoverScale: 1.022,
      enableHaptics: true,
      onTap: isDownloading ? null : onAddToShelf,
      onLongPress: isDownloading ? null : onAddToCollection,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: RepaintBoundary(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: ColoredBox(
                  color: scheme.surfaceContainerHigh,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (entry.coverUrl != null)
                        Image.network(
                          entry.coverUrl!,
                          headers: imageHeaders,
                          fit: BoxFit.cover,
                          cacheWidth: 340,
                          gaplessPlayback: true,
                          filterQuality: FilterQuality.medium,
                          frameBuilder: (ctx, child, frame, wasSync) {
                            if (wasSync) return child;
                            return Stack(
                              fit: StackFit.expand,
                              children: [
                                _FallbackRemoteCover(
                                  title: entry.title,
                                  format: badge,
                                ),
                                AnimatedOpacity(
                                  opacity: frame == null ? 0.0 : 1.0,
                                  duration: LuminaMotion.shortDuration,
                                  curve: LuminaMotion.emphasizedDecelerate,
                                  child: child,
                                ),
                              ],
                            );
                          },
                          errorBuilder: (_, _, _) => _FallbackRemoteCover(
                            title: entry.title,
                            format: badge,
                          ),
                        )
                      else
                        _FallbackRemoteCover(title: entry.title, format: badge),
                      Positioned(
                        right: 6,
                        bottom: 6,
                        child: Material(
                          color: scheme.primaryContainer.withValues(
                            alpha: 0.94,
                          ),
                          shape: const CircleBorder(),
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: isDownloading ? null : onAddToShelf,
                            child: Padding(
                              padding: const EdgeInsets.all(7),
                              child: isDownloading
                                  ? const SizedBox(
                                      width: 15,
                                      height: 15,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : Icon(
                                      Icons.add_rounded,
                                      size: 16,
                                      color: scheme.onPrimaryContainer,
                                    ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 7),
          Text(
            entry.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(fontWeight: FontWeight.w600, height: 1.25),
          ),
          const SizedBox(height: 2),
          Text(
            entry.author,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class _RemoteBookCard extends StatelessWidget {
  const _RemoteBookCard({
    required this.entry,
    required this.isDownloading,
    required this.onAddToShelf,
    this.onAddToCollection,
    this.imageHeaders,
  });

  final RemoteBookEntry entry;
  final bool isDownloading;
  final VoidCallback onAddToShelf;
  final VoidCallback? onAddToCollection;
  final Map<String, String>? imageHeaders;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final badge = entry.isOnlineManga
        ? '在线漫画'
        : entry.formatExtension.toUpperCase();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            RepaintBoundary(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: ColoredBox(
                  color: scheme.surfaceContainerHigh,
                  child: SizedBox(
                    width: 68,
                    height: 98,
                    child: entry.coverUrl != null
                        ? Image.network(
                            entry.coverUrl!,
                            headers: imageHeaders,
                            fit: BoxFit.cover,
                            cacheWidth: 220,
                            gaplessPlayback: true,
                            filterQuality: FilterQuality.medium,
                            frameBuilder: (ctx, child, frame, wasSync) {
                              if (wasSync) return child;
                              return Stack(
                                fit: StackFit.expand,
                                children: [
                                  _FallbackRemoteCover(
                                    title: entry.title,
                                    format: badge,
                                  ),
                                  AnimatedOpacity(
                                    opacity: frame == null ? 0.0 : 1.0,
                                    duration: LuminaMotion.shortDuration,
                                    curve: LuminaMotion.emphasizedDecelerate,
                                    child: child,
                                  ),
                                ],
                              );
                            },
                            errorBuilder: (_, _, _) => _FallbackRemoteCover(
                              title: entry.title,
                              format: badge,
                            ),
                          )
                        : _FallbackRemoteCover(
                            title: entry.title,
                            format: badge,
                          ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.primaryContainer,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          entry.isOnlineManga
                              ? '在线漫画'
                              : entry.formatExtension.toUpperCase(),
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: scheme.onPrimaryContainer,
                          ),
                        ),
                      ),
                      if (entry.language.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Text(
                          entry.language,
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    entry.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    entry.author,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  if (entry.summary.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      entry.summary,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.85),
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: isDownloading ? null : onAddToShelf,
                        icon: isDownloading
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : Icon(
                                entry.isOnlineManga
                                    ? Icons.add_rounded
                                    : Icons.download_rounded,
                                size: 16,
                              ),
                        label: Text(isDownloading ? '处理中…' : '加入书架'),
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                      ),
                      if (onAddToCollection != null) ...[
                        const SizedBox(width: 6),
                        IconButton.outlined(
                          visualDensity: VisualDensity.compact,
                          tooltip: '收入收藏夹',
                          onPressed: isDownloading ? null : onAddToCollection,
                          icon: const Icon(
                            Icons.star_outline_rounded,
                            size: 18,
                          ),
                        ),
                      ],
                    ],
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

class _FallbackRemoteCover extends StatelessWidget {
  const _FallbackRemoteCover({required this.title, required this.format});

  final String title;
  final String format;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [scheme.primary, scheme.tertiary],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            format,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 10,
              fontWeight: FontWeight.w600,
            ),
          ),
          Text(
            title,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

/// Parent-Source grouped manager with clean single-row controls, custom naming,
/// batch multi-select deletion, direct Parent Source deletion, and batch import/export.
class _BookSourceManagerSheet extends ConsumerStatefulWidget {
  const _BookSourceManagerSheet();

  @override
  ConsumerState<_BookSourceManagerSheet> createState() =>
      _BookSourceManagerSheetState();
}

class _BookSourceManagerSheetState
    extends ConsumerState<_BookSourceManagerSheet> {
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
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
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
      ),
    );
    ctrl.dispose();
    if (name != null && name.isNotEmpty) {
      await ref.read(parentGroupsProvider.notifier).ensureGroup(name);
    }
  }

  Future<void> _promptRenameParentGroup(String oldName) async {
    final ctrl = TextEditingController(text: oldName);
    final nextName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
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
      ),
    );
    ctrl.dispose();
    if (nextName != null && nextName.isNotEmpty && nextName != oldName) {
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
    if (confirmed != true) return;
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
    if (confirmed != true) return;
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
                    onPressed: () => _showImportMenu(context, allGroups),
                    icon: const Icon(Icons.file_upload_outlined, size: 17),
                    label: const Text('导入'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                  const SizedBox(width: 6),
                  FilledButton.tonalIcon(
                    onPressed: () => _showAddSourceDialog(context, allGroups),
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
                          _exportSourcesToClipboard(context, sources);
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

  Future<void> _exportSourcesToClipboard(
    BuildContext context,
    List<BookSource> sources,
  ) async {
    final included = <BookSource>[];
    for (final source in sources) {
      try {
        SourceImportExport.shareFields(source);
        included.add(source);
      } on FormatException {
        // Exclude ambiguous scripts and URLs from clipboard sharing.
      }
    }
    final skipped = sources.length - included.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('分享书源'),
        content: Text(
          '将复制 ${included.length} 条书源，不含登录字段。跳过 $skipped 条含脚本、疑似私密参数或无效规则的书源。请确认地址和自定义内容可公开。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          if (included.isNotEmpty)
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('复制'),
            ),
        ],
      ),
    );
    if (confirmed != true) return;
    final payload = SourceImportExport.encodeToCompactPackage(included);
    await Clipboard.setData(ClipboardData(text: payload));
    if (!context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('已复制 ${included.length} 条书源到剪贴板')));
  }

  Future<void> _showImportMenu(
    BuildContext context,
    List<String> existingGroups,
  ) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.folder_open_rounded),
                title: const Text('从本地 .txt / .json 文件导入'),
                subtitle: const Text('支持标准 JSON 数组与 Base64+Zlib 压缩书源包'),
                onTap: () => Navigator.pop(ctx, 'file'),
              ),
              ListTile(
                leading: const Icon(Icons.content_paste_rounded),
                title: const Text('从剪贴板 / 文本粘贴导入'),
                subtitle: const Text('粘贴导出的书源文本或 JSON 配置'),
                onTap: () => Navigator.pop(ctx, 'paste'),
              ),
            ],
          ),
        ),
      ),
    );

    if (choice == null || !context.mounted) return;

    if (choice == 'file') {
      final files = await FilePicker.pickFiles(
        dialogTitle: '选择书源配置文件 (.txt / .json)',
        type: FileType.custom,
        allowedExtensions: ['txt', 'json'],
      );
      if (files.isEmpty || files.first.path == null || !context.mounted) return;
      try {
        final filePath = files.first.path!;
        final content = await File(filePath).readAsString();
        final suggestedParent = files.first.name.replaceAll(
          RegExp(r'\.(txt|json)$', caseSensitive: false),
          '',
        );
        if (!context.mounted) return;
        await _previewAndCommitImport(
          context,
          content,
          existingGroups: existingGroups,
          suggestedParentName: suggestedParent,
        );
      } catch (e) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('读取或解析书源文件失败：$e')));
      }
    } else if (choice == 'paste') {
      final ctrl = TextEditingController();
      final clip = await Clipboard.getData(Clipboard.kTextPlain);
      if (clip?.text != null && clip!.text!.trim().isNotEmpty) {
        ctrl.text = clip.text!.trim();
      }
      if (!context.mounted) {
        ctrl.dispose();
        return;
      }
      final raw = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('粘贴书源文本导入'),
          content: SizedBox(
            width: 460,
            child: TextField(
              controller: ctrl,
              maxLines: 6,
              decoration: const InputDecoration(
                hintText: '粘贴 JSON 或 Base64+Zlib 书源包文本…',
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text),
              child: const Text('解析预览'),
            ),
          ],
        ),
      );
      ctrl.dispose();
      if (raw != null && raw.trim().isNotEmpty && context.mounted) {
        await _previewAndCommitImport(
          context,
          raw,
          existingGroups: existingGroups,
        );
      }
    }
  }

  Future<void> _previewAndCommitImport(
    BuildContext context,
    String rawText, {
    required List<String> existingGroups,
    String? suggestedParentName,
  }) async {
    List<ImportedSourcePreview> previews;
    try {
      previews = SourceImportExport.parseRawPayload(rawText);
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('解析失败：$e')));
      return;
    }

    final scriptCount = previews.where((p) => p.usesScriptEngine).length;
    final nativeCount = previews.length - scriptCount;

    final selected = <int>{for (var i = 0; i < previews.length; i++) i};

    final parentCtrl = TextEditingController(
      text:
          (suggestedParentName != null && suggestedParentName.trim().isNotEmpty)
          ? suggestedParentName.trim()
          : (existingGroups.isNotEmpty
                ? existingGroups.first
                : BookSource.defaultParentGroup),
    );
    var useUnifiedParent = true;

    final confirmed = await showDialog<(List<BookSource>, String?)>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final scheme = Theme.of(ctx).colorScheme;
          return AlertDialog(
            title: Text('书源导入预览 (${previews.length} 条)'),
            content: SizedBox(
              width: 540,
              height: 480,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('统一归入自定义父书源'),
                    subtitle: const Text('方便后续折叠管理或一键整组删除'),
                    value: useUnifiedParent,
                    onChanged: (v) => setModalState(() => useUnifiedParent = v),
                  ),
                  if (useUnifiedParent) ...[
                    TextField(
                      controller: parentCtrl,
                      decoration: const InputDecoration(
                        labelText: '父书源名称（可自定义命名）',
                        isDense: true,
                      ),
                    ),
                    if (existingGroups.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            for (final g in existingGroups) ...[
                              ActionChip(
                                visualDensity: VisualDensity.compact,
                                label: Text(g),
                                onPressed: () =>
                                    setModalState(() => parentCtrl.text = g),
                              ),
                              const SizedBox(width: 6),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ],
                  const SizedBox(height: 8),
                  Text(
                    'OPDS / JSON：$nativeCount 条 · 网页脚本源：$scriptCount 条',
                    style: Theme.of(ctx).textTheme.bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      if (nativeCount > 0)
                        ActionChip(
                          visualDensity: VisualDensity.compact,
                          label: Text('仅标准源 ($nativeCount)'),
                          onPressed: () {
                            setModalState(() {
                              selected
                                ..clear()
                                ..addAll([
                                  for (var i = 0; i < previews.length; i++)
                                    if (!previews[i].usesScriptEngine) i,
                                ]);
                            });
                          },
                        ),
                      if (scriptCount > 0)
                        ActionChip(
                          visualDensity: VisualDensity.compact,
                          label: Text('仅脚本源 ($scriptCount)'),
                          onPressed: () {
                            setModalState(() {
                              selected
                                ..clear()
                                ..addAll([
                                  for (var i = 0; i < previews.length; i++)
                                    if (previews[i].usesScriptEngine) i,
                                ]);
                            });
                          },
                        ),
                      ActionChip(
                        visualDensity: VisualDensity.compact,
                        label: Text('全选 (${previews.length})'),
                        onPressed: () {
                          setModalState(() {
                            selected.addAll(
                              List.generate(previews.length, (i) => i),
                            );
                          });
                        },
                      ),
                      ActionChip(
                        visualDensity: VisualDensity.compact,
                        label: const Text('清空'),
                        onPressed: () => setModalState(selected.clear),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Expanded(
                    child: ListView.builder(
                      itemCount: previews.length,
                      itemBuilder: (_, i) {
                        final item = previews[i];
                        return CheckboxListTile(
                          dense: true,
                          value: selected.contains(i),
                          onChanged: (v) {
                            setModalState(() {
                              if (v == true) {
                                selected.add(i);
                              } else {
                                selected.remove(i);
                              }
                            });
                          },
                          title: Text(
                            item.source.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${item.source.type.label} · ${item.source.displayDomain}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        );
                      },
                    ),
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
                onPressed: selected.isEmpty
                    ? null
                    : () {
                        final chosen = selected
                            .map((i) => previews[i].source)
                            .toList();
                        final targetParent = useUnifiedParent
                            ? parentCtrl.text.trim()
                            : null;
                        Navigator.pop(ctx, (chosen, targetParent));
                      },
                child: Text('导入选中 (${selected.length})'),
              ),
            ],
          );
        },
      ),
    );
    parentCtrl.dispose();

    if (confirmed == null || confirmed.$1.isEmpty) return;
    final added = await ref
        .read(bookSourcesProvider.notifier)
        .importSources(confirmed.$1, targetParentGroup: confirmed.$2);
    if (!context.mounted || added < 0) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          confirmed.$2 != null && confirmed.$2!.isNotEmpty
              ? '已导入 $added 条书源至父书源「${confirmed.$2}」'
              : '已导入 $added 条书源（重复项已自动跳过）',
        ),
      ),
    );
  }

  Future<void> _showAddSourceDialog(
    BuildContext context,
    List<String> existingGroups,
  ) async {
    var type = BookSourceType.opds;
    final parentCtrl = TextEditingController(
      text: existingGroups.isNotEmpty
          ? existingGroups.first
          : BookSource.defaultParentGroup,
    );
    final nameCtrl = TextEditingController();
    final baseCtrl = TextEditingController();
    final searchCtrl = TextEditingController();
    final listPathCtrl = TextEditingController(text: 'results');
    final titleKeyCtrl = TextEditingController(text: 'title');
    final authorKeyCtrl = TextEditingController(text: 'author');
    final coverKeyCtrl = TextEditingController(text: 'cover');
    final dlKeyCtrl = TextEditingController(text: 'download_url');
    final ruleCtrl = TextEditingController();

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          title: const Text('手动新增书源'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: parentCtrl,
                    decoration: const InputDecoration(
                      labelText: '所属父书源名称（可自定义新名称）',
                      hintText: '例如：我的自建书库 / 轻小说源',
                    ),
                  ),
                  if (existingGroups.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final g in existingGroups)
                          ActionChip(
                            visualDensity: VisualDensity.compact,
                            label: Text(g),
                            onPressed: () =>
                                setModalState(() => parentCtrl.text = g),
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<BookSourceType>(
                      style: SegmentedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      segments: const [
                        ButtonSegment(
                          value: BookSourceType.opds,
                          label: Text('OPDS'),
                        ),
                        ButtonSegment(
                          value: BookSourceType.customJson,
                          label: Text('JSON'),
                        ),
                        ButtonSegment(
                          value: BookSourceType.legadoJs,
                          label: Text('JS 脚本'),
                        ),
                      ],
                      selected: {type},
                      onSelectionChanged: (s) =>
                          setModalState(() => type = s.first),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: '子书源名称',
                      hintText: '例如：我的 Kavita 轻小说库',
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: baseCtrl,
                    decoration: InputDecoration(
                      labelText: type == BookSourceType.opds
                          ? 'OPDS 目录地址'
                          : type == BookSourceType.legadoJs
                          ? '书源主页地址 (bookSourceUrl)'
                          : '默认列表 URL',
                      hintText: type == BookSourceType.opds
                          ? 'http://192.168.1.10:5000/api/opds/KEY/catalog'
                          : type == BookSourceType.legadoJs
                          ? 'https://example.com'
                          : 'https://example.com/api/books',
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: searchCtrl,
                    decoration: const InputDecoration(
                      labelText: '搜索 URL 模板（用 {query} 占位）',
                      hintText: 'https://example.com/opds/search?q={query}',
                    ),
                  ),
                  if (type == BookSourceType.customJson) ...[
                    const SizedBox(height: 12),
                    Text(
                      'JSON 字段提取规则（支持点号路径）',
                      style: Theme.of(ctx).textTheme.labelMedium,
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: listPathCtrl,
                            decoration: const InputDecoration(
                              labelText: '列表路径',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: titleKeyCtrl,
                            decoration: const InputDecoration(
                              labelText: '书名字段',
                              isDense: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: authorKeyCtrl,
                            decoration: const InputDecoration(
                              labelText: '作者字段',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: coverKeyCtrl,
                            decoration: const InputDecoration(
                              labelText: '封面字段',
                              isDense: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: dlKeyCtrl,
                      decoration: const InputDecoration(
                        labelText: '下载链接字段',
                        isDense: true,
                      ),
                    ),
                  ],
                  if (type == BookSourceType.legadoJs) ...[
                    const SizedBox(height: 12),
                    Text(
                      '书源规则 JSON（含 ruleSearch / ruleToc / ruleContent）',
                      style: Theme.of(ctx).textTheme.labelMedium,
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: ruleCtrl,
                      maxLines: 6,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12.5,
                      ),
                      decoration: const InputDecoration(
                        hintText: '{"bookSourceName":"...","bookSourceUrl":"https://..."}',
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                var name = nameCtrl.text.trim();
                var base = baseCtrl.text.trim();
                var searchTpl = searchCtrl.text.trim();
                var ruleJson = ruleCtrl.text.trim();
                if (type == BookSourceType.legadoJs) {
                  try {
                    final decoded = jsonDecode(ruleJson);
                    if (decoded is! Map) {
                      throw const FormatException('规则必须为 JSON 对象');
                    }
                    final parsed = Map<String, dynamic>.from(decoded);
                    if (name.isEmpty) {
                      name = parsed['bookSourceName']?.toString().trim() ?? '';
                    }
                    if (base.isEmpty) {
                      base = parsed['bookSourceUrl']?.toString().trim() ?? '';
                    }
                    if (searchTpl.isEmpty) {
                      searchTpl =
                          parsed['searchUrl']?.toString().trim() ?? base;
                    }
                    if (name.isEmpty || base.isEmpty) {
                      throw const FormatException(
                        '缺少 bookSourceName 或 bookSourceUrl',
                      );
                    }
                    ruleJson = jsonEncode(parsed);
                  } catch (e) {
                    if (ctx.mounted) {
                      ScaffoldMessenger.of(ctx)
                          .showSnackBar(SnackBar(content: Text('书源规则无效：$e')));
                    }
                    return;
                  }
                } else {
                  if (name.isEmpty || base.isEmpty) return;
                  if (searchTpl.isEmpty) searchTpl = base;
                }
                final parentName = parentCtrl.text.trim().isEmpty
                    ? BookSource.defaultParentGroup
                    : parentCtrl.text.trim();
                final source = BookSource(
                  id: 'custom_${DateTime.now().millisecondsSinceEpoch}',
                  name: name,
                  description: '$parentName · ${type.label}',
                  type: type,
                  baseUrl: base,
                  searchUrlTemplate: searchTpl,
                  parentGroup: parentName,
                  listPath: listPathCtrl.text.trim(),
                  titleKey: titleKeyCtrl.text.trim(),
                  authorKey: authorKeyCtrl.text.trim(),
                  coverKey: coverKeyCtrl.text.trim(),
                  downloadUrlKey: dlKeyCtrl.text.trim(),
                  ruleJson: ruleJson,
                );
                final saved = await ref
                    .read(bookSourcesProvider.notifier)
                    .addSource(source);
                if (saved && ctx.mounted) Navigator.pop(ctx);
              },
              child: const Text('保存书源'),
            ),
          ],
        ),
      ),
    );

    parentCtrl.dispose();
    nameCtrl.dispose();
    baseCtrl.dispose();
    searchCtrl.dispose();
    listPathCtrl.dispose();
    ruleCtrl.dispose();
    titleKeyCtrl.dispose();
    authorKeyCtrl.dispose();
    coverKeyCtrl.dispose();
    dlKeyCtrl.dispose();
  }
}
