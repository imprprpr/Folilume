import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/image_request_headers.dart';
import 'package:lumina_read/core/sources/legado_rule_normalizer.dart';
import 'package:lumina_read/core/sources/manga_source_engine.dart';
import 'package:lumina_read/core/sources/source_diagnostics.dart';
import 'package:lumina_read/core/sources/source_import_export.dart';
import 'package:lumina_read/core/sources/source_pack_pipeline.dart';
import 'package:path/path.dart' as p;

class _DirectHttpOverrides extends HttpOverrides {}

/// Deterministic synthetic source fixtures and local fixed-response HTTP server
/// used from Batch 0 (M5 minimal baseline) through M5/M6 replay verification.
///
/// All fixtures are synthetic (MIT/Apache-2.0 clean-room test data) with zero
/// private sources, real domains, or credentials.
class V170ReplayFixtures {
  V170ReplayFixtures._();

  static Map<String, dynamic> legacyFlatLegado({
    required String baseUrl,
    String name = '旧平铺合成漫画源',
    String group = '合成漫画',
  }) => {
    'bookSourceName': name,
    'bookSourceUrl': baseUrl,
    'bookSourceGroup': group,
    'httpUserAgent': 'LuminaReplayAgent/1.0',
    'ruleSearchUrl': '$baseUrl/search?q=searchKey',
    'ruleSearchList': '.book-list .item',
    'ruleSearchName': '.title@text',
    'ruleSearchAuthor': '.author@text',
    'ruleSearchCoverUrl': 'img@data-src',
    'ruleSearchNoteUrl': 'a@href',
    'ruleSearchKind': '.kind@text',
    'ruleSearchLastChapter': '.latest@text',
    'ruleSearchIntroduce': '.intro@text',
    'ruleBookName': 'h1@text',
    'ruleBookAuthor': '.meta-author@text',
    'ruleCoverUrl': '.cover img@src',
    'ruleIntroduce': '.summary@text',
    'ruleChapterList': '.toc a',
    'ruleChapterName': 'text',
    'ruleContentUrl': 'href',
    'ruleBookContent': '.reader img@data-src',
    'ruleContentUrlNext': '.next-page@href',
    'customUnknownVendorTag': 'keep-me-v1',
  };

  static Map<String, dynamic> nestedLegado({
    required String baseUrl,
    String name = '嵌套合成漫画源',
    String group = '合成漫画',
  }) => {
    'bookSourceName': name,
    'bookSourceUrl': baseUrl,
    'bookSourceGroup': group,
    'searchUrl': '$baseUrl/api/search?key={{key}}&page={{page}}',
    'ruleSearch': {
      'bookList': '.cards .card',
      'name': 'h3@text',
      'author': '.writer@text',
      'coverUrl': 'img@src',
      'bookUrl': 'a@href',
      'intro': '.desc@text',
    },
    'ruleBookInfo': {
      'name': 'h1@text',
      'author': '.writer@text',
      'coverUrl': '.hero img@src',
      'intro': '.desc@text',
      'tocUrl': '$baseUrl/toc/1',
    },
    'ruleToc': {
      'chapterList': 'ul.chapters li a',
      'chapterName': 'text',
      'chapterUrl': 'href',
    },
    'ruleContent': {
      'imageList': '.pages img@data-original',
      'nextContentUrl': '.pager-next@href',
    },
    'xExperimentalMeta': {'nested': 42, 'flag': true},
  };

  static Map<String, dynamic> jsScriptLegado({
    required String baseUrl,
    String name = 'JS脚本合成漫画源',
  }) => {
    'bookSourceName': name,
    'bookSourceUrl': baseUrl,
    'bookSourceGroup': '脚本源',
    'searchUrl': '$baseUrl/search?q={{key}}',
    'ruleSearch': {
      'bookList': '.list .row',
      'name': '.name@text@js:result.trim()',
      'bookUrl': 'a@href',
    },
    'ruleToc': {
      'chapterList': '.chapters a',
      'chapterName': 'text',
      'chapterUrl': 'href',
    },
    'ruleContent': {
      'content': '@js:org.jsoup.Jsoup.parse(result).select("img").attr("src")',
    },
  };

