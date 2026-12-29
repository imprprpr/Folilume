import 'package:lumina_read/core/sources/adapters/book_payload_validator.dart';

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/request_scheduler.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/manga/offline_download_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Uint8List _validEpubBytes({
  String title = 'QA',
  String body = '<html><body>Valid chapter text.</body></html>',
  bool missing = false,
  bool optional = false,
}) {
  final archive = Archive()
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
            '<dc:title>$title</dc:title><dc:creator>QA Author</dc:creator></metadata>'
            '<manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/><item id="c2" href="missing.xhtml" media-type="application/xhtml+xml"/></manifest>'
            '<spine><itemref idref="c1"/>${missing ? '<itemref idref="c2" linear="${optional ? "no" : "yes"}"/>' : ''}</spine></package>',
      ),
    )
    ..addFile(ArchiveFile.string('OEBPS/ch1.xhtml', body));
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

BookSource _opdsSource({
  String id = 'opds_f',
  String baseUrl = 'https://books.invalid',
}) => BookSource(
  id: id,
  name: 'Synthetic OPDS F',
  description: '',
  type: BookSourceType.opds,
  baseUrl: baseUrl,
  searchUrlTemplate: '$baseUrl/search?q={query}',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  for (final mode in [
    'deleted',
    'recreated',
    'single',
    'batch',
    'group',
    'cancel',
    'invalid',
    'missing',
  ]) {
    test('Round 3: $mode at download/import boundary', () async {
      final tmp = Directory.systemTemp.createTempSync('r2_f_degrade_ok');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final store = _FaultStore(directory: tmp);
      final token = RequestToken();
      var calls = 0;
      var coverReturned = false;
      final epubBytes = _validEpubBytes(
        missing: mode == 'missing',
        body: mode == 'invalid' ? 'X' : '<html><body>QA</body></html>',
      );
      final src = _opdsSource(id: 'opds_degrade_ok');
      await store.saveBookSources([src]);

      final mockClient = MockClient((r) async {
        calls++;
        if (r.url.path == '/book.epub') {
          return http.Response.bytes(
            epubBytes,
            200,
            headers: {
              'content-type': 'application/epub+zip',
              'content-length': '${epubBytes.length}',
            },
          );
        }
        coverReturned = true;
        return http.Response('missing cover', 404);
      });

      final container = ProviderContainer(
        overrides: [
          libraryStoreProvider.overrideWithValue(store),
          offlineDownloadProvider.overrideWith(
            () => _ControllableOfflineNotifier(() {
              if (mode == 'cancel' && coverReturned) token.cancel();
              return true;
            }),
          ),
          bookSourceServiceProvider.overrideWith(
            (ref) => BookSourceService(
              client: mockClient,
              cookieStore: ref.read(sourceCookieStoreProvider),
              scheduler: ref.read(sourceRequestSchedulerProvider),
              ensureNetworkAllowed: () => ref
                  .read(offlineDownloadProvider.notifier)
                  .ensureNetworkAllowed(),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      await container.read(bookSourcesProvider.notifier).ready;
      await container.read(libraryProvider.notifier).ready;

      final entry = RemoteBookEntry(
        id: 'entry_404_cover',
        sourceEpoch: container
            .read(sourceCookieStoreProvider)
            .sessionEpoch(src.id),
        title: 'Cover 404 Still Imports',
        author: 'Author',
        summary: '',
        coverUrl: 'https://books.invalid/missing-cover.png',
        downloadUrl: 'https://books.invalid/book.epub',
        formatExtension: 'epub',
        sourceId: src.id,
        sourceName: src.name,
      );

      final notifier = container.read(bookSourcesProvider.notifier);
      final rollback = const ['single', 'batch', 'group'].contains(mode);
      store.fail = rollback;
      switch (mode) {
        case 'single':
        case 'deleted':
          await notifier.removeSource(src.id);
        case 'batch':
          expect(await notifier.removeSources({src.id}), -1);
        case 'group':
          expect(
            await notifier.removeParentGroup(src.effectiveParentGroup),
            -1,
          );
        case 'recreated':
          await notifier.removeSource(src.id);
          expect(await notifier.addSource(src), isTrue);
      }
      final download = container.read(discoverProvider.notifier);
      if (rollback) {
        expect((await store.loadBookSources()).single.id, src.id);
        expect(
          container.read(bookSourcesByIdProvider).containsKey(src.id),
          isTrue,
        );
        final fresh = entry.forEpoch(
          container.read(sourceCookieStoreProvider).sessionEpoch(src.id),
        );
        expect(await download.downloadAndImport(fresh), isTrue);
        expect(container.read(libraryProvider).books, hasLength(1));
      } else {
        final badPayload = mode == 'invalid' || mode == 'missing';
        await expectLater(
          download.downloadAndImport(entry, token: token),
          throwsA(
            badPayload
                ? isA<InvalidBookPayloadException>()
                : isA<RequestCancelledException>(),
          ),
        );
        expect(
          calls,
          mode == 'cancel'
              ? 2
              : badPayload
              ? 1
              : 0,
        );
        expect(container.read(libraryProvider).books, isEmpty);
        expect(
          tmp
              .listSync(recursive: true)
              .whereType<File>()
              .where((file) => file.path.endsWith('.epub')),
          isEmpty,
        );
      }
      expect(container.read(discoverProvider).downloadingIds, isEmpty);
    });
  }
  test('large compressed chapters and missing non-linear supplement remain readable', () async {
    await BookPayloadValidator.validateAsync(
      bytes: _validEpubBytes(
        missing: true,
        optional: true,
        body: '<html><body>${'a' * (9 * 1024 * 1024)}</body></html>',
      ),
      statusCode: 200,
      expectedExtension: 'epub',
    );
  });
  test(
    'cancel after media staging leaves neither book nor temporary file',
    () async {
      final tmp = Directory.systemTemp.createTempSync('r3_staging');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final store = LibraryStore(directory: tmp);
      await expectLater(
        store.importBytes(
          bytes: _validEpubBytes(),
          filename: 'staging.epub',
          existingBooks: const [],
          beforeWrite: () {
            if (tmp
                .listSync(recursive: true)
                .whereType<File>()
                .any((f) => f.path.endsWith('content'))) {
              throw RequestCancelledException(
                taskId: 'staging',
                reason: 'cancel',
              );
            }
          },
        ),
        throwsA(isA<RequestCancelledException>()),
      );
      expect(tmp.listSync(recursive: true).whereType<File>(), isEmpty);
      expect(
        tmp.listSync(recursive: true).any((f) => f.path.contains('.import-')),
        isFalse,
      );
    },
  );
  test('out-of-bounds Content-Range is rejected even on HTTP 200', () {
    expect(
      () => BookPayloadValidator.validate(
        bytes: Uint8List.fromList(utf8.encode('text ' * 20)),
        statusCode: 200,
        contentRange: 'bytes 0-100/100',
        expectedExtension: 'txt',
      ),
      throwsA(isA<InvalidBookPayloadException>()),
    );
  });
}

class _FaultStore extends LibraryStore {
  _FaultStore({required super.directory});
  bool fail = false;
  @override
  Future<void> saveBookSources(List<BookSource> sources) async {
    if (fail) throw const FileSystemException('injected save failure');
    await super.saveBookSources(sources);
  }
}

class _ControllableOfflineNotifier extends OfflineDownloadNotifier {
  _ControllableOfflineNotifier(this._isOnline);
  final bool Function() _isOnline;

  @override
  OfflineDownloadState build() => const OfflineDownloadState(
    offlineModePrefStatus: OfflineModePrefStatus.loaded,
    offlineModeOnly: false,
  );

  @override
  Future<bool> ensureNetworkAllowed() async => _isOnline();
}
