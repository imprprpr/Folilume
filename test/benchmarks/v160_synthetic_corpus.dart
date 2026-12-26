import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:path/path.dart' as p;

/// Metadata summary of a generated synthetic benchmark artifact.
class SyntheticArtifactInfo {
  const SyntheticArtifactInfo({
    required this.name,
    required this.path,
    required this.bytes,
    required this.sha256Hex,
    required this.details,
  });

  final String name;
  final String path;
  final int bytes;
  final String sha256Hex;
  final String details;

  @override
  String toString() =>
      '$name | ${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB ($bytes B) | sha256=${sha256Hex.substring(0, 12)} | $details';
}

/// Deterministic high-entropy synthetic corpus generator for v1.6.0 P1–P6.
/// Avoids blank/zero-filled payloads so compression, hashing, and I/O reflect
/// real-world workloads.
class V160SyntheticCorpus {
  const V160SyntheticCorpus._();

  static const int defaultSeed = 20260160;

  /// Generates a valid minimal 1x1-style JPEG with deterministic high-entropy
  /// comment/payload bytes of [targetBytes] so headers, aspect probing, and
  /// file size are all realistic and incompressible.
  static Uint8List buildHighEntropyJpeg({
    required int seed,
    required int targetBytes,
    int width = 1200,
    int height = 1700,
  }) {
    final rng = math.Random(seed);
    final builder = BytesBuilder(copy: false);
    // SOI
    builder.add(const [0xFF, 0xD8]);
    // APP0 JFIF
    builder.add(const [
      0xFF,
      0xE0,
      0x00,
      0x10,
      0x4A,
      0x46,
      0x49,
      0x46,
      0x00,
      0x01,
      0x01,
      0x00,
      0x00,
      0x01,
      0x00,
      0x01,
      0x00,
      0x00,
    ]);
    // SOF0 with real width/height so MediaFormatUtils.probeImageSize works.
    builder.add([
      0xFF,
      0xC0,
      0x00,
      0x0B,
      0x08,
      (height >> 8) & 0xFF,
      height & 0xFF,
      (width >> 8) & 0xFF,
      width & 0xFF,
      0x01,
      0x01,
      0x11,
      0x00,
    ]);
    // High-entropy COM segments to reach targetBytes without 0xFF marker collision
    var remaining = targetBytes - 48;
    while (remaining > 0) {
      final segPayloadLen = math.min(remaining, 60000);
      final segLen = segPayloadLen + 2;
      builder.add([0xFF, 0xFE, (segLen >> 8) & 0xFF, segLen & 0xFF]);
      final chunk = Uint8List(segPayloadLen);
      for (var i = 0; i < segPayloadLen; i++) {
        // Keep values in [1, 254] to avoid accidental 0xFF markers while staying high-entropy.
        chunk[i] = 1 + rng.nextInt(254);
      }
      builder.add(chunk);
      remaining -= (segPayloadLen + 4);
    }
    // EOI
    builder.add(const [0xFF, 0xD9]);
    return builder.takeBytes();
  }

  /// Generates a valid 2x2 PNG (with optional tEXt entropy chunk for size)
  /// decodable by Flutter's image codec and MediaFormatUtils.
  static Uint8List buildValidPng({
    int seed = defaultSeed,
    int extraEntropyBytes = 0,
  }) {
    // Valid 1x1 blue PNG (67 bytes).
    final base = Uint8List.fromList(const <int>[
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // signature
      0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, // IHDR len+type
      0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, // 1x1
      0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, 0xDE, // rgb + crc
      0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, // IDAT
      0x08, 0xD7, 0x63, 0x60, 0x60, 0xF8, 0x0F, 0x00, 0x01, 0x04, 0x01, 0x00,
      0x18, 0xDD, 0x8D, 0xB4, // IDAT crc
      0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    ]);
    if (extraEntropyBytes <= 0) return base;
    // Append deterministic bytes inside a valid PNG zTXt/tEXt-like trailing block
    // before IEND? For pure parser/import benchmarks, keeping base valid and
    // placing entropy in an ancillary chunk before IEND keeps PNG decodable.
    final rng = math.Random(seed);
    final payload = Uint8List(extraEntropyBytes);
    for (var i = 0; i < extraEntropyBytes; i++) {
      payload[i] = 33 + rng.nextInt(90);
    }
    final typeBytes = ascii.encode('tEXt');
    final data = Uint8List(typeBytes.length + payload.length)
      ..setRange(0, 4, typeBytes)
      ..setRange(4, 4 + payload.length, payload);
    final crc = getCrc32(data);
    final out = BytesBuilder(copy: false);
    // Everything before IEND (last 12 bytes)
    out.add(base.sublist(0, base.length - 12));
    final len = payload.length;
    out.add([
      (len >> 24) & 0xFF,
      (len >> 16) & 0xFF,
      (len >> 8) & 0xFF,
      len & 0xFF,
    ]);
    out.add(data);
    out.add([
      (crc >> 24) & 0xFF,
      (crc >> 16) & 0xFF,
      (crc >> 8) & 0xFF,
      crc & 0xFF,
    ]);
    out.add(base.sublist(base.length - 12));
    return out.takeBytes();
  }

