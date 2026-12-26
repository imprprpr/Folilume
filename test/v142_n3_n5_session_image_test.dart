import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/image_request_headers.dart';
import 'package:lumina_read/core/sources/scoped_network_image.dart';
import 'package:lumina_read/core/sources/source_cookie_store.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/book_source_detail_screen.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DirectHttpOverrides extends HttpOverrides {}

class _SessionTestStore extends LibraryStore {
  List<BookSource> storedSources = const [];
  @override
  Future<List<BookSource>> loadBookSources() async => storedSources;
  @override
  Future<void> saveBookSources(List<BookSource> sources) async {
    storedSources = List<BookSource>.from(sources);
  }

  @override
  Future<List<String>> loadParentGroups() async => const [];
  @override
  Future<void> saveParentGroups(List<String> groups) async {}
  @override
  Future<List<BookItem>> loadBooks() async => const [];
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('N3 SourceCookieStore isolation, expiry, logout & domain scoping', () {
    test('isolates two sources sharing the exact same domain', () {
      final store = SourceCookieStore();
      const srcA = BookSource(
        id: 'src_a',
        name: 'Site A',
        description: '',
        type: BookSourceType.customJson,
        baseUrl: 'https://shared.example/a',
        searchUrlTemplate: 'https://shared.example/a?q={query}',
        cookieHeader: 'manual=fromA',
      );
      const srcB = BookSource(
        id: 'src_b',
        name: 'Site B',
        description: '',
        type: BookSourceType.customJson,
        baseUrl: 'https://shared.example/b',
        searchUrlTemplate: 'https://shared.example/b?q={query}',
      );

      final uri = Uri.parse('https://shared.example/api/list');
      store.saveFromSetCookieHeaders(
        srcA.id,
        uri,
        const ['sid=alice_token; Path=/'],
      );
      store.saveFromSetCookieHeaders(
        srcB.id,
        uri,
        const ['sid=bob_token; Path=/'],
      );

      final cookieA = store.cookieHeaderFor(source: srcA, uri: uri);
      final cookieB = store.cookieHeaderFor(source: srcB, uri: uri);

      expect(cookieA, contains('sid=alice_token'));
      expect(cookieA, contains('manual=fromA'));
      expect(cookieA, isNot(contains('bob_token')));

      expect(cookieB, 'sid=bob_token');
      expect(cookieB, isNot(contains('alice_token')));
      expect(cookieB, isNot(contains('fromA')));
    });

    test('enforces expiry, logout tombstones, path, secure, and cross-domain isolation', () {
      var now = DateTime.utc(2026, 12, 26, 12, 0, 0);
      final store = SourceCookieStore(clock: () => now);
      const source = BookSource(
        id: 'auth_src',
        name: 'Auth Site',
        description: '',
        type: BookSourceType.customJson,
        baseUrl: 'https://manga.example',
        searchUrlTemplate: 'https://manga.example/s?q={query}',
        cookieHeader: 'sid=manual_old; pref=dark',
      );

      final apiUri = Uri.parse('https://manga.example/api/books');
      final otherPathUri = Uri.parse('https://manga.example/public');
      final insecureUri = Uri.parse('http://manga.example/api/books');
      final foreignUri = Uri.parse('https://cdn.other.example/img/1.jpg');

      // Server sets short-lived path-scoped secure cookie + rejects foreign domain
      store.saveFromSetCookieHeaders(source.id, apiUri, const [
        'token=sec123; Path=/api; Max-Age=60; Secure',
        'evil=1; Domain=other.example; Path=/',
      ]);

      expect(store.cookieHeaderFor(source: source, uri: apiUri),
          contains('token=sec123'));
      expect(store.cookieHeaderFor(source: source, uri: otherPathUri),
          isNot(contains('token=sec123')));
      expect(store.cookieHeaderFor(source: source, uri: insecureUri),
          isNot(contains('token=sec123')));
      // Cross-domain never receives manual or server cookies
      expect(store.cookieHeaderFor(source: source, uri: foreignUri), '');

      // Advance clock past Max-Age=60 -> expired
      now = now.add(const Duration(seconds: 61));
      expect(store.cookieHeaderFor(source: source, uri: apiUri),
          isNot(contains('token=sec123')));

      // Server logout (`Max-Age=0`) suppresses even manual `sid=manual_old`
      store.saveFromSetCookieHeaders(source.id, apiUri, const [
        'sid=; Path=/; Max-Age=0',
      ]);
      final afterLogout = store.cookieHeaderFor(source: source, uri: apiUri);
      expect(afterLogout, isNot(contains('sid=')));
      expect(afterLogout, contains('pref=dark'));

      // Clearing runtime session removes logout tombstone while preserving manual config
      store.clearSession(source.id);
      final afterClear = store.cookieHeaderFor(source: source, uri: apiUri);
      expect(afterClear, contains('sid=manual_old'));
      expect(afterClear, contains('pref=dark'));
    });

    test('splits multiple Set-Cookie headers without breaking Expires comma', () {
      const combined =
          'a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Path=/, b=2; Path=/api';
      final parts = SourceCookieStore.splitSetCookieHeader(combined);
      expect(parts.length, 2);
      expect(parts[0], 'a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Path=/');
      expect(parts[1], 'b=2; Path=/api');
    });
  });

