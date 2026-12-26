import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/manga_source_engine.dart';
import 'package:lumina_read/core/sources/source_import_export.dart';
import 'package:lumina_read/core/sources/user_agent_resolver.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/book_source_detail_screen.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/appearance_tab.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DirectHttpOverrides extends HttpOverrides {}

class _InMemoryUaStore extends LibraryStore {
  ReaderSettings storedSettings = const ReaderSettings();
  List<BookSource> storedSources = const [];
  int settingsWrites = 0;
  int sourceWrites = 0;

  @override
  Future<ReaderSettings> loadSettings() async => storedSettings;

  @override
  Future<void> saveSettings(ReaderSettings settings) async {
    settingsWrites++;
    storedSettings = settings;
  }

  @override
  Future<List<BookSource>> loadBookSources() async => storedSources;

  @override
  Future<void> saveBookSources(List<BookSource> sources) async {
    sourceWrites++;
    storedSources = List<BookSource>.from(sources);
  }

  @override
  Future<List<String>> loadParentGroups() async => const [];

  @override
  Future<void> saveParentGroups(List<String> groups) async {}

  @override
  Future<List<BookItem>> loadBooks() async => const [];
}

Future<void> _closeDialogWithKeyboard(
  WidgetTester tester, {
  required String actionLabel,
}) async {
  tester.view.viewInsets = const FakeViewPadding(bottom: 120);
  await tester.pumpAndSettle();
  await tester.tap(find.text(actionLabel).last);
  await tester.pump();
  tester.view.resetViewInsets();
  await tester.pump(const Duration(milliseconds: 30));
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
  expect(find.byType(AlertDialog), findsNothing);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('N1/N2 UserAgentResolver precedence & blank handling', () {
    const baseSource = BookSource(
      id: 'src_1',
      name: 'Test Source',
      description: '',
      type: BookSourceType.legadoJs,
      baseUrl: 'https://example.test',
      searchUrlTemplate: 'https://example.test/s?q={query}',
    );

    test('resolves all 5 layers strictly in priority order', () {
      final ruleSource = baseSource.copyWith(
        userAgent: 'SourceUA/2.0',
        ruleJson: jsonEncode({'httpUserAgent': 'RuleUA/3.0'}),
      );

      // 1. Single-request explicit header wins over everything (case-insensitive)
      final r1 = UserAgentResolver.resolve(
        source: ruleSource,
        globalDefault: 'GlobalUA/4.0',
        requestHeaders: const {'user-agent': 'RequestUA/1.0'},
      );
      expect(r1.layer, UserAgentLayer.requestExplicit);
      expect(r1.value, 'RequestUA/1.0');

      // 2. Source independent setting wins over rule built-in & global default
      final r2 = UserAgentResolver.resolve(
        source: ruleSource,
        globalDefault: 'GlobalUA/4.0',
      );
      expect(r2.layer, UserAgentLayer.sourceOverride);
      expect(r2.value, 'SourceUA/2.0');

      // 3. Rule built-in httpUserAgent wins over global default when source UA is blank
      final r3 = UserAgentResolver.resolve(
        source: ruleSource.copyWith(userAgent: ''),
        globalDefault: 'GlobalUA/4.0',
      );
      expect(r3.layer, UserAgentLayer.ruleBuiltIn);
      expect(r3.value, 'RuleUA/3.0');

      // 4. Global default wins over app built-in when source & rule UA are blank
      final r4 = UserAgentResolver.resolve(
        source: baseSource,
        globalDefault: 'GlobalUA/4.0',
      );
      expect(r4.layer, UserAgentLayer.globalDefault);
      expect(r4.value, 'GlobalUA/4.0');

      // 5. App built-in default when all upper layers are unset
      final r5 = UserAgentResolver.resolve(source: baseSource);
      expect(r5.layer, UserAgentLayer.appBuiltIn);
      expect(r5.value, BookSource.defaultUserAgent);
    });

    test('treats whitespace-only values as unset at every layer', () {
      final whitespaceSource = baseSource.copyWith(
        userAgent: '   \t\n ',
        ruleJson: jsonEncode({
          'httpUserAgent': '   ',
          'header': '{"User-Agent": "  "}',
        }),
      );

      final resolvedWithGlobal = UserAgentResolver.resolve(
        source: whitespaceSource,
        globalDefault: '  GlobalCleanUA/1.0  ',
        requestHeaders: const {'User-Agent': '   '},
      );
      expect(resolvedWithGlobal.layer, UserAgentLayer.globalDefault);
      expect(resolvedWithGlobal.value, 'GlobalCleanUA/1.0');

      final resolvedAllBlank = UserAgentResolver.resolve(
        source: whitespaceSource,
        globalDefault: ' \t ',
        requestHeaders: const {'user-agent': '\n  '},
      );
      expect(resolvedAllBlank.layer, UserAgentLayer.appBuiltIn);
      expect(resolvedAllBlank.value, BookSource.defaultUserAgent);
    });

    test('extracts rule built-in UA from header JSON string, Map, or lines', () {
      final jsonHeaderSource = baseSource.copyWith(
        ruleJson: jsonEncode({'header': '{"user-agent": "HeaderJsonUA/1.0"}'}),
      );
      expect(
        jsonHeaderSource.resolveUserAgent(globalDefault: 'GlobalUA'),
        const ResolvedUserAgent(
          value: 'HeaderJsonUA/1.0',
          layer: UserAgentLayer.ruleBuiltIn,
        ),
      );

      final mapHeaderSource = baseSource.copyWith(
        ruleJson: jsonEncode({
          'headers': {'User-Agent': 'HeaderMapUA/1.1'},
        }),
      );
      expect(
        mapHeaderSource.resolveUserAgent(globalDefault: 'GlobalUA'),
        const ResolvedUserAgent(
          value: 'HeaderMapUA/1.1',
          layer: UserAgentLayer.ruleBuiltIn,
        ),
      );

      final lineHeaderSource = baseSource.copyWith(
        ruleJson: jsonEncode({
          'header': 'Accept: text/html\nUser-Agent: HeaderLineUA/1.2',
        }),
      );
      expect(
        lineHeaderSource.resolveUserAgent(globalDefault: 'GlobalUA'),
        const ResolvedUserAgent(
          value: 'HeaderLineUA/1.2',
          layer: UserAgentLayer.ruleBuiltIn,
        ),
      );

      // Invalid rule JSON degrades safely to global/app fallback
      final badJsonSource = baseSource.copyWith(ruleJson: '{broken');
      expect(
        badJsonSource.resolveUserAgent(globalDefault: 'GlobalUA'),
        const ResolvedUserAgent(
          value: 'GlobalUA',
          layer: UserAgentLayer.globalDefault,
        ),
      );
    });

    test('is deterministic across repeated calls within a session', () {
      final first = baseSource.resolveUserAgent(globalDefault: 'StableUA/1.0');
      for (var i = 0; i < 10; i++) {
        expect(
          baseSource.resolveUserAgent(globalDefault: 'StableUA/1.0'),
          first,
        );
      }
    });
  });

  group('N2 compatibility, persistence & native payload contract', () {
    test('ReaderSettings upgrades cleanly from v1.4.1 JSON without defaultUserAgent', () {
      final legacyJson = const ReaderSettings().toJson()
        ..remove('defaultUserAgent');
      final loaded = ReaderSettings.fromJson(legacyJson);
      expect(loaded.defaultUserAgent, '');
      expect(loaded.hasCustomDefaultUserAgent, isFalse);

      final saved = loaded.copyWith(defaultUserAgent: 'CustomGlobal/3.1');
      final roundTrip = ReaderSettings.fromJson(saved.toJson());
      expect(roundTrip.defaultUserAgent, 'CustomGlobal/3.1');
      expect(roundTrip.hasCustomDefaultUserAgent, isTrue);

      final cleared = roundTrip.copyWith(defaultUserAgent: '   ');
      final clearedRoundTrip = ReaderSettings.fromJson(cleared.toJson());
      expect(clearedRoundTrip.defaultUserAgent, '');
    });

    test('MangaSourceEngine payload locks N1/N2 without overwriting explicit rule UA', () {
      var globalUa = 'GlobalDefaultUA/5.0';
      final engine = MangaSourceEngine(
        globalUserAgentProvider: () => globalUa,
      );

      // Case A: Explicit source.userAgent overrides rule httpUserAgent, while
      // preserving original ruleJson.httpUserAgent intact.
      final conflictSource = BookSource(
        id: 'conflict',
        name: 'Conflict',
        description: '',
        type: BookSourceType.legadoJs,
        baseUrl: 'https://manga.test',
        searchUrlTemplate: 'https://manga.test/s?k={{key}}',
        userAgent: 'ExplicitSourceUA/2.0',
        ruleJson: jsonEncode({'httpUserAgent': 'OriginalRuleUA/1.0'}),
      );
      final payloadA = engine.buildSourcePayloadForTest(conflictSource);
      expect(payloadA['userAgent'], 'ExplicitSourceUA/2.0');
      expect(payloadA['globalDefaultUserAgent'], 'GlobalDefaultUA/5.0');
      expect(payloadA['resolvedUserAgentLayer'], 'sourceOverride');
      expect((payloadA['headers'] as Map)['User-Agent'], 'ExplicitSourceUA/2.0');
      expect((payloadA['rules'] as Map)['httpUserAgent'], 'OriginalRuleUA/1.0');

      // Case B: Blank source.userAgent + explicit rule httpUserAgent preserves
      // rule UA instead of replacing it with global default.
      final ruleOnlySource = conflictSource.copyWith(userAgent: '');
      final payloadB = engine.buildSourcePayloadForTest(ruleOnlySource);
      expect(payloadB['userAgent'], '');
      expect(payloadB['resolvedUserAgentLayer'], 'ruleBuiltIn');
      expect((payloadB['headers'] as Map)['User-Agent'], 'OriginalRuleUA/1.0');
      expect((payloadB['rules'] as Map)['httpUserAgent'], 'OriginalRuleUA/1.0');

      // Case C: Blank source.userAgent + no rule UA falls back to global default
      // and fills missing rules.httpUserAgent.
      final cleanSource = conflictSource.copyWith(
        userAgent: '',
        ruleJson: jsonEncode({'searchUrl': '/s?k={{key}}'}),
      );
      final payloadC = engine.buildSourcePayloadForTest(cleanSource);
      expect(payloadC['resolvedUserAgentLayer'], 'globalDefault');
      expect((payloadC['headers'] as Map)['User-Agent'], 'GlobalDefaultUA/5.0');
      expect((payloadC['rules'] as Map)['httpUserAgent'], 'GlobalDefaultUA/5.0');

      // Case D: Clearing global default reverts to v1.4.1 app built-in baseline.
      globalUa = '';
      final payloadD = engine.buildSourcePayloadForTest(cleanSource);
      expect(payloadD['resolvedUserAgentLayer'], 'appBuiltIn');
      expect(
        (payloadD['headers'] as Map)['User-Agent'],
        BookSource.defaultUserAgent,
      );
      expect(
        (payloadD['rules'] as Map)['httpUserAgent'],
        BookSource.defaultUserAgent,
      );
    });

    test('Legacy pack import, edit-save, and JSON restart keep explicit override', () {
      const legacyJson = '''
{
  "bookSourceName": "旧源样本",
  "bookSourceUrl": "https://legacy.test",
  "httpUserAgent": "LegacyPackUA/1.0",
  "ruleSearchUrl": "https://legacy.test/s?k={{key}}",
  "ruleSearchList": ".item",
  "ruleSearchName": ".title@text",
  "ruleSearchNoteUrl": "a@href"
}
''';
      final imported = SourceImportExport.parseRawPayload(legacyJson).single.source;
      expect(imported.userAgent, 'LegacyPackUA/1.0');

      // Simulate user editing UA, saving, and restarting via JSON serialization.
      final edited = imported.copyWith(userAgent: 'UserEditedUA/2.0');
      final restarted = BookSource.fromJson(edited.toJson());
      expect(
        restarted.resolveUserAgent(globalDefault: 'GlobalUA/9.0'),
        const ResolvedUserAgent(
          value: 'UserEditedUA/2.0',
          layer: UserAgentLayer.sourceOverride,
        ),
      );

      // Clearing source override falls back to rule-embedded httpUserAgent,
      // NOT global default!
      final cleared = restarted.copyWith(userAgent: '');
      final clearedRestarted = BookSource.fromJson(cleared.toJson());
      expect(
        clearedRestarted.resolveUserAgent(globalDefault: 'GlobalUA/9.0'),
        const ResolvedUserAgent(
          value: 'LegacyPackUA/1.0',
          layer: UserAgentLayer.ruleBuiltIn,
        ),
      );
    });

    test('Changing global UA never rewrites stored BookSource items and survives restart', () async {
      final store = _InMemoryUaStore()
        ..storedSources = const [
          BookSource(
            id: 's_default',
            name: 'Default Source',
            description: '',
            type: BookSourceType.opds,
            baseUrl: 'https://a.test/opds',
            searchUrlTemplate: 'https://a.test/opds?q={query}',
          ),
          BookSource(
            id: 's_custom',
            name: 'Custom Source',
            description: '',
            type: BookSourceType.opds,
            baseUrl: 'https://b.test/opds',
            searchUrlTemplate: 'https://b.test/opds?q={query}',
            userAgent: 'PinnedSourceUA/1.0',
          ),
        ];

      final container1 = ProviderContainer(
        overrides: [libraryStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container1.dispose);

      // Trigger initial hydration
      container1.read(settingsProvider);
      await container1.read(bookSourcesProvider.notifier).ready;
      final writesBefore = store.sourceWrites;

      container1
          .read(settingsProvider.notifier)
          .setDefaultUserAgent('GlobalSessionUA/7.0');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(store.sourceWrites, writesBefore);
      expect(store.storedSources[0].userAgent, '');
      expect(store.storedSources[1].userAgent, 'PinnedSourceUA/1.0');
      expect(store.storedSettings.defaultUserAgent, 'GlobalSessionUA/7.0');

      // Simulate restart with a brand new ProviderContainer on the same store
      final container2 = ProviderContainer(
        overrides: [libraryStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container2.dispose);
      container2.read(settingsProvider);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await container2.read(bookSourcesProvider.notifier).ready;

      expect(
        container2.read(settingsProvider).defaultUserAgent,
        'GlobalSessionUA/7.0',
      );
      expect(container2.read(bookSourcesProvider)[0].userAgent, '');
      expect(
        container2.read(bookSourcesProvider)[1].userAgent,
        'PinnedSourceUA/1.0',
      );
    });
  });

  group('N1/N2 live local HTTP server verification', () {
    late HttpServer server;
    late String baseUrl;
    final observedUas = <String>[];

    setUpAll(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUrl = 'http://${server.address.address}:${server.port}';
      server.listen((req) async {
        observedUas.add(req.headers.value(HttpHeaders.userAgentHeader) ?? '');
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'results': [
              {
                'title': 'Sample Book',
                'author': 'Tester',
                'download_url': '$baseUrl/sample.epub',
              },
            ],
          }),
        );
        await req.response.close();
      });
    });

    setUp(observedUas.clear);

    tearDownAll(() async {
      await server.close(force: true);
    });

    test('applies global default, source override, single-request header, and reset', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        var globalUa = '';
        final service = BookSourceService(
          globalUserAgentProvider: () => globalUa,
        );
        final plainSource = BookSource(
          id: 'plain',
          name: 'Plain JSON',
          description: '',
          type: BookSourceType.customJson,
          baseUrl: '$baseUrl/api',
          searchUrlTemplate: '$baseUrl/api?q={query}',
        );
        final customSource = BookSource(
          id: 'custom',
          name: 'Custom JSON',
          description: '',
          type: BookSourceType.customJson,
          baseUrl: '$baseUrl/api',
          searchUrlTemplate: '$baseUrl/api?q={query}',
          userAgent: 'IndependentSourceUA/2.0',
        );

        // 1. Unconfigured global UA matches v1.4.1 baseline
        await service.searchOrBrowse(plainSource, query: 'a');
        expect(observedUas.last, BookSource.defaultUserAgent);

        // 2. Setting global UA applies to plain source consistently across calls
        globalUa = 'GlobalBrowserUA/120.0';
        await service.searchOrBrowse(plainSource, query: 'b');
        await service.searchOrBrowse(plainSource, query: 'c');
        expect(observedUas[1], 'GlobalBrowserUA/120.0');
        expect(observedUas[2], 'GlobalBrowserUA/120.0');

        // 3. Source with independent UA is unaffected by global UA
        await service.searchOrBrowse(customSource, query: 'd');
        expect(observedUas[3], 'IndependentSourceUA/2.0');

        // 4. Single-request explicit header overrides source UA
        await service.searchOrBrowse(
          customSource,
          query: 'e',
          requestHeaders: const {'user-agent': 'OneShotRequestUA/9.9'},
        );
        expect(observedUas[4], 'OneShotRequestUA/9.9');

        // 5. Blank single-request UA is treated as unset
        await service.searchOrBrowse(
          customSource,
          query: 'f',
          requestHeaders: const {'User-Agent': '   '},
        );
        expect(observedUas[5], 'IndependentSourceUA/2.0');

        // 6. Clearing global UA reverts plain source to app built-in default
        globalUa = '   ';
        await service.searchOrBrowse(plainSource, query: 'g');
        expect(observedUas[6], BookSource.defaultUserAgent);
      }, _DirectHttpOverrides());
    });
  });

  group('N1 UI widget tests (AppearanceTab & BookSourceDetailScreen)', () {
    testWidgets('AppearanceTab edits global UA with keyboard lifecycle & restores default', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetViewInsets);

      final store = _InMemoryUaStore();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
          child: const MaterialApp(home: Scaffold(body: AppearanceTab())),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('全局默认 User-Agent'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(find.text('当前来源：应用内置默认'), findsOneWidget);

      // Open edit dialog and save a custom global UA
      await tester.tap(find.text('全局默认 User-Agent'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextField).first,
        'MyGlobalReaderUA/1.4.2',
      );
      await _closeDialogWithKeyboard(tester, actionLabel: '保存');

      expect(find.text('当前来源：用户全局默认'), findsOneWidget);
      expect(find.text('MyGlobalReaderUA/1.4.2'), findsOneWidget);
      expect(store.storedSettings.defaultUserAgent, 'MyGlobalReaderUA/1.4.2');

      // Restore default from card button
      await tester.tap(find.text('恢复默认').first);
      await tester.pumpAndSettle();

      expect(find.text('当前来源：应用内置默认'), findsOneWidget);
      expect(store.storedSettings.defaultUserAgent, '');
    });

    testWidgets('BookSourceDetailScreen displays active UA layer and restores fallback', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetViewInsets);

      final store = _InMemoryUaStore()
        ..storedSettings = const ReaderSettings(
          defaultUserAgent: 'GlobalFallbackUA/2.0',
        )
        ..storedSources = [
          BookSource(
            id: 'detail_src',
            name: 'Layered Source',
            description: '',
            type: BookSourceType.legadoJs,
            baseUrl: 'https://layered.test',
            searchUrlTemplate: 'https://layered.test/s?k={{key}}',
            ruleJson: jsonEncode({'httpUserAgent': 'RuleEmbeddedUA/1.0'}),
          ),
        ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
          child: const MaterialApp(
            home: BookSourceDetailScreen(sourceId: 'detail_src'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Initially blank source.userAgent with rule httpUserAgent -> ruleBuiltIn
      expect(find.text('规则内置 UA'), findsOneWidget);
      expect(find.textContaining('RuleEmbeddedUA/1.0'), findsOneWidget);

      // Edit source independent UA -> switches to sourceOverride
      await tester.tap(find.text('UserAgent 标识'));
      await tester.pumpAndSettle();
      expect(find.textContaining('留空则回退到「规则内置 UA」'), findsOneWidget);

      await tester.enterText(
        find.byType(TextField).first,
        'SourcePinnedUA/3.0',
      );
      await _closeDialogWithKeyboard(tester, actionLabel: '保存');

      expect(find.text('书源独立设置'), findsOneWidget);
      expect(find.textContaining('SourcePinnedUA/3.0'), findsOneWidget);

      // Restore default clears source.userAgent and reverts to ruleBuiltIn
      await tester.tap(find.text('UserAgent 标识'));
      await tester.pumpAndSettle();
      await _closeDialogWithKeyboard(tester, actionLabel: '恢复默认');

      expect(find.text('规则内置 UA'), findsOneWidget);
      expect(find.textContaining('RuleEmbeddedUA/1.0'), findsOneWidget);
      expect(store.storedSources.single.userAgent, '');
    });
  });
}