  /// Generates a large TXT novel with Chinese prose, combining marks, emoji,
  /// and ultra-long paragraphs (>10,000 characters).
  static Future<SyntheticArtifactInfo> generateLargeTxt(
    Directory dir, {
    int chapters = 60,
    int paragraphsPerChapter = 36,
    int seed = defaultSeed,
  }) async {
    final rng = math.Random(seed);
    const snippets = <String>[
      '暮色穿过旧书馆的高窗，在木质长桌上投下细长光影，书页翻动间带着微弱纸香。',
      '星海边缘的观测站记录着第 4096 次脉冲，信号里夹杂着 cafe\u0301 与 na\u00EFve 的组合字符。',
      '旅行者合上手记，抬头望见极光与雨云交错 🌸✨，一家人 👨‍👩‍👧‍👦 正在港口挥手告别。',
      '他顺着潮湿的石阶往下走，每一步都能听见地下河回响，仿佛时间在洞窟里放慢了流速。',
      '档案室最深处保存着编号 73-B 的卷宗，页边注记写着“锚点必须对齐完整字素，切勿截断”。',
    ];

    final file = File(p.join(dir.path, 'large_novel_corpus.txt'));
    final sink = file.openWrite(encoding: utf8);
    for (var ch = 1; ch <= chapters; ch++) {
      sink.writeln('第$ch章 星港长夜与档案回声');
      sink.writeln();
      for (var para = 1; para <= paragraphsPerChapter; para++) {
        // Make paragraph 10 of every 10th chapter an ultra-long >10,000 char block.
        final repeats = (ch % 10 == 0 && para == 10) ? 280 : 4;
        final sb = StringBuffer();
        for (var r = 0; r < repeats; r++) {
          sb.write(snippets[rng.nextInt(snippets.length)]);
          if (r == repeats - 1 && ch == chapters - 1 && para == 12) {
            sb.write('【基准检索唯一锚点：LUMINA_NEEDLE_CH${ch}_P$para】');
          }
        }
        sink.writeln(sb.toString());
        sink.writeln();
      }
    }
    await sink.flush();
    await sink.close();

    final hash = await _streamFileSha256(file);
    final len = await file.length();
    return SyntheticArtifactInfo(
      name: 'large_txt',
      path: file.path,
      bytes: len,
      sha256Hex: hash,
      details:
          'chapters=$chapters, parasPerChapter=$paragraphsPerChapter, UTF-8 + combining + emoji + >10k-char paras',
    );
  }

