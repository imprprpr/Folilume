import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/bulk_source_import.dart';
import 'package:lumina_read/core/sources/source_diagnostics.dart';
import 'package:lumina_read/core/sources/source_import_export.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';

class _DirectHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late String baseUrl;
  var requestCounter = 0;

  setUpAll(() async {
    HttpOverrides.global = _DirectHttpOverrides();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((HttpRequest req) async {
      requestCounter++;
      if (req.uri.path == '/opds') {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.set('content-type', 'application/atom+xml; charset=utf-8')
          ..write('''<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>M4 OPDS</title>
  <entry>
    <id>urn:m4:1</id>
    <title>Health Book</title>
    <author><name>Tester</name></author>
    <link rel="http://opds-spec.org/acquisition" href="/dl/book.epub" type="application/epub+zip"/>
    <link rel="http://opds-spec.org/image/thumbnail" href="/img/ok.png" type="image/png"/>
  </entry>
</feed>''');
      } else if (req.uri.path == '/img/ok.png') {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.set('content-type', 'image/png')
          ..add(
            base64Decode(
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=',
            ),
          );
      } else if (req.uri.path == '/secret-fail') {
        req.response
          ..statusCode = HttpStatus.unauthorized
          ..headers.contentType = ContentType.text
          ..write(
            'Auth failed for user=alice_secret_99 token=TOK_99887766 cookie=SESS_AAA111 '
            'url=$baseUrl/api/path_secret_XYZ/check?sig=SIG_554433&q=MY_PRIVATE_QUERY '
            'body_secret=LEAKED_BODY_TOKEN',
          );
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
    HttpOverrides.global = null;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    requestCounter = 0;
  });

  group('M4-A & M4-B: staged health pipeline and unified redaction', () {
    test('OPDS source marks detail/toc/pages notApplicable while executing search and image stages without mutating source', () async {
      final src = BookSource(
        id: 'src_opds_m4',
        name: 'OPDS 健康测试源',
        description: '',
        type: BookSourceType.opds,
        baseUrl: '$baseUrl/opds',
        searchUrlTemplate: '$baseUrl/opds?q={query}',
        enabled: true,
      );
      final svc = SourceDiagnosticsService(
        bookSourceService: BookSourceService(client: http.Client()),
      );
      final report = await svc.diagnosePipeline(src, probeQuery: 'health');
      expect(report.overallHealthy, isTrue);
      expect(
        report.stageOf(PipelineStage.search).status,
        PipelineStageStatus.passed,
      );
      expect(report.stageOf(PipelineStage.search).resultCount, 1);
      expect(
        report.stageOf(PipelineStage.detail).status,
        PipelineStageStatus.notApplicable,
      );
      expect(
        report.stageOf(PipelineStage.toc).status,
        PipelineStageStatus.notApplicable,
      );
      expect(
        report.stageOf(PipelineStage.pages).status,
        PipelineStageStatus.notApplicable,
      );
      expect(
        report.stageOf(PipelineStage.image).status,
        PipelineStageStatus.passed,
      );
      expect(src.enabled, isTrue);
    });

    test('failed search marks downstream stages notExecuted and redacts credentials, query, path params, signed URLs, cookies, auth headers & response body', () async {
      final src = BookSource(
        id: 'src_secret_m4',
        name: '脱敏测试源',
        description: '',
        type: BookSourceType.opds,
        baseUrl: '$baseUrl/api/path_secret_XYZ/root',
        searchUrlTemplate: '$baseUrl/secret-fail?sig=SIG_554433&q={query}',
        cookieHeader: 'session=SESS_AAA111; sid=COOKIE_VAL_777',
        authUsername: 'alice_secret_99',
        authPassword: 'PW_SUPER_SECRET_42',
        enabled: true,
      );
      final svc = SourceDiagnosticsService(
        bookSourceService: BookSourceService(client: http.Client()),
      );
      final report = await svc.diagnosePipeline(
        src,
        probeQuery: 'MY_PRIVATE_QUERY',
      );
      expect(report.overallHealthy, isFalse);
      expect(
        report.stageOf(PipelineStage.search).status,
        PipelineStageStatus.failed,
      );
      expect(
        report.stageOf(PipelineStage.image).status,
        PipelineStageStatus.notExecuted,
      );

      final exported = report.toSanitizedLog();
      final allOutputs = [
        exported,
        report.summary,
        for (final st in report.stages) st.summary,
        for (final st in report.stages) st.nextAction,
      ].join('\n');

      for (final forbidden in const [
        'alice_secret_99',
        'PW_SUPER_SECRET_42',
        'SESS_AAA111',
        'COOKIE_VAL_777',
        'TOK_99887766',
        'SIG_554433',
        'MY_PRIVATE_QUERY',
        'path_secret_XYZ',
        'LEAKED_BODY_TOKEN',
      ]) {
        expect(
          allOutputs,
          isNot(contains(forbidden)),
          reason: 'Diagnostic output leaked forbidden secret: $forbidden',
        );
      }
      // Diagnosing a failing source MUST NOT disable it!
      expect(src.enabled, isTrue);
    });
  });

  group('M4-C: global search preset scope resolution and zero-request invalid guard', () {
    List<BookSource> enabledFive() => [
      for (var i = 1; i <= 5; i++)
        BookSource(
          id: 'src_$i',
          name: '书源$i',
          description: '',
          type: BookSourceType.opds,
          baseUrl: '$baseUrl/opds',
          searchUrlTemplate: '$baseUrl/opds?q={query}',
          enabled: true,
        ),
    ];

    test('distinguishes loading, loadFailed, unconfigured, explicitlyCleared, partialValid, and allInvalid (0 requests!)', () async {
      final sources = enabledFive();

      // 1. Loading -> 0 targets!
      final loading = resolveGlobalSearchTargetsDetailed(
        sources,
        const <String>{},
        presetConfigured: false,
        isLoading: true,
      );
      expect(loading.status, GlobalSearchPresetStatus.loading);
      expect(loading.targets, isEmpty);

      // 2. Load failed -> 0 targets!
      final failed = resolveGlobalSearchTargetsDetailed(
        sources,
        const <String>{},
        presetConfigured: false,
        loadFailed: true,
      );
      expect(failed.status, GlobalSearchPresetStatus.loadFailed);
      expect(failed.targets, isEmpty);

      // 3. Never configured -> legacy default first 5 enabled sources.
      final uncfg = resolveGlobalSearchTargetsDetailed(
        sources,
        const <String>{},
        presetConfigured: false,
      );
      expect(uncfg.status, GlobalSearchPresetStatus.unconfiguredDefault);
      expect(uncfg.targets.length, 5);

      // 4. Configured & partially valid -> ONLY valid enabled targets (never expands!).
      final partial = resolveGlobalSearchTargetsDetailed(sources, const {
        'src_2',
        'src_deleted',
      }, presetConfigured: true);
      expect(partial.status, GlobalSearchPresetStatus.configuredPartial);
      expect(partial.targets.map((s) => s.id).toList(), ['src_2']);
      expect(partial.invalidIds, ['src_deleted']);

      // 5. Configured & ALL invalid -> 0 targets!
      final allInvalid = resolveGlobalSearchTargetsDetailed(sources, const {
        'src_deleted_1',
        'src_deleted_2',
      }, presetConfigured: true);
      expect(allInvalid.status, GlobalSearchPresetStatus.allInvalid);
      expect(allInvalid.targets, isEmpty);

      // 6. Explicitly cleared -> 0 targets + prompt + reset available.
      final cleared = resolveGlobalSearchTargetsDetailed(
        sources,
        const <String>{},
        presetConfigured: true,
      );
      expect(cleared.status, GlobalSearchPresetStatus.explicitlyCleared);
      expect(cleared.targets, isEmpty);

      // End-to-end DiscoverNotifier check: all-invalid preset fires ZERO HTTP requests!
      final vaultDir = await Directory.systemTemp.createTemp('lumina_m4_p_');
      addTearDown(() async {
        if (await vaultDir.exists()) await vaultDir.delete(recursive: true);
      });
      final store = LibraryStore(directory: vaultDir);
      await store.saveBookSources(sources);
      await store.saveGlobalSearchSourceIds(const ['src_gone']);
      await store.saveGlobalSearchPresetConfigured(true);

      final container = ProviderContainer(
        overrides: [libraryStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);

      await container.read(bookSourcesProvider.notifier).ready;
      await container.read(globalSearchPresetProvider.notifier).reload();

      requestCounter = 0;
      await container
          .read(discoverProvider.notifier)
          .searchGlobal(query: 'test');
      expect(requestCounter, 0);
      expect(container.read(discoverProvider).globalSections, isEmpty);
      expect(container.read(discoverProvider).error, contains('失效'));

      // Explicit clear -> 0 requests; resetToDefault -> restores default 5.
      await container
          .read(globalSearchPresetProvider.notifier)
          .clearExplicitly();
      requestCounter = 0;
      await container
          .read(discoverProvider.notifier)
          .searchGlobal(query: 'test');
      expect(requestCounter, 0);
      expect(container.read(discoverProvider).error, contains('清空'));

      // Disable one of 2 preset sources -> searches ONLY the 1 remaining valid source.
      await container.read(globalSearchPresetProvider.notifier).setSources(
        const ['src_1', 'src_2'],
      );
      await container
          .read(bookSourcesProvider.notifier)
          .toggleEnabled('src_2', false);
      requestCounter = 0;
      await container
          .read(discoverProvider.notifier)
          .searchGlobal(query: 'test');
      expect(requestCounter, 1);
      expect(
        container
            .read(discoverProvider)
            .globalSections
            .map((s) => s.source.id)
            .toList(),
        ['src_1'],
      );

      // Rebind src_1 -> src_1_mirror preserves preset membership without expanding!
      final mirror = BookSource(
        id: 'src_1_mirror',
        name: '书源1新域名',
        description: '',
        type: BookSourceType.opds,
        baseUrl: '$baseUrl/opds',
        searchUrlTemplate: '$baseUrl/opds?q={query}',
        enabled: true,
      );
      await container
          .read(bookSourcesProvider.notifier)
          .rebindSource(
            fromSourceId: 'src_1',
            toSource: mirror,
            removeOldSource: true,
          );
      requestCounter = 0;
      await container
          .read(discoverProvider.notifier)
          .searchGlobal(query: 'test');
      expect(requestCounter, 1);
      expect(
        container
            .read(discoverProvider)
            .globalSections
            .map((s) => s.source.id)
            .toList(),
        ['src_1_mirror'],
      );

      // Restore default -> searches enabled sources (up to 5).
      await container
          .read(globalSearchPresetProvider.notifier)
          .resetToDefault();
      requestCounter = 0;
      await container
          .read(discoverProvider.notifier)
          .searchGlobal(query: 'test');
      expect(requestCounter, 4); // src_2 disabled, src_1 replaced by src_1_mirror, plus src_3/4/5 = 4 enabled
    });
  });

  group('M4-D & M4-E: large pack (200 & 1000 items) filtering, batched commit, cancel & retry', () {
    List<BookSource> buildSyntheticPack(int count) {
      final raw = <Map<String, dynamic>>[];
      for (var i = 0; i < count; i++) {
        // Inject cross-batch duplicates every 100 items (100->1, 200->101, ...) and an invalid item at index 7.
        final logicalIdx = (i > 0 && i % 100 == 0) ? i - 99 : i;
        if (i == 7) {
          raw.add({
            'id': 'invalid_7',
            'name': '',
            'type': BookSourceType.opds.id,
            'baseUrl': '',
            'searchUrlTemplate': '',
          });
          continue;
        }
        raw.add({
          'bookSourceName': '合成大包源_$logicalIdx',
          'bookSourceUrl': 'https://pack-$logicalIdx.example.test',
          'bookSourceGroup': logicalIdx.isEven ? 'A组漫画' : 'B组轻小说',
          'searchUrl': 'https://pack-$logicalIdx.example.test/s?q={{key}}',
          if (logicalIdx % 3 == 0)
            'ruleSearch': {
              'bookList': '.l_$logicalIdx .item',
              'name': '.t@text',
              'bookUrl': 'a@href',
            },
        });
      }
      final parsed = SourceImportExport.parseRawPayload(
        jsonEncode(raw.where((e) => e['name'] != '').toList()),
      ).map((p) => p.source).toList();
      // Insert invalid stub explicitly at position 7 for invalid accounting verification.
      parsed.insert(
        7,
        const BookSource(
          id: 'invalid_7',
          name: '',
          description: '',
          type: BookSourceType.opds,
          baseUrl: '',
          searchUrlTemplate: '',
        ),
      );
      return parsed;
    }

    test('M4-E 200-item pack: filters by group/type/classification, handles write failure & retries only failed batch without duplicating', () async {
      final vaultDir = await Directory.systemTemp.createTemp('lumina_m4_200_');
      addTearDown(() async {
        if (await vaultDir.exists()) await vaultDir.delete(recursive: true);
      });
      final store = LibraryStore(directory: vaultDir);
      final pack200 = buildSyntheticPack(200);

      final executor = BulkSourceImportExecutor(store: store);
      final preview = await executor.preparePreview(pack200);
      expect(preview.plan.invalidCount, 1);
      expect(preview.plan.identicalCount, greaterThanOrEqualTo(1));

      // Filter by group & type works cleanly.
      final onlyGroupA = preview.filter(parentGroup: 'A组漫画');
      expect(onlyGroupA.isNotEmpty, isTrue);
      expect(
        onlyGroupA.every((i) => i.incoming.effectiveParentGroup == 'A组漫画'),
        isTrue,
      );

      // Inject write failure on batch #2 (batchSize 50), then retry ONLY failed batch!
      final firstRun = await executor.commitBatched(
        preview: preview,
        batchSize: 50,
        injectFailureAtBatch: 1,
      );
      expect(firstRun.failedCount, greaterThan(0));
      expect(firstRun.importedCount, greaterThan(0));
      // Imported is strictly separated from verifiedAvailable (0 offline!).
      expect(firstRun.verifiedAvailableCount, 0);
      expect(firstRun.unverifiedCount, firstRun.importedCount);

      final retryRun = await executor.retryFailed(
        preview: preview,
        previousReport: firstRun,
        batchSize: 50,
      );
      expect(retryRun.failedCount, 0);
      final saved = await store.loadBookSources();
      // 200 items - 1 invalid - 1 cross-batch duplicate (index 100 == index 0) = 198 unique sources!
      expect(saved.length, 198);
    });

    test('M4-E 1000-item pack: parses & previews within budget and supports low-latency cooperative cancellation', () async {
      final vaultDir = await Directory.systemTemp.createTemp('lumina_m4_1k_');
      addTearDown(() async {
        if (await vaultDir.exists()) await vaultDir.delete(recursive: true);
      });
      final store = LibraryStore(directory: vaultDir);
      final pack1000 = buildSyntheticPack(1000);

      final executor = BulkSourceImportExecutor(store: store);
      final sw = Stopwatch()..start();
      final preview = await executor.preparePreview(pack1000);
      sw.stop();

      // Budget check: 1,000-item parse & dedupe preview well under 5s (target <= 1500ms).
      expect(preview.plan.items.length, 1000);
      expect(preview.plan.invalidCount, 1);
      expect(
        preview.plan.identicalCount,
        9,
      ); // indices 100..900 duplicate index 1..801!
      expect(sw.elapsedMilliseconds, lessThan(1500));

      // Cooperative cancellation mid-batch stops quickly without corrupting already-committed batches.
      final cancelToken = BulkImportCancelToken();
      final cancelSw = Stopwatch();
      final cancelledRes = await executor.commitBatched(
        preview: preview,
        batchSize: 50,
        cancelToken: cancelToken,
        onBatchCommitted: (batchIdx, _) {
          if (batchIdx == 1) {
            cancelSw.start();
            cancelToken.cancel();
          }
        },
      );
      cancelSw.stop();
      expect(cancelledRes.cancelledCount, greaterThan(0));
      expect(cancelledRes.importedCount, lessThan(200));
      expect(cancelSw.elapsedMilliseconds, lessThan(300));
      // Previously committed batches remain intact on disk.
      final persisted = await store.loadBookSources();
      expect(persisted.length, cancelledRes.importedCount);
    });
  });
}
