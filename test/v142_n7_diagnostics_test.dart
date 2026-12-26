import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/sources/source_cookie_store.dart';
import 'package:lumina_read/core/sources/source_diagnostics.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/book_source_detail_screen.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';

class _DirectHttpOverrides extends HttpOverrides {}

class _InMemoryDiagStore extends LibraryStore {
  _InMemoryDiagStore(this.storedSources);

  List<BookSource> storedSources;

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
  Future<List<String>> loadParentGroups() async => const [];

  @override
  Future<void> saveParentGroups(List<String> groups) async {}

  @override
  Future<List<BookItem>> loadBooks() async => const [];
}

// Valid 1x1 PNG
final _tinyPng = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('v1.4.2 Stage 4 — N7 Connectivity Diagnostics & Sanitization', () {
    test(
      'covers success, emptyResult, authFailed (401 & login wall), timeout, ruleNoMatch, imageFailed, and platformUnsupported',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));
          final base = 'http://127.0.0.1:${server.port}';

          server.listen((HttpRequest req) async {
            switch (req.uri.path) {
              case '/opds-ok':
                req.response
                  ..statusCode = 200
                  ..headers.contentType = ContentType(
                    'application',
                    'atom+xml',
                    charset: 'utf-8',
                  )
                  ..write('''
<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <id>book:1</id>
    <title>测试书目</title>
    <author><name>测试作者</name></author>
    <link rel="http://opds-spec.org/image" href="/cover-ok.png" type="image/png"/>
    <link rel="http://opds-spec.org/acquisition" href="/book.epub" type="application/epub+zip"/>
  </entry>
</feed>''');
                await req.response.close();
              case '/cover-ok.png':
                final refHeader = req.headers.value('referer') ?? '';
                if (!refHeader.startsWith(base)) {
                  req.response.statusCode = 403;
                  await req.response.close();
                  return;
                }
                req.response
                  ..statusCode = 200
                  ..headers.contentType = ContentType('image', 'png')
                  ..add(_tinyPng);
                await req.response.close();
              case '/opds-empty':
                req.response
                  ..statusCode = 200
                  ..headers.contentType = ContentType(
                    'application',
                    'atom+xml',
                    charset: 'utf-8',
                  )
                  ..write(
                    '<?xml version="1.0" encoding="utf-8"?><feed xmlns="http://www.w3.org/2005/Atom"></feed>',
                  );
                await req.response.close();
              case '/auth-401':
                req.response
                  ..statusCode = 401
                  ..write('Unauthorized');
                await req.response.close();
              case '/login-wall':
                req.response
                  ..statusCode = 200
                  ..headers.contentType = ContentType.html
                  ..write(
                    '<html><head><title>Login Required</title></head><body><form><input type="password" name="pwd"/></form></body></html>',
                  );
                await req.response.close();
              case '/slow':
                await Future<void>.delayed(const Duration(seconds: 3));
                try {
                  req.response
                    ..statusCode = 200
                    ..write('{}');
                  await req.response.close();
                } catch (_) {}
              case '/broken-json':
                req.response
                  ..statusCode = 200
                  ..headers.contentType = ContentType.text
                  ..write('NOT_VALID_JSON_BODY <<<');
                await req.response.close();
              case '/opds-bad-img':
                req.response
                  ..statusCode = 200
                  ..headers.contentType = ContentType(
                    'application',
                    'atom+xml',
                    charset: 'utf-8',
                  )
                  ..write('''
<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <id>book:2</id>
    <title>封面403书目</title>
    <author><name>测试</name></author>
    <link rel="http://opds-spec.org/image" href="/cover-403.png" type="image/png"/>
    <link rel="http://opds-spec.org/acquisition" href="/book.epub" type="application/epub+zip"/>
  </entry>
</feed>''');
                await req.response.close();
              case '/cover-403.png':
                req.response
                  ..statusCode = 403
                  ..write('Hotlink blocked');
                await req.response.close();
              default:
                req.response.statusCode = 404;
                await req.response.close();
            }
          });

          final cookieStore = SourceCookieStore();
          final service = BookSourceService(cookieStore: cookieStore);
          final diagnostics = SourceDiagnosticsService(
            bookSourceService: service,
            cookieStore: cookieStore,
            isAndroidProvider: () => false,
            platformLabelProvider: () => 'Windows',
          );

          // 1. Success (includes Referer-protected cover image probe)
          final okReport = await diagnostics.diagnose(
            BookSource(
              id: 'diag_ok',
              name: '健康 OPDS 源',
              description: '',
              type: BookSourceType.opds,
              baseUrl: '$base/opds-ok',
              searchUrlTemplate: '$base/opds-ok?q={query}',
            ),
          );
          expect(okReport.outcome, DiagnosticOutcome.success);
          expect(okReport.failedStage, isNull);
          expect(okReport.itemCount, 1);
          expect(
            okReport.steps.any(
              (s) => s.stage == DiagnosticStage.imageLoad && s.passed,
            ),
            isTrue,
          );

          // 2. Empty content
          final emptyReport = await diagnostics.diagnose(
            BookSource(
              id: 'diag_empty',
              name: '空内容源',
              description: '',
              type: BookSourceType.opds,
              baseUrl: '$base/opds-empty',
              searchUrlTemplate: '$base/opds-empty?q={query}',
            ),
          );
          expect(emptyReport.outcome, DiagnosticOutcome.emptyResult);
          expect(emptyReport.failedStage, DiagnosticStage.emptyResult);
          expect(emptyReport.itemCount, 0);

          // 3a. Auth failed (HTTP 401)
          final auth401 = await diagnostics.diagnose(
            BookSource(
              id: 'diag_401',
              name: '鉴权失效源',
              description: '',
              type: BookSourceType.opds,
              baseUrl: '$base/auth-401',
              searchUrlTemplate: '$base/auth-401?q={query}',
            ),
          );
          expect(auth401.outcome, DiagnosticOutcome.authFailed);
          expect(auth401.failedStage, DiagnosticStage.auth);
          expect(auth401.httpStatusCode, 401);

          // 3b. Auth failed (HTML login wall on HTTP 200)
          final loginWall = await diagnostics.diagnose(
            BookSource(
              id: 'diag_wall',
              name: '登录墙源',
              description: '',
              type: BookSourceType.opds,
              baseUrl: '$base/login-wall',
              searchUrlTemplate: '$base/login-wall?q={query}',
            ),
          );
          expect(loginWall.outcome, DiagnosticOutcome.authFailed);
          expect(loginWall.failedStage, DiagnosticStage.auth);

          // 4. Timeout
          final timeoutReport = await diagnostics.diagnose(
            BookSource(
              id: 'diag_timeout',
              name: '超时源',
              description: '',
              type: BookSourceType.customJson,
              baseUrl: '$base/slow',
              searchUrlTemplate: '$base/slow?q={query}',
            ),
            token: RequestToken(timeout: const Duration(milliseconds: 300)),
          );
          expect(timeoutReport.outcome, DiagnosticOutcome.timeout);
          expect(timeoutReport.failedStage, DiagnosticStage.connection);

          // 5. Rule parse no match
          final brokenRule = await diagnostics.diagnose(
            BookSource(
              id: 'diag_broken',
              name: '规则不匹配源',
              description: '',
              type: BookSourceType.customJson,
              baseUrl: '$base/broken-json',
              searchUrlTemplate: '$base/broken-json?q={query}',
            ),
          );
          expect(brokenRule.outcome, DiagnosticOutcome.ruleNoMatch);
          expect(brokenRule.failedStage, DiagnosticStage.ruleParse);

          // 6. Cover image load failed (HTTP 403 hotlink)
          final imgFail = await diagnostics.diagnose(
            BookSource(
              id: 'diag_bad_img',
              name: '图片防盗链源',
              description: '',
              type: BookSourceType.opds,
              baseUrl: '$base/opds-bad-img',
              searchUrlTemplate: '$base/opds-bad-img?q={query}',
            ),
          );
          expect(imgFail.outcome, DiagnosticOutcome.imageFailed);
          expect(imgFail.failedStage, DiagnosticStage.imageLoad);
          expect(imgFail.itemCount, 1);

          // 7. Platform unsupported (legadoJs on Windows desktop)
          final unsupported = await diagnostics.diagnose(
            const BookSource(
              id: 'diag_js_win',
              name: '桌面不支持的图源',
              description: '',
              type: BookSourceType.legadoJs,
              baseUrl: 'https://manga.example.test',
              searchUrlTemplate: 'https://manga.example.test/s?k={query}',
            ),
          );
          expect(unsupported.outcome, DiagnosticOutcome.platformUnsupported);
          expect(unsupported.failedStage, DiagnosticStage.platform);
          expect(unsupported.platformSummary, contains('Windows'));
        }, _DirectHttpOverrides());
      },
    );

    test(
      'sanitizes Cookie, password, Authorization, search query, and secret URL params from logs',
      () {
        const source = BookSource(
          id: 'secret_src',
          name: '私密书源',
          description: '',
          type: BookSourceType.opds,
          baseUrl:
              'https://alice:SuperSecretPwd999@private.example.test/opds?token=QuerySecret666&q=PrivateBookTitle',
          searchUrlTemplate:
              'https://private.example.test/opds/search?api_key=KeySecret555&q={query}',
          authUsername: 'alice',
          authPassword: 'SuperSecretPwd999',
          cookieHeader: 'sid=TopSecretCookieVal888; pref=TokVal777',
        );

        final basicToken = base64Encode(
          utf8.encode('alice:SuperSecretPwd999'),
        );
        final dirtyInput =
            'Request failed at https://alice:SuperSecretPwd999@private.example.test/opds?token=QuerySecret666&q=PrivateBookTitle '
            'with Authorization: Basic $basicToken, Bearer JwtSecret444, '
            'Cookie: sid=TopSecretCookieVal888; pref=TokVal777, '
            'password=SuperSecretPwd999, query=PrivateBookTitle';

        final cleanUrl = DiagnosticSanitizer.sanitizeUrl(source.baseUrl);
        final cleanText = DiagnosticSanitizer.sanitizeText(
          dirtyInput,
          source: source,
          probeQuery: 'PrivateBookTitle',
        );

        final report = SourceDiagnosticReport(
          sourceId: source.id,
          sourceName: source.name,
          sourceTypeLabel: source.type.label,
          sanitizedBaseUrl: cleanUrl,
          platformSummary: 'Android · 测试',
          uaLayerLabel: '全局默认',
          outcome: DiagnosticOutcome.authFailed,
          failedStage: DiagnosticStage.auth,
          totalDurationMs: 120,
          itemCount: 0,
          httpStatusCode: 401,
          steps: [
            DiagnosticStepResult(
              stage: DiagnosticStage.auth,
              passed: false,
              durationMs: 120,
              summary: cleanText,
            ),
          ],
          summary: cleanText,
          nextActions: const ['检查认证与 Cookie 后重试'],
          timestamp: DateTime(2026, 12, 26),
        );

        final exportedLog = report.toSanitizedLog();
        final forbiddenTokens = [
          'SuperSecretPwd999',
          'TopSecretCookieVal888',
          'TokVal777',
          'QuerySecret666',
          'KeySecret555',
          'PrivateBookTitle',
          'JwtSecret444',
          basicToken,
        ];
        for (final secret in forbiddenTokens) {
          expect(cleanUrl, isNot(contains(secret)));
          expect(cleanText, isNot(contains(secret)));
          expect(exportedLog, isNot(contains(secret)));
        }
        expect(cleanUrl, 'https://private.example.test/opds?[已脱敏]');
        expect(exportedLog, contains('[已脱敏]'));
      },
    );

    testWidgets(
      'BookSourceDetailScreen renders inline N7 diagnostic report and copies sanitized log',
      (WidgetTester tester) async {
        String? copiedClipboard;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (MethodCall call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>;
              copiedClipboard = args['text'] as String?;
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );

        const src = BookSource(
          id: 'ui_diag_src',
          name: '桌面测试图源',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: 'https://manga.example.test/home?token=SecretToken123',
          searchUrlTemplate: 'https://manga.example.test/s?q={query}',
          cookieHeader: 'sid=SecretCookieABC',
          authPassword: 'SecretPasswordXYZ',
        );
        final store = _InMemoryDiagStore([src]);
        final cookieStore = SourceCookieStore();
        final diagSvc = SourceDiagnosticsService(
          bookSourceService: BookSourceService(cookieStore: cookieStore),
          cookieStore: cookieStore,
          isAndroidProvider: () => false,
          platformLabelProvider: () => 'Windows',
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              libraryStoreProvider.overrideWithValue(store),
              sourceCookieStoreProvider.overrideWithValue(cookieStore),
              sourceDiagnosticsServiceProvider.overrideWithValue(diagSvc),
            ],
            child: const MaterialApp(
              home: BookSourceDetailScreen(sourceId: 'ui_diag_src'),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final testTile = find.text('测试书源连通性');
        await tester.scrollUntilVisible(testTile, 250);
        await tester.ensureVisible(testTile);
        await tester.pumpAndSettle();
        await tester.tap(testTile);
        await tester.pumpAndSettle();

        expect(find.text('平台不支持'), findsOneWidget);
        expect(find.text('复制脱敏报告'), findsOneWidget);

        await tester.scrollUntilVisible(find.text('复制脱敏报告'), 200);
        await tester.ensureVisible(find.text('复制脱敏报告'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('复制脱敏报告'));
        await tester.pumpAndSettle();

        expect(copiedClipboard, isNotNull);
        expect(copiedClipboard, contains('平台不支持'));
        expect(copiedClipboard, isNot(contains('SecretToken123')));
        expect(copiedClipboard, isNot(contains('SecretCookieABC')));
        expect(copiedClipboard, isNot(contains('SecretPasswordXYZ')));
        expect(tester.takeException(), isNull);
      },
    );
  });
}
