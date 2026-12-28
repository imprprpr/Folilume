import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/core/storage/store_provider.dart';
import 'package:lumina_read/features/settings/settings_provider.dart';
import 'package:lumina_read/features/discover/discover_providers.dart';
import 'package:lumina_read/features/discover/discover_screen.dart';
import 'package:lumina_read/features/discover/source_search_carousel.dart';
import 'package:lumina_read/features/discover/source_finder.dart';

import 'package:lumina_read/features/discover/global_search_preset.dart';
import 'package:lumina_read/features/discover/source_manager.dart';

class _MemoryPresetStore extends LibraryStore {
  List<String> saved = [];
  @override
  Future<void> saveGlobalSearchSourceIds(List<String> ids) async {
    saved = ids;
  }

  @override
  Future<void> saveGlobalSearchPresetConfigured(bool? configured) async {}
}

class _Parents extends ParentGroupsNotifier {
  @override
  List<String> build() => ['普通', '夜读', '空组'];
}

final sources = List.generate(
  1000,
  (i) => BookSource(
    id: 's$i',
    name: '图源 $i',
    description: '',
    type: BookSourceType.legadoJs,
    parentGroup: i == 999 ? '夜读' : '普通',
    enabled: i != 998,
    baseUrl: 'https://user:password@host$i.example/path?token=secret',
    searchUrlTemplate: '',
    cookieHeader: 'privateCookie',
  ),
);

class _Sources extends BookSourcesNotifier {
  @override
  List<BookSource> build() => sources;
}

class _Preset extends GlobalSearchPresetNotifier {
  @override
  bool get isLoading => false;
  @override
  Set<String> build() => sources.map((s) => s.id).toSet();
}

class _Settings extends SettingsNotifier {
  @override
  ReaderSettings build() => const ReaderSettings();
}

class _Discover extends DiscoverNotifier {
  _Discover(this.initial);
  final DiscoverState initial;
  @override
  DiscoverState build() => initial;
}

Widget app([DiscoverState initial = const DiscoverState()]) => ProviderScope(
  overrides: [
    libraryStoreProvider.overrideWithValue(_MemoryPresetStore()),
    parentGroupsProvider.overrideWith(_Parents.new),
    bookSourcesProvider.overrideWith(_Sources.new),
    globalSearchPresetProvider.overrideWith(_Preset.new),
    settingsProvider.overrideWith(_Settings.new),
    discoverProvider.overrideWith(() => _Discover(initial)),
  ],
  child: const MaterialApp(
    home: Scaffold(body: SafeArea(child: DiscoverScreen())),
  ),
);

