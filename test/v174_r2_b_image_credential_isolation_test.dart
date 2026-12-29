import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/manga.dart';
import 'package:lumina_read/core/offline/offline_download.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/image_request_headers.dart';
import 'package:lumina_read/core/sources/scoped_network_image.dart';
import 'package:lumina_read/core/sources/source_cookie_store.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/discover/remote_book_cards.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/library/widgets/book_cover_art.dart';
import 'package:lumina_read/features/manga/offline_download_provider.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Valid 1x1 transparent PNG so Flutter's real image decoder decodes it cleanly.
final Uint8List _valid1x1Png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

class _DirectHttpOverrides extends HttpOverrides {}

class _HeaderAuditRecord {
  const _HeaderAuditRecord({
    required this.uri,
    required this.hasCookie,
    required this.hasAuthorization,
    required this.hasReferer,
    required this.followRedirects,
  });

  final Uri uri;
  final bool hasCookie;
  final bool hasAuthorization;
  final bool hasReferer;
  final bool followRedirects;
}

/// Fake HttpClient / HttpOverrides to verify real HTTPS -> HTTP downgrade,
/// HTTPS :443 -> :8443 cross-port, and HTTPS -> CDN redirects through
/// [ScopedNetworkImage] without requiring self-signed TLS certificates.
class _FakeHttpsRedirectOverrides extends HttpOverrides {
  _FakeHttpsRedirectOverrides(this.handler);

