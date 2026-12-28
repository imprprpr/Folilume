import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion/folilume_motion.dart';
import '../../core/parsers/media_format_utils.dart';
import '../settings/settings_provider.dart';

/// Isolated wallpaper layer that reacts ONLY to wallpaper path, opacity, and
/// blur so sliding backdrop sliders never rebuilds the books or tabs above it.
class WallpaperBackdropLayer extends ConsumerWidget {
  const WallpaperBackdropLayer({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (path, opacity, blur) = ref.watch(
      settingsProvider.select(
        (s) => (s.customBackgroundPath, s.backgroundOpacity, s.backgroundBlur),
      ),
    );
    final scheme = Theme.of(context).colorScheme;
    if (path == null || path.trim().isEmpty) {
      return ColoredBox(color: scheme.surface);
    }

    final isAnim = MediaFormatUtils.isLikelyAnimatedPath(path);
    Widget switchedWallpaper = AnimatedSwitcher(
      duration: const Duration(milliseconds: 380),
      switchInCurve: FolilumeMotion.emphasizedDecelerate,
      switchOutCurve: FolilumeMotion.emphasizedAccelerate,
      child: SizedBox.expand(
        key: ValueKey<String>('wp_$path'),
        child: Image.file(
          File(path),
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          cacheWidth: isAnim ? null : 1440,
          gaplessPlayback: true,
          filterQuality: FilterQuality.medium,
          errorBuilder: (_, _, _) => ColoredBox(color: scheme.surface),
        ),
      ),
    );

    if (blur > 0.2) {
      switchedWallpaper = ImageFiltered(
        imageFilter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
        child: switchedWallpaper,
      );
    }

    return RepaintBoundary(
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: scheme.surface),
          switchedWallpaper,
          // Smart readability veil derived from the active Monet color scheme
          AnimatedContainer(
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
            color: scheme.surface.withValues(
              alpha: (1.0 - opacity).clamp(0.15, 0.88),
            ),
          ),
        ],
      ),
    );
  }
}
