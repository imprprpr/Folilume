import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/parsers/book_content.dart';
import 'package:lumina_read/core/parsers/document_parsers.dart';
import 'package:lumina_read/core/parsers/epub_parser.dart';
import 'package:lumina_read/core/parsers/media_format_utils.dart';
import 'package:lumina_read/core/parsers/mobi_azw_parser.dart';
import 'package:lumina_read/core/parsers/txt_fb2_parser.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/reader/reflowable_reader_screen.dart';
import 'package:lumina_read/features/reader/widgets/chapter_paginator.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Builds a minimal valid RGB PNG of the exact requested [width] x [height].
Uint8List _makePng(int width, int height) {
  final rawScanlines = BytesBuilder();
  for (var y = 0; y < height; y++) {
    rawScanlines.addByte(0); // filter type 0 (None)
    for (var x = 0; x < width; x++) {
      rawScanlines.add(const [0x64, 0x95, 0xED]);
    }
  }
  final compressed = ZLibEncoder().encode(rawScanlines.toBytes());

  Uint8List chunk(String type, List<int> data) {
    final typeBytes = ascii.encode(type);
    final payload = BytesBuilder()
      ..add(typeBytes)
      ..add(data);
    final crc = getCrc32(payload.toBytes());
    final out = BytesBuilder();
    final len = ByteData(4)..setUint32(0, data.length, Endian.big);
    out.add(len.buffer.asUint8List());
    out.add(typeBytes);
    out.add(data);
    final crcBytes = ByteData(4)..setUint32(0, crc, Endian.big);
    out.add(crcBytes.buffer.asUint8List());
    return out.toBytes();
  }

  final ihdr = ByteData(13)
    ..setUint32(0, width, Endian.big)
    ..setUint32(4, height, Endian.big)
    ..setUint8(8, 8) // bit depth
    ..setUint8(9, 2) // color type RGB
    ..setUint8(10, 0)
    ..setUint8(11, 0)
    ..setUint8(12, 0);

  final png = BytesBuilder()
    ..add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    ..add(chunk('IHDR', ihdr.buffer.asUint8List()))
    ..add(chunk('IDAT', compressed))
    ..add(chunk('IEND', const []));
  return png.toBytes();
}

Uint8List _buildLightNovelEpub({
  required Uint8List portraitPlate,
  required Uint8List wideSpread,
  required Uint8List inlineArt,
}) {
  final archive = Archive();
  void addText(String path, String content) {
    final data = utf8.encode(content);
    archive.addFile(ArchiveFile(path, data.length, data));
  }

  void addBytes(String path, Uint8List data) {
    archive.addFile(ArchiveFile(path, data.length, data));
  }

  addText('mimetype', 'application/epub+zip');
  addText('META-INF/container.xml', '''
<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>
''');
  addText('OEBPS/content.opf', '''
<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>异世界轻小说测试卷</dc:title>
    <dc:creator>轻小说作者</dc:creator>
  </metadata>
  <manifest>
    <item id="p1" href="Text/insert.xhtml" media-type="application/xhtml+xml"/>
    <item id="c1" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="img1" href="Images/plate.png" media-type="image/png" properties="cover-image"/>
    <item id="img2" href="Images/spread.png" media-type="image/png"/>
    <item id="img3" href="Images/nested.png" media-type="image/png"/>
  </manifest>
  <spine>
    <itemref idref="p1"/>
    <itemref idref="c1"/>
  </spine>
</package>
''');
  addText('OEBPS/Text/insert.xhtml', '''
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:xlink="http://www.w3.org/1999/xlink">
<body>
  <svg viewBox="0 0 600 900"><image xlink:href="../Images/plate.png"/></svg>
</body>
</html>
''');
  addText('OEBPS/Text/ch1.xhtml', '''
<html xmlns="http://www.w3.org/1999/xhtml">
<body>
  <h1>第一话 相遇</h1>
  <p>　　少女咏唱着<ruby>星辰魔法<rp>(</rp><rt>アストラル</rt><rp>)</rp></ruby>，微风拂过学院屋顶。</p>
  <p>◇ ◇ ◇</p>
  <div class="illust"><a href="#zoom"><img src="../Images/nested.png" alt="001.png"/></a></div>
  <figure>
    <img src="../Images/spread.png" alt="spread.png"/>
    <figcaption>双页彩插 · 黄昏的钟楼</figcaption>
  </figure>
</body>
</html>
''');
  addBytes('OEBPS/Images/plate.png', portraitPlate);
  addBytes('OEBPS/Images/spread.png', wideSpread);
  addBytes('OEBPS/Images/nested.png', inlineArt);

  return Uint8List.fromList(ZipEncoder().encode(archive));
}

