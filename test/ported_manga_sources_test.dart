import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/sources/source_import_export.dart';

void main() {
  test('Venera/Mihon ported sources import with DM5 cookie', () {
    final raw = File(r'exports/开源解析移植_Venera.json').readAsStringSync();
    final decoded = jsonDecode(raw) as List<dynamic>;
    expect(decoded.length, 3);

    final previews = SourceImportExport.parseRawPayload(raw);
    expect(previews.length, 3);
    expect(previews.every((p) => p.usesScriptEngine), isTrue);

    final dm5 = previews.firstWhere((p) => p.source.name.contains('DM5'));
    expect(dm5.source.cookieHeader, 'isAdult=1');
    expect(dm5.source.ruleJson, contains('chapterfun.ashx'));
    expect(dm5.source.ruleJson, contains('chapterlistload'));
    expect(dm5.source.ruleJson, contains('exploreUrl'));

    final kanman = previews.firstWhere((p) => p.source.name.contains('Kanman'));
    expect(kanman.source.ruleJson, contains('ruleExplore'));
    expect(kanman.source.ruleJson, contains('exploreUrl'));

    for (final item in decoded) {
      final map = item as Map<String, dynamic>;
      expect((map['exploreUrl'] ?? '').toString().trim(), isNotEmpty);
      final rules = jsonEncode([
        map['ruleSearch'],
        map['ruleExplore'],
        map['ruleBookInfo'],
        map['ruleToc'],
        map['ruleContent'],
      ]);
      expect(rules.contains('{{'), isFalse);
      expect(rules.contains('<js>'), isFalse);
      expect(RegExp(r':_[A-Za-z]+\d+_').hasMatch(rules), isFalse);
    }
  }, skip: !File('exports/开源解析移植_Venera.json').existsSync());
}
