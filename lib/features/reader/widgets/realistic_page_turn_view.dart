import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/models/book.dart';
import '../../../core/motion/folilume_motion.dart';
import '../../../core/theme/paper_theme.dart';

/// Renders paginated book pages with either:
/// - [PageTurnMode.slide]: silky smooth horizontal PageView sliding
/// - [PageTurnMode.curl]: 120fps zero-rebuild realistic paper curl with
///   velocity-inheriting spring settle, underside lighting & fold shadow
class RealisticPageTurnView extends StatefulWidget {
  const RealisticPageTurnView({
    super.key,
    required this.mode,
    required this.paper,
    required this.pageCount,
    required this.currentPage,
    required this.pageBuilder,
    required this.onPageChanged,
    required this.onCenterTap,
    this.onRequestNextChapter,
    this.onRequestPrevChapter,
  });

  final PageTurnMode mode;
  final PaperPreset paper;
  final int pageCount;
  final int currentPage;
  final Widget Function(BuildContext context, int pageIndex) pageBuilder;
  final ValueChanged<int> onPageChanged;
  final VoidCallback onCenterTap;
  final VoidCallback? onRequestNextChapter;
  final VoidCallback? onRequestPrevChapter;

  @override
  State<RealisticPageTurnView> createState() => RealisticPageTurnViewState();
}