/// Builds a minimal valid uncompressed PalmDOC MOBI/KF8 binary with an embedded
/// image record referenced via `kindle:embed:0001`.
Uint8List _buildMinimalMobiWithImage(Uint8List pngBytes) {
  final html = utf8.encode('''
<html><body>
  <h1>第一章 启程</h1>
  <p>　　少年拾起了<ruby>魔导书<rp>(</rp><rt>グリモワール</rt><rp>)</rp></ruby>。</p>
  <div><a href="#"><img src="kindle:embed:0001?mime=image/png" alt="卷首彩插"/></a></div>
  <p>* * *</p>
  <p>故事由此开始。</p>
</body></html>
''');

  // Record 0: 16-byte PalmDOC + 232-byte MOBI header = 248 bytes
  final rec0 = Uint8List(248);
  final r0 = ByteData.sublistView(rec0);
  r0.setUint16(0, 1, Endian.big); // uncompressed
  r0.setUint32(4, html.length, Endian.big);
  r0.setUint16(8, 1, Endian.big); // 1 text record
  r0.setUint16(10, 4096, Endian.big);
  r0.setUint16(12, 0, Endian.big); // no DRM
  // "MOBI" magic at 16..19
  rec0.setRange(16, 20, ascii.encode('MOBI'));
  r0.setUint32(20, 232, Endian.big); // MOBI header length
  r0.setUint32(28, 65001, Endian.big); // UTF-8
  r0.setUint32(108, 2, Endian.big); // firstImageIndex = record 2

  final records = <Uint8List>[rec0, Uint8List.fromList(html), pngBytes];
  final headerSize = 78 + records.length * 8 + 2;
  final out = BytesBuilder();

  final pdb = Uint8List(78);
  pdb.setRange(0, 10, ascii.encode('LightNovel'));
  ByteData.sublistView(pdb).setUint16(76, records.length, Endian.big);
  out.add(pdb);

  var offset = headerSize;
  for (var i = 0; i < records.length; i++) {
    final entry = Uint8List(8);
    ByteData.sublistView(entry).setUint32(0, offset, Endian.big);
    out.add(entry);
    offset += records[i].length;
  }
  out.add(const [0, 0]);
  for (final r in records) {
    out.add(r);
  }
  return out.toBytes();
}

class _ReaderMemoryStore extends LibraryStore {
  @override
  Future<List<BookItem>> loadBooks() async => const [];
  @override
  Future<void> saveBooks(List<BookItem> books) async {}
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  final portraitPng = _makePng(300, 450);
  final widePng = _makePng(400, 200);
  final smallPng = _makePng(80, 80);

  group('Image aspect probing & caption sanitization', () {
    test('probes PNG dimensions accurately and classifies plate/spread/ornament', () {
      expect(
        MediaFormatUtils.probeImageSize(portraitPng),
        (width: 300, height: 450),
      );
      expect(
        MediaFormatUtils.probeImageSize(widePng),
        (width: 400, height: 200),
      );

      final plate = ContentBlock.illustration(bytes: portraitPng, caption: '001.png');
      expect(plate.isBookPlate, isTrue);
      expect(plate.isWideSpread, isFalse);
      expect(plate.caption, isNull); // raw filename filtered out

      final spread = ContentBlock.illustration(
        bytes: widePng,
        caption: '双页彩插 · 黄昏的钟楼',
      );
      expect(spread.isWideSpread, isTrue);
      expect(spread.caption, '双页彩插 · 黄昏的钟楼');

      final ornament = ContentBlock.illustration(bytes: smallPng);
      expect(ornament.isSmallOrnament, isTrue);
      expect(ornament.isBookPlate, isFalse);
    });
  });

