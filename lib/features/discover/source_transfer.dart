import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/widgets/input_dialog.dart';
import '../../core/models/book_source.dart';
import '../../core/sources/source_import_export.dart';
import 'discover_providers.dart';

Future<void> exportSourcesToClipboard(
  BuildContext context,
  List<BookSource> sources,
) async {
  final included = <BookSource>[];
  for (final source in sources) {
    try {
      SourceImportExport.shareFields(source);
      included.add(source);
    } on FormatException {
      // Exclude ambiguous scripts and URLs from clipboard sharing.
    }
  }
  final skipped = sources.length - included.length;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('分享书源'),
      content: Text(
        '将复制 ${included.length} 条书源，不含登录字段。跳过 $skipped 条含脚本、疑似私密参数或无效规则的书源。请确认地址和自定义内容可公开。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        if (included.isNotEmpty)
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('复制'),
          ),
      ],
    ),
  );
  if (confirmed != true) return;
  final payload = SourceImportExport.encodeToCompactPackage(included);
  await Clipboard.setData(ClipboardData(text: payload));
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(content: Text('已复制 ${included.length} 条书源到剪贴板')));
}

Future<void> showImportMenu(
  WidgetRef ref,
  BuildContext context,
  List<String> existingGroups,
) async {
  final choice = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.folder_open_rounded),
              title: const Text('从本地 .txt / .json 文件导入'),
              subtitle: const Text('支持标准 JSON 数组与 Base64+Zlib 压缩书源包'),
              onTap: () => Navigator.pop(ctx, 'file'),
            ),
            ListTile(
              leading: const Icon(Icons.content_paste_rounded),
              title: const Text('从剪贴板 / 文本粘贴导入'),
              subtitle: const Text('粘贴导出的书源文本或 JSON 配置'),
              onTap: () => Navigator.pop(ctx, 'paste'),
            ),
          ],
        ),
      ),
    ),
  );

  if (choice == null || !context.mounted) return;

  if (choice == 'file') {
    final files = await FilePicker.pickFiles(
      dialogTitle: '选择书源配置文件 (.txt / .json)',
      type: FileType.custom,
      allowedExtensions: ['txt', 'json'],
    );
    if (files.isEmpty || files.first.path == null || !context.mounted) return;
    try {
      final filePath = files.first.path!;
      final content = await File(filePath).readAsString();
      final suggestedParent = files.first.name.replaceAll(
        RegExp(r'\.(txt|json)$', caseSensitive: false),
        '',
      );
      if (!context.mounted) return;
      await _previewAndCommitImport(
        ref,
        context,
        content,
        existingGroups: existingGroups,
        suggestedParentName: suggestedParent,
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('读取或解析书源文件失败：$e')));
    }
  } else if (choice == 'paste') {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    if (!context.mounted) return;

    final raw = await showInputDialog<String>(
      context: context,
      builder: (ctx, dialogRef, fields) {
        final ctrl = fields.controller('ctrl', text: clip?.text?.trim());
        return AlertDialog(
          title: const Text('粘贴书源文本导入'),
          content: SizedBox(
            width: 460,
            child: TextField(
              controller: ctrl,
              maxLines: 6,
              decoration: const InputDecoration(
                hintText: '粘贴 JSON 或 Base64+Zlib 书源包文本…',
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text),
              child: const Text('解析预览'),
            ),
          ],
        );
      },
    );

    if (raw != null && raw.trim().isNotEmpty && context.mounted) {
      await _previewAndCommitImport(
        ref,
        context,
        raw,
        existingGroups: existingGroups,
      );
    }
  }
}

