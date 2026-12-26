import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/parsers/book_content.dart';
import 'package:lumina_read/core/sources/source_diagnostics.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/features/reader/widgets/chapter_paginator.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/sources/source_cookie_store.dart';
import 'package:lumina_read/core/sources/image_request_headers.dart';
import 'package:lumina_read/core/sources/scoped_network_image.dart';
import 'package:lumina_read/core/update/app_update_service.dart';

void main() {
  test('small viewport', () {
    for (final height in <double>[160, 200, 219, 220, 620]) {
      final pages = ChapterPaginator.paginate(
        chapter: BookChapter(
          index: 0,
          title: 'a',
          blocks: [
            ContentBlock(
              type: ContentBlockType.image,
              imageBytes: Uint8List(3),
              caption: '测试图片',
              imageWidth: 800,
              imageHeight: 480,
            ),
          ],
        ),
        maxWidth: 360,
        maxHeight: height,
        fontSize: 18,
        lineHeight: 1.8,
        useSerifFont: false,
        textDirection: TextDirection.ltr,
      );
      expect(pages.single.blocks.single.caption, '测试图片');
      expect(
        ChapterPaginator.inlineHeight(pages.single.blocks.single, 360, height) +
            74,
        lessThanOrEqualTo(height),
      );
    }
  });
  test('queue deadline', () async {
    final s = SourceRequestScheduler(perSourceMaxConcurrency: 1);
    final gate = Completer<void>();
    final a = s.run(sourceId: 'a', action: () => gate.future);
    bool done = false;
    final b = s
        .run(
          sourceId: 'a',
          token: RequestToken(timeout: Duration(milliseconds: 40)),
          action: () async {},
        )
        .then(
          (_) => done = false,
          onError: (Object e) => done = e is TimeoutException,
        );
    await Future<void>.delayed(Duration(milliseconds: 180));
    final inTime = done;
    gate.complete();
    await a;
    await b;
    expect(inTime, true);
  });
  test('unrelated background', () async {
    final s = SourceRequestScheduler(perSourceMaxConcurrency: 1);
    final gate = Completer<void>();
    final a = s.run(sourceId: 'a', action: () => gate.future);
    final b = s.run(
      sourceId: 'a',
      priority: RequestPriority.interactive,
      action: () async {},
    );
    bool started = false;
    final c = s.run(
      sourceId: 'c',
      action: () async {
        started = true;
      },
    );
    await Future<void>.delayed(Duration(milliseconds: 80));
    final ok = started;
    final stats = s.stats;
    gate.complete();
    await a;
    await b;
    await c;
    expect(
      ok,
      true,
      reason: 'active=${stats.activeGlobal} queue=${stats.queuedCount}',
    );
  });
  test('session key', () {
    const src = BookSource(
      id: 'a',
      name: 'a',
      description: '',
      type: BookSourceType.customJson,
      baseUrl: 'https://example.test',
      searchUrlTemplate: 'https://example.test?q={query}',
    );
    var changes = 0;
    final jar = SourceCookieStore(onSessionChanged: (_) => changes++);
    ScopedNetworkImage key(int i) {
      jar.saveFromSetCookieHeaders('a', Uri.parse(src.baseUrl), [
        'sid=$i; Path=/',
      ]);
      return ScopedNetworkImage.fromResolved(
        ImageRequestHeaders.resolve(
          imageUrl: 'https://example.test/x',
          source: src,
          cookieStore: jar,
        ),
      );
    }

    final a = key(1), b = key(2);
    expect(a.headers!['Cookie'], isNot(b.headers!['Cookie']));
    expect(a, isNot(b));
    expect(key(2), b);
    expect(changes, 2);
  });
  test(
    'reject empty files and mismatched streams without content length',
    () async {
      final dir = await Directory.systemTemp.createTemp('lum144');
      addTearDown(() => dir.delete(recursive: true));
      for (final size in [0, 2, 4, 3]) {
        final svc = AppUpdateService(
          client: MockClient.streaming(
            (_, _) async => http.StreamedResponse(
              Stream.value(List.filled(size == 0 ? 0 : 3, 42)),
              200,
            ),
          ),
          tempDirLoader: () async => dir,
        );
        final result = svc.downloadAsset(
          asset: ReleaseAsset(
            name: 'app.apk',
            downloadUrl: 'https://example.test/app.apk',
            sizeBytes: size,
          ),
        );
        if (size == 3) {
          expect(await (await result).length(), 3);
        } else {
          await expectLater(result, throwsException);
          expect(Directory('${dir.path}/updates').listSync(), isEmpty);
        }
      }
    },
  );

  test('size mismatch', () async {
    final dir = await Directory.systemTemp.createTemp('lumprobe');
    addTearDown(() => dir.delete(recursive: true));
    final svc = AppUpdateService(
      client: MockClient((_) async => http.Response('abc', 200)),
      tempDirLoader: () async => dir,
    );
    await expectLater(
      svc.downloadAsset(
        asset: const ReleaseAsset(
          name: 'test.apk',
          downloadUrl: 'https://example.test/test.apk',
          sizeBytes: 1000,
        ),
      ),
      throwsA(predicate((e) => e.toString().contains('大小'))),
    );
  });
  test('unambiguous checksums only', () {
    final digest = 'c' * 64;
    final parse = AppUpdateService.extractSha256FromText;
    expect(parse('$digest *app.apk', 'app.apk'), digest);
    expect(parse('$digest  qa-app.apk', 'app.apk'), isNull);
    expect(parse(digest, 'app.apk'), digest);
    expect(parse('SHA-256: $digest', 'app.apk', allowUnnamed: false), isNull);
    expect(parse('$digest  app.apk\n${"d" * 64}  app.apk', 'app.apk'), isNull);
  });
  test('hash asset name', () {
    final a = 'a' * 64, b = 'b' * 64;
    expect(
      AppUpdateService.extractSha256FromText(
        '$a  qa-app.apk\n$b  app.apk',
        'app.apk',
      ),
      b,
    );
  });

  test('deadline before headers cancels pending transport', () async {
    final dir = await Directory.systemTemp.createTemp('lum144');
    addTearDown(() => dir.delete(recursive: true));
    final headers = Completer<http.Response>();
    final svc = AppUpdateService(
      client: MockClient((_) => headers.future),
      tempDirLoader: () async => dir,
    );
    try {
      await expectLater(
        svc.downloadAsset(
          asset: const ReleaseAsset(
            name: 'app.apk',
            downloadUrl: 'https://example.test/app.apk',
            sizeBytes: 3,
          ),
          token: RequestToken(timeout: const Duration(milliseconds: 100)),
        ),
        throwsA(isA<TimeoutException>()),
      ).timeout(const Duration(seconds: 2));
      expect(Directory('${dir.path}/updates').listSync(), isEmpty);
    } finally {
      headers.complete(http.Response('abc', 200));
    }
  });

  test('deadline after headers', () async {
    final dir = await Directory.systemTemp.createTemp('lumprobe');
    addTearDown(() => dir.delete(recursive: true));
    final gate = Completer<void>();
    final svc = AppUpdateService(
      client: MockClient.streaming(
        (_, _) async => http.StreamedResponse(
          gate.future.then((_) => [1, 2, 3]).asStream(),
          200,
        ),
      ),
      tempDirLoader: () async => dir,
    );
    final f = svc.downloadAsset(
      asset: const ReleaseAsset(
        name: 'test.apk',
        downloadUrl: 'https://example.test/test.apk',
        sizeBytes: 3,
      ),
      token: RequestToken(timeout: Duration(milliseconds: 60)),
    );
    try {
      await expectLater(
        f,
        throwsA(isA<TimeoutException>()),
      ).timeout(const Duration(seconds: 2));
      expect(Directory('${dir.path}/updates').listSync(), isEmpty);
    } finally {
      gate.complete();
    }
  });
  test('report path', () async {
    const src = BookSource(
      id: 'a',
      name: 'sample',
      description: '',
      type: BookSourceType.legadoJs,
      baseUrl: 'https://example.test/token/synthetic_private_value',
      searchUrlTemplate: 'https://example.test?q={query}',
    );
    final svc = SourceDiagnosticsService(
      bookSourceService: BookSourceService(),
      cookieStore: SourceCookieStore(),
      isAndroidProvider: () => false,
    );
    final report = await svc.diagnose(src);
    expect(report.toSanitizedLog().contains('synthetic_private_value'), false);
  });
}
