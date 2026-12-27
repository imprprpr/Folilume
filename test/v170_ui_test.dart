import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lumina_read/core/manga/manga_follow.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/offline/offline_download.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/discover/book_source_detail_screen.dart';
import 'package:lumina_read/features/discover/global_search_preset.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/manga/manga_follow_provider.dart';
import 'package:lumina_read/features/manga/offline_download_provider.dart';
import 'package:lumina_read/features/reader/reader_session.dart';

/// Pure in-memory LibraryStore so widget tests under FakeAsync never deadlock
/// waiting on real disk I/O timers.
class _MemoryUiStore extends LibraryStore {
  _MemoryUiStore({required this.books, required this.sources});

  List<BookItem> books;
  List<BookSource> sources;
  List<String> presetIds = const ['src_deleted_gone'];
  bool? presetConfigured = true;
  ReaderSettings settings = const ReaderSettings();

  @override
  Future<List<BookItem>> loadBooks() async => books;

  @override
  Future<void> saveBooks(List<BookItem> next) async => books = next;

  @override
  Future<List<BookSource>> loadBookSources() async => sources;

  @override
  Future<void> saveBookSources(List<BookSource> next) async => sources = next;

  @override
  Future<List<String>> loadParentGroups() async => const ['默认测试分组', '脚本漫画组'];

  @override
  Future<void> saveParentGroups(List<String> groups) async {}

  @override
  Future<List<String>> loadGlobalSearchSourceIds() async => presetIds;

  @override
  Future<void> saveGlobalSearchSourceIds(List<String> ids) async =>
      presetIds = List<String>.from(ids);

  @override
  Future<bool?> loadGlobalSearchPresetConfigured() async => presetConfigured;

  @override
  Future<void> saveGlobalSearchPresetConfigured(bool? configured) async =>
      presetConfigured = configured;

  @override
  Future<ReaderSettings> loadSettings() async => settings;

  @override
  Future<void> saveSettings(ReaderSettings next) async => settings = next;
}

class _StaticFollowNotifier extends MangaFollowNotifier {
  _StaticFollowNotifier(this._initial);
  final MangaFollowState _initial;

  @override
  MangaFollowState build() => _initial;
}

class _StaticOfflineNotifier extends OfflineDownloadNotifier {
  _StaticOfflineNotifier(this._initial);
  final OfflineDownloadState _initial;

  @override
  OfflineDownloadState build() => _initial;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  _MemoryUiStore buildSeededStore() {
    return _MemoryUiStore(
      sources: [
        const BookSource(
          id: 'src_ui_1',
          name: '超长名字的漫画图源站点示例测试一二三四五',
          description: '窄屏测试',
          type: BookSourceType.opds,
          baseUrl: 'https://narrow.example.test/opds',
          searchUrlTemplate: 'https://narrow.example.test/opds?q={query}',
          parentGroup: '默认测试分组',
          enabled: true,
        ),
        const BookSource(
          id: 'src_ui_2',
          name: '第二个图源',
          description: '',
          type: BookSourceType.legadoJs,
          baseUrl: 'https://js.example.test',
          searchUrlTemplate: 'https://js.example.test/s?q={{key}}',
          parentGroup: '脚本漫画组',
          enabled: true,
        ),
      ],
      books: [
        BookItem(
          id: 'bk_ui_1',
          fileHash: 'hash_ui_1',
          title: '窄屏与大字号测试漫画标题非常非常长',
          author: '测试作者',
          format: BookFormat.onlineManga,
          filePath: '',
          fileSize: 0,
          accentColorValue: 0xFF1A73E8,
          addedAt: DateTime(2026, 12, 26),
          remoteBookUrl: 'https://js.example.test/m/1',
          sourceId: 'src_ui_2',
        ),
      ],
    );
  }

  MangaFollowState sampleFollowState() => MangaFollowState(
    records: {
      'bk_ui_1': const MangaFollowRecord(
        bookId: 'bk_ui_1',
        bookTitle: '窄屏与大字号测试漫画标题非常非常长',
        sourceId: 'src_ui_2',
        remoteBookUrl: 'https://js.example.test/m/1',
        following: true,
        newChapterIds: ['ch_2'],
        chapters: [
          TrackedChapter(
            internalId: 'ch_1',
            title: '第1话 序幕',
            url: 'https://js.example.test/ch/1',
            orderIndex: 0,
            readState: ChapterReadState.read,
          ),
          TrackedChapter(
            internalId: 'ch_2',
            title: '第2话 新增更新',
            url: 'https://js.example.test/ch/2',
            orderIndex: 1,
            readState: ChapterReadState.unread,
          ),
        ],
      ),
    },
  );