  static Map<String, dynamic> nativeGutendex(String baseUrl) => {
    'id': 'replay_gutendex',
    'name': '合成 Gutendex',
    'description': '本地固定响应 Gutendex',
    'type': BookSourceType.gutendex.id,
    'baseUrl': baseUrl,
    'searchUrlTemplate': '$baseUrl/gutendex?search={query}',
    'parentGroup': '合成电子书',
    'enabled': true,
  };

  static Map<String, dynamic> nativeOpds(String baseUrl) => {
    'id': 'replay_opds',
    'name': '合成 OPDS',
    'description': '本地固定响应 OPDS Atom',
    'type': BookSourceType.opds.id,
    'baseUrl': baseUrl,
    'searchUrlTemplate': '$baseUrl/opds?q={query}',
    'parentGroup': '合成电子书',
    'enabled': true,
  };

  static Map<String, dynamic> nativeCustomJson(String baseUrl) => {
    'id': 'replay_custom_json',
    'name': '合成 CustomJSON',
    'description': '本地固定响应自定义 JSON',
    'type': BookSourceType.customJson.id,
    'baseUrl': baseUrl,
    'searchUrlTemplate': '$baseUrl/custom?q={query}',
    'parentGroup': '合成电子书',
    'enabled': true,
    'listPath': 'data.items',
    'titleKey': 'meta.title',
    'authorKey': 'meta.author',
    'coverKey': 'cover',
    'downloadUrlKey': 'file',
    'formatKey': 'ext',
  };

  static String encodeBase64Zlib(Object payload) {
    final jsonBytes = utf8.encode(jsonEncode(payload));
    return base64Encode(zlib.encode(jsonBytes));
  }

  /// Minimal valid 1x1 PNG bytes for deterministic image endpoint testing.
  static final List<int> validPngBytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=',
  );
}

