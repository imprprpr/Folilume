import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book_source.dart';
import '../../core/motion/folilume_motion.dart';
import '../../core/sources/image_request_headers.dart';
import '../../core/sources/request_scheduler.dart';
import '../../core/sources/source_auth_policy.dart';
import '../../core/theme/app_theme.dart';
import '../settings/settings_provider.dart';
import 'book_source_detail_screen.dart';
import 'discover_providers.dart';

import 'source_actions.dart';
import 'remote_book_cards.dart';

/// Clean visual browse screen for a single book/manga source (supports Cover Grid & List view).
class SourceHomeScreen extends ConsumerStatefulWidget {
  const SourceHomeScreen({super.key, required this.source});

  final BookSource source;

  @override
  ConsumerState<SourceHomeScreen> createState() => _SourceHomeScreenState();
}

class _SourceHomeScreenState extends ConsumerState<SourceHomeScreen> {
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  List<RemoteBookEntry> _results = const [];
  bool _isLoading = true;
  bool _gridMode = true;
  String? _error;
  String _loadedQuery = '';
  final Set<String> _downloading = <String>{};
  int _loadGeneration = 0;
  RequestToken? _activeLoadToken;

  @override
  void initState() {
    super.initState();
    _gridMode = widget.source.type == BookSourceType.legadoJs;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _load('');
      }
    });
  }

  @override
  void dispose() {
    _activeLoadToken?.cancel(reason: 'leave_source_home');
    _activeLoadToken = null;
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _dismissSearchFocus() {
    _searchFocus.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
  }

  Future<void> _load(String query, {bool showLoading = true}) async {
    final trimmed = query.trim();
    final gen = ++_loadGeneration;
    _activeLoadToken?.cancel(reason: 'superseded');
    final token = RequestToken(timeout: const Duration(seconds: 20));
    _activeLoadToken = token;

    await ref.read(bookSourcesProvider.notifier).ready;
    if (!mounted || gen != _loadGeneration || token.isCancelled) return;

    final liveSource = ref.read(bookSourcesByIdProvider)[widget.source.id];
    if (liveSource == null) {
      setState(() {
        _loadedQuery = trimmed;
        _results = const [];
        _isLoading = false;
        _error = '该书源已删除，无法继续加载';
      });
      return;
    }
    if (!liveSource.enabled) {
      setState(() {
        _loadedQuery = trimmed;
        _results = const [];
        _isLoading = false;
        _error = '该书源已停用，请启用后重试';
      });
      return;
    }

    final svc = ref.read(bookSourceServiceProvider);
    final startEpoch = svc.cookieStore.sessionEpoch(liveSource.id);
    final startAccountKey = SourceAuthPolicy.accountFingerprint(liveSource);

    setState(() {
      _loadedQuery = trimmed;
      if (showLoading) {
        _isLoading = true;
      }
      _error = null;
    });
    try {
      final list = await svc.searchOrBrowse(
        liveSource,
        query: trimmed,
        token: token,
        priority: RequestPriority.interactive,
      );
      if (!mounted || gen != _loadGeneration || token.isCancelled) return;
      final latest = ref.read(bookSourcesByIdProvider)[widget.source.id];
      if (latest == null ||
          !latest.enabled ||
          svc.cookieStore.sessionEpoch(liveSource.id) != startEpoch ||
          SourceAuthPolicy.accountFingerprint(latest) != startAccountKey) {
        setState(() {
          _results = const [];
          _isLoading = false;
        });
        return;
      }
      setState(() {
        _results = list
            .map((e) => e.forEpoch(startEpoch))
            .toList(growable: false);
        _isLoading = false;
      });
    } on RequestCancelledException {
      if (mounted && gen == _loadGeneration) {
        setState(() => _isLoading = false);
      }
      return;
    } catch (e) {
      if (!mounted || gen != _loadGeneration || token.isCancelled) return;
      setState(() {
        _results = const [];
        _isLoading = false;
        _error = '加载失败：$e';
      });
    } finally {
      if (identical(_activeLoadToken, token)) {
        _activeLoadToken = null;
      }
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
      final picked = await showPickCollectionDialog(context, ref);
      if (!mounted) return;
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
    ref.listen<int>(
      sourceSessionRevisionsProvider.select((m) => m[widget.source.id] ?? 0),
      (prev, next) {
        if (prev != null && prev != next) {
          _loadGeneration++;
          _activeLoadToken?.cancel(reason: 'session_changed');
          if (mounted) {
            setState(() {
              _results = const [];
              _isLoading = false;
            });
          }
        }
      },
    );
    ref.listen<BookSource?>(
      bookSourcesByIdProvider.select((m) => m[widget.source.id]),
      (prev, next) {
        final deletedOrDisabled = next == null || !next.enabled;
        final accountChanged =
            prev != null &&
            next != null &&
            SourceAuthPolicy.accountFingerprint(prev) !=
                SourceAuthPolicy.accountFingerprint(next);
        if (deletedOrDisabled || accountChanged) {
          _loadGeneration++;
          _activeLoadToken?.cancel(
            reason: deletedOrDisabled
                ? 'source_unavailable'
                : 'account_changed',
          );
          if (mounted) {
            setState(() {
              _results = const [];
              _isLoading = false;
              if (next == null) {
                _error = '该书源已删除';
              } else if (!next.enabled) {
                _error = '该书源已停用';
              }
            });
          }
        }
      },
    );
    final persistedSource = ref.watch(
      bookSourcesByIdProvider.select((m) => m[widget.source.id]),
    );
    final liveSource = persistedSource ?? widget.source;
    final globalDefaultUa = ref.watch(
      settingsProvider.select((s) => s.defaultUserAgent),
    );
    final sessionRev = ref.watch(
      sourceSessionRevisionsProvider.select((m) => m[liveSource.id] ?? 0),
    );
    ResolvedImageRequest? resolveCover(String? url) {
      if (url == null || url.trim().isEmpty) return null;
      return ImageRequestHeaders.resolve(
        imageUrl: url,
        source: persistedSource,
        fallbackSourceId: liveSource.id,
        globalDefaultUserAgent: globalDefaultUa,
        cookieStore: ref.read(sourceCookieStoreProvider),
        sessionRevision: sessionRev,
      );
    }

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
                iconForSourceType(widget.source.type),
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
            onPressed: () async {
              _dismissSearchFocus();
              await Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      BookSourceDetailScreen(sourceId: widget.source.id),
                ),
              );
              if (mounted) _dismissSearchFocus();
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
              focusNode: _searchFocus,
              textInputAction: TextInputAction.search,
              onTapOutside: (_) => _searchFocus.unfocus(),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) {
                _searchFocus.unfocus();
                _load(_searchController.text);
              },
              decoration: FolilumeTheme.searchPillDecoration(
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
                        onPressed: () {
                          _searchFocus.unfocus();
                          _load(_searchController.text);
                        },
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
              duration: FolilumeMotion.shortDuration,
              switchInCurve: FolilumeMotion.emphasizedDecelerate,
              switchOutCurve: FolilumeMotion.emphasizedAccelerate,
              child: _buildBody(scheme, resolveCover),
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
              duration: FolilumeMotion.shortDuration,
              switchInCurve: FolilumeMotion.emphasizedDecelerate,
              switchOutCurve: FolilumeMotion.emphasizedAccelerate,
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

  Widget _buildBody(
    ColorScheme scheme,
    ResolvedImageRequest? Function(String? url) resolveCover,
  ) {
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
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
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
                  return RemoteBookGridTile(
                    entry: entry,
                    isDownloading: _downloading.contains(entry.id),
                    imageRequest: resolveCover(entry.coverUrl),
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
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              physics: const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
              itemCount: _results.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: (context, index) {
                final entry = _results[index];
                return RemoteBookCard(
                  entry: entry,
                  isDownloading: _downloading.contains(entry.id),
                  imageRequest: resolveCover(entry.coverUrl),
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
