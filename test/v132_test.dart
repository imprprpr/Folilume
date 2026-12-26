import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lumina_read/main.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/reader/reflowable_reader_screen.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/parsers/book_content.dart';
import 'package:lumina_read/core/sources/source_import_export.dart';
import 'package:lumina_read/features/reader/widgets/chapter_paginator.dart';

class BookmarkStore extends LibraryStore {
  @override
  Future<List<BookItem>> loadBooks() async => [
    BookItem.fromJson({
      'id': 'book',
      'title': 'Demo',
      'format': 'txt',
      'currentChapterIndex': 7,
      'currentPage': 2,
      'bookmarks': [
        {
          'id': 'mark',
          'chapterIndex': 2,
          'pageIndex': 8,
          'label': 'Here',
          'excerpt': 'Jump',
        },
      ],
    }),
  ];
  @override
  Future<List<String>> loadCollections() async => [];
  @override
  Future<ReaderSettings> loadSettings() async => const ReaderSettings();
}

void main() {
  for (final input in ['文' * 12000 + '终', '   👩🏽‍💻中 á 空格  ' * 90]) {
    testWidgets('paragraph preserves all ${input.length} code units', (
      _,
    ) async {
      final pages = ChapterPaginator.paginate(
        chapter: BookChapter(
          index: 0,
          title: 'test',
          blocks: [ContentBlock(type: ContentBlockType.paragraph, text: input)],
        ),
        maxWidth: input.endsWith('终') ? 340 : 74,
        maxHeight: input.endsWith('终') ? 520 : 95,
        fontSize: 18,
        lineHeight: 1.85,
        useSerifFont: true,
        textDirection: TextDirection.ltr,
      );
      final parts = pages.expand((p) => p.blocks).map((b) => b.text).toList();
      expect(pages.length, greaterThan(40));
      expect(parts.join().length, input.length);
      expect(parts.join(), input);
      expect(
        parts.expand((s) => s.characters),
        orderedEquals(input.characters),
      );
    });
  }

  test('sharing omits local login and nested secrets in both formats', () {
    const s = BookSource(
      id: 'a',
      name: 'A',
      description: '',
      type: BookSourceType.opds,
      baseUrl: 'https://example.org',
      searchUrlTemplate: 'https://example.org?q={query}',
      cookieHeader: 'SECRET1',
      authUsername: 'SECRET2',
      authPassword: 'SECRET3',
      ruleJson: '{"headers":{"Authorization":"SECRET4"}}',
    );
    final compact = SourceImportExport.encodeToCompactPackage([s]);
    for (final raw in [
      utf8.decode(zlib.decode(base64Decode(compact))),
      SourceImportExport.encodeToPrettyJson([s]),
    ]) {
      expect(raw, isNot(contains('SECRET')));
      expect(
        SourceImportExport.parseRawPayload(raw).single.source.baseUrl,
        s.baseUrl,
      );
    }
    expect(s.toJson()['authPassword'], 'SECRET3');
  });

  testWidgets(
    'bookmark list routes to target without overwriting stored position',
    (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [libraryStoreProvider.overrideWithValue(BookmarkStore())],
          child: const LuminaReadApp(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.bookmarks_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Demo · Here'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final reader = tester.widget<ReflowableReaderScreen>(
        find.byType(ReflowableReaderScreen),
      );
      expect(reader.initialChapter, 2);
      expect(reader.initialPage, 8);
      expect(reader.book.currentChapterIndex, 7);
      expect(reader.book.currentPage, 2);
      final resume = ReflowableReaderScreen(book: reader.book);
      expect(resume.initialPage, 1);
      expect(resume.initialChapter, 7);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test('rule sharing keeps selectors but filters credentials and rejects unsafe links and scripts', () {
    const s = BookSource(
      id: 'x',
      name: 'Example',
      description: '',
      type: BookSourceType.legadoJs,
      baseUrl: 'https://example.org',
      searchUrlTemplate: 'https://example.org?q={query}',
      ruleJson: '{"ruleSearch":{"bookList":".book"},"headers":{"Cookie":"PRIVATE","Authorization":"PRIVATE"}}',
    );
    final result = SourceImportExport.encodeToPrettyJson([s]);
    expect(result, contains('.book'));
    expect(result, isNot(contains('PRIVATE')));
    for (final bad in [
      s.copyWith(baseUrl: 'https://example.org?token=PRIVATE'),
      s.copyWith(baseUrl: 'https://name:PRIVATE@example.org'),
      s.copyWith(ruleJson: '{"a":"@js:PRIVATE"}'),
      s.copyWith(ruleJson: 'bad'),
    ]) {
      expect(
        () => SourceImportExport.encodeToCompactPackage([bad]),
        throwsFormatException,
      );
    }
  });
}
