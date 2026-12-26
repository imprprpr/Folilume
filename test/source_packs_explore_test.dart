import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/sources/source_import_export.dart';

void main() {
  for (final entry in const [
    ('exports/日漫图源_整理.json', 9),
    ('exports/图源_可用整理.json', 130),
    ('exports/图源_完整848_适配.json', 848),
  ]) {
    test('${entry.$1} has home explore rules', () {
      final raw = File(entry.$1).readAsStringSync();
      final decoded = jsonDecode(raw) as List<dynamic>;
      expect(decoded.length, entry.$2);
      for (final item in decoded) {
        final map = item as Map<String, dynamic>;
        expect((map['exploreUrl'] ?? '').toString().trim(), isNotEmpty);
        final explore = map['ruleExplore'];
        expect(explore, isA<Map>());
        expect(
          ((explore as Map)['bookList'] ?? '').toString().trim(),
          isNotEmpty,
        );
      }
      final previews = SourceImportExport.parseRawPayload(raw);
      expect(previews.length, entry.$2);
    }, skip: !File(entry.$1).existsSync());
  }
}