  group('Multi-format light-novel illustration extraction & typography', () {
    test('EPUB extracts SVG full-page plates, nested <a><img>, figure captions, ruby & dividers', () {
      final epubBytes = _buildLightNovelEpub(
        portraitPlate: portraitPng,
        wideSpread: widePng,
        inlineArt: smallPng,
      );
      final book = EpubParser.parse(epubBytes, fallbackTitle: 'fallback');
      expect(book.title, '异世界轻小说测试卷');
      expect(book.chapters.length, 2);

      // Chapter 0: SVG full-page color insert
      final insertChap = book.chapters[0];
      expect(insertChap.isIllustrationOnly, isTrue);
      expect(insertChap.title, '封面 / 彩插');
      expect(insertChap.blocks.single.isBookPlate, isTrue);
      expect(insertChap.blocks.single.imageWidth, 300);

      // Chapter 1: Ruby, stripped double-indent, divider, nested <a><img>, figure caption
      final ch1 = book.chapters[1];
      expect(
        ch1.blocks.any(
          (b) =>
              b.type == ContentBlockType.paragraph &&
              b.text == '少女咏唱着星辰魔法（アストラル），微风拂过学院屋顶。',
        ),
        isTrue,
      );
      expect(
        ch1.blocks.any((b) => b.type == ContentBlockType.divider),
        isTrue,
      );
      final images = ch1.blocks
          .where((b) => b.type == ContentBlockType.image)
          .toList();
      expect(images.length, 2);
      expect(images[0].isSmallOrnament, isTrue);
      expect(images[0].caption, isNull); // '001.png' filtered
      expect(images[1].isWideSpread, isTrue);
      expect(images[1].caption, '双页彩插 · 黄昏的钟楼');
    });

    test('MOBI/AZW3 extracts kindle:embed base-32 images, ruby, and scene breaks', () {
      final mobiBytes = _buildMinimalMobiWithImage(portraitPng);
      final book = MobiAzwParser.parse(mobiBytes, fallbackTitle: 'mobi');
      final allBlocks = book.chapters.expand((c) => c.blocks).toList();

      expect(
        allBlocks.any((b) => b.text.contains('魔导书（グリモワール）')),
        isTrue,
      );
      final imgs = allBlocks
          .where((b) => b.type == ContentBlockType.image)
          .toList();
      expect(imgs.length, 1);
      expect(imgs.single.isBookPlate, isTrue);
      expect(imgs.single.caption, '卷首彩插');
      expect(
        allBlocks.any((b) => b.type == ContentBlockType.divider),
        isTrue,
      );
    });

    test('FB2 extracts coverpage and inline <binary> illustrations + epigraphs + dividers', () {
      final coverB64 = base64Encode(portraitPng);
      final inlineB64 = base64Encode(widePng);
      final fb2Xml = '''
<?xml version="1.0" encoding="utf-8"?>
<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:l="http://www.w3.org/1999/xlink">
  <description>
    <title-info>
      <author><first-name>轻小说</first-name><last-name>作家</last-name></author>
      <book-title>FB2 插图轻小说</book-title>
      <coverpage><image l:href="#cover.png"/></coverpage>
    </title-info>
  </description>
  <body>
    <section>
      <title><p>序章</p></title>
      <epigraph><p>献给远方的星辰。</p></epigraph>
      <p>　　这是正文第一段。</p>
      <empty-line/>
      <image l:href="#spread.png" title="星海跨页插图"/>
    </section>
  </body>
  <binary id="cover.png" content-type="image/png">$coverB64</binary>
  <binary id="spread.png" content-type="image/png">$inlineB64</binary>
</FictionBook>
''';
      final book = Fb2Parser.parse(
        Uint8List.fromList(utf8.encode(fb2Xml)),
        fallbackTitle: 'fb2',
      );
      expect(book.chapters.length, 2);
      expect(book.chapters[0].title, '封面 / 彩插');
      expect(book.chapters[0].blocks.single.isBookPlate, isTrue);

      final sec = book.chapters[1];
      expect(sec.blocks.any((b) => b.type == ContentBlockType.quote), isTrue);
      expect(sec.blocks.any((b) => b.type == ContentBlockType.divider), isTrue);
      final img = sec.blocks.firstWhere((b) => b.type == ContentBlockType.image);
      expect(img.isWideSpread, isTrue);
      expect(img.caption, '星海跨页插图');
    });

    test('DOCX extracts normalized media images and docPr captions', () {
      final archive = Archive();
      void addText(String path, String s) {
        final b = utf8.encode(s);
        archive.addFile(ArchiveFile(path, b.length, b));
      }

      addText('word/_rels/document.xml.rels', '''
<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="../word/media/art.png"/>
</Relationships>
''');
      addText('word/document.xml', '''
<?xml version="1.0" encoding="UTF-8"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"
            xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
            xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
            xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing">
  <w:body>
    <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>第一卷</w:t></w:r></w:p>
    <w:p><w:r><w:drawing><wp:docPr id="1" name="Pic" descr="角色设定彩插"/><a:blip r:embed="rId1"/></w:drawing></w:r></w:p>
    <w:p><w:r><w:t>***</w:t></w:r></w:p>
    <w:p><w:r><w:t>　　正文内容。</w:t></w:r></w:p>
  </w:body>
</w:document>
''');
      archive.addFile(ArchiveFile('word/media/art.png', portraitPng.length, portraitPng));
      final docxBytes = Uint8List.fromList(ZipEncoder().encode(archive));

      final book = DocxParser.parse(docxBytes, fallbackTitle: 'docx');
      final blocks = book.chapters.single.blocks;
      final img = blocks.firstWhere((b) => b.type == ContentBlockType.image);
      expect(img.isBookPlate, isTrue);
      expect(img.caption, '角色设定彩插');
      expect(blocks.any((b) => b.type == ContentBlockType.divider), isTrue);
      expect(
        blocks.any((b) => b.type == ContentBlockType.paragraph && b.text == '正文内容。'),
        isTrue,
      );
    });

    test('Markdown, HTML, TXT local/data images and RTF embedded pict all extract cleanly', () async {
      final tempDir = await Directory.systemTemp.createTemp('lumina_ln_');
      addTearDown(() => tempDir.delete(recursive: true));
      final imgDir = Directory('${tempDir.path}${Platform.pathSeparator}images');
      await imgDir.create();
      await File('${imgDir.path}${Platform.pathSeparator}spread.png')
          .writeAsBytes(widePng);
      // Outside file to ensure path traversal is blocked
      final outsideFile = File(
        '${tempDir.parent.path}${Platform.pathSeparator}lumina_escape_test.png',
      );
      await outsideFile.writeAsBytes(smallPng);
      addTearDown(() async {
        if (await outsideFile.exists()) await outsideFile.delete();
      });

      // 1. Markdown local image + blocked traversal
      final md = '''
# 轻小说 Markdown 测试
![星夜双页插图](images/spread.png)
![escape](../lumina_escape_test.png)
◇ ◇ ◇
这是正文。
''';
      final mdBook = MarkdownParser.parse(
        Uint8List.fromList(utf8.encode(md)),
        fallbackTitle: 'md',
        baseDirectory: tempDir.path,
      );
      final mdImgs = mdBook.chapters
          .expand((c) => c.blocks)
          .where((b) => b.type == ContentBlockType.image)
          .toList();
      expect(mdImgs.length, 1);
      expect(mdImgs.single.caption, '星夜双页插图');
      expect(mdImgs.single.isWideSpread, isTrue);

      // 2. HTML local image + figure caption + ruby
      final html = '''
<html><body>
  <h1>第一话</h1>
  <figure><img src="images/spread.png"/><figcaption>学院全景</figcaption></figure>
  <p><ruby>勇者<rt>ゆうしゃ</rt></ruby>出发了。</p>
</body></html>
''';
      final htmlBook = HtmlNovelParser.parse(
        Uint8List.fromList(utf8.encode(html)),
        fallbackTitle: 'html',
        baseDirectory: tempDir.path,
      );
      final htmlBlocks = htmlBook.chapters.expand((c) => c.blocks).toList();
      expect(
        htmlBlocks.any(
          (b) => b.type == ContentBlockType.image && b.caption == '学院全景',
        ),
        isTrue,
      );
      expect(
        htmlBlocks.any((b) => b.text.contains('勇者（ゆうしゃ）')),
        isTrue,
      );

      // 3. TXT light-novel chapters + scene break + inline image marker
      final txt = '''
序章 起始之夜
　　微风吹过。
***
[img:images/spread.png]
第一话 重逢
我们再次相遇。
''';
      final txtBook = TxtParser.parse(
        Uint8List.fromList(utf8.encode(txt)),
        fallbackTitle: 'txt',
        baseDirectory: tempDir.path,
      );
      expect(txtBook.chapters.length, 2);
      expect(
        txtBook.chapters[0].blocks.any((b) => b.type == ContentBlockType.divider),
        isTrue,
      );
      expect(
        txtBook.chapters[0].blocks.any((b) => b.type == ContentBlockType.image),
        isTrue,
      );

      // 4. RTF embedded {\pict\pngblip ...}
      final pngHex = portraitPng
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      final rtf =
          '{\\rtf1\\ansi Hello Light Novel\\par{\\pict\\pngblip $pngHex}\\par Next paragraph.}';
      final rtfBook = RtfParser.parse(
        Uint8List.fromList(latin1.encode(rtf)),
        fallbackTitle: 'rtf',
      );
      final rtfImgs = rtfBook.chapters
          .expand((c) => c.blocks)
          .where((b) => b.type == ContentBlockType.image)
          .toList();
      expect(rtfImgs.length, 1);
      expect(rtfImgs.single.isBookPlate, isTrue);
    });
  });