  group('N3 live local HTTP server redirect, logout & cross-domain isolation', () {
    late HttpServer primaryServer;
    late HttpServer foreignServer;
    late String primaryBase;
    late String foreignBase;
    final primaryCookies = <String>[];
    final foreignCookies = <String>[];
    final foreignAuths = <String>[];

    setUpAll(() async {
      primaryServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      primaryBase = 'http://127.0.0.1:${primaryServer.port}';

      foreignServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      // Use 'localhost' so the redirect crosses hostnames (127.0.0.1 -> localhost)
      foreignBase = 'http://localhost:${foreignServer.port}';

      primaryServer.listen((req) async {
        final cookie = req.headers.value(HttpHeaders.cookieHeader) ?? '';
        primaryCookies.add(cookie);

        switch (req.uri.path) {
          case '/login-a':
            req.response.statusCode = HttpStatus.found;
            req.response.headers.add(
              HttpHeaders.setCookieHeader,
              'sid=user_a; Path=/',
            );
            req.response.headers.set(HttpHeaders.locationHeader, '/catalog');
          case '/login-b':
            req.response.statusCode = HttpStatus.found;
            req.response.headers.add(
              HttpHeaders.setCookieHeader,
              'sid=user_b; Path=/',
            );
            req.response.headers.set(HttpHeaders.locationHeader, '/catalog');
          case '/logout':
            req.response.headers.add(
              HttpHeaders.setCookieHeader,
              'sid=; Path=/; Max-Age=0',
            );
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({'results': const []}));
          case '/cross-redir':
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              '$foreignBase/target',
            );
          case '/catalog':
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'results': [
                  {
                    'title': 'Catalog for $cookie',
                    'author': 'Server',
                    'download_url': '$primaryBase/book.epub',
                  },
                ],
              }),
            );
          default:
            req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      foreignServer.listen((req) async {
        foreignCookies.add(req.headers.value(HttpHeaders.cookieHeader) ?? '');
        foreignAuths.add(
          req.headers.value(HttpHeaders.authorizationHeader) ?? '',
        );
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'results': [
              {
                'title': 'Foreign OK',
                'author': 'Foreign',
                'download_url': '$foreignBase/f.epub',
              },
            ],
          }),
        );
        await req.response.close();
      });
    });

    setUp(() {
      primaryCookies.clear();
      foreignCookies.clear();
      foreignAuths.clear();
    });

    tearDownAll(() async {
      await primaryServer.close(force: true);
      await foreignServer.close(force: true);
    });

    test('isolates two sources on same host, handles redirect/logout, and strips cross-domain credentials', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final service = BookSourceService();
        final sourceA = BookSource(
          id: 'same_host_a',
          name: 'Source A',
          description: '',
          type: BookSourceType.customJson,
          baseUrl: '$primaryBase/login-a',
          searchUrlTemplate: '$primaryBase/{query}',
          authUsername: 'alice',
          authPassword: 'pw',
        );
        final sourceB = BookSource(
          id: 'same_host_b',
          name: 'Source B',
          description: '',
          type: BookSourceType.customJson,
          baseUrl: '$primaryBase/login-b',
          searchUrlTemplate: '$primaryBase/{query}',
        );

        // 1. Source A logs in via 302 redirect -> /catalog receives sid=user_a
        final resA = await service.searchOrBrowse(sourceA);
        expect(resA.single.title, 'Catalog for sid=user_a');

        // 2. Source B logs in on the EXACT same host -> receives sid=user_b (no bleed from A)
        final resB = await service.searchOrBrowse(sourceB);
        expect(resB.single.title, 'Catalog for sid=user_b');

        // 3. Re-querying Source A still sends sid=user_a
        final resA2 = await service.searchOrBrowse(sourceA, query: 'catalog');
        expect(resA2.single.title, 'Catalog for sid=user_a');

        // 4. Cross-domain redirect (127.0.0.1 -> localhost) leaks ZERO Cookie & ZERO Authorization
        final foreignRes = await service.searchOrBrowse(
          sourceA,
          query: 'cross-redir',
        );
        expect(foreignRes.single.title, 'Foreign OK');
        expect(foreignCookies.single, '');
        expect(foreignAuths.single, '');

        // 5. Logout on Source A clears A's session without affecting Source B
        await service.searchOrBrowse(sourceA, query: 'logout');
        final resA3 = await service.searchOrBrowse(sourceA, query: 'catalog');
        expect(resA3.single.title, 'Catalog for');
        final resB2 = await service.searchOrBrowse(sourceB, query: 'catalog');
        expect(resB2.single.title, 'Catalog for sid=user_b');

        // 6. Clear session + re-login on Source A works cleanly
        service.clearSession(sourceA.id);
        final resA4 = await service.searchOrBrowse(sourceA);
        expect(resA4.single.title, 'Catalog for sid=user_a');
      }, _DirectHttpOverrides());
    });
  });

  group('N5 ImageRequestHeaders & ScopedNetworkImage cache isolation', () {
    test('unifies headers, preserves per-image config, isolates cross-domain credentials & cache keys', () {
      final cookieStore = SourceCookieStore();
      const sourceA = BookSource(
        id: 'manga_a',
        name: 'Manga A',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: 'https://site.example',
        searchUrlTemplate: 'https://site.example/s?k={{key}}',
        cookieHeader: 'sid=secretA',
        authUsername: 'user',
        authPassword: 'secret',
      );
      const sourceB = BookSource(
        id: 'manga_b',
        name: 'Manga B',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: 'https://site.example',
        searchUrlTemplate: 'https://site.example/s?k={{key}}',
        cookieHeader: 'sid=secretB',
      );

      // Same-host protected image receives scoped Cookie + Authorization + per-image Referer/token
      final sameHost = ImageRequestHeaders.resolve(
        imageUrl: 'https://site.example/img/p1.webp',
        source: sourceA,
        globalDefaultUserAgent: 'GlobalUA/2.0',
        cookieStore: cookieStore,
        perImageHeaders: const {
          'Referer': 'https://site.example/ch/1',
          'X-Page-Token': 'tok_1',
        },
        sessionRevision: 1,
      );
      expect(sameHost.headers['User-Agent'], 'GlobalUA/2.0');
      expect(sameHost.headers['Referer'], 'https://site.example/ch/1');
      expect(sameHost.headers['X-Page-Token'], 'tok_1');
      expect(sameHost.headers['Cookie'], 'sid=secretA');
      expect(sameHost.headers['Authorization'], startsWith('Basic '));

      // Third-party CDN image gets Referer & UA, but ZERO Cookie or Authorization!
      final cdnImg = ImageRequestHeaders.resolve(
        imageUrl: 'https://cdn.thirdparty.example/p1.webp',
        source: sourceA,
        globalDefaultUserAgent: 'GlobalUA/2.0',
        cookieStore: cookieStore,
        referer: 'https://site.example/ch/1',
      );
      expect(cdnImg.headers['Referer'], 'https://site.example/ch/1');
      expect(cdnImg.headers.containsKey('Cookie'), isFalse);
      expect(cdnImg.headers.containsKey('Authorization'), isFalse);

      // Identical URL under Source A vs Source B gets distinct cache keys!
      final sameUrlA = ImageRequestHeaders.resolve(
        imageUrl: 'https://site.example/img/shared.jpg',
        source: sourceA,
        cookieStore: cookieStore,
        sessionRevision: 0,
      );
      final sameUrlB = ImageRequestHeaders.resolve(
        imageUrl: 'https://site.example/img/shared.jpg',
        source: sourceB,
        cookieStore: cookieStore,
        sessionRevision: 0,
      );
      final providerA = ScopedNetworkImage.fromResolved(sameUrlA);
      final providerB = ScopedNetworkImage.fromResolved(sameUrlB);
      expect(providerA == providerB, isFalse);

      // Bumping sessionRevision or retryAttempt invalidates cache identity
      final refreshedA = ImageRequestHeaders.resolve(
        imageUrl: 'https://site.example/img/shared.jpg',
        source: sourceA,
        cookieStore: cookieStore,
        sessionRevision: 1,
      );
      final retriedA = ImageRequestHeaders.resolve(
        imageUrl: 'https://site.example/img/shared.jpg',
        source: sourceA,
        cookieStore: cookieStore,
        sessionRevision: 1,
        retryAttempt: 1,
      );
      expect(
        ScopedNetworkImage.fromResolved(refreshedA) == providerA,
        isFalse,
      );
      expect(
        ScopedNetworkImage.fromResolved(retriedA) ==
            ScopedNetworkImage.fromResolved(refreshedA),
        isFalse,
      );

      // Legacy deleted source falls back cleanly to legacySnapshotHeaders
      final legacy = ImageRequestHeaders.resolve(
        imageUrl: 'https://old.example/cover.jpg',
        source: null,
        fallbackSourceId: 'deleted_src',
        legacySnapshotHeaders: const {
          'User-Agent': 'LegacySnapshotUA/1.0',
          'Referer': 'https://old.example',
          'Cookie': 'old_sid=1',
        },
      );
      expect(legacy.headers['User-Agent'], 'LegacySnapshotUA/1.0');
      expect(legacy.headers['Referer'], 'https://old.example');
      expect(legacy.headers['Cookie'], 'old_sid=1');
    });
  });

  group('N3 BookSourceDetailScreen clear-session UI', () {
    testWidgets('lets user clear runtime session while keeping or removing manual Cookies', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final store = _SessionTestStore()
        ..storedSources = const [
          BookSource(
            id: 'cookie_ui_src',
            name: 'Session Source',
            description: '',
            type: BookSourceType.customJson,
            baseUrl: 'https://session.example',
            searchUrlTemplate: 'https://session.example/s?q={query}',
            cookieHeader: 'manual=keep_me',
          ),
        ];

      final cookieStore = SourceCookieStore();
      cookieStore.saveFromSetCookieHeaders(
        'cookie_ui_src',
        Uri.parse('https://session.example/login'),
        const ['runtime=temp123; Path=/'],
      );

      late ProviderContainer container;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            sourceCookieStoreProvider.overrideWithValue(cookieStore),
          ],
          child: Consumer(
            builder: (context, ref, child) {
              container = ProviderScope.containerOf(context);
              return const MaterialApp(
                home: BookSourceDetailScreen(sourceId: 'cookie_ui_src'),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Tap 清除本源会话 -> choose 仅清会话（保留手工）
      await tester.tap(find.text('清除本源会话'));
      await tester.pumpAndSettle();
      expect(find.text('仅清会话（保留手工）'), findsOneWidget);
      await tester.tap(find.text('仅清会话（保留手工）'));
      await tester.pumpAndSettle();

      expect(cookieStore.hasRuntimeSession('cookie_ui_src'), isFalse);
      expect(store.storedSources.single.cookieHeader, 'manual=keep_me');
      expect(
        container.read(sourceSessionRevisionsProvider)['cookie_ui_src'],
        1,
      );

      // 2. Tap 清除本源会话 -> choose 全部清除
      await tester.tap(find.text('清除本源会话'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全部清除'));
      await tester.pumpAndSettle();

      expect(store.storedSources.single.cookieHeader, '');
      expect(
        container.read(sourceSessionRevisionsProvider)['cookie_ui_src'],
        greaterThanOrEqualTo(2),
      );
    });
  });
}
