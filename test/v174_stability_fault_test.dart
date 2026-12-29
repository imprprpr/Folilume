import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/adapters/book_payload_validator.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/image_request_headers.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/sources/source_auth_policy.dart';
import 'package:lumina_read/core/sources/source_cookie_store.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';

BookSource _zlibSource({
  String id = 'zlib_fault',
  String baseUrl = 'https://books.invalid',
  String searchUrlTemplate = '/eapi/book/search',
  String ruleJson =
      '{"engine":"zlibrary","searchPath":"/eapi/book/search","popularPath":"/eapi/book/most-popular"}',
  String authUsername = 'alice@example.invalid',
  String authPassword = 'secret-alice-password',
  String cookieHeader = '',
  bool enabled = true,
  bool rateLimitDownload = false,
}) => BookSource(
  id: id,
  name: 'Synthetic ZLib',
  description: '',
  type: BookSourceType.customJson,
  baseUrl: baseUrl,
  searchUrlTemplate: searchUrlTemplate,
  listPath: 'books',
  titleKey: 'title',
  authorKey: 'author',
  coverKey: 'cover',
  downloadUrlKey: 'file',
  formatKey: 'extension',
  ruleJson: ruleJson,
  authUsername: authUsername,
  authPassword: authPassword,
  cookieHeader: cookieHeader,
  enabled: enabled,
  rateLimitDownload: rateLimitDownload,
);

Uint8List _minimalValidEpub({String title = '合成测试书'}) {
  final archive = Archive();
  void addText(String path, String content) {
    final data = utf8.encode(content);
    archive.addFile(ArchiveFile(path, data.length, data));
  }

  addText('mimetype', 'application/epub+zip');
  addText(
    'META-INF/container.xml',
    '<?xml version="1.0" encoding="UTF-8"?>'
        '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
        '<rootfiles><rootfile full-path="OEBPS/content.opf" '
        'media-type="application/oebps-package+xml"/></rootfiles></container>',
  );
  addText(
    'OEBPS/content.opf',
    '<?xml version="1.0" encoding="UTF-8"?>'
        '<package xmlns="http://www.idpf.org/2007/opf" version="3.0">'
        '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
        '<dc:title>$title</dc:title><dc:creator>合成作者</dc:creator></metadata>'
        '<manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>'
        '<spine><itemref idref="c1"/></spine></package>',
  );
  addText(
    'OEBPS/ch1.xhtml',
    '<?xml version="1.0" encoding="UTF-8"?>'
        '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>$title</title></head>'
        '<body><h1>第一章</h1><p>合成电子书正文内容，用于验证下载与入库完整性。</p></body></html>',
  );
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Uint8List _minimalValidPdf() => Uint8List.fromList(
  utf8.encode(
    '%PDF-1.4\n'
    '1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n'
    '2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n'
    '3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >> endobj\n'
    'trailer << /Root 1 0 R >>\n%%EOF\n',
  ),
);

/// Streamed mock client capable of simulating slow headers and slow chunked
/// body delivery to verify shared timeout budget and underlying stream abort.
class _SlowStreamClient extends http.BaseClient {
  _SlowStreamClient({
    required this.headerDelay,
    required this.chunkDelay,
    required this.chunks,
  });

  final Duration headerDelay;
  final Duration chunkDelay;
  final List<List<int>> chunks;
  int streamCancelledCount = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (headerDelay > Duration.zero) {
      await Future<void>.delayed(headerDelay);
    }
    final controller = StreamController<List<int>>();
    controller.onCancel = () {
      streamCancelledCount++;
    };
    unawaited(() async {
      for (final chunk in chunks) {
        if (controller.isClosed) return;
        if (chunkDelay > Duration.zero) {
          await Future<void>.delayed(chunkDelay);
        }
        if (controller.isClosed) return;
        controller.add(chunk);
      }
      if (!controller.isClosed) {
        await controller.close();
      }
    }());
    return http.StreamedResponse(
      controller.stream,
      200,
      headers: const {'content-type': 'application/json'},
      request: request,
    );
  }
}

