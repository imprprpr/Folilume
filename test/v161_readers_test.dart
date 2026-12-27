import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumina_read/core/platform/media_save_service.dart';
import 'package:lumina_read/core/sources/image_request_headers.dart';

import 'package:flutter/foundation.dart' show debugPrint;

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/parsers/comic_parser.dart';
import 'package:lumina_read/core/parsers/lazy_reflowable_book.dart';
import 'package:lumina_read/core/parsers/txt_fb2_parser.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/media_cache_budget.dart';
import 'package:lumina_read/core/storage/storage_manager_service.dart';
import 'package:path/path.dart' as p;

import 'benchmarks/v160_synthetic_corpus.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('lr161_reader');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  for (final separator in ['\r', '\r\n', '\n']) {
    test(
      'old TXT heading and block boundaries with ${separator.codeUnits}',
      () async {
        for (final count in [179, 180, 200]) {
          final text = [
            '第一章 开始',
            for (int i = 0; i < count; i++) '正文$i 👋🏽',
          ].join(separator);
          final f = File(p.join(root.path, 'qa.txt'))..writeAsStringSync(text);
          final old = TxtParser.parse(f.readAsBytesSync(), fallbackTitle: 'x');
          final book = await LazyReflowableBook.openFile(
            path: f.path,
            format: BookFormat.txt,
            fallbackTitle: 'x',
          );
          expect(book.chapterCount, old.chapters.length);
          for (final chapter in old.chapters) {
            final loaded = await book.loadChapter(chapter.index);
            expect(loaded.title, chapter.title);
            expect(
              loaded.blocks.map((b) => (b.type, b.text)),
              chapter.blocks.map((b) => (b.type, b.text)),
            );
          }
          await book.close();
        }
      },
    );
  }
  test('CR-only TXT preserves subsequent chapter offsets', () async {
    final f = File(p.join(root.path, 'x.txt'))
      ..writeAsStringSync('第一章 开始\r正文一\r第二章 继续\r正文二');
    final b = await LazyReflowableBook.openFile(
      path: f.path,
      format: BookFormat.txt,
      fallbackTitle: 'x',
    );
    expect(b.chapterCount, 2);
    expect((await b.loadChapter(1)).blocks.last.text, '正文二');
    await b.close();
  });
  test('TAR and TGZ reread after eviction and disk cap failure', () async {
    final archive = Archive();
    final png = V160SyntheticCorpus.buildValidPng();
    for (var i = 0; i < 3; i++) {
      archive.addFile(ArchiveFile('img/$i.png', png.length + 1, [...png, i]));
    }
    final tar = TarEncoder().encode(archive);
    final f = File(p.join(root.path, 'qa.cbt'));
    for (final bytes in [tar, GZipEncoder().encode(tar)]) {
      f.writeAsBytesSync(bytes);
      final b = await ComicArchiveBook.parseFile(
        f.path,
        fallbackTitle: 'x',
        maxCompressedBytes: png.length + 1,
      );
      try {
        expect(b.pageCount, 3);
        for (final i in [2, 0, 1, 2]) {
          expect(b.pageBytes(i), [...png, i]);
        }
      } finally {
        await b.dispose();
      }
    }
    final budget = MediaCacheBudget.instance;
    final limit = budget.maxDiskCacheBytes;
    try {
      budget.maxDiskCacheBytes = 100;
      await expectLater(
        ComicArchiveBook.parseFile(f.path, fallbackTitle: 'x'),
        throwsA(anything),
      );
    } finally {
      budget.maxDiskCacheBytes = limit;
    }
  });
  test('cleanup never touches active imports, extracts or undo log', () async {
    final st = LibraryStore(directory: root);
    await st.vaultDirectory();
    final dirs = [
      for (final name in [
        '.import-test',
        '.restore-test',
        '.restore-undo',
        'lumina_comic_test',
      ])
        Directory(p.join(root.path, name))..createSync(),
    ];
    for (final d in dirs) {
      File(p.join(d.path, 'active')).writeAsStringSync('123');
    }
    final mgr = StorageManagerService(st, tempDirectoryOverride: root);
    for (final d in dirs) {
      MediaCacheBudget.track(d);
    }
    try {
      await mgr.executeCleanup({CacheCleanupTarget.comicTempDirs});
      for (final d in dirs) {
        expect(d.existsSync(), true);
      }
    } finally {
      for (final d in dirs) {
        MediaCacheBudget.release(d);
      }
    }
  });
  test('oversized online response is stopped before writing to disk', () async {
    for (final declared in [true, false]) {
      final chunk = List<int>.filled(1024 * 1024, 0);
      final client = MockClient.streaming(
        (req, body) async => http.StreamedResponse(
          Stream.fromIterable(List.filled(33, chunk)),
          200,
          contentLength: declared ? 33 * 1024 * 1024 : null,
        ),
      );
      final result = await MediaSaveService(httpClient: client)
          .downloadAndSaveOnlineImage(
            request: const ResolvedImageRequest(
              url: 'https://example.invalid/page',
              headers: {},
              cacheScope: 'test',
            ),
            suggestedName: 'large',
            overrideDirectory: root,
          );
      expect(result.saved, false);
      expect(result.message, contains('32 MB'));
      expect(root.listSync(), isEmpty);
      client.close();
    }
  });
  test('full CBZ sweep, eviction, reread and memory observations', () async {
    final full = Platform.environment['LUMINA_BENCH_FULL_300MB'] == '1';
    final info = await V160SyntheticCorpus.generateLargeCbz(
      root,
      totalMegabytes: full ? 300 : 4,
      pageCount: 301,
    );
    final book = await ComicArchiveBook.parseFile(
      info.path,
      fallbackTitle: 'cbz',
    );
    final first = book.pageBytes(0)!;
    for (int i = 0; i < 301; i++) {
      expect(book.pageBytes(i), isNotNull);
      book.evictDistantPages(i, radius: 0);
      expect(book.cachedPageCount, 1);
      if (full && i % 100 == 0) {
        debugPrint(
          'sweep $i rss=${ProcessInfo.currentRss ~/ 1048576} cache=${book.cachedCompressedBytes}',
        );
      }
    }
    expect(book.pageBytes(0), first);
    await book.dispose();
    if (full) {
      await Future<void>.delayed(const Duration(seconds: 2));
      debugPrint('closed+2s rss=${ProcessInfo.currentRss ~/ 1048576}');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
