import 'package:material_ui/material_ui.dart';
import '../motion/folilume_motion.dart';

/// Google AI-Era hue-shifted color seeds for Material 3 Dynamic Color.
enum AppAccentSeed {
  googleBlue(
    id: 'blue',
    label: 'Google 蓝青',
    seedColor: Color(0xFF1A73E8),
    gradientColors: [Color(0xFF1A73E8), Color(0xFF5E5CE6), Color(0xFF00B0FF)],
  ),
  geminiViolet(
    id: 'gemini',
    label: 'AI 光谱紫',
    seedColor: Color(0xFF6750A4),
    gradientColors: [Color(0xFF4285F4), Color(0xFF9B72CB), Color(0xFFD96570)],
  ),
  coverAmber(
    id: 'amber',
    label: '牛皮暖琥珀',
    seedColor: Color(0xFF9C5221),
    gradientColors: [Color(0xFFD97706), Color(0xFFEA580C), Color(0xFFF59E0B)],
  ),
  forestSage(
    id: 'sage',
    label: '护眼松烟绿',
    seedColor: Color(0xFF146C2E),
    gradientColors: [Color(0xFF0F9D58), Color(0xFF00ACC1), Color(0xFF34A853)],
  );

  const AppAccentSeed({
    required this.id,
    required this.label,
    required this.seedColor,
    required this.gradientColors,
  });

  final String id;
  final String label;
  final Color seedColor;
  final List<Color> gradientColors;

  static AppAccentSeed fromId(String? id) {
    return AppAccentSeed.values.firstWhere(
      (e) => e.id == id,
      orElse: () => AppAccentSeed.googleBlue,
    );
  }
}

class FolilumeTheme {
  const FolilumeTheme._();

  /// Builds a harmonious 3-stop gradient from either a wallpaper-extracted
  /// seed color or a built-in [AppAccentSeed].
  static List<Color> gradientColorsFor(
    AppAccentSeed accentSeed,
    Color? customSeedColor,
  ) {
    if (customSeedColor == null) return accentSeed.gradientColors;
    final hsl = HSLColor.fromColor(customSeedColor);
    final shiftedA = hsl
        .withHue((hsl.hue + 28) % 360)
        .withSaturation((hsl.saturation + 0.08).clamp(0.45, 0.92))
        .withLightness((hsl.lightness + 0.06).clamp(0.38, 0.66))
        .toColor();
    final shiftedB = hsl
        .withHue((hsl.hue - 24 + 360) % 360)
        .withSaturation((hsl.saturation + 0.06).clamp(0.45, 0.92))
        .withLightness((hsl.lightness + 0.10).clamp(0.42, 0.70))
        .toColor();
    return [customSeedColor, shiftedA, shiftedB];
  }