class _DirectHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('A · P1-01 Session Epoch, Account Switch, Disable, Delete & Cancel', () {
    test('clearSession discards late Set-Cookie and JSON remix cookies with zero follow-up search', () async {
      final jar = SourceCookieStore();
      final loginSent = Completer<void>();
      final loginResp = Completer<http.Response>();
      var searchRequests = 0;

      final service = BookSourceService(
        cookieStore: jar,
        client: MockClient((r) async {
          if (r.url.path == '/eapi/user/login') {
            loginSent.complete();
            return loginResp.future;
          }
          if (r.url.path == '/eapi/book/search') {
            searchRequests++;
          }
          return http.Response('{"success":1,"books":[]}', 200);
        }),
      );

      final src = _zlibSource();
      final future = service.searchOrBrowse(src, query: 'probe');
      await loginSent.future;

      service.clearSession(src.id);
      loginResp.complete(
        http.Response(
          '{"success":1,"user":{"id":"stale_uid","remix_userkey":"stale_key"}}',
          200,
          headers: {
            'content-type': 'application/json',
            'set-cookie': 'sid=stale_sid; Path=/; Secure',
          },
        ),
      );

      await expectLater(future, throwsA(isA<RequestCancelledException>()));
      expect(
        jar.cookieHeaderFor(source: src, uri: Uri.parse(src.baseUrl)),
        isEmpty,
      );
      expect(jar.hasRuntimeSession(src.id), isFalse);
      expect(searchRequests, 0);
    });

    test('account switch A -> B discards late A login while B works cleanly', () async {
      final jar = SourceCookieStore();
      final aliceLoginSent = Completer<void>();
      final aliceLoginResp = Completer<http.Response>();
      final searchCookies = <String>[];

      final service = BookSourceService(
        cookieStore: jar,
        client: MockClient((r) async {
          if (r.url.path == '/eapi/user/login') {
            final email = r.bodyFields['email'];
            if (email == 'alice@example.invalid') {
              aliceLoginSent.complete();
              return aliceLoginResp.future;
            }
            if (email == 'bob@example.invalid') {
              return http.Response(
                '{"success":1,"user":{"id":"bob_uid","remix_userkey":"bob_key"}}',
                200,
                headers: {
                  'content-type': 'application/json',
                  'set-cookie': 'sid=bob_sid; Path=/; Secure',
                },
              );
            }
          }
          if (r.url.path == '/eapi/book/search') {
            searchCookies.add(r.headers['cookie'] ?? '');
            return http.Response(
              jsonEncode({
                'success': 1,
                'books': [
                  {
                    'id': '99',
                    'hash': 'h99',
                    'title': 'Bob Result',
                    'author': 'Author',
                    'extension': 'epub',
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response('{}', 404);
        }),
      );

      final aliceSrc = _zlibSource(
        authUsername: 'alice@example.invalid',
        authPassword: 'pwA',
      );
      final bobSrc = _zlibSource(
        authUsername: 'bob@example.invalid',
        authPassword: 'pwB',
      );

      final aliceFuture = service.searchOrBrowse(aliceSrc, query: 'fromA');
      final aliceResult = aliceFuture.then<Object?>(
        (v) => v,
        onError: (Object e) => e,
      );
      await aliceLoginSent.future;

      // User switches account from A to B (clears session & bumps epoch)
      service.clearSession(aliceSrc.id);
      final bobEntries = await service.searchOrBrowse(bobSrc, query: 'fromB');
      expect(bobEntries, hasLength(1));
      expect(bobEntries.first.title, 'Bob Result');

      // Delayed Account A response finally returns -> MUST be discarded!
      aliceLoginResp.complete(
        http.Response(
          '{"success":1,"user":{"id":"alice_uid","remix_userkey":"alice_key"}}',
          200,
          headers: {
            'content-type': 'application/json',
            'set-cookie': 'sid=alice_sid; Path=/; Secure',
          },
        ),
      );

      expect(await aliceResult, isA<RequestCancelledException>());

      // Bob's session MUST remain completely untouched and usable!
      final activeCookie = jar.cookieHeaderFor(
        source: bobSrc,
        uri: Uri.parse(bobSrc.baseUrl),
      );
      expect(activeCookie, contains('remix_userid=bob_uid'));
      expect(activeCookie, contains('remix_userkey=bob_key'));
      expect(activeCookie, isNot(contains('alice')));
      expect(searchCookies, hasLength(1));
      expect(searchCookies.single, contains('bob_uid'));
    });

    test('disabling or deleting a source during pending login drops cookies and prevents UI pollution', () async {
      final tmp = Directory.systemTemp.createTempSync('folilume_v174_disable_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final store = LibraryStore(directory: tmp);
      final jar = SourceCookieStore();

      for (final action in ['disable', 'delete']) {
        final loginSent = Completer<void>();
        final loginResp = Completer<http.Response>();
        var searchCount = 0;

        final mockClient = MockClient((r) async {
          if (r.url.path == '/eapi/user/login') {
            if (!loginSent.isCompleted) loginSent.complete();
            return loginResp.future;
          }
          if (r.url.path == '/eapi/book/search') {
            searchCount++;
          }
          return http.Response(
            '{"success":1,"books":[{"id":"1","hash":"h1","title":"Stale","extension":"epub"}]}',
            200,
          );
        });

        final container = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            sourceCookieStoreProvider.overrideWithValue(jar),
            bookSourceServiceProvider.overrideWith(
              (ref) => BookSourceService(
                client: mockClient,
                cookieStore: jar,
                scheduler: ref.read(sourceRequestSchedulerProvider),
                hasPersistedSource: (id) =>
                    ref.read(bookSourcesProvider).any((s) => s.id == id),
                isSessionScopeValid: (id, expectedKey) {
                  final cur = ref
                      .read(bookSourcesProvider)
                      .cast<BookSource?>()
                      .firstWhere((s) => s?.id == id, orElse: () => null);
                  if (cur == null || !cur.enabled) return false;
                  return SourceAuthPolicy.accountFingerprint(cur) == expectedKey;
                },
              ),
            ),
          ],
        );
        addTearDown(container.dispose);

        final src = _zlibSource(id: 'src_$action');
        await container.read(bookSourcesProvider.notifier).addSource(src);
        container.read(discoverProvider.notifier).selectSource(src.id);

        final searchFuture = container
            .read(discoverProvider.notifier)
            .search(query: 'stale');
        await loginSent.future;

        if (action == 'disable') {
          await container
              .read(bookSourcesProvider.notifier)
              .toggleEnabled(src.id, false);
        } else {
          await container
              .read(bookSourcesProvider.notifier)
              .removeSource(src.id);
        }

        loginResp.complete(
          http.Response(
            '{"success":1,"user":{"id":"u_$action","remix_userkey":"k_$action"}}',
            200,
          ),
        );
        await searchFuture;

        expect(jar.hasRuntimeSession(src.id), isFalse, reason: action);
        expect(searchCount, 0, reason: action);
        expect(container.read(discoverProvider).results, isEmpty, reason: action);
      }
    });

    test('explicit token cancellation during login writes zero cookies and sends zero follow-up requests', () async {
      final jar = SourceCookieStore();
      final loginSent = Completer<void>();
      final loginResp = Completer<http.Response>();
      var searchCalls = 0;

      final service = BookSourceService(
        cookieStore: jar,
        client: MockClient((r) async {
          if (r.url.path == '/eapi/user/login') {
            loginSent.complete();
            return loginResp.future;
          }
          searchCalls++;
          return http.Response('{"success":1,"books":[]}', 200);
        }),
      );

      final token = RequestToken(timeout: const Duration(seconds: 5));
      final src = _zlibSource();
      final fut = service.searchOrBrowse(src, query: 'probe', token: token);
      await loginSent.future;
      token.cancel(reason: 'user_cancelled');
      loginResp.complete(
        http.Response(
          '{"success":1,"user":{"id":"cancelled_u","remix_userkey":"cancelled_k"}}',
          200,
        ),
      );

      await expectLater(fut, throwsA(isA<RequestCancelledException>()));
      expect(jar.hasRuntimeSession(src.id), isFalse);
      expect(searchCalls, 0);
    });
  });

  group('B · P1-03 ImageRequestHeaders & Cover Download Auth Isolation', () {
    test('session-login source never emits Basic Auth on covers, retries, snapshots, or downloads while preserving valid same-origin HTTPS session cookies', () async {
      final jar = SourceCookieStore();
      final src = _zlibSource(
        authUsername: 'reader@example.invalid',
        authPassword: 'super-secret-password',
      );
      jar.setScriptCookie(
        src.id,
        Uri.parse(src.baseUrl),
        'remix_userid=42; remix_userkey=tok42',
        secure: true,
      );

      // 1. Same-origin HTTPS cover (Discover / Home / Carousel / Retry)
      final sameOrigin = ImageRequestHeaders.resolve(
        imageUrl: 'https://books.invalid/cover/1.jpg',
        source: src,
        cookieStore: jar,
        retryAttempt: 1,
        sessionRevision: 2,
      );
      expect(
        sameOrigin.headers.keys.any((k) => k.toLowerCase() == 'authorization'),
        isFalse,
      );
      expect(sameOrigin.headers['Cookie'], contains('remix_userid=42'));
      expect(sameOrigin.cacheScope, contains('r2|a1'));

      // 2. Stale Basic Auth in perImageHeaders is stripped for session-login source
      final withStaleBasic = ImageRequestHeaders.resolve(
        imageUrl: 'https://books.invalid/cover/2.jpg',
        source: src,
        cookieStore: jar,
        perImageHeaders: const {'Authorization': 'Basic ZmFrZTpkdW1teQ=='},
      );
      expect(
        withStaleBasic.headers.keys.any(
          (k) => k.toLowerCase() == 'authorization',
        ),
        isFalse,
      );

      // 3. Cross-origin CDN cover gets ZERO Cookie and ZERO Authorization
      final crossCdn = ImageRequestHeaders.resolve(
        imageUrl: 'https://cdn.other.invalid/cover/1.jpg',
        source: src,
        cookieStore: jar,
      );
      expect(
        crossCdn.headers.keys.any(
          (k) => k.toLowerCase() == 'authorization' || k.toLowerCase() == 'cookie',
        ),
        isFalse,
      );

      // 4. Downgraded HTTP cover gets ZERO Cookie and ZERO Authorization
      final httpDowngrade = ImageRequestHeaders.resolve(
        imageUrl: 'http://books.invalid/cover/1.jpg',
        source: src,
        cookieStore: jar,
      );
      expect(
        httpDowngrade.headers.keys.any(
          (k) => k.toLowerCase() == 'authorization' || k.toLowerCase() == 'cookie',
        ),
        isFalse,
      );

      // 5. Legacy snapshot (source == null) strips cross-origin credentials
      final legacyCross = ImageRequestHeaders.resolve(
        imageUrl: 'https://cdn.other.invalid/cover/1.jpg',
        source: null,
        legacySnapshotHeaders: const {
          'Referer': 'https://books.invalid/',
          'Cookie': 'remix_userid=42',
          'Authorization': 'Basic ZmFrZTpkdW1teQ==',
        },
      );
      expect(
        legacyCross.headers.keys.any(
          (k) => k.toLowerCase() == 'authorization' || k.toLowerCase() == 'cookie',
        ),
        isFalse,
      );

      // 6. downloadOptionalCover also strips Basic Auth and cross-origin Cookie
      final observedCoverHeaders = <String, Map<String, String>>{};
      final svc = BookSourceService(
        cookieStore: jar,
        client: MockClient((r) async {
          observedCoverHeaders[r.url.toString()] = Map<String, String>.from(
            r.headers,
          );
          return http.Response.bytes(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]), 200);
        }),
      );
      await svc.downloadOptionalCover(
        'https://books.invalid/cover/dl.jpg',
        source: src,
      );
      await svc.downloadOptionalCover(
        'https://cdn.other.invalid/cover/dl.jpg',
        source: src,
      );
      expect(
        observedCoverHeaders['https://books.invalid/cover/dl.jpg']!.keys.any(
          (k) => k.toLowerCase() == 'authorization',
        ),
        isFalse,
      );
      expect(
        observedCoverHeaders['https://books.invalid/cover/dl.jpg']!['Cookie'],
        contains('remix_userid=42'),
      );
      expect(
        observedCoverHeaders['https://cdn.other.invalid/cover/dl.jpg']!.keys
            .any(
              (k) =>
                  k.toLowerCase() == 'authorization' ||
                  k.toLowerCase() == 'cookie',
            ),
        isFalse,
      );
    });

    test('ordinary Basic Auth OPDS and customJson sources preserve same-origin Basic Auth', () {
      const opdsBasic = BookSource(
        id: 'opds_basic',
        name: 'Komga OPDS',
        description: '',
        type: BookSourceType.opds,
        baseUrl: 'https://komga.invalid/opds/v1.2/catalog',
        searchUrlTemplate: 'https://komga.invalid/opds/v1.2/search?q={query}',
        authUsername: 'komga_user',
        authPassword: 'komga_password',
      );
      final same = ImageRequestHeaders.resolve(
        imageUrl: 'https://komga.invalid/api/v1/books/1/thumbnail',
        source: opdsBasic,
      );
      expect(same.headers['Authorization'], startsWith('Basic '));

      final cross = ImageRequestHeaders.resolve(
        imageUrl: 'https://cdn.external.invalid/thumb.jpg',
        source: opdsBasic,
      );
      expect(
        cross.headers.keys.any((k) => k.toLowerCase() == 'authorization'),
        isFalse,
      );
    });
  });

  group('C · P2-01 BookPayloadValidator & End-to-End Synthetic Vault Import', () {
    test('rejects HTML, disguised MIME HTML, error JSON, empty, truncated, bad status, and oversized on both direct and 2-hop responses', () async {
      final authSrc = _zlibSource(
        authUsername: '',
        authPassword: '',
        cookieHeader: 'remix_userid=1; remix_userkey=valid_key',
      );

      final badCases = <String, http.Response>{
        'http_403': http.Response('forbidden', 403),
        'http_204': http.Response('', 204),
        'html_200': http.Response(
          '<!DOCTYPE html><html><body><form><input type="password"/></form></body></html>',
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        ),
        'disguised_html_as_epub': http.Response(
          '<html><title>Sign in</title><body>please sign in</body></html>',
          200,
          headers: {'content-type': 'application/epub+zip'},
        ),
        'error_json_disguised_octet': http.Response(
          '{"success":0,"error":"daily limit reached"}',
          200,
          headers: {'content-type': 'application/octet-stream'},
        ),
        'empty_body': http.Response.bytes(
          Uint8List(0),
          200,
          headers: {'content-type': 'application/epub+zip'},
        ),
        'truncated_5byte_zip': http.Response.bytes(
          Uint8List.fromList([0x50, 0x4b, 0x03, 0x04, 0x01]),
          200,
          headers: {'content-type': 'application/epub+zip'},
        ),
        'truncated_pdf_no_eof': http.Response.bytes(
          Uint8List.fromList(utf8.encode('%PDF-1.4\n1 0 obj << /Type /Catalog >> endobj\n' * 3)),
          200,
          headers: {'content-type': 'application/pdf'},
        ),
        'content_length_mismatch': http.Response.bytes(
          _minimalValidPdf(),
          200,
          headers: {
            'content-type': 'application/pdf',
            'content-length': '${_minimalValidPdf().length + 100}',
          },
        ),
      };

      for (final entry in badCases.entries) {
        // Test 2-hop CDN payload path
        final twoHopSvc = BookSourceService(
          client: MockClient((r) async {
            if (r.url.path == '/eapi/book/1/h1/file') {
              return http.Response(
                jsonEncode({
                  'success': 1,
                  'file': {'downloadLink': 'https://cdn.public.invalid/file.epub'},
                }),
                200,
                headers: {'content-type': 'application/json'},
              );
            }
            return entry.value;
          }),
        );
        await expectLater(
          twoHopSvc.downloadBytes(
            'https://books.invalid/eapi/book/1/h1/file',
            source: authSrc,
          ),
          throwsA(isA<Exception>()),
          reason: '2-hop ${entry.key} must fail',
        );

        // Test direct payload path (skip error_json which triggers 2-hop JSON parse)
        if (entry.key != 'error_json_disguised_octet') {
          final directSvc = BookSourceService(
            client: MockClient((r) async => entry.value),
          );
          await expectLater(
            directSvc.downloadBytes(
              'https://books.invalid/eapi/book/1/h1/file',
              source: authSrc,
            ),
            throwsA(isA<Exception>()),
            reason: 'direct ${entry.key} must fail',
          );
        }
      }

      // Valid minimal PDF & valid UTF-8 TXT pass cleanly
      final pdfBytes = _minimalValidPdf();
      final pdfSvc = BookSourceService(
        client: MockClient(
          (r) async => http.Response.bytes(
            pdfBytes,
            200,
            headers: {'content-type': 'application/pdf'},
          ),
        ),
      );
      expect(
        await pdfSvc.downloadBytes(
          'https://books.invalid/eapi/book/2/h2/file',
          source: authSrc,
          expectedExtension: 'pdf',
        ),
        pdfBytes,
      );

      final txtBytes = Uint8List.fromList(utf8.encode('第一章 序幕\n这是合法的纯文本电子书。'));
      final txtSvc = BookSourceService(
        client: MockClient(
          (r) async => http.Response.bytes(
            txtBytes,
            200,
            headers: {'content-type': 'text/plain; charset=utf-8'},
          ),
        ),
      );
      expect(
        await txtSvc.downloadBytes(
          'https://books.invalid/eapi/book/3/h3/file',
          source: authSrc,
          expectedExtension: 'txt',
        ),
        txtBytes,
      );
    });

    test('end-to-end downloadAndImport rejects invalid HTML without writing vault, overwriting books, or leaving temp files; valid EPUB imports cleanly', () async {
      final tmpVault = Directory.systemTemp.createTempSync('folilume_v174_vault_');
      addTearDown(() => tmpVault.deleteSync(recursive: true));
      final store = LibraryStore(directory: tmpVault);

      // Seed existing book in synthetic vault
      final existingEpub = _minimalValidEpub(title: '既有藏书');
      final existingBook = await store.importBytes(
        bytes: existingEpub,
        filename: '既有藏书.epub',
        existingBooks: const [],
        overrideTitle: '既有藏书',
      );
      expect(existingBook, isNotNull);
      final seeded = existingBook!.copyWith(
        progress: 0.42,
        currentChapterIndex: 2,
      );
      await store.saveBooks([seeded]);
      final existingFile = File(existingBook.filePath);
      final existingDigestBefore = sha256
          .convert(await existingFile.readAsBytes())
          .toString();

      var returnValidEpub = false;
      final newEpub = _minimalValidEpub(title: '新下载合成书');
      final mockClient = MockClient((r) async {
        if (r.url.path == '/eapi/book/50/h50/file') {
          if (!returnValidEpub) {
            return http.Response(
              '<html><head><title>Login</title></head><body>please sign in</body></html>',
              200,
              headers: {'content-type': 'text/html'},
            );
          }
          return http.Response(
            jsonEncode({
              'success': 1,
              'file': {'downloadLink': 'https://cdn.public.invalid/new.epub'},
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (r.url.host == 'cdn.public.invalid') {
          return http.Response.bytes(
            newEpub,
            200,
            headers: {'content-type': 'application/epub+zip'},
          );
        }
        return http.Response('not found', 404);
      });

      final container = ProviderContainer(
        overrides: [
          libraryStoreProvider.overrideWithValue(store),
          bookSourceServiceProvider.overrideWith(
            (ref) => BookSourceService(
              client: mockClient,
              cookieStore: ref.read(sourceCookieStoreProvider),
              scheduler: ref.read(sourceRequestSchedulerProvider),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      await container.read(libraryProvider.notifier).ready;
      final src = _zlibSource(
        authUsername: '',
        authPassword: '',
        cookieHeader: 'remix_userid=1; remix_userkey=ok',
      );
      await container.read(bookSourcesProvider.notifier).addSource(src);

      final remoteEntry = RemoteBookEntry(
        id: 'e_50',
        title: '新下载合成书',
        author: '合成作者',
        downloadUrl: 'https://books.invalid/eapi/book/50/h50/file',
        formatExtension: 'epub',
        sourceId: src.id,
        sourceName: src.name,
      );

      // 1. HTML login page MUST fail cleanly with zero vault mutation or stray files
      await expectLater(
        container.read(discoverProvider.notifier).downloadAndImport(remoteEntry),
        throwsA(isA<InvalidBookPayloadException>()),
      );
      final booksAfterFail = container.read(libraryProvider).books;
      expect(booksAfterFail, hasLength(1));
      expect(booksAfterFail.single.id, existingBook.id);
      expect(booksAfterFail.single.progress, 0.42);
      expect(
        sha256.convert(await existingFile.readAsBytes()).toString(),
        existingDigestBefore,
      );
      final filesAfterFail = Directory(p.join(tmpVault.path, 'books'))
          .listSync()
          .map((e) => p.basename(e.path))
          .toList();
      expect(filesAfterFail, hasLength(1));
      expect(filesAfterFail.any((n) => n.endsWith('.tmp') || n.endsWith('.part')), isFalse);

      // 2. Valid EPUB downloads, validates, and imports cleanly into vault
      returnValidEpub = true;
      final ok = await container
          .read(discoverProvider.notifier)
          .downloadAndImport(remoteEntry);
      expect(ok, isTrue);
      final booksAfterOk = container.read(libraryProvider).books;
      expect(booksAfterOk, hasLength(2));
      final imported = booksAfterOk.firstWhere((b) => b.title == '新下载合成书');
      expect(await File(imported.filePath).readAsBytes(), newEpub);
      // Existing book & progress still intact
      final stillExisting = booksAfterOk.firstWhere((b) => b.id == existingBook.id);
      expect(stillExisting.progress, 0.42);
    });
  });

  group('D · P1-02 HTTPS Same-Origin Enforcement, Secure Cookies, CDN Isolation & Plain HTTP Compatibility', () {
    test('rejects plaintext HTTP, cross-origin searchPath, protocol-relative URL, and unexpected port with ZERO sent requests', () async {
      var requestsSent = 0;
      final svc = BookSourceService(
        client: MockClient((r) async {
          requestsSent++;
          return http.Response('{}', 200);
        }),
      );

      final badSources = <String, BookSource>{
        'http_login': _zlibSource(baseUrl: 'http://books.invalid'),
        'cross_origin_search': _zlibSource(
          authUsername: '',
          authPassword: '',
          ruleJson:
              '{"engine":"zlibrary","searchPath":"https://evil.invalid/eapi/book/search"}',
        ),
        'http_downgrade_search': _zlibSource(
          authUsername: '',
          authPassword: '',
          ruleJson:
              '{"engine":"zlibrary","searchPath":"http://books.invalid/eapi/book/search"}',
        ),
        'protocol_relative_search': _zlibSource(
          authUsername: '',
          authPassword: '',
          ruleJson:
              '{"engine":"zlibrary","searchPath":"//evil.invalid/eapi/book/search"}',
        ),
        'unexpected_port_search': _zlibSource(
          authUsername: '',
          authPassword: '',
          ruleJson:
              '{"engine":"zlibrary","searchPath":"https://books.invalid:8443/eapi/book/search"}',
        ),
      };

      for (final item in badSources.entries) {
        await expectLater(
          svc.searchOrBrowse(item.value, query: 'probe'),
          throwsA(isA<SourceSecurityException>()),
          reason: item.key,
        );
      }
      expect(requestsSent, 0);
    });

    test('rejects HTTPS->HTTP downgrade redirect and cross-origin redirect on eAPI before sending hop 2', () async {
      final hitHosts = <String>[];
      final svc = BookSourceService(
        client: MockClient((r) async {
          hitHosts.add('${r.url.scheme}://${r.url.authority}${r.url.path}');
          if (r.url.path == '/eapi/book/most-popular') {
            return http.Response(
              '',
              302,
              headers: {'location': 'http://books.invalid/eapi/book/most-popular'},
            );
          }
          if (r.url.path == '/eapi/user/login') {
            return http.Response(
              '',
              302,
              headers: {'location': 'https://evil.invalid/steal'},
            );
          }
          return http.Response('{}', 200);
        }),
      );

      await expectLater(
        svc.searchOrBrowse(
          _zlibSource(authUsername: '', authPassword: ''),
          query: '',
        ),
        throwsA(isA<SourceSecurityException>()),
      );
      await expectLater(
        svc.searchOrBrowse(_zlibSource(), query: 'probe'),
        throwsA(isA<SourceSecurityException>()),
      );
      expect(hitHosts.any((u) => u.startsWith('http://')), isFalse);
      expect(hitHosts.any((u) => u.contains('evil.invalid')), isFalse);
    });

    test('login cookies are marked Secure and public HTTPS CDN download receives zero source credentials', () async {
      final jar = SourceCookieStore();
      final validEpub = _minimalValidEpub(title: 'CDN 书籍');
      Map<String, String>? cdnHeaders;

      final svc = BookSourceService(
        cookieStore: jar,
        client: MockClient((r) async {
          if (r.url.path == '/eapi/user/login') {
            return http.Response(
              '{"success":1,"user":{"id":"u9","remix_userkey":"k9"}}',
              200,
              headers: {
                'content-type': 'application/json',
                // Deliberately omit `; Secure` to verify forceSecure!
                'set-cookie': 'session_raw=s9; Path=/',
              },
            );
          }
          if (r.url.path == '/eapi/book/9/h9/file') {
            return http.Response(
              jsonEncode({
                'success': 1,
                'file': {
                  'downloadLink': 'https://cdn-files.public.invalid/dl/book9.epub',
                },
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (r.url.host == 'cdn-files.public.invalid') {
            cdnHeaders = Map<String, String>.from(r.headers);
            return http.Response.bytes(
              validEpub,
              200,
              headers: {'content-type': 'application/epub+zip'},
            );
          }
          return http.Response('{}', 404);
        }),
      );

      final src = _zlibSource();
      final bytes = await svc.downloadBytes(
        'https://books.invalid/eapi/book/9/h9/file',
        source: src,
      );
      expect(bytes, validEpub);

      // Login cookies exist over HTTPS, NEVER over HTTP or foreign host
      expect(
        jar.cookieHeaderFor(source: src, uri: Uri.parse('https://books.invalid/')),
        allOf(contains('remix_userid=u9'), contains('session_raw=s9')),
      );
      expect(
        jar.cookieHeaderFor(source: src, uri: Uri.parse('http://books.invalid/')),
        isEmpty,
      );
      expect(
        jar.cookieHeaderFor(
          source: src,
          uri: Uri.parse('https://cdn-files.public.invalid/'),
        ),
        isEmpty,
      );

      // Public CDN MUST NOT receive Cookie, Authorization, Origin, or Referer!
      expect(cdnHeaders, isNotNull);
      for (final forbidden in const [
        'cookie',
        'authorization',
        'origin',
        'referer',
      ]) {
        expect(
          cdnHeaders!.keys.any((k) => k.toLowerCase() == forbidden),
          isFalse,
          reason: 'CDN must not receive $forbidden header',
        );
      }
    });

    test('ordinary unauthenticated HTTP customJson source remains fully functional', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'results': [
                  {
                    'title': '本地 HTTP 书目',
                    'author': '公开作者',
                    'download_url': '/files/demo.txt',
                    'format': 'txt',
                  },
                ],
              }),
            );
          await req.response.close();
        });

        final plainHttp = BookSource(
          id: 'plain_http',
          name: 'Plain HTTP Catalog',
          description: '',
          type: BookSourceType.customJson,
          baseUrl: 'http://127.0.0.1:${server.port}/catalog',
          searchUrlTemplate:
              'http://127.0.0.1:${server.port}/search?q={query}',
        );
        final svc = BookSourceService();
        final entries = await svc.searchOrBrowse(plainHttp, query: 'demo');
        expect(entries, hasLength(1));
        expect(entries.first.title, '本地 HTTP 书目');
      }, _DirectHttpOverrides());
    });
  });

  group('E · P1-04 Strict Special Source Recognition', () {
    test('path, query string, lookalike hosts, other engines, and malformed ruleJson never misroute ordinary customJson', () async {
      final variants = <String, BookSource>{
        'path_substring': const BookSource(
          id: 'e1',
          name: 'Path',
          description: '',
          type: BookSourceType.customJson,
          baseUrl: 'https://books.invalid/z-lib.archive/',
          searchUrlTemplate: 'https://books.invalid/eapi/catalog?q={query}',
        ),
        'query_substring': const BookSource(
          id: 'e2',
          name: 'Query',
          description: '',
          type: BookSourceType.customJson,
          baseUrl: 'https://books.invalid/?ref=z-library.ec',
          searchUrlTemplate: 'https://books.invalid/eapi/book/search?q={query}',
        ),
        'lookalike_prefix_host': const BookSource(
          id: 'e3',
          name: 'LookalikePrefix',
          description: '',
          type: BookSourceType.customJson,
          baseUrl: 'https://my-z-lib.example.invalid',
          searchUrlTemplate: 'https://my-z-lib.example.invalid/eapi/book/search?q={query}',
        ),
        'lookalike_suffix_host': const BookSource(
          id: 'e4',
          name: 'LookalikeSuffix',
          description: '',
          type: BookSourceType.customJson,
          baseUrl: 'https://z-lib.org.attacker.invalid',
          searchUrlTemplate: 'https://z-lib.org.attacker.invalid/eapi/book/search?q={query}',
        ),
        'corrupted_rule_json': const BookSource(
          id: 'e5',
          name: 'CorruptRule',
          description: '',
          type: BookSourceType.customJson,
          baseUrl: 'https://z-library.ec',
          searchUrlTemplate: 'https://z-library.ec/eapi/book/search?q={query}',
          ruleJson: '{"engine":"zlibrary", broken',
        ),
        'explicit_other_engine': const BookSource(
          id: 'e6',
          name: 'OtherEngine',
          description: '',
          type: BookSourceType.customJson,
          baseUrl: 'https://z-library.ec',
          searchUrlTemplate: 'https://z-library.ec/eapi/book/search?q={query}',
          ruleJson: '{"engine":"ordinary_rest"}',
        ),
      };

      for (final v in variants.entries) {
        final seen = <({String method, Uri uri})>[];
        final svc = BookSourceService(
          client: MockClient((r) async {
            seen.add((method: r.method, uri: r.url));
            return http.Response(
              jsonEncode({
                'results': [
                  {
                    'title': 'Plain ${v.key}',
                    'author': 'A',
                    'download_url': '/book.epub',
                    'format': 'epub',
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }),
        );

        final results = await svc.searchOrBrowse(v.value, query: 'hello world');
        expect(seen, hasLength(1), reason: '${v.key}: single GET only, zero login POST');
        expect(seen.single.method, 'GET', reason: v.key);
        expect(seen.single.uri.queryParameters['q'], 'hello world', reason: v.key);
        expect(results, hasLength(1), reason: v.key);
        expect(results.first.title, 'Plain ${v.key}', reason: v.key);
      }
    });
  });

  group('F · P2-02 Shared Budget, Slow Header/Stream, Cancel, Offline Flip & Queue Release', () {
    test('slow headers and slow chunked stream share caller remaining budget, abort promptly, release scheduler, and allow next request', () async {
      final scheduler = SourceRequestScheduler();

      // 1. Slow stream: headers in 30ms, body chunks trickle > 120ms -> total budget 110ms MUST timeout!
      final slowClient = _SlowStreamClient(
        headerDelay: const Duration(milliseconds: 30),
        chunkDelay: const Duration(milliseconds: 60),
        chunks: [
          utf8.encode('{"success":1,'),
          utf8.encode('"books":['),
          utf8.encode(']}'),
        ],
      );
      final svcSlow = BookSourceService(client: slowClient, scheduler: scheduler);
      final src = _zlibSource(authUsername: '', authPassword: '');

      await expectLater(
        svcSlow.searchOrBrowse(
          src,
          query: 'slow',
          token: RequestToken(timeout: const Duration(milliseconds: 110)),
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(slowClient.streamCancelledCount, greaterThanOrEqualTo(1));
      expect(scheduler.stats.activeGlobal, 0);
      expect(scheduler.stats.queuedCount, 0);

      // 2. Subsequent fast request on same scheduler succeeds cleanly
      final svcFast = BookSourceService(
        scheduler: scheduler,
        client: MockClient(
          (r) async => http.Response(
            '{"success":1,"books":[{"id":"7","hash":"h7","title":"Recovered","extension":"epub"}]}',
            200,
          ),
        ),
      );
      final next = await svcFast.searchOrBrowse(src, query: 'ok');
      expect(next, hasLength(1));
      expect(next.first.title, 'Recovered');
      expect(scheduler.stats.activeGlobal, 0);
    });

    test('offline policy flip mid-flight blocks follow-up search after login without swallowing OfflineModeBlockedException', () async {
      var networkAllowed = true;
      var searchSent = false;
      final svc = BookSourceService(
        ensureNetworkAllowed: () async => networkAllowed,
        client: MockClient((r) async {
          if (r.url.path == '/eapi/user/login') {
            // Flip offline mode ON before search can start
            networkAllowed = false;
            return http.Response(
              '{"success":1,"user":{"id":"u1","remix_userkey":"k1"}}',
              200,
            );
          }
          if (r.url.path == '/eapi/book/search') {
            searchSent = true;
          }
          return http.Response('{"success":1,"books":[]}', 200);
        }),
      );

      await expectLater(
        svc.searchOrBrowse(_zlibSource(), query: 'probe'),
        throwsA(isA<OfflineModeBlockedException>()),
      );
      expect(searchSent, isFalse);
    });

    test('rate-limited capacity-1 source runs login + search + detail enrichment without scheduler self-deadlock', () async {
      final scheduler = SourceRequestScheduler(
        rateLimitedPerSourceMaxConcurrency: 1,
        rateLimitSpacing: const Duration(milliseconds: 10),
      );
      final svc = BookSourceService(
        scheduler: scheduler,
        client: MockClient((r) async {
          if (r.url.path == '/eapi/user/login') {
            return http.Response(
              '{"success":1,"user":{"id":"u1","remix_userkey":"k1"}}',
              200,
            );
          }
          if (r.url.path == '/eapi/book/search') {
            return http.Response(
              jsonEncode({
                'success': 1,
                'books': [
                  {'id': '10', 'hash': 'h10', 'title': 'Rate Limited Book'},
                ],
              }),
              200,
            );
          }
          if (r.url.path == '/eapi/book/10/h10') {
            return http.Response(
              jsonEncode({'success': 1, 'book': {'extension': 'pdf'}}),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
      );

      final src = _zlibSource(rateLimitDownload: true);
      final res = await svc
          .searchOrBrowse(src, query: 'book')
          .timeout(const Duration(seconds: 3));
      expect(res, hasLength(1));
      expect(res.first.formatExtension, 'pdf');
      expect(scheduler.stats.activeGlobal, 0);
    });
  });

  group('G · Bounded Detail Enrichment & Exception Secret Redaction', () {
    test('caps batch missing-format enrichment, deduplicates pairs, respects concurrency cap, and aborts cleanly on cancel', () async {
      var detailRequests = 0;
      var inFlightDetails = 0;
      var peakDetailConcurrency = 0;

      final svc = BookSourceService(
        client: MockClient((r) async {
          if (r.url.path == '/eapi/book/search') {
            // 20 missing-format books including 5 duplicates
            final books = <Map<String, dynamic>>[
              for (var i = 0; i < 15; i++)
                {'id': '$i', 'hash': 'h$i', 'title': 'Book $i', 'url': '/book/$i/h$i/b.html'},
              for (var i = 0; i < 5; i++)
                {'id': '$i', 'hash': 'h$i', 'title': 'Dup Book $i', 'url': '/book/$i/h$i/b.html'},
            ];
            return http.Response(jsonEncode({'success': 1, 'books': books}), 200);
          }
          if (r.url.path.startsWith('/eapi/book/')) {
            detailRequests++;
            inFlightDetails++;
            if (inFlightDetails > peakDetailConcurrency) {
              peakDetailConcurrency = inFlightDetails;
            }
            await Future<void>.delayed(const Duration(milliseconds: 25));
            inFlightDetails--;
            return http.Response(
              jsonEncode({'success': 1, 'book': {'extension': 'mobi'}}),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
      );

      final src = _zlibSource(authUsername: '', authPassword: '');
      final entries = await svc.searchOrBrowse(src, query: 'batch');
      expect(entries, hasLength(20));
      // Default cap is 8 unique items, never 20 serial requests!
      expect(detailRequests, lessThanOrEqualTo(8));
      expect(peakDetailConcurrency, lessThanOrEqualTo(3));
      // Enriched items got 'mobi', capped tail fell back gracefully to 'epub'
      expect(entries.first.formatExtension, 'mobi');
      expect(entries.last.formatExtension, 'mobi'); // duplicate of id=4 reused enriched result!
      expect(entries[14].formatExtension, 'epub');

      // Cancelling mid-enrichment stops immediately and propagates RequestCancelledException
      var cancelDetailCalls = 0;
      final firstDetailStarted = Completer<void>();
      final token = RequestToken(timeout: const Duration(seconds: 5));
      final cancelSvc = BookSourceService(
        client: MockClient((r) async {
          if (r.url.path == '/eapi/book/search') {
            return http.Response(
              jsonEncode({
                'success': 1,
                'books': [
                  for (var i = 0; i < 8; i++)
                    {'id': '$i', 'hash': 'h$i', 'title': 'Cancel $i'},
                ],
              }),
              200,
            );
          }
          cancelDetailCalls++;
          if (!firstDetailStarted.isCompleted) firstDetailStarted.complete();
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return http.Response('{"success":1,"book":{"extension":"pdf"}}', 200);
        }),
      );
      final cancelFuture = cancelSvc.searchOrBrowse(src, query: 'stop', token: token);
      await firstDetailStarted.future;
      token.cancel(reason: 'stop_button');
      await expectLater(cancelFuture, throwsA(isA<RequestCancelledException>()));
      expect(cancelDetailCalls, lessThan(8));
    });

    test('redacts echoed passwords, cookies, and signed URL tokens from server error exceptions', () async {
      final src = _zlibSource(
        authUsername: 'user_secret@example.invalid',
        authPassword: 'MyUltraSecretPassword!99',
        cookieHeader: 'remix_userid=888; remix_userkey=TOPSECRETKEY888',
      );
      final svc = BookSourceService(
        client: MockClient((r) async {
          return http.Response(
            jsonEncode({
              'success': 0,
              'error':
                  'Auth failed for user_secret@example.invalid password=MyUltraSecretPassword!99 '
                  'remix_userkey=TOPSECRETKEY888 at https://cdn.invalid/f?sig=SIGNED_TOKEN_XYZ',
            }),
            401,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      Object? caught;
      try {
        await svc.searchOrBrowse(src, query: 'redact');
      } catch (e) {
        caught = e;
      }
      expect(caught, isNotNull);
      final msg = caught.toString();
      expect(msg, isNot(contains('MyUltraSecretPassword!99')));
      expect(msg, isNot(contains('TOPSECRETKEY888')));
      expect(msg, isNot(contains('SIGNED_TOKEN_XYZ')));
      expect(msg, isNot(contains('user_secret@example.invalid')));
    });
  });
}