  /// Generates a dense-illustrated EPUB with [chapters] XHTML chapters and
  /// [imagesPerChapter] high-entropy embedded illustrations per chapter.
  static Future<SyntheticArtifactInfo> generateDenseEpub(
    Directory dir, {
    int chapters = 20,
    int imagesPerChapter = 2,
    int imageBytesEach = 64 * 1024,
    int seed = defaultSeed + 1,
  }) async {
    final archive = Archive();
    final mimetypeBytes = ascii.encode('application/epub+zip');
    final mimeFile = ArchiveFile.noCompress(
      'mimetype',
      mimetypeBytes.length,
      mimetypeBytes,
    );
    archive.addFile(mimeFile);

    const containerXml = '''<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>''';
    archive.addFile(ArchiveFile.string('META-INF/container.xml', containerXml));

    final manifest = StringBuffer()
      ..writeln(
        '    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>',
      );
    final spine = StringBuffer();
    final navPoints = StringBuffer();
    var imgCounter = 0;

    for (var ch = 1; ch <= chapters; ch++) {
      final chId = 'ch$ch';
      final chHref = 'Text/chapter_$ch.xhtml';
      manifest.writeln(
        '    <item id="$chId" href="$chHref" media-type="application/xhtml+xml"/>',
      );
      spine.writeln('    <itemref idref="$chId"/>');
      navPoints.writeln('''    <navPoint id="nav$ch" playOrder="$ch">
      <navLabel><text>第$ch章 密林插画手记</text></navLabel>
      <content src="$chHref"/>
    </navPoint>''');

      final body = StringBuffer()
        ..writeln('<h1>第$ch章 密林插画手记</h1>')
        ..writeln('<p>清晨的雾气漫过石桥，手绘插图记录着第 $ch 章的观测坐标与组合字素 e\u0301 🌸。</p>');

      for (var k = 0; k < imagesPerChapter; k++) {
        imgCounter++;
        final imgHref = 'Images/plate_$imgCounter.jpg';
        final imgId = 'img_$imgCounter';
        manifest.writeln(
          '    <item id="$imgId" href="$imgHref" media-type="image/jpeg"/>',
        );
        final jpeg = buildHighEntropyJpeg(
          seed: seed + imgCounter,
          targetBytes: imageBytesEach,
          width: k.isEven ? 1200 : 1800,
          height: k.isEven ? 1700 : 1200,
        );
        final imgFile = ArchiveFile.noCompress(
          'OEBPS/$imgHref',
          jpeg.length,
          jpeg,
        );
        archive.addFile(imgFile);
        body.writeln(
          '<figure><img src="../$imgHref" alt="插图 $imgCounter"/><figcaption>彩插 $imgCounter：星港观测图</figcaption></figure>',
        );
      }

      if (ch == chapters - 1) {
        body.writeln('<p>终章前夕的唯一检索线索：EPUB_NEEDLE_TARGET_$ch。</p>');
      }
      for (var pIdx = 0; pIdx < 12; pIdx++) {
        body.writeln(
          '<p>第 $ch 章第 ${pIdx + 1} 段正文：风铃在走廊尽头轻轻作响，旧书页在台灯下泛出温和光泽。</p>',
        );
      }

      final xhtml =
          '''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml">
<head><title>第$ch章 密林插画手记</title></head>
<body>
$body
</body>
</html>''';
      archive.addFile(ArchiveFile.string('OEBPS/$chHref', xhtml));
    }

    final opf =
        '''<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="BookId" version="2.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>合成密插轻小说</dc:title>
    <dc:creator>Lumina Benchmark</dc:creator>
    <dc:language>zh-CN</dc:language>
    <dc:identifier id="BookId">urn:uuid:lumina-v160-epub</dc:identifier>
  </metadata>
  <manifest>
$manifest  </manifest>
  <spine toc="ncx">
$spine  </spine>
</package>''';
    archive.addFile(ArchiveFile.string('OEBPS/content.opf', opf));

    final ncx =
        '''<?xml version="1.0" encoding="UTF-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <head><meta name="dtb:uid" content="urn:uuid:lumina-v160-epub"/></head>
  <docTitle><text>合成密插轻小说</text></docTitle>
  <navMap>
$navPoints  </navMap>
</ncx>''';
    archive.addFile(ArchiveFile.string('OEBPS/toc.ncx', ncx));

    final file = File(p.join(dir.path, 'dense_illustrated.epub'));
    final encoded = ZipEncoder().encode(archive);
    await file.writeAsBytes(encoded, flush: true);

    final hash = await _streamFileSha256(file);
    return SyntheticArtifactInfo(
      name: 'dense_epub',
      path: file.path,
      bytes: encoded.length,
      sha256Hex: hash,
      details:
          'chapters=$chapters, images=$imgCounter (${imageBytesEach ~/ 1024} KB each, STORE)',
    );
  }

  /// Generates a realistic high-entropy CBZ archive using streaming ZIP output
  /// so even a 300 MB archive can be written without blowing up heap memory.
  static Future<SyntheticArtifactInfo> generateLargeCbz(
    Directory dir, {
    int totalMegabytes = 32,
    int pageCount = 65,
    int seed = defaultSeed + 100,
    String filename = 'large_comic_corpus.cbz',
  }) async {
    final file = File(p.join(dir.path, filename));
    final targetPerPage = ((totalMegabytes * 1024 * 1024) / pageCount).round();
    final output = OutputFileStream(file.path);
    final encoder = ZipEncoder();
    encoder.startEncode(output);

    for (var i = 0; i < pageCount; i++) {
      final ch = (i ~/ 20) + 1;
      final pageNum = i + 1;
      final entryName =
          'vol01/ch${ch.toString().padLeft(2, '0')}/page_${pageNum.toString().padLeft(4, '0')}.jpg';
      final pageBytes = buildHighEntropyJpeg(
        seed: seed + i,
        targetBytes: targetPerPage,
      );
      final af = ArchiveFile.noCompress(entryName, pageBytes.length, pageBytes);
      encoder.add(af);
    }
    encoder.endEncode();
    await output.close();

    final hash = await _streamFileSha256(file);
    final actualBytes = await file.length();
    return SyntheticArtifactInfo(
      name: 'cbz_${totalMegabytes}mb',
      path: file.path,
      bytes: actualBytes,
      sha256Hex: hash,
      details:
          'pages=$pageCount, nested dirs, STORE uncompressed high-entropy JPEG',
    );
  }