Future<void> _previewAndCommitImport(
  WidgetRef ref,
  BuildContext context,
  String rawText, {
  required List<String> existingGroups,
  String? suggestedParentName,
}) async {
  List<ImportedSourcePreview> previews;
  try {
    previews = SourceImportExport.parseRawPayload(rawText);
  } catch (e) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('解析失败：$e')));
    return;
  }

  final scriptCount = previews.where((p) => p.usesScriptEngine).length;
  final nativeCount = previews.length - scriptCount;

  final selected = <int>{for (var i = 0; i < previews.length; i++) i};

  var useUnifiedParent = true;

  final confirmed = await showInputDialog<(List<BookSource>, String?)>(
    context: context,
    builder: (ctx, dialogRef, fields) {
      final parentCtrl = fields.controller(
        'parentCtrl',
        text:
            (suggestedParentName != null &&
                suggestedParentName.trim().isNotEmpty)
            ? suggestedParentName.trim()
            : (existingGroups.isNotEmpty
                  ? existingGroups.first
                  : BookSource.defaultParentGroup),
      );
      return StatefulBuilder(
        builder: (ctx, setModalState) {
          final scheme = Theme.of(ctx).colorScheme;
          return AlertDialog(
            title: Text('书源导入预览 (${previews.length} 条)'),
            content: SizedBox(
              width: 540,
              height: 480,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('统一归入自定义父书源'),
                    subtitle: const Text('方便后续折叠管理或一键整组删除'),
                    value: useUnifiedParent,
                    onChanged: (v) => setModalState(() => useUnifiedParent = v),
                  ),
                  if (useUnifiedParent) ...[
                    TextField(
                      controller: parentCtrl,
                      decoration: const InputDecoration(
                        labelText: '父书源名称（可自定义命名）',
                        isDense: true,
                      ),
                    ),
                    if (existingGroups.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            for (final g in existingGroups) ...[
                              ActionChip(
                                visualDensity: VisualDensity.compact,
                                label: Text(g),
                                onPressed: () =>
                                    setModalState(() => parentCtrl.text = g),
                              ),
                              const SizedBox(width: 6),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ],
                  const SizedBox(height: 8),
                  Text(
                    'OPDS / JSON：$nativeCount 条 · 网页脚本源：$scriptCount 条',
                    style: Theme.of(ctx).textTheme.bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      if (nativeCount > 0)
                        ActionChip(
                          visualDensity: VisualDensity.compact,
                          label: Text('仅标准源 ($nativeCount)'),
                          onPressed: () {
                            setModalState(() {
                              selected
                                ..clear()
                                ..addAll([
                                  for (var i = 0; i < previews.length; i++)
                                    if (!previews[i].usesScriptEngine) i,
                                ]);
                            });
                          },
                        ),
                      if (scriptCount > 0)
                        ActionChip(
                          visualDensity: VisualDensity.compact,
                          label: Text('仅脚本源 ($scriptCount)'),
                          onPressed: () {
                            setModalState(() {
                              selected
                                ..clear()
                                ..addAll([
                                  for (var i = 0; i < previews.length; i++)
                                    if (previews[i].usesScriptEngine) i,
                                ]);
                            });
                          },
                        ),
                      ActionChip(
                        visualDensity: VisualDensity.compact,
                        label: Text('全选 (${previews.length})'),
                        onPressed: () {
                          setModalState(() {
                            selected.addAll(
                              List.generate(previews.length, (i) => i),
                            );
                          });
                        },
                      ),
                      ActionChip(
                        visualDensity: VisualDensity.compact,
                        label: const Text('清空'),
                        onPressed: () => setModalState(selected.clear),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Expanded(
                    child: ListView.builder(
                      itemCount: previews.length,
                      itemBuilder: (_, i) {
                        final item = previews[i];
                        return CheckboxListTile(
                          dense: true,
                          value: selected.contains(i),
                          onChanged: (v) {
                            setModalState(() {
                              if (v == true) {
                                selected.add(i);
                              } else {
                                selected.remove(i);
                              }
                            });
                          },
                          title: Text(
                            item.source.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${item.source.type.label} · ${item.source.displayDomain}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        );
                      },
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
                onPressed: selected.isEmpty
                    ? null
                    : () {
                        final chosen = selected
                            .map((i) => previews[i].source)
                            .toList();
                        final targetParent = useUnifiedParent
                            ? parentCtrl.text.trim()
                            : null;
                        Navigator.pop(ctx, (chosen, targetParent));
                      },
                child: Text('导入选中 (${selected.length})'),
              ),
            ],
          );
        },
      );
    },
  );

  if (!context.mounted || confirmed == null || confirmed.$1.isEmpty) return;
  final added = await ref
      .read(bookSourcesProvider.notifier)
      .importSources(confirmed.$1, targetParentGroup: confirmed.$2);
  if (!context.mounted || added < 0) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(
        confirmed.$2 != null && confirmed.$2!.isNotEmpty
            ? '已导入 $added 条书源至父书源「${confirmed.$2}」'
            : '已导入 $added 条书源（重复项已自动跳过）',
      ),
    ),
  );
}
