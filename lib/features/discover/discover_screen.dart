import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book_source.dart';
import '../../core/motion/folilume_motion.dart';
import '../../core/sources/image_request_headers.dart';
import '../../core/theme/app_theme.dart';
import '../library/library_providers.dart';
import 'discover_providers.dart';

import 'source_search_carousel.dart';
import 'global_search_preset.dart';
import 'source_actions.dart';
import 'source_home_screen.dart';
import 'remote_book_cards.dart';
import 'source_manager.dart';
import 'source_finder.dart';
export 'source_home_screen.dart' show SourceHomeScreen;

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
  bool _showFailures = false;
  String? _foundSourceId;
  Key _singleStripKey = UniqueKey();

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
    setState(() => _showFailures = false);
    ref.read(discoverProvider.notifier).search(query: query);
  }

  void _dismissSearchFocus() {
    _searchFocus.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
  }

  void _openGlobalPresetPicker() {
    _dismissSearchFocus();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => const GlobalSearchPresetSheet(),
    );
  }

  Future<void> _downloadBook(
    RemoteBookEntry entry, {
    bool askCollection = false,
  }) async {
    List<String> targetCollections = const [];
    bool favorite = false;

    if (askCollection) {
      final picked = await showPickCollectionDialog(context, ref);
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

  Future<void> _openSourceHome(BookSource source) async {
    _dismissSearchFocus();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => SourceHomeScreen(source: source)),
    );
    if (mounted) {
      _dismissSearchFocus();
    }
  }

  void _selectSource(BookSource source) {
    _searchController.clear();
    _searchFocus.unfocus();
    ref.read(discoverProvider.notifier).selectSource(source.id);
  }

  Future<void> _findSource(bool openHome) async {
    _dismissSearchFocus();
    final id = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => SourceFinder(openHome: openHome),
    );
    if (!mounted || id == null) return;
    final source = ref
        .read(enabledSourcesProvider)
        .where((s) => s.id == id)
        .firstOrNull;
    if (source == null) return;
    if (openHome) {
      await _openSourceHome(source);
    } else {
      // Reset the horizontal viewport even when the same source is found twice.
      setState(() {
        _foundSourceId = source.id;
        _singleStripKey = UniqueKey();
      });
      _selectSource(source);
    }
  }

  void _openSourceManager() {
    _dismissSearchFocus();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => const BookSourceManagerSheet(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sources = ref.watch(bookSourcesProvider);
    final enabledSources = ref.watch(enabledSourcesProvider);
    final discover = ref.watch(discoverProvider);
    final presetResolution = ref.watch(presetResolutionProvider);
    final presetTargets = presetResolution.targets;
    final (accentSeedId, customAccentColorValue, globalDefaultUa) = ref.watch(
      settingsProvider.select(
        (s) => (s.accentSeedId, s.customAccentColorValue, s.defaultUserAgent),
      ),
    );
    final accent = AppAccentSeed.fromId(accentSeedId);
    final gradientColors = FolilumeTheme.gradientColorsFor(
      accent,
      customAccentColorValue != null ? Color(customAccentColorValue) : null,
    );
    final scheme = Theme.of(context).colorScheme;
    final isDesktop = MediaQuery.sizeOf(context).width >= 760;
    final hPad = isDesktop ? 24.0 : 16.0;

    final selectedId = discover.selectedSourceId;
    final activeSource =
        (selectedId == null
            ? null
            : enabledSources.where((s) => s.id == selectedId).firstOrNull) ??
        enabledSources.firstOrNull;

    final foundIndex = discover.globalSearchMode || _foundSourceId == null
        ? -1
        : enabledSources.indexWhere((s) => s.id == _foundSourceId);
    final header = Padding(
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
              if (sources.isNotEmpty)
                TextButton(
                  onPressed: () => _findSource(discover.globalSearchMode),
                  child: const Text('找图源'),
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
                            color: gradientColors[1].withValues(alpha: 0.22),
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
              onTapOutside: (_) => _searchFocus.unfocus(),

              onSubmitted: (_) => _triggerSearch(),
              decoration: FolilumeTheme.searchPillDecoration(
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
                    ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _searchController,
                      builder: (context, value, _) => value.text.isEmpty
                          ? const SizedBox.shrink()
                          : IconButton(
                              icon: const Icon(Icons.close_rounded, size: 18),
                              onPressed: () {
                                _searchController.clear();
                                if (discover.isLoading) {
                                  ref
                                      .read(discoverProvider.notifier)
                                      .cancelActiveSearch(
                                        reason: 'search_cleared',
                                      );
                                }
                              },
                            ),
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
            FolilumeSegmentedControl<bool>(
              height: 38,
              options: const [
                FolilumeSegmentOption(
                  value: true,
                  icon: Icons.bolt_rounded,
                  label: '全局并发搜书',
                ),
                FolilumeSegmentOption(
                  value: false,
                  icon: Icons.storefront_outlined,
                  label: '单源浏览',
                ),
              ],
              selected: discover.globalSearchMode,
              onChanged: (v) =>
                  ref.read(discoverProvider.notifier).setGlobalSearchMode(v),
            ),
            const SizedBox(height: 10),

            if (discover.globalSearchMode)
              // Preset global search sources strip
              SizedBox(
                height: 36,
                child: ListView.separated(
                  key: const ValueKey('preset-strip'),
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  itemCount: presetTargets.length + 1,
                  separatorBuilder: (_, i) => SizedBox(width: i == 0 ? 8 : 6),
                  itemBuilder: (_, i) {
                    if (i == 0) {
                      return ActionChip(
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
                      );
                    }
                    final source = presetTargets[i - 1];
                    return ActionChip(
                      visualDensity: VisualDensity.compact,
                      avatar: Icon(iconForSourceType(source.type), size: 14),
                      label: Text(source.name, maxLines: 1, softWrap: false),
                      tooltip: '点击直接进入「${source.name}」首页',
                      onPressed: () => _openSourceHome(source),
                    );
                  },
                ),
              )
            else ...[
              SizedBox(
                height: 40,
                child: ListView.separated(
                  key: _singleStripKey,
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  itemCount: enabledSources.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (_, i) {
                    // Promote only the finder result; preserve the stored order.
                    final index = i > foundIndex
                        ? i
                        : (i == 0 ? foundIndex : i - 1);
                    final source = enabledSources[index];
                    return ChoiceChip(
                      visualDensity: VisualDensity.compact,
                      avatar: Icon(iconForSourceType(source.type), size: 15),
                      label: Text(source.name, maxLines: 1, softWrap: false),
                      selected: activeSource?.id == source.id,
                      onSelected: (_) => _selectSource(source),
                    );
                  },
                ),
              ),
              if (activeSource != null) ...[
                const SizedBox(height: 10),
                FolilumeSpringPressable(
                  pressedScale: 0.982,
                  hoverScale: 1.008,
                  borderRadius: BorderRadius.circular(20),
                  enableHaptics: true,
                  onTap: () => _openSourceHome(activeSource),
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
                              iconForSourceType(activeSource.type),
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
                                  style: Theme.of(context).textTheme.titleSmall
                                      ?.copyWith(fontWeight: FontWeight.w700),
                                ),
                                Text(
                                  '${activeSource.effectiveParentGroup} · ${activeSource.displayDomain}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.bodySmall
                                      ?.copyWith(
                                        color: scheme.onSurfaceVariant,
                                      ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton.tonalIcon(
                            onPressed: () => _openSourceHome(activeSource),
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
    );

    final body = Expanded(
      child: AnimatedSwitcher(
        duration: FolilumeMotion.shortDuration,
        switchInCurve: FolilumeMotion.emphasizedDecelerate,
        switchOutCurve: FolilumeMotion.emphasizedAccelerate,
        child: enabledSources.isEmpty
            ? _DiscoverPrompt(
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
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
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
                globalDefaultUa: globalDefaultUa,
              )
            : _buildSingleSourceBody(
                discover: discover,
                scheme: scheme,
                hPad: hPad,
                activeSource: activeSource,
                globalDefaultUa: globalDefaultUa,
              ),
      ),
    );
    // On short screens the IME can leave less height than the source controls.
    return LayoutBuilder(
      builder: (context, constraints) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: constraints.maxHeight * .85),
            child: SingleChildScrollView(primary: false, child: header),
          ),
          body,
        ],
      ),
    );
  }

  Widget _buildGlobalSearchBody({
    required DiscoverState discover,
    required List<BookSource> presetTargets,
    required ColorScheme scheme,
    required double hPad,
    required bool isDesktop,
    required String globalDefaultUa,
  }) {
    if (discover.globalSections.isEmpty) {
      return _DiscoverPrompt(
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
    final withHits = <SourceSearchSectionState>[];
    final loadingSections = <SourceSearchSectionState>[];
    final emptyOrFailed = <SourceSearchSectionState>[];
    var completed = 0;
    var hits = 0;
    for (final section in discover.globalSections) {
      if (section.isLoading) loadingSections.add(section);
      if (!section.isLoading && !section.cancelled) {
        completed++;
        if (section.results.isEmpty) emptyOrFailed.add(section);
      }
      if (section.results.isNotEmpty) {
        hits += section.results.length;
        withHits.add(section);
      }
    }

    return CustomScrollView(
      key: ValueKey('global_results_${discover.query}'),
      scrollCacheExtent: const ScrollCacheExtent.viewport(1.4),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      physics: const BouncingScrollPhysics(
        parent: AlwaysScrollableScrollPhysics(),
      ),
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 0),
          sliver: SliverToBoxAdapter(
            child:
                // Live concurrent search progress bar
                Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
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
                              discover.wasCancelled
                                  ? Icons.stop_circle_outlined
                                  : Icons.check_circle_outline_rounded,
                              size: 16,
                              color: discover.wasCancelled
                                  ? scheme.onSurfaceVariant
                                  : scheme.primary,
                            ),
                            const SizedBox(width: 6),
                          ],
                          Expanded(
                            child: Text(
                              discover.isLoading
                                  ? '并发检索中（$completed / $total 个书源）· 已发现 $hits 本'
                                  : discover.wasCancelled
                                  ? '已停止检索（已完成 $completed / $total 个书源 · 已发现 $hits 本）'
                                  : '已完成 $total 个书源并发检索 · 共 ${withHits.length} 个书源命中 $hits 本',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.labelMedium
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ),
                          if (discover.isLoading) ...[
                            const SizedBox(width: 8),
                            TextButton(
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                                minimumSize: const Size(0, 28),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: () => ref
                                  .read(discoverProvider.notifier)
                                  .cancelActiveSearch(reason: 'user_stopped'),
                              child: const Text('停止'),
                            ),
                          ],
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
          ),
        ),
        SliverPadding(
          padding: EdgeInsets.symmetric(horizontal: hPad),
          sliver: SliverList.builder(
            itemCount: withHits.length,
            itemBuilder: (_, i) {
              final section = withHits[i];
              return Consumer(
                key: ValueKey(section.source.id),
                builder: (context, ref, _) {
                  final revision = ref.watch(
                    sourceSessionRevisionsProvider.select(
                      (m) => m[section.source.id] ?? 0,
                    ),
                  );
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 14),
                    child: SourceSearchCarouselSection(
                      section: section,
                      downloadingIds: discover.downloadingIds,
                      isDesktop: isDesktop,
                      globalDefaultUserAgent: globalDefaultUa,
                      cookieStore: ref.read(sourceCookieStoreProvider),
                      sessionRevision: revision,
                      onOpenHome: () => _openSourceHome(section.source),
                      onAddToShelf: _downloadBook,
                      onAddToCollection: (entry) =>
                          _downloadBook(entry, askCollection: true),
                    ),
                  );
                },
              );
            },
          ),
        ),
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            hPad,
            0,
            hPad,
            _showFailures && emptyOrFailed.isNotEmpty ? 0 : 36,
          ),
          sliver: SliverToBoxAdapter(
            child: Column(
              children: [
                if (loadingSections.isNotEmpty)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      child: Row(
                        children: [
                          Text(
                            '等待返回 (${loadingSections.length})',
                            style: Theme.of(context).textTheme.labelMedium,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: SizedBox(
                              height: 40,
                              child: ListView.separated(
                                scrollDirection: Axis.horizontal,
                                itemCount: loadingSections.length,
                                separatorBuilder: (_, _) =>
                                    const SizedBox(width: 8),
                                itemBuilder: (_, i) => Chip(
                                  visualDensity: VisualDensity.compact,
                                  label: Text(
                                    loadingSections[i].source.name,
                                    maxLines: 1,
                                    softWrap: false,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                // All done (or manually stopped) with zero hits
                if (!discover.isLoading && withHits.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 36),
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            discover.wasCancelled
                                ? Icons.stop_circle_outlined
                                : Icons.search_off_rounded,
                            size: 40,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(height: 10),
                          Text(
                            discover.wasCancelled
                                ? '已停止搜索「${discover.query}」'
                                : '所选 $total 个预设书源均未搜到「${discover.query}」',
                            textAlign: TextAlign.center,
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                          const SizedBox(height: 12),
                          FilledButton.tonalIcon(
                            onPressed: discover.wasCancelled
                                ? _triggerSearch
                                : _openGlobalPresetPicker,
                            icon: Icon(
                              discover.wasCancelled
                                  ? Icons.refresh_rounded
                                  : Icons.tune_rounded,
                              size: 17,
                            ),
                            label: Text(
                              discover.wasCancelled ? '重新搜索' : '更换或增加预设书源',
                            ),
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
                    child: ListTile(
                      onTap: () =>
                          setState(() => _showFailures = !_showFailures),
                      trailing: Icon(
                        _showFailures ? Icons.expand_less : Icons.expand_more,
                      ),
                      title: Text(
                        '另有 ${emptyOrFailed.length} 个书源无匹配或请求异常',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        if (_showFailures && emptyOrFailed.isNotEmpty)
          SliverPadding(
            padding: EdgeInsets.symmetric(horizontal: hPad),
            sliver: SliverList.builder(
              itemCount: emptyOrFailed.length,
              itemBuilder: (context, i) {
                final s = emptyOrFailed[i];
                return ListTile(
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
                );
              },
            ),
          ),
      ],
    );
  }

  Widget _buildSingleSourceBody({
    required DiscoverState discover,
    required ColorScheme scheme,
    required double hPad,
    required BookSource? activeSource,
    required String globalDefaultUa,
  }) {
    if (discover.isLoading) {
      return _DiscoverPrompt(
        key: const ValueKey('single_loading'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 14),
            TextButton.icon(
              onPressed: () => ref
                  .read(discoverProvider.notifier)
                  .cancelActiveSearch(reason: 'user_stopped'),
              icon: const Icon(Icons.stop_circle_outlined, size: 18),
              label: const Text('停止搜索'),
            ),
          ],
        ),
      );
    }
    if (discover.error != null) {
      return _DiscoverPrompt(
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
      return _DiscoverPrompt(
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
    final sessionRev = activeSource == null
        ? 0
        : ref.watch(
            sourceSessionRevisionsProvider.select(
              (m) => m[activeSource.id] ?? 0,
            ),
          );
    return ListView.separated(
      key: const ValueKey('single_results'),
      scrollCacheExtent: const ScrollCacheExtent.viewport(1.2),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      physics: const BouncingScrollPhysics(
        parent: AlwaysScrollableScrollPhysics(),
      ),
      padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 32),
      itemCount: discover.results.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        final item = discover.results[index];
        final isDownloading = discover.downloadingIds.contains(item.id);
        return RemoteBookCard(
          entry: item,
          isDownloading: isDownloading,
          imageRequest: item.coverUrl == null
              ? null
              : ImageRequestHeaders.resolve(
                  imageUrl: item.coverUrl!,
                  source: activeSource,
                  fallbackSourceId: item.sourceId,
                  globalDefaultUserAgent: globalDefaultUa,
                  cookieStore: ref.read(sourceCookieStoreProvider),
                  sessionRevision: sessionRev,
                ),
          onAddToShelf: () => _downloadBook(item),
          onAddToCollection: () => _downloadBook(item, askCollection: true),
        );
      },
    );
  }
}

class _DiscoverPrompt extends StatelessWidget {
  const _DiscoverPrompt({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      Center(child: SingleChildScrollView(child: child));
}
