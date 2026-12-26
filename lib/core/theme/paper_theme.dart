import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:material_ui/material_ui.dart';

/// Reading paper & eye-care theme presets (classic white, kraft paper, warm yellow, dark, OLED black, etc.).
@immutable
class PaperPreset {
  const PaperPreset({
    required this.id,
    required this.name,
    required this.background,
    required this.foreground,
    required this.mutedForeground,
    required this.accent,
    required this.isDark,
    this.grainOpacity = 0.0,
    this.hasKraftFibers = false,
    this.mediaColorMatrix,
  });

  final String id;
  final String name;
  final Color background;
  final Color foreground;
  final Color mutedForeground;
  final Color accent;
  final bool isDark;
  final double grainOpacity;
  final bool hasKraftFibers;

  /// Optional 4x5 color matrix applied to PDF & CBZ comic pages so fixed-layout
  /// content also adapts to Kraft paper, Warm yellow, or Night inversion.
  final List<double>? mediaColorMatrix;

  static const classicWhite = PaperPreset(
    id: 'white',
    name: '经典白',
    background: Color(0xFFFAFAFA),
    foreground: Color(0xFF1F1F1F),
    mutedForeground: Color(0xFF666A70),
    accent: Color(0xFF1A73E8),
    isDark: false,
  );

  static const kraftPaper = PaperPreset(
    id: 'kraft',
    name: '牛皮纸',
    background: Color(0xFFE4D0B1),
    foreground: Color(0xFF352414),
    mutedForeground: Color(0xFF6D5239),
    accent: Color(0xFF8B4A18),
    isDark: false,
    grainOpacity: 0.16,
    hasKraftFibers: true,
    // Maps pure white to warm Kraft tone while keeping ink crisp
    mediaColorMatrix: <double>[
      0.89, 0, 0, 0, 0,
      0, 0.81, 0, 0, 0,
      0, 0, 0.69, 0, 0,
      0, 0, 0, 1, 0,
    ],
  );

  static const warmYellow = PaperPreset(
    id: 'warm',
    name: '护眼暖黄',
    background: Color(0xFFF5EBD6),
    foreground: Color(0xFF332A20),
    mutedForeground: Color(0xFF766754),
    accent: Color(0xFF9A5B13),
    isDark: false,
    grainOpacity: 0.08,
    mediaColorMatrix: <double>[
      0.96, 0, 0, 0, 0,
      0, 0.92, 0, 0, 0,
      0, 0, 0.84, 0, 0,
      0, 0, 0, 1, 0,
    ],
  );

  static const parchment = PaperPreset(
    id: 'parchment',
    name: '羊皮古卷',
    background: Color(0xFFECE0C8),
    foreground: Color(0xFF3A2E22),
    mutedForeground: Color(0xFF74624D),
    accent: Color(0xFF7F4F24),
    isDark: false,
    grainOpacity: 0.12,
    hasKraftFibers: true,
    mediaColorMatrix: <double>[
      0.93, 0, 0, 0, 0,
      0, 0.88, 0, 0, 0,
      0, 0, 0.78, 0, 0,
      0, 0, 0, 1, 0,
    ],
  );

  static const sageGreen = PaperPreset(
    id: 'sage',
    name: '松烟灰绿',
    background: Color(0xFFDCE7DD),
    foreground: Color(0xFF203124),
    mutedForeground: Color(0xFF526957),
    accent: Color(0xFF146C2E),
    isDark: false,
    grainOpacity: 0.06,
    mediaColorMatrix: <double>[
      0.86, 0, 0, 0, 0,
      0, 0.91, 0, 0, 0,
      0, 0, 0.87, 0, 0,
      0, 0, 0, 1, 0,
    ],
  );

  static const softDark = PaperPreset(
    id: 'dark',
    name: '柔暗黑',
    background: Color(0xFF1C1B1F),
    foreground: Color(0xFFE3E1E6),
    mutedForeground: Color(0xFF9E9BA5),
    accent: Color(0xFF8AB4F8),
    isDark: true,
    grainOpacity: 0.03,
    mediaColorMatrix: <double>[
      -0.86, 0, 0, 0, 232,
      0, -0.86, 0, 0, 230,
      0, 0, -0.86, 0, 235,
      0, 0, 0, 1, 0,
    ],
  );

  static const oledBlack = PaperPreset(
    id: 'oled',
    name: 'OLED 纯黑',
    background: Color(0xFF000000),
    foreground: Color(0xFFBCB9C2),
    mutedForeground: Color(0xFF7D7A84),
    accent: Color(0xFF8AB4F8),
    isDark: true,
    mediaColorMatrix: <double>[
      -0.82, 0, 0, 0, 210,
      0, -0.82, 0, 0, 208,
      0, 0, -0.82, 0, 214,
      0, 0, 0, 1, 0,
    ],
  );

  static const List<PaperPreset> presets = [
    classicWhite,
    kraftPaper,
    warmYellow,
    parchment,
    sageGreen,
    softDark,
    oledBlack,
  ];

  static PaperPreset fromId(String? id) {
    return presets.firstWhere(
      (p) => p.id == id,
      orElse: () => kraftPaper,
    );
  }
}

/// Renders realistic paper background with GPU-batched procedural kraft fibers
/// and micro-grain, strictly isolated in a static [RepaintBoundary] so paging
/// and overlays run at locked 120fps.
class PaperBackground extends StatelessWidget {
  const PaperBackground({
    super.key,
    required this.preset,
    required this.child,
  });