  OfflineDownloadState sampleOfflineState() => OfflineDownloadState(
    tasks: {
      'bk_ui_1|ch_2': OfflineDownloadTask(
        taskKey: 'bk_ui_1|ch_2',
        bookId: 'bk_ui_1',
        bookTitle: '窄屏与大字号测试漫画标题非常非常长',
        sourceId: 'src_ui_2',
        chapterId: 'ch_2',
        chapterTitle: '第2话 新增更新',
        chapterUrl: 'https://js.example.test/ch/2',
        chapterKey: ReaderSession.key('https://js.example.test/ch/2'),
        status: OfflineTaskStatus.waitingAuth,
        totalPages: 12,
        lastError: 'HTTP 401 登录失效',
        updatedAt: DateTime(2026, 12, 27),
      ),
    },
  );

  Widget wrapNarrow(
    LibraryStore store,
    Widget child, {
    required ThemeMode themeMode,
    double textScale = 1.4,
  }) {
    return ProviderScope(
      overrides: [
        libraryStoreProvider.overrideWithValue(store),
        mangaFollowProvider.overrideWith(
          () => _StaticFollowNotifier(sampleFollowState()),
        ),
        offlineDownloadProvider.overrideWith(
          () => _StaticOfflineNotifier(sampleOfflineState()),
        ),
      ],
      child: MaterialApp(
        theme: ThemeData.light(useMaterial3: true),
        darkTheme: ThemeData.dark(useMaterial3: true),
        themeMode: themeMode,
        builder: (ctx, w) => MediaQuery(
          data: MediaQuery.of(ctx).copyWith(
            size: const Size(320, 640),
            textScaler: TextScaler.linear(textScale),
          ),
          child: w!,
        ),
        home: Scaffold(body: child),
      ),
    );
  }

  group('v1.7.0 narrow screen (320px), large font, theme, disposal & sort UI tests', () {
    for (final mode in const [ThemeMode.light, ThemeMode.dark]) {
      testWidgets(
        'GlobalSearchPresetSheet, MangaFollowsSheet, OfflineDownloadsSheet & BookSourceDetailScreen render cleanly at 320px + 1.4x font (${mode.name})',
        (tester) async {
          tester.view.physicalSize = const Size(320, 640);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final store = buildSeededStore();

          // 1. GlobalSearchPresetSheet (allInvalid state + clear/restore rapid double tap)
          await tester.pumpWidget(
            wrapNarrow(store, const GlobalSearchPresetSheet(), themeMode: mode),
          );
          await tester.pumpAndSettle();
          expect(find.text('全局并发搜索预设书源'), findsOneWidget);
          expect(find.text('清空预设'), findsOneWidget);
          expect(find.text('恢复默认'), findsOneWidget);
          await tester.ensureVisible(find.text('清空预设'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('清空预设'));
          await tester.ensureVisible(find.text('恢复默认'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('恢复默认'));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          // 2. MangaFollowsSheet
          await tester.pumpWidget(
            wrapNarrow(
              store,
              MangaFollowsSheet(onOpenBook: (_) {}),
              themeMode: mode,
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('漫画追更'), findsOneWidget);
          expect(tester.takeException(), isNull);

          // 3. OfflineDownloadsSheet
          await tester.pumpWidget(
            wrapNarrow(store, const OfflineDownloadsSheet(), themeMode: mode),
          );
          await tester.pumpAndSettle();
          expect(find.text('离线下载与阅读'), findsOneWidget);
          expect(find.text('离线模式'), findsOneWidget);
          expect(tester.takeException(), isNull);

          // 4. BookSourceDetailScreen + immediate disposal safety
          await tester.pumpWidget(
            wrapNarrow(
              store,
              const BookSourceDetailScreen(sourceId: 'src_ui_2'),
              themeMode: mode,
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('第二个图源'), findsOneWidget);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
        },
      );
    }

    test(
      'bookshelf and comic tab sort modes stay strictly independent',
      () async {
        final dir = await Directory.systemTemp.createTemp('lumina_sort_ui_');
        addTearDown(() async {
          if (await dir.exists()) await dir.delete(recursive: true);
        });
        final store = LibraryStore(directory: dir);
        final container = ProviderContainer(
          overrides: [libraryStoreProvider.overrideWithValue(store)],
        );
        addTearDown(container.dispose);

        final notifier = container.read(settingsProvider.notifier);
        notifier.setShelfSortMode(BookSortMode.titleAsc);
        notifier.setComicSortMode(BookSortMode.addedOldest);

        final st = container.read(settingsProvider);
        expect(st.shelfSortMode, BookSortMode.titleAsc);
        expect(st.comicSortMode, BookSortMode.addedOldest);
      },
    );
  });
}
