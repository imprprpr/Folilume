import 'dart:ui';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Material 3 Expressive & Apple Fluid Interfaces inspired motion tokens.
/// Prioritizes real spring physics, GPU-only transforms, and zero-jank
/// compositing at 60/120Hz across Android, Windows, and macOS.
class FolilumeMotion {
  const FolilumeMotion._();

  // M3 Expressive Spring Descriptions (real physics, naturally interruptible)
  static final SpringDescription fastSpatialSpring =
      SpringDescription.withDampingRatio(
    mass: 1.0,
    stiffness: 900.0,
    ratio: 0.72,
  );

  static final SpringDescription defaultSpatialSpring =
      SpringDescription.withDampingRatio(
    mass: 1.0,
    stiffness: 420.0,
    ratio: 0.82,
  );

  static final SpringDescription gentleSpatialSpring =
      SpringDescription.withDampingRatio(
    mass: 1.0,
    stiffness: 260.0,
    ratio: 0.88,
  );

  // M3 Expressive Easing Curves
  static const Curve emphasizedDecelerate = Cubic(0.05, 0.70, 0.10, 1.00);
  static const Curve emphasizedAccelerate = Cubic(0.30, 0.00, 0.80, 0.15);
  static const Curve standardDecelerate = Curves.easeOutCubic;

  // Cohesive durations
  static const Duration microDuration = Duration(milliseconds: 150);
  static const Duration shortDuration = Duration(milliseconds: 220);
  static const Duration mediumDuration = Duration(milliseconds: 300);
  static const Duration routeDuration = Duration(milliseconds: 340);
  static const Duration routeReverseDuration = Duration(milliseconds: 280);
}

/// Seamless Material 3 Shared-Axis (Horizontal + Subtle Scale + Scrim) page
/// transition so every screen navigation feels continuously linked with zero flash.
class FolilumeSharedAxisTransitionsBuilder extends PageTransitionsBuilder {
  const FolilumeSharedAxisTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final enterCurve = CurvedAnimation(
      parent: animation,
      curve: FolilumeMotion.emphasizedDecelerate,
      reverseCurve: FolilumeMotion.emphasizedAccelerate,
    );
    final exitCurve = CurvedAnimation(
      parent: secondaryAnimation,
      curve: FolilumeMotion.emphasizedDecelerate,
      reverseCurve: FolilumeMotion.emphasizedAccelerate,
    );

    final primarySlide = Tween<Offset>(
      begin: const Offset(0.06, 0.0),
      end: Offset.zero,
    ).animate(enterCurve);

    final primaryScale = Tween<double>(
      begin: 0.968,
      end: 1.0,
    ).animate(enterCurve);

    final primaryFade = CurvedAnimation(
      parent: animation,
      curve: const Interval(0.0, 0.65, curve: Curves.easeOut),
      reverseCurve: const Interval(0.25, 1.0, curve: Curves.easeIn),
    );

    // Subtle parallax push-back on the underlying screen when a new route opens
    final secondarySlide = Tween<Offset>(
      begin: Offset.zero,
      end: const Offset(-0.04, 0.0),
    ).animate(exitCurve);

    final secondaryScale = Tween<double>(
      begin: 1.0,
      end: 0.972,
    ).animate(exitCurve);

