import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/sources/source_auth_policy.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/discover/source_home_screen.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

BookSource _zlibSource({
  String id = 'zlib_r2_a',
  String baseUrl = 'https://books.invalid',
  String user = 'alice@example.invalid',
  String pass = 'alice-pass-r2',
  String cookie = '',
  bool enabled = true,
  bool rateLimit = false,
  String ruleJson =
      '{"engine":"zlibrary","searchPath":"/eapi/book/search","popularPath":"/eapi/book/most-popular"}',
}) => BookSource(
  id: id,
  name: 'Synthetic ZLib A',
  description: 'Synthetic test source for Round 2 Fix A',
  type: BookSourceType.customJson,
  baseUrl: baseUrl,
  searchUrlTemplate: '/eapi/book/search',
  enabled: enabled,
  authUsername: user,
  authPassword: pass,
  cookieHeader: cookie,
  rateLimitDownload: rateLimit,
  ruleJson: ruleJson,
);

http.Response _loginOk({String uid = '101', String key = 'key_alice'}) =>
    http.Response(
      jsonEncode({
        'success': 1,
        'user': {'id': uid, 'remix_userkey': key},
      }),
      200,
      headers: {
        'content-type': 'application/json',
        'set-cookie':
            'remix_userid=$uid; Path=/; Secure, remix_userkey=$key; Path=/; Secure',
      },
    );

http.Response _searchOk({
  String id = '42',
  String title = 'Synthetic Star',
  String extension = 'epub',
}) => http.Response(
  jsonEncode({
    'success': 1,
    'books': [
      {
        'id': id,
        'hash': 'h$id',
        'title': title,
        'author': 'QA Author',
        'extension': extension,
        'href': '/book/$id/h$id/star.html',
      },
    ],
  }),
  200,
  headers: {'content-type': 'application/json'},
);

List<int> _minimalValidEpubBytes() {
  final archive = Archive()
    ..addFile(
      ArchiveFile.noCompress(
        'mimetype',
        'application/epub+zip'.length,
        utf8.encode('application/epub+zip'),
      ),
    )
    ..addFile(
      ArchiveFile.string(
        'META-INF/container.xml',
        '<?xml version="1.0" encoding="UTF-8"?>'
            '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
            '<rootfiles><rootfile full-path="OEBPS/content.opf" '
            'media-type="application/oebps-package+xml"/></rootfiles></container>',
      ),
    )
    ..addFile(
      ArchiveFile.string(
        'OEBPS/content.opf',
        '<?xml version="1.0" encoding="UTF-8"?>'
            '<package xmlns="http://www.idpf.org/2007/opf" version="3.0">'
            '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
            '<dc:title>Valid Book</dc:title><dc:creator>Author</dc:creator></metadata>'
            '<manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>'
            '<spine><itemref idref="c1"/></spine></package>',
      ),
    )
    ..addFile(
      ArchiveFile.string(
        'OEBPS/ch1.xhtml',
        '<?xml version="1.0" encoding="UTF-8"?>'
            '<html xmlns="http://www.w3.org/1999/xhtml"><body><p>Hello world</p></body></html>',
      ),
    );
  return ZipEncoder().encode(archive);
}

class _InMemorySourceStore extends LibraryStore {
  _InMemorySourceStore({super.directory});
  List<BookSource> sources = const [];
  List<String> groups = const [];

  @override
  Future<List<BookSource>> loadBookSources() async =>
      List<BookSource>.from(sources);

  @override
  Future<void> saveBookSources(List<BookSource> next) async {
    sources = List<BookSource>.from(next);
  }

  @override
  Future<List<String>> loadParentGroups() async => List<String>.from(groups);

  @override
  Future<void> saveParentGroups(List<String> next) async {
    groups = List<String>.from(next);
  }

