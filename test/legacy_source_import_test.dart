import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/source_import_export.dart';

void main() {
  test('legacy flat 图源 rules are normalized into engine rule objects', () {
    const payload = '''
[
  {
    "bookSourceName": "旧版图源",
    "bookSourceUrl": "https://example.org",
    "bookSourceType": "漫画",
    "ruleSearchUrl": "https://example.org/search?keyword=searchKey",
    "ruleSearchList": "class.book-list@li",
    "ruleSearchName": "a@title",
    "ruleSearchAuthor": "a@text",
    "ruleSearchNoteUrl": "a@href",
    "ruleChapterList": ".chapter-list li",
    "ruleChapterName": "a@text",
    "ruleContentUrl": "a@href",
    "ruleBookContent": "img@data-original",
    "enable": true
  }
]
''';
    final previews = SourceImportExport.parseRawPayload(payload);
    expect(previews.length, 1);
    final source = previews.single.source;
    expect(source.type, BookSourceType.legadoJs);
    expect(previews.single.usesScriptEngine, isTrue);

    final rules = jsonDecode(source.ruleJson) as Map<String, dynamic>;
    expect((rules['ruleSearch'] as Map)['bookList'], 'class.book-list@li');
    expect((rules['ruleToc'] as Map)['chapterUrl'], 'a@href');
    expect((rules['ruleContent'] as Map)['content'], 'img@data-original');
    expect(rules['ruleSearchUrl'], 'https://example.org/search?keyword=searchKey');
  });

  test('JSON-body search template does not abort a whole batch import', () {
    const payload = '''
[
  {
    "bookSourceName": "POST 书源",
    "bookSourceUrl": "https://example.org",
    "ruleSearchUrl": "{{\\"key\\": \\"{{key}}\\"}}",
    "ruleSearchList": "li",
    "enable": true
  }
]
''';
    final previews = SourceImportExport.parseRawPayload(payload);
    expect(previews.length, 1);
    expect(previews.single.source.searchUrlTemplate, contains('{{key}}'));
  });
}
