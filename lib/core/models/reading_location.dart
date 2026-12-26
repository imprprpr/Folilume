enum LocationKind { text, comic, pdf }

/// Indices are zero-based. Text offsets count UTF-16 units at grapheme boundaries.
/// The legacy chapter/page fields remain available to older builds.
class ReadingLocation {
  const ReadingLocation({
    required this.kind,
    required this.revision,
    this.chapterKey = '',
    this.block = 0,
    this.offset = 0,
    this.context = '',
    this.page = 0,
    this.fraction = 0,
  });
  final LocationKind kind;
  final String revision, chapterKey, context;
  final int block, offset, page;
  final double fraction;
  Map<String, dynamic> toJson() => {
    'v': 1,
    'kind': kind.name,
    'revision': revision,
    if (chapterKey.isNotEmpty) 'chapterKey': chapterKey,
    if (kind == LocationKind.text) ...{
      'block': block,
      'offset': offset,
      'context': context,
    } else ...{
      'page': page,
      'fraction': fraction,
    },
  };
  static ReadingLocation? parse(Object? value) {
    if (value is! Map || value['v'] != 1 || value['revision'] is! String) {
      return null;
    }
    final kind = LocationKind.values
        .where((k) => k.name == value['kind'])
        .firstOrNull;
    if (kind == null) return null;
    for (final name
        in kind == LocationKind.text ? ['block', 'offset'] : ['page']) {
      if (value[name] is! int || value[name] < 0) return null;
    }
    final ratio = value['fraction'] ?? 0;
    if (ratio is! num || !ratio.isFinite) return null;
    return ReadingLocation(
      kind: kind,
      revision: value['revision'],
      chapterKey: value['chapterKey'] is String ? value['chapterKey'] : '',
      block: kind == LocationKind.text ? value['block'] : 0,
      offset: kind == LocationKind.text ? value['offset'] : 0,
      context: value['context'] is String ? value['context'] : '',
      page: kind == LocationKind.text ? 0 : value['page'],
      fraction: ratio.clamp(0, 1).toDouble(),
    );
  }
}