  final ({
    int statusCode,
    Map<String, String> headers,
    Uint8List body,
  }) Function(Uri uri, Map<String, String> headers, bool followRedirects)
  handler;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _FakeHttpClient(handler);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._handler);

  final ({
    int statusCode,
    Map<String, String> headers,
    Uint8List body,
  }) Function(Uri uri, Map<String, String> headers, bool followRedirects)
  _handler;

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeHttpClientRequest(url, _handler);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _map = <String, List<String>>{};

  Map<String, String> toSingleMap() => {
    for (final e in _map.entries) e.key: e.value.join(', '),
  };

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _map[name.toLowerCase()] = <String>[value.toString()];
  }

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    _map.putIfAbsent(name.toLowerCase(), () => <String>[]).add(value.toString());
  }

  @override
  String? value(String name) {
    final list = _map[name.toLowerCase()];
    if (list == null || list.isEmpty) return null;
    return list.first;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClientRequest implements HttpClientRequest {
  _FakeHttpClientRequest(this.uri, this._handler);

  @override
  final Uri uri;

  final ({
    int statusCode,
    Map<String, String> headers,
    Uint8List body,
  }) Function(Uri uri, Map<String, String> headers, bool followRedirects)
  _handler;

  @override
  bool followRedirects = true;

  @override
  final _FakeHttpHeaders headers = _FakeHttpHeaders();

  @override
  Future<HttpClientResponse> close() async {
    final res = _handler(uri, headers.toSingleMap(), followRedirects);
    final respHeaders = _FakeHttpHeaders();
    res.headers.forEach(respHeaders.set);
    return _FakeHttpClientResponse(res.statusCode, respHeaders, res.body);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClientResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _FakeHttpClientResponse(this.statusCode, this.headers, this._body);

  @override
  final int statusCode;

  @override
  final HttpHeaders headers;

  final Uint8List _body;

  @override
  int get contentLength => _body.length;

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.value(_body).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

BookSource _zlibSource({
  String id = 'zlib_b',
  String baseUrl = 'https://books.invalid',
  String user = 'alice@example.invalid',
  String pass = 'secret-pass',
  String cookie = 'remix_userid=1; remix_userkey=ok',
}) => BookSource(
  id: id,
  name: 'Synthetic ZLib B',
  description: '',
  type: BookSourceType.customJson,
  baseUrl: baseUrl,
  searchUrlTemplate: '/eapi/book/search',
  authUsername: user,
  authPassword: pass,
  cookieHeader: cookie,
  ruleJson: '{"engine":"zlibrary"}',
);

bool _hasHeaderIgnoreCase(Map<String, String> headers, String name) {
  final lower = name.toLowerCase();
  return headers.keys.any((k) => k.toLowerCase() == lower);
}

int _countHeaderIgnoreCase(Map<String, String> headers, String name) {
  final lower = name.toLowerCase();
  return headers.keys.where((k) => k.toLowerCase() == lower).length;
}

Future<void> _resolveImageProvider(ImageProvider provider) async {
  final completer = Completer<void>();
  final stream = provider.resolve(ImageConfiguration.empty);
  late final ImageStreamListener listener;
  listener = ImageStreamListener(
    (ImageInfo info, bool syncCall) {
      info.dispose();
      stream.removeListener(listener);
      if (!completer.isCompleted) completer.complete();
    },
    onError: (Object error, StackTrace? stackTrace) {
      stream.removeListener(listener);
      if (!completer.isCompleted) completer.completeError(error, stackTrace);
    },
  );
  stream.addListener(listener);
  await completer.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  group('Round 2 · B · ImageRequestHeaders strict origin, port, HTTPS & dedup', () {
    test(
      'session-login source allows exact HTTPS & :443, strips cross-port :8443, HTTP, sibling subdomain, cross-domain & Basic Auth',
      () {
        final store = SourceCookieStore();
        final httpsZlib = _zlibSource();
        store.saveFromSetCookieHeaders(
          httpsZlib.id,
          Uri.parse('https://books.invalid/eapi/user/login'),
          const ['remix_userid=9; Path=/; Secure', 'remix_userkey=rk; Path=/; Secure'],
          forceSecure: true,
        );

        // 1. Exact HTTPS origin -> keeps Cookie, ZERO Basic Authorization.
        final same = ImageRequestHeaders.resolve(
          imageUrl: 'https://books.invalid/cover.jpg',
          source: httpsZlib,
          cookieStore: store,
        );
        expect(_hasHeaderIgnoreCase(same.headers, 'cookie'), isTrue);
        expect(_hasHeaderIgnoreCase(same.headers, 'authorization'), isFalse);

        // 2. Explicit default HTTPS port :443 -> same effective origin -> keeps Cookie!
        final defaultPort = ImageRequestHeaders.resolve(
          imageUrl: 'https://books.invalid:443/cover.jpg',
          source: httpsZlib,
          cookieStore: store,
        );
        expect(_hasHeaderIgnoreCase(defaultPort.headers, 'cookie'), isTrue);
        expect(
          _hasHeaderIgnoreCase(defaultPort.headers, 'authorization'),
          isFalse,
        );

        // 3. Cross-port :8443 -> MUST strip Cookie AND NOT re-fill from cookieStore!
        final crossPort = ImageRequestHeaders.resolve(
          imageUrl: 'https://books.invalid:8443/cover.jpg',
          source: httpsZlib,
          cookieStore: store,
          perImageHeaders: const {
            'cookie': 'injected=1',
            'Authorization': 'Basic dXNlcjpwdw==',
          },
        );
        expect(_hasHeaderIgnoreCase(crossPort.headers, 'cookie'), isFalse);
        expect(_hasHeaderIgnoreCase(crossPort.headers, 'authorization'), isFalse);

        // 4. Plaintext HTTP session source with manual cookie -> ZERO Cookie / Auth!
        final httpZlib = _zlibSource(
          id: 'zlib_http',
          baseUrl: 'http://books.invalid',
          cookie: 'remix_userid=1; remix_userkey=ok',
        );
        final httpImg = ImageRequestHeaders.resolve(
          imageUrl: 'http://books.invalid/cover.jpg',
          source: httpZlib,
          cookieStore: store,
        );
        expect(_hasHeaderIgnoreCase(httpImg.headers, 'cookie'), isFalse);
        expect(_hasHeaderIgnoreCase(httpImg.headers, 'authorization'), isFalse);

        // 5. HTTPS -> HTTP downgrade on HTTPS session source -> ZERO Cookie / Auth!
        final downgraded = ImageRequestHeaders.resolve(
          imageUrl: 'http://books.invalid/cover.jpg',
          source: httpsZlib,
          cookieStore: store,
        );
        expect(_hasHeaderIgnoreCase(downgraded.headers, 'cookie'), isFalse);
        expect(_hasHeaderIgnoreCase(downgraded.headers, 'authorization'), isFalse);

        // 6. Sibling subdomain & third-party CDN -> ZERO Cookie / Auth, Referer ok.
        for (final offOrigin in const [
          'https://img.books.invalid/cover.jpg',
          'https://cdn.other.invalid/cover.jpg',
        ]) {
          final resolved = ImageRequestHeaders.resolve(
            imageUrl: offOrigin,
            source: httpsZlib,
            cookieStore: store,
          );
          expect(_hasHeaderIgnoreCase(resolved.headers, 'cookie'), isFalse);
          expect(
            _hasHeaderIgnoreCase(resolved.headers, 'authorization'),
            isFalse,
          );
          expect(resolved.headers['Referer'], 'https://books.invalid');
        }

        // 7. Case-duplicate per-image headers are deduplicated and Basic stripped.
        final dupes = ImageRequestHeaders.resolve(
          imageUrl: 'https://books.invalid/cover.jpg',
          source: httpsZlib,
          cookieStore: store,
          perImageHeaders: const {
            'cookie': 'a=1',
            'Cookie': 'b=2',
            'authorization': 'Basic dXNlcjpwdw==',
            'Authorization': 'Basic dXNlcjpwdw==',
          },
          retryAttempt: 2,
          sessionRevision: 3,
        );
        expect(_countHeaderIgnoreCase(dupes.headers, 'cookie'), 1);
        expect(_hasHeaderIgnoreCase(dupes.headers, 'authorization'), isFalse);
        expect(dupes.cacheScope, '${httpsZlib.id}|r3|a2');
      },
    );

    test(
      'ordinary Basic source and legacy snapshot headers isolate cross-port, downgrade, and cross-origin while keeping anti-hotlink Referer',
      () {
        const opds = BookSource(
          id: 'opds_b',
          name: 'Ordinary OPDS',
          description: '',
          type: BookSourceType.opds,
          baseUrl: 'https://opds.invalid',
          searchUrlTemplate: 'https://opds.invalid/search?q={query}',
          authUsername: 'reader',
          authPassword: 'pw',
          cookieHeader: 'sid=opds1',
        );

        final same = ImageRequestHeaders.resolve(
          imageUrl: 'https://opds.invalid/cover.png',
          source: opds,
        );
        expect(_hasHeaderIgnoreCase(same.headers, 'cookie'), isTrue);
        expect(_hasHeaderIgnoreCase(same.headers, 'authorization'), isTrue);

        final crossPort = ImageRequestHeaders.resolve(
          imageUrl: 'https://opds.invalid:8443/cover.png',
          source: opds,
        );
        expect(_hasHeaderIgnoreCase(crossPort.headers, 'cookie'), isFalse);
        expect(_hasHeaderIgnoreCase(crossPort.headers, 'authorization'), isFalse);

        final downgrade = ImageRequestHeaders.resolve(
          imageUrl: 'http://opds.invalid/cover.png',
          source: opds,
        );
        expect(_hasHeaderIgnoreCase(downgrade.headers, 'cookie'), isFalse);
        expect(_hasHeaderIgnoreCase(downgrade.headers, 'authorization'), isFalse);

        final cdn = ImageRequestHeaders.resolve(
          imageUrl: 'https://cdn.example.invalid/cover.png',
          source: opds,
        );
        expect(_hasHeaderIgnoreCase(cdn.headers, 'cookie'), isFalse);
        expect(_hasHeaderIgnoreCase(cdn.headers, 'authorization'), isFalse);
        expect(cdn.headers['Referer'], 'https://opds.invalid');

        // Legacy deleted source snapshot: cross-port & downgrade strip creds;
        // same-origin retains snapshot Cookie with case dedup.
        final legacyCrossPort = ImageRequestHeaders.resolve(
          imageUrl: 'https://legacy.invalid:8443/cover.png',
          source: null,
          fallbackSourceId: 'gone_src',
          legacySnapshotHeaders: const {
            'Referer': 'https://legacy.invalid',
            'cookie': 'old=1',
            'Cookie': 'old=2',
            'Authorization': 'Basic dXNlcjpwdw==',
          },
        );
        expect(_hasHeaderIgnoreCase(legacyCrossPort.headers, 'cookie'), isFalse);
        expect(
          _hasHeaderIgnoreCase(legacyCrossPort.headers, 'authorization'),
          isFalse,
        );
        expect(legacyCrossPort.headers['Referer'], 'https://legacy.invalid');
      },
    );
  });

  group('Round 2 · B · Real HTTP redirect isolation across ScopedNetworkImage, Widgets, Diagnostics, Cover & Offline', () {
    late HttpServer originServer;
    late HttpServer targetServer;
    late String originBase;
    late String crossPortBase;
    late String crossHostBase;
    final originAudit = <_HeaderAuditRecord>[];
    final targetAudit = <_HeaderAuditRecord>[];
    final keyAtTarget = <bool>[];
    final keyAtOrigin = <bool>[];

    setUpAll(() async {
      originServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      targetServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      originBase = 'http://127.0.0.1:${originServer.port}';
      crossPortBase = 'http://127.0.0.1:${targetServer.port}';
      crossHostBase = 'http://localhost:${targetServer.port}';

      originServer.listen((req) async {
        keyAtOrigin.add(req.headers['x-api-key'] != null);
        originAudit.add(
          _HeaderAuditRecord(
            uri: req.uri,
            hasCookie: (req.headers.value(HttpHeaders.cookieHeader) ?? '')
                .trim()
                .isNotEmpty,
            hasAuthorization:
                (req.headers.value(HttpHeaders.authorizationHeader) ?? '')
                    .trim()
                    .isNotEmpty,
            hasReferer: (req.headers.value(HttpHeaders.refererHeader) ?? '')
                .trim()
                .isNotEmpty,
            followRedirects: false,
          ),
        );
        switch (req.uri.path) {
          case '/redir-same':
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(HttpHeaders.locationHeader, '/final.png');
          case '/redir-cross-port':
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              '$crossPortBase/target.png',
            );
          case '/redir-cross-host':
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              '$crossHostBase/target.png',
            );
          case '/redir-bounce':
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              '$crossPortBase/bounce-back',
            );
          case '/final.png':
          case '/bounce-land.png':
            req.response.headers.contentType = ContentType('image', 'png');
            req.response.add(_valid1x1Png);
          default:
            req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      targetServer.listen((req) async {
        keyAtTarget.add(req.headers['x-api-key'] != null);
        targetAudit.add(
          _HeaderAuditRecord(
            uri: req.uri,
            hasCookie: (req.headers.value(HttpHeaders.cookieHeader) ?? '')
                .trim()
                .isNotEmpty,
            hasAuthorization:
                (req.headers.value(HttpHeaders.authorizationHeader) ?? '')
                    .trim()
                    .isNotEmpty,
            hasReferer: (req.headers.value(HttpHeaders.refererHeader) ?? '')
                .trim()
                .isNotEmpty,
            followRedirects: false,
          ),
        );
        if (req.uri.path == '/bounce-back') {
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(
            HttpHeaders.locationHeader,
            '$originBase/bounce-land.png',
          );
        } else {
          req.response.headers.contentType = ContentType('image', 'png');
          req.response.add(_valid1x1Png);
        }
        await req.response.close();
      });
    });

    setUp(() {
      originAudit.clear();
      targetAudit.clear();
    });

    tearDownAll(() async {
      await originServer.close(force: true);
      await targetServer.close(force: true);
    });

    test(
      'ScopedNetworkImage enforces followRedirects=false and strips Cookie/Authorization on cross-port, cross-host & bounce redirects',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final src = BookSource(
            id: 'loopback_opds',
            name: 'Loopback OPDS',
            description: '',
            type: BookSourceType.opds,
            baseUrl: originBase,
            searchUrlTemplate: '$originBase/s?q={query}',
            authUsername: 'user',
            authPassword: 'pw',
            cookieHeader: 'sid=secret_loopback',
          );

          // 1. Same-origin redirect keeps Cookie & Basic Auth on both hops.
          final sameReq = ImageRequestHeaders.resolve(
            imageUrl: '$originBase/redir-same',
            source: src,
          );
          await _resolveImageProvider(ScopedNetworkImage.fromResolved(sameReq));
          expect(originAudit.length, 2);
          expect(originAudit[0].hasCookie, isTrue);
          expect(originAudit[0].hasAuthorization, isTrue);
          expect(originAudit[1].hasCookie, isTrue);
          expect(originAudit[1].hasAuthorization, isTrue);

          // 2. Cross-port 302 redirect (127.0.0.1:P1 -> 127.0.0.1:P2) strips BOTH!
          originAudit.clear();
          targetAudit.clear();
          final crossPortReq = ImageRequestHeaders.resolve(
            imageUrl: '$originBase/redir-cross-port',
            source: src,
            perImageHeaders: const {'X-Api-Key': 'synthetic'},
            retryAttempt: 1,
          );
          await _resolveImageProvider(
            ScopedNetworkImage.fromResolved(crossPortReq),
          );
          expect(originAudit.single.hasCookie, isTrue);
          expect(originAudit.single.hasAuthorization, isTrue);
          expect(targetAudit.single.hasCookie, isFalse);
          expect(targetAudit.single.hasAuthorization, isFalse);

          expect(keyAtOrigin.last, isTrue);
          expect(keyAtTarget.last, isFalse);

          // 3. Cross-host 302 redirect (127.0.0.1 -> localhost) strips BOTH!
          originAudit.clear();
          targetAudit.clear();
          final crossHostReq = ImageRequestHeaders.resolve(
            imageUrl: '$originBase/redir-cross-host',
            source: src,
            retryAttempt: 2,
          );
          await _resolveImageProvider(
            ScopedNetworkImage.fromResolved(crossHostReq),
          );
          expect(targetAudit.single.hasCookie, isFalse);
          expect(targetAudit.single.hasAuthorization, isFalse);

          // 4. Bounce-back redirect (P1 -> P2 -> P1) stays permanently stripped!
          originAudit.clear();
          targetAudit.clear();
          final bounceReq = ImageRequestHeaders.resolve(
            imageUrl: '$originBase/redir-bounce',
            source: src,
            retryAttempt: 3,
          );
          await _resolveImageProvider(
            ScopedNetworkImage.fromResolved(bounceReq),
          );
          expect(originAudit.length, 2);
          expect(originAudit.first.hasCookie, isTrue);
          expect(targetAudit.single.hasCookie, isFalse);
          expect(targetAudit.single.hasAuthorization, isFalse);
          expect(originAudit.last.uri.path, '/bounce-land.png');
          expect(originAudit.last.hasCookie, isFalse);
          expect(originAudit.last.hasAuthorization, isFalse);
        }, _DirectHttpOverrides());
      },
    );

    test(
      'ScopedNetworkImage enforces followRedirects=false and strips credentials on HTTPS->HTTP downgrade, HTTPS :8443 cross-port, and HTTPS->CDN redirects',
      () async {
        final hops = <_HeaderAuditRecord>[];
        final overrides = _FakeHttpsRedirectOverrides((
          uri,
          headers,
          followRedirects,
        ) {
          hops.add(
            _HeaderAuditRecord(
              uri: uri,
              hasCookie: (headers['cookie'] ?? '').isNotEmpty,
              hasAuthorization: (headers['authorization'] ?? '').isNotEmpty,
              hasReferer: (headers['referer'] ?? '').isNotEmpty,
              followRedirects: followRedirects,
            ),
          );
          if (uri.toString() == 'https://books.invalid/to-http') {
            return (
              statusCode: 302,
              headers: {'location': 'http://books.invalid/c.png'},
              body: Uint8List(0),
            );
          }
          if (uri.toString() == 'https://books.invalid/to-8443') {
            return (
              statusCode: 302,
              headers: {'location': 'https://books.invalid:8443/c.png'},
              body: Uint8List(0),
            );
          }
          if (uri.toString() == 'https://books.invalid/to-cdn') {
            return (
              statusCode: 302,
              headers: {'location': 'https://cdn.other.invalid/c.png'},
              body: Uint8List(0),
            );
          }
          return (
            statusCode: 200,
            headers: {'content-type': 'image/png'},
            body: _valid1x1Png,
          );
        });

        await HttpOverrides.runWithHttpOverrides(() async {
          final zlib = _zlibSource();
          for (final startPath in const ['/to-http', '/to-8443', '/to-cdn']) {
            hops.clear();
            final resolved = ImageRequestHeaders.resolve(
              imageUrl: 'https://books.invalid$startPath',
              source: zlib,
            );
            await _resolveImageProvider(
              ScopedNetworkImage.fromResolved(resolved),
            );
            expect(hops.length, 2, reason: 'startPath=$startPath');
            // Every hop MUST disable automatic redirect following!
            expect(hops[0].followRedirects, isFalse);
            expect(hops[1].followRedirects, isFalse);
            // Hop 0 (same HTTPS origin) sends session cookie, never Basic Auth.
            expect(hops[0].hasCookie, isTrue);
            expect(hops[0].hasAuthorization, isFalse);
            // Hop 1 (downgrade / cross-port / CDN) receives ZERO Cookie or Auth!
            expect(hops[1].hasCookie, isFalse, reason: 'leaked on $startPath');
            expect(
              hops[1].hasAuthorization,
              isFalse,
              reason: 'auth leaked on $startPath',
            );
          }
        }, overrides);
      },
    );

    test(
      'probeImageForDiagnostics, downloadOptionalCover, and OfflineDownloadManager all enforce per-hop redirect credential isolation',
      () async {
        // 1. Real loopback server test for probeImageForDiagnostics & downloadOptionalCover
        await HttpOverrides.runWithHttpOverrides(() async {
          final src = BookSource(
            id: 'diag_opds',
            name: 'Diag OPDS',
            description: '',
            type: BookSourceType.opds,
            baseUrl: originBase,
            searchUrlTemplate: '$originBase/s?q={query}',
            authUsername: 'user',
            authPassword: 'pw',
            cookieHeader: 'sid=diag_secret',
          );
          final svc = BookSourceService();

          final resolved = ImageRequestHeaders.resolve(
            imageUrl: '$originBase/redir-cross-port',
            source: src,
          );
          final probe = await svc.probeImageForDiagnostics(resolved);
          expect(probe.statusCode, 200);
          expect(probe.looksLikeImage, isTrue);
          expect(targetAudit.single.hasCookie, isFalse);
          expect(targetAudit.single.hasAuthorization, isFalse);

          originAudit.clear();
          targetAudit.clear();
          final cover = await svc.downloadOptionalCover(
            '$originBase/redir-cross-host',
            source: src,
          );
          expect(cover, isNotNull);
          expect(cover!.length, _valid1x1Png.length);
          expect(targetAudit.single.hasCookie, isFalse);
          expect(targetAudit.single.hasAuthorization, isFalse);

          // 2. OfflineDownloadManager single-page fetch across cross-port 302
          originAudit.clear();
          targetAudit.clear();
          final tmp = Directory.systemTemp.createTempSync('r2_b_offline_redir');
          addTearDown(() {
            if (tmp.existsSync()) tmp.deleteSync(recursive: true);
          });
          final store = LibraryStore(directory: tmp);
          final mgr = OfflineDownloadManager(
            store: store,
            sourceLookup: (_) => src,
            pageListResolver: (_, _) async => [
              MangaImage(
                url: '$originBase/redir-cross-port',
                headers: const {},
              ),
            ],
            ensureNetworkAllowed: () async => true,
          );
          final task = await mgr.enqueueChapter(
            bookId: 'b_redir',
            bookTitle: 'Redir Manga',
            sourceId: src.id,
            chapterId: 'ch1',
            chapterTitle: 'Ch 1',
            chapterUrl: '$originBase/manga/1/ch1',
            orderIndex: 0,
          );
          final finished = await mgr.runTask(task.taskKey);
          expect(finished.status, OfflineTaskStatus.completed);
          expect(originAudit.single.hasCookie, isTrue);
          expect(targetAudit.single.hasCookie, isFalse);
          expect(targetAudit.single.hasAuthorization, isFalse);
        }, _DirectHttpOverrides());

        // 3. MockClient verification of HTTPS->HTTP downgrade & :8443 on probeImageForDiagnostics
        final seen = <_HeaderAuditRecord>[];
        final mockSvc = BookSourceService(
          client: MockClient((r) async {
            seen.add(
              _HeaderAuditRecord(
                uri: r.url,
                hasCookie: _hasHeaderIgnoreCase(r.headers, 'cookie'),
                hasAuthorization: _hasHeaderIgnoreCase(
                  r.headers,
                  'authorization',
                ),
                hasReferer: _hasHeaderIgnoreCase(r.headers, 'referer'),
                followRedirects: r.followRedirects,
              ),
            );
            if (r.url.toString() == 'https://books.invalid/cover.png') {
              return http.Response(
                '',
                302,
                headers: {'location': 'http://books.invalid/cover.png'},
              );
            }
            return http.Response.bytes(
              _valid1x1Png,
              200,
              headers: {'content-type': 'image/png'},
            );
          }),
        );
        final zlib = _zlibSource();
        final resolvedHttps = ImageRequestHeaders.resolve(
          imageUrl: 'https://books.invalid/cover.png',
          source: zlib,
        );
        final probe = await mockSvc.probeImageForDiagnostics(resolvedHttps);
        expect(probe.statusCode, 200);
        expect(seen.length, 2);
        expect(seen[0].followRedirects, isFalse);
        expect(seen[0].hasCookie, isTrue);
        expect(seen[0].hasAuthorization, isFalse);
        expect(seen[1].followRedirects, isFalse);
        expect(seen[1].hasCookie, isFalse);
        expect(seen[1].hasAuthorization, isFalse);
      },
    );

    testWidgets(
      'RemoteBookCard and BookCoverArt widgets use ScopedNetworkImage and strip credentials across real 302 cross-port redirect',
      (tester) async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final src = BookSource(
            id: 'widget_opds',
            name: 'Widget OPDS',
            description: '',
            type: BookSourceType.opds,
            baseUrl: originBase,
            searchUrlTemplate: '$originBase/s?q={query}',
            authUsername: 'user',
            authPassword: 'pw',
            cookieHeader: 'sid=widget_secret',
          );
          final resolved = ImageRequestHeaders.resolve(
            imageUrl: '$originBase/redir-cross-port',
            source: src,
          );
          final entry = RemoteBookEntry(
            id: 'e1',
            title: 'Cover Redirect Test',
            author: 'Author',
            summary: '',
            coverUrl: '$originBase/redir-cross-port',
            downloadUrl: '$originBase/book.epub',
            formatExtension: 'epub',
            sourceId: src.id,
            sourceName: src.name,
          );
          final book = BookItem(
            id: 'bk1',
            title: 'Online Cover Book',
            author: 'Author',
            filePath: '',
            fileHash: 'h1',
            fileSize: 0,
            accentColorValue: 0xFF274060,
            format: BookFormat.onlineManga,
            addedAt: DateTime(2026, 12, 29),
            sourceId: src.id,
            remoteCoverUrl: '$originBase/redir-cross-host',
            remoteHeaders: const {
              'Referer': 'http://127.0.0.1',
              'Cookie': 'stale=1',
            },
          );

          final tmp = Directory.systemTemp.createTempSync('r2_b_widget_store');
          addTearDown(() {
            if (tmp.existsSync()) tmp.deleteSync(recursive: true);
          });
          final store = LibraryStore(directory: tmp);
          await tester.runAsync(() => store.saveBookSources([src]));

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                libraryStoreProvider.overrideWithValue(store),
                bookSourcesProvider.overrideWith(
                  () => _FixedSourcesNotifier([src]),
                ),
                offlineDownloadProvider.overrideWith(
                  () => _OnlineOfflineNotifier(),
                ),
              ],
              child: MaterialApp(
                home: Scaffold(
                  body: Column(
                    children: [
                      RemoteBookCard(
                        entry: entry,
                        isDownloading: false,
                        imageRequest: resolved,
                        onAddToShelf: () {},
                      ),
                      SizedBox(
                        width: 90,
                        height: 120,
                        child: BookCoverArt(book: book),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );

          for (var i = 0; i < 40 && targetAudit.length < 2; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 25));
          }

          expect(targetAudit.length, greaterThanOrEqualTo(2));
          for (final rec in targetAudit) {
            expect(rec.hasCookie, isFalse);
            expect(rec.hasAuthorization, isFalse);
          }
          await tester.pumpWidget(const SizedBox.shrink());
        }, _DirectHttpOverrides());
      },
    );
  });
}

class _FixedSourcesNotifier extends BookSourcesNotifier {
  _FixedSourcesNotifier(this._initial);
  final List<BookSource> _initial;
  @override
  List<BookSource> build() => _initial;
}

class _OnlineOfflineNotifier extends OfflineDownloadNotifier {
  @override
  OfflineDownloadState build() => const OfflineDownloadState(
    offlineModePrefStatus: OfflineModePrefStatus.loaded,
    offlineModeOnly: false,
  );
}
