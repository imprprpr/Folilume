import 'dart:ui';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import '../../../core/models/book.dart';
import '../../../core/motion/folilume_motion.dart';
import '../../../core/platform/brightness_service.dart';
import '../../../core/theme/paper_theme.dart';
import '../../settings/settings_provider.dart';

/// Isolated lighting overlay that listens ONLY to `(brightness, warmLight)`.
/// Dragging the brightness slider repaints only this lightweight overlay at
/// 120fps without rebuilding the heavy PDF/EPUB/Manga reader subtree underneath.
class ScopedReadingLightingOverlay extends ConsumerWidget {
  const ScopedReadingLightingOverlay({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (brightness, warmLight) = ref.watch(
      settingsProvider.select((s) => (s.brightness, s.warmLight)),
    );
    return ReadingLightingOverlay(
      brightness: brightness,
      warmLightEnabled: warmLight,
      child: child,
    );
  }
}

/// Opens a draggable, pull-down dismissible Material 3 bottom sheet for
/// Paper textures, Brightness, Warm Light, and Typography.
Future<void> showReaderSettingsSheet(
  BuildContext context, {
  bool showTypographyControls = true,
  bool showTwoColumnToggle = false,
  Widget? extraSection,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    enableDrag: true,
    useSafeArea: true,
    showDragHandle: false,
    // Keep the barrier very light so the user sees live paper & font changes above!
    barrierColor: Colors.black.withValues(alpha: 0.14),
    backgroundColor: Colors.transparent,
    elevation: 0,
    builder: (ctx) => ReaderControlPanel(
      showTypographyControls: showTypographyControls,
      showTwoColumnToggle: showTwoColumnToggle,
      extraSection: extraSection,
    ),
  );
}

/// Shared Material 3 Expressive frosted settings sheet (pull down or tap outside to dismiss).
class ReaderControlPanel extends ConsumerWidget {
  const ReaderControlPanel({
    super.key,
    this.showTypographyControls = true,
    this.showTwoColumnToggle = false,
    this.extraSection,
  });

