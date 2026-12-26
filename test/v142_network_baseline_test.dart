import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/legado_rule_normalizer.dart';
import 'package:lumina_read/core/sources/manga_source_engine.dart';
import 'package:lumina_read/core/sources/source_import_export.dart';

/// Captures a sanitized summary of every HTTP request received by the local
/// mock server (never retains raw credentials/cookies in snapshots).
class _RecordedRequest {
  const _RecordedRequest({
    required this.method,
    required this.path,
    required this.queryParameters,
    required this.userAgent,
    required this.hasCookie,
    required this.hasAuthorization,
    required this.cookieValue,
    required this.authorizationValue,
  });

  final String method;
  final String path;
  final Map<String, String> queryParameters;
  final String userAgent;
  final bool hasCookie;
  final bool hasAuthorization;
  final String cookieValue;
  final String authorizationValue;

  Map<String, Object?> toSanitizedSummary() => {
    'method': method,
    'path': path,
    'queryKeys': queryParameters.keys.toList()..sort(),
    'userAgent': userAgent,
    'hasCookie': hasCookie,
    'hasAuthorization': hasAuthorization,
  };
}

void main() {
  late HttpServer server;
  late String baseUrl;
  final recorded = <_RecordedRequest>[];

  setUpAll(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://${server.address.address}:${server.port}';
    server.listen((HttpRequest req) async {
      final ua = req.headers.value(HttpHeaders.userAgentHeader) ?? '';
      final cookie = req.headers.value(HttpHeaders.cookieHeader) ?? '';
      final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
      recorded.add(
        _RecordedRequest(
          method: req.method,
          path: req.uri.path,
          queryParameters: req.uri.queryParameters,
          userAgent: ua,
          hasCookie: cookie.isNotEmpty,
          hasAuthorization: auth.isNotEmpty,
          cookieValue: cookie,
          authorizationValue: auth,
        ),
      );

      switch (req.uri.path) {
        case '/opds':
        case '/opds/search':
          req.response.headers.contentType = ContentType(
            'application',
            'atom+xml',
            charset: 'utf-8',
          );
          req.response.write('''
<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <id>urn:book:1</id>
    <title>克莱因壶</title>
    <author><name>冈岛二人</name></author>
    <summary>虚拟现实悬疑经典</summary>
    <link rel="http://opds-spec.org/image" href="/covers/klein.jpg" type="image/jpeg"/>
    <link rel="http://opds-spec.org/acquisition" href="/files/klein.epub" type="application/epub+zip"/>
  </entry>
  <entry>
    <id>urn:book:2</id>
    <title>银河铁道之夜</title>
    <author><name>宫泽贤治</name></author>
    <link rel="http://opds-spec.org/acquisition" href="/files/night.mobi" type="application/x-mobipocket-ebook"/>
  </entry>
</feed>
''');
        case '/gutendex':
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'results': [
                {
                  'id': 84,
                  'title': 'Frankenstein',
                  'authors': [
                    {'name': 'Shelley, Mary'},
                  ],
                  'languages': ['en'],
                  'subjects': ['Science fiction', 'Gothic'],
                  'formats': {
                    'application/epub+zip': '$baseUrl/files/84.epub',
                    'image/jpeg': '$baseUrl/covers/84.jpg',
                  },
                },
                {
                  'id': 1342,
                  'title': 'Pride and Prejudice',
                  'authors': [
                    {'name': 'Austen, Jane'},
                  ],
                  'languages': ['en'],
                  'subjects': ['Fiction'],
                  'formats': {
                    'text/plain; charset=utf-8': '$baseUrl/files/1342.txt',
                  },
                },
              ],
            }),
          );
        case '/custom/api':
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'data': {
                'items': [
                  {
                    'meta': {'title': '三体', 'author': '刘慈欣'},
                    'cover': '/covers/threebody.webp',
                    'files': {'main': '/files/threebody.azw3'},
                  },
                  {
                    'meta': {'title': '球状闪电', 'author': '刘慈欣'},
                    'files': {'main': '/files/ball.epub'},
                  },
                ],
              },
            }),
          );
        default:
          req.response.statusCode = HttpStatus.notFound;
          req.response.write('Not Found');
      }
      await req.response.close();
    });
  });

  setUp(recorded.clear);

  tearDownAll(() async {
    await server.close(force: true);
  });

  group('v1.4.2 baseline contracts via local mock HTTP server', () {
    test('OPDS browse & search preserves order, headers and credentials', () async {
      final service = BookSourceService();
      final source = BookSource(
        id: 'opds_base',
        name: 'Mock OPDS',
        description: 'baseline',
        type: BookSourceType.opds,
        baseUrl: '$baseUrl/opds',
        searchUrlTemplate: '$baseUrl/opds/search?q={query}',
        cookieHeader: 'sid=abc',
        authUsername: 'alice',
        authPassword: 'secret',
      );

      final entries = await service.searchOrBrowse(source, query: '克莱因');
      expect(entries.map((e) => e.title).toList(), ['克莱因壶', '银河铁道之夜']);
      expect(entries.map((e) => e.formatExtension).toList(), ['epub', 'mobi']);
      expect(entries.first.coverUrl, '$baseUrl/covers/klein.jpg');
      expect(entries.first.downloadUrl, '$baseUrl/files/klein.epub');

      expect(recorded.length, 1);
      final req = recorded.single;
      expect(req.toSanitizedSummary(), {
        'method': 'GET',
        'path': '/opds/search',
        'queryKeys': ['q'],
        'userAgent': BookSource.defaultUserAgent,
        'hasCookie': true,
        'hasAuthorization': true,
      });
      expect(req.queryParameters['q'], '克莱因');
      expect(req.cookieValue, 'sid=abc');
      expect(
        req.authorizationValue,
        'Basic ${base64Encode(utf8.encode('alice:secret'))}',
      );
    });

    test('Gutendex JSON baseline preserves format preference and order', () async {
      final service = BookSourceService();
      final source = BookSource(
        id: 'gutenberg_base',
        name: 'Mock Gutendex',
        description: 'baseline',
        type: BookSourceType.gutendex,
        baseUrl: '$baseUrl/gutendex',
        searchUrlTemplate: '$baseUrl/gutendex?search={query}',
      );

      final entries = await service.searchOrBrowse(source, query: 'mary');
      expect(entries.map((e) => e.title).toList(), [
        'Frankenstein',
        'Pride and Prejudice',
      ]);
      expect(entries.map((e) => e.formatExtension).toList(), ['epub', 'txt']);
      expect(recorded.single.userAgent, BookSource.defaultUserAgent);
    });

    test('Custom JSON baseline resolves dot paths, relative URLs and source UA', () async {
      final service = BookSourceService();
      final source = BookSource(
        id: 'custom_base',
        name: 'Mock JSON',
        description: 'baseline',
        type: BookSourceType.customJson,
        baseUrl: '$baseUrl/custom/api',
        searchUrlTemplate: '$baseUrl/custom/api?q={query}',
        listPath: 'data.items',
        titleKey: 'meta.title',
        authorKey: 'meta.author',
        coverKey: 'cover',
        downloadUrlKey: 'files.main',
        userAgent: 'CustomSourceUA/2.0',
      );

      final entries = await service.searchOrBrowse(source, query: '刘慈欣');
      expect(entries.map((e) => e.title).toList(), ['三体', '球状闪电']);
      expect(entries.map((e) => e.formatExtension).toList(), ['azw3', 'epub']);
      expect(entries.first.coverUrl, '$baseUrl/covers/threebody.webp');
      expect(recorded.single.userAgent, 'CustomSourceUA/2.0');
    });

    test('Legacy flat Legado rule pack normalizes and builds stable engine payload', () {
      const legacyPayload = '''
[
  {
    "bookSourceName": "测试旧版平铺图源",
    "bookSourceUrl": "https://manga.example.test",
    "bookSourceGroup": "漫画",
    "httpUserAgent": "LegacyRuleUA/1.5",
    "ruleSearchUrl": "https://manga.example.test/s?k={{key}}",
    "ruleSearchList": ".list .item",
    "ruleSearchName": ".title@text",
    "ruleSearchNoteUrl": "a@href",
    "ruleChapterList": ".toc a",
    "ruleChapterName": "text",
    "ruleContentUrl": "href",
    "ruleBookContent": ".pages img@data-src"
  }
]
''';
      final previews = SourceImportExport.parseRawPayload(legacyPayload);
      expect(previews.length, 1);
      final source = previews.single.source;
      expect(source.type, BookSourceType.legadoJs);
      expect(source.userAgent, 'LegacyRuleUA/1.5');

      final normalized = LegadoRuleNormalizer.normalize(
        jsonDecode(source.ruleJson) as Map<String, dynamic>,
      );
      expect((normalized['ruleSearch'] as Map)['bookList'], '.list .item');
      expect((normalized['ruleToc'] as Map)['chapterList'], '.toc a');
      expect((normalized['ruleContent'] as Map)['content'], '.pages img@data-src');

      final engine = const MangaSourceEngine();
      final payload = engine.buildSourcePayloadForTest(source);
      expect(payload['baseUrl'], 'https://manga.example.test');
      expect((payload['headers'] as Map)['User-Agent'], 'LegacyRuleUA/1.5');
      expect((payload['rules'] as Map)['httpUserAgent'], 'LegacyRuleUA/1.5');
    });
  });
}