class RealisticPageTurnViewState extends State<RealisticPageTurnView>
    with SingleTickerProviderStateMixin {
  static final SpringDescription _paperSettleSpring =
      SpringDescription.withDampingRatio(
        mass: 1.0,
        stiffness: 360.0,
        ratio: 1.0, // Critically damped: smooth velocity-inherited settle, zero rebound
      );

  late PageController _slideController;
  late AnimationController _curlController;

  // High-frequency curl state driven via ValueNotifier so top/bottom page trees
  // NEVER rebuild during 120fps drag or release animations!
  final ValueNotifier<({double progress, double touchY})> _curlFrame =
      ValueNotifier((progress: 0.0, touchY: 0.5));

  // _curlDirection: 1 = turning forward, -1 = turning backward, 0 = idle
  int _curlDirection = 0;
  double _dragStartX = 0.0;
  bool _animatingToFinish = false;

  @override
  void initState() {
    super.initState();
    _slideController = PageController(
      initialPage: widget.currentPage,
      keepPage: false,
    );
    _curlController =
        AnimationController(
            vsync: this,
            duration: const Duration(milliseconds: 340),
          )
          ..addListener(() {
            final v = _curlController.value.clamp(0.0, 1.0);
            _curlFrame.value = (progress: v, touchY: _curlFrame.value.touchY);
          })
          ..addStatusListener((status) {
            if (status == AnimationStatus.completed ||
                status == AnimationStatus.dismissed) {
              final dir = _curlDirection;
              final shouldCommit =
                  _animatingToFinish && _curlController.value >= 0.95;
              if (_curlDirection != 0) {
                setState(() {
                  _curlDirection = 0;
                  _animatingToFinish = false;
                });
              }
              _curlFrame.value = (progress: 0.0, touchY: 0.5);

              if (shouldCommit) {
                if (dir > 0) {
                  if (widget.currentPage < widget.pageCount - 1) {
                    widget.onPageChanged(widget.currentPage + 1);
                  } else {
                    widget.onRequestNextChapter?.call();
                  }
                } else if (dir < 0) {
                  if (widget.currentPage > 0) {
                    widget.onPageChanged(widget.currentPage - 1);
                  } else {
                    widget.onRequestPrevChapter?.call();
                  }
                }
              }
            }
          });
  }

  @override
  void didUpdateWidget(covariant RealisticPageTurnView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mode != widget.mode ||
        oldWidget.pageCount != widget.pageCount) {
      _curlController.stop();
      _curlDirection = 0;
      _animatingToFinish = false;
    }
    if (widget.mode == PageTurnMode.slide &&
        (oldWidget.mode != widget.mode ||
            oldWidget.currentPage != widget.currentPage ||
            oldWidget.pageCount != widget.pageCount)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            !_slideController.hasClients ||
            widget.mode != PageTurnMode.slide) {
          return;
        }
        final target = widget.currentPage
            .clamp(0, math.max(0, widget.pageCount - 1))
            .toInt();
        if (_slideController.page?.round() != target) {
          _slideController.jumpToPage(target);
        }
      });
    }
  }

  @override
  void dispose() {
    _slideController.dispose();
    _curlController.dispose();
    _curlFrame.dispose();
    super.dispose();
  }

  /// Programmatically advance one page (used by keyboard arrows & right-edge tap).
  void turnNextPage() {
    if (widget.mode == PageTurnMode.slide) {
      if (widget.currentPage < widget.pageCount - 1) {
        HapticFeedback.selectionClick();
        _slideController.animateToPage(
          widget.currentPage + 1,
          duration: const Duration(milliseconds: 300),
          curve: FolilumeMotion.emphasizedDecelerate,
        );
      } else {
        widget.onRequestNextChapter?.call();
      }
      return;
    }

    // Curl mode
    if (_curlController.isAnimating) return;
    if (widget.currentPage >= widget.pageCount - 1 &&
        widget.onRequestNextChapter == null) {
      return;
    }
    HapticFeedback.selectionClick();
    _curlFrame.value = (progress: 0.0, touchY: 0.54);
    setState(() {
      _curlDirection = 1;
      _animatingToFinish = true;
    });
    _curlController.animateTo(
      1.0,
      duration: const Duration(milliseconds: 360),
      curve: FolilumeMotion.emphasizedDecelerate,
    );
  }

  /// Programmatically go back one page (used by keyboard arrows & left-edge tap).
  void turnPrevPage() {
    if (widget.mode == PageTurnMode.slide) {
      if (widget.currentPage > 0) {
        HapticFeedback.selectionClick();
        _slideController.animateToPage(
          widget.currentPage - 1,
          duration: const Duration(milliseconds: 300),
          curve: FolilumeMotion.emphasizedDecelerate,
        );
      } else {
        widget.onRequestPrevChapter?.call();
      }
      return;
    }

    if (_curlController.isAnimating) return;
    if (widget.currentPage <= 0 && widget.onRequestPrevChapter == null) {
      return;
    }
    HapticFeedback.selectionClick();
    _curlFrame.value = (progress: 0.0, touchY: 0.54);
    setState(() {
      _curlDirection = -1;
      _animatingToFinish = true;
    });
    _curlController.animateTo(
      1.0,
      duration: const Duration(milliseconds: 360),
      curve: FolilumeMotion.emphasizedDecelerate,
    );
  }

  void _handleTapZone(TapUpDetails details, double width) {
    final x = details.localPosition.dx;
    if (x < width * 0.27) {
      turnPrevPage();
    } else if (x > width * 0.73) {
      turnNextPage();
    } else {
      widget.onCenterTap();
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final height = constraints.maxHeight;

        if (widget.mode == PageTurnMode.slide) {
          return _buildSlideMode(width);
        }
        return _buildCurlMode(width, height);
      },
    );
  }

  Widget _buildSlideMode(double width) {
    return NotificationListener<OverscrollNotification>(
      onNotification: (notification) {
        if (notification.overscroll > 28 &&
            widget.currentPage >= widget.pageCount - 1) {
          widget.onRequestNextChapter?.call();
        } else if (notification.overscroll < -28 && widget.currentPage <= 0) {
          widget.onRequestPrevChapter?.call();
        }
        return false;
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTapUp: (d) => _handleTapZone(d, width),
        child: PageView.builder(
          controller: _slideController,
          itemCount: math.max(1, widget.pageCount),
          physics: const BouncingScrollPhysics(),
          onPageChanged: widget.onPageChanged,
          itemBuilder: (context, index) => RepaintBoundary(
            child: PaperBackground(
              preset: widget.paper,
              child: widget.pageBuilder(context, index),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCurlMode(double width, double height) {
    final safeCurrent = widget.currentPage
        .clamp(0, math.max(0, widget.pageCount - 1))
        .toInt();
    final hasNext = safeCurrent < widget.pageCount - 1;
    final hasPrev = safeCurrent > 0;

    // Pre-build static RepaintBoundary surfaces ONCE when curl starts so
    // dragging/settling at 120fps NEVER rebuilds page text or paper grain!
    Widget buildPageSurface(int? index, {String? boundaryHint}) {
      if (index != null) {
        return RepaintBoundary(
          child: PaperBackground(
            preset: widget.paper,
            child: widget.pageBuilder(context, index),
          ),
        );
      }
      return RepaintBoundary(
        child: PaperBackground(
          preset: widget.paper,
          child: Center(
            child: Text(
              boundaryHint ?? '',
              style: TextStyle(
                color: widget.paper.mutedForeground,
                fontSize: 15,
              ),
            ),
          ),
        ),
      );
    }

    final isActiveCurl = _curlDirection != 0;
    late final Widget topPage;
    late final Widget bottomPage;

    if (!isActiveCurl) {
      topPage = buildPageSurface(safeCurrent);
      bottomPage = const SizedBox.shrink();
    } else if (_curlDirection > 0) {
      topPage = buildPageSurface(safeCurrent);
      bottomPage = buildPageSurface(
        hasNext ? safeCurrent + 1 : null,
        boundaryHint: widget.onRequestNextChapter != null
            ? '松开进入下一章 →'
            : '已是最后一页',
      );
    } else {
      topPage = buildPageSurface(
        hasPrev ? safeCurrent - 1 : null,
        boundaryHint: widget.onRequestPrevChapter != null
            ? '← 松开返回上一章'
            : '已是第一页',
      );
      bottomPage = buildPageSurface(safeCurrent);
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (d) => _handleTapZone(d, width),
      onHorizontalDragStart: (details) {
        if (_curlController.isAnimating) return;
        _dragStartX = details.localPosition.dx;
        final touchY = (details.localPosition.dy / height).clamp(0.15, 0.85);
        _curlFrame.value = (
          progress: _curlFrame.value.progress,
          touchY: touchY,
        );
      },
      onHorizontalDragUpdate: (details) {
        if (_curlController.isAnimating) return;
        final dx = details.localPosition.dx - _dragStartX;
        final touchY = (details.localPosition.dy / height).clamp(0.15, 0.85);

        if (_curlDirection == 0) {
          if (dx < -6 && (hasNext || widget.onRequestNextChapter != null)) {
            setState(() => _curlDirection = 1);
          } else if (dx > 6 &&
              (hasPrev || widget.onRequestPrevChapter != null)) {
            setState(() => _curlDirection = -1);
          }
        }

        if (_curlDirection == 1) {
          final p = (-dx / (width * 0.85)).clamp(0.0, 1.0);
          _curlFrame.value = (progress: p, touchY: touchY);
        } else if (_curlDirection == -1) {
          final p = (dx / (width * 0.85)).clamp(0.0, 1.0);
          _curlFrame.value = (progress: p, touchY: touchY);
        }
      },
      onHorizontalDragEnd: (details) {
        if (_curlDirection == 0) return;
        final vx = details.primaryVelocity ?? 0.0;
        final currentP = _curlFrame.value.progress;
        final committed =
            (_curlDirection == 1 && (currentP > 0.24 || vx < -320)) ||
            (_curlDirection == -1 && (currentP > 0.24 || vx > 320));

        _animatingToFinish = committed;
        final normVelocity =
            ((_curlDirection == 1 ? -vx : vx) / math.max(width * 0.85, 1.0))
                .clamp(-6.0, 6.0);
        final target = committed ? 1.0 : 0.0;

        if (committed) {
          HapticFeedback.selectionClick();
        }
        // Real spring simulation inheriting the user's exact finger velocity!
        final sim = SpringSimulation(
          _paperSettleSpring,
          currentP,
          target,
          normVelocity,
        );
        _curlController.animateWith(sim);
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (isActiveCurl) Positioned.fill(child: bottomPage),
          Positioned.fill(
            child: isActiveCurl
                ? ValueListenableBuilder<({double progress, double touchY})>(
                    valueListenable: _curlFrame,
                    child: topPage,
                    builder: (context, frame, cachedTop) {
                      final peelFraction = _curlDirection > 0
                          ? frame.progress
                          : (1.0 - frame.progress);
                      return ClipPath(
                        clipper: _PageCurlClipper(
                          peelFraction: peelFraction,
                          touchYFraction: frame.touchY,
                        ),
                        child: cachedTop,
                      );
                    },
                  )
                : topPage,
          ),
          if (isActiveCurl)
            Positioned.fill(
              child: IgnorePointer(
                child:
                    ValueListenableBuilder<({double progress, double touchY})>(
                      valueListenable: _curlFrame,
                      builder: (context, frame, _) {
                        final peelFraction = _curlDirection > 0
                            ? frame.progress
                            : (1.0 - frame.progress);
                        return CustomPaint(
                          painter: _PageCurlLightingPainter(
                            peelFraction: peelFraction,
                            touchYFraction: frame.touchY,
                            paper: widget.paper,
                          ),
                        );
                      },
                    ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Clips the top turning page along a subtly curved paper spine that tracks the drag.
class _PageCurlClipper extends CustomClipper<Path> {
  const _PageCurlClipper({
    required this.peelFraction,
    required this.touchYFraction,
  });

  final double peelFraction;
  final double touchYFraction;

  @override
  Path getClip(Size size) {
    final foldX = size.width * (1.0 - peelFraction);
    // Subtle natural slant depending on whether finger grabs upper or lower edge
    final slant =
        (touchYFraction - 0.5) *
        size.width *
        0.14 *
        math.sin(peelFraction * math.pi);
    final topX = (foldX + slant).clamp(-40.0, size.width + 40.0);
    final bottomX = (foldX - slant).clamp(-40.0, size.width + 40.0);
    final midBend = 14.0 * math.sin(peelFraction * math.pi);

    return Path()
      ..moveTo(0, 0)
      ..lineTo(topX, 0)
      ..quadraticBezierTo(
        foldX + midBend,
        size.height * touchYFraction,
        bottomX,
        size.height,
      )
      ..lineTo(0, size.height)
      ..close();
  }

  @override
  bool shouldReclip(covariant _PageCurlClipper oldClipper) {
    return oldClipper.peelFraction != peelFraction ||
        oldClipper.touchYFraction != touchYFraction;
  }
}

/// Paints the curled paper back-face, cylindrical highlight, and realistic drop shadow.
class _PageCurlLightingPainter extends CustomPainter {
  const _PageCurlLightingPainter({
    required this.peelFraction,
    required this.touchYFraction,
    required this.paper,
  });

  final double peelFraction;
  final double touchYFraction;
  final PaperPreset paper;

  @override
  void paint(Canvas canvas, Size size) {
    final foldX = size.width * (1.0 - peelFraction);
    final arch = math.sin(peelFraction * math.pi);
    if (arch <= 0.005) return;

    final slant = (touchYFraction - 0.5) * size.width * 0.14 * arch;
    final topX = foldX + slant;
    final bottomX = foldX - slant;
    final midBend = 14.0 * arch;

    // Curled flap width grows gracefully in mid-turn then narrows as page settles
    final flapWidth = (size.width * 0.22 * arch).clamp(16.0, 145.0);
    final shadowWidth = (size.width * 0.15 * arch).clamp(14.0, 96.0);

    // 1. Cast drop shadow on the revealed bottom page (right of the fold)
    final shadowPath = Path()
      ..moveTo(topX, 0)
      ..lineTo(topX + shadowWidth, 0)
      ..quadraticBezierTo(
        foldX + midBend + shadowWidth,
        size.height * touchYFraction,
        bottomX + shadowWidth,
        size.height,
      )
      ..lineTo(bottomX, size.height)
      ..quadraticBezierTo(
        foldX + midBend,
        size.height * touchYFraction,
        topX,
        0,
      )
      ..close();

    final shadowRect = Rect.fromLTRB(
      math.min(topX, bottomX) - 4,
      0,
      math.max(topX, bottomX) + shadowWidth + 16,
      size.height,
    );
    canvas.drawPath(
      shadowPath,
      Paint()
        ..shader = LinearGradient(
          colors: [
            Colors.black.withValues(alpha: paper.isDark ? 0.52 : 0.28),
            Colors.black.withValues(alpha: paper.isDark ? 0.18 : 0.09),
            Colors.transparent,
          ],
          stops: const [0.0, 0.42, 1.0],
        ).createShader(shadowRect),
    );

    // 2. Curled paper back-face (left of the fold edge) with cylindrical shading
    final backPath = Path()
      ..moveTo(topX - flapWidth, 0)
      ..lineTo(topX, 0)
      ..quadraticBezierTo(
        foldX + midBend,
        size.height * touchYFraction,
        bottomX,
        size.height,
      )
      ..lineTo(bottomX - flapWidth, size.height)
      ..quadraticBezierTo(
        foldX + midBend - flapWidth * 0.85,
        size.height * touchYFraction,
        topX - flapWidth,
        0,
      )
      ..close();

    final baseBg = paper.background;
    final hsl = HSLColor.fromColor(baseBg);
    final shadowSide = hsl
        .withLightness(
          (hsl.lightness - (paper.isDark ? 0.03 : 0.11)).clamp(0.0, 1.0),
        )
        .toColor();
    final highlightSide = hsl
        .withLightness(
          (hsl.lightness + (paper.isDark ? 0.09 : 0.06)).clamp(0.0, 1.0),
        )
        .toColor();

    final backRect = Rect.fromLTRB(
      math.min(topX, bottomX) - flapWidth - 8,
      0,
      math.max(topX, bottomX) + 16,
      size.height,
    );
    canvas.drawPath(
      backPath,
      Paint()
        ..shader = LinearGradient(
          colors: [
            shadowSide.withValues(alpha: 0.94),
            highlightSide.withValues(alpha: 0.98),
            shadowSide.withValues(alpha: 0.96),
          ],
          stops: const [0.0, 0.58, 1.0],
        ).createShader(backRect),
    );

    // 3. Soft shadow on the left outer edge of the curled flap
    final leftLipPath = Path()
      ..moveTo(topX - flapWidth - 18, 0)
      ..lineTo(topX - flapWidth, 0)
      ..quadraticBezierTo(
        foldX + midBend - flapWidth * 0.85,
        size.height * touchYFraction,
        bottomX - flapWidth,
        size.height,
      )
      ..lineTo(bottomX - flapWidth - 18, size.height)
      ..close();

    canvas.drawPath(
      leftLipPath,
      Paint()
        ..shader =
            LinearGradient(
              colors: [
                Colors.transparent,
                Colors.black.withValues(alpha: paper.isDark ? 0.30 : 0.14),
              ],
            ).createShader(
              Rect.fromLTRB(
                math.min(topX, bottomX) - flapWidth - 20,
                0,
                math.max(topX, bottomX) - flapWidth + 10,
                size.height,
              ),
            ),
    );

    // 4. Crisp subtle paper spine highlight along the curl crease
    final creasePath = Path()
      ..moveTo(topX, 0)
      ..quadraticBezierTo(
        foldX + midBend,
        size.height * touchYFraction,
        bottomX,
        size.height,
      );
    canvas.drawPath(
      creasePath,
      Paint()
        ..color = (paper.isDark ? Colors.white : Colors.black).withValues(
          alpha: paper.isDark ? 0.12 : 0.14,
        )
        ..strokeWidth = 1.0
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _PageCurlLightingPainter oldDelegate) {
    return oldDelegate.peelFraction != peelFraction ||
        oldDelegate.touchYFraction != touchYFraction ||
        oldDelegate.paper.id != paper.id;
  }
}
