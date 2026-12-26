import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/widgets/input_dialog.dart';
import '../../core/models/book_source.dart';
import '../../core/motion/lumina_motion.dart';
import 'discover_providers.dart';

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
    final result = await showInputDialog<String>(
      context: context,
      builder: (ctx, dialogRef, fields) {
        final ctrl = fields.controller('ctrl', text: source.userAgent);
        return AlertDialog(
          title: const Text('UserAgent 标识'),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '留空则使用默认标识：${BookSource.defaultUserAgent}',
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: ctrl,
                  maxLines: 3,
                  autofocus: true,
                  decoration: const InputDecoration(
                    hintText: '输入自定义 User-Agent…',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, ''),
              child: const Text('恢复默认'),
            ),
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
    await ref
        .read(bookSourcesProvider.notifier)
        .updateSource(source.copyWith(cookieHeader: ''));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text('已清除 ${source.displayDomain} 的 Cookies'),
      ),
    );
  }

  Future<void> _testConnectivity(BookSource source) async {
    if (_testingConnection) return;
    setState(() => _testingConnection = true);
    try {
      final results = await ref
          .read(bookSourceServiceProvider)
          .searchOrBrowse(source, query: '');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('连接成功：解析到 ${results.length} 条可用书籍'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('连接测试失败：$e'),
        ),
      );
    } finally {
      if (mounted) setState(() => _testingConnection = false);
    }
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

    return Scaffold(
      appBar: AppBar(
        title: Text(source.name),
        actions: [
          IconButton(
            tooltip: '删除此书源',
            onPressed: () async {
              final ok = await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: const Text('删除书源'),
                  content: Text('确定要删除书源「${source.name}」吗？'),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: Theme.of(ctx).colorScheme.error,
                        foregroundColor: Theme.of(ctx).colorScheme.onError,
                      ),
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('删除'),
                    ),
                  ],
                ),
              );
              if (context.mounted && ok == true) {
                await notifier.removeSource(source.id);
                if (context.mounted) Navigator.pop(context);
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
              LuminaSpringPressable(
                borderRadius: BorderRadius.circular(28),
                pressedScale: 0.98,
                hoverScale: 1.006,
                enableHaptics: true,
                onTap: () => notifier.toggleEnabled(source.id, !source.enabled),
                child: AnimatedContainer(
                  duration: LuminaMotion.shortDuration,
                  curve: LuminaMotion.emphasizedDecelerate,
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
                    title: const Text('UserAgent 标识'),
                    subtitle: Text(
                      source.userAgent.trim().isEmpty
                          ? '默认：${BookSource.defaultUserAgent}'
                          : source.userAgent,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: scheme.onSurfaceVariant,
                        height: 1.35,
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
                    title: const Text('清除 Cookies'),
                    subtitle: Text(
                      '仅清除当前书源域名的授权 Cookie',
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
                      '验证当前 UserAgent、认证与地址是否可正常解析',
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    ),
                    onTap: () => _testConnectivity(source),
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
