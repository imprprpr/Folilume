import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:screen_brightness/screen_brightness.dart';

/// Cross-platform brightness service:
/// - Android: uses hardware app-level window brightness (restored on exit)
/// - Windows / macOS: attempts native brightness, seamlessly backed by software
///   dimming overlay so external desktop monitors always respond smoothly.
class BrightnessService {
  BrightnessService._();
  static final instance = BrightnessService._();

  final ScreenBrightness _plugin = ScreenBrightness.instance;

  bool get _supportsHardwareWindowBrightness => !kIsWeb && Platform.isAndroid;

  Future<void> applyReaderBrightness(double brightness) async {
    final clamped = brightness.clamp(0.05, 1.0);
    if (!_supportsHardwareWindowBrightness) return;
    try {
      // Below 0.15 we pin hardware backlight to minimum and let the software
      // dim overlay handle ultra-dim night reading without flicker.
      final hw = clamped < 0.15 ? 0.05 : clamped;
      await _plugin.setApplicationScreenBrightness(hw);
    } catch (_) {
      // Safely ignore on emulators/unsupported devices; software overlay remains active.
    }
  }

  Future<void> resetReaderBrightness() async {
    if (!_supportsHardwareWindowBrightness) return;
    try {
      await _plugin.resetApplicationScreenBrightness();
    } catch (_) {
      // No-op
    }
  }

  /// Computes software dimming opacity so Windows/macOS and Android ultra-dim
  /// modes both feel smooth and responsive.
  double computeSoftwareDimOpacity(double brightness) {
    final clamped = brightness.clamp(0.10, 1.0);
    if (_supportsHardwareWindowBrightness) {
      if (clamped >= 0.15) return 0.0;
      return ((0.15 - clamped) / 0.15 * 0.55).clamp(0.0, 0.55);
    }
    // Desktop smooth software dimmer
    return ((1.0 - clamped) * 0.78).clamp(0.0, 0.78);
  }
}

/// Overlay that applies GPU-composited software brightness dimming + smooth
/// warm eye-care light without repainting underlying reader content.
class ReadingLightingOverlay extends StatelessWidget {
  const ReadingLightingOverlay({
    super.key,
    required this.brightness,
    required this.warmLightEnabled,
    required this.child,
  });

  final double brightness;
  final bool warmLightEnabled;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final dimOpacity =
        BrightnessService.instance.computeSoftwareDimOpacity(brightness);

    return Stack(
      fit: StackFit.expand,
      children: [
        child,
        Positioned.fill(
          child: IgnorePointer(
            child: AnimatedOpacity(
              opacity: warmLightEnabled ? 0.14 : 0.0,
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              child: const ColoredBox(color: Color(0xFFFF9E2C)),
            ),
          ),
        ),
        Positioned.fill(
          child: IgnorePointer(
            child: AnimatedOpacity(
              opacity: dimOpacity,
              duration: const Duration(milliseconds: 90),
              curve: Curves.easeOut,
              child: const ColoredBox(color: Colors.black),
            ),
          ),
        ),
      ],
    );
  }
}