  /// Dedicated pill InputDecoration for top search bars so dialog/form fields
  /// stay clean rounded rectangles without pill distortion.
  static InputDecoration searchPillDecoration(
    BuildContext context, {
    required String hintText,
    required Widget prefixIcon,
    Widget? suffixIcon,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final cardAlpha = theme.cardTheme.color?.a ?? 1.0;
    final hasTranslucentSurface = cardAlpha < 0.98;
    return InputDecoration(
      hintText: hintText,
      prefixIcon: prefixIcon,
      suffixIcon: suffixIcon,
      filled: true,
      fillColor: hasTranslucentSurface
          ? scheme.surfaceContainerLowest.withValues(alpha: isDark ? 0.76 : 0.82)
          : scheme.surfaceContainerLow,
      contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(999),
        borderSide: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: isDark ? 0.26 : 0.38),
        ),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(999),
        borderSide: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: isDark ? 0.26 : 0.38),
        ),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(999),
        borderSide: BorderSide(
          color: scheme.primary.withValues(alpha: 0.78),
          width: 1.4,
        ),
      ),
    );
  }

  static final Map<String, ThemeData> _themeCache = <String, ThemeData>{};

  static ThemeData build({
    required Brightness brightness,
    required AppAccentSeed accentSeed,
    Color? customSeedColor,
    bool hasWallpaper = false,
  }) {
    final seedArgb = customSeedColor?.toARGB32() ?? 0;
    final cacheKey = '${brightness.name}:${accentSeed.id}:$seedArgb:$hasWallpaper';
    final cached = _themeCache[cacheKey];
    if (cached != null) return cached;
    if (_themeCache.length >= 16) {
      _themeCache.clear();
    }

    final isDark = brightness == Brightness.dark;
    final effectiveSeed = customSeedColor ?? accentSeed.seedColor;
    final colorScheme = ColorScheme.fromSeed(
      seedColor: effectiveSeed,
      brightness: brightness,
      dynamicSchemeVariant: customSeedColor != null
          ? DynamicSchemeVariant.vibrant
          : DynamicSchemeVariant.tonalSpot,
    );

    final rawBaseSurface =
        isDark ? const Color(0xFF101216) : const Color(0xFFF7F9FC);
    final rawContainer =
        isDark ? const Color(0xFF171A20) : const Color(0xFFEEF2F8);
    final rawCard =
        isDark ? const Color(0xFF1B1F27) : const Color(0xFFFFFFFF);

    // Whisper-subtle tonal tinting from the wallpaper seed makes cards & bars
    // harmonize naturally with custom anime/photo backgrounds.
    final tintStrength = customSeedColor != null ? (isDark ? 0.08 : 0.05) : 0.0;
    final baseSurface = Color.lerp(
      rawBaseSurface,
      colorScheme.primaryContainer,
      tintStrength,
    )!;
    final surfaceContainer = Color.lerp(
      rawContainer,
      colorScheme.primaryContainer,
      tintStrength * 1.15,
    )!;
    final surfaceCard = Color.lerp(
      rawCard,
      colorScheme.primaryContainer,
      tintStrength * 0.75,
    )!;

    final scheme = colorScheme.copyWith(
      surface: baseSurface,
      surfaceContainerLowest: surfaceCard,
      surfaceContainerLow: surfaceContainer,
      surfaceContainer: Color.lerp(
        isDark ? const Color(0xFF1F242D) : const Color(0xFFE9EEF6),
        colorScheme.primaryContainer,
        tintStrength,
      )!,
      surfaceContainerHigh: Color.lerp(
        isDark ? const Color(0xFF262C37) : const Color(0xFFE1E8F2),
        colorScheme.primaryContainer,
        tintStrength * 1.2,
      )!,
    );

    final subtleBorder = hasWallpaper
        ? scheme.primary.withValues(alpha: isDark ? 0.24 : 0.20)
        : scheme.outlineVariant.withValues(alpha: isDark ? 0.22 : 0.36);

    final cardColor = hasWallpaper
        ? surfaceCard.withValues(alpha: isDark ? 0.78 : 0.80)
        : surfaceCard;
    final navBarColor = hasWallpaper
        ? surfaceCard.withValues(alpha: isDark ? 0.84 : 0.86)
        : surfaceCard;
    final navRailColor = hasWallpaper
        ? surfaceContainer.withValues(alpha: isDark ? 0.80 : 0.82)
        : surfaceContainer;

    const sharedTransitions = PageTransitionsTheme(
      builders: {
        TargetPlatform.android: FolilumeSharedAxisTransitionsBuilder(),
        TargetPlatform.iOS: FolilumeSharedAxisTransitionsBuilder(),
        TargetPlatform.macOS: FolilumeSharedAxisTransitionsBuilder(),
        TargetPlatform.windows: FolilumeSharedAxisTransitionsBuilder(),
        TargetPlatform.linux: FolilumeSharedAxisTransitionsBuilder(),
      },
    );

    final theme = ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: baseSurface,
      splashFactory: InkSparkle.splashFactory,
      pageTransitionsTheme: sharedTransitions,
      appBarTheme: AppBarTheme(
        backgroundColor: baseSurface,
        foregroundColor: scheme.onSurface,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(
          color: scheme.onSurface,
          fontSize: 19,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.2,
        ),
      ),
      cardTheme: CardThemeData(
        color: cardColor,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: subtleBorder),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: surfaceCard,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: surfaceCard,
        surfaceTintColor: Colors.transparent,
        dragHandleColor: scheme.outlineVariant,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: subtleBorder,
        thickness: 0.75,
        space: 1,
      ),
      expansionTileTheme: ExpansionTileThemeData(
        shape: const Border(),
        collapsedShape: const Border(),
        tilePadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
        childrenPadding: const EdgeInsets.only(bottom: 8),
        iconColor: scheme.onSurfaceVariant,
        collapsedIconColor: scheme.onSurfaceVariant,
      ),
      listTileTheme: ListTileThemeData(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        iconColor: scheme.onSurfaceVariant,
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        elevation: 2,
      ),
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: navRailColor,
        indicatorColor: scheme.primaryContainer,
        indicatorShape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
        labelType: NavigationRailLabelType.all,
        selectedLabelTextStyle: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: scheme.primary,
        ),
        unselectedLabelTextStyle: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w500,
          color: scheme.onSurfaceVariant,
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: navBarColor,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        indicatorColor: scheme.primaryContainer,
        height: 66,
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          shape: const StadiumBorder(),
          elevation: 0,
          animationDuration: FolilumeMotion.microDuration,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          shape: const StadiumBorder(),
          side: BorderSide(color: subtleBorder),
          animationDuration: FolilumeMotion.microDuration,
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          shape: const StadiumBorder(),
          animationDuration: FolilumeMotion.microDuration,
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          animationDuration: FolilumeMotion.microDuration,
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          ),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.standard,
          textStyle: const WidgetStatePropertyAll(
            TextStyle(fontSize: 13.5, height: 1.15, fontWeight: FontWeight.w600),
          ),
        ),
      ),
      chipTheme: ChipThemeData(
        shape: const StadiumBorder(),
        showCheckmark: false,
        side: BorderSide(color: subtleBorder),
        labelStyle: TextStyle(
          fontSize: 13,
          color: scheme.onSurface,
        ),
      ),
      sliderTheme: SliderThemeData(
        trackHeight: 4,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7.5),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 15),
        activeTrackColor: scheme.primary,
        thumbColor: scheme.primary,
        inactiveTrackColor: scheme.surfaceContainerHigh,
      ),
      // Clean rounded-rectangle default for forms & multiline dialogs
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surfaceContainer,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: subtleBorder),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: subtleBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: scheme.primary, width: 1.4),
        ),
      ),
    );
    _themeCache[cacheKey] = theme;
    return theme;
  }
}
