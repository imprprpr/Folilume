import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'core/motion/lumina_motion.dart';
import 'core/theme/app_theme.dart';
import 'features/settings/settings_provider.dart';
import 'features/library/library_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Enlarge decoded image cache so covers & manga pages stay hot in RAM
  // instead of constantly re-decoding during high-FPS scrolling.
  final imageCache = PaintingBinding.instance.imageCache;
  imageCache.maximumSize = 250;
  imageCache.maximumSizeBytes = 180 << 20; // 180 MiB
  runApp(const ProviderScope(child: LuminaReadApp()));
}

class LuminaReadApp extends ConsumerWidget {
  const LuminaReadApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Watch ONLY appearance theme tokens so slider drags (brightness/font/paper)
    // inside readers never rebuild MaterialApp or ThemeData.
    final (darkMode, accentSeedId, customAccentColorValue, hasWallpaper) =
        ref.watch(
      settingsProvider.select(
        (s) => (
          s.darkMode,
          s.accentSeedId,
          s.customAccentColorValue,
          s.hasCustomWallpaper,
        ),
      ),
    );
    final seed = AppAccentSeed.fromId(accentSeedId);
    final customSeedColor =
        customAccentColorValue != null ? Color(customAccentColorValue) : null;

    return MaterialApp(
      title: 'Lumina Read',
      debugShowCheckedModeBanner: false,
      themeMode: darkMode ? ThemeMode.dark : ThemeMode.light,
      themeAnimationDuration: const Duration(milliseconds: 320),
      themeAnimationCurve: LuminaMotion.emphasizedDecelerate,
      theme: LuminaTheme.build(
        brightness: Brightness.light,
        accentSeed: seed,
        customSeedColor: customSeedColor,
        hasWallpaper: hasWallpaper,
      ),
      darkTheme: LuminaTheme.build(
        brightness: Brightness.dark,
        accentSeed: seed,
        customSeedColor: customSeedColor,
        hasWallpaper: hasWallpaper,
      ),
      home: const LibraryScreen(),
    );
  }
}
