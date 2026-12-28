import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/widgets/input_dialog.dart';
import '../../core/models/book_source.dart';
import '../../core/motion/folilume_motion.dart';
import '../../core/sources/request_scheduler.dart';
import '../../core/sources/source_diagnostics.dart';
import '../../core/sources/user_agent_resolver.dart';
import '../settings/settings_provider.dart';
import 'discover_providers.dart';
import 'source_manager.dart';

/// Per-source Material 3 Expressive configuration page (master toggle card,
/// User-Agent, domain/URL, Basic Auth, Cookies management, rate-limit, open in browser).
class BookSourceDetailScreen extends ConsumerStatefulWidget {
  const BookSourceDetailScreen({super.key, required this.sourceId});

  final String sourceId;

  @override
  ConsumerState<BookSourceDetailScreen> createState() =>
      _BookSourceDetailScreenState();
}

class _BookSourceDetailScreenState
    extends ConsumerState<BookSourceDetailScreen> {
  bool _testingConnection = false;
  RequestToken? _testToken;
  SourceDiagnosticReport? _diagnosticReport;
  SourcePipelineHealthReport? _pipelineReport;

  @override
  void dispose() {
    _testToken?.cancel(reason: 'leave_detail');
    _testToken = null;
    super.dispose();
  }

  BookSource? _currentSource(List<BookSource> list) {
    return list.cast<BookSource?>().firstWhere(
      (s) => s?.id == widget.sourceId,
      orElse: () => null,
    );
  }

  Future<void> _editParentGroup(BookSource source) async {
    final existingGroups = {
      ...ref.read(parentGroupsProvider),
      ...ref.read(bookSourcesProvider).map((s) => s.effectiveParentGroup),
    }.toList();

    final picked = await showInputDialog<String>(
      context: context,
      builder: (ctx, dialogRef, fields) {
        final ctrl = fields.controller(
          'ctrl',
          text: source.effectiveParentGroup,
        );
        return AlertDialog(
          title: const Text('修改所属父书源'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  decoration: const InputDecoration(
                    labelText: '父书源名称（可输入新名称自动创建）',
                  ),
                ),
                if (existingGroups.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final g in existingGroups)
                        ActionChip(
                          label: Text(g),
                          onPressed: () => ctrl.text = g,
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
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

    if (mounted && picked != null && picked.isNotEmpty) {
      await ref
          .read(bookSourcesProvider.notifier)
          .updateSource(source.copyWith(parentGroup: picked));
    }
  }

  Future<void> _editUserAgent(BookSource source) async {
    final globalDefaultUa = ref.read(settingsProvider).defaultUserAgent;
    final fallbackUa = UserAgentResolver.resolveFallbackForSource(
      source,
      globalDefault: globalDefaultUa,
    );
    final result = await showInputDialog<String>(
      context: context,
      builder: (ctx, dialogRef, fields) {
        final ctrl = fields.controller('ctrl', text: source.userAgent);
        return AlertDialog(
          scrollable: true,
          insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
          title: const Text('UserAgent 标识'),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '留空则回退到「${fallbackUa.layer.label}」：${fallbackUa.value}',
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: ctrl,
                  minLines: 2,
                  maxLines: 3,
                  autofocus: true,
                  decoration: const InputDecoration(
                    hintText: '输入自定义 User-Agent（空白视为未设置）…',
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
      await ref
          .read(bookSourcesProvider.notifier)
          .updateSource(source.copyWith(userAgent: result));
    }
  }

  Future<void> _editDomainAndUrls(BookSource source) async {
    final saved = await showInputDialog<(String, String, String)>(
      context: context,
      builder: (ctx, dialogRef, fields) {
        final nameCtrl = fields.controller('nameCtrl', text: source.name);
        final baseCtrl = fields.controller('baseCtrl', text: source.baseUrl);
        final searchCtrl = fields.controller(
          'searchCtrl',
          text: source.searchUrlTemplate,
        );
        return AlertDialog(
          title: const Text('书源域名与接口地址'),
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '书源名称'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: baseCtrl,
                  decoration: const InputDecoration(
                    labelText: '书源地址 / 域名 (Base URL)',
                    hintText: 'https://example.org/opds',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: searchCtrl,
                  decoration: const InputDecoration(
                    labelText: '搜索 URL 模板（含 {query}）',
                    hintText: 'https://example.org/opds/search?q={query}',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, (
                nameCtrl.text.trim(),
                baseCtrl.text.trim(),
                searchCtrl.text.trim(),
              )),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );

    if (mounted && saved != null) {
      final newBase = saved.$2;
      final newName = saved.$1;
      final newSearch = saved.$3;
      if (newBase.isNotEmpty) {
        await ref
            .read(bookSourcesProvider.notifier)
            .updateSource(
              source.copyWith(
                name: newName.isEmpty ? source.name : newName,
                baseUrl: newBase,
                searchUrlTemplate: newSearch.isEmpty ? newBase : newSearch,
              ),
            );
      }
    }
  }

  Future<void> _editRuleJson(BookSource source) async {
    final result = await showInputDialog<String>(
      context: context,
      builder: (ctx, dialogRef, fields) {
        final ctrl = fields.controller('ctrl', text: source.ruleJson);
        return AlertDialog(
          title: const Text('JS/Jsoup 漫画书源规则'),
          content: SizedBox(
            width: 620,
            height: 500,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '支持 Legado 格式：searchUrl / ruleSearch / ruleBookInfo / ruleToc / ruleContent，规则内可使用 @js: 与 org.jsoup.Jsoup。',
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 10),
                Expanded(
                  child: TextField(
                    controller: ctrl,
                    maxLines: null,
                    expands: true,
                    textAlignVertical: TextAlignVertical.top,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12.5,
                    ),
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      hintText: '{ "bookSourceName": "...", "bookSourceUrl": "...", "ruleSearch": { ... } }',
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final text = ctrl.text.trim();
                try {
                  final decoded = jsonDecode(text);
                  if (decoded is! Map) {
                    throw const FormatException('规则必须为 JSON 对象');
                  }
                } catch (e) {
                  ScaffoldMessenger.of(ctx).showSnackBar(
                    SnackBar(
                      behavior: SnackBarBehavior.floating,
                      content: Text('规则 JSON 无效：$e'),
                    ),
                  );
                  return;
                }
                Navigator.pop(ctx, text);
              },
              child: const Text('保存'),
            ),
          ],
        );
      },
    );

    if (mounted && result != null) {
      await ref
          .read(bookSourcesProvider.notifier)
          .updateSource(source.copyWith(ruleJson: result));
    }
  }

  Future<void> _editBasicAuth(BookSource source) async {
    final saved = await showInputDialog<(String, String)>(
      context: context,
      builder: (ctx, dialogRef, fields) {
        final userCtrl = fields.controller(
          'userCtrl',
          text: source.authUsername,
        );
        final passCtrl = fields.controller(
          'passCtrl',
          text: source.authPassword,
        );
        return AlertDialog(
          title: const Text('HTTP Basic Auth 认证'),
          content: SizedBox(
            width: 400,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '用于登录自建 Komga、Calibre-Web 等需要账号密码的 OPDS 书库。',
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: userCtrl,
                  decoration: const InputDecoration(labelText: '用户名 / 邮箱'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: passCtrl,
                  obscureText: true,
                  decoration: const InputDecoration(labelText: '密码'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                userCtrl.clear();
                passCtrl.clear();
                Navigator.pop(ctx, (userCtrl.text.trim(), passCtrl.text));
              },
              child: const Text('清空认证'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.pop(ctx, (userCtrl.text.trim(), passCtrl.text)),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );

    if (mounted && saved != null) {
      await ref
          .read(bookSourcesProvider.notifier)
          .updateSource(
            source.copyWith(authUsername: saved.$1, authPassword: saved.$2),
          );
    }
  }

  Future<void> _editCookies(BookSource source) async {
    final result = await showInputDialog<String>(
      context: context,
      builder: (ctx, dialogRef, fields) {
        final ctrl = fields.controller('ctrl', text: source.cookieHeader);
        return AlertDialog(
          title: const Text('自定义 Cookies'),
          content: SizedBox(
            width: 440,
            child: TextField(
              controller: ctrl,
              maxLines: 3,
              decoration: const InputDecoration(
                hintText: '可选：key1=value1; key2=value2',
                border: OutlineInputBorder(),
              ),
            ),
          ),
          actions: [
            TextButton(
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
      await ref
          .read(bookSourcesProvider.notifier)
          .updateSource(source.copyWith(cookieHeader: result));
    }
  }

  Future<void> _clearCookies(BookSource source) async {
    final hasManual = source.cookieHeader.trim().isNotEmpty;
    final hasRuntime = ref
        .read(sourceCookieStoreProvider)
        .hasRuntimeSession(source.id);

    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        title: const Text('清除本源会话'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '仅作用于「${source.name}」（${source.displayDomain}），不影响其他同域或跨域书源。',
              style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              '当前状态：${hasRuntime ? '存在运行期登录会话' : '无缓存运行期会话'} · ${hasManual ? '已配置手工 Cookies' : '未配置手工 Cookies'}',
              style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                color: Theme.of(ctx).colorScheme.onSurface,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
        actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
        actions: [
          TextButton(
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            ),
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          if (hasManual)
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
              ),
              onPressed: () => Navigator.pop(ctx, 'session_only'),
              child: const Text('仅清会话（保留手工）'),
            ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(ctx, hasManual ? 'all' : 'session_only'),
            child: Text(hasManual ? '全部清除' : '清除会话'),
          ),
        ],
      ),
    );

    if (!mounted || choice == null) return;
    ref.read(bookSourceServiceProvider).clearSession(source.id);
    await ref.read(mangaSourceEngineProvider).clearSession(source.id);
    ref.read(sourceSessionRevisionsProvider.notifier).bump(source.id);
    if (choice == 'all' && hasManual) {
      await ref
          .read(bookSourcesProvider.notifier)
          .updateSource(source.copyWith(cookieHeader: ''));
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(
          choice == 'all'
              ? '已清除 ${source.name} 的运行期会话与手工 Cookies'
              : '已清除 ${source.name} 的运行期会话${hasManual ? '（已保留手工 Cookies）' : ''}',
        ),
      ),
    );
  }

  Future<void> _testConnectivity(BookSource source) async {
    if (_testingConnection) return;
    _testToken?.cancel(reason: 'retest');
    final token = RequestToken(timeout: const Duration(seconds: 22));
    _testToken = token;
    setState(() => _testingConnection = true);
    try {
      final pipeline = await ref
          .read(sourceDiagnosticsServiceProvider)
          .diagnosePipeline(source, token: token);
      if (!mounted || token.isCancelled) return;
      setState(() {
        _pipelineReport = pipeline;
        _diagnosticReport = pipeline.baseDiagnostic;
      });
    } on RequestCancelledException {
      return;
    } catch (e) {
      if (!mounted || token.isCancelled) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(
            '诊断执行异常：${DiagnosticSanitizer.sanitizeText(e.toString(), source: source)}',
          ),
        ),
      );
    } finally {
      if (identical(_testToken, token)) {
        _testToken = null;
      }
      if (mounted) setState(() => _testingConnection = false);
    }
  }

  Future<void> _copyDiagnosticReport(
    SourceDiagnosticReport report, {
    SourcePipelineHealthReport? pipeline,
  }) async {
    final text = pipeline != null
        ? '${report.toSanitizedLog()}\n\n${pipeline.toSanitizedLog()}'
        : report.toSanitizedLog();
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text('已复制脱敏诊断报告（已自动移除 Cookie、密码与查询参数）'),
      ),
    );
  }

  Future<void> _openInBrowser(BookSource source) async {
    final uri = Uri.tryParse(source.baseUrl);
    if (uri == null) return;
    final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!launched && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('无法调用系统浏览器打开该链接'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final sources = ref.watch(bookSourcesProvider);
    final source = _currentSource(sources);
    final scheme = Theme.of(context).colorScheme;

    if (source == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('书源设置')),
        body: const Center(child: Text('该书源已被移除')),
      );
    }

    final notifier = ref.read(bookSourcesProvider.notifier);
    final globalDefaultUa = ref.watch(
      settingsProvider.select((s) => s.defaultUserAgent),
    );
    final resolvedUa = source.resolveUserAgent(globalDefault: globalDefaultUa);
    final uaBadgeBg = switch (resolvedUa.layer) {
      UserAgentLayer.sourceOverride => scheme.primaryContainer,
      UserAgentLayer.ruleBuiltIn => scheme.secondaryContainer,
      UserAgentLayer.globalDefault => scheme.tertiaryContainer,
      _ => scheme.surfaceContainerHighest,
    };
    final uaBadgeFg = switch (resolvedUa.layer) {
      UserAgentLayer.sourceOverride => scheme.onPrimaryContainer,
      UserAgentLayer.ruleBuiltIn => scheme.onSecondaryContainer,
      UserAgentLayer.globalDefault => scheme.onTertiaryContainer,
      _ => scheme.onSurfaceVariant,
    };

    return Scaffold(
      appBar: AppBar(
        title: Text(source.name),
        actions: [
          IconButton(
            tooltip: '迁移 / 重绑书源',
            onPressed: () async {
              final rep = await showSourceRebindDialog(context, ref, source);
              if (context.mounted &&
                  rep != null &&
                  !ref.read(bookSourcesProvider).any((s) => s.id == source.id)) {
                Navigator.pop(context);
              }
            },
            icon: const Icon(Icons.swap_horiz_rounded),
          ),
          IconButton(
            tooltip: '删除此书源',
            onPressed: () async {
              final outcome = await showSingleSourceDeleteDialog(
                context,
                ref,
                source,
              );
              if (context.mounted &&
                  (outcome == SingleSourceDeleteOutcome.deleted ||
                      (outcome == SingleSourceDeleteOutcome.rebound &&
                          !ref
                              .read(bookSourcesProvider)
                              .any((s) => s.id == source.id)))) {
                Navigator.pop(context);
              }
            },
            icon: const Icon(Icons.delete_outline_rounded),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 36),
            children: [
              // Prominent Material 3 Expressive Master Switch Pill Card
              FolilumeSpringPressable(
                borderRadius: BorderRadius.circular(28),
                pressedScale: 0.98,
                hoverScale: 1.006,
                enableHaptics: true,
                onTap: () => notifier.toggleEnabled(source.id, !source.enabled),
                child: AnimatedContainer(
                  duration: FolilumeMotion.shortDuration,
                  curve: FolilumeMotion.emphasizedDecelerate,
                  decoration: BoxDecoration(
                    color: source.enabled
                        ? scheme.primaryContainer
                        : scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(28),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 22,
                    vertical: 16,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '开启书源 / 图源',
                              style: Theme.of(context).textTheme.titleMedium
                                  ?.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: source.enabled
                                        ? scheme.onPrimaryContainer
                                        : scheme.onSurface,
                                  ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              source.enabled
                                  ? '已启用 · 显示在发现页并参与搜索'
                                  : '已停用 · 暂不在发现页展示',
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(
                                    color: source.enabled
                                        ? scheme.onPrimaryContainer.withValues(
                                            alpha: 0.78,
                                          )
                                        : scheme.onSurfaceVariant,
                                  ),
                            ),
                          ],
                        ),
                      ),
                      Switch(
                        value: source.enabled,
                        onChanged: (v) => notifier.toggleEnabled(source.id, v),
                      ),
                    ],
                  ),
                ),
              ),

              const SizedBox(height: 20),

              // Section 1: Basic Configuration
              _SettingsSectionCard(
                title: '基础配置',
                children: [
                  ListTile(
                    leading: Icon(
                      Icons.folder_outlined,
                      color: scheme.onSurfaceVariant,
                    ),
                    title: const Text('所属父书源'),
                    subtitle: Text(
                      source.effectiveParentGroup,
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded, size: 20),
                    onTap: () => _editParentGroup(source),
                  ),
                  ListTile(
                    leading: Icon(
                      Icons.swap_horiz_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                    title: const Text('迁移 / 重绑书源'),
                    subtitle: Text(
                      '将该书源关联的作品、追更与预设无损迁移到新书源',
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded, size: 20),
                    onTap: () async {
                      final rep = await showSourceRebindDialog(
                        context,
                        ref,
                        source,
                      );
                      if (context.mounted &&
                          rep != null &&
                          !ref
                              .read(bookSourcesProvider)
                              .any((s) => s.id == source.id)) {
                        Navigator.pop(context);
                      }
                    },
                  ),
                  ListTile(
                    leading: Icon(
                      Icons.language_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                    title: const Text('书源域名与地址'),
                    subtitle: Text(
                      '${source.displayDomain} · ${source.type.label}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded, size: 20),
                    onTap: () => _editDomainAndUrls(source),
                  ),
                  if (source.type == BookSourceType.legadoJs)
                    ListTile(
                      leading: Icon(Icons.code_rounded, color: scheme.primary),
                      title: const Text('JS/Jsoup 爬虫规则'),
                      subtitle: Text(
                        '内置 Rhino JS + Jsoup 引擎 · 点击编辑规则 JSON',
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                      trailing: const Icon(
                        Icons.chevron_right_rounded,
                        size: 20,
                      ),
                      onTap: () => _editRuleJson(source),
                    ),
                  ListTile(
                    leading: Icon(
                      Icons.devices_other_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                    title: Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        const Text('UserAgent 标识'),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: uaBadgeBg,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            resolvedUa.layer.label,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  color: uaBadgeFg,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ),
                      ],
                    ),
                    subtitle: Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        resolvedUa.value,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: scheme.onSurfaceVariant,
                          height: 1.35,
                        ),
                      ),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded, size: 20),
                    onTap: () => _editUserAgent(source),
                  ),
                ],
              ),

              const SizedBox(height: 16),

              // Section 2: Authentication & Session
              _SettingsSectionCard(
                title: '认证与会话',
                children: [
                  ListTile(
                    leading: Icon(
                      Icons.key_outlined,
                      color: scheme.onSurfaceVariant,
                    ),
                    title: const Text('访问认证 (Basic Auth)'),
                    subtitle: Text(
                      source.authUsername.isEmpty
                          ? '未配置（连接 Komga / Calibre-Web 时可填写）'
                          : '已配置账号：${source.authUsername}',
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded, size: 20),
                    onTap: () => _editBasicAuth(source),
                  ),
                  ListTile(
                    leading: Icon(
                      Icons.cookie_outlined,
                      color: scheme.onSurfaceVariant,
                    ),
                    title: const Text('设置 Cookies'),
                    subtitle: Text(
                      source.cookieHeader.isEmpty
                          ? '未设置自定义 Cookie'
                          : '已配置会话 Cookie（点击修改）',
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded, size: 20),
                    onTap: () => _editCookies(source),
                  ),
                  ListTile(
                    leading: Icon(
                      Icons.cleaning_services_outlined,
                      color: scheme.onSurfaceVariant,
                    ),
                    title: const Text('清除本源会话'),
                    subtitle: Text(
                      '仅清除当前书源的运行期登录态，可选是否保留手工 Cookies',
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                    onTap: () => _clearCookies(source),
                  ),
                ],
              ),

              const SizedBox(height: 16),

              // Section 3: Network Policy & Diagnostics
              _SettingsSectionCard(
                title: '网络与调试',
                children: [
                  SwitchListTile(
                    secondary: Icon(
                      Icons.notifications_off_outlined,
                      color: scheme.onSurfaceVariant,
                    ),
                    title: const Text('关闭异常刷新通知'),
                    subtitle: Text(
                      '不再推送该书源的后台刷新异常提醒',
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                    value: source.muteNotifications,
                    onChanged: (v) => notifier.updateSource(
                      source.copyWith(muteNotifications: v),
                    ),
                  ),
                  SwitchListTile(
                    secondary: Icon(
                      Icons.speed_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                    title: const Text('限速下载'),
                    subtitle: Text(
                      '降低请求频率，避免触发服务器限流或封禁 IP',
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                    value: source.rateLimitDownload,
                    onChanged: (v) => notifier.updateSource(
                      source.copyWith(rateLimitDownload: v),
                    ),
                  ),
                  ListTile(
                    leading: _testingConnection
                        ? const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(strokeWidth: 2.2),
                          )
                        : Icon(
                            Icons.network_check_rounded,
                            color: scheme.primary,
                          ),
                    title: const Text('测试书源连通性'),
                    subtitle: Text(
                      _testingConnection
                          ? '正在依次检测平台能力、连接、响应、登录、规则解析与封面图…'
                          : '分阶段诊断连接、响应、登录、规则解析、空结果与图片加载',
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                    trailing: _testingConnection
                        ? TextButton(
                            onPressed: () {
                              _testToken?.cancel(reason: 'user_cancelled');
                              setState(() => _testingConnection = false);
                            },
                            child: const Text('停止'),
                          )
                        : null,
                    onTap: () => _testConnectivity(source),
                  ),
                  if (_diagnosticReport != null &&
                      _diagnosticReport!.sourceId == source.id)
                    _DiagnosticReportPanel(
                      report: _diagnosticReport!,
                      pipeline: _pipelineReport?.sourceId == source.id
                          ? _pipelineReport
                          : null,
                      onCopy: () => _copyDiagnosticReport(
                        _diagnosticReport!,
                        pipeline: _pipelineReport?.sourceId == source.id
                            ? _pipelineReport
                            : null,
                      ),
                      onClear: () => setState(() {
                        _diagnosticReport = null;
                        _pipelineReport = null;
                      }),
                    ),
                  ListTile(
                    leading: Icon(
                      Icons.open_in_new_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                    title: const Text('在浏览器中打开'),
                    subtitle: Text(
                      source.baseUrl,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                    onTap: () => _openInBrowser(source),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DiagnosticReportPanel extends StatelessWidget {
  const _DiagnosticReportPanel({
    required this.report,
    this.pipeline,
    required this.onCopy,
    required this.onClear,
  });

  final SourceDiagnosticReport report;
  final SourcePipelineHealthReport? pipeline;
  final VoidCallback onCopy;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isOk = report.outcome.isHealthy;
    final isWarn =
        report.outcome == DiagnosticOutcome.emptyResult ||
        report.outcome == DiagnosticOutcome.platformUnsupported ||
        report.outcome == DiagnosticOutcome.imageFailed;
    final badgeBg = isOk
        ? scheme.primaryContainer
        : isWarn
        ? scheme.tertiaryContainer
        : scheme.errorContainer;
    final badgeFg = isOk
        ? scheme.onPrimaryContainer
        : isWarn
        ? scheme.onTertiaryContainer
        : scheme.onErrorContainer;
    final statusIcon = isOk
        ? Icons.check_circle_rounded
        : isWarn
        ? Icons.warning_amber_rounded
        : Icons.error_outline_rounded;

    return Container(
      margin: const EdgeInsets.fromLTRB(14, 2, 14, 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: badgeFg.withValues(alpha: 0.22),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: badgeBg,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(statusIcon, size: 15, color: badgeFg),
                    const SizedBox(width: 5),
                    Text(
                      report.outcome.label,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: badgeFg,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (report.failedStage != null)
                Text(
                  '阶段：${report.failedStage!.label}',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: badgeFg,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              const Spacer(),
              Text(
                '${report.totalDurationMs} ms',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            report.summary,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w600,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '平台能力：${report.platformSummary}\nUA 层级：${report.uaLayerLabel} · 脱敏入口：${report.sanitizedBaseUrl}',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 10),
          for (final step in report.steps)
            Padding(
              padding: const EdgeInsets.only(bottom: 5),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(
                      step.skipped
                          ? Icons.remove_circle_outline_rounded
                          : step.passed
                          ? Icons.check_circle_outline_rounded
                          : Icons.cancel_outlined,
                      size: 15,
                      color: step.skipped
                          ? scheme.onSurfaceVariant
                          : step.passed
                          ? scheme.primary
                          : scheme.error,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '${step.stage.label}（${step.durationMs}ms）：${step.summary}',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: step.passed || step.skipped
                            ? scheme.onSurface
                            : scheme.error,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (pipeline != null) ...[
            const SizedBox(height: 8),
            Text(
              '五阶段健康流（搜索 → 详情 → 目录 → 取页 → 图片）',
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: scheme.primary,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final st in pipeline!.stages)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: switch (st.status) {
                        PipelineStageStatus.passed => scheme.primaryContainer,
                        PipelineStageStatus.failed => scheme.errorContainer,
                        PipelineStageStatus.notExecuted =>
                          scheme.surfaceContainerHighest,
                        PipelineStageStatus.notApplicable =>
                          scheme.surfaceContainerHigh,
                      },
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '${st.stage.label}: ${st.status.label}',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: switch (st.status) {
                          PipelineStageStatus.passed =>
                            scheme.onPrimaryContainer,
                          PipelineStageStatus.failed => scheme.onErrorContainer,
                          _ => scheme.onSurfaceVariant,
                        },
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
          ],
          if (report.nextActions.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              '建议下一步',
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: scheme.primary,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 4),
            for (final action in report.nextActions)
              Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Text(
                  '• $action',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    height: 1.38,
                  ),
                ),
              ),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: onCopy,
                icon: const Icon(Icons.copy_rounded, size: 15),
                label: const Text('复制脱敏报告'),
              ),
              const SizedBox(width: 8),
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: onClear,
                child: const Text('清除'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SettingsSectionCard extends StatelessWidget {
  const _SettingsSectionCard({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 12, bottom: 8),
          child: Text(
            title,
            style: Theme.of(context).textTheme.labelLarge
                ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
          ),
        ),
        Card(
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              for (int i = 0; i < children.length; i++) ...[
                if (i > 0)
                  Divider(
                    height: 1,
                    indent: 56,
                    endIndent: 16,
                    color: scheme.outlineVariant.withValues(alpha: 0.35),
                  ),
                children[i],
              ],
            ],
          ),
        ),
      ],
    );
  }
}
