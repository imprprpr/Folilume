/// 兼容旧版「图源 / Legado」书源的扁平字段（ruleSearchList、ruleBookContent 等），
/// 将其归一化为引擎使用的 ruleSearch / ruleBookInfo / ruleToc / ruleContent。
///
/// 原始扁平字段会保留，便于排查和后续兼容。
class LegadoRuleNormalizer {
  const LegadoRuleNormalizer._();

  static Map<String, dynamic> normalize(Map<String, dynamic> raw) {
    final rules = Map<String, dynamic>.from(raw);

    final searchUrl = _first([
      rules['searchUrl'],
      rules['ruleSearchUrl'],
    ]);
    if (searchUrl.isNotEmpty) {
      rules['searchUrl'] = searchUrl;
    }

    if (rules['ruleSearch'] is! Map) {
      final search = <String, String>{
        'bookList': _s(rules['ruleSearchList']),
        'name': _s(rules['ruleSearchName']),
        'author': _s(rules['ruleSearchAuthor']),
        'coverUrl': _s(rules['ruleSearchCoverUrl']),
        'bookUrl': _s(rules['ruleSearchNoteUrl']),
        'kind': _s(rules['ruleSearchKind']),
        'lastChapter': _s(rules['ruleSearchLastChapter']),
        'intro': _s(rules['ruleSearchIntroduce']),
      };
      _putIfAny(rules, 'ruleSearch', search);
    }

    if (rules['ruleBookInfo'] is! Map) {
      final info = <String, String>{
        'name': _s(rules['ruleBookName']),
        'author': _s(rules['ruleBookAuthor']),
        'coverUrl': _s(rules['ruleCoverUrl']),
        'intro': _s(rules['ruleIntroduce']),
        'kind': _s(rules['ruleBookKind']),
        'lastChapter': _s(rules['ruleBookLastChapter']),
      };
      _putIfAny(rules, 'ruleBookInfo', info);
    }

    if (rules['ruleToc'] is! Map) {
      final chapterUrl = _first([
        rules['ruleChapterUrl'],
        // 这一批「图源」书源常把章节链接规则放在 ruleContentUrl。
        rules['ruleContentUrl'],
      ]);
      final toc = <String, String>{
        'chapterList': _s(rules['ruleChapterList']),
        'chapterName': _s(rules['ruleChapterName']),
        'chapterUrl': chapterUrl,
        'nextTocUrl': _s(rules['ruleChapterUrlNext']),
      };
      _putIfAny(rules, 'ruleToc', toc);
    }

    if (rules['ruleContent'] is! Map) {
      final content = <String, String>{
        'content': _s(rules['ruleBookContent']),
        'nextContentUrl': _s(rules['ruleContentUrlNext']),
      };
      _putIfAny(rules, 'ruleContent', content);
    }

    return rules;
  }

  static String _s(dynamic value) => value?.toString().trim() ?? '';

  static String _first(List<dynamic> values) {
    for (final value in values) {
      final text = _s(value);
      if (text.isNotEmpty) return text;
    }
    return '';
  }

  static void _putIfAny(
    Map<String, dynamic> rules,
    String key,
    Map<String, String> values,
  ) {
    final filtered = <String, String>{};
    values.forEach((field, value) {
      if (value.isNotEmpty) filtered[field] = value;
    });
    if (filtered.isNotEmpty) {
      rules[key] = filtered;
    }
  }
}
