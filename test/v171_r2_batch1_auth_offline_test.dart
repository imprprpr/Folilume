import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/manga.dart';
import 'package:lumina_read/core/offline/offline_download.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/image_request_headers.dart';
import 'package:lumina_read/core/sources/manga_source_engine.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/sources/source_cookie_store.dart';
import 'package:lumina_read/core/sources/source_identity.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/discover/source_transfer.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/library/widgets/book_cover_art.dart';
import 'package:lumina_read/features/manga/manga_follow_provider.dart';
import 'package:lumina_read/features/manga/offline_download_provider.dart';
import 'package:lumina_read/features/reader/online_manga_reader_screen.dart';
import 'package:lumina_read/features/reader/reader_session.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DirectHttpOverrides extends HttpOverrides {}

List<int> _makeValidPng(int seed) {
  final base = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
  );
  final pad = List<int>.generate(256, (i) => ((seed * 31 + i) % 26) + 65);
  final textData = Uint8List.fromList([...utf8.encode('Tag\x00s$seed:'), ...pad]);
  final chunkType = utf8.encode('tEXt');
  final lenBytes = ByteData(4)..setUint32(0, textData.length);
  final crcInput = Uint8List(4 + textData.length)
    ..setRange(0, 4, chunkType)
    ..setRange(4, 4 + textData.length, textData);
  var crc = 0xFFFFFFFF;
  for (final b in crcInput) {
    crc ^= b;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (crc >>> 1) ^ 0xEDB88320 : crc >>> 1;
    }
  }
  final crcBytes = ByteData(4)..setUint32(0, crc ^ 0xFFFFFFFF);
  return <int>[
    ...base.sublist(0, base.length - 12),
    ...lenBytes.buffer.asUint8List(),
    ...chunkType,
    ...textData,
    ...crcBytes.buffer.asUint8List(),
    ...base.sublist(base.length - 12),
  ];
}

class _ControllableMangaEngine extends MangaSourceEngine {
  _ControllableMangaEngine({this.onPages});

  final Future<MangaPageBundle> Function(
    BookSource s,
    String chapterUrl,
    RequestToken? token,
  )?
  onPages;

  int bookInfoCalls = 0;
  int chapterCalls = 0;
  int pageCalls = 0;
  final List<String> clearedSessions = <String>[];
  final List<String> cancelledGroups = <String>[];

  @override
  Future<void> clearSession(String sourceId) async {
    clearedSessions.add(sourceId);
  }

  @override
  Future<void> cancelGroup(String groupId) async {
    cancelledGroups.add(groupId);
  }

