import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/update/app_update_provider.dart';
import 'package:lumina_read/core/update/app_update_service.dart';
import 'package:lumina_read/features/library/appearance_tab.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/manga/offline_download_provider.dart';

class _DirectHttpOverrides extends HttpOverrides {}

class _InMemoryUpdateSettingsStore extends LibraryStore {
  ReaderSettings storedSettings = const ReaderSettings();

  @override
  Future<ReaderSettings> loadSettings() async => storedSettings;

  @override
  Future<void> saveSettings(ReaderSettings settings) async {
    storedSettings = settings;
  }

  @override
  Future<List<BookItem>> loadBooks() async => const [];

  @override
  Future<List<BookSource>> loadBookSources() async => const [];

  @override
  Future<List<String>> loadParentGroups() async => const [];
}

class _StubAppUpdateService extends AppUpdateService {
  _StubAppUpdateService(this.fakeResult);

  final UpdateCheckResult fakeResult;
  int checks = 0;

  @override
  Future<InstalledAppInfo> getInstalledAppInfo() async => fakeResult.currentInfo;

  @override
  Future<UpdateCheckResult> checkForUpdates({
    RequestToken? token,
    bool includePrereleases = false,
  }) async {
    checks++;
    return fakeResult;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('AppVersion semantic version parsing & comparison', () {
    test('compares semver, prereleases, and build numbers accurately', () {
      final v142b9 = AppVersion.tryParse('1.4.2+9')!;
      final v142Tag = AppVersion.tryParse('v1.4.2')!;
      final v142b10 = AppVersion.tryParse('v1.4.2+10')!;
      final v143 = AppVersion.tryParse('v1.4.3')!;
      final v150Beta1 = AppVersion.tryParse('v1.5.0-beta.1')!;
      final v150Beta2 = AppVersion.tryParse('v1.5.0-beta.2')!;
      final v150 = AppVersion.tryParse('v1.5.0')!;

      // Tag without +build does not falsely trigger update over 1.4.2+9
      expect(v142Tag.isNewerThan(v142b9), isFalse);
      expect(v142b10.isNewerThan(v142b9), isTrue);
      expect(v143.isNewerThan(v142b9), isTrue);
      expect(v150Beta1.isNewerThan(v143), isTrue);
      expect(v150Beta2.isNewerThan(v150Beta1), isTrue);
      expect(v150.isNewerThan(v150Beta2), isTrue);
      expect(v142b9.isNewerThan(v150), isFalse);
    });
  });

  group('Platform & ABI ReleaseAsset matching', () {
    const mixedAssets = [
      ReleaseAsset(
        name: 'LuminaRead-v1.5.0+10-qa132.apk',
        downloadUrl: 'https://example.test/qa.apk',
        sizeBytes: 80000000,
      ),
      ReleaseAsset(
        name: 'LuminaRead-v1.5.0+10-x86_64.apk',
        downloadUrl: 'https://example.test/x86_64.apk',
        sizeBytes: 40000000,
      ),
      ReleaseAsset(
        name: 'LuminaRead-v1.5.0+10.apk',
        downloadUrl: 'https://example.test/universal.apk',
        sizeBytes: 80000000,
      ),
      ReleaseAsset(
        name: 'LuminaRead-v1.5.0+10-arm64-v8a.apk',
        downloadUrl: 'https://example.test/arm64.apk',
        sizeBytes: 36000000,
      ),
      ReleaseAsset(
        name: 'LuminaRead-v1.5.0-windows-x64.exe',
        downloadUrl: 'https://example.test/setup.exe',
        sizeBytes: 25000000,
      ),
      ReleaseAsset(
        name: 'LuminaRead-v1.5.0-macos.dmg',
        downloadUrl: 'https://example.test/app.dmg',
        sizeBytes: 30000000,
      ),
    ];

    test('matches primary ABI on Android and skips QA APK on formal builds', () {
      const arm64Phone = InstalledAppInfo(
        versionName: '1.4.2',
        buildNumber: 9,
        packageName: 'com.luminaread.lumina_read',
        platformName: 'android',
        supportedAbis: ['arm64-v8a', 'armeabi-v7a'],
      );
      final best = AppUpdateService.selectBestAsset(mixedAssets, arm64Phone);
      expect(best?.name, 'LuminaRead-v1.5.0+10-arm64-v8a.apk');

      // When only universal + incompatible x86_64 + QA exist, picks universal
      final universalOnly = AppUpdateService.selectBestAsset(
        mixedAssets.where((a) => !a.name.contains('arm64')).toList(),
        arm64Phone,
      );
      expect(universalOnly?.name, 'LuminaRead-v1.5.0+10.apk');
    });

    test('matches Windows installer and macOS DMG accurately', () {
      const win = InstalledAppInfo(
        versionName: '1.4.2',
        buildNumber: 9,
        packageName: 'com.luminaread.lumina_read',
        platformName: 'windows',
      );
      expect(
        AppUpdateService.selectBestAsset(mixedAssets, win)?.name,
        'LuminaRead-v1.5.0-windows-x64.exe',
      );

      const mac = InstalledAppInfo(
        versionName: '1.4.2',
        buildNumber: 9,
        packageName: 'com.luminaread.lumina_read',
        platformName: 'macos',
      );
      expect(
        AppUpdateService.selectBestAsset(mixedAssets, mac)?.name,
        'LuminaRead-v1.5.0-macos.dmg',
      );
    });
  });

  group('GitHub Release check, SHA-256 verification, and cancellable download', () {
    test('v1.7.3+18 finds the v1.7.4+19 universal release and skips QA packages', () async {
      expect(AppUpdateService.fallbackVersionName, '1.7.4');
      expect(AppUpdateService.fallbackBuildNumber, 19);
      const apk = 'Folilume-v1.7.4+19.apk';
      final service = AppUpdateService(
        appInfoLoader: () async => const InstalledAppInfo(
          versionName: '1.7.3',
          buildNumber: 18,
          packageName: 'com.luminaread.lumina_read',
          platformName: 'android',
          supportedAbis: ['arm64-v8a'],
        ),
        client: MockClient((request) async => http.Response(jsonEncode({
          'tag_name': 'v1.7.4',
          'name': 'Folilume v1.7.4',
          'assets': [
            for (final name in ['Folilume-v1.7.4+19-qa174.apk', apk, 'SHA256SUMS.txt'])
              {
                'name': name,
                'browser_download_url': 'https://github.com/imprprpr/Folilume/releases/download/v1.7.4/${Uri.encodeComponent(name)}',
                'size': 82000000,
              },
          ],
        }), 200)),
      );
      final result = await service.checkForUpdates();
      expect(result.status, UpdateCheckStatus.updateAvailable);
      expect(result.latestRelease?.matchedAsset?.name, apk);
      expect(result.latestRelease?.version.displayLabel, 'v1.7.4+19');
    });

    test('v1.7.2 finds the v1.7.3 universal release and ignores QA packages', () async {
      const apk = 'Folilume-v1.7.3+18.apk';
      final service = AppUpdateService(
        appInfoLoader: () async => const InstalledAppInfo(
          versionName: '1.7.2',
          buildNumber: 17,
          packageName: 'com.luminaread.lumina_read',
          platformName: 'android',
          supportedAbis: ['arm64-v8a'],
        ),
        client: MockClient((request) async => http.Response(jsonEncode({
          'tag_name': 'v1.7.3',
          'name': 'Folilume v1.7.3',
          'assets': [
            for (final name in ['Folilume-v1.7.3+18-qa173.apk', apk, 'SHA256SUMS.txt'])
              {
                'name': name,
                'browser_download_url': 'https://github.com/imprprpr/Folilume/releases/download/v1.7.3/${Uri.encodeComponent(name)}',
                'size': 80000000,
              },
          ],
        }), 200)),
      );
      final result = await service.checkForUpdates();
      expect(result.status, UpdateCheckStatus.updateAvailable);
      expect(result.latestRelease?.matchedAsset?.name, apk);
      expect(result.latestRelease?.version.displayLabel, 'v1.7.3+18');
    });

    test('v1.7.1 installs can identify the renamed Folilume APK', () async {
      const apk = 'Folilume-v1.7.2+17.apk';
      final service = AppUpdateService(
        appInfoLoader: () async => const InstalledAppInfo(
          versionName: '1.7.1',
          buildNumber: 16,
          packageName: 'com.luminaread.lumina_read',
          platformName: 'android',
          supportedAbis: ['arm64-v8a'],
        ),
        client: MockClient((request) async {
          expect(
            request.url.toString(),
            'https://api.github.com/repos/imprprpr/Folilume/releases/latest',
          );
          return http.Response(jsonEncode({
            'tag_name': 'v1.7.2',
            'name': 'Folilume v1.7.2',
            'assets': [
              for (final name in ['Folilume-v1.7.2+17-qa132.apk', apk])
                {
                  'name': name,
                  'browser_download_url': 'https://example.test/$name',
                  'size': 80000000,
                },
            ],
          }), 200);
        }),
      );
      final result = await service.checkForUpdates();
      expect(result.status, UpdateCheckStatus.updateAvailable);
      expect(result.latestRelease?.matchedAsset?.name, apk);
      expect(result.latestRelease?.version.displayLabel, 'v1.7.2+17');
    });

    test(
      'checks GitHub latest release, resolves SHA256SUMS, verifies download, aborts on bad hash, and handles 404/403/cancel',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final apkBytes = utf8.encode('FAKE_SIGNED_APK_PAYLOAD_150' * 128);
          final validSha256 = sha256.convert(apkBytes).toString();
          var apiMode = 'newer';

          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));
          final base = 'http://127.0.0.1:${server.port}';

          server.listen((HttpRequest req) async {
            if (req.uri.path == '/repos/imprprpr/Folilume/releases/latest') {
              if (apiMode == '404') {
                req.response
                  ..statusCode = 404
                  ..write('{"message":"Not Found"}');
                await req.response.close();
                return;
              }
              if (apiMode == '403') {
                req.response
                  ..statusCode = 403
                  ..write('{"message":"API rate limit exceeded"}');
                await req.response.close();
                return;
              }
              final tag = apiMode == 'same' ? 'v1.4.2' : 'v1.5.0';
              final apkName = apiMode == 'same'
                  ? 'LuminaRead-v1.4.2+9.apk'
                  : 'LuminaRead-v1.5.0+10.apk';
              req.response
                ..statusCode = 200
                ..headers.contentType = ContentType.json
                ..write(
                  jsonEncode({
                    'tag_name': tag,
                    'name': 'Lumina Read $tag',
                    'body': '新增跨模式精准定位与性能优化',
                    'html_url': 'https://github.com/imprprpr/Folilume/releases/tag/$tag',
                    'published_at': '2026-12-26T10:00:00Z',
                    'prerelease': false,
                    'assets': [
                      {
                        'name': apkName,
                        'browser_download_url': '$base/dl/$apkName',
                        'size': apkBytes.length,
                        'content_type': 'application/vnd.android.package-archive',
                      },
                      {
                        'name': 'SHA256SUMS.txt',
                        'browser_download_url': '$base/dl/SHA256SUMS.txt',
                        'size': 100,
                      },
                    ],
                  }),
                );
              await req.response.close();
              return;
            }
            if (req.uri.path == '/dl/SHA256SUMS.txt') {
              req.response
                ..statusCode = 200
                ..write('$validSha256  LuminaRead-v1.5.0+10.apk\n');
              await req.response.close();
              return;
            }
            if (req.uri.path == '/dl/LuminaRead-v1.5.0+10.apk') {
              req.response
                ..statusCode = 200
                ..contentLength = apkBytes.length
                ..add(apkBytes);
              await req.response.close();
              return;
            }
            if (req.uri.path == '/dl/slow.apk') {
              req.response.bufferOutput = false;
              req.response.statusCode = 200;
              req.response.contentLength = apkBytes.length;
              req.response.add(apkBytes.sublist(0, 64));
              await req.response.flush();
              await Future<void>.delayed(const Duration(seconds: 3));
              try {
                req.response.add(apkBytes.sublist(64));
                await req.response.close();
              } catch (_) {}
              return;
            }
            req.response.statusCode = 404;
            await req.response.close();
          });

          final tmpDir = Directory.systemTemp.createTempSync('lumina_upd_test_');
          addTearDown(() => tmpDir.deleteSync(recursive: true));

          final svc = AppUpdateService(
            apiBaseUrl: base,
            appInfoLoader: () async => const InstalledAppInfo(
              versionName: '1.4.2',
              buildNumber: 9,
              packageName: 'com.luminaread.lumina_read',
              platformName: 'android',
              supportedAbis: ['arm64-v8a'],
            ),
            tempDirLoader: () async => tmpDir,
          );

          // 1. Newer release detected + companion SHA256SUMS resolved
          final newer = await svc.checkForUpdates();
          expect(newer.status, UpdateCheckStatus.updateAvailable);
          expect(newer.latestRelease?.version.displayLabel, 'v1.5.0+10');
          expect(newer.latestRelease?.matchedAsset?.name, 'LuminaRead-v1.5.0+10.apk');
          expect(newer.latestRelease?.expectedSha256, validSha256);

          // 2. Download succeeds with progress and SHA-256 verification
          var lastReceived = 0;
          final downloaded = await svc.downloadAsset(
            asset: newer.latestRelease!.matchedAsset!,
            expectedSha256: validSha256,
            onProgress: (p) => lastReceived = p.receivedBytes,
          );
          expect(await downloaded.exists(), isTrue);
          expect(lastReceived, apkBytes.length);

          // 3. Tampered SHA-256 fails safely and leaves no .part file
          await expectLater(
            svc.downloadAsset(
              asset: newer.latestRelease!.matchedAsset!,
              expectedSha256: '0' * 64,
            ),
            throwsA(
              isA<Exception>().having(
                (e) => e.toString(),
                'msg',
                contains('SHA-256'),
              ),
            ),
          );
          expect(File('${downloaded.path}.part').existsSync(), isFalse);

          // 4. Cancellable streaming download aborts promptly
          final cancelToken = RequestToken(timeout: const Duration(seconds: 10));
          final swCancel = Stopwatch()..start();
          final slowFuture = svc.downloadAsset(
            asset: ReleaseAsset(
              name: 'slow.apk',
              downloadUrl: '$base/dl/slow.apk',
              sizeBytes: apkBytes.length,
            ),
            token: cancelToken,
            onProgress: (_) => cancelToken.cancel(reason: 'user_cancelled'),
          );
          await expectLater(
            slowFuture,
            throwsA(isA<RequestCancelledException>()),
          );
          swCancel.stop();
          expect(swCancel.elapsedMilliseconds, lessThan(1000));

          // 5. Same version -> upToDate
          apiMode = 'same';
          final same = await svc.checkForUpdates();
          expect(same.status, UpdateCheckStatus.upToDate);

          // 6. No releases yet (HTTP 404) -> noReleaseYet
          apiMode = '404';
          final noRel = await svc.checkForUpdates();
          expect(noRel.status, UpdateCheckStatus.noReleaseYet);

          // 7. Rate limit (HTTP 403) -> rateLimited
          apiMode = '403';
          final limited = await svc.checkForUpdates();
          expect(limited.status, UpdateCheckStatus.rateLimited);
        }, _DirectHttpOverrides());
      },
    );
  });

  test('H09 app update checks honor persisted and live offline mode', () async {
    final store = _InMemoryUpdateSettingsStore();
    await store.saveOfflineModeOnly(true);
    final service = _StubAppUpdateService(
      UpdateCheckResult(
        status: UpdateCheckStatus.upToDate,
        currentInfo: const InstalledAppInfo(
          versionName: '1.7.1',
          buildNumber: 16,
          packageName: 'com.luminaread.lumina_read',
          platformName: 'android',
          supportedAbis: ['arm64-v8a'],
        ),
        message: '已是最新版',
        checkedAt: DateTime(2026, 12, 26),
      ),
    );
    final container = ProviderContainer(overrides: [
      libraryStoreProvider.overrideWithValue(store),
      appUpdateServiceProvider.overrideWithValue(service),
    ]);
    addTearDown(container.dispose);
    final notifier = container.read(appUpdateProvider.notifier);
    expect(await notifier.checkForUpdates(silent: true), isNull);
    expect(await notifier.checkForUpdates(), isNull);
    expect(service.checks, 0);
    await container.read(offlineDownloadProvider.notifier).setOfflineModeOnly(false);
    expect((await notifier.checkForUpdates())?.status, UpdateCheckStatus.upToDate);
    expect(service.checks, 1);
  });

  group('AppearanceTab & AppUpdateDialog UI flow', () {
    testWidgets(
      'checking updates opens release dialog and ignoring version persists tag',
      (WidgetTester tester) async {
        final store = _InMemoryUpdateSettingsStore();
        final fakeResult = UpdateCheckResult(
          status: UpdateCheckStatus.updateAvailable,
          currentInfo: const InstalledAppInfo(
            versionName: '1.4.2',
            buildNumber: 9,
            packageName: 'com.luminaread.lumina_read',
            platformName: 'android',
            supportedAbis: ['arm64-v8a'],
          ),
          latestRelease: AppReleaseInfo(
            tagName: 'v1.5.0',
            name: 'Lumina Read v1.5.0',
            body: '- 支持跨布局精准定位\n- 优化漫画翻页缓存',
            htmlUrl: 'https://github.com/imprprpr/Folilume/releases/tag/v1.5.0',
            publishedAt: DateTime(2026, 12, 26),
            isPrerelease: false,
            version: AppVersion.tryParse('v1.5.0+10')!,
            assets: const [
              ReleaseAsset(
                name: 'LuminaRead-v1.5.0+10.apk',
                downloadUrl: 'https://example.test/LuminaRead-v1.5.0+10.apk',
                sizeBytes: 83886080,
              ),
            ],
            matchedAsset: const ReleaseAsset(
              name: 'LuminaRead-v1.5.0+10.apk',
              downloadUrl: 'https://example.test/LuminaRead-v1.5.0+10.apk',
              sizeBytes: 83886080,
            ),
            expectedSha256: 'a' * 64,
          ),
          message: '发现新版本 v1.5.0+10',
          checkedAt: DateTime(2026, 12, 26),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              libraryStoreProvider.overrideWithValue(store),
              appUpdateServiceProvider.overrideWithValue(
                _StubAppUpdateService(fakeResult),
              ),
            ],
            child: const MaterialApp(home: Scaffold(body: AppearanceTab())),
          ),
        );
        await tester.pumpAndSettle();

        final checkBtn = find.text('检查更新');
        await tester.scrollUntilVisible(checkBtn, 300);
        await tester.ensureVisible(checkBtn);
        await tester.pumpAndSettle();
        await tester.tap(checkBtn);
        await tester.pumpAndSettle();

        final dialogFinder = find.byType(AlertDialog);
        expect(dialogFinder, findsOneWidget);
        expect(
          find.descendant(
            of: dialogFinder,
            matching: find.text('发现新版本 v1.5.0+10'),
          ),
          findsOneWidget,
        );
        expect(find.text('LuminaRead-v1.5.0+10.apk'), findsOneWidget);
        expect(find.text('SHA-256 校验'), findsOneWidget);
        expect(find.text('立即更新'), findsOneWidget);

        await tester.tap(find.text('忽略此版本'));
        await tester.pumpAndSettle();

        expect(find.byType(AlertDialog), findsNothing);
        expect(store.storedSettings.ignoredUpdateTag, 'v1.5.0');
        expect(tester.takeException(), isNull);
      },
    );
  });
}