void main() {
  late HttpServer server;
  late String baseUrl;
  final recordedPaths = <String>[];

  setUpAll(() async {
    HttpOverrides.global = _DirectHttpOverrides();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((HttpRequest req) async {
      recordedPaths.add('${req.method} ${req.uri.path}?${req.uri.query}');
      final path = req.uri.path;
      if (path == '/gutendex') {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'count': 1,
              'results': [
                {
                  'id': 1001,
                  'title': 'Synthetic Star Voyage',
                  'authors': [
                    {'name': 'Author A'},
                  ],
                  'languages': ['zh'],
                  'formats': {
                    'application/epub+zip': '$baseUrl/files/star.epub',
                    'image/jpeg': '$baseUrl/img/cover.png',
                  },
                },
              ],
            }),
          );
      } else if (path == '/opds') {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.set('content-type', 'application/atom+xml; charset=utf-8')
          ..write('''<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>Synthetic OPDS</title>
  <entry>
    <id>urn:opds:book-1</id>
    <title>OPDS Paper Notes</title>
    <author><name>Author B</name></author>
    <summary>Deterministic OPDS catalog item</summary>
    <link rel="http://opds-spec.org/acquisition" href="/files/paper.epub" type="application/epub+zip"/>
    <link rel="http://opds-spec.org/image/thumbnail" href="/img/cover.png" type="image/png"/>
  </entry>
</feed>''');
      } else if (path == '/custom') {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'data': {
                'items': [
                  {
                    'id': 'cj-1',
                    'meta': {
                      'title': 'Custom JSON Novel',
                      'author': 'Author C',
                    },
                    'cover': '$baseUrl/img/cover.png',
                    'file': '$baseUrl/files/custom.epub',
                    'ext': 'epub',
                  },
                ],
              },
            }),
          );
      } else if (path == '/img/cover.png') {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.set('content-type', 'image/png')
          ..add(V170ReplayFixtures.validPngBytes);
      } else if (path == '/error/401') {
        req.response
          ..statusCode = HttpStatus.unauthorized
          ..headers.contentType = ContentType.html
          ..write('<html><body>Login Required</body></html>');
      } else if (path == '/error/429') {
        req.response
          ..statusCode = 429
          ..headers.set('Retry-After', '0')
          ..write('Too Many Requests');
      } else if (path == '/error/500') {
        req.response
          ..statusCode = HttpStatus.internalServerError
          ..write('Internal Server Error');
      } else if (path == '/error/malformed-json') {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write('{not-valid-json');
      } else {
        req.response
          ..statusCode = HttpStatus.notFound
          ..write('Not Found');
      }
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
    HttpOverrides.global = null;
  });

  setUp(() {
    recordedPaths.clear();
  });

  group('Batch 0 / M5 minimal offline replay baseline', () {
    test('normalizes legacy flat, nested, JS script, unknown fields, and Base64+Zlib deterministically without executing scripts', () {
      final rawPack = <Map<String, dynamic>>[
        V170ReplayFixtures.legacyFlatLegado(baseUrl: baseUrl),
        V170ReplayFixtures.nestedLegado(baseUrl: baseUrl),
        V170ReplayFixtures.jsScriptLegado(baseUrl: baseUrl),
        V170ReplayFixtures.nativeGutendex(baseUrl),
        V170ReplayFixtures.nativeOpds(baseUrl),
        V170ReplayFixtures.nativeCustomJson(baseUrl),
        // Duplicate legacy entry to lock duplicate parsing detection.
        V170ReplayFixtures.legacyFlatLegado(baseUrl: baseUrl),
      ];

      final plainRun1 = SourceImportExport.parseRawPayload(jsonEncode(rawPack));
      final plainRun2 = SourceImportExport.parseRawPayload(jsonEncode(rawPack));
      final compressedRun = SourceImportExport.parseRawPayload(
        V170ReplayFixtures.encodeBase64Zlib(rawPack),
      );

      expect(plainRun1.length, 7);
      expect(plainRun2.length, 7);
      expect(compressedRun.length, 7);

      // Parsing must be strictly offline and never fire network or script calls.
      expect(recordedPaths, isEmpty);

      // Deterministic repeated parsing produces identical normalized rules & metadata.
      for (var i = 0; i < plainRun1.length; i++) {
        expect(plainRun1[i].source.name, plainRun2[i].source.name);
        expect(plainRun1[i].source.type, plainRun2[i].source.type);
        expect(plainRun1[i].source.baseUrl, plainRun2[i].source.baseUrl);
        expect(plainRun1[i].source.ruleJson, plainRun2[i].source.ruleJson);
        expect(compressedRun[i].source.ruleJson, plainRun1[i].source.ruleJson);
      }

      // Flat legacy rules normalize into structured maps while retaining unknown fields.
      final flatRule =
          jsonDecode(plainRun1[0].source.ruleJson) as Map<String, dynamic>;
      expect(flatRule['ruleSearch'], isA<Map>());
      expect((flatRule['ruleSearch'] as Map)['bookList'], '.book-list .item');
      expect((flatRule['ruleToc'] as Map)['chapterUrl'], 'href');
      expect(
        (flatRule['ruleContent'] as Map)['content'],
        '.reader img@data-src',
      );
      expect(flatRule['customUnknownVendorTag'], 'keep-me-v1');

      // Idempotent double normalization on flat & nested rules.
      final flatTwice = LegadoRuleNormalizer.normalize(flatRule);
      expect(jsonEncode(flatTwice), jsonEncode(flatRule));

      final nestedRule =
          jsonDecode(plainRun1[1].source.ruleJson) as Map<String, dynamic>;
      expect(nestedRule['xExperimentalMeta'], {'nested': 42, 'flag': true});
      expect(
        jsonEncode(LegadoRuleNormalizer.normalize(nestedRule)),
        jsonEncode(nestedRule),
      );

      // JS script rules preserved verbatim without executing.
      expect(plainRun1[2].usesScriptEngine, isTrue);
      expect(plainRun1[2].source.ruleJson, contains('@js:'));
    });

    test('fixed-response local server replays Gutendex, OPDS, CustomJSON, and error contracts deterministically', () async {
      final service = BookSourceService(client: http.Client());
      final gutendex = BookSource.fromJson(
        V170ReplayFixtures.nativeGutendex(baseUrl),
      );
      final opds = BookSource.fromJson(V170ReplayFixtures.nativeOpds(baseUrl));
      final custom = BookSource.fromJson(
        V170ReplayFixtures.nativeCustomJson(baseUrl),
      );

      final g1 = await service.searchOrBrowse(gutendex, query: 'star');
      final g2 = await service.searchOrBrowse(gutendex, query: 'star');
      expect(g1.length, 1);
      expect(g1.first.title, 'Synthetic Star Voyage');
      expect(g1.first.downloadUrl, '$baseUrl/files/star.epub');
      expect(g2.first.title, g1.first.title);
      expect(g2.first.downloadUrl, g1.first.downloadUrl);

      final o1 = await service.searchOrBrowse(opds, query: 'paper');
      expect(o1.length, 1);
      expect(o1.first.title, 'OPDS Paper Notes');
      expect(o1.first.downloadUrl, '$baseUrl/files/paper.epub');

      final c1 = await service.searchOrBrowse(custom, query: 'novel');
      expect(c1.length, 1);
      expect(c1.first.title, 'Custom JSON Novel');
      expect(c1.first.author, 'Author C');
      expect(c1.first.downloadUrl, '$baseUrl/files/custom.epub');

      // Error & image contract snapshots (401, 429, 500, malformed JSON, PNG).
      final snap401 = await service.fetchRawForDiagnostics(
        Uri.parse('$baseUrl/error/401'),
        source: custom,
      );
      expect(snap401.statusCode, 401);

      final snap429 = await service.fetchRawForDiagnostics(
        Uri.parse('$baseUrl/error/429'),
        source: custom,
      );
      expect(snap429.statusCode, 429);

      final snap500 = await service.fetchRawForDiagnostics(
        Uri.parse('$baseUrl/error/500'),
        source: custom,
      );
      expect(snap500.statusCode, 500);

      final imgProbe = await service.probeImageForDiagnostics(
        ImageRequestHeaders.resolve(
          imageUrl: '$baseUrl/img/cover.png',
          source: custom,
        ),
      );
      expect(imgProbe.isOk, isTrue);
      expect(imgProbe.looksLikeImage, isTrue);

      final htmlAsImage = await service.probeImageForDiagnostics(
        ImageRequestHeaders.resolve(
          imageUrl: '$baseUrl/error/401',
          source: custom,
        ),
      );
      expect(htmlAsImage.isOk, isFalse);
      expect(htmlAsImage.looksLikeImage, isFalse);

      final malformed = custom.copyWith(
        searchUrlTemplate: '$baseUrl/error/malformed-json',
      );
      await expectLater(
        service.searchOrBrowse(malformed, query: 'x'),
        throwsA(anything),
      );
    });
  });

  group('M5 full rule adaptation pipeline & CLI contract', () {
    test('double normalization is idempotent, reversed/batched order keeps identical permanent IDs, and share vs private separates credentials & scripts', () async {
      final rawPack = <Map<String, dynamic>>[
        V170ReplayFixtures.legacyFlatLegado(baseUrl: baseUrl),
        V170ReplayFixtures.nestedLegado(baseUrl: baseUrl),
        V170ReplayFixtures.jsScriptLegado(baseUrl: baseUrl),
        V170ReplayFixtures.nativeGutendex(baseUrl),
        V170ReplayFixtures.nativeOpds(baseUrl),
        V170ReplayFixtures.nativeCustomJson(baseUrl),
        // Secret-bearing source to verify share exclusion vs private retention.
        {
          'id': 'secret_opds_1',
          'name': '带私密参数 OPDS',
          'type': BookSourceType.opds.id,
          'baseUrl': '$baseUrl/opds?token=SECRET_TOK_99',
          'searchUrlTemplate': '$baseUrl/opds?token=SECRET_TOK_99&q={query}',
          'cookieHeader': 'sid=SECRET_COOKIE_88',
          'authUsername': 'private_user',
          'authPassword': 'private_password',
        },
        // Duplicate of legacyFlatLegado
        V170ReplayFixtures.legacyFlatLegado(baseUrl: baseUrl),
        // Invalid stub
        {'bookSourceName': '', 'bookSourceUrl': ''},
      ];

      final privateRun1 = await SourcePackPipeline.run(
        rawInput: jsonEncode(rawPack),
        inputLabel: 'synthetic_m5.json',
        license: 'Apache-2.0',
        mode: SourcePackExportMode.private,
        dryRun: true,
      );
      expect(privateRun1.totalInput, 9);
      expect(privateRun1.invalidCount, 1);
      expect(privateRun1.duplicateCount, 1);
      expect(privateRun1.validCount, 7);
      expect(privateRun1.exportedCount, 7);
      expect(privateRun1.inputSha256.length, 64);
      expect(privateRun1.toolVersion, sourcePackToolVersion);

      // Verify double normalization idempotence (run pipeline again on exported output!)
      final privateRun2 = await SourcePackPipeline.run(
        rawInput: jsonEncode(privateRun1.exportedSources),
        inputLabel: 'synthetic_m5_round2.json',
        license: 'Apache-2.0',
        mode: SourcePackExportMode.private,
        dryRun: true,
      );
      expect(privateRun2.exportedCount, privateRun1.exportedCount);
      expect(
        jsonEncode(privateRun2.exportedSources),
        jsonEncode(privateRun1.exportedSources),
      );

      // Reversed input order & Base64+Zlib container produce the EXACT SAME IDs and matchKeys!
      final reversedRun = await SourcePackPipeline.run(
        rawInput: V170ReplayFixtures.encodeBase64Zlib(
          rawPack.reversed.toList(),
        ),
        mode: SourcePackExportMode.private,
        dryRun: true,
      );
      expect(reversedRun.detectedFormat, SourcePackInputFormat.base64Zlib);
      final idsForward = {
        for (final s in privateRun1.exportedSources) s['id'] as String,
      };
      final idsReversed = {
        for (final s in reversedRun.exportedSources) s['id'] as String,
      };
      expect(idsReversed, idsForward);

      // Cross-check ID parity against SourceImportExport + SourceIdentity!
      final importedBack = SourceImportExport.parseRawPayload(
        jsonEncode(privateRun1.exportedSources),
      );
      expect(importedBack.map((e) => e.source.id).toSet(), idsForward);

      // Share mode excludes scripts and secret-bearing URLs/credentials cleanly!
      final shareRun = await SourcePackPipeline.run(
        rawInput: jsonEncode(rawPack),
        inputLabel: 'synthetic_m5.json',
        license: 'Apache-2.0',
        mode: SourcePackExportMode.share,
        dryRun: true,
      );
      // JS script source + secret OPDS excluded in share mode -> 5 share-safe sources left.
      expect(shareRun.shareExcludedCount, 2);
      expect(shareRun.exportedCount, 5);
      final shareDump = jsonEncode(shareRun.exportedSources);
      expect(shareDump, isNot(contains('SECRET_TOK_99')));
      expect(shareDump, isNot(contains('SECRET_COOKIE_88')));
      expect(shareDump, isNot(contains('private_password')));
      expect(shareDump, isNot(contains('@js:')));
    });

    test('tool/source_pack.dart CLI handles --help, --dry-run, formal export, and exit codes without modifying input', () async {
      final tmpDir = await Directory.systemTemp.createTemp('lumina_m5_cli_');
      addTearDown(() async {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });
      final inputFile = File(p.join(tmpDir.path, 'input_pack.json'));
      final outDir = Directory(p.join(tmpDir.path, 'out'));
      final rawPayload = jsonEncode([
        V170ReplayFixtures.legacyFlatLegado(baseUrl: baseUrl),
        V170ReplayFixtures.nativeOpds(baseUrl),
      ]);
      await inputFile.writeAsString(rawPayload);
      final beforeText = await inputFile.readAsString();

      // Locate dart binary from Flutter SDK / PATH
      final dartBin = Platform.isWindows ? 'dart.bat' : 'dart';

      final helpRes = await Process.run(dartBin, [
        'run',
        'tool/source_pack.dart',
        '--help',
      ]);
      expect(helpRes.exitCode, 0);
      expect(helpRes.stdout.toString(), contains('--dry-run'));

      // Exit code 2 for missing --input
      final badArgs = await Process.run(dartBin, [
        'run',
        'tool/source_pack.dart',
        '--dry-run',
      ]);
      expect(badArgs.exitCode, 2);

      // Exit code 3 for missing file
      final missingFile = await Process.run(dartBin, [
        'run',
        'tool/source_pack.dart',
        '--input',
        p.join(tmpDir.path, 'nope.json'),
        '--dry-run',
      ]);
      expect(missingFile.exitCode, 3);

      // Dry run writes NOTHING to outDir and returns valid JSON report
      final dryRes = await Process.run(dartBin, [
        'run',
        'tool/source_pack.dart',
        '--input',
        inputFile.path,
        '--dry-run',
        '--mode',
        'share',
        '--license',
        'Apache-2.0',
      ]);
      expect(dryRes.exitCode, 0, reason: dryRes.stderr.toString());
      expect(await outDir.exists(), isFalse);
      final dryJson =
          jsonDecode(dryRes.stdout.toString()) as Map<String, dynamic>;
      expect(dryJson['dryRun'], isTrue);
      expect((dryJson['stats'] as Map)['exportedCount'], 2);

      // Formal run creates independent output directory and never modifies input
      final runRes = await Process.run(dartBin, [
        'run',
        'tool/source_pack.dart',
        '--input',
        inputFile.path,
        '--output',
        outDir.path,
        '--mode',
        'share',
        '--license',
        'Apache-2.0',
      ]);
      expect(runRes.exitCode, 0, reason: runRes.stderr.toString());
      expect(
        await File(p.join(outDir.path, 'sources.share.json')).exists(),
        isTrue,
      );
      expect(await File(p.join(outDir.path, 'report.json')).exists(), isTrue);
      expect(await inputFile.readAsString(), beforeText);
    });

    test('M5/M6 Dart bridge payload contract matches Kotlin engine schema and desktop reports unsupported JS capability before calling native channel while keeping OPDS runnable', () async {
      final jsSource = BookSource(
        id: 'src_bridge_1',
        name: '桥接契约测试源',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: baseUrl,
        searchUrlTemplate: '$baseUrl/search?q={{key}}',
        userAgent: 'LuminaBridgeUA/1.7',
        cookieHeader: 'sid=bridge_cookie',
        rateLimitDownload: true,
        ruleJson: jsonEncode(
          V170ReplayFixtures.legacyFlatLegado(baseUrl: baseUrl),
        ),
      );

      const engine = MangaSourceEngine();
      final payload = engine.buildSourcePayloadForTest(
        jsSource,
        globalUserAgentOverride: 'GlobalUA/1.0',
      );
      expect(payload['id'], 'src_bridge_1');
      expect(payload['baseUrl'], baseUrl);
      expect(payload['userAgent'], 'LuminaBridgeUA/1.7');
      expect(payload['cookieHeader'], 'sid=bridge_cookie');
      expect(payload['rateLimit'], isTrue);
      expect(payload['rules'], isA<Map>());
      expect((payload['rules'] as Map)['ruleSearch'], isA<Map>());

      if (!Platform.isAndroid) {
        await expectLater(
          engine.search(jsSource, 'star'),
          throwsA(isA<UnsupportedError>()),
        );
        final diag = SourceDiagnosticsService(
          bookSourceService: BookSourceService(client: http.Client()),
          isAndroidProvider: () => false,
          platformLabelProvider: () => 'Windows',
        );
        final jsReport = await diag.diagnosePipeline(jsSource);
        expect(jsReport.overallHealthy, isFalse);
        expect(
          jsReport.baseDiagnostic.outcome,
          DiagnosticOutcome.platformUnsupported,
        );
        expect(
          jsReport.stageOf(PipelineStage.detail).status,
          PipelineStageStatus.notExecuted,
        );

        final opds = BookSource.fromJson(
          V170ReplayFixtures.nativeOpds(baseUrl),
        );
        final opdsReport = await diag.diagnosePipeline(
          opds,
          probeQuery: 'paper',
        );
        expect(opdsReport.overallHealthy, isTrue);
      }
    });
  });
}
