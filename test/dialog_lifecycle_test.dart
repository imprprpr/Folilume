import 'package:flutter/services.dart' show SystemChannels;

import 'dart:async';

import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/models/book.dart';
import 'package:lumina_read/core/storage/library_store.dart';
import 'package:lumina_read/features/library/library_providers.dart';
import 'package:lumina_read/features/discover/book_source_detail_screen.dart';
import 'package:lumina_read/features/discover/source_actions.dart';
import 'package:lumina_read/features/discover/source_manager.dart';
import 'package:lumina_read/features/discover/source_transfer.dart';
import 'package:lumina_read/main.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lumina_read/features/discover/source_editor.dart';

Future<void> closeWithKeyboard(WidgetTester t, {String? action}) async {
  t.view.viewInsets = const FakeViewPadding(bottom: 100);
  await t.pumpAndSettle();
  if (action == null) {
    await t.binding.handlePopRoute();
  } else {
    await t.tap(find.text(action).last);
  }
  await t.pump();
  t.view.resetViewInsets();
  await t.pump(const Duration(milliseconds: 30));
  await t.pumpAndSettle();
  expect(t.takeException(), isNull);
  expect(find.byType(AlertDialog), findsNothing);
}

class MemoryStore extends LibraryStore {
  List<BookSource> sources = [
    const BookSource(
      id: 's',
      name: 'Example',
      description: '',
      type: BookSourceType.legadoJs,
      baseUrl: 'https://example.org',
      searchUrlTemplate: 'https://example.org',
      ruleJson: '{}',
    ),
  ];
  Completer<void>? gate;
  int writes = 0;
  @override
  Future<List<BookSource>> loadBookSources() async => sources;
  @override
  Future<void> saveBookSources(List<BookSource> values) async {
    writes++;
    await gate?.future;
    sources = values;
  }

  @override
  Future<List<BookItem>> loadBooks() async => [];
}

Future<void> open(WidgetTester t, MemoryStore store, Widget home) async {
  t.view.physicalSize = const Size(1900, 2100);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.view.resetViewInsets);
  await t.pumpWidget(
    ProviderScope(
      overrides: [libraryStoreProvider.overrideWithValue(store)],
      child: home is LuminaReadApp
          ? home
          : MaterialApp(home: Scaffold(body: home)),
    ),
  );
  await t.pumpAndSettle();
}

Widget launch(void Function(WidgetRef, BuildContext) fn) => Consumer(
  builder: (ctx, ref, _) =>
      TextButton(onPressed: () => fn(ref, ctx), child: const Text('open')),
);