    return SlideTransition(
      position: secondarySlide,
      child: ScaleTransition(
        scale: secondaryScale,
        child: FadeTransition(
          opacity: primaryFade,
          child: SlideTransition(
            position: primarySlide,
            child: ScaleTransition(
              scale: primaryScale,
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

/// Dedicated immersive zoom-in route for opening books from the shelf into
/// any reader, giving a tactile "dive into the page" continuity.
class FolilumeReaderRoute<T> extends PageRouteBuilder<T> {
  FolilumeReaderRoute({required WidgetBuilder builder})
      : super(
          transitionDuration: const Duration(milliseconds: 340),
          reverseTransitionDuration: const Duration(milliseconds: 280),
          pageBuilder: (context, animation, secondaryAnimation) =>
              builder(context),
          transitionsBuilder: (context, animation, secondaryAnimation, child) {
            final curved = CurvedAnimation(
              parent: animation,
              curve: FolilumeMotion.emphasizedDecelerate,
              reverseCurve: FolilumeMotion.emphasizedAccelerate,
            );
            final fade = CurvedAnimation(
              parent: animation,
              curve: const Interval(0.0, 0.60, curve: Curves.easeOut),
              reverseCurve: const Interval(0.30, 1.0, curve: Curves.easeIn),
            );
            final scale = Tween<double>(begin: 0.935, end: 1.0).animate(curved);
            final slide = Tween<Offset>(
              begin: const Offset(0.0, 0.025),
              end: Offset.zero,
            ).animate(curved);

            return FadeTransition(
              opacity: fade,
              child: SlideTransition(
                position: slide,
                child: ScaleTransition(
                  scale: scale,
                  child: child,
                ),
              ),
            );
          },
        );
}

/// Tactile spring-physics pressable wrapper for cards, book covers, pills, and
/// interactive surfaces. Drives GPU-only [Transform.scale] via a real
/// [SpringSimulation] so release rebounds organically at 120fps without layout work.
class FolilumeSpringPressable extends StatefulWidget {
  const FolilumeSpringPressable({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.pressedScale = 0.965,
    this.hoverScale = 1.016,
    this.borderRadius = const BorderRadius.all(Radius.circular(18)),
    this.enableHaptics = false,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double pressedScale;
  final double hoverScale;
  final BorderRadius borderRadius;
  final bool enableHaptics;

  @override
  State<FolilumeSpringPressable> createState() => _FolilumeSpringPressableState();
}

class _FolilumeSpringPressableState extends State<FolilumeSpringPressable>
    with SingleTickerProviderStateMixin {
  late final AnimationController _scaleController;
  bool _hovered = false;
  bool _pressed = false;

  @override
  void initState() {
    super.initState();
    _scaleController = AnimationController.unbounded(
      vsync: this,
      value: 1.0,
    );
  }

  @override
  void dispose() {
    _scaleController.dispose();
    super.dispose();
  }

  void _animateTo(double target, {bool fast = false}) {
    final spring = fast
        ? FolilumeMotion.fastSpatialSpring
        : FolilumeMotion.defaultSpatialSpring;
    final sim = SpringSimulation(
      spring,
      _scaleController.value,
      target,
      _scaleController.velocity,
    );
    _scaleController.animateWith(sim);
  }

  double get _restScale => _hovered ? widget.hoverScale : 1.0;

  void _handleHighlightChanged(bool highlighted) {
    if (_pressed == highlighted) return;
    _pressed = highlighted;
    if (highlighted) {
      _animateTo(widget.pressedScale, fast: true);
    } else {
      _animateTo(_restScale, fast: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null || widget.onLongPress != null;
    return MouseRegion(
      onEnter: (_) {
        if (!enabled || _hovered) return;
        _hovered = true;
        if (!_pressed) _animateTo(widget.hoverScale);
      },
      onExit: (_) {
        if (!_hovered) return;
        _hovered = false;
        if (!_pressed) _animateTo(1.0);
      },
      child: AnimatedBuilder(
        animation: _scaleController,
        builder: (context, child) => Transform.scale(
          scale: _scaleController.value,
          alignment: Alignment.center,
          child: child,
        ),
        child: Material(
          type: MaterialType.transparency,
          borderRadius: widget.borderRadius,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            borderRadius: widget.borderRadius,
            onHighlightChanged: enabled ? _handleHighlightChanged : null,
            onTap: widget.onTap == null
                ? null
                : () {
                    if (widget.enableHaptics) {
                      HapticFeedback.selectionClick();
                    }
                    widget.onTap!();
                  },
            onLongPress: widget.onLongPress == null
                ? null
                : () {
                    HapticFeedback.lightImpact();
                    widget.onLongPress!();
                  },
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

/// Preserves scroll position and state across top-level navigation tabs while
/// applying a silky directional shared-axis crossfade (no abrupt cut or rebuild).
class FluidTabSwitcher extends StatefulWidget {
  const FluidTabSwitcher({
    super.key,
    required this.currentIndex,
    required this.itemCount,
    required this.tabBuilder,
  });

  final int currentIndex;
  final int itemCount;
  final Widget Function(BuildContext context, int index) tabBuilder;

  @override
  State<FluidTabSwitcher> createState() => _FluidTabSwitcherState();
}

class _FluidTabSwitcherState extends State<FluidTabSwitcher>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Set<int> _activatedTabs;
  int _previousIndex = 0;
  int _direction = 1;

  @override
  void initState() {
    super.initState();
    _previousIndex = widget.currentIndex;
    _activatedTabs = <int>{widget.currentIndex};
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
      value: 1.0,
    );
  }

  @override
  void didUpdateWidget(covariant FluidTabSwitcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.currentIndex != oldWidget.currentIndex) {
      _direction = widget.currentIndex > oldWidget.currentIndex ? 1 : -1;
      _previousIndex = oldWidget.currentIndex;
      _activatedTabs.add(widget.currentIndex);
      _controller.forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final curved = CurvedAnimation(
      parent: _controller,
      curve: FolilumeMotion.emphasizedDecelerate,
    );

    return AnimatedBuilder(
      animation: curved,
      builder: (context, _) {
        final t = curved.value;
        final isAnimating = _controller.isAnimating;

        return Stack(
          fit: StackFit.expand,
          children: [
            for (int i = 0; i < widget.itemCount; i++)
              if (_activatedTabs.contains(i))
                _buildTabLayer(
                  index: i,
                  t: t,
                  isAnimating: isAnimating,
                ),
          ],
        );
      },
    );
  }

  Widget _buildTabLayer({
    required int index,
    required double t,
    required bool isAnimating,
  }) {
    final isCurrent = index == widget.currentIndex;
    final isOutgoing = isAnimating && index == _previousIndex && !isCurrent;
    final visible = isCurrent || isOutgoing;

    double opacity = 0.0;
    double dx = 0.0;
    double scale = 1.0;

    if (isCurrent) {
      opacity = t.clamp(0.0, 1.0);
      dx = (1.0 - t) * 16.0 * _direction;
      scale = 0.988 + 0.012 * t;
    } else if (isOutgoing) {
      opacity = (1.0 - t * 1.35).clamp(0.0, 1.0);
      dx = -t * 12.0 * _direction;
      scale = 1.0 - 0.012 * t;
    }

    return Offstage(
      offstage: !visible,
      child: ExcludeFocus(
        excluding: !isCurrent,
        child: IgnorePointer(
          ignoring: !isCurrent,
          child: RepaintBoundary(
            child: Opacity(
              opacity: visible ? opacity : 0.0,
              child: Transform.translate(
                offset: Offset(dx, 0),
                child: Transform.scale(
                  scale: scale,
                  alignment: Alignment.center,
                  child: widget.tabBuilder(context, index),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// GPU-composited frosted reader bar that slides & fades smoothly on screen,
/// and completely unmounts its [BackdropFilter] when hidden so reading runs at
/// zero blur GPU overhead.
class FluidOverlayBar extends StatefulWidget {
  const FluidOverlayBar({
    super.key,
    required this.visible,
    required this.fromTop,
    required this.backgroundColor,
    required this.child,
    this.borderColor,
    this.borderRadius,
    this.blurSigma = 16.0,
  });

  final bool visible;
  final bool fromTop;
  final Color backgroundColor;
  final Color? borderColor;
  final BorderRadius? borderRadius;
  final double blurSigma;
  final Widget child;

  @override
  State<FluidOverlayBar> createState() => _FluidOverlayBarState();
}

class _FluidOverlayBarState extends State<FluidOverlayBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<Offset> _slide;
  late final Animation<double> _fade;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
      reverseDuration: const Duration(milliseconds: 200),
      value: widget.visible ? 1.0 : 0.0,
    );
    final curved = CurvedAnimation(
      parent: _controller,
      curve: FolilumeMotion.emphasizedDecelerate,
      reverseCurve: FolilumeMotion.emphasizedAccelerate,
    );
    _slide = Tween<Offset>(
      begin: Offset(0, widget.fromTop ? -1.0 : 1.0),
      end: Offset.zero,
    ).animate(curved);
    _fade = CurvedAnimation(
      parent: _controller,
      curve: const Interval(0.0, 0.72, curve: Curves.easeOut),
      reverseCurve: const Interval(0.18, 1.0, curve: Curves.easeIn),
    );
  }

  @override
  void didUpdateWidget(covariant FluidOverlayBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible != oldWidget.visible) {
      if (widget.visible) {
        _controller.forward();
      } else {
        _controller.reverse();
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        // Completely skip BackdropFilter GPU readback when fully hidden!
        if (_controller.isDismissed) {
          return const SizedBox.shrink();
        }
        return IgnorePointer(
          ignoring: !widget.visible,
          child: SlideTransition(
            position: _slide,
            child: FadeTransition(
              opacity: _fade,
              child: child,
            ),
          ),
        );
      },
      child: RepaintBoundary(
        child: ClipRRect(
          borderRadius: widget.borderRadius ?? BorderRadius.zero,
          child: BackdropFilter(
            filter: ImageFilter.blur(
              sigmaX: widget.blurSigma,
              sigmaY: widget.blurSigma,
            ),
            child: Container(
              decoration: BoxDecoration(
                color: widget.backgroundColor,
                border: widget.borderColor == null
                    ? null
                    : Border(
                        top: widget.fromTop
                            ? BorderSide.none
                            : BorderSide(color: widget.borderColor!),
                        bottom: widget.fromTop
                            ? BorderSide(color: widget.borderColor!)
                            : BorderSide.none,
                      ),
              ),
              child: widget.child,
            ),
          ),
        ),
      ),
    );
  }
}

/// Smooth cross-morphing icon switcher (rotates + scales cleanly between states).
class FluidIconSwitcher extends StatelessWidget {
  const FluidIconSwitcher({
    super.key,
    required this.icon,
    this.size,
    this.color,
  });

  final IconData icon;
  final double? size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: FolilumeMotion.shortDuration,
      switchInCurve: FolilumeMotion.emphasizedDecelerate,
      switchOutCurve: FolilumeMotion.emphasizedAccelerate,
      transitionBuilder: (child, animation) {
        return RotationTransition(
          turns: Tween<double>(begin: 0.88, end: 1.0).animate(animation),
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.72, end: 1.0).animate(animation),
            child: FadeTransition(opacity: animation, child: child),
          ),
        );
      },
      child: Icon(
        icon,
        key: ValueKey<IconData>(icon),
        size: size,
        color: color,
      ),
    );
  }
}

/// Option descriptor for [FolilumeSegmentedControl].
class FolilumeSegmentOption<T> {
  const FolilumeSegmentOption({
    required this.value,
    required this.label,
    this.icon,
  });

  final T value;
  final String label;
  final IconData? icon;
}

/// Zero-clipping, single-line Material 3 Expressive segmented control with a
/// fluid sliding indicator pill. Uses [FittedBox] inside each segment so CJK
/// labels never wrap to 2 lines or clip vertically on any phone width or
/// accessibility font scale.
class FolilumeSegmentedControl<T> extends StatelessWidget {
  const FolilumeSegmentedControl({
    super.key,
    required this.options,
    required this.selected,
    required this.onChanged,
    this.height = 42,
    this.expand = true,
  });

  final List<FolilumeSegmentOption<T>> options;
  final T selected;
  final ValueChanged<T> onChanged;
  final double height;
  final bool expand;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final count = options.length;
    if (count == 0) return const SizedBox.shrink();

    final selectedIndex = options
        .indexWhere((o) => o.value == selected)
        .clamp(0, count - 1);
    final alignX =
        count == 1 ? 0.0 : -1.0 + (2.0 * selectedIndex / (count - 1));

    final track = Container(
      height: height,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: isDark ? 0.30 : 0.42),
        ),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final segmentWidth = constraints.maxWidth / count;
          final showIcons = segmentWidth >= 96;
          return Stack(
            children: [
              AnimatedAlign(
                duration: const Duration(milliseconds: 240),
                curve: FolilumeMotion.emphasizedDecelerate,
                alignment: Alignment(alignX, 0),
                child: FractionallySizedBox(
                  widthFactor: 1 / count,
                  heightFactor: 1.0,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
              ),
              Row(
                children: [
                  for (final opt in options)
                    Expanded(
                      child: Material(
                        type: MaterialType.transparency,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(999),
                          onTap: () {
                            if (opt.value == selected) return;
                            HapticFeedback.selectionClick();
                            onChanged(opt.value);
                          },
                          child: Center(
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (opt.icon != null && showIcons) ...[
                                      Icon(
                                        opt.icon,
                                        size: 16,
                                        color: opt.value == selected
                                            ? scheme.onPrimaryContainer
                                            : scheme.onSurfaceVariant,
                                      ),
                                      const SizedBox(width: 5),
                                    ],
                                    Text(
                                      opt.label,
                                      maxLines: 1,
                                      softWrap: false,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        height: 1.15,
                                        fontWeight: opt.value == selected
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                        color: opt.value == selected
                                            ? scheme.onPrimaryContainer
                                            : scheme.onSurface,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    );

    if (expand) return SizedBox(width: double.infinity, child: track);
    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: count * 76.0, maxWidth: count * 108.0),
      child: track,
    );
  }
}
