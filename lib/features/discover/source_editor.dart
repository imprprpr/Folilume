import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/widgets/input_dialog.dart';
import '../../core/models/book_source.dart';
import 'discover_providers.dart';

Future<void> showAddSourceDialog(
  WidgetRef ref,
  BuildContext context,
  List<String> existingGroups,
) async {
  var saving = false;
  var type = BookSourceType.opds;

  await showInputDialog<void>(
    context: context,
    builder: (ctx, dialogRef, fields) {
      final parentCtrl = fields.controller(
        'parentCtrl',
        text: existingGroups.isNotEmpty
            ? existingGroups.first
            : BookSource.defaultParentGroup,
      );
      final nameCtrl = fields.controller('nameCtrl');
      final baseCtrl = fields.controller('baseCtrl');
      final searchCtrl = fields.controller('searchCtrl');
      final listPathCtrl = fields.controller('listPathCtrl', text: 'results');
      final titleKeyCtrl = fields.controller('titleKeyCtrl', text: 'title');
      final authorKeyCtrl = fields.controller('authorKeyCtrl', text: 'author');
      final coverKeyCtrl = fields.controller('coverKeyCtrl', text: 'cover');
      final dlKeyCtrl = fields.controller('dlKeyCtrl', text: 'download_url');
      final ruleCtrl = fields.controller('ruleCtrl');
      return StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          title: const Text('手动新增书源'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: parentCtrl,
                    decoration: const InputDecoration(
                      labelText: '所属父书源名称（可自定义新名称）',
                      hintText: '例如：我的自建书库 / 轻小说源',
                    ),
                  ),
                  if (existingGroups.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final g in existingGroups)
                          ActionChip(
                            visualDensity: VisualDensity.compact,
                            label: Text(g),
                            onPressed: () =>
                                setModalState(() => parentCtrl.text = g),
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<BookSourceType>(
                      style: SegmentedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      segments: const [
                        ButtonSegment(
                          value: BookSourceType.opds,
                          label: Text('OPDS'),
                        ),
                        ButtonSegment(
                          value: BookSourceType.customJson,
                          label: Text('JSON'),
                        ),
                        ButtonSegment(
                          value: BookSourceType.legadoJs,
                          label: Text('JS 脚本'),
                        ),
                      ],
                      selected: {type},
                      onSelectionChanged: (s) =>
                          setModalState(() => type = s.first),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: '子书源名称',
                      hintText: '例如：我的 Kavita 轻小说库',
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: baseCtrl,
                    decoration: InputDecoration(
                      labelText: type == BookSourceType.opds
                          ? 'OPDS 目录地址'
                          : type == BookSourceType.legadoJs
                          ? '书源主页地址 (bookSourceUrl)'
                          : '默认列表 URL',
                      hintText: type == BookSourceType.opds
                          ? 'http://192.168.1.10:5000/api/opds/KEY/catalog'
                          : type == BookSourceType.legadoJs
                          ? 'https://example.com'
                          : 'https://example.com/api/books',
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: searchCtrl,
                    decoration: const InputDecoration(
                      labelText: '搜索 URL 模板（用 {query} 占位）',
                      hintText: 'https://example.com/opds/search?q={query}',
                    ),
                  ),
                  if (type == BookSourceType.customJson) ...[
                    const SizedBox(height: 12),
                    Text(
                      'JSON 字段提取规则（支持点号路径）',
                      style: Theme.of(ctx).textTheme.labelMedium,
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: listPathCtrl,
                            decoration: const InputDecoration(
                              labelText: '列表路径',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: titleKeyCtrl,
                            decoration: const InputDecoration(
                              labelText: '书名字段',
                              isDense: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: authorKeyCtrl,
                            decoration: const InputDecoration(
                              labelText: '作者字段',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: coverKeyCtrl,
                            decoration: const InputDecoration(
                              labelText: '封面字段',
                              isDense: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: dlKeyCtrl,
                      decoration: const InputDecoration(
                        labelText: '下载链接字段',
                        isDense: true,
                      ),
                    ),
                  ],
                  if (type == BookSourceType.legadoJs) ...[
                    const SizedBox(height: 12),
                    Text(
                      '书源规则 JSON（含 ruleSearch / ruleToc / ruleContent）',
                      style: Theme.of(ctx).textTheme.labelMedium,
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: ruleCtrl,
                      maxLines: 6,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12.5,
                      ),
                      decoration: const InputDecoration(
                        hintText: '{"bookSourceName":"...","bookSourceUrl":"https://..."}',
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                if (saving || ModalRoute.of(ctx)?.isCurrent != true) return;
                var name = nameCtrl.text.trim();
                var base = baseCtrl.text.trim();
                var searchTpl = searchCtrl.text.trim();
                var ruleJson = ruleCtrl.text.trim();
                if (type == BookSourceType.legadoJs) {
                  try {
                    final decoded = jsonDecode(ruleJson);
                    if (decoded is! Map) {
                      throw const FormatException('规则必须为 JSON 对象');
                    }
                    final parsed = Map<String, dynamic>.from(decoded);
                    if (name.isEmpty) {
                      name = parsed['bookSourceName']?.toString().trim() ?? '';
                    }
                    if (base.isEmpty) {
                      base = parsed['bookSourceUrl']?.toString().trim() ?? '';
                    }
                    if (searchTpl.isEmpty) {
                      searchTpl =
                          parsed['searchUrl']?.toString().trim() ?? base;
                    }
                    if (name.isEmpty || base.isEmpty) {
                      throw const FormatException(
                        '缺少 bookSourceName 或 bookSourceUrl',
                      );
                    }
                    ruleJson = jsonEncode(parsed);
                  } catch (e) {
                    if (ctx.mounted) {
                      ScaffoldMessenger.of(ctx)
                          .showSnackBar(SnackBar(content: Text('书源规则无效：$e')));
                    }
                    return;
                  }
                } else {
                  if (name.isEmpty || base.isEmpty) return;
                  if (searchTpl.isEmpty) searchTpl = base;
                }
                final parentName = parentCtrl.text.trim().isEmpty
                    ? BookSource.defaultParentGroup
                    : parentCtrl.text.trim();
                final source = BookSource(
                  id: 'custom_${DateTime.now().millisecondsSinceEpoch}',
                  name: name,
                  description: '$parentName · ${type.label}',
                  type: type,
                  baseUrl: base,
                  searchUrlTemplate: searchTpl,
                  parentGroup: parentName,
                  listPath: listPathCtrl.text.trim(),
                  titleKey: titleKeyCtrl.text.trim(),
                  authorKey: authorKeyCtrl.text.trim(),
                  coverKey: coverKeyCtrl.text.trim(),
                  downloadUrlKey: dlKeyCtrl.text.trim(),
                  ruleJson: ruleJson,
                );
                saving = true;
                try {
                  final saved = await dialogRef
                      .read(bookSourcesProvider.notifier)
                      .addSource(source);
                  if (saved &&
                      ctx.mounted &&
                      ModalRoute.of(ctx)?.isCurrent == true) {
                    Navigator.pop(ctx);
                  }
                } finally {
                  saving = false;
                }
              },
              child: const Text('保存书源'),
            ),
          ],
        ),
      );
    },
  );
}
