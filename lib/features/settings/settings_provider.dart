import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/book.dart';
import '../../core/storage/store_provider.dart';
import '../../core/theme/wallpaper_theme_extractor.dart';

class SettingsNotifier extends Notifier<ReaderSettings> {
  Timer? _saveTimer;

  @override
  ReaderSettings build() {
    ref.onDispose(() {
      _saveTimer?.cancel();
    });
    _hydrate();
    return const ReaderSettings();
  }

  Future<void> _hydrate() async {
    final loaded = await ref.read(libraryStoreProvider).loadSettings();
    if (!ref.mounted) return;
    state = loaded;
  }

  /// Reloads persisted settings from storage (e.g. after P5 backup restore).
  Future<void> reload() async {
    _saveTimer?.cancel();
    await _hydrate();
  }

  void _update(ReaderSettings next, {bool immediate = false}) {
    if (next == state) return;
    state = next;
    _saveTimer?.cancel();
    if (immediate) {
      ref.read(libraryStoreProvider).saveSettings(next);
    } else {
      // Debounce rapid slider gestures (brightness/font size) so disk I/O
      // never interferes with 120fps animations.
      _saveTimer = Timer(const Duration(milliseconds: 320), () {
        ref.read(libraryStoreProvider).saveSettings(state);
      });
    }
  }

  void setDarkMode(bool value) =>
      _update(state.copyWith(darkMode: value), immediate: true);
  void setAccentSeed(String id) => _update(
    state.copyWith(accentSeedId: id, clearCustomAccentColor: true),
    immediate: true,
  );
  void setCustomAccentColor(int? colorValue) => _update(
    colorValue == null
        ? state.copyWith(clearCustomAccentColor: true)
        : state.copyWith(customAccentColorValue: colorValue),
    immediate: true,
  );
  void setBackgroundOpacity(double v) =>
      _update(state.copyWith(backgroundOpacity: v.clamp(0.15, 0.85)));
  void setBackgroundBlur(double v) =>
      _update(state.copyWith(backgroundBlur: v.clamp(0.0, 18.0)));
  void setAutoThemeFromWallpaper(bool enabled) {
    if (enabled && state.wallpaperPalette.isNotEmpty) {
      _update(
        state.copyWith(
          autoThemeFromWallpaper: true,
          customAccentColorValue: state.wallpaperPalette.first,
        ),
        immediate: true,
      );
    } else {
      _update(state.copyWith(autoThemeFromWallpaper: enabled), immediate: true);
    }
  }

  /// Imports a custom wallpaper (static or animated GIF/WebP), runs Monet-style
  /// color extraction, and automatically switches the app theme to match it.
  Future<WallpaperColorExtraction> applyCustomWallpaper({
    required Uint8List bytes,
    required String filename,
  }) async {
    final store = ref.read(libraryStoreProvider);
    final savedPath = await store.saveWallpaperBytes(bytes, filename);
    final extraction = await WallpaperThemeExtractor.extractFromBytes(bytes);
    final paletteInts = extraction.palette
        .map((c) => c.toARGB32())
        .toList(growable: false);

    _update(
      state.copyWith(
        customBackgroundPath: savedPath,
        wallpaperPalette: paletteInts,
        customAccentColorValue: state.autoThemeFromWallpaper
            ? extraction.seedColor.toARGB32()
            : state.customAccentColorValue,
      ),
      immediate: true,
    );
    return extraction;
  }

  Future<void> clearCustomWallpaper() async {
    await ref.read(libraryStoreProvider).clearWallpaperFiles();
    _update(
      state.copyWith(
        clearCustomBackground: true,
        clearCustomAccentColor: true,
        wallpaperPalette: const [],
      ),
      immediate: true,
    );
  }

  void setPaperPreset(String id) =>
      _update(state.copyWith(paperPresetId: id), immediate: true);
  void setBrightness(double v) =>
      _update(state.copyWith(brightness: v.clamp(0.10, 1.0)));
  void setWarmLight(bool v) =>
      _update(state.copyWith(warmLight: v), immediate: true);
  void setFontSize(double v) =>
      _update(state.copyWith(fontSize: v.clamp(13.0, 28.0)));
  void setLineHeight(double v) =>
      _update(state.copyWith(lineHeight: v.clamp(1.3, 2.3)), immediate: true);
  void setUseSerifFont(bool v) =>
      _update(state.copyWith(useSerifFont: v), immediate: true);
  void setTwoColumnDesktop(bool v) =>
      _update(state.copyWith(twoColumnDesktop: v), immediate: true);
  void setPageTurnMode(PageTurnMode m) =>
      _update(state.copyWith(pageTurnMode: m), immediate: true);
  void setComicLayout(ComicLayoutMode m) =>
      _update(state.copyWith(comicLayout: m), immediate: true);
  void setComicRtl(bool v) =>
      _update(state.copyWith(comicRtl: v), immediate: true);
  void setComicApplyPaperTint(bool v) =>
      _update(state.copyWith(comicApplyPaperTint: v), immediate: true);

  /// Sets the user-level global default User-Agent (whitespace-only clears to
  /// app built-in default). Never mutates stored [BookSource] configurations.
  void setDefaultUserAgent(String value) {
    final normalized = value.trim();
    if (normalized == state.defaultUserAgent) return;
    _update(state.copyWith(defaultUserAgent: normalized), immediate: true);
  }

  void resetDefaultUserAgent() => setDefaultUserAgent('');

  void setShelfSortMode(BookSortMode mode) =>
      _update(state.copyWith(shelfSortMode: mode), immediate: true);

  void setComicSortMode(BookSortMode mode) =>
      _update(state.copyWith(comicSortMode: mode), immediate: true);

  void setAutoCheckUpdates(bool enabled) =>
      _update(state.copyWith(autoCheckUpdates: enabled), immediate: true);

  void setIgnoredUpdateTag(String tag) =>
      _update(state.copyWith(ignoredUpdateTag: tag.trim()), immediate: true);
}

final settingsProvider = NotifierProvider<SettingsNotifier, ReaderSettings>(
  SettingsNotifier.new,
);
