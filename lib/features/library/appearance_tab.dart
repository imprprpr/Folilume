import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';
import '../../core/models/book_source.dart';
import '../../core/motion/lumina_motion.dart';
import '../../core/parsers/media_format_utils.dart';
import '../../core/sources/user_agent_resolver.dart';
import '../../core/theme/app_theme.dart';
import '../../core/theme/paper_theme.dart';
import '../../core/update/app_update_provider.dart';
import '../../core/update/app_update_service.dart';
import '../../core/widgets/input_dialog.dart';
import '../settings/settings_provider.dart';
import '../update/app_update_dialog.dart';
import 'storage_backup_sheets.dart';

class AppearanceTab extends ConsumerStatefulWidget {
  const AppearanceTab({super.key});

  @override
  ConsumerState<AppearanceTab> createState() => _AppearanceTabState();
}

class _AppearanceTabState extends ConsumerState<AppearanceTab> {
  bool _pickingWallpaper = false;

  Future<void> _pickWallpaper() async {
    if (_pickingWallpaper) return;
    setState(() => _pickingWallpaper = true);
    try {
      final files = await FilePicker.pickFiles(
        dialogTitle: '选择自定义主题壁纸（支持静态图与动图）',
        type: FileType.custom,
        allowedExtensions: const [
          'jpg',
          'jpeg',
          'png',
          'webp',
          'gif',
          'apng',
          'bmp',
          'heic',
          'heif',
        ],
      );
      if (files.isEmpty) return;
      final picked = files.first;
      final path = picked.path;
      if (path == null || path.isEmpty) return;
      final bytes = await File(path).readAsBytes();
      if (bytes.isEmpty) return;

      final extraction = await ref
          .read(settingsProvider.notifier)
          .applyCustomWallpaper(bytes: bytes, filename: picked.name);
      if (!mounted) return;
      final autoOn = ref.read(settingsProvider).autoThemeFromWallpaper;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            autoOn
                ? '已应用壁纸，并自动提取 ${extraction.palette.length} 种主题配色（已启用最佳主色）'
                : '已应用自定义壁纸',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('导入壁纸失败：$e')));
    } finally {
      if (mounted) setState(() => _pickingWallpaper = false);
    }
  }

  Future<void> _editGlobalUserAgent(String currentGlobalUa) async {
    final result = await showInputDialog<String>(
      context: context,
      builder: (ctx, dialogRef, fields) {
        final ctrl = fields.controller('globalUaCtrl', text: currentGlobalUa);
        return AlertDialog(
          scrollable: true,
          insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
          title: const Text('全局默认 User-Agent'),
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '仅在书源未设置独立 UA 且规则未内置 UA 时生效，不会改写已有书源配置。\n留空则使用应用内置默认：${BookSource.defaultUserAgent}',
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: ctrl,
                  minLines: 2,
                  maxLines: 3,
                  autofocus: true,
                  decoration: const InputDecoration(
                    hintText: '输入全局默认 User-Agent（空白视为未设置）…',
                  ),
                ),
              ],
            ),
          ),
          actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
          actions: [
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              ),
              onPressed: () => Navigator.pop(ctx, ''),
              child: const Text('恢复默认'),
            ),
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              ),
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );

    if (mounted && result != null) {
      ref.read(settingsProvider.notifier).setDefaultUserAgent(result);
    }
  }

  Future<void> _handleCheckUpdates() async {
    final result = await ref
        .read(appUpdateProvider.notifier)
        .checkForUpdates(silent: false);
    if (!mounted || result == null) return;
    if (result.hasUpdate) {
      await showAppUpdateDialog(context);
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(result.message),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final notifier = ref.read(settingsProvider.notifier);
    final updateState = ref.watch(appUpdateProvider);
    final activePaper = PaperPreset.fromId(settings.paperPresetId);
    final resolvedGlobalUa = UserAgentResolver.resolveGlobal(
      settings.defaultUserAgent,
    );
    final scheme = Theme.of(context).colorScheme;
    final hasWallpaper = settings.hasCustomWallpaper;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 36),
          children: [
            Text(
              '视觉与阅读外观',
              style: Theme.of(context).textTheme.headlineSmall
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            Text(
              'Google AI-Era 视觉语言 · 自定义壁纸智能取色与纸质材质',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 18),

            // Custom Wallpaper + Automatic Monet Color Matching Card
            Card(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.wallpaper_rounded,
                          size: 20,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '个性壁纸与智能主题取色',
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                        if (hasWallpaper)
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: notifier.clearCustomWallpaper,
                            icon: const Icon(Icons.close_rounded, size: 16),
                            label: const Text(
                              '移除',
                              maxLines: 1,
                              softWrap: false,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),

                    // Interactive Wallpaper Preview Banner
                    LuminaSpringPressable(
                      borderRadius: BorderRadius.circular(18),
                      pressedScale: 0.985,
                      hoverScale: 1.006,
                      enableHaptics: true,
                      onTap: _pickingWallpaper ? null : _pickWallpaper,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(18),
                        child: Container(
                          height: 156,
                          width: double.infinity,
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerHigh,
                            border: Border.all(
                              color: scheme.primary.withValues(alpha: 0.25),
                            ),
                            borderRadius: BorderRadius.circular(18),
                          ),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              if (hasWallpaper)
                                Image.file(
                                  File(settings.customBackgroundPath!),
                                  fit: BoxFit.cover,
                                  cacheWidth:
                                      MediaFormatUtils.isLikelyAnimatedPath(
                                        settings.customBackgroundPath!,
                                      )
                                      ? null
                                      : 800,
                                  gaplessPlayback: true,
                                  errorBuilder: (_, _, _) => Container(
                                    color: scheme.surfaceContainerHigh,
                                  ),
                                )
                              else
                                DecoratedBox(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.topLeft,
                                      end: Alignment.bottomRight,
                                      colors: [
                                        scheme.primaryContainer,
                                        scheme.tertiaryContainer,
                                      ],
                                    ),
                                  ),
                                ),
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: [
                                      Colors.transparent,
                                      Colors.black.withValues(
                                        alpha: hasWallpaper ? 0.62 : 0.16,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              Positioned(
                                left: 16,
                                right: 16,
                                bottom: 14,
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            hasWallpaper
                                                ? '自定义壁纸生效中'
                                                : '点击上传背景',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: hasWallpaper
                                                  ? Colors.white
                                                  : scheme.onPrimaryContainer,
                                              fontSize: 15,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            hasWallpaper
                                                ? '点击更换图片 · 自动匹配整套 Material 3 主题配色'
                                                : '支持 JPG · PNG · WebP · GIF 动态壁纸，自动提取最佳主题色',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: hasWallpaper
                                                  ? Colors.white.withValues(
                                                      alpha: 0.84,
                                                    )
                                                  : scheme.onPrimaryContainer
                                                        .withValues(
                                                          alpha: 0.78,
                                                        ),
                                              fontSize: 12,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    FilledButton.tonalIcon(
                                      onPressed: _pickingWallpaper
                                          ? null
                                          : _pickWallpaper,
                                      icon: _pickingWallpaper
                                          ? const SizedBox(
                                              width: 15,
                                              height: 15,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                              ),
                                            )
                                          : const Icon(
                                              Icons.add_photo_alternate_rounded,
                                              size: 17,
                                            ),
                                      label: Text(
                                        hasWallpaper ? '更换' : '选图',
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                      style: FilledButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),

                    const SizedBox(height: 12),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('随壁纸自动匹配主题配色'),
                      subtitle: const Text('更换背景图时，自动识别画面主色调并同步切换全套按钮与卡片配色'),
                      value: settings.autoThemeFromWallpaper,
                      onChanged: notifier.setAutoThemeFromWallpaper,
                    ),

                    // Extracted Wallpaper Monet Palette Swatches
                    if (settings.wallpaperPalette.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        '已从当前壁纸提取的匹配配色（点选可切换备选主色）',
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          for (
                            int i = 0;
                            i < settings.wallpaperPalette.length;
                            i++
                          )
                            Builder(
                              builder: (context) {
                                final argb = settings.wallpaperPalette[i];
                                final color = Color(argb);
                                final isSelected =
                                    settings.customAccentColorValue == argb;
                                return LuminaSpringPressable(
                                  borderRadius: BorderRadius.circular(999),
                                  pressedScale: 0.90,
                                  hoverScale: 1.08,
                                  enableHaptics: true,
                                  onTap: () =>
                                      notifier.setCustomAccentColor(argb),
                                  child: AnimatedContainer(
                                    duration: LuminaMotion.shortDuration,
                                    width: 40,
                                    height: 40,
                                    decoration: BoxDecoration(
                                      color: color,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: isSelected
                                            ? scheme.onSurface
                                            : Colors.white.withValues(
                                                alpha: 0.55,
                                              ),
                                        width: isSelected ? 2.6 : 1.4,
                                      ),
                                      boxShadow: [
                                        BoxShadow(
                                          color: color.withValues(alpha: 0.36),
                                          blurRadius: isSelected ? 10 : 4,
                                        ),
                                      ],
                                    ),
                                    child: isSelected
                                        ? const Icon(
                                            Icons.check_rounded,
                                            size: 20,
                                            color: Colors.white,
                                          )
                                        : null,
                                  ),
                                );
                              },
                            ),
                        ],
                      ),
                    ],

                    // Live Backdrop Opacity & Blur Controls when wallpaper is active
                    if (hasWallpaper) ...[
                      const Divider(height: 24),
                      Row(
                        children: [
                          SizedBox(
                            width: 78,
                            child: Text(
                              '壁纸显露度',
                              maxLines: 1,
                              softWrap: false,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                          Expanded(
                            child: Slider(
                              value: settings.backgroundOpacity.clamp(
                                0.15,
                                0.85,
                              ),
                              min: 0.15,
                              max: 0.85,
                              onChanged: notifier.setBackgroundOpacity,
                            ),
                          ),
                          SizedBox(
                            width: 42,
                            child: Text(
                              '${(settings.backgroundOpacity * 100).round()}%',
                              textAlign: TextAlign.right,
                              style: Theme.of(context).textTheme.labelSmall,
                            ),
                          ),
                        ],
                      ),
                      Row(
                        children: [
                          SizedBox(
                            width: 78,
                            child: Text(
                              '背景柔和模糊',
                              maxLines: 1,
                              softWrap: false,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                          Expanded(
                            child: Slider(
                              value: settings.backgroundBlur.clamp(0.0, 18.0),
                              min: 0.0,
                              max: 18.0,
                              onChanged: notifier.setBackgroundBlur,
                            ),
                          ),
                          SizedBox(
                            width: 42,
                            child: Text(
                              settings.backgroundBlur.toStringAsFixed(0),
                              textAlign: TextAlign.right,
                              style: Theme.of(context).textTheme.labelSmall,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),

            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('应用深色模式'),
                      subtitle: const Text('调整书架与工具栏外壳为低眩光深色'),
                      value: settings.darkMode,
                      onChanged: notifier.setDarkMode,
                    ),
                    const Divider(height: 24),
                    Text(
                      '默认阅读翻页方式',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 10),
                    LuminaSegmentedControl<PageTurnMode>(
                      options: const [
                        LuminaSegmentOption(
                          value: PageTurnMode.curl,
                          icon: Icons.auto_stories_outlined,
                          label: '仿真翻页',
                        ),
                        LuminaSegmentOption(
                          value: PageTurnMode.slide,
                          icon: Icons.swipe_left_outlined,
                          label: '平滑翻页',
                        ),
                        LuminaSegmentOption(
                          value: PageTurnMode.scroll,
                          icon: Icons.swap_vert_rounded,
                          label: '直屏滚动',
                        ),
                      ],
                      selected: settings.pageTurnMode,
                      onChanged: notifier.setPageTurnMode,
                    ),
                    const Divider(height: 28),
                    Text(
                      '预设动态光谱主题色',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final seed in AppAccentSeed.values)
                          ChoiceChip(
                            avatar: Container(
                              width: 15,
                              height: 15,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: LinearGradient(
                                  colors: seed.gradientColors,
                                ),
                              ),
                            ),
                            label: Text(seed.label),
                            selected:
                                settings.customAccentColorValue == null &&
                                settings.accentSeedId == seed.id,
                            onSelected: (_) => notifier.setAccentSeed(seed.id),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '默认阅读纸质预设',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final preset in PaperPreset.presets)
                          LuminaSpringPressable(
                            borderRadius: BorderRadius.circular(999),
                            pressedScale: 0.94,
                            hoverScale: 1.03,
                            enableHaptics: true,
                            onTap: () => notifier.setPaperPreset(preset.id),
                            child: AnimatedContainer(
                              duration: LuminaMotion.shortDuration,
                              curve: LuminaMotion.emphasizedDecelerate,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 13,
                                vertical: 7,
                              ),
                              decoration: BoxDecoration(
                                color: preset.background,
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: activePaper.id == preset.id
                                      ? scheme.primary
                                      : preset.mutedForeground.withValues(
                                          alpha: 0.3,
                                        ),
                                  width: activePaper.id == preset.id ? 2 : 1,
                                ),
                              ),
                              child: Text(
                                preset.name,
                                style: TextStyle(
                                  color: preset.foreground,
                                  fontWeight: activePaper.id == preset.id
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(18),
                      child: SizedBox(
                        height: 112,
                        child: PaperBackground(
                          preset: activePaper,
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  '纸质预览 · ${activePaper.name}',
                                  style: TextStyle(
                                    color: activePaper.mutedForeground,
                                    fontSize: 12,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  '“在三维空间里看起来有内外之分，但在拓扑学上，克莱因瓶其实只有一个面。”',
                                  style: TextStyle(
                                    color: activePaper.foreground,
                                    fontSize: 15,
                                    height: 1.6,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.public_rounded,
                          size: 20,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '默认 User-Agent',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                        if (settings.hasCustomDefaultUserAgent)
                          TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: notifier.resetDefaultUserAgent,
                            child: const Text(
                              '恢复默认',
                              maxLines: 1,
                              softWrap: false,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color:
                            resolvedGlobalUa.layer ==
                                UserAgentLayer.globalDefault
                            ? scheme.primaryContainer
                            : scheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '当前来源：${resolvedGlobalUa.layer.label}',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color:
                              resolvedGlobalUa.layer ==
                                  UserAgentLayer.globalDefault
                              ? scheme.onPrimaryContainer
                              : scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('全局默认 User-Agent'),
                      subtitle: Text(
                        resolvedGlobalUa.value,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: scheme.onSurfaceVariant,
                          height: 1.4,
                        ),
                      ),
                      trailing: const Icon(
                        Icons.chevron_right_rounded,
                        size: 20,
                      ),
                      onTap: () =>
                          _editGlobalUserAgent(settings.defaultUserAgent),
                    ),
                    Text(
                      '优先级：单次请求显式头 > 书源独立设置 > 规则内置 UA > 用户全局默认 > 应用内置默认。修改全局默认不会改写已有书源。',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            const StorageAndBackupCard(),
            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.system_update_rounded,
                          size: 20,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '应用版本与更新',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: updateState.availableRelease != null
                                ? scheme.primaryContainer
                                : scheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            updateState.currentInfo?.displayVersion ??
                                'v${AppUpdateService.fallbackVersionName}+${AppUpdateService.fallbackBuildNumber}',
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  color: updateState.availableRelease != null
                                      ? scheme.onPrimaryContainer
                                      : scheme.onSurfaceVariant,
                                  fontWeight: FontWeight.w700,
                                ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '检查 GitHub Releases（${AppUpdateService.defaultRepoOwner}/${AppUpdateService.defaultRepoName}）并自动匹配当前设备安装包。',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 6),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('启动时自动检查更新'),
                      subtitle: const Text('每 24 小时最多静默检查一次正式 Release'),
                      value: settings.autoCheckUpdates,
                      onChanged: notifier.setAutoCheckUpdates,
                    ),
                    if (updateState.lastResult != null ||
                        updateState.error != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        updateState.error ?? updateState.lastResult!.message,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: updateState.error != null
                              ? scheme.error
                              : (updateState.availableRelease != null
                                    ? scheme.primary
                                    : scheme.onSurfaceVariant),
                          fontWeight: updateState.availableRelease != null
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        if (updateState.availableRelease != null)
                          FilledButton.icon(
                            onPressed: () => showAppUpdateDialog(context),
                            icon: const Icon(
                              Icons.download_rounded,
                              size: 17,
                            ),
                            label: Text(
                              '查看新版本 ${updateState.availableRelease!.version.displayLabel}',
                            ),
                          ),
                        FilledButton.tonalIcon(
                          onPressed: updateState.isChecking
                              ? null
                              : _handleCheckUpdates,
                          icon: updateState.isChecking
                              ? const SizedBox(
                                  width: 15,
                                  height: 15,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.refresh_rounded, size: 17),
                          label: Text(
                            updateState.isChecking ? '正在检查…' : '检查更新',
                          ),
                        ),
                        OutlinedButton.icon(
                          onPressed: () => ref
                              .read(appUpdateProvider.notifier)
                              .openReleasePage(),
                          icon: const Icon(
                            Icons.open_in_new_rounded,
                            size: 16,
                          ),
                          label: const Text('GitHub Releases'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
