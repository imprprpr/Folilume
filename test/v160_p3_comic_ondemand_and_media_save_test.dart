import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/parsers/comic_parser.dart';
import 'package:lumina_read/core/platform/media_save_service.dart';
import 'package:lumina_read/core/sources/image_request_headers.dart';
import 'package:lumina_read/core/storage/media_cache_budget.dart';
import 'package:path/path.dart' as p;

import 'benchmarks/v160_synthetic_corpus.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'P3 on-demand CBZ respects byte LRU budget, evicts distant pages, isolates corrupt single page, and reloads cleanly',
    () async {
      final root = await Directory.systemTemp.createTemp('lumina_p3_cbz_');
      try {
        // Build a 11-page CBZ where page index 5 is corrupted bytes.
        final cbzPath = p.join(root.path, 'mixed_corrupt.cbz');
        final out = OutputFileStream(cbzPath);
        final enc = ZipEncoder()..startEncode(out);
        for (var i = 0; i < 11; i++) {
          final bytes = i == 5
              ? utf8.encode('NOT_AN_IMAGE_CORRUPT_DATA')
              : V160SyntheticCorpus.buildHighEntropyJpeg(
                  seed: 900 + i,
                  targetBytes: 24 * 1024,
                );
          enc.add(
            ArchiveFile.noCompress(
              'ch01/page_${(i + 1).toString().padLeft(2, '0')}.jpg',
              bytes.length,
              bytes,
            ),
          );
        }
        enc.endEncode();
        await out.close();

        // Cap compressed cache to ~60 KB (~2 pages of 24 KB each).
        final comic = await ComicArchiveBook.parseFile(
          cbzPath,
          fallbackTitle: 'Mixed Comic',
          maxCompressedBytes: 60 * 1024,
        );
        expect(comic.pageCount, 11);
        expect(comic.cachedPageCount, 0);

        // Reading page 0, 1, 2, 3 stays within byte budget (~2 pages).
        for (final idx in [0, 1, 2, 3]) {
          final data = comic.pageBytes(idx);
          expect(data, isNotNull);
        }
        expect(comic.cachedCompressedBytes, lessThanOrEqualTo(60 * 1024));

        // Corrupted page 5 returns null with error message, does NOT break page 6 or page 10.
        expect(comic.pageBytes(5), isNull);
        expect(comic.pageError(5), isNotNull);
        expect(comic.pageBytes(6), isNotNull);
        expect(comic.pageBytes(10), isNotNull);

        // Evict distant pages around page 10, then reload page 0 cleanly.
        comic.evictDistantPages(10, radius: 1);
        expect(comic.cachedPageCount, lessThanOrEqualTo(2));
        expect(comic.pageBytes(0), isNotNull);

        await comic.dispose();
        expect(comic.isDisposed, isTrue);
        expect(comic.cachedPageCount, 0);
      } finally {
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
  );

  test(
    'P3 rejects Zip-Slip traversal paths, computes viewport decode width, and cleans orphaned comic temp dirs',
    () async {
      expect(MediaCacheBudget.isSafeArchiveEntryPath('ch01/001.jpg'), isTrue);
      expect(
        MediaCacheBudget.isSafeArchiveEntryPath('../escape/001.jpg'),
        isFalse,
      );
      expect(MediaCacheBudget.isSafeArchiveEntryPath('/etc/passwd.jpg'), isFalse);
      expect(
        MediaCacheBudget.isSafeArchiveEntryPath('C:\\windows\\001.jpg'),
        isFalse,
      );

      final budget = MediaCacheBudget.instance;
      expect(
        budget.computeTargetDecodeWidth(
          viewportWidth: 400,
          devicePixelRatio: 3,
          isDoublePage: false,
        ),
        1200,
      );
      expect(
        budget.computeTargetDecodeWidth(
          viewportWidth: 400,
          devicePixelRatio: 3,
          isDoublePage: true,
        ),
        624,
      );
      expect(
        budget.computeTargetDecodeWidth(
          viewportWidth: 400,
          devicePixelRatio: 3,
          isDoublePage: false,
          isAnimated: true,
        ),
        isNull,
      );

      // Orphan temp directory cleanup
      final fakeTmp = await Directory.systemTemp.createTemp('lumina_p3_tmp_');
      try {
        final orphan = await Directory(
          p.join(fakeTmp.path, 'lumina_comic_stale123'),
        ).create();
        await File(p.join(orphan.path, 'p1.jpg')).writeAsBytes([1, 2, 3, 4]);
        final reclaimed = await budget.cleanupOrphanedComicTempDirs(
          tempRoot: fakeTmp,
        );
        expect(reclaimed, 4);
        expect(await orphan.exists(), isFalse);
      } finally {
        if (await fakeTmp.exists()) await fakeTmp.delete(recursive: true);
      }
    },
  );

  test(
    'P3 MediaSaveService saves single/batch comic images and downloads online manga images with scoped headers',
    () async {
      final root = await Directory.systemTemp.createTemp('lumina_p3_save_');
      HttpServer? server;
      try {
        final outDir = Directory(p.join(root.path, 'saved'));
        final service = MediaSaveService(
          fallbackDirectoryResolver: () async => outDir,
        );

        // Filename sanitization & MIME detection
        expect(
          MediaSaveService.sanitizeFileName('第1话: 危险/名称?.png', extension: 'png'),
          '第1话_危险_名称.png',
        );
        expect(MediaSaveService.mimeTypeForExtension('webp'), 'image/webp');
        expect(MediaSaveService.mimeTypeForExtension('gif'), 'image/gif');

        // Single image save + duplicate collision handling
        final png = V160SyntheticCorpus.buildValidPng();
        final r1 = await service.saveImageBytes(
          bytes: png,
          suggestedName: 'cover_art',
        );
        expect(r1.saved, isTrue);
        expect(r1.savedPath, isNotNull);
        expect(await File(r1.savedPath!).exists(), isTrue);

        final r2 = await service.saveImageBytes(
          bytes: png,
          suggestedName: 'cover_art',
        );
        expect(r2.saved, isTrue);
        expect(r2.savedPath, isNot(r1.savedPath));

        // Batch comic save
        final batchDir = Directory(p.join(root.path, 'batch'));
        final batchRes = await service.saveComicPages(
          pageCount: 3,
          loadPageBytes: (i) async => png,
          bookTitle: '测试漫画',
          overrideDirectory: batchDir,
        );
        expect(batchRes.savedCount, 3);
        expect(batchRes.failedCount, 0);

        // Online image download with scoped headers + non-image rejection
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        String? receivedReferer;
        String? receivedCookie;
        server.listen((req) async {
          receivedReferer = req.headers.value('referer');
          receivedCookie = req.headers.value('cookie');
          if (req.uri.path == '/valid.png') {
            req.response.statusCode = 200;
            req.response.add(png);
          } else {
            req.response.statusCode = 200;
            req.response.write('<html>not an image</html>');
          }
          await req.response.close();
        });

        final validUrl = 'http://127.0.0.1:${server.port}/valid.png';
        final validReq = ResolvedImageRequest(
          url: validUrl,
          headers: const {
            'Referer': 'https://manga.example.invalid/ch1',
            'Cookie': 'sid=scoped_only',
          },
          cacheScope: 'src1|rev0',
        );
        final onlineRes = await service.downloadAndSaveOnlineImage(
          request: validReq,
          suggestedName: 'online_p1',
        );
        expect(onlineRes.saved, isTrue);
        expect(receivedReferer, 'https://manga.example.invalid/ch1');
        expect(receivedCookie, 'sid=scoped_only');

        final badReq = ResolvedImageRequest(
          url: 'http://127.0.0.1:${server.port}/html',
          headers: const {},
          cacheScope: 'src1|rev0',
        );
        final badRes = await service.downloadAndSaveOnlineImage(
          request: badReq,
          suggestedName: 'bad_p1',
        );
        expect(badRes.saved, isFalse);
      } finally {
        await server?.close(force: true);
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
  );
}
