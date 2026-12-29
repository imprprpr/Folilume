import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/image_request_headers.dart';
import 'package:lumina_read/core/sources/source_cookie_store.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';

const s = BookSource(
  id: 'demo',
  name: 'Demo',
  description: '',
  type: BookSourceType.customJson,
  baseUrl: 'https://books.invalid',
  searchUrlTemplate: '/eapi/book/search',
  ruleJson: '{"engine":"zlibrary"}',
  authUsername: 'fake',
  authPassword: 'dummy',
);
final home = Uri.parse(s.baseUrl);
http.Response page() => http.Response('{"success":1,"books":[]}', 200);
void main() {
  test('A cleared session must stay empty after pending login', () async {
    final jar = SourceCookieStore();
    final start = Completer<void>();
    final response = Completer<http.Response>();
    final service = BookSourceService(
      cookieStore: jar,
      client: MockClient((r) async {
        if (r.url.path.endsWith('/login')) {
          start.complete();
          return response.future;
        }
        return page();
      }),
    );
    final f = service.searchOrBrowse(s, query: 'probe');
    await start.future;
    jar.clearSession(s.id);
    response.complete(
      http.Response(
        '{"success":1,"user":{"id":"fake","remix_userkey":"fake"}}',
        200,
      ),
    );
    try {
      await f;
    } catch (_) {}
    expect(jar.cookieHeaderFor(source: s, uri: home).isEmpty, isTrue);
  });
  test('B cover must not fall back to basic auth for session login', () {
    final image = ImageRequestHeaders.resolve(
      imageUrl: 'https://books.invalid/cover.jpg',
      source: s,
    );
    expect(
      image.headers.keys.any((h) => h.toLowerCase() == 'authorization'),
      isFalse,
    );
  });
  test('C HTML login page is not a book', () async {
    final svc = BookSourceService(
      client: MockClient(
        (r) async => http.Response(
          '<html>please sign in</html>',
          200,
          headers: {'content-type': 'text/html'},
        ),
      ),
    );
    final auth = s.copyWith(cookieHeader: 'remix_userid=1; remix_userkey=fake');
    bool accepted = false;
    try {
      final data = await svc.downloadBytes(
        'https://books.invalid/file',
        source: auth,
      );
      accepted = data.isNotEmpty;
    } catch (_) {}
    expect(accepted, isFalse);
  });
  test('D HTTP login must be rejected before sending', () async {
    var sent = false;
    final svc = BookSourceService(
      client: MockClient((r) async {
        sent = true;
        return http.Response('{}', 400);
      }),
    );
    try {
      await svc.searchOrBrowse(
        s.copyWith(baseUrl: 'http://books.invalid'),
        query: 'probe',
      );
    } catch (_) {}
    expect(sent, isFalse);
  });
  test(
    'E ordinary custom JSON must not be rerouted by URL path text',
    () async {
      String? method;
      final svc = BookSourceService(
        client: MockClient((r) async {
          method = r.method;
          return page();
        }),
      );
      final plain = s.copyWith(
        ruleJson: '',
        baseUrl: 'https://books.invalid/z-lib.archive/',
        searchUrlTemplate: 'https://books.invalid/eapi/catalog?q={query}',
        authUsername: '',
        authPassword: '',
      );
      try {
        await svc.searchOrBrowse(plain, query: 'probe');
      } catch (_) {}
      expect(method, 'GET');
    },
  );
  test('F expired POST cannot deliver success', () async {
    final token = RequestToken(timeout: const Duration(milliseconds: 100));
    final svc = BookSourceService(
      client: MockClient((r) async {
        await Future<void>.delayed(const Duration(milliseconds: 240));
        return page();
      }),
    );
    await expectLater(
      svc.searchOrBrowse(
        s.copyWith(authUsername: '', authPassword: ''),
        query: 'probe',
        token: token,
      ),
      throwsA(isA<TimeoutException>()),
    );
  });
}