void main() {
  testWidgets(
    'filtered preset group preserves hidden IDs when saving',
    (tester) async {
      await tester.pumpWidget(app());
      await tester.tap(find.text('预设书源 (999)'));
      await tester.pumpAndSettle();
      final sheet = find.byType(GlobalSearchPresetSheet);
      final container = ProviderScope.containerOf(tester.element(sheet));
      final store = container.read(libraryStoreProvider) as _MemoryPresetStore;
      final original = {...container.read(globalSearchPresetProvider)};
      await tester.enterText(
        find.descendant(of: sheet, matching: find.byType(TextField)),
        'host997.example',
      );
      await tester.pumpAndSettle();
      expect(find.text('已选 1 / 1'), findsOneWidget);
      final group = find.descendant(
        of: find.widgetWithText(ListTile, '普通'),
        matching: find.byType(Checkbox),
      );
      await tester.tap(group);
      await tester.pumpAndSettle();
      expect(store.saved.toSet(), original.difference({'s997'}));
      expect(find.text('已选 0 / 1'), findsOneWidget);
      await tester.tap(group);
      await tester.pumpAndSettle();
      expect(store.saved.toSet(), original);
    },
  );

  testWidgets(
    '1000 sources: lazy strips, local finder selects last source without modifying presets',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(app());
      expect(find.text('预设书源 (999)'), findsOneWidget);
      expect(find.byType(ActionChip).evaluate().length, lessThan(25));
      await tester.tap(find.text('单源浏览'));
      await tester.pumpAndSettle();
      expect(
        find.byType(ChoiceChip).evaluate().length,
        inInclusiveRange(1, 24),
      );
      await tester.drag(find.byType(ChoiceChip).first, const Offset(-630, 0));
      await tester.pumpAndSettle();
      await tester.tap(find.text('找图源'));
      await tester.pumpAndSettle();
      final input = find.descendant(
        of: find.byType(SourceFinder),
        matching: find.byType(TextField),
      );
      expect(find.byType(ListTile).evaluate().length, lessThan(30));
      for (final q in ['secret', 'password', 'privateCookie', 'path']) {
        await tester.enterText(input, q);
        await tester.pump();
        expect(find.text('没有匹配的图源'), findsOneWidget);
      }
      await tester.enterText(input, '图源 998');
      await tester.pump();
      expect(find.text('已停用'), findsOneWidget);
      await tester.tap(find.text('已停用'));
      await tester.pumpAndSettle();
      expect(find.byType(SourceFinder), findsOneWidget);
      await tester.tap(find.byTooltip('清空筛选'));
      await tester.pump();
      expect(find.text('图源 998'), findsNothing);
      for (final q in [' 夜读 ', ' HOST999.EXAMPLE ', '图源 999']) {
        await tester.enterText(input, q);
        await tester.pump();
        expect(find.widgetWithText(ListTile, '图源 999'), findsOneWidget);
      }
      await tester.tap(find.widgetWithText(ListTile, '图源 999'));
      await tester.pumpAndSettle();
      final c = ProviderScope.containerOf(
        tester.element(find.byType(DiscoverScreen)),
      );
      expect(c.read(discoverProvider).selectedSourceId, 's999');
      final selected = find.widgetWithText(ChoiceChip, '图源 999').hitTestable();
      expect(tester.widget<ChoiceChip>(selected).selected, isTrue);
      expect(find.widgetWithText(ChoiceChip, '图源 0'), findsOneWidget);
      expect(c.read(bookSourcesProvider).first.id, 's0');
      expect(c.read(globalSearchPresetProvider).length, 1000);
      expect(find.byType(SourceFinder), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'pending sources do not mount hundreds of animation controllers',
    (tester) async {
      await tester.pumpWidget(
        app(
          DiscoverState(
            isLoading: true,
            query: 'a',
            globalSections: [
              for (final s in sources) SourceSearchSectionState(source: s),
            ],
          ),
        ),
      );
      expect(find.text('等待返回 (1000)'), findsOneWidget);
      expect(
        find.byType(CircularProgressIndicator).evaluate().length,
        lessThan(4),
      );
      expect(find.byType(Chip).evaluate().length, inInclusiveRange(1, 30));
    },
  );

  testWidgets('only visible hits build carousels', (tester) async {
    await tester.pumpWidget(
      app(
        DiscoverState(
          query: 'a',
          globalSections: [
            for (final s in sources)
              SourceSearchSectionState(
                source: s,
                isLoading: false,
                results: [
                  RemoteBookEntry(
                    id: s.id,
                    title: 'Book',
                    author: 'A',
                    downloadUrl: '',
                    sourceId: s.id,
                    sourceName: s.name,
                  ),
                ],
              ),
          ],
        ),
      ),
    );
    expect(
      find.byType(SourceSearchCarouselSection).evaluate().length,
      inInclusiveRange(1, 20),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('global finder closes without changing a book query or preset', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    await tester.enterText(find.byType(TextField), 'book');
    await tester.tap(find.text('找图源'));
    await tester.pumpAndSettle();
    expect(find.text('进首页'), findsWidgets);
    Navigator.pop(tester.element(find.byType(SourceFinder)));
    await tester.pumpAndSettle();
    expect(find.text('book'), findsOneWidget);
    expect(find.text('预设书源 (999)'), findsOneWidget);
  });
  testWidgets(
    'manager and preset expand large groups lazily; filtering reaches the tail',
    (tester) async {
      await tester.pumpWidget(app());
      await tester.tap(find.text('书源管理 (1000)'));
      await tester.pumpAndSettle();
      expect(find.byType(BookSourceManagerSheet), findsOneWidget);
      expect(find.byType(Switch).evaluate().length, inInclusiveRange(1, 30));
      await tester.tap(find.text('普通'));
      await tester.pumpAndSettle();
      expect(find.text('图源 999'), findsOneWidget);
      expect(find.textContaining('该父书源下暂无子书源'), findsOneWidget);
      Navigator.pop(tester.element(find.byType(BookSourceManagerSheet)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('预设书源 (999)'));
      await tester.pumpAndSettle();
      expect(
        find.byType(CheckboxListTile).evaluate().length,
        inInclusiveRange(1, 30),
      );
      await tester.enterText(
        find.descendant(
          of: find.byType(GlobalSearchPresetSheet),
          matching: find.byType(TextField),
        ),
        'HOST999',
      );
      await tester.pumpAndSettle();
      expect(find.text('图源 999'), findsOneWidget);
    },
  );
  testWidgets('expanded failures only mount visible rows', (tester) async {
    await tester.pumpWidget(
      app(
        DiscoverState(
          query: 'a',
          globalSections: [
            for (final s in sources)
              SourceSearchSectionState(
                source: s,
                isLoading: false,
                error: 'timeout',
              ),
          ],
        ),
      ),
    );
    await tester.tap(find.textContaining('无匹配或请求异常'));
    await tester.pumpAndSettle();
    expect(
      find.text('请求异常：timeout').evaluate().length,
      inInclusiveRange(1, 30),
    );
  });

  testWidgets('narrow screen finder stays usable above the keyboard', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(app());
    await tester.tap(find.text('找图源'));
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 290);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.widgetWithText(ListTile, '图源 0').hitTestable(), findsOneWidget);
    tester.view.resetViewInsets();
    Navigator.pop(tester.element(find.byType(SourceFinder)));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