  group('ChapterPaginator & ReflowableReaderScreen light-novel plate rendering', () {
    test('paginator allocates dedicated plate page for portrait inserts and preserves text', () {
      final chapter = BookChapter(
        index: 0,
        title: '第一话',
        blocks: [
          const ContentBlock(type: ContentBlockType.paragraph, text: '插图前段落。'),
          ContentBlock.illustration(bytes: portraitPng, caption: '卷首竖版彩插'),
          const ContentBlock(type: ContentBlockType.paragraph, text: '插图后段落。'),
        ],
      );

      final pages = ChapterPaginator.paginate(
        chapter: chapter,
        maxWidth: 360,
        maxHeight: 620,
        fontSize: 18,
        lineHeight: 1.8,
        useSerifFont: false,
        textDirection: TextDirection.ltr,
      );

      expect(pages.length, 3);
      expect(pages[0].isIllustrationPlatePage, isFalse);
      expect(pages[1].isIllustrationPlatePage, isTrue);
      expect(pages[1].blocks.single.caption, '卷首竖版彩插');
      expect(pages[2].blocks.single.text, '插图后段落。');
    });

    testWidgets('ReflowableReaderScreen renders light-novel illustration caption, spread badge, and zoom lightbox', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1080, 1920);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tempDir = Directory.systemTemp.createTempSync('lumina_reader_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final epubFile = File('${tempDir.path}${Platform.pathSeparator}ln.epub');
      epubFile.writeAsBytesSync(
        _buildLightNovelEpub(
          portraitPlate: portraitPng,
          wideSpread: widePng,
          inlineArt: smallPng,
        ),
      );

      final bookItem = BookItem(
        id: 'ln_1',
        fileHash: 'hash_ln_1',
        title: '异世界轻小说测试卷',
        author: '轻小说作者',
        format: BookFormat.epub,
        filePath: epubFile.path,
        fileSize: epubFile.lengthSync(),
        accentColorValue: 0xFF1A73E8,
        addedAt: DateTime(2026),
        currentChapterIndex: 1,
        currentPage: 1,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            libraryStoreProvider.overrideWithValue(_ReaderMemoryStore()),
          ],
          child: MaterialApp(home: ReflowableReaderScreen(book: bookItem)),
        ),
      );
      // Wait for compute() isolate parse to finish cleanly without blocking on spinner
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        if (find.byType(CircularProgressIndicator).evaluate().isEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.textContaining('星辰魔法（アストラル）'), findsOneWidget);
      expect(find.text('双页彩插 · 黄昏的钟楼'), findsOneWidget);
      expect(find.text('跨页插图'), findsOneWidget);

      // Tap the wide spread illustration to open full-screen lightbox
      await tester.tap(find.text('跨页插图'));
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsOneWidget);

      // Close lightbox cleanly
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