  @override
  Future<MangaBookInfo> bookInfo(
    BookSource source,
    String bookUrl, {
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    if (ensureNetworkAllowed != null && !(await ensureNetworkAllowed!())) {
      throw OfflineModeBlockedException();
    }
    bookInfoCalls++;
    return MangaBookInfo(
      title: 'Comic',
      author: 'Author',
      bookUrl: bookUrl,
      tocUrl: bookUrl,
    );
  }

  @override
  Future<List<MangaChapter>> chapters(
    BookSource source,
    String bookUrl, {
    required Map<String, dynamic> book,
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    if (ensureNetworkAllowed != null && !(await ensureNetworkAllowed!())) {
      throw OfflineModeBlockedException();
    }
    chapterCalls++;
    return [
      MangaChapter(id: 'c1', title: 'C01', url: '${source.baseUrl}/ch1'),
    ];
  }

  @override
  Future<MangaPageBundle> pages(
    BookSource source,
    String chapterUrl, {
    required Map<String, dynamic> book,
    required Map<String, dynamic> chapter,
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    if (ensureNetworkAllowed != null && !(await ensureNetworkAllowed!())) {
      throw OfflineModeBlockedException();
    }
    pageCalls++;
    if (onPages != null) return onPages!(source, chapterUrl, token);
    return MangaPageBundle(
      chapterTitle: 'C01',
      images: [MangaImage(url: '${source.baseUrl}/ch1/p0.png')],
    );
  }
}

class _FaultingOfflinePrefStore extends LibraryStore {
  _FaultingOfflinePrefStore({
    required super.directory,
    required this.offlineModeLoader,
  });

  final Future<bool> Function({bool throwOnError}) offlineModeLoader;

  @override
  Future<bool> loadOfflineModeOnly({bool throwOnError = false}) =>
      offlineModeLoader(throwOnError: throwOnError);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late String baseUrl;
  late Directory tempVault;
  late LibraryStore store;

  final pageBytes = <String, List<int>>{};
  final getCounts = <String, int>{};
  final lastHeadersByPath = <String, Map<String, String>>{};
  final delayedResponses = <String, Completer<void>>{};
  final setCookieByPath = <String, String>{};

  setUpAll(() async {
    HttpOverrides.global = _DirectHttpOverrides();
    for (var i = 0; i < 12; i++) {
      pageBytes['/ch1/p$i.png'] = _makeValidPng(100 + i);
      pageBytes['/ch2/p$i.png'] = _makeValidPng(200 + i);
    }
    pageBytes['/cover.png'] = _makeValidPng(777);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final path = req.uri.path;
      getCounts[path] = (getCounts[path] ?? 0) + 1;
      final hdrs = <String, String>{};
      req.headers.forEach((k, vals) => hdrs[k.toLowerCase()] = vals.join('; '));
      lastHeadersByPath[path] = hdrs;

      final gate = delayedResponses[path];
      if (gate != null && !gate.isCompleted) {
        await gate.future;
      }

      final cookieToSet = setCookieByPath[path];
      if (cookieToSet != null) {
        req.response.headers.set('set-cookie', cookieToSet);
      }

      if (path == '/opds') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType('application', 'atom+xml')
          ..write(
            '<?xml version="1.0" encoding="utf-8"?><feed xmlns="http://www.w3.org/2005/Atom"><title>Test</title></feed>',
          );
        await req.response.close();
        return;
      }

      final data = pageBytes[path];
      if (data == null) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      req.response
        ..statusCode = 200
        ..headers.set('content-type', 'image/png')
        ..headers.set(
          'etag',
          '"${sha256.convert(data).toString().substring(0, 12)}"',
        )
        ..headers.contentLength = data.length
        ..add(data);
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
    HttpOverrides.global = null;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempVault = await Directory.systemTemp.createTemp('lumina_r2_b1_');
    store = LibraryStore(directory: tempVault);
    getCounts.clear();
    lastHeadersByPath.clear();
    delayedResponses.clear();
    setCookieByPath.clear();
  });

  tearDown(() async {
    if (await tempVault.exists()) {
      try {
        await tempVault.delete(recursive: true);
      } catch (_) {}
    }
  });

  BookSource makeSource({
    String id = 'src_a',
    String name = 'Source A',
    String? url,
    BookSourceType type = BookSourceType.legadoJs,
    String user = 'alice',
    String pass = 'alice_secret_pw',
    String cookie = 'sid=alice_cookie',
    String ua = 'LuminaCustom/1.0',
  }) {
    final u = url ?? baseUrl;
    return BookSource(
      id: id,
      name: name,
      description: 'desc',
      type: type,
      baseUrl: u,
      searchUrlTemplate: '$u/search?q={{key}}',
      authUsername: user,
      authPassword: pass,
      cookieHeader: cookie,
      userAgent: ua,
    );
  }

  BookItem makeOnlineBook({
    String id = 'bk_manga_1',
    String title = 'Synthetic Manga 1',
    String sourceId = 'src_a',
    String? coverUrl,
  }) => BookItem(
    id: id,
    fileHash: sha256.convert(utf8.encode(id)).toString(),
    title: title,
    author: 'Tester',
    format: BookFormat.onlineManga,
    filePath: '',
    fileSize: 0,
    accentColorValue: 0xFF335577,
    addedAt: DateTime(2026, 12, 1),
    remoteBookUrl: '$baseUrl/book/$id',
    sourceId: sourceId,
    sourceName: 'Source',
    remoteCoverUrl: coverUrl ?? '$baseUrl/cover.png',
  );

  group('B01: Per-credential isolation, large packs & late-response rejection', () {
    test(
      'same-origin A->B simultaneous user+cookie change, step edits, password-only rotation, origin/scheme/port changes & restart headers',
      () async {
        final engine = _ControllableMangaEngine();
        final c1 = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            mangaSourceEngineProvider.overrideWithValue(engine),
          ],
        );
        addTearDown(c1.dispose);
        final notifier = c1.read(bookSourcesProvider.notifier);
        await notifier.ready;

        final srcA = makeSource(id: 'src_a', type: BookSourceType.opds, url: '$baseUrl/opds');
        final srcOther = makeSource(
          id: 'src_other',
          name: 'Account C Source',
          url: '$baseUrl/opds',
          user: 'carol',
          pass: 'carol_pw',
          cookie: 'sid=carol_cookie',
        );
        await notifier.addSource(srcA);
        await notifier.addSource(srcOther);

        // Unrelated local 3rd book must remain untouched throughout.
        final localBook = await store.importBytes(
          bytes: Uint8List.fromList(utf8.encode('Chapter 1\nLocal book content.')),
          filename: 'unrelated_third.txt',
          existingBooks: const [],
        );
        await store.saveBooks([localBook!]);

        // 1. Same-origin A->B changing BOTH username and cookie while password still holds old value!
        await notifier.updateSource(
          srcA.copyWith(authUsername: 'bob', cookieHeader: 'sid=bob_cookie'),
        );
        final afterAB = (await store.loadBookSources()).firstWhere((s) => s.id == 'src_a');
        expect(afterAB.authUsername, 'bob');
        expect(afterAB.cookieHeader, 'sid=bob_cookie');
        expect(afterAB.authPassword, isEmpty, reason: 'Old alice password must be cleared');
        expect(engine.clearedSessions, contains('src_a'));
        expect(engine.cancelledGroups, contains('source_src_a'));

        // Verify actual HTTP request headers after fresh restart!
        final cRestart = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        addTearDown(cRestart.dispose);
        await cRestart.read(bookSourcesProvider.notifier).ready;
        final restartedB = cRestart
            .read(bookSourcesProvider)
            .firstWhere((s) => s.id == 'src_a');
        final svc = BookSourceService(client: http.Client());
        await svc.searchOrBrowse(restartedB);
        final sentAuth = lastHeadersByPath['/opds']?['authorization'] ?? '';
        final expectedBasic = 'Basic ${base64Encode(utf8.encode('bob:'))}';
        expect(sentAuth, expectedBasic);
        expect(sentAuth, isNot(contains(base64Encode(utf8.encode('alice_secret_pw')))));
        expect(lastHeadersByPath['/opds']?['cookie'], 'sid=bob_cookie');

        // 2. Step-by-step edit: set bob's password, then rotate password only (same subject keeps config).
        await notifier.updateSource(afterAB.copyWith(authPassword: 'bob_pw_1'));
        final withPw1 = (await store.loadBookSources()).firstWhere((s) => s.id == 'src_a');
        expect(withPw1.authPassword, 'bob_pw_1');
        expect(withPw1.userAgent, 'LuminaCustom/1.0');

        final revBeforeRotate = c1.read(sourceSessionRevisionsProvider)['src_a'] ?? 0;
        await notifier.updateSource(withPw1.copyWith(authPassword: 'bob_pw_2'));
        final withPw2 = (await store.loadBookSources()).firstWhere((s) => s.id == 'src_a');
        expect(withPw2.authUsername, 'bob');
        expect(withPw2.authPassword, 'bob_pw_2');
        expect(withPw2.userAgent, 'LuminaCustom/1.0');
        expect(
          c1.read(sourceSessionRevisionsProvider)['src_a'] ?? 0,
          greaterThan(revBeforeRotate),
        );

        // 3. Same-origin legitimate non-credential update preserves bob's credentials.
        await notifier.updateSource(withPw2.copyWith(name: 'Renamed Bob Source'));
        final renamed = (await store.loadBookSources()).firstWhere((s) => s.id == 'src_a');
        expect(renamed.name, 'Renamed Bob Source');
        expect(renamed.authUsername, 'bob');
        expect(renamed.authPassword, 'bob_pw_2');
        expect(renamed.cookieHeader, 'sid=bob_cookie');

        // 4. Scheme change (http -> https), port change, and host change strip unchanged old creds.
        await notifier.updateSource(
          renamed.copyWith(baseUrl: 'https://127.0.0.1:${server.port}/opds'),
        );
        final afterScheme = (await store.loadBookSources()).firstWhere((s) => s.id == 'src_a');
        expect(afterScheme.authUsername, isEmpty);
        expect(afterScheme.authPassword, isEmpty);
        expect(afterScheme.cookieHeader, isEmpty);

        // Restore creds then test port change & host change.
        await notifier.updateSource(
          afterScheme.copyWith(
            baseUrl: 'https://host-a.example.test:8443/opds',
            authUsername: 'dave',
            authPassword: 'dave_pw',
            cookieHeader: 'sid=dave',
          ),
        );
        final onPort8443 = (await store.loadBookSources()).firstWhere((s) => s.id == 'src_a');
        // Cross-port/cross-scheme headers must NOT attach Basic Auth or HTTPS cookie!
        final downgradedHeaders = svc.buildHeadersForTest(
          onPort8443,
          targetUri: Uri.parse('http://host-a.example.test:8080/opds'),
        );
        expect(downgradedHeaders.containsKey('Authorization'), isFalse);
        expect(downgradedHeaders.containsKey('Cookie'), isFalse);
        final imgDowngraded = ImageRequestHeaders.resolve(
          imageUrl: 'http://host-a.example.test:8080/p.png',
          source: onPort8443,
        );
        expect(imgDowngraded.headers.containsKey('Authorization'), isFalse);
        expect(imgDowngraded.headers.containsKey('Cookie'), isFalse);

        // Port change in updateSource strips old creds independently.
        await notifier.updateSource(
          onPort8443.copyWith(baseUrl: 'https://host-a.example.test:9443/opds'),
        );
        final afterPort = (await store.loadBookSources()).firstWhere((s) => s.id == 'src_a');
        expect(afterPort.authUsername, isEmpty);
        expect(afterPort.authPassword, isEmpty);
        expect(afterPort.cookieHeader, isEmpty);

        // Unrelated account C source & 3rd local book are 100% untouched!
        final carolReloaded = (await store.loadBookSources()).firstWhere((s) => s.id == 'src_other');
        expect(carolReloaded.authUsername, 'carol');
        expect(carolReloaded.authPassword, 'carol_pw');
        expect(carolReloaded.cookieHeader, 'sid=carol_cookie');
        final booksAfter = await store.loadBooks();
        expect(booksAfter.single.id, localBook.id);
      },
    );

    test(
      'late-arriving HTTP Set-Cookie and suspended offline download are rejected after A->B switch while Account C is unaffected',
      () async {
        final cookieStore = SourceCookieStore();
        final gateOpds = Completer<void>();
        delayedResponses['/opds'] = gateOpds;
        setCookieByPath['/opds'] = 'runtime_sid=ALICE_LATE_COOKIE; Path=/';

        final srcA = makeSource(id: 'src_a', type: BookSourceType.opds, url: '$baseUrl/opds');
        final svc = BookSourceService(client: http.Client(), cookieStore: cookieStore);

        // Start in-flight HTTP request for A; while suspended, clearSession (account switch).
        final inFlightFetch = svc.searchOrBrowse(srcA);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        cookieStore.clearSession('src_a');
        gateOpds.complete();
        await inFlightFetch;

        // Late Set-Cookie from A MUST NOT pollute B's session!
        expect(cookieStore.hasRuntimeSession('src_a'), isFalse);

        // Suspended offline download for A + parallel healthy download for C.
        var activeSourceA = makeSource(id: 'src_a');
        final sourceC = makeSource(
          id: 'src_c',
          user: 'carol',
          pass: 'carol_pw',
          cookie: 'sid=carol',
        );
        final downloadGateA = Completer<List<MangaImage>>();
        final mgr = OfflineDownloadManager(
          store: store,
          httpClient: http.Client(),
          sourceLookup: (sid) => sid == 'src_a' ? activeSourceA : sourceC,
          pageListResolver: (task, token) {
            if (task.sourceId == 'src_a') return downloadGateA.future;
            return Future.value([
              for (var i = 0; i < 4; i++) MangaImage(url: '$baseUrl/ch2/p$i.png'),
            ]);
          },
        );
        final taskA = await mgr.enqueueChapter(
          bookId: 'bkA',
          bookTitle: 'Book A',
          sourceId: 'src_a',
          chapterId: 'ch1',
          chapterTitle: 'C01',
          chapterUrl: '$baseUrl/ch1',
        );
        final taskC = await mgr.enqueueChapter(
          bookId: 'bkC',
          bookTitle: 'Book C',
          sourceId: 'src_c',
          chapterId: 'ch1',
          chapterTitle: 'C01',
          chapterUrl: '$baseUrl/ch2',
        );

        final runningA = mgr.runTask(taskA.taskKey);
        final runningC = mgr.runTask(taskC.taskKey);
        await Future<void>.delayed(const Duration(milliseconds: 30));

        // Switch Account A -> B and freeze src_a while A's pageListResolver is suspended!
        activeSourceA = activeSourceA.copyWith(
          authUsername: 'bob',
          authPassword: 'bob_new_pw',
          cookieHeader: 'sid=bob',
        );
        await mgr.freezeTasksForSource('src_a', reason: '账号已切换');

        // Late response arrives for A anyway!
        downloadGateA.complete([
          for (var i = 0; i < 4; i++) MangaImage(url: '$baseUrl/ch1/p$i.png'),
        ]);
        final resA = await runningA;
        final resC = await runningC;

        // A's late response MUST be rejected (no manifest published, task stays frozen waitingAuth).
        expect(resA.status, OfflineTaskStatus.waitingAuth);
        expect(resA.authFrozen, isTrue);
        final mSnap = await mgr.manifestStore.load();
        expect(mSnap.findAll('bkA', 'ch1'), isEmpty);
        // Unrelated Account C completed cleanly!
        expect(resC.status, OfflineTaskStatus.completed);
        expect(mSnap.findAll('bkC', 'ch1'), hasLength(1));
      },
    );

    testWidgets(
      '41-item and 51-item bulk imports via UI freeze offline tasks & invalidate Dart/native sessions; late reader fetch rejected',
      (tester) async {
        final engine = _ControllableMangaEngine();
        final srcA = makeSource(id: 'src_a', name: 'Origin Target');
        await tester.runAsync(() => store.saveBookSources([srcA]));

        final pageGate = Completer<MangaPageBundle>();
        final readerEngine = _ControllableMangaEngine(
          onPages: (s, url, tok) => pageGate.future,
        );

        late WidgetRef capturedRef;
        late BuildContext capturedCtx;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              libraryStoreProvider.overrideWithValue(store),
              mangaSourceEngineProvider.overrideWithValue(engine),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: Consumer(
                  builder: (ctx, ref, _) {
                    capturedRef = ref;
                    capturedCtx = ctx;
                    return const Text('Host');
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.runAsync(() async {
          await capturedRef.read(bookSourcesProvider.notifier).ready;
          await capturedRef.read(offlineDownloadProvider.notifier).ready;
        });
        await tester.pump();

        // Seed a queued offline task on src_a to confirm large-pack callback freezes it!
        final mgr = capturedRef.read(offlineDownloadManagerProvider);
        final queuedTask = (await tester.runAsync(
          () => mgr.enqueueChapter(
            bookId: 'bkA',
            bookTitle: 'Book A',
            sourceId: 'src_a',
            chapterId: 'ch1',
            chapterTitle: 'C01',
            chapterUrl: '$baseUrl/ch1',
          ),
        ))!;
        await tester.pump();
        expect(queuedTask.status, OfflineTaskStatus.queued);

        // Test 41-item bulk import updating src_a to account B (same origin, changed user, stale pw).
        List<BookSource> buildPack(int total, String newUser, String newCookie) => [
          srcA.copyWith(authUsername: newUser, cookieHeader: newCookie),
          for (var i = 1; i < total; i++)
            makeSource(
              id: 'extra_${total}_$i',
              name: 'Extra $total-$i',
              url: 'https://extra-$total-$i.example.test',
              user: '',
              pass: '',
              cookie: '',
            ),
        ];

        Future<T> pumpUntil<T>(Future<T> future, String label) async {
          var done = false;
          Object? err;
          future.then((_) => done = true, onError: (Object e) {
            err = e;
            done = true;
          });
          final deadline = DateTime.now().add(const Duration(seconds: 10));
          while (!done) {
            if (DateTime.now().isAfter(deadline)) {
              fail('pumpUntil($label) did not complete within 10s (err=$err)');
            }
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 1)),
            );
            await tester.pump(const Duration(milliseconds: 10));
          }
          if (err != null) throw err!;
          final value = await future;
          await tester.pump();
          return value;
        }

        final pack41 = buildPack(41, 'bob41', 'sid=bob41');
        final fut41 = runBulkSourceImportWithProgress(
          ref: capturedRef,
          context: capturedCtx,
          incomingSources: pack41,
          selectedIndices: List<int>.generate(41, (i) => i),
          decisionOverrides: const {0: SourceImportAction.updateExisting},
        );
        final report41 = await pumpUntil(fut41, 'fut41');
        expect(report41?.importedCount, 41);

        final savedAfter41 = (await tester.runAsync(
          () => LibraryStore(directory: tempVault).loadBookSources(),
        ))!.firstWhere((s) => s.id == 'src_a');
        expect(savedAfter41.authUsername, 'bob41');
        expect(savedAfter41.authPassword, isEmpty, reason: '41-item bulk update must clear old password');
        expect(engine.clearedSessions, contains('src_a'));
        expect(engine.cancelledGroups, contains('source_src_a'));
        final frozen41 = (await tester.runAsync(
          () => OfflineQueueStore(LibraryStore(directory: tempVault)).load(),
        ))!.tasks[queuedTask.taskKey]!;
        expect(frozen41.status, OfflineTaskStatus.waitingAuth);
        expect(frozen41.authFrozen, isTrue);

        // Now give bob41 a password, then test 51-item bulk import (2 batches: 50 + 1)
        // switching bob41 -> dave51 while incoming still carries bob41's old password!
        final bobWithPw = savedAfter41.copyWith(authPassword: 'bob41_old_pw');
        await pumpUntil(
          capturedRef.read(bookSourcesProvider.notifier).updateSource(bobWithPw),
          'setBob41Pw',
        );
        final pack51 = [
          bobWithPw.copyWith(authUsername: 'dave51', cookieHeader: 'sid=dave51'),
          for (var i = 1; i < 51; i++)
            makeSource(
              id: 'extra_51_$i',
              name: 'Extra 51-$i',
              url: 'https://extra-51-$i.example.test',
              user: '',
              pass: '',
              cookie: '',
            ),
        ];
        final fut51 = runBulkSourceImportWithProgress(
          ref: capturedRef,
          context: capturedCtx,
          incomingSources: pack51,
          selectedIndices: List<int>.generate(51, (i) => i),
          decisionOverrides: const {0: SourceImportAction.updateExisting},
        );
        final report51 = await pumpUntil(fut51, 'fut51');
        expect(report51?.importedCount, 51);
        final savedAfter51 = (await tester.runAsync(
          () => LibraryStore(directory: tempVault).loadBookSources(),
        ))!.firstWhere((s) => s.id == 'src_a');
        expect(savedAfter51.authUsername, 'dave51');
        expect(savedAfter51.authPassword, isEmpty, reason: '51-item bulk update must clear bob41 old password');

        // Test suspended OnlineMangaReaderScreen page fetch rejected when source changes mid-flight!
        final book = makeOnlineBook(id: 'bk_reader_late', sourceId: 'src_a');
        final freshReaderStore = LibraryStore(directory: tempVault);
        late ProviderContainer readerContainer;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              libraryStoreProvider.overrideWithValue(freshReaderStore),
              mangaSourceEngineProvider.overrideWithValue(readerEngine),
            ],
            child: MaterialApp(
              home: Consumer(
                builder: (ctx, ref, _) {
                  readerContainer = ProviderScope.containerOf(ctx);
                  return OnlineMangaReaderScreen(book: book);
                },
              ),
            ),
          ),
        );
        final readerDeadline = DateTime.now().add(const Duration(seconds: 10));
        while (readerEngine.pageCalls == 0 &&
            DateTime.now().isBefore(readerDeadline)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)),
          );
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(readerEngine.pageCalls, 1);

        // Change source credentials mid-flight while reader is awaiting pages!
        final updateFut = readerContainer
            .read(bookSourcesProvider.notifier)
            .updateSource(savedAfter51.copyWith(authUsername: 'eve', cookieHeader: 'sid=eve'));
        await pumpUntil(updateFut, 'updateSource');
        // Now resolve the stale late response from dave51!
        pageGate.complete(
          MangaPageBundle(
            chapterTitle: 'C01',
            images: [MangaImage(url: '$baseUrl/ch1/p0.png')],
          ),
        );
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
        });
        await tester.pump();

        // Stale image MUST NOT have been rendered or fetched!
        expect(getCounts['/ch1/p0.png'] ?? 0, 0);
      },
    );
  });

  group('H06: Legacy manifest pending confirmation, cross-account repair block & pre-commit recheck', () {
    test(
      'legacy v1.7.0 manifest without accessPolicy enters pending-confirmation & preserves files; confirmed public remains readable; A->B repair blocked with 0 requests; pre-commit switch/logout aborts cleanly; A recovery repairs only missing page',
      () async {
        var activeSource = makeSource(id: 'src_vip');
        final pubSource = makeSource(
          id: 'src_pub',
          user: '',
          pass: '',
          cookie: '',
        );
        var parserCalls = 0;
        final mgr = OfflineDownloadManager(
          store: store,
          httpClient: http.Client(),
          sourceLookup: (sid) => sid == 'src_pub' ? pubSource : activeSource,
          pageListResolver: (task, token) async {
            parserCalls++;
            return [
              for (var i = 0; i < 12; i++)
                MangaImage(
                  url: task.sourceId == 'src_pub'
                      ? '$baseUrl/ch2/p$i.png'
                      : '$baseUrl/ch1/p$i.png',
                ),
            ];
          },
        );

        // 1. Confirmed public chapter remains readable even after source deletion.
        final pubTask = await mgr.enqueueChapter(
          bookId: 'bk_pub',
          bookTitle: 'Public Comic',
          sourceId: 'src_pub',
          chapterId: 'ch_pub',
          chapterTitle: 'C01',
          chapterUrl: '$baseUrl/ch2',
        );
        await mgr.runTask(pubTask.taskKey);
        final pubMan = (await mgr.manifestStore.load()).find('bk_pub', 'ch_pub')!;
        expect(pubMan.accessPolicy, OfflineAccessPolicy.publicContent);
        expect(
          OfflineAuthScope.evaluateOfflineReadAccess(
            manifest: pubMan,
            source: null,
          ).isAllowed,
          isTrue,
        );

        // 2. Account A downloads VIP chapter (12 pages).
        final vipTask = await mgr.enqueueChapter(
          bookId: 'bk_vip',
          bookTitle: 'VIP Comic',
          sourceId: 'src_vip',
          chapterId: 'ch_vip',
          chapterTitle: 'C01',
          chapterUrl: '$baseUrl/ch1',
        );
        final vipDone = await mgr.runTask(vipTask.taskKey);
        expect(vipDone.status, OfflineTaskStatus.completed);
        final vipManA = (await mgr.manifestStore.load()).find('bk_vip', 'ch_vip')!;
        final scopeA = vipManA.authScopeKey;
        expect(vipManA.accessPolicy, OfflineAccessPolicy.accountScoped);
        expect(scopeA, isNotEmpty);

        // 3. Real v1.7.0 format manifest (no accessPolicy / authScopeKey) -> unknown/pending!
        final legacyJson = Map<String, dynamic>.from(vipManA.toJson())
          ..remove('accessPolicy')
          ..remove('authScopeKey');
        final legacyManifest = OfflineChapterManifest.fromJson(legacyJson);
        expect(legacyManifest.accessPolicy, OfflineAccessPolicy.unknown);
        expect(
          OfflineAuthScope.evaluateOfflineReadAccess(
            manifest: legacyManifest,
            source: null,
          ).status,
          OfflineAuthDecisionStatus.deniedPolicyUnknown,
        );
        expect(
          OfflineAuthScope.evaluateOfflineReadAccess(
            manifest: legacyManifest,
            source: activeSource.copyWith(authUsername: 'bob', authPassword: 'bpw'),
          ).status,
          OfflineAuthDecisionStatus.deniedPolicyUnknown,
        );
        // Original files on disk remain completely intact!
        final vault = await store.vaultDirectory();
        for (final pg in vipManA.pages) {
          expect(await File('${vault.path}/${pg.relativePath}').exists(), isTrue);
        }

        // 4. Switch to Account B, corrupt page 0 of A's chapter, recoverOnStartup().
        final originalPage1Digest = vipManA.pages[1].sha256Hex;
        final page0File = File('${vault.path}/${vipManA.pages[0].relativePath}');
        await page0File.delete();
        await mgr.recoverOnStartup();

        activeSource = activeSource.copyWith(
          authUsername: 'bob',
          authPassword: 'bob_pw',
          cookieHeader: 'sid=bob',
        );
        final parserBeforeB = parserCalls;
        getCounts.clear();

        // B trying to repair A's manifest MUST fail with 0 parser calls & 0 GETs!
        await expectLater(
          () => mgr.repairChapter(bookId: 'bk_vip', chapterId: 'ch_vip'),
          throwsA(isA<OfflineAuthDeniedException>()),
        );
        expect(parserCalls, parserBeforeB, reason: '0 parser calls when B repair denied');
        expect(getCounts.values.fold<int>(0, (a, b) => a + b), 0, reason: '0 GETs when B repair denied');
        final afterDeniedMan = (await mgr.manifestStore.load()).find(
          'bk_vip',
          'ch_vip',
          authScopeKey: scopeA,
        )!;
        expect(afterDeniedMan.authScopeKey, scopeA);
        expect(afterDeniedMan.completed, isFalse);
        expect(afterDeniedMan.pages[1].sha256Hex, originalPage1Digest);
        expect(await page0File.exists(), isFalse);

        // 5. Account B downloading its OWN copy uses isolated directory & manifest key, never overwriting A!
        final bTask = await mgr.enqueueChapter(
          bookId: 'bk_vip',
          bookTitle: 'VIP Comic',
          sourceId: 'src_vip',
          chapterId: 'ch_vip',
          chapterTitle: 'C01',
          chapterUrl: '$baseUrl/ch1',
        );
        final bDone = await mgr.runTask(bTask.taskKey);
        expect(bDone.status, OfflineTaskStatus.completed);
        final allManifests = (await mgr.manifestStore.load()).findAll('bk_vip', 'ch_vip');
        expect(allManifests, hasLength(2), reason: 'A and B manifests must be scope-isolated');
        final manAStill = (await mgr.manifestStore.load()).find(
          'bk_vip',
          'ch_vip',
          authScopeKey: scopeA,
        )!;
        final manB = allManifests.firstWhere((m) => m.authScopeKey != scopeA);
        expect(manAStill.completed, isFalse, reason: 'B download must NOT overwrite A manifest');
        expect(manB.pages.first.relativePath, isNot(equals(manAStill.pages.first.relativePath)));

        // 6. Restore Account A, start repair, then switch to B / logout right BEFORE commit!
        activeSource = makeSource(id: 'src_vip');
        await expectLater(
          () => mgr.repairChapter(
            bookId: 'bk_vip',
            chapterId: 'ch_vip',
            authScopeKey: scopeA,
            beforeCommitHook: () async {
              // Simulate logout right before commit!
              activeSource = activeSource.copyWith(
                authUsername: '',
                authPassword: '',
                cookieHeader: '',
              );
            },
          ),
          throwsA(isA<OfflineAuthDeniedException>()),
        );
        // Page 0 must NOT have been promoted into finalDir and A's manifest stays un-committed!
        expect(await page0File.exists(), isFalse);
        expect(
          (await mgr.manifestStore.load())
              .find('bk_vip', 'ch_vip', authScopeKey: scopeA)!
              .completed,
          isFalse,
        );

        // 7. Restore Account A's valid authorization -> repair fetches ONLY missing page 0!
        activeSource = makeSource(id: 'src_vip');
        getCounts.clear();
        final okReport = await mgr.repairChapter(
          bookId: 'bk_vip',
          chapterId: 'ch_vip',
          authScopeKey: scopeA,
        );
        expect(okReport.repairedPages, [0]);
        expect(okReport.failedPages, isEmpty);
        expect(getCounts['/ch1/p0.png'], 1);
        for (var i = 1; i < 12; i++) {
          expect(getCounts['/ch1/p$i.png'] ?? 0, 0, reason: 'Healthy page $i must not re-download');
        }
        final repairedA = (await mgr.manifestStore.load()).find(
          'bk_vip',
          'ch_vip',
          authScopeKey: scopeA,
        )!;
        expect(repairedA.completed, isTrue);
        expect(repairedA.authScopeKey, scopeA);
      },
    );

    testWidgets(
      'OfflineDownloadsSheet and OnlineMangaReaderScreen block cross-account repair under B with 0 requests',
      (tester) async {
        final srcA = makeSource(id: 'src_vip_ui');
        final book = makeOnlineBook(id: 'bk_vip_ui', sourceId: 'src_vip_ui');
        final engine = _ControllableMangaEngine(
          onPages: (s, u, t) async => MangaPageBundle(
            chapterTitle: 'C01',
            images: [
              for (var i = 0; i < 4; i++) MangaImage(url: '$baseUrl/ch1/p$i.png'),
            ],
          ),
        );

        await tester.runAsync(() async {
          await store.saveBookSources([srcA]);
          await store.saveBooks([book]);

          final cSeed = ProviderContainer(
            overrides: [
              libraryStoreProvider.overrideWithValue(store),
              mangaSourceEngineProvider.overrideWithValue(engine),
            ],
          );
          await cSeed.read(bookSourcesProvider.notifier).ready;
          await cSeed.read(offlineDownloadProvider.notifier).ready;
          await cSeed.read(offlineDownloadProvider.notifier).downloadChapter(
            book: book,
            chapter: MangaChapter(id: 'ch1', title: 'C01', url: '$baseUrl/ch1'),
            orderIndex: 0,
          );
          final vault = await store.vaultDirectory();
          final manA = (await OfflineManifestStore(store).load()).find('bk_vip_ui', 'ch1')!;
          await File('${vault.path}/${manA.pages.first.relativePath}').delete();
          cSeed.dispose();

          // Switch source to Account B on disk!
          await store.saveBookSources([
            srcA.copyWith(authUsername: 'bob', authPassword: 'bob_pw', cookieHeader: 'sid=bob'),
          ]);
        });
        final parserBefore = engine.pageCalls;
        getCounts.clear();

        // Mount OfflineDownloadsSheet under Account B and tap Repair icon!
        late ProviderContainer uiContainerB;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              libraryStoreProvider.overrideWithValue(store),
              mangaSourceEngineProvider.overrideWithValue(engine),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: Consumer(
                  builder: (ctx, ref, _) {
                    uiContainerB = ProviderScope.containerOf(ctx);
                    return const OfflineDownloadsSheet();
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final deadlineB = DateTime.now().add(const Duration(seconds: 10));
        while ((!uiContainerB.read(offlineDownloadProvider).hydrated ||
                uiContainerB.read(bookSourcesProvider).isEmpty) &&
            DateTime.now().isBefore(deadlineB)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)),
          );
          await tester.pump(const Duration(milliseconds: 10));
        }
        await tester.pump();

        final stB = uiContainerB.read(offlineDownloadProvider);
        final repairBtn = find.byTooltip('修复损坏页');
        expect(
          repairBtn,
          findsOneWidget,
          reason:
              'hydrated=${stB.hydrated} pref=${stB.offlineModePrefStatus} offline=${stB.offlineModeOnly} tasks=${stB.tasks.length} manifests=${stB.manifests.values.map((m) => '${m.chapterId}:comp=${m.completed}:int=${m.integrityState}').toList()}',
        );
        await tester.tap(repairBtn);
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }

        // 0 parser calls, 0 HTTP GETs, SnackBar explains denial!
        expect(engine.pageCalls, parserBefore);
        expect(getCounts.values.fold<int>(0, (a, b) => a + b), 0);
        expect(find.textContaining('不一致'), findsWidgets);

        // Open OnlineMangaReaderScreen directly under Account B (in offline mode so it checks local manifest):
        await tester.runAsync(() => store.saveOfflineModeOnly(true));
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              libraryStoreProvider.overrideWithValue(
                LibraryStore(directory: tempVault),
              ),
              mangaSourceEngineProvider.overrideWithValue(engine),
            ],
            child: MaterialApp(home: OnlineMangaReaderScreen(book: book)),
          ),
        );
        for (var i = 0; i < 40 && find.textContaining('拒绝跨账号读取').evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(find.textContaining('拒绝跨账号读取'), findsOneWidget);
        expect(engine.pageCalls, parserBefore);
        expect(getCounts.values.fold<int>(0, (a, b) => a + b), 0);
      },
    );
  });

  group('H09: Independent offline preference, fail-closed corruption/timeout/error & 0-network cold UI', () {
    test(
      'offlineModeOnly=true survives corrupted queue main+bak AND corrupted manifest main+bak; timeout/error fail closed with 0 requests',
      () async {
        await store.saveOfflineModeOnly(true);
        final v = await store.vaultDirectory();

        // Case 1: Queue main + bak corrupted -> offlineModeOnly stays TRUE!
        for (final name in ['offline_queue.json', 'offline_queue.json.bak']) {
          await File('${v.path}/$name').writeAsString('{broken_queue');
        }
        final c1 = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        addTearDown(c1.dispose);
        await c1.read(offlineDownloadProvider.notifier).ready;
        expect(c1.read(offlineDownloadProvider).offlineModeOnly, isTrue);
        expect(c1.read(offlineDownloadProvider).blocksNetwork, isTrue);

        // Case 2: Manifest main + bak corrupted -> offlineModeOnly stays TRUE!
        for (final name in ['offline_queue.json', 'offline_queue.json.bak']) {
          await File('${v.path}/$name').delete();
        }
        for (final name in ['offline_manifests.json', 'offline_manifests.json.bak']) {
          await File('${v.path}/$name').writeAsString('{broken_manifests');
        }
        final c2 = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        addTearDown(c2.dispose);
        await c2.read(offlineDownloadProvider.notifier).ready;
        expect(c2.read(offlineDownloadProvider).offlineModeOnly, isTrue);
        expect(c2.read(offlineDownloadProvider).blocksNetwork, isTrue);

        // Case 3: Preference read TIMEOUT -> fail-closed (blocksNetwork == true, 0 network)!
        final neverCompletes = Completer<bool>();
        final timeoutStore = _FaultingOfflinePrefStore(
          directory: tempVault,
          offlineModeLoader: ({bool throwOnError = false}) => neverCompletes.future,
        );
        final cTimeout = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(timeoutStore),
            offlinePrefReadTimeoutProvider.overrideWithValue(
              const Duration(milliseconds: 40),
            ),
          ],
        );
        addTearDown(cTimeout.dispose);
        // Immediately on cold start (while pending): blocksNetwork MUST already be true!
        expect(cTimeout.read(offlineDownloadProvider).blocksNetwork, isTrue);
        expect(
          cTimeout.read(offlineDownloadProvider).offlineModePrefStatus,
          OfflineModePrefStatus.loading,
        );
        await cTimeout.read(offlineDownloadProvider.notifier).prefReady;
        expect(
          cTimeout.read(offlineDownloadProvider).offlineModePrefStatus,
          OfflineModePrefStatus.failed,
        );
        expect(cTimeout.read(offlineDownloadProvider).blocksNetwork, isTrue);
        expect(
          await cTimeout.read(offlineDownloadProvider.notifier).ensureNetworkAllowed(),
          isFalse,
        );
        // BookSourceService and MangaSourceEngine both reject before any socket/native IPC!
        final srcOpds = makeSource(id: 'src_t', type: BookSourceType.opds, url: '$baseUrl/opds');
        await expectLater(
          () => cTimeout.read(bookSourceServiceProvider).searchOrBrowse(srcOpds),
          throwsA(isA<OfflineModeBlockedException>()),
        );
        await expectLater(
          () => cTimeout.read(mangaSourceEngineProvider).chapters(
            srcOpds,
            '$baseUrl/bk',
            book: const {},
          ),
          throwsA(isA<OfflineModeBlockedException>()),
        );
        expect(getCounts['/opds'] ?? 0, 0);

        // Case 4: Preference read EXCEPTION -> fail-closed!
        final errStore = _FaultingOfflinePrefStore(
          directory: tempVault,
          offlineModeLoader: ({bool throwOnError = false}) async {
            throw StateError('Simulated SharedPreferences read error');
          },
        );
        final cErr = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(errStore)],
        );
        addTearDown(cErr.dispose);
        await cErr.read(offlineDownloadProvider.notifier).prefReady;
        expect(cErr.read(offlineDownloadProvider).blocksNetwork, isTrue);
        expect(
          cErr.read(offlineDownloadProvider).offlineModePrefStatus,
          OfflineModePrefStatus.failed,
        );

        // Case 5: User explicitly exits offline mode -> networking succeeds!
        await cErr.read(offlineDownloadProvider.notifier).setOfflineModeOnly(false);
        expect(cErr.read(offlineDownloadProvider).blocksNetwork, isFalse);
        await cErr.read(bookSourceServiceProvider).searchOrBrowse(srcOpds);
        expect(getCounts['/opds'], 1);
      },
    );

    testWidgets(
      'cold start WITHOUT pre-awaiting providers: cover, bookshelf/bookmark/downloads reader entry, resume, retry, repair & multi-download emit 0 outbound requests',
      (tester) async {
        final pubSource = makeSource(id: 'src_pub_h09', user: '', pass: '', cookie: '');
        final book = makeOnlineBook(
          id: 'bk_h09',
          sourceId: 'src_pub_h09',
          coverUrl: '$baseUrl/cover.png',
        );

        await tester.runAsync(() async {
          await store.saveBookSources([pubSource]);
          await store.saveBooks([book]);

          // Seed 1 completed chapter + 1 failed task + 1 paused task while online.
          final seedEngine = _ControllableMangaEngine(
            onPages: (s, u, t) async => MangaPageBundle(
              chapterTitle: 'C01',
              images: [
                for (var i = 0; i < 4; i++) MangaImage(url: '$baseUrl/ch1/p$i.png'),
              ],
            ),
          );
          final cSeed = ProviderContainer(
            overrides: [
              libraryStoreProvider.overrideWithValue(store),
              mangaSourceEngineProvider.overrideWithValue(seedEngine),
            ],
          );
          await cSeed.read(bookSourcesProvider.notifier).ready;
          await cSeed.read(offlineDownloadProvider.notifier).ready;
          await cSeed.read(offlineDownloadProvider.notifier).downloadChapter(
            book: book,
            chapter: MangaChapter(id: 'c1', title: 'C01', url: '$baseUrl/ch1'),
            orderIndex: 0,
          );
          final mgrSeed = cSeed.read(offlineDownloadManagerProvider);
          final failedT = OfflineDownloadTask(
            taskKey: 'tk_failed_h09',
            bookId: book.id,
            bookTitle: book.title,
            sourceId: pubSource.id,
            chapterId: 'c2',
            chapterTitle: 'C02',
            chapterUrl: '$baseUrl/ch2',
            chapterKey: ReaderSession.key('$baseUrl/ch2'),
            status: OfflineTaskStatus.failed,
            lastError: '网络错误',
            updatedAt: DateTime(2026, 12, 2),
          );
          final pausedT = OfflineDownloadTask(
            taskKey: 'tk_paused_h09',
            bookId: book.id,
            bookTitle: book.title,
            sourceId: pubSource.id,
            chapterId: 'c3',
            chapterTitle: 'C03',
            chapterUrl: '$baseUrl/ch3',
            chapterKey: ReaderSession.key('$baseUrl/ch3'),
            status: OfflineTaskStatus.pausedByUser,
            updatedAt: DateTime(2026, 12, 3),
          );
          final qNow = await mgrSeed.queueStore.load();
          await mgrSeed.queueStore.save(
            OfflineQueueSnapshot(
              tasks: {
                ...qNow.tasks,
                failedT.taskKey: failedT,
                pausedT.taskKey: pausedT,
              },
            ),
          );
          await store.saveOfflineModeOnly(true);
          cSeed.dispose();
        });

        // Reset counters before cold start!
        getCounts.clear();
        final coldEngine = _ControllableMangaEngine();

        // Cold start UI WITHOUT awaiting any provider!
        late WidgetRef uiRef;
        late ProviderContainer coldContainer;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              libraryStoreProvider.overrideWithValue(
                LibraryStore(directory: tempVault),
              ),
              mangaSourceEngineProvider.overrideWithValue(coldEngine),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: Consumer(
                  builder: (ctx, ref, _) {
                    uiRef = ref;
                    coldContainer = ProviderScope.containerOf(ctx);
                    return Column(
                      children: [
                        SizedBox(
                          width: 100,
                          height: 140,
                          child: BookCoverArt(book: book),
                        ),
                        const Expanded(child: OfflineDownloadsSheet()),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        );
        // Pump without pre-awaiting provider! Immediately 0 requests while loading.
        await tester.pump();
        expect(getCounts.values.fold<int>(0, (a, b) => a + b), 0);
        final deadlineCold = DateTime.now().add(const Duration(seconds: 10));
        while (!coldContainer.read(offlineDownloadProvider).hydrated &&
            DateTime.now().isBefore(deadlineCold)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)),
          );
          await tester.pump(const Duration(milliseconds: 10));
        }
        await tester.pump();

        final stCold = coldContainer.read(offlineDownloadProvider);
        // Tap Retry and Continue buttons inside OfflineDownloadsSheet!
        expect(
          find.byTooltip('重试失败项'),
          findsOneWidget,
          reason:
              'hydrated=${stCold.hydrated} pref=${stCold.offlineModePrefStatus} offline=${stCold.offlineModeOnly} tasks=${stCold.tasks.values.map((t) => '${t.taskKey}:${t.status}').toList()} manifests=${stCold.manifests.length}',
        );
        await tester.tap(find.byTooltip('重试失败项'));
        await tester.pump(const Duration(milliseconds: 40));
        expect(find.byTooltip('继续'), findsOneWidget);
        await tester.tap(find.byTooltip('继续'));
        await tester.pump(const Duration(milliseconds: 40));

        // Trigger repairChapter, downloadChapters (multi-select), resumePendingQueue, follow refresh!
        await expectLater(
          () => uiRef
              .read(offlineDownloadProvider.notifier)
              .repairChapter(bookId: book.id, chapterId: 'c1'),
          throwsA(isA<OfflineModeBlockedException>()),
        );
        final multiRes = await uiRef
            .read(offlineDownloadProvider.notifier)
            .downloadChapters(
              book: book,
              chapters: [
                (
                  chapter: MangaChapter(id: 'c4', title: 'C04', url: '$baseUrl/ch4'),
                  orderIndex: 3,
                ),
              ],
            );
        expect(multiRes, isEmpty);
        final pendingRes = await uiRef
            .read(offlineDownloadProvider.notifier)
            .resumePendingQueue();
        expect(pendingRes, isEmpty);
        final followRes = await uiRef
            .read(mangaFollowProvider.notifier)
            .refreshAll();
        expect(followRes.totalChecked, 0);

        // Open OnlineMangaReaderScreen cold from bookmark target on C01!
        final bookWithLoc = book.copyWith(
          currentChapterIndex: 0,
          currentPage: 2,
          location: ReadingLocation(
            kind: LocationKind.comic,
            revision: book.fileHash,
            page: 1,
            fraction: 0.25,
            chapterKey: ReaderSession.key('$baseUrl/ch1'),
          ),
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              libraryStoreProvider.overrideWithValue(
                LibraryStore(directory: tempVault),
              ),
              mangaSourceEngineProvider.overrideWithValue(coldEngine),
            ],
            child: MaterialApp(
              home: OnlineMangaReaderScreen(
                book: bookWithLoc,
                initialChapterId: 'c1',
              ),
            ),
          ),
        );
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }

        // Verify ZERO outbound HTTP requests (including cover!) & ZERO engine calls!
        expect(getCounts.values.fold<int>(0, (a, b) => a + b), 0);
        expect(coldEngine.bookInfoCalls, 0);
        expect(coldEngine.chapterCalls, 0);
        expect(coldEngine.pageCalls, 0);
      },
    );

    test(
      'normal first use (offlineModeOnly unset -> false) permits normal online requests',
      () async {
        final srcOpds = makeSource(id: 'src_first', type: BookSourceType.opds, url: '$baseUrl/opds');
        final c = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        addTearDown(c.dispose);
        // Do NOT pre-await provider; ensureNetworkAllowed awaits prefReady cleanly -> false -> allowed!
        await c.read(bookSourceServiceProvider).searchOrBrowse(srcOpds);
        expect(getCounts['/opds'], 1);
      },
    );
  });
}