  /// Generates [count] realistic synthetic [BookItem] records for 1,000-book
  /// library stress testing.
  static List<BookItem> generateLibraryBooks({
    int count = 1000,
    int seed = defaultSeed + 500,
    String vaultDir = '/synthetic/vault',
  }) {
    final rng = math.Random(seed);
    final formats = [
      BookFormat.epub,
      BookFormat.txt,
      BookFormat.cbz,
      BookFormat.pdf,
      BookFormat.onlineManga,
    ];
    final cols = const ['我的收藏', '稍后再读', '推理与科幻', '漫画精选'];
    final baseTime = DateTime(2026, 1, 1, 12, 0);

    return List<BookItem>.generate(count, (i) {
      final format = formats[i % formats.length];
      final id = 'book_${i.toString().padLeft(6, '0')}';
      final hash = sha256.convert(utf8.encode('synthetic-$seed-$i')).toString();
      final isOnline = format == BookFormat.onlineManga;
      final added = baseTime.add(Duration(minutes: i * 7));
      final opened = i % 3 == 0
          ? added.add(Duration(hours: 2 + (i % 48)))
          : null;
      final fav = i % 5 == 0;
      final bookCols = fav ? <String>[cols[i % cols.length]] : const <String>[];
      final bookmarks = i % 4 == 0
          ? <BookmarkEntry>[
              BookmarkEntry(
                id: 'bm_${i}_0',
                chapterIndex: i % 12,
                label: '第${(i % 12) + 1}章',
                pageIndex: i % 20,
                excerpt: '第 $i 本书的合成书签摘录片段',
                createdAt: added.add(const Duration(hours: 1)),
                location: ReadingLocation(
                  kind: format.isComic ? LocationKind.comic : LocationKind.text,
                  revision: hash,
                  chapterKey: 'ch_${i % 12}',
                  block: format.isComic ? 0 : (i % 8),
                  offset: format.isComic ? 0 : 12,
                  page: format.isComic ? (i % 20) : 0,
                  fraction: format.isComic ? 0.35 : 0,
                ),
              ),
            ]
          : const <BookmarkEntry>[];

      return BookItem(
        id: id,
        fileHash: hash,
        title: '合成藏书 #${i + 1} ${format.badge}',
        author: '作者 ${(i % 80) + 1}',
        format: format,
        filePath: isOnline
            ? 'online://source_${i % 20}/book_$i'
            : p.join(vaultDir, 'books', '$id.${format.id}'),
        fileSize: 256 * 1024 + rng.nextInt(12 * 1024 * 1024),
        accentColorValue: 0xFF274060,
        addedAt: added,
        lastOpenedAt: opened,
        progress: (i % 100) / 100.0,
        currentChapterIndex: i % 15,
        currentPage: (i % 30) + 1,
        chapterTitle: '第${(i % 15) + 1}章',
        isFavorite: fav,
        collections: bookCols,
        bookmarks: bookmarks,
        sourceId: isOnline ? 'src_${i % 20}' : null,
        remoteBookUrl: isOnline ? 'https://example.invalid/manga/$i' : null,
      );
    });
  }

  /// Generates a large synthetic source pack JSON file with [count] sources.
  static Future<SyntheticArtifactInfo> generateLargeSourcePack(
    Directory dir, {
    int count = 200,
  }) async {
    final sources = List<Map<String, dynamic>>.generate(count, (i) {
      final src = BookSource(
        id: 'bench_src_${i.toString().padLeft(4, '0')}',
        name: '基准测试书源 #${i + 1}',
        description: '合成压测书源',
        type: i.isEven ? BookSourceType.legadoJs : BookSourceType.opds,
        baseUrl: 'https://source-$i.example.invalid',
        searchUrlTemplate: 'https://source-$i.example.invalid/search?q={query}',
        parentGroup: '基准分组 ${(i % 5) + 1}',
        enabled: i % 10 != 0,
      );
      return src.toJson();
    });
    final file = File(p.join(dir.path, 'large_source_pack_$count.json'));
    final raw = jsonEncode(sources);
    await file.writeAsString(raw, flush: true);
    final hash = await _streamFileSha256(file);
    return SyntheticArtifactInfo(
      name: 'source_pack_$count',
      path: file.path,
      bytes: utf8.encode(raw).length,
      sha256Hex: hash,
      details: 'entries=$count (100 webManga + 100 opds)',
    );
  }

  static Future<String> _streamFileSha256(File file) async {
    Digest? result;
    final sink = ChunkedConversionSink<Digest>.withCallback((chunks) {
      result = chunks.single;
    });
    final input = sha256.startChunkedConversion(sink);
    await for (final chunk in file.openRead()) {
      input.add(chunk);
    }
    input.close();
    return result!.toString();
  }
}
