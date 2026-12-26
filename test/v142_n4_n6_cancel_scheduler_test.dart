import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/discover/source_home_screen.dart';
import 'package:lumina_read/features/library/library_providers.dart';

class _DirectHttpOverrides extends HttpOverrides {}

class _AbortablePendingClient extends http.BaseClient {
  final Completer<void> requestReceived = Completer<void>();
  bool aborted = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (!requestReceived.isCompleted) requestReceived.complete();
    final completer = Completer<http.StreamedResponse>();
    if (request is http.Abortable && request.abortTrigger != null) {
      request.abortTrigger!.then((_) {
        aborted = true;
        if (!completer.isCompleted) {
          completer.completeError(http.RequestAbortedException(request.url));
        }
      });
    }
    return completer.future;
  }
}

class _InMemoryTestStore extends LibraryStore {
  List<BookSource> storedSources = const [];
  List<String> storedParentGroups = const [];
  List<String> storedGlobalPresetIds = const [];

  @override
  Future<ReaderSettings> loadSettings() async => const ReaderSettings();

  @override
  Future<void> saveSettings(ReaderSettings settings) async {}

  @override
  Future<List<BookSource>> loadBookSources() async => storedSources;

  @override
  Future<void> saveBookSources(List<BookSource> sources) async {
    storedSources = List<BookSource>.from(sources);
  }

  @override
  Future<List<String>> loadParentGroups() async => storedParentGroups;

  @override
  Future<void> saveParentGroups(List<String> groups) async {
    storedParentGroups = List<String>.from(groups);
  }

  @override
  Future<List<String>> loadGlobalSearchSourceIds() async =>
      storedGlobalPresetIds;

  @override
  Future<void> saveGlobalSearchSourceIds(List<String> ids) async {
    storedGlobalPresetIds = List<String>.from(ids);
  }

  @override
  Future<List<BookItem>> loadBooks() async => const [];
}