Future<void> tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f.first);
  await t.tap(f.first);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('editing controller outlives pop and is disposed on unmount', (
    t,
  ) async {
    await open(
      t,
      MemoryStore(),
      launch((ref, ctx) => showAddSourceDialog(ref, ctx, [])),
    );
    await tap(t, find.text('open'));
    final ctrl = t.widget<TextField>(find.byType(TextField).first).controller!;
    void listener() {}
    await t.tap(find.text('取消'));
    await t.pump();
    ctrl.addListener(listener);
    ctrl.removeListener(listener);
    await t.pumpAndSettle();
    expect(() => ctrl.addListener(listener), throwsFlutterError);
  });
  setUp(() => SharedPreferences.setMockInitialValues({}));
  for (final label in [
    '所属父书源',
    '书源域名与地址',
    'JS/Jsoup 爬虫规则',
    'UserAgent 标识',
    '访问认证 (Basic Auth)',
    '设置 Cookies',
  ]) {
    testWidgets('edit and save $label while keyboard closes', (t) async {
      final store = MemoryStore();
      await open(t, store, const BookSourceDetailScreen(sourceId: 's'));
      await tap(t, find.text(label));
      final value = label.contains('规则') ? '{"valid":true}' : 'new value';
      await t.enterText(find.byType(TextField).first, value);
      if (label.contains('认证')) {
        await t.enterText(find.byType(TextField).last, 'test-password');
      }
      await closeWithKeyboard(t, action: '保存');
      expect(store.writes, 1);
      expect(store.sources.single.toJson().values, contains(value));
      if (label.contains('认证')) {
        expect(store.sources.single.authPassword, 'test-password');
      }
    });
  }
  testWidgets('paste and preview have separate controller lifetimes', (
    t,
  ) async {
    final store = MemoryStore();
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async =>
          call.method == 'Clipboard.getData' ? {'text': 'fixture'} : null,
    );
    await open(t, store, launch((ref, ctx) => showImportMenu(ref, ctx, [])));
    await tap(t, find.text('open'));
    await tap(t, find.text('从剪贴板 / 文本粘贴导入'));
    await t.pumpAndSettle();
    expect(find.text('fixture'), findsOneWidget);
    await t.enterText(
      find.byType(TextField),
      '[{"type":"opds","name":"Test","baseUrl":"https://example.org/test"}]',
    );
    t.view.viewInsets = const FakeViewPadding(bottom: 100);
    await t.pumpAndSettle();
    await t.tap(find.text('解析预览'));
    await t.pump();
    t.view.resetViewInsets();
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'Imported');
    await closeWithKeyboard(t, action: '导入选中 (1)');
    expect(store.sources.first.effectiveParentGroup, 'Imported');
  });
  testWidgets('parent group creation and rename', (t) async {
    await open(t, MemoryStore(), const BookSourceManagerSheet());
    await tap(t, find.byTooltip('更多管理操作'));
    await tap(t, find.text('新建父书源'));
    await t.enterText(find.byType(TextField), 'new group');
    await closeWithKeyboard(t, action: '创建');
    expect(find.text('new group'), findsOneWidget);
    await tap(t, find.byTooltip('重命名父书源'));
    await t.enterText(find.byType(TextField), 'changed');
    await closeWithKeyboard(t, action: '保存');
    expect(find.text('changed'), findsOneWidget);
  });
  testWidgets('shelf new collection', (t) async {
    await open(t, MemoryStore(), const LuminaReadApp());
    await tap(t, find.widgetWithText(ActionChip, '新建'));
    await t.enterText(find.byType(TextField).last, 'My folder');
    await closeWithKeyboard(t, action: '创建');
    expect(find.text('My folder'), findsOneWidget);
  });
  testWidgets('collection chooser dismissed by barrier', (t) async {
    await open(
      t,
      MemoryStore(),
      launch((ref, ctx) => showPickCollectionDialog(ctx, ref)),
    );
    await tap(t, find.text('open'));
    await t.enterText(find.byType(TextField), 'text');
    await t.tapAt(const Offset(10, 10));
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });
  testWidgets(
    'double save then system back during pending write does not pop owner',
    (t) async {
      final store = MemoryStore()..gate = Completer<void>();
      await open(
        t,
        store,
        launch((ref, ctx) => showAddSourceDialog(ref, ctx, [])),
      );
      await tap(t, find.text('open'));
      await t.enterText(find.byType(TextField).at(1), 'Test');
      await t.enterText(find.byType(TextField).at(2), 'https://example.org');
      await t.tap(find.text('保存书源'));
      await t.tap(find.text('保存书源'));
      await t.pump();
      expect(store.writes, 1);
      await t.binding.handlePopRoute();
      await t.pump();
      store.gate!.complete();
      await t.pumpAndSettle();
      expect(find.text('open'), findsOneWidget);
      expect(store.sources.length, 2);
    },
  );

  testWidgets(
    'source editor survives keyboard teardown, cancel and immediate reopen',
    (t) async {
      await t.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Consumer(
                builder: (ctx, ref, _) => TextButton(
                  onPressed: () => showAddSourceDialog(ref, ctx, []),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      for (final action in ['取消', null, '取消']) {
        await t.tap(find.text('open'));
        await t.pumpAndSettle();
        await t.enterText(find.byType(TextField).first, 'test');
        await closeWithKeyboard(t, action: action);
      }
    },
  );
}
