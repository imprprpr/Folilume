import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'core/motion/lumina_motion.dart';
import 'core/storage/media_cache_budget.dart';
import 'core/theme/app_theme.dart';
import 'features/settings/settings_provider.dart';
import 'features/library/library_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Apply unified P3 decoded image cache budget and sweep orphaned temporary
  // comic extraction directories left behind by any abnormal shutdown.
  final imageCache = PaintingBinding.instance.imageCache;
  imageCache.maximumSize = 250;
  imageCache.maximumSizeBytes = MediaCacheBudget.instance.maxDecodedBitmapBytes;
  MediaCacheBudget.instance.applyImageCacheBudget();
  unawaited(MediaCacheBudget.instance.cleanupOrphanedComicTempDirs());
  runApp(const ProviderScope(child: LuminaReadApp()));
}

class LuminaReadApp extends ConsumerWidget {
  const LuminaReadApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Watch ONLY appearance theme tokens so slider drags (brightness/font/paper)
    // inside readers never rebuild MaterialApp or ThemeData.
    final (darkMode, accentSeedId, customAccentColorValue, hasWallpaper) = ref
        .watch(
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
    final customSeedColor = customAccentColorValue != null
        ? Color(customAccentColorValue)
        : null;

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