  final bool showTypographyControls;
  final bool showTwoColumnToggle;
  final Widget? extraSection;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final notifier = ref.read(settingsProvider.notifier);
    final activePaper = PaperPreset.fromId(settings.paperPresetId);
    final scheme = Theme.of(context).colorScheme;
    final isWide = MediaQuery.sizeOf(context).width >= 820;

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: ClipRRect(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
          child: Container(
            width: double.infinity,
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLowest.withValues(alpha: 0.94),
              border: Border(
                top: BorderSide(
                  color: scheme.outlineVariant.withValues(alpha: 0.45),
                ),
              ),
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 24),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Integrated frosted drag handle
                      Center(
                        child: Container(
                          width: 36,
                          height: 4,
                          margin: const EdgeInsets.only(bottom: 10),
                          decoration: BoxDecoration(
                            color: scheme.outlineVariant.withValues(alpha: 0.7),
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                      ),
                      // Sheet Title + Pull-down hint / Close
                      Row(
                        children: [
                          Text(
                            '阅读外观与亮度',
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '下拉收起',
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                          const Spacer(),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: '收起设置',
                            onPressed: () => Navigator.pop(context),
                            icon: const Icon(Icons.keyboard_arrow_down_rounded),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),

                      if (extraSection != null) ...[
                        extraSection!,
                        const SizedBox(height: 14),
                      ],

                      // Paper Preset Swatches
                      Text(
                        '纸质与背景',
                        style: Theme.of(context)
                            .textTheme
                            .labelMedium
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: 8),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            for (final preset in PaperPreset.presets) ...[
                              FolilumeSpringPressable(
                                borderRadius: BorderRadius.circular(999),
                                pressedScale: 0.93,
                                hoverScale: 1.03,
                                enableHaptics: true,
                                onTap: () => notifier.setPaperPreset(preset.id),
                                child: AnimatedContainer(
                                  duration: FolilumeMotion.shortDuration,
                                  curve: FolilumeMotion.emphasizedDecelerate,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 8,
                                  ),
                                  decoration: BoxDecoration(
                                    color: preset.background,
                                    borderRadius: BorderRadius.circular(999),
                                    border: Border.all(
                                      color: activePaper.id == preset.id
                                          ? scheme.primary
                                          : preset.mutedForeground
                                              .withValues(alpha: 0.32),
                                      width: activePaper.id == preset.id ? 2 : 1,
                                    ),
                                  ),
                                  child: Text(
                                    preset.name,
                                    style: TextStyle(
                                      color: preset.foreground,
                                      fontSize: 13,
                                      fontWeight: activePaper.id == preset.id
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                            ],
                          ],
                        ),
                      ),

                      const SizedBox(height: 16),

                      // Brightness + Warm Light Row
                      Row(
                        children: [
                          Icon(
                            Icons.brightness_6_rounded,
                            size: 18,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Slider(
                              value: settings.brightness.clamp(0.10, 1.0),
                              min: 0.10,
                              max: 1.0,
                              onChanged: (v) {
                                notifier.setBrightness(v);
                                BrightnessService.instance
                                    .applyReaderBrightness(v);
                              },
                            ),
                          ),
                          SizedBox(
                            width: 44,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerRight,
                              child: Text(
                                '${(settings.brightness * 100).round()}%',
                                maxLines: 1,
                                softWrap: false,
                                style: Theme.of(context).textTheme.labelSmall,
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          FilterChip(
                            avatar:
                                const Icon(Icons.wb_sunny_outlined, size: 15),
                            label: const Text('暖光'),
                            selected: settings.warmLight,
                            onSelected: notifier.setWarmLight,
                          ),
                        ],
                      ),

                      // Reflowable Typography Controls + Page-Turn Mode
                      if (showTypographyControls) ...[
                        const SizedBox(height: 12),
                        Text(
                          '翻页方式',
                          style: Theme.of(context)
                              .textTheme
                              .labelMedium
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                        const SizedBox(height: 8),
                        FolilumeSegmentedControl<PageTurnMode>(
                          options: const [
                            FolilumeSegmentOption(
                              value: PageTurnMode.curl,
                              icon: Icons.auto_stories_outlined,
                              label: '仿真翻页',
                            ),
                            FolilumeSegmentOption(
                              value: PageTurnMode.slide,
                              icon: Icons.swipe_left_outlined,
                              label: '平滑翻页',
                            ),
                            FolilumeSegmentOption(
                              value: PageTurnMode.scroll,
                              icon: Icons.swap_vert_rounded,
                              label: '直屏滚动',
                            ),
                          ],
                          selected: settings.pageTurnMode,
                          onChanged: notifier.setPageTurnMode,
                        ),
                        const SizedBox(height: 14),
                        Wrap(
                          spacing: 12,
                          runSpacing: 10,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '字号',
                                  style: Theme.of(context)
                                      .textTheme
                                      .labelMedium
                                      ?.copyWith(
                                          color: scheme.onSurfaceVariant),
                                ),
                                const SizedBox(width: 8),
                                IconButton.outlined(
                                  visualDensity: VisualDensity.compact,
                                  onPressed: () => notifier
                                      .setFontSize(settings.fontSize - 1),
                                  icon: const Icon(Icons.remove_rounded,
                                      size: 16),
                                ),
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 8),
                                  child: Text(
                                    '${settings.fontSize.round()}',
                                    style:
                                        Theme.of(context).textTheme.labelLarge,
                                  ),
                                ),
                                IconButton.outlined(
                                  visualDensity: VisualDensity.compact,
                                  onPressed: () => notifier
                                      .setFontSize(settings.fontSize + 1),
                                  icon: const Icon(Icons.add_rounded, size: 16),
                                ),
                              ],
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '行距',
                                  style: Theme.of(context)
                                      .textTheme
                                      .labelMedium
                                      ?.copyWith(
                                          color: scheme.onSurfaceVariant),
                                ),
                                const SizedBox(width: 8),
                                SizedBox(
                                  width: 210,
                                  child: FolilumeSegmentedControl<double>(
                                    height: 38,
                                    options: const [
                                      FolilumeSegmentOption(
                                        value: 1.55,
                                        label: '紧凑',
                                      ),
                                      FolilumeSegmentOption(
                                        value: 1.85,
                                        label: '舒适',
                                      ),
                                      FolilumeSegmentOption(
                                        value: 2.15,
                                        label: '宽松',
                                      ),
                                    ],
                                    selected: settings.lineHeight < 1.7
                                        ? 1.55
                                        : settings.lineHeight > 2.0
                                            ? 2.15
                                            : 1.85,
                                    onChanged: notifier.setLineHeight,
                                  ),
                                ),
                              ],
                            ),
                            ActionChip(
                              avatar: const Icon(Icons.font_download_outlined,
                                  size: 16),
                              label: Text(
                                settings.useSerifFont ? '字体：宋体' : '字体：黑体',
                              ),
                              onPressed: () => notifier
                                  .setUseSerifFont(!settings.useSerifFont),
                            ),
                            if (showTwoColumnToggle && isWide)
                              FilterChip(
                                avatar: const Icon(
                                    Icons.chrome_reader_mode_outlined,
                                    size: 16),
                                label: const Text('桌面双栏'),
                                selected: settings.twoColumnDesktop,
                                onSelected: notifier.setTwoColumnDesktop,
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
