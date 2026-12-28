import 'package:material_ui/material_ui.dart';

import '../../core/models/book_source.dart';

/// One scrollable for both group headers and individual rows. ExpansionTile's
/// children would otherwise lay out the entire source pack, even off screen.
class SourceGroupList extends StatefulWidget {
  const SourceGroupList({
    super.key,
    required this.controller,
    required this.groups,
    required this.header,
    required this.row,
    this.emptyGroup,
  });

  final ScrollController controller;
  final Map<String, List<BookSource>> groups;
  final Widget Function(
    String name,
    List<BookSource> sources,
    bool expanded,
    VoidCallback toggle,
  )
  header;
  final Widget Function(BuildContext, BookSource) row;
  final Widget? emptyGroup;

  @override
  State<SourceGroupList> createState() => _SourceGroupListState();
}

class _SourceGroupListState extends State<SourceGroupList> {
  final _expanded = <String, bool>{};

  @override
  Widget build(BuildContext context) {
    final rows = <(String, BookSource?)>[];
    final groups = widget.groups;
    for (final group in groups.entries) {
      final open = _expanded[group.key] ?? (groups.length <= 3 || rows.isEmpty);
      rows.add((group.key, null));
      if (open) {
        for (final source in group.value) {
          rows.add((group.key, source));
        }
      }
    }
    return ListView.builder(
      controller: widget.controller,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      itemCount: rows.length,
      itemBuilder: (context, i) {
        final (name, source) = rows[i];
        final children = groups[name]!;
        if (source != null) {
          return KeyedSubtree(
            key: ValueKey(('source', source.id)),
            child: widget.row(context, source),
          );
        }
        final open = _expanded[name] ?? (groups.length <= 3 || i == 0);
        return Padding(
          key: ValueKey(('group', name)),
          padding: EdgeInsets.only(top: i == 0 ? 0 : 10),
          child: Card(
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                widget.header(
                  name,
                  children,
                  open,
                  () => setState(() => _expanded[name] = !open),
                ),
                if (open && children.isEmpty && widget.emptyGroup != null)
                  widget.emptyGroup!,
              ],
            ),
          ),
        );
      },
    );
  }
}
