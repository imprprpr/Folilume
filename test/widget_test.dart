import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/motion/folilume_motion.dart';
import 'package:lumina_read/core/parsers/book_content.dart';
import 'package:lumina_read/core/parsers/comic_parser.dart';
import 'package:lumina_read/core/parsers/document_parsers.dart';
import 'package:lumina_read/core/parsers/epub_parser.dart';
import 'package:lumina_read/core/parsers/media_format_utils.dart';
import 'package:lumina_read/core/parsers/mobi_azw_parser.dart';
import 'package:lumina_read/core/parsers/txt_fb2_parser.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/source_import_export.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/theme/paper_theme.dart';
import 'package:lumina_read/core/theme/wallpaper_theme_extractor.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/reader/widgets/chapter_paginator.dart';
import 'package:lumina_read/main.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _InMemoryBookStore extends LibraryStore {
  _InMemoryBookStore(this.books);

  final List<BookItem> books;

  @override
  Future<ReaderSettings> loadSettings() async => const ReaderSettings();

  @override
  Future<void> saveSettings(ReaderSettings settings) async {}

  @override
  Future<List<BookItem>> loadBooks() async => books;

  @override
  Future<void> saveBooks(List<BookItem> next) async {}

  @override
  Future<List<BookSource>> loadBookSources() async => const [];

  @override
  Future<void> saveBookSources(List<BookSource> sources) async {}

  @override
  Future<List<String>> loadParentGroups() async => const [];

  @override
  Future<void> saveParentGroups(List<String> groups) async {}
}

Uint8List _buildSampleEpub() {
  final archive = Archive();
  void addText(String name, String text) {
    final data = utf8.encode(text);
    archive.addFile(ArchiveFile(name, data.length, data));
  }

  addText('META-INF/container.xml', '''
<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>
''');

  addText('OEBPS/content.opf', '''
<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>克莱因壶测试版</dc:title>
    <dc:creator>冈岛二人</dc:creator>
  </metadata>
  <manifest>
    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
  </spine>
</package>
''');

  addText('OEBPS/ch1.xhtml', '''
<html xmlns="http://www.w3.org/1999/xhtml">
<body>
  <h1>第一章 虚拟现实</h1>
  <p>在三维空间里看起来有内外之分，但在拓扑学上只有一个面。</p>
</body>
</html>
''');

  return Uint8List.fromList(ZipEncoder().encode(archive));
}

