import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/adapters/book_payload_validator.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/source_import_export.dart';

BookSource _zlibSource() => const BookSource(
  id: 'zlib_test',
  name: 'Z-Library 中文',
  description: '',
  type: BookSourceType.customJson,
  baseUrl: 'https://example.com',
  searchUrlTemplate: '/eapi/book/search',
  listPath: 'books',
  titleKey: 'title',
  authorKey: 'author',
  coverKey: 'cover',
  downloadUrlKey: 'file',
  formatKey: 'extension',
  cookieHeader: 'remix_userid=1; remix_userkey=test-key',
  ruleJson:
      '{"engine":"zlibrary","searchPath":"/eapi/book/search","popularPath":"/eapi/book/most-popular"}',
);

/// Builds a minimal, structurally valid EPUB archive parseable by Folilume.
Uint8List _buildMinimalValidEpub({String title = '三体'}) {
  final archive = Archive();
  void addStr(String name, String text) {
    final bytes = utf8.encode(text);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  addStr('mimetype', 'application/epub+zip');
  addStr(
    'META-INF/container.xml',
    '<?xml version="1.0" encoding="UTF-8"?>'
        '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
        '<rootfiles><rootfile full-path="OEBPS/content.opf" '
        'media-type="application/oebps-package+xml"/></rootfiles></container>',
  );
  addStr(
    'OEBPS/content.opf',
    '<?xml version="1.0" encoding="UTF-8"?>'
        '<package xmlns="http://www.idpf.org/2007/opf" version="3.0">'
        '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
        '<dc:title>$title</dc:title><dc:creator>测试作者</dc:creator></metadata>'
        '<manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>'
        '<spine><itemref idref="c1"/></spine></package>',
  );
  addStr(
    'OEBPS/ch1.xhtml',
    '<?xml version="1.0" encoding="UTF-8"?>'
        '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>$title</title></head>'
        '<body><h1>第一章</h1><p>这是一本用于测试验证的原创最小 EPUB 正文。</p></body></html>',
  );
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

void main() {
  test('Z-Library eAPI search parses books and builds file endpoint', () async {
    final client = MockClient((request) async {
      expect(request.method, 'POST');
      expect(request.url.path, '/eapi/book/search');
      expect(request.bodyFields['message'], '三体');
      expect(request.bodyFields['limit'], '30');
      return http.Response(
        jsonEncode({
          'success': 1,
          'books': [
            {
              'id': '123',
              'hash': 'hash123',
              'title': '三体',
              'author': '刘慈欣',
              'year': '2008',
              'language': 'chinese',
              'filesize': '2.4 MB',
              'extension': 'epub',
              'cover': '/cover/123.jpg',
              'href': '/book/123/hash123/san-ti.html',
            },
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final service = BookSourceService(client: client);
    final entries = await service.searchOrBrowse(_zlibSource(), query: '三体');
    expect(entries, hasLength(1));
    expect(entries.first.title, '三体');
    expect(entries.first.author, '刘慈欣');
    expect(entries.first.formatExtension, 'epub');
    expect(entries.first.coverUrl, 'https://example.com/cover/123.jpg');
    expect(
      entries.first.downloadUrl,
      'https://example.com/eapi/book/123/hash123/file',
    );
  });

  test('Z-Library file endpoint resolves downloadLink and returns bytes', () async {
    final fileBytes = _buildMinimalValidEpub(title: '三体');
    final client = MockClient((request) async {
      if (request.url.path == '/eapi/book/123/hash123/file') {
        return http.Response(
          jsonEncode({
            'success': 1,
            'file': {
              'downloadLink': 'https://example.com/files/book.epub',
            },
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.url.path == '/files/book.epub') {
        return http.Response.bytes(
          fileBytes,
          200,
          headers: {'content-type': 'application/epub+zip'},
        );
      }
      return http.Response('not found', 404);
    });
    final service = BookSourceService(client: client);
    final bytes = await service.downloadBytes(
      'https://example.com/eapi/book/123/hash123/file',
      source: _zlibSource(),
    );
    expect(bytes, fileBytes);
  });

  test('Z-Library file endpoint rejects truncated 5-byte ZIP header', () async {
    final truncatedZip = Uint8List.fromList([0x50, 0x4b, 0x03, 0x04, 0x01]);
    final client = MockClient((request) async {
      if (request.url.path == '/eapi/book/123/hash123/file') {
        return http.Response(
          jsonEncode({
            'success': 1,
            'file': {
              'downloadLink': 'https://example.com/files/book.epub',
            },
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.url.path == '/files/book.epub') {
        return http.Response.bytes(
          truncatedZip,
          200,
          headers: {'content-type': 'application/epub+zip'},
        );
      }
      return http.Response('not found', 404);
    });
    final service = BookSourceService(client: client);
    await expectLater(
      service.downloadBytes(
        'https://example.com/eapi/book/123/hash123/file',
        source: _zlibSource(),
      ),
      throwsA(isA<InvalidBookPayloadException>()),
    );
  });

  test('Synthetic credential-free Z-Library JSON imports cleanly', () {
    final syntheticPayload = jsonEncode([
      {
        'id': 'synth_zlib',
        'name': 'Synthetic ZLib Demo',
        'description': 'Credential-free synthetic source for clean-clone CI',
        'type': 'custom_json',
        'baseUrl': 'https://books.invalid',
        'searchUrlTemplate': '/eapi/book/search',
        'listPath': 'books',
        'titleKey': 'title',
        'authorKey': 'author',
        'coverKey': 'cover',
        'downloadUrlKey': 'file',
        'formatKey': 'extension',
        'ruleJson':
            '{"engine":"zlibrary","searchPath":"/eapi/book/search","popularPath":"/eapi/book/most-popular"}',
      },
    ]);
    final previews = SourceImportExport.parseRawPayload(syntheticPayload);
    expect(previews, hasLength(1));
    final imported = previews.first.source;
    expect(imported.type, BookSourceType.customJson);
    expect(imported.baseUrl, 'https://books.invalid');
    expect(imported.authUsername, isEmpty);
    expect(imported.authPassword, isEmpty);
    expect(imported.cookieHeader, isEmpty);
    expect(imported.ruleJson, contains('"zlibrary"'));
    expect(imported.ruleJson, contains('/eapi/book/most-popular'));
  });

  test('Z-Library source JSON imports as a native book source', () {
    final raw = File(
      'exports/Z-Library_书源.json',
    ).readAsStringSync();
    final previews = SourceImportExport.parseRawPayload(raw);
    expect(previews, hasLength(1));
    expect(previews.first.source.type, BookSourceType.customJson);
    expect(previews.first.source.baseUrl, 'https://z-library.ec');
    expect(
      previews.first.source.ruleJson.contains('"zlibrary"'),
      isTrue,
    );
    expect(
      previews.first.source.ruleJson.contains('/eapi/book/most-popular'),
      isTrue,
    );
  }, skip: !File('exports/Z-Library_书源.json').existsSync());

  test('Z-Library anonymous home fills missing format via book detail', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/eapi/book/most-popular') {
        return http.Response(
          jsonEncode({
            'success': 1,
            'books': [
              {
                'id': 123,
                'hash': 'hash123',
                'title': 'Popular Book',
                'author': 'Some Author',
                'cover': '/cover/123.jpg',
                'url': '/book/hash123/popular-book.html',
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.url.path == '/eapi/book/123/hash123') {
        return http.Response(
          jsonEncode({
            'success': 1,
            'book': {'extension': 'pdf'},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('not found', 404);
    });
    final service = BookSourceService(client: client);
    final entries = await service.searchOrBrowse(_zlibSource(), query: '');
    expect(entries, hasLength(1));
    expect(entries.first.title, 'Popular Book');
    expect(entries.first.formatExtension, 'pdf');
    expect(entries.first.coverUrl, 'https://example.com/cover/123.jpg');
  });

  test('Z-Library login stores remix cookies before search', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/eapi/user/login') {
        return http.Response(
          jsonEncode({
            'success': 1,
            'user': {'id': 'u1', 'remix_userkey': 'k1'},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.url.path == '/eapi/book/search') {
        expect(request.headers['cookie'], contains('remix_userid=u1'));
        expect(request.headers['cookie'], contains('remix_userkey=k1'));
        return http.Response(
          jsonEncode({
            'success': 1,
            'books': [
              {
                'id': '456',
                'hash': 'hash456',
                'title': 'Logged In Search',
                'author': 'Author',
                'extension': 'epub',
                'url': '/book/hash456/logged-in-search.html',
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('not found', 404);
    });
    final source = _zlibSource().copyWith(
      cookieHeader: '',
      authUsername: 'reader@example.com',
      authPassword: 'correct-password',
    );
    final service = BookSourceService(client: client);
    final entries = await service.searchOrBrowse(source, query: '三体');
    expect(entries, hasLength(1));
    expect(entries.first.title, 'Logged In Search');
  });
}