  @override
  Future<List<BookItem>> loadBooks() async => const [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('Round 2 · A · Pre-enqueue session binding & lifecycle cancellation', () {
    for (final remove in [false, true]) {
      test(
        'same-turn clearSession before dispatch aborts with 0 requests and empty cookies (remove=$remove)',
        () async {
          var present = true;
          final paths = <String>[];
          final src = _zlibSource();
          final svc = BookSourceService(
            hasPersistedSource: (_) => present,
            isSessionScopeValid: (_, _) => present,
            client: MockClient((r) async {
              paths.add(r.url.path);
              return r.url.path.endsWith('login') ? _loginOk() : _searchOk();
            }),
          );

          final pending = svc.searchOrBrowse(src, query: 'demo');
          present = !remove;
          svc.clearSession(src.id);

          await expectLater(
            pending,
            throwsA(isA<RequestCancelledException>()),
          );
          expect(paths, isEmpty);
          expect(
            svc.cookieStore.cookieHeaderFor(
              source: src,
              uri: Uri.parse(src.baseUrl),
            ),
            isEmpty,
          );
          expect(svc.scheduler.stats.activeGlobal, 0);
          expect(svc.scheduler.stats.queuedCount, 0);
        },
      );
    }

    test(
      'deleted persisted session source is NEVER misclassified as unsaved preview; explicit temporary preview works',
      () async {
        var calls = 0;
        final src = _zlibSource();
        final svc = BookSourceService(
          hasPersistedSource: (_) => false,
          isSessionScopeValid: (_, _) => false,
          client: MockClient((r) async {
            calls++;
            return r.url.path.endsWith('login') ? _loginOk() : _searchOk();
          }),
        );

        await expectLater(
          svc.searchOrBrowse(src, query: 'demo'),
          throwsA(isA<RequestCancelledException>()),
        );
        expect(calls, 0);

        // Explicit temporary preview bypasses persisted-source check while
        // still honoring session epoch & cancellation!
        final previewHits = await svc.searchOrBrowse(
          src,
          query: 'demo',
          isTemporaryPreview: true,
        );
        expect(previewHits, hasLength(1));
        expect(calls, 2); // login + search
      },
    );

    test(
      'capacity-1 saturated queue: clear, disable, delete, account switch, and delete+recreate same ID all cancel queued task with 0 requests and free capacity',
      () async {
        for (final mode in const [
          'clear',
          'disable',
          'delete',
          'switch_account',
          'delete_and_recreate_same_id',
        ]) {
          final tmp = await Directory.systemTemp.createTemp('r2_a_$mode');
          addTearDown(() async {
            if (await tmp.exists()) await tmp.delete(recursive: true);
          });
          final store = LibraryStore(directory: tmp);
          final scheduler = SourceRequestScheduler(
            globalMaxConcurrency: 4,
            perSourceMaxConcurrency: 1,
            rateLimitedPerSourceMaxConcurrency: 1,
            rateLimitSpacing: Duration.zero,
          );
          final holderStarted = Completer<void>();
          final releaseHolder = Completer<void>();
          final requests = <String>[];

          final client = MockClient((r) async {
            final key = '${r.method} ${r.url.path} ${r.body}';
            requests.add(key);
            if (r.url.path == '/eapi/book/most-popular') {
              if (!holderStarted.isCompleted) holderStarted.complete();
              await releaseHolder.future;
              return _searchOk(title: 'Holder');
            }
            if (r.url.path == '/eapi/user/login') {
              final isBob = r.body.contains('bob');
              return _loginOk(
                uid: isBob ? '202' : '101',
                key: isBob ? 'key_bob' : 'key_alice',
              );
            }
            return _searchOk(
              title: r.body.contains('after_new') ? 'Fresh Book' : 'Stale Book',
            );
          });

          final container = ProviderContainer(
            overrides: [
              libraryStoreProvider.overrideWithValue(store),
              sourceRequestSchedulerProvider.overrideWithValue(scheduler),
              bookSourceServiceProvider.overrideWith(
                (ref) => BookSourceService(
                  client: client,
                  cookieStore: ref.read(sourceCookieStoreProvider),
                  scheduler: ref.read(sourceRequestSchedulerProvider),
                  hasPersistedSource: (id) =>
                      ref.read(bookSourcesByIdProvider).containsKey(id),
                  isSessionScopeValid: (id, expectedKey) {
                    final cur = ref.read(bookSourcesByIdProvider)[id];
                    if (cur == null || !cur.enabled) return false;
                    return SourceAuthPolicy.accountFingerprint(cur) ==
                        expectedKey;
                  },
                ),
              ),
            ],
          );
          addTearDown(container.dispose);

          await container.read(bookSourcesProvider.notifier).ready;
          final srcAlice = _zlibSource(
            id: 'same_id_src',
            cookie: 'remix_userid=101; remix_userkey=manual_alice',
            rateLimit: true,
          );
          final added = await container
              .read(bookSourcesProvider.notifier)
              .addSource(srcAlice);
          expect(added, isTrue, reason: 'mode=$mode failed to persist srcAlice');

          final svc = container.read(bookSourceServiceProvider);

          // 1. Occupy the single per-source slot with Task 1 (browse).
          final holderFuture = svc.searchOrBrowse(srcAlice, query: '');
          final holderExpect = expectLater(
            holderFuture,
            throwsA(isA<RequestCancelledException>()),
          );
          await holderStarted.future;

          // 2. Enqueue Task 2 behind Task 1 (must queue because cap=1).
          final queuedFuture = svc.searchOrBrowse(srcAlice, query: 'stale_q');
          final queuedExpect = expectLater(
            queuedFuture,
            throwsA(isA<RequestCancelledException>()),
            reason: 'mode=$mode must cancel queued task immediately',
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(scheduler.stats.queuedCount, 1);

          // 3. Inject lifecycle mutation while Task 2 is still queued!
          final srcBob = srcAlice.copyWith(
            authUsername: 'bob@example.invalid',
            authPassword: 'bob-pass-r2',
            cookieHeader: '',
          );
          switch (mode) {
            case 'clear':
              svc.clearSession(srcAlice.id);
            case 'disable':
              await container
                  .read(bookSourcesProvider.notifier)
                  .toggleEnabled(srcAlice.id, false);
            case 'delete':
              await container
                  .read(bookSourcesProvider.notifier)
                  .removeSource(srcAlice.id);
            case 'switch_account':
              await container
                  .read(bookSourcesProvider.notifier)
                  .updateSource(srcBob);
            case 'delete_and_recreate_same_id':
              await container
                  .read(bookSourcesProvider.notifier)
                  .removeSource(srcAlice.id);
              // Immediately recreate with EXACT same id & credentials!
              final reAdded = await container
                  .read(bookSourcesProvider.notifier)
                  .addSource(srcAlice);
              expect(reAdded, isTrue);
          }

          // Queued Task 2 MUST fail immediately with RequestCancelledException!
          await queuedExpect;

          // Release Task 1 (also cancelled by invalidation).
          releaseHolder.complete();
          await holderExpect;

          // Verify ZERO requests were ever sent for queued Task 2 ('stale_q')!
          expect(
            requests.where((r) => r.contains('stale_q')),
            isEmpty,
            reason: 'mode=$mode sent network traffic for stale queued task',
          );
          expect(scheduler.stats.activeGlobal, 0);
          expect(scheduler.stats.queuedCount, 0);

          // Verify fresh valid task works afterwards when source is active!
          if (mode == 'switch_account') {
            final bobHits = await svc.searchOrBrowse(srcBob, query: 'after_new');
            expect(bobHits.single.title, 'Fresh Book');
            expect(
              svc.cookieStore.cookieHeaderFor(
                source: srcBob,
                uri: Uri.parse(srcBob.baseUrl),
              ),
              contains('remix_userkey=key_bob'),
            );
          } else if (mode == 'delete_and_recreate_same_id' || mode == 'clear') {
            final freshHits = await svc.searchOrBrowse(
              srcAlice,
              query: 'after_new',
            );
            expect(freshHits.single.title, 'Fresh Book');
          }
        }
      },
    );

    test(
      'mid-flight invalidation during detail enrichment keeps outer token registered (no premature unregister) and stops remaining detail calls',
      () async {
        final detail1Started = Completer<void>();
        final releaseDetail1 = Completer<void>();
        var detailCalls = 0;

        final src = _zlibSource(
          cookie: 'remix_userid=1; remix_userkey=ok',
          rateLimit: true, // serial enrichment so we deterministically pause on item 1
        );
        final svc = BookSourceService(
          client: MockClient((r) async {
            if (r.url.path == '/eapi/book/search') {
              return http.Response(
                jsonEncode({
                  'success': 1,
                  'books': [
                    for (var i = 1; i <= 4; i++)
                      {
                        'id': '$i',
                        'hash': 'h$i',
                        'title': 'Book $i',
                        'href': '/book/$i/h$i/b.html',
                      },
                  ],
                }),
                200,
                headers: {'content-type': 'application/json'},
              );
            }
            if (r.url.path.startsWith('/eapi/book/')) {
              detailCalls++;
              if (detailCalls == 1) {
                detail1Started.complete();
                await releaseDetail1.future;
              }
              return http.Response(
                jsonEncode({
                  'success': 1,
                  'book': {'extension': 'pdf'},
                }),
                200,
                headers: {'content-type': 'application/json'},
              );
            }
            return http.Response('{}', 404);
          }),
        );

        final searchFuture = svc.searchOrBrowse(src, query: 'enrich');
        await detail1Started.future;

        // Clear session while inside detail enrichment (AFTER search inner
        // _sendWithSessionDetailed already finished and exited!).
        svc.clearSession(src.id);
        releaseDetail1.complete();

        await expectLater(
          searchFuture,
          throwsA(isA<RequestCancelledException>()),
        );
        // Must NOT have started detail calls 2, 3, or 4!
        expect(detailCalls, 1);
      },
    );

    test(
      'mid-flight invalidation during 2-hop download aborts cleanly before returning bytes',
      () async {
        final cdnStarted = Completer<void>();
        final releaseCdn = Completer<void>();
        final epubBytes = _minimalValidEpubBytes();

        final src = _zlibSource(cookie: 'remix_userid=1; remix_userkey=ok');
        final svc = BookSourceService(
          client: MockClient((r) async {
            if (r.url.path == '/eapi/book/9/h9/file') {
              return http.Response(
                jsonEncode({
                  'success': 1,
                  'file': {'downloadLink': 'https://cdn.example.invalid/book9.epub'},
                }),
                200,
                headers: {'content-type': 'application/json'},
              );
            }
            if (r.url.host == 'cdn.example.invalid') {
              cdnStarted.complete();
              await releaseCdn.future;
              return http.Response.bytes(
                epubBytes,
                200,
                headers: {'content-type': 'application/epub+zip'},
              );
            }
            return http.Response('{}', 404);
          }),
        );

        final dlFuture = svc.downloadBytes(
          'https://books.invalid/eapi/book/9/h9/file',
          source: src,
          expectedExtension: 'epub',
        );
        await cdnStarted.future;
        svc.clearSession(src.id);
        releaseCdn.complete();

        await expectLater(
          dlFuture,
          throwsA(isA<RequestCancelledException>()),
        );
      },
    );

    testWidgets(
      'SourceHomeScreen never uses stale deleted widget.source for refresh or late UI update',
      (tester) async {
        final tmp = Directory.systemTemp.createTempSync('r2_a_home_ui');
        addTearDown(() {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        var apiCalls = 0;
        final firstLoadStarted = Completer<void>();
        final releaseFirstLoad = Completer<void>();

        final client = MockClient((r) async {
          apiCalls++;
          if (!firstLoadStarted.isCompleted) firstLoadStarted.complete();
          await releaseFirstLoad.future;
          return _searchOk(title: 'Should Never Render After Delete');
        });

        final src = _zlibSource(
          id: 'ui_del_src',
          cookie: 'remix_userid=1; remix_userkey=ok',
        );
        final store = _InMemorySourceStore(directory: tmp)..sources = [src];
        final container = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            bookSourceServiceProvider.overrideWith(
              (ref) => BookSourceService(
                client: client,
                cookieStore: ref.read(sourceCookieStoreProvider),
                scheduler: ref.read(sourceRequestSchedulerProvider),
                hasPersistedSource: (id) =>
                    ref.read(bookSourcesByIdProvider).containsKey(id),
                isSessionScopeValid: (id, expectedKey) {
                  final cur = ref.read(bookSourcesByIdProvider)[id];
                  if (cur == null || !cur.enabled) return false;
                  return SourceAuthPolicy.accountFingerprint(cur) ==
                      expectedKey;
                },
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        await container.read(bookSourcesProvider.notifier).ready;

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(home: SourceHomeScreen(source: src)),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        expect(firstLoadStarted.isCompleted, isTrue);
        expect(apiCalls, 1);

        // Delete via real Provider while SourceHomeScreen's first load is in flight!
        var removed = false;
        unawaited(
          container
              .read(bookSourcesProvider.notifier)
              .removeSource(src.id)
              .whenComplete(() => removed = true),
        );
        for (var i = 0; i < 100 && !removed; i++) {
          await tester.pump(const Duration(milliseconds: 10));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
        }
        expect(removed, isTrue);
        releaseFirstLoad.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('Should Never Render After Delete'), findsNothing);
        expect(find.textContaining('已删除'), findsWidgets);

        // Even if user triggers another search on the still-open screen, 0 new calls!
        final callsBeforeRetry = apiCalls;
        await tester.enterText(find.byType(TextField), 'after_delete');
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(apiCalls, callsBeforeRetry);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