void main() {
  test('EpubParser parses synthetic EPUB title, author and chapter blocks', () {
    final bytes = _buildSampleEpub();
    final parsed = EpubParser.parse(bytes, fallbackTitle: 'fallback');
    expect(parsed.title, '克莱因壶测试版');
    expect(parsed.author, '冈岛二人');
    expect(parsed.chapters.length, 1);
    expect(parsed.chapters.first.title, '第一章 虚拟现实');
    expect(parsed.chapters.first.blocks.length, 2);
  });

  test('EpubParser reads provided EPUB or portable fixture', () {
    final file = Platform.environment['LUMINA_TEST_EPUB'];
    final bytes = file == null
        ? _buildSampleEpub()
        : File(file).readAsBytesSync();
    final parsed = EpubParser.parse(bytes, fallbackTitle: 'Sample');
    expect(parsed.title.isNotEmpty, isTrue);
    expect(parsed.chapters.isNotEmpty, isTrue);
    expect(parsed.chapters.any((c) => c.blocks.isNotEmpty), isTrue);
  });

  test('TxtParser splits Chinese chapters cleanly', () {
    const sample = '''
序章 开始
这是序章正文第一段。

第一章 奇点
这是第一章第一段。
这是第一章第二段。

第二章 归途
这是第二章正文。
''';
    final parsed = TxtParser.parse(
      Uint8List.fromList(utf8.encode(sample)),
      fallbackTitle: '测试小说',
    );
    expect(parsed.chapters.length, 3);
    expect(parsed.chapters[1].title, '第一章 奇点');
  });

  test('ComicArchiveBook naturalCompare sorts page numbers intuitively', () {
    final pages = ['ch1/page10.jpg', 'ch1/page2.jpg', 'ch1/page1.jpg'];
    pages.sort(ComicArchiveBook.naturalCompare);
    expect(pages, ['ch1/page1.jpg', 'ch1/page2.jpg', 'ch1/page10.jpg']);
  });

  test(
    'PaperPreset provides all 7 presets including kraft paper and OLED black',
    () {
      expect(PaperPreset.presets.length, 7);
      expect(PaperPreset.fromId('kraft').hasKraftFibers, isTrue);
      expect(PaperPreset.fromId('oled').isDark, isTrue);
    },
  );

  test(
    'BookSourceService parses OPDS XML, Gutendex JSON and custom JSON rules',
    () {
      const opdsSource = BookSource(
        id: 'opds_1',
        name: 'Test OPDS',
        description: 'test',
        type: BookSourceType.opds,
        baseUrl: 'https://example.org/opds',
        searchUrlTemplate: 'https://example.org/opds?q={query}',
        parentGroup: '我的OPDS父书源',
      );
      const sampleOpds = '''
<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <id>urn:uuid:123</id>
    <title>Sherlock Holmes</title>
    <author><name>Arthur Conan Doyle</name></author>
    <summary>Detective classic</summary>
    <link rel="http://opds-spec.org/image" href="/covers/holmes.jpg" type="image/jpeg"/>
    <link rel="http://opds-spec.org/acquisition" href="/books/holmes.epub" type="application/epub+zip"/>
  </entry>
</feed>
''';
      final opdsResults = BookSourceService.parseOpdsXml(
        sampleOpds,
        opdsSource,
        baseUri: Uri.parse('https://example.org/opds'),
      );
      expect(opdsResults.length, 1);
      expect(opdsResults.first.title, 'Sherlock Holmes');
      expect(
        opdsResults.first.downloadUrl,
        'https://example.org/books/holmes.epub',
      );

      final customSource = const BookSource(
        id: 'c1',
        name: 'My Calibre JSON',
        description: 'test',
        type: BookSourceType.customJson,
        baseUrl: 'https://my.lib/api/books',
        searchUrlTemplate: 'https://my.lib/api/books?q={query}',
        listPath: 'data.items',
        titleKey: 'meta.title',
        authorKey: 'meta.author',
        downloadUrlKey: 'files.epub',
      );
      const sampleCustom = '''
{
  "data": {
    "items": [
      {
        "meta": {"title": "银河铁道之夜", "author": "宫泽贤治"},
        "files": {"epub": "/dl/night.epub"}
      }
    ]
  }
}
''';
      final customResults = BookSourceService.parseCustomJson(
        sampleCustom,
        customSource,
        baseUri: Uri.parse('https://my.lib/api/books'),
      );
      expect(customResults.length, 1);
      expect(customResults.first.title, '银河铁道之夜');
      expect(customResults.first.downloadUrl, 'https://my.lib/dl/night.epub');
    },
  );

  test('SourceImportExport round-trips Base64+Zlib packages with custom parentGroup', () {
    const sampleSources = [
      BookSource(
        id: 's1',
        name: 'Kavita 轻小说',
        description: 'self-hosted',
        type: BookSourceType.opds,
        baseUrl: 'http://192.168.1.2:5000/opds/catalog',
        searchUrlTemplate: 'http://192.168.1.2:5000/opds/search?query={query}',
        parentGroup: '自建书库',
      ),
      BookSource(
        id: 's2',
        name: 'Komga 漫画',
        description: 'self-hosted',
        type: BookSourceType.opds,
        baseUrl: 'http://192.168.1.2:8080/opds/v1.2/catalog',
        searchUrlTemplate: 'http://192.168.1.2:8080/opds/v1.2/search?q={query}',
        parentGroup: '自建书库',
      ),
    ];
    final compact = SourceImportExport.encodeToCompactPackage(sampleSources);
    final decoded = SourceImportExport.parseRawPayload(
      compact,
      overrideParentGroup: '自定义父书源A',
    );
    expect(decoded.length, 2);
    expect(decoded.every((p) => !p.hasUnsupportedScriptRules), isTrue);
    expect(decoded.every((p) => p.source.parentGroup == '自定义父书源A'), isTrue);

    const legacyJson = '''
[
  {
    "bookSourceName": "Legacy Demo",
    "bookSourceUrl": "https://example.org",
    "bookSourceGroup": "漫画",
    "ruleBookContent": "@js: org.jsoup.Jsoup.parse(result)"
  }
]
''';
    final legacyDecoded = SourceImportExport.parseRawPayload(legacyJson);
    expect(legacyDecoded.length, 1);
    expect(legacyDecoded.first.hasUnsupportedScriptRules, isFalse);
    expect(legacyDecoded.first.usesScriptEngine, isTrue);
    expect(legacyDecoded.first.source.type, BookSourceType.legadoJs);
    expect(
      legacyDecoded.first.source.ruleJson,
      contains('org.jsoup.Jsoup.parse'),
    );
    expect(legacyDecoded.first.source.name, 'Legacy Demo');
  });

  testWidgets(
    'ChapterPaginator splits long chapter cleanly into multiple pages',
    (tester) async {
      final longChapter = BookChapter(
        index: 0,
        title: '测试长章节',
        blocks: List.generate(
          18,
          (i) => ContentBlock(
            type: ContentBlockType.paragraph,
            text:
                '这是第 ${i + 1} 段用于验证精确行级分页算法的测试正文，确保在仿真翻页与平滑翻页模式下不发生文字截断或溢出。' *
                3,
          ),
        ),
      );
      final pages = ChapterPaginator.paginate(
        chapter: longChapter,
        maxWidth: 340,
        maxHeight: 520,
        fontSize: 18,
        lineHeight: 1.85,
        useSerifFont: true,
        textDirection: TextDirection.ltr,
      );
      expect(pages.length, greaterThan(2));
      expect(pages.first.isFirstPageOfChapter, isTrue);
    },
  );

  testWidgets(
    'FolilumeApp renders bookshelf and discover navigation cleanly',
    (tester) async {
      await tester.pumpWidget(const ProviderScope(child: FolilumeApp()));
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.widget<MaterialApp>(find.byType(MaterialApp)).title, 'Folilume');
      expect(find.text('导入书籍'), findsOneWidget);
      expect(find.text('发现'), findsOneWidget);
      expect(PageTurnMode.values.length, 3);
    },
  );

  test('New novel parsers handle MOBI PalmDOC LZ77, DOCX, Markdown, HTML & RTF', () {
    // 1. PalmDOC LZ77 decompression (literal + space-packed 0xC0..0xFF + back-ref)
    final compressed = Uint8List.fromList([
      0x41, 0x42, 0x43, // "ABC"
      0xC0 | 0x44, // " D"
    ]);
    expect(utf8.decode(MobiAzwParser.decompressPalmDoc(compressed)), 'ABC D');

    // 2. DOCX synthetic archive
    final docxArchive = Archive();
    void addXml(String name, String xml) {
      final bytes = utf8.encode(xml);
      docxArchive.addFile(ArchiveFile(name, bytes.length, bytes));
    }

    addXml('docProps/core.xml', '''
<?xml version="1.0" encoding="UTF-8"?>
<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <dc:title>星海漫游</dc:title>
  <dc:creator>林舟</dc:creator>
</cp:coreProperties>
''');
    addXml('word/document.xml', '''
<?xml version="1.0" encoding="UTF-8"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
  <w:body>
    <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>第一章 启航</w:t></w:r></w:p>
    <w:p><w:r><w:t>飞船驶入星门。</w:t></w:r></w:p>
  </w:body>
</w:document>
''');
    final docxBytes = Uint8List.fromList(ZipEncoder().encode(docxArchive));
    final parsedDocx = DocxParser.parse(docxBytes, fallbackTitle: 'fallback');
    expect(parsedDocx.title, '星海漫游');
    expect(parsedDocx.author, '林舟');
    expect(parsedDocx.chapters.first.title, '第一章 启航');

    // 3. Markdown parser
    const mdSample =
        '# 轻小说卷一\n\n## 第一章 黎明\n\n**加粗**与正文。\n\n## 第二章 黄昏\n\n第二章正文。\n';
    final parsedMd = MarkdownParser.parse(
      Uint8List.fromList(utf8.encode(mdSample)),
      fallbackTitle: 'md',
    );
    expect(parsedMd.title, '轻小说卷一');
    expect(parsedMd.chapters.length, 2);
    expect(parsedMd.chapters[1].title, '第二章 黄昏');

    // 4. HTML novel parser
    const htmlSample =
        '<html><head><title>网页小说</title><meta name="author" content="测试作者"/></head><body><h1>序幕</h1><p>第一段正文。</p></body></html>';
    final parsedHtml = HtmlNovelParser.parse(
      Uint8List.fromList(utf8.encode(htmlSample)),
      fallbackTitle: 'html',
    );
    expect(parsedHtml.title, '网页小说');
    expect(parsedHtml.author, '测试作者');

    // 5. RTF Unicode parser
    const rtfSample =
        r'{\rtf1\ansi {\fonttbl Arial;} \u20320?\u22909?\par Hello}';
    final rtfPlain = RtfParser.extractPlainText(
      Uint8List.fromList(latin1.encode(rtfSample)),
    );
    expect(rtfPlain, contains('你好'));
    expect(rtfPlain, contains('Hello'));
  });

  test('MediaFormatUtils detects GIF/WebP/APNG animations & ComicArchiveBook parses CBT tar', () {
    // GIF89a magic
    final gif = Uint8List.fromList([
      0x47,
      0x49,
      0x46,
      0x38,
      0x39,
      0x61,
      1,
      0,
      1,
      0,
      0,
      0,
      0,
    ]);
    expect(MediaFormatUtils.isLikelyImageBytes(gif), isTrue);
    expect(MediaFormatUtils.isAnimatedImageBytes(gif), isTrue);

    // Animated WebP (VP8X with animation flag 0x02)
    final animWebp = Uint8List.fromList([
      0x52,
      0x49,
      0x46,
      0x46,
      0,
      0,
      0,
      0,
      0x57,
      0x45,
      0x42,
      0x50,
      0x56,
      0x50,
      0x38,
      0x58,
      10,
      0,
      0,
      0,
      0x02,
      0,
      0,
      0,
    ]);
    expect(MediaFormatUtils.isAnimatedImageBytes(animWebp), isTrue);

    // APNG (PNG signature + acTL chunk)
    final apng = Uint8List.fromList([
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
      0, 0, 0, 8, // chunk length 8
      0x61, 0x63, 0x54, 0x4C, // acTL
      0, 0, 0, 2, 0, 0, 0, 0,
      0, 0, 0, 0, // crc
    ]);
    expect(MediaFormatUtils.isAnimatedImageBytes(apng), isTrue);

    // Standalone GIF directly opens in ComicArchiveBook
    final singleGif = ComicArchiveBook.parse(gif, fallbackTitle: '测试动图');
    expect(singleGif.pageCount, 1);
    expect(singleGif.isPageAnimated(0), isTrue);

    // CBT (TAR archive) parses cleanly
    final tarArchive = Archive()
      ..addFile(ArchiveFile('01.gif', gif.length, gif));
    final tarBytes = Uint8List.fromList(TarEncoder().encode(tarArchive));
    final parsedTar = ComicArchiveBook.parse(tarBytes, fallbackTitle: 'TAR漫画');
    expect(parsedTar.pageCount, 1);
    expect(parsedTar.isPageAnimated(0), isTrue);

    // Compound extension mapping
    expect(BookFormat.fromFilename('novel.fb2.zip'), BookFormat.fb2);
    expect(BookFormat.fromFilename('comic.tar.gz'), BookFormat.cbt);
    expect(BookFormat.fromFilename('book.azw3'), BookFormat.mobi);
    expect(BookFormat.fromFilename('anim.webp'), BookFormat.animatedMedia);
  });

  test(
    'resolveGlobalSearchTargets honors saved presets and falls back cleanly',
    () {
      final sources = List.generate(
        7,
        (i) => BookSource(
          id: 'src_$i',
          name: '书源 $i',
          description: '',
          type: BookSourceType.opds,
          baseUrl: 'https://s$i.example.org',
          searchUrlTemplate: 'https://s$i.example.org?q={query}',
        ),
      );
      // Default fallback picks first 5 enabled sources
      expect(resolveGlobalSearchTargets(sources, const {}).length, 5);
      // Explicit preset returns exact subset
      final picked = resolveGlobalSearchTargets(sources, const {
        'src_2',
        'src_6',
      });
      expect(picked.map((s) => s.id).toList(), ['src_2', 'src_6']);
    },
  );

  testWidgets(
    'FolilumeSegmentedControl never wraps or overflows on narrow 320px phone',
    (tester) async {
      PageTurnMode mode = PageTurnMode.curl;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 300,
                child: FolilumeSegmentedControl<PageTurnMode>(
                  options: const [
                    FolilumeSegmentOption(
                      value: PageTurnMode.curl,
                      icon: Icons.auto_stories_outlined,
                      label: '仿真翻页',
                    ),
                    FolilumeSegmentOption(
                      value: PageTurnMode.slide,
                      icon: Icons.swipe_left_outlined,
                      label: '平滑翻页',
                    ),
                    FolilumeSegmentOption(
                      value: PageTurnMode.scroll,
                      icon: Icons.swap_vert_rounded,
                      label: '直屏滚动',
                    ),
                  ],
                  selected: mode,
                  onChanged: (v) => mode = v,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('仿真翻页'), findsOneWidget);
      expect(find.text('平滑翻页'), findsOneWidget);
      expect(find.text('直屏滚动'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'WallpaperThemeExtractor extracts dominant anime hues & palette cleanly',
    () {
      Uint8List solidRgba(int r, int g, int b, {int count = 64}) {
        final out = Uint8List(count * 4);
        for (int i = 0; i < count; i++) {
          out[i * 4] = r;
          out[i * 4 + 1] = g;
          out[i * 4 + 2] = b;
          out[i * 4 + 3] = 255;
        }
        return out;
      }

      // 1. Sakura pink anime wallpaper -> extracts pink/rose hue (~330-355 deg)
      final pinkRes = WallpaperThemeExtractor.extractFromRgba(
        solidRgba(245, 118, 168),
        width: 8,
        height: 8,
      );
      final pinkHue = HSLColor.fromColor(pinkRes.seedColor).hue;
      expect(pinkHue > 315 || pinkHue < 20, isTrue);

      // 2. Sky blue anime wallpaper -> extracts blue hue (~190-235 deg)
      final blueRes = WallpaperThemeExtractor.extractFromRgba(
        solidRgba(56, 152, 240),
        width: 8,
        height: 8,
      );
      final blueHue = HSLColor.fromColor(blueRes.seedColor).hue;
      expect(blueHue, inInclusiveRange(190, 235));

      // 3. Multi-tone illustration (pink hair + cyan sky) yields >= 2 distinct palette swatches
      final mixed = Uint8List(100 * 4);
      for (int i = 0; i < 65; i++) {
        mixed[i * 4] = 240;
        mixed[i * 4 + 1] = 100;
        mixed[i * 4 + 2] = 160;
        mixed[i * 4 + 3] = 255;
      }
      for (int i = 65; i < 100; i++) {
        mixed[i * 4] = 48;
        mixed[i * 4 + 1] = 188;
        mixed[i * 4 + 2] = 228;
        mixed[i * 4 + 3] = 255;
      }
      final mixedRes = WallpaperThemeExtractor.extractFromRgba(
        mixed,
        width: 10,
        height: 10,
      );
      expect(mixedRes.palette.length, greaterThanOrEqualTo(2));

      // 4. ReaderSettings wallpaper JSON round-trip
      final settings = ReaderSettings(
        customBackgroundPath: '/vault/bg_1.jpg',
        customAccentColorValue: pinkRes.seedColor.toARGB32(),
        wallpaperPalette: mixedRes.palette.map((c) => c.toARGB32()).toList(),
        backgroundOpacity: 0.55,
        backgroundBlur: 4.0,
        autoThemeFromWallpaper: true,
      );
      final restored = ReaderSettings.fromJson(settings.toJson());
      expect(restored.customBackgroundPath, '/vault/bg_1.jpg');
      expect(restored.customAccentColorValue, pinkRes.seedColor.toARGB32());
      expect(restored.wallpaperPalette.length, mixedRes.palette.length);
      expect(restored.backgroundOpacity, 0.55);
      expect(restored.backgroundBlur, 4.0);
    },
  );

  testWidgets(
    'focusing bookshelf or comic search bar then entering and exiting manga never re-focuses search IME',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final manga = BookItem(
        id: 'manga_focus_test',
        title: '测试漫画作品',
        author: '测试作者',
        filePath: '',
        fileHash: 'hash_focus_test',
        fileSize: 0,
        accentColorValue: 0xFF6750A4,
        format: BookFormat.onlineManga,
        addedAt: DateTime(2026, 12, 26),
        sourceId: 'src_missing_ok',
        sourceName: '测试图源',
        remoteBookUrl: 'https://manga.example.test/book/1',
      );
      final store = _InMemoryBookStore([manga]);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
          child: const FolilumeApp(),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Tap bookshelf search field -> verify it receives focus
      final shelfFieldFinder = find.byType(TextField).first;
      await tester.tap(shelfFieldFinder);
      await tester.pump();
      final shelfFocus = tester.widget<TextField>(shelfFieldFinder).focusNode!;
      expect(shelfFocus.hasFocus, isTrue);

      // 2. Tap manga card to enter reader -> search bar must unfocus immediately
      await tester.tap(find.text('测试漫画作品').first);
      await tester.pumpAndSettle();
      expect(shelfFocus.hasFocus, isFalse);

      // 3. Exit reader back to bookshelf -> search bar MUST NOT regain focus
      final nav = tester.state<NavigatorState>(find.byType(Navigator));
      nav.pop();
      await tester.pumpAndSettle();
      expect(shelfFocus.hasFocus, isFalse);
      expect(FocusManager.instance.primaryFocus, isNot(shelfFocus));

      // 4. Switch to 漫画 tab -> uses a separate FocusNode & also stays unfocused on exit
      await tester.tap(find.text('漫画'));
      await tester.pumpAndSettle();
      final comicFieldFinder = find.byType(TextField).first;
      final comicFocus = tester.widget<TextField>(comicFieldFinder).focusNode!;
      expect(identical(shelfFocus, comicFocus), isFalse);

      await tester.tap(comicFieldFinder);
      await tester.pump();
      expect(comicFocus.hasFocus, isTrue);

      await tester.tap(find.text('测试漫画作品').first);
      await tester.pumpAndSettle();
      expect(comicFocus.hasFocus, isFalse);

      nav.pop();
      await tester.pumpAndSettle();
      expect(comicFocus.hasFocus, isFalse);
      expect(shelfFocus.hasFocus, isFalse);
      expect(tester.takeException(), isNull);
    },
  );
}