BookSource _makeJsonSource({
  required String id,
  required String name,
  required String baseUrl,
  required String searchUrlTemplate,
  bool rateLimitDownload = false,
}) {
  return BookSource(
    id: id,
    name: name,
    description: 'stage3 test source',
    type: BookSourceType.customJson,
    baseUrl: baseUrl,
    searchUrlTemplate: searchUrlTemplate,
    rateLimitDownload: rateLimitDownload,
    listPath: 'items',
    titleKey: 'title',
    authorKey: 'author',
    downloadUrlKey: 'download',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('v1.4.2 Stage 3 — N4 Cancellation & Generation Safety', () {
    test(
      'delaying response A then launching B updates UI only with B, aborts A, and leaves queue empty',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final slowArrived = Completer<void>();
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));

          server.listen((HttpRequest req) async {
            final q = req.uri.queryParameters['q'] ?? '';
            if (q == 'slowA') {
              if (!slowArrived.isCompleted) slowArrived.complete();
              await Future<void>.delayed(const Duration(milliseconds: 1600));
              try {
                req.response
                  ..statusCode = 200
                  ..headers.contentType = ContentType.json
                  ..write(
                    jsonEncode({
                      'items': [
                        {
                          'title': '过期结果A',
                          'author': '旧任务',
                          'download': '/dl/a.txt',
                        },
                      ],
                    }),
                  );
                await req.response.close();
              } catch (_) {
                // Client aborted socket early — expected!
              }
              return;
            }
            await Future<void>.delayed(const Duration(milliseconds: 15));
            req.response
              ..statusCode = 200
              ..headers.contentType = ContentType.json
              ..write(
                jsonEncode({
                  'items': [
                    {
                      'title': '最新结果B',
                      'author': '新任务',
                      'download': '/dl/b.txt',
                    },
                  ],
                }),
              );
            await req.response.close();
          });

          final base = 'http://127.0.0.1:${server.port}';
          final source = _makeJsonSource(
            id: 'src_n4_ab',
            name: 'N4 竞态源',
            baseUrl: '$base/search?q=home',
            searchUrlTemplate: '$base/search?q={query}',
          );

          final scheduler = SourceRequestScheduler();
          final store = _InMemoryTestStore();
          final container = ProviderContainer(
            overrides: [
              libraryStoreProvider.overrideWithValue(store),
              sourceRequestSchedulerProvider.overrideWithValue(scheduler),
            ],
          );
          addTearDown(container.dispose);

          await container.read(bookSourcesProvider.notifier).addSource(source);
          final discover = container.read(discoverProvider.notifier);
          discover.selectSource(source.id);

          final swA = Stopwatch()..start();
          final futureA = discover.search(query: 'slowA');
          await slowArrived.future.timeout(const Duration(seconds: 2));

          // Launch B while A is still blocked on server
          await discover.search(query: 'fastB');
          await futureA;
          swA.stop();

          // A must have aborted promptly rather than waiting full 1.6s
          expect(swA.elapsedMilliseconds, lessThan(900));

          final stateAfterB = container.read(discoverProvider);
          expect(stateAfterB.isLoading, isFalse);
          expect(stateAfterB.error, isNull);
          expect(stateAfterB.results.length, 1);
          expect(stateAfterB.results.first.title, '最新结果B');

          // Queue and active slots must return cleanly to zero
          expect(scheduler.stats.activeGlobal, 0);
          expect(scheduler.stats.queuedCount, 0);
          expect(scheduler.stats.totalCancelled, greaterThanOrEqualTo(1));
        }, _DirectHttpOverrides());
      },
    );

    test(
      'cancelling active global search shows no error and never cancels concurrent download',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final slowStarted = Completer<void>();
          final downloadStarted = Completer<void>();
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));

          server.listen((HttpRequest req) async {
            if (req.uri.path == '/slow') {
              if (!slowStarted.isCompleted) slowStarted.complete();
              await Future<void>.delayed(const Duration(seconds: 3));
              try {
                req.response
                  ..statusCode = 200
                  ..write(jsonEncode({'items': []}));
                await req.response.close();
              } catch (_) {}
              return;
            }
            if (req.uri.path == '/fast') {
              req.response
                ..statusCode = 200
                ..headers.contentType = ContentType.json
                ..write(
                  jsonEncode({
                    'items': [
                      {
                        'title': '快源命中书籍',
                        'author': '快源',
                        'download': '/file/book.txt',
                      },
                    ],
                  }),
                );
              await req.response.close();
              return;
            }
            if (req.uri.path == '/file/book.txt') {
              if (!downloadStarted.isCompleted) downloadStarted.complete();
              req.response.statusCode = 200;
              req.response.add(utf8.encode('CHAPTER_1_'));
              await req.response.flush();
              await Future<void>.delayed(const Duration(milliseconds: 220));
              req.response.add(utf8.encode('COMPLETE_PAYLOAD'));
              await req.response.close();
              return;
            }
            req.response.statusCode = 404;
            await req.response.close();
          });

          final base = 'http://127.0.0.1:${server.port}';
          final slowSrc = _makeJsonSource(
            id: 'src_slow',
            name: '慢源',
            baseUrl: '$base/slow',
            searchUrlTemplate: '$base/slow?q={query}',
          );
          final fastSrc = _makeJsonSource(
            id: 'src_fast',
            name: '快源',
            baseUrl: '$base/fast',
            searchUrlTemplate: '$base/fast?q={query}',
          );

          final scheduler = SourceRequestScheduler();
          final store = _InMemoryTestStore();
          final container = ProviderContainer(
            overrides: [
              libraryStoreProvider.overrideWithValue(store),
              sourceRequestSchedulerProvider.overrideWithValue(scheduler),
            ],
          );
          addTearDown(container.dispose);

          final sourcesNotifier = container.read(bookSourcesProvider.notifier);
          await sourcesNotifier.addSource(slowSrc);
          await sourcesNotifier.addSource(fastSrc);
          await container
              .read(globalSearchPresetProvider.notifier)
              .setSources([slowSrc.id, fastSrc.id]);

          final discover = container.read(discoverProvider.notifier);
          final svc = container.read(bookSourceServiceProvider);

          final swSearch = Stopwatch()..start();
          final searchFuture = discover.searchGlobal(query: '轻小说');
          // Start an independent download concurrently
          final downloadFuture = svc.downloadBytes(
            '$base/file/book.txt',
            source: fastSrc,
            token: RequestToken(timeout: const Duration(seconds: 10)),
          );

          await Future.wait([
            slowStarted.future.timeout(const Duration(seconds: 2)),
            downloadStarted.future.timeout(const Duration(seconds: 2)),
          ]);
          await Future<void>.delayed(const Duration(milliseconds: 50));

          // User clicks "停止" (or switches source / leaves Discover tab)
          discover.cancelActiveSearch(reason: 'user_stopped');
          await searchFuture;
          swSearch.stop();

          // Search exited promptly with ZERO error banners and clean cancelled flag
          expect(swSearch.elapsedMilliseconds, lessThan(900));
          final state = container.read(discoverProvider);
          expect(state.isLoading, isFalse);
          expect(state.wasCancelled, isTrue);
          expect(state.error, isNull);
          for (final sec in state.globalSections) {
            expect(sec.isLoading, isFalse);
            expect(sec.error, isNull);
          }
          expect(
            state.globalSections
                .firstWhere((s) => s.source.id == 'src_slow')
                .cancelled,
            isTrue,
          );

          // Concurrent download MUST complete cleanly and intact!
          final bytes = await downloadFuture;
          expect(utf8.decode(bytes), 'CHAPTER_1_COMPLETE_PAYLOAD');
          expect(scheduler.stats.activeGlobal, 0);
          expect(scheduler.stats.queuedCount, 0);
        }, _DirectHttpOverrides());
      },
    );

    testWidgets(
      'popping SourceHomeScreen mid-request cancels HTTP task silently with zero errors',
      (WidgetTester tester) async {
        final slowSrc = _makeJsonSource(
          id: 'src_pop_cancel',
          name: '离页取消测试源',
          baseUrl: 'https://source.example.test/home',
          searchUrlTemplate: 'https://source.example.test/search?q={query}',
        );

        final scheduler = SourceRequestScheduler();
        final abortClient = _AbortablePendingClient();
        final store = _InMemoryTestStore()..storedSources = [slowSrc];

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              libraryStoreProvider.overrideWithValue(store),
              sourceRequestSchedulerProvider.overrideWithValue(scheduler),
              bookSourceServiceProvider.overrideWithValue(
                BookSourceService(client: abortClient, scheduler: scheduler),
              ),
            ],
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      onPressed: () => Navigator.of(ctx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => SourceHomeScreen(source: slowSrc),
                        ),
                      ),
                      child: const Text('打开书源'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开书源'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        expect(abortClient.requestReceived.isCompleted, isTrue);
        expect(scheduler.stats.activeGlobal, 1);
        expect(abortClient.aborted, isFalse);

        // Leave SourceHomeScreen while HTTP request is pending and finish pop transition
        final navState = tester.state<NavigatorState>(find.byType(Navigator));
        navState.pop();
        await tester.pumpAndSettle();

        expect(abortClient.aborted, isTrue);
        expect(scheduler.stats.activeGlobal, 0);
        expect(scheduler.stats.queuedCount, 0);
        expect(scheduler.stats.totalCancelled, greaterThanOrEqualTo(1));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('v1.4.2 Stage 3 — N6 Concurrency, Priority, Fairness & Bounded Retries', () {
    test(
      'enforces global/per-source caps, prevents slow source starvation, and cleans cancelled queued slots',
      () async {
        final scheduler = SourceRequestScheduler(
          globalMaxConcurrency: 4,
          backgroundMaxConcurrency: 3,
          perSourceMaxConcurrency: 2,
          rateLimitedPerSourceMaxConcurrency: 1,
          rateLimitSpacing: const Duration(milliseconds: 40),
        );

        final slowHold = Completer<void>();
        final slowStarted = Completer<void>();
        final slowToken2 = RequestToken();
        final slowToken3 = RequestToken();

        // 1 running + 2 queued on rate-limited slow_src (per-source cap = 1)
        final slow1 = scheduler.run<String>(
          sourceId: 'slow_src',
          priority: RequestPriority.background,
          rateLimited: true,
          action: () async {
            slowStarted.complete();
            await slowHold.future;
            return 'slow1';
          },
        );
        final slow2 = scheduler.run<String>(
          sourceId: 'slow_src',
          priority: RequestPriority.background,
          rateLimited: true,
          token: slowToken2,
          action: () async => 'slow2',
        );
        final slow3 = scheduler.run<String>(
          sourceId: 'slow_src',
          priority: RequestPriority.background,
          rateLimited: true,
          token: slowToken3,
          action: () async => 'slow3',
        );

        await slowStarted.future;
        expect(scheduler.stats.activeBySource['slow_src'], 1);
        expect(scheduler.stats.queuedCount, 2);

        // 4 fast sources MUST complete quickly without being blocked by slow_src!
        final swFast = Stopwatch()..start();
        final fastResults = await Future.wait([
          for (var i = 0; i < 4; i++)
            scheduler.run<String>(
              sourceId: 'fast_$i',
              priority: RequestPriority.background,
              action: () async {
                await Future<void>.delayed(const Duration(milliseconds: 15));
                return 'fast_$i';
              },
            ),
        ]);
        swFast.stop();

        expect(fastResults, ['fast_0', 'fast_1', 'fast_2', 'fast_3']);
        expect(swFast.elapsedMilliseconds, lessThan(400));
        expect(scheduler.stats.peakBySource['slow_src'], 1);
        // Background cap = 3, never exceeded while only background tasks ran
        expect(scheduler.stats.peakGlobal, lessThanOrEqualTo(3));

        // Cancel the 2 queued slow_src tasks -> immediate exit & zero queue occupancy
        slowToken2.cancel(reason: 'dropped');
        slowToken3.cancel(reason: 'dropped');
        await expectLater(slow2, throwsA(isA<RequestCancelledException>()));
        await expectLater(slow3, throwsA(isA<RequestCancelledException>()));
        expect(scheduler.stats.queuedCount, 0);
        expect(scheduler.stats.totalCancelled, 2);

        slowHold.complete();
        expect(await slow1, 'slow1');
        expect(scheduler.stats.activeGlobal, 0);
        expect(scheduler.stats.queuedCount, 0);
      },
    );

    test(
      'interactive requests preempt queued background work and use reserved slot immediately',
      () async {
        final scheduler = SourceRequestScheduler(
          globalMaxConcurrency: 4,
          backgroundMaxConcurrency: 3,
          perSourceMaxConcurrency: 2,
        );

        final bgGate = Completer<void>();
        final bgStarted = <Completer<void>>[
          Completer<void>(),
          Completer<void>(),
          Completer<void>(),
        ];
        final finishOrder = <String>[];

        // Fill all 3 background slots
        final bgRunning = <Future<void>>[
          for (var i = 0; i < 3; i++)
            scheduler.run<void>(
              sourceId: 'bg_src_$i',
              priority: RequestPriority.background,
              action: () async {
                bgStarted[i].complete();
                await bgGate.future;
                finishOrder.add('bg_$i');
              },
            ),
        ];
        await Future.wait(bgStarted.map((c) => c.future));

        // Queue 2 additional background tasks (must wait because bg cap = 3)
        final bgQueued = <Future<void>>[
          for (var i = 3; i < 5; i++)
            scheduler.run<void>(
              sourceId: 'bg_src_$i',
              priority: RequestPriority.background,
              action: () async {
                finishOrder.add('bg_$i');
              },
            ),
        ];
        expect(scheduler.stats.queuedCount, 2);

        // Submit an interactive task -> must start IMMEDIATELY via 4th reserved slot!
        final swInteractive = Stopwatch()..start();
        final interactiveValue = await scheduler.run<String>(
          sourceId: 'reader_src',
          priority: RequestPriority.interactive,
          action: () async {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            finishOrder.add('interactive');
            return 'page_loaded';
          },
        );
        swInteractive.stop();

        expect(interactiveValue, 'page_loaded');
        expect(swInteractive.elapsedMilliseconds, lessThan(200));
        expect(finishOrder.first, 'interactive');
        expect(scheduler.stats.peakGlobal, 4);

        // Release background tasks and verify queue drains + records wait time
        bgGate.complete();
        await Future.wait([...bgRunning, ...bgQueued]);
        expect(scheduler.stats.activeGlobal, 0);
        expect(scheduler.stats.queuedCount, 0);
        expect(scheduler.stats.lastQueueWaitMs, greaterThanOrEqualTo(0));
      },
    );

    test(
      'bounded retries recover from transient 429/503, stop at maxRetries, skip 404, and abort backoff on cancel',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          var flakyHits = 0;
          var always503Hits = 0;
          var notFoundHits = 0;
          final backoffHit = Completer<void>();

          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));

          server.listen((HttpRequest req) async {
            switch (req.uri.path) {
              case '/flaky-429':
                flakyHits++;
                if (flakyHits <= 2) {
                  req.response
                    ..statusCode = 429
                    ..headers.set('Retry-After', '0')
                    ..write('rate limited');
                  await req.response.close();
                } else {
                  req.response
                    ..statusCode = 200
                    ..headers.contentType = ContentType.json
                    ..write(
                      jsonEncode({
                        'items': [
                          {
                            'title': '限流恢复成功',
                            'author': '测试',
                            'download': '/dl/ok.txt',
                          },
                        ],
                      }),
                    );
                  await req.response.close();
                }
              case '/always-503':
                always503Hits++;
                req.response
                  ..statusCode = 503
                  ..headers.set('Retry-After', '0')
                  ..write('service unavailable');
                await req.response.close();
              case '/not-found':
                notFoundHits++;
                req.response
                  ..statusCode = 404
                  ..write('missing');
                await req.response.close();
              case '/slow-backoff':
                if (!backoffHit.isCompleted) backoffHit.complete();
                req.response
                  ..statusCode = 503
                  ..headers.set('Retry-After', '5')
                  ..write('busy');
                await req.response.close();
              default:
                req.response.statusCode = 404;
                await req.response.close();
            }
          });

          final base = 'http://127.0.0.1:${server.port}';
          final scheduler = SourceRequestScheduler(
            maxRetries: 2,
            baseBackoff: const Duration(milliseconds: 50),
            maxBackoff: const Duration(milliseconds: 1500),
          );
          final svc = BookSourceService(scheduler: scheduler);

          // 1. 429 twice -> 200 on 3rd attempt (2 retries)
          final flakySrc = _makeJsonSource(
            id: 'flaky_src',
            name: '限流源',
            baseUrl: '$base/flaky-429',
            searchUrlTemplate: '$base/flaky-429',
          );
          final recovered = await svc.searchOrBrowse(flakySrc, query: '');
          expect(recovered.length, 1);
          expect(recovered.first.title, '限流恢复成功');
          expect(flakyHits, 3);
          expect(scheduler.stats.totalRetries, 2);

          // 2. Persistent 503 stops cleanly after 1 + 2 = 3 attempts
          final failSrc = _makeJsonSource(
            id: 'fail_503',
            name: '故障源',
            baseUrl: '$base/always-503',
            searchUrlTemplate: '$base/always-503',
          );
          await expectLater(
            svc.searchOrBrowse(failSrc, query: ''),
            throwsA(
              isA<Exception>().having(
                (e) => e.toString(),
                'message',
                contains('503'),
              ),
            ),
          );
          expect(always503Hits, 3);

          // 3. Non-retryable 404 fails immediately with 0 retries
          final notFoundSrc = _makeJsonSource(
            id: 'fail_404',
            name: '404源',
            baseUrl: '$base/not-found',
            searchUrlTemplate: '$base/not-found',
          );
          await expectLater(
            svc.searchOrBrowse(notFoundSrc, query: ''),
            throwsA(
              isA<Exception>().having(
                (e) => e.toString(),
                'message',
                contains('404'),
              ),
            ),
          );
          expect(notFoundHits, 1);

          // 4. Cancelling during retry backoff sleep wakes immediately
          final backoffSrc = _makeJsonSource(
            id: 'backoff_src',
            name: '退避源',
            baseUrl: '$base/slow-backoff',
            searchUrlTemplate: '$base/slow-backoff',
          );
          final cancelToken = RequestToken(timeout: const Duration(seconds: 10));
          final swCancel = Stopwatch()..start();
          final pending = svc.searchOrBrowse(
            backoffSrc,
            query: '',
            token: cancelToken,
          );
          await backoffHit.future.timeout(const Duration(seconds: 2));
          await Future<void>.delayed(const Duration(milliseconds: 40));
          cancelToken.cancel(reason: 'abort_backoff');
          await expectLater(
            pending,
            throwsA(isA<RequestCancelledException>()),
          );
          swCancel.stop();
          expect(swCancel.elapsedMilliseconds, lessThan(500));
          expect(scheduler.stats.activeGlobal, 0);
          expect(scheduler.stats.queuedCount, 0);
        }, _DirectHttpOverrides());
      },
    );
  });
}
