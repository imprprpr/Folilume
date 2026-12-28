import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_read/core/theme/app_theme.dart';
import 'package:lumina_read/features/library/bookshelf_cards.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('Welcome logo follows brightness and keeps its layout', (
    tester,
  ) async {
    for (final mode in [Brightness.light, Brightness.dark, Brightness.light]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: mode),
          home: Scaffold(
            body: EmptyShelfState(
              hasAnyBooks: false,
              isComicTab: false,
              accent: AppAccentSeed.googleBlue,
              onImport: () {},
              onOpenDiscover: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final logo = find.byType(Image);
      expect(tester.getSize(logo), const Size.square(60));
      final asset = tester.widget<Image>(logo).image as AssetImage;
      expect(asset.assetName, 'assets/brand/folilume-${mode.name}.png');
      expect(tester.takeException(), isNull);
    }
  });
}
