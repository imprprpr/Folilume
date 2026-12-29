import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/parsers/epub_parser.dart';
import 'package:lumina_read/core/sources/adapters/book_payload_validator.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

final Uint8List _valid1x1Png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

Uint8List _zipOf(Map<String, List<int>> files) {
  final archive = Archive();
  files.forEach((name, data) {
    archive.addFile(ArchiveFile(name, data.length, data));
  });
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Uint8List _validEpub({
  String title = 'Synthetic Valid Book',
  String opfPath = 'OEBPS/content.opf',
  String chapterRelHref = 'ch1.xhtml',
  String chapterZipPath = 'OEBPS/ch1.xhtml',
}) => _zipOf({
  'mimetype': utf8.encode('application/epub+zip'),
  'META-INF/container.xml': utf8.encode(
    '<?xml version="1.0" encoding="UTF-8"?>'
    '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
    '<rootfiles><rootfile full-path="$opfPath" '
    'media-type="application/oebps-package+xml"/></rootfiles></container>',
  ),
  opfPath: utf8.encode(
    '<?xml version="1.0" encoding="UTF-8"?>'
    '<package xmlns="http://www.idpf.org/2007/opf" version="3.0">'
    '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
    '<dc:title>$title</dc:title><dc:creator>QA Author</dc:creator></metadata>'
    '<manifest><item id="c1" href="$chapterRelHref" media-type="application/xhtml+xml"/></manifest>'
    '<spine><itemref idref="c1"/></spine></package>',
  ),
  chapterZipPath: utf8.encode(
    '<?xml version="1.0" encoding="UTF-8"?>'
    '<html xmlns="http://www.w3.org/1999/xhtml">'
    '<body><h1>Chapter 1</h1><p>Valid readable EPUB body content.</p></body></html>',
  ),
});

Uint8List _validDocx() => _zipOf({
  '[Content_Types].xml': utf8.encode(
    '<?xml version="1.0" encoding="UTF-8"?>'
    '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
    '<Default Extension="xml" ContentType="application/xml"/></Types>',
  ),
  'word/document.xml': utf8.encode(
    '<?xml version="1.0" encoding="UTF-8"?>'
    '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
    '<w:body><w:p><w:r><w:t>Hello DOCX</w:t></w:r></w:p></w:body></w:document>',
  ),
});

Uint8List _validTarSingleFile(String name, List<int> content) {
  final header = Uint8List(512);
  void writeAscii(int offset, String s) {
    final b = utf8.encode(s);
    for (var i = 0; i < b.length; i++) {
      header[offset + i] = b[i];
    }
  }

  writeAscii(0, name);
  writeAscii(100, '0000644\x00');
  writeAscii(108, '0000000\x00');
  writeAscii(116, '0000000\x00');
  writeAscii(124, '${content.length.toRadixString(8).padLeft(11, '0')}\x00');
  writeAscii(136, '00000000000\x00');
  for (var i = 148; i < 156; i++) {
    header[i] = 0x20;
  }
  header[156] = 0x30; // regular file '0'
  writeAscii(257, 'ustar\x00');
  writeAscii(263, '00');

  var sum = 0;
  for (var i = 0; i < 512; i++) {
    sum += header[i];
  }
  final checksumStr = '${sum.toRadixString(8).padLeft(6, '0')}\x00 ';
  writeAscii(148, checksumStr);

  final paddedLen = ((content.length + 511) ~/ 512) * 512;
  final out = Uint8List(512 + paddedLen + 1024);
  out.setRange(0, 512, header);
  out.setRange(512, 512 + content.length, content);
  return out;
}

BookSource _opdsSource({String id = 'opds_c'}) => BookSource(
  id: id,
  name: 'Synthetic OPDS C',
  description: '',
  type: BookSourceType.opds,
  baseUrl: 'https://books.invalid',
  searchUrlTemplate: 'https://books.invalid/search?q={query}',
);

BookSource _zlibSource({String id = 'zlib_c'}) => BookSource(
  id: id,
  name: 'Synthetic ZLib C',
  description: '',
  type: BookSourceType.customJson,
  baseUrl: 'https://books.invalid',
  searchUrlTemplate: '/eapi/book/search',
  cookieHeader: 'remix_userid=1; remix_userkey=ok',
  ruleJson: '{"engine":"zlibrary"}',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('Round 2 · C · Strict EPUB/DOCX/CBZ/CBT & HTTP 206 validation', () {
    test(
      'rejects fake EPUB ZIP containing only login.html, only mimetype, missing OPF, broken spine, bad mimetype, and corrupted CRC; accepts valid multi-dir EPUB',
      () async {
        // 1. Exact review counterexample: ZIP containing only login.html
        final fakeHtmlZip = _zipOf({
          'login.html': utf8.encode('<html><body>Please sign in</body></html>'),
        });
        expect(
          () => BookPayloadValidator.validate(
            bytes: fakeHtmlZip,
            statusCode: 200,
            contentType: 'application/epub+zip',
            expectedExtension: 'epub',
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );

        // 2. ZIP containing only mimetype
        final onlyMimetype = _zipOf({
          'mimetype': utf8.encode('application/epub+zip'),
        });
        expect(
          () => BookPayloadValidator.validate(
            bytes: onlyMimetype,
            statusCode: 200,
            contentType: 'application/epub+zip',
            expectedExtension: 'epub',
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );

        // 3. Tampered mimetype
        final badMimetype = _zipOf({
          'mimetype': utf8.encode('text/html'),
          'META-INF/container.xml': utf8.encode(
            '<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>',
          ),
          'OEBPS/content.opf': utf8.encode(
            '<package><manifest><item id="c1" href="c1.xhtml"/></manifest>'
            '<spine><itemref idref="c1"/></spine></package>',
          ),
          'OEBPS/c1.xhtml': utf8.encode('<html><body>Hi</body></html>'),
        });
        expect(
          () => BookPayloadValidator.validate(
            bytes: badMimetype,
            statusCode: 200,
            expectedExtension: 'epub',
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );

        // 4. container.xml pointing to missing OPF
        final missingOpf = _zipOf({
          'mimetype': utf8.encode('application/epub+zip'),
          'META-INF/container.xml': utf8.encode(
            '<container><rootfiles><rootfile full-path="OEBPS/missing.opf"/></rootfiles></container>',
          ),
        });
        expect(
          () => BookPayloadValidator.validate(
            bytes: missingOpf,
            statusCode: 200,
            expectedExtension: 'epub',
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );

        // 5. OPF with spine pointing to missing chapter file
        final brokenSpine = _zipOf({
          'mimetype': utf8.encode('application/epub+zip'),
          'META-INF/container.xml': utf8.encode(
            '<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>',
          ),
          'OEBPS/content.opf': utf8.encode(
            '<package><manifest><item id="c1" href="missing.xhtml"/></manifest>'
            '<spine><itemref idref="c1"/></spine></package>',
          ),
        });
        expect(
          () => BookPayloadValidator.validate(
            bytes: brokenSpine,
            statusCode: 200,
            expectedExtension: 'epub',
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );

        // 6. Corrupted ZIP bytes (single-bit flip inside compressed payload)
        final corrupt = Uint8List.fromList(_validEpub());
        corrupt[corrupt.length ~/ 2] ^= 0xFF;
        expect(
          () => BookPayloadValidator.validate(
            bytes: corrupt,
            statusCode: 200,
            expectedExtension: 'epub',
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );

        // 7. Valid multi-directory EPUB (OPS/package.opf -> text/chapter01.xhtml)
        final multiDir = _validEpub(
          title: 'Multi Directory EPUB',
          opfPath: 'OPS/package.opf',
          chapterRelHref: 'text/chapter01.xhtml',
          chapterZipPath: 'OPS/text/chapter01.xhtml',
        );
        expect(
          () => BookPayloadValidator.validate(
            bytes: multiDir,
            statusCode: 200,
            contentType: 'application/epub+zip',
            expectedExtension: 'epub',
          ),
          returnsNormally,
        );
        // Confirm real EpubParser parses it cleanly too!
        final parsed = EpubParser.parse(multiDir, fallbackTitle: 'Fallback');
        expect(parsed.title, 'Multi Directory EPUB');
        expect(parsed.chapters, isNotEmpty);
      },
    );

    test(
      'rejects HTTP 206 Partial Content and partial Content-Range on both direct and 2-hop downloads, while accepting valid gzip Content-Encoding',
      () async {
        final partialTxt = utf8.encode('Chapter 1: partial fragment only...' * 4);
        final svc = BookSourceService(
          client: MockClient((r) async {
            if (r.url.path == '/partial.txt') {
              return http.Response.bytes(
                partialTxt,
                206,
                headers: {
                  'content-type': 'text/plain; charset=utf-8',
                  'content-length': '${partialTxt.length}',
                  'content-range': 'bytes 0-${partialTxt.length - 1}/10000',
                },
              );
            }
            if (r.url.path == '/eapi/book/7/h7/file') {
              return http.Response(
                jsonEncode({
                  'success': 1,
                  'file': {'downloadLink': 'https://cdn.example.invalid/book7.txt'},
                }),
                200,
                headers: {'content-type': 'application/json'},
              );
            }
            if (r.url.host == 'cdn.example.invalid') {
              return http.Response.bytes(
                partialTxt,
                206,
                headers: {
                  'content-type': 'text/plain',
                  'content-length': '${partialTxt.length}',
                  'content-range': 'bytes 0-${partialTxt.length - 1}/10000',
                },
              );
            }
            if (r.url.path == '/gzip.txt') {
              return http.Response.bytes(
                utf8.encode('Complete decompressed text body ' * 20),
                200,
                headers: {
                  'content-type': 'text/plain; charset=utf-8',
                  'content-encoding': 'gzip',
                  // Wire compressed length is smaller than decompressed body.
                  'content-length': '64',
                },
              );
            }
            return http.Response('not found', 404);
          }),
        );

        await expectLater(
          svc.downloadBytes(
            'https://books.invalid/partial.txt',
            source: _opdsSource(),
            expectedExtension: 'txt',
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );

        await expectLater(
          svc.downloadBytes(
            'https://books.invalid/eapi/book/7/h7/file',
            source: _zlibSource(),
            expectedExtension: 'txt',
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );

        // Partial Content-Range even with HTTP 200 -> rejected!
        expect(
          () => BookPayloadValidator.validate(
            bytes: Uint8List.fromList(partialTxt),
            statusCode: 200,
            contentType: 'text/plain',
            expectedExtension: 'txt',
            contentRange: 'bytes 0-${partialTxt.length - 1}/10000',
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );

        // Uncompressed Content-Length mismatch (truncated) -> rejected!
        expect(
          () => BookPayloadValidator.validate(
            bytes: Uint8List.fromList(partialTxt),
            statusCode: 200,
            contentType: 'text/plain',
            expectedExtension: 'txt',
            declaredContentLength: partialTxt.length + 500,
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );

        // Valid gzip transfer where decoded length differs from wire length -> accepted!
        final gzipBody = await svc.downloadBytes(
          'https://books.invalid/gzip.txt',
          source: _opdsSource(),
          expectedExtension: 'txt',
        );
        expect(utf8.decode(gzipBody), contains('Complete decompressed text'));
      },
    );

    test(
      'strengthens DOCX, CBZ, and CBT structural checks while preserving valid archives',
      () {
        // DOCX missing word/document.xml -> rejected
        final fakeDocx = _zipOf({
          '[Content_Types].xml': utf8.encode('<Types/>'),
        });
        expect(
          () => BookPayloadValidator.validate(
            bytes: fakeDocx,
            statusCode: 200,
            expectedExtension: 'docx',
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );
        // Valid DOCX -> accepted
        expect(
          () => BookPayloadValidator.validate(
            bytes: _validDocx(),
            statusCode: 200,
            expectedExtension: 'docx',
          ),
          returnsNormally,
        );

        // CBZ containing HTML renamed .jpg -> rejected
        final fakeCbz = _zipOf({
          '001.jpg': utf8.encode('<html>not an image</html>'),
        });
        expect(
          () => BookPayloadValidator.validate(
            bytes: fakeCbz,
            statusCode: 200,
            expectedExtension: 'cbz',
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );
        // Valid CBZ -> accepted
        final validCbz = _zipOf({'001.png': _valid1x1Png});
        expect(
          () => BookPayloadValidator.validate(
            bytes: validCbz,
            statusCode: 200,
            expectedExtension: 'cbz',
          ),
          returnsNormally,
        );

        // CBT with 512 bytes of garbage -> rejected
        final garbageCbt = Uint8List.fromList(List<int>.filled(512, 0x41));
        expect(
          () => BookPayloadValidator.validate(
            bytes: garbageCbt,
            statusCode: 200,
            expectedExtension: 'cbt',
          ),
          throwsA(isA<InvalidBookPayloadException>()),
        );
        // Valid TAR CBT -> accepted
        final validCbt = _validTarSingleFile('001.png', _valid1x1Png);
        expect(
          () => BookPayloadValidator.validate(
            bytes: validCbt,
            statusCode: 200,
            expectedExtension: 'cbt',
          ),
          returnsNormally,
        );
      },
    );

    test(
      'end-to-end DiscoverNotifier.downloadAndImport rejects fake EPUB with zero vault write and zero mutation to existing book progress/bookmark/favorite',
      () async {
        final tmp = Directory.systemTemp.createTempSync('r2_c_import_vault');
        addTearDown(() {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });

        final store = LibraryStore(directory: tmp);
        final seedBytes = _validEpub(title: 'Protected Existing Book');
        final fakeEpubZip = _zipOf({
          'login.html': utf8.encode('<html><body>Sign in required</body></html>'),
        });

        final src = _opdsSource(id: 'opds_import_c');
        await store.saveBookSources([src]);

        final mockClient = MockClient((r) async {
          if (r.url.path == '/fake.epub') {
            return http.Response.bytes(
              fakeEpubZip,
              200,
              headers: {
                'content-type': 'application/epub+zip',
                'content-length': '${fakeEpubZip.length}',
              },
            );
          }
          if (r.url.path == '/partial.txt') {
            final frag = utf8.encode('Partial fragment');
            return http.Response.bytes(
              frag,
              206,
              headers: {
                'content-type': 'text/plain',
                'content-length': '${frag.length}',
                'content-range': 'bytes 0-${frag.length - 1}/8192',
              },
            );
          }
          return http.Response('missing', 404);
        });

        final container = ProviderContainer(
          overrides: [
            libraryStoreProvider.overrideWithValue(store),
            bookSourceServiceProvider.overrideWith(
              (ref) => BookSourceService(
                client: mockClient,
                cookieStore: ref.read(sourceCookieStoreProvider),
                scheduler: ref.read(sourceRequestSchedulerProvider),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(bookSourcesProvider.notifier).ready;
        await container.read(libraryProvider.notifier).ready;

        // Seed an existing real book with progress=0.42, bookmark, and favorite=true.
        final existing = await container
            .read(libraryProvider.notifier)
            .importDownloadedBytes(
              bytes: seedBytes,
              filename: 'existing.epub',
              title: 'Protected Existing Book',
              author: 'Seed Author',
              favorite: true,
              collections: const ['Core Shelf'],
            );
        expect(existing, isNotNull);
        await container
            .read(libraryProvider.notifier)
            .updateBookProgress(
              bookId: existing!.id,
              progress: 0.42,
              currentChapterIndex: 0,
              currentPage: 3,
              scrollFraction: 0.42,
            );
        await container.read(libraryProvider.notifier).flushProgress();
        await container
            .read(libraryProvider.notifier)
            .addBookmark(
              bookId: existing.id,
              chapterIndex: 0,
              pageIndex: 3,
              label: 'Chapter 1 · P4',
              excerpt: 'Saved excerpt',
              scrollFraction: 0.42,
            );

        final existingFile = File(existing.filePath);
        final beforeSha = sha256
            .convert(await existingFile.readAsBytes())
            .toString();
        final beforeDiskFiles = tmp
            .listSync(recursive: true)
            .whereType<File>()
            .map((f) => f.path)
            .toSet();

        // 1. Attempt to download & import fake EPUB via real DiscoverNotifier!
        final fakeEntry = RemoteBookEntry(
          id: 'fake_entry_1',
          title: 'Fake Login EPUB',
          author: 'Attacker',
          summary: '',
          downloadUrl: 'https://books.invalid/fake.epub',
          formatExtension: 'epub',
          sourceId: src.id,
          sourceName: src.name,
        );
        await expectLater(
          container.read(discoverProvider.notifier).downloadAndImport(fakeEntry),
          throwsA(isA<InvalidBookPayloadException>()),
        );

        // 2. Attempt HTTP 206 partial TXT download via real DiscoverNotifier!
        final partialEntry = RemoteBookEntry(
          id: 'partial_entry_2',
          title: 'Partial TXT',
          author: 'Truncated',
          summary: '',
          downloadUrl: 'https://books.invalid/partial.txt',
          formatExtension: 'txt',
          sourceId: src.id,
          sourceName: src.name,
        );
        await expectLater(
          container
              .read(discoverProvider.notifier)
              .downloadAndImport(partialEntry),
          throwsA(isA<InvalidBookPayloadException>()),
        );

        // 3. Verify ZERO new books, ZERO new files/covers/temp files, existing digest untouched!
        final booksNow = container.read(libraryProvider).books;
        expect(booksNow.length, 1);
        expect(booksNow.single.id, existing.id);
        expect(booksNow.single.progress, closeTo(0.42, 0.0001));
        expect(booksNow.single.isFavorite, isTrue);
        expect(booksNow.single.bookmarks.length, 1);
        expect(booksNow.single.bookmarks.single.label, 'Chapter 1 · P4');
        expect(
          sha256.convert(await existingFile.readAsBytes()).toString(),
          beforeSha,
        );
        final afterDiskFiles = tmp
            .listSync(recursive: true)
            .whereType<File>()
            .map((f) => f.path)
            .toSet();
        expect(afterDiskFiles, equals(beforeDiskFiles));

        // 4. Re-open a brand new LibraryStore on the same directory to verify persisted vault!
        final reopenedStore = LibraryStore(directory: tmp);
        final persistedBooks = await reopenedStore.loadBooks();
        expect(persistedBooks.length, 1);
        expect(persistedBooks.single.id, existing.id);
        expect(persistedBooks.single.progress, closeTo(0.42, 0.0001));
        expect(persistedBooks.single.bookmarks.single.label, 'Chapter 1 · P4');
        expect(persistedBooks.single.isFavorite, isTrue);
      },
    );

    test(
      'large synthetic EPUB and CBZ (>6 MiB) validate quickly via lazy Central Directory + isolate offload',
      () async {
        // Build a ~8 MiB synthetic CBZ (20 stored PNG-prefixed pages, ~400 KiB each)
        // using no-compression entries so the archive stays > 6 MiB on wire.
        final bigCbzArchive = Archive();
        final pagePayload = Uint8List(400 * 1024);
        pagePayload.setRange(0, _valid1x1Png.length, _valid1x1Png);
        for (var i = 0; i < 20; i++) {
          bigCbzArchive.addFile(
            ArchiveFile.noCompress(
              'page_${i.toString().padLeft(3, '0')}.png',
              pagePayload.length,
              pagePayload,
            ),
          );
        }
        final bigCbzBytes = Uint8List.fromList(
          ZipEncoder().encode(bigCbzArchive),
        );
        expect(bigCbzBytes.length, greaterThan(6 * 1024 * 1024));

        final swCbz = Stopwatch()..start();
        await BookPayloadValidator.validateAsync(
          bytes: bigCbzBytes,
          statusCode: 200,
          contentType: 'application/vnd.comicbook+zip',
          expectedExtension: 'cbz',
        );
        swCbz.stop();
        // Lazy Central Directory check should complete well under 2 seconds even
        // including isolate transfer overhead in debug test VM.
        expect(swCbz.elapsedMilliseconds, lessThan(2000));

        // Build a ~8 MiB illustrated EPUB with 20 stored images + valid container/OPF/spine.
        final bigEpubArchive = Archive()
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
              '<dc:title>Big Illustrated EPUB</dc:title></metadata>'
              '<manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>'
              '<spine><itemref idref="c1"/></spine></package>',
            ),
          )
          ..addFile(
            ArchiveFile.string(
              'OEBPS/ch1.xhtml',
              '<html xmlns="http://www.w3.org/1999/xhtml"><body><p>Large EPUB</p></body></html>',
            ),
          );
        for (var i = 0; i < 20; i++) {
          bigEpubArchive.addFile(
            ArchiveFile.noCompress(
              'OEBPS/images/img_$i.png',
              pagePayload.length,
              pagePayload,
            ),
          );
        }
        final bigEpubBytes = Uint8List.fromList(
          ZipEncoder().encode(bigEpubArchive),
        );
        expect(bigEpubBytes.length, greaterThan(6 * 1024 * 1024));

        final swEpub = Stopwatch()..start();
        await BookPayloadValidator.validateAsync(
          bytes: bigEpubBytes,
          statusCode: 200,
          contentType: 'application/epub+zip',
          expectedExtension: 'epub',
        );
        swEpub.stop();
        expect(swEpub.elapsedMilliseconds, lessThan(2000));
      },
    );
  });
}