  final PaperPreset preset;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        AnimatedContainer(
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
          color: preset.background,
        ),
        if (preset.grainOpacity > 0 || preset.hasKraftFibers)
          RepaintBoundary(
            child: IgnorePointer(
              child: CustomPaint(
                isComplex: true,
                willChange: false,
                painter: _PaperTexturePainter(
                  isDark: preset.isDark,
                  grainOpacity: preset.grainOpacity,
                  hasKraftFibers: preset.hasKraftFibers,
                ),
              ),
            ),
          ),
        child,
      ],
    );
  }
}

class _CachedPaperGeometry {
  _CachedPaperGeometry({
    required this.size,
    required this.hasKraftFibers,
    required this.darkPoints,
    required this.lightPoints,
    required this.fiberPath,
  });

  final Size size;
  final bool hasKraftFibers;
  final List<Offset> darkPoints;
  final List<Offset> lightPoints;
  final Path? fiberPath;
}

class _PaperTexturePainter extends CustomPainter {
  const _PaperTexturePainter({
    required this.isDark,
    required this.grainOpacity,
    required this.hasKraftFibers,
  });

  final bool isDark;
  final double grainOpacity;
  final bool hasKraftFibers;

  static final Map<String, _CachedPaperGeometry> _geometryCache = {};

  static _CachedPaperGeometry _getGeometry(Size size, bool hasKraftFibers) {
    final w = (size.width / 16).round() * 16;
    final h = (size.height / 16).round() * 16;
    final key = '$w:$h:$hasKraftFibers';
    final cached = _geometryCache[key];
    if (cached != null) return cached;

    if (_geometryCache.length > 8) {
      _geometryCache.clear();
    }

    final rng = math.Random(42);
    final speckleCount =
        (size.width * size.height / 2100).clamp(140, 620).toInt();
    final darkPoints = <Offset>[];
    final lightPoints = <Offset>[];

    for (var i = 0; i < speckleCount; i++) {
      final pt = Offset(
        rng.nextDouble() * size.width,
        rng.nextDouble() * size.height,
      );
      if (i.isEven) {
        darkPoints.add(pt);
      } else {
        lightPoints.add(pt);
      }
    }

    Path? fiberPath;
    if (hasKraftFibers) {
      final path = Path();
      final fiberCount =
          (size.width * size.height / 10500).clamp(36, 120).toInt();
      for (var i = 0; i < fiberCount; i++) {
        final sx = rng.nextDouble() * size.width;
        final sy = rng.nextDouble() * size.height;
        final angle = rng.nextDouble() * math.pi * 2;
        final len = 4.0 + rng.nextDouble() * 11.0;
        final ex = sx + math.cos(angle) * len;
        final ey = sy + math.sin(angle) * len;
        final cx = (sx + ex) / 2 + (rng.nextDouble() - 0.5) * 3;
        final cy = (sy + ey) / 2 + (rng.nextDouble() - 0.5) * 3;
        path
          ..moveTo(sx, sy)
          ..quadraticBezierTo(cx, cy, ex, ey);
      }
      fiberPath = path;
    }

    final geom = _CachedPaperGeometry(
      size: size,
      hasKraftFibers: hasKraftFibers,
      darkPoints: darkPoints,
      lightPoints: lightPoints,
      fiberPath: fiberPath,
    );
    _geometryCache[key] = geom;
    return geom;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    // Soft vignette warmth for organic paper feel
    if (hasKraftFibers && !isDark) {
      final vignette = RadialGradient(
        center: const Alignment(-0.2, -0.3),
        radius: 1.15,
        colors: [
          const Color(0xFFFFF8EC).withValues(alpha: 0.22),
          Colors.transparent,
          const Color(0xFF7D5428).withValues(alpha: 0.08),
        ],
        stops: const [0.0, 0.65, 1.0],
      );
      canvas.drawRect(
        Offset.zero & size,
        Paint()..shader = vignette.createShader(Offset.zero & size),
      );
    }

    final geom = _getGeometry(size, hasKraftFibers);

    // 2 batched drawPoints calls instead of 600+ individual drawCircle calls
    final darkSpeckle = Paint()
      ..color = (isDark ? Colors.white : const Color(0xFF5A3D1E))
          .withValues(alpha: grainOpacity * 0.45)
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round;
    final lightSpeckle = Paint()
      ..color = (isDark ? Colors.black : const Color(0xFFFFF7E8))
          .withValues(alpha: grainOpacity * 0.5)
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round;

    canvas.drawPoints(ui.PointMode.points, geom.darkPoints, darkSpeckle);
    canvas.drawPoints(ui.PointMode.points, geom.lightPoints, lightSpeckle);

    // Single combined drawPath call for all kraft fibers
    if (geom.fiberPath != null) {
      final fiberPaint = Paint()
        ..color = const Color(0xFF6B4823).withValues(alpha: grainOpacity * 0.55)
        ..strokeWidth = 0.75
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      canvas.drawPath(geom.fiberPath!, fiberPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _PaperTexturePainter oldDelegate) {
    return oldDelegate.isDark != isDark ||
        oldDelegate.grainOpacity != grainOpacity ||
        oldDelegate.hasKraftFibers != hasKraftFibers;
  }
}
