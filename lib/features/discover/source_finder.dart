import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book_source.dart';
import 'discover_providers.dart';

final enabledSourcesProvider = Provider.autoDispose(
  (ref) => ref
      .watch(bookSourcesProvider)
      .where((s) => s.enabled)
      .toList(growable: false),
);

final presetResolutionProvider = Provider.autoDispose((ref) {
  final enabled = ref.watch(enabledSourcesProvider);
  final ids = ref.watch(globalSearchPresetProvider);
  final preset = ref.read(globalSearchPresetProvider.notifier);
  return resolveGlobalSearchTargetsDetailed(
    enabled,
    ids,
    presetConfigured: preset.configured,
    isLoading: preset.isLoading,
    loadFailed: preset.loadFailed,
  );
});

// Only index public metadata. Never include credentials, rules, paths or URL queries.
class SourceListing {
  SourceListing(this.source) {
    final uri = Uri.tryParse(source.baseUrl);
    domain = uri == null || uri.host.isEmpty
        ? ''
        : uri.hasPort
        ? '${uri.host}:${uri.port}'
        : uri.host;
    text = '${source.name}\n${source.effectiveParentGroup}\n$domain'
        .toLowerCase();
  }
  final BookSource source;
  late final String domain;
  late final String text;
}

final sourceListingsProvider = Provider.autoDispose(
  (ref) => ref
      .watch(bookSourcesProvider)
      .map(SourceListing.new)
      .toList(growable: false),
);

class SourceFinder extends ConsumerStatefulWidget {
  const SourceFinder({super.key, required this.openHome});
  final bool openHome;

  @override
  ConsumerState<SourceFinder> createState() => _SourceFinderState();
}

class _SourceFinderState extends ConsumerState<SourceFinder> {
  final _input = TextEditingController();

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final listings = ref.watch(sourceListingsProvider);
    final query = _input.text.trim().toLowerCase();
    final matches = query.isEmpty
        ? listings
        : listings
              .where((item) => item.text.contains(query))
              .toList(growable: false);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: FractionallySizedBox(
        heightFactor: .9,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                controller: _input,
                autofocus: true,
                onChanged: (_) => setState(() {}),
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  labelText: '搜索图源',
                  hintText: '名称、分组或域名',
                  prefixIcon: const Icon(Icons.search_rounded),
                  suffixIcon: _input.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清空筛选',
                          onPressed: () => setState(_input.clear),
                          icon: const Icon(Icons.close_rounded),
                        ),
                ),
              ),
            ),
            Expanded(
              child: matches.isEmpty
                  ? const Center(child: Text('没有匹配的图源'))
                  : ListView.builder(
                      key: ValueKey(query),
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      itemCount: matches.length,
                      itemBuilder: (context, i) {
                        final item = matches[i];
                        final s = item.source;
                        return ListTile(
                          key: ValueKey(s.id),
                          enabled: s.enabled,
                          title: Text(
                            s.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            [
                              s.effectiveParentGroup,
                              if (item.domain.isNotEmpty) item.domain,
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Text(
                            !s.enabled
                                ? '已停用'
                                : widget.openHome
                                ? '进首页'
                                : '选用',
                          ),
                          onTap: s.enabled
                              ? () => Navigator.pop(context, s.id)
                              : null,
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
