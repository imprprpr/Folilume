import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/storage/library_backup_service.dart';
import '../../core/storage/storage_manager_service.dart';
import '../discover/discover_providers.dart';
import 'library_providers.dart';

/// Glassmorphic「存储、缓存与备份」card embedded in [AppearanceTab] (P5 & P6).
class StorageAndBackupCard extends ConsumerStatefulWidget {
  const StorageAndBackupCard({super.key, this.storageManager});

  final StorageManagerService? storageManager;

  @override
  ConsumerState<StorageAndBackupCard> createState() =>
      _StorageAndBackupCardState();
}

class _StorageAndBackupCardState extends ConsumerState<StorageAndBackupCard> {
  StorageUsageBreakdown? _usage;
  bool _loadingUsage = false;
  bool _busyAction = false;

  StorageManagerService _manager() {
    return widget.storageManager ??
        StorageManagerService(ref.read(libraryStoreProvider));
  }

  @override
  void initState() {
    super.initState();
    _refreshUsage();
  }

  Future<void> _refreshUsage() async {
    if (_loadingUsage) return;
    setState(() => _loadingUsage = true);
    try {
      final usage = await _manager().computeUsage();
      if (!mounted) return;
      setState(() => _usage = usage);
    } finally {
      if (mounted) setState(() => _loadingUsage = false);
    }
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(behavior: SnackBarBehavior.floating, content: Text(msg)),
    );
  }

  Future<void> _openCleanupPreviewSheet() async {
    if (_busyAction) return;
    final store = ref.read(libraryStoreProvider);
    final mgr = StorageManagerService(store);
    final selected = <CacheCleanupTarget>{
      CacheCleanupTarget.decodedImageCache,
      CacheCleanupTarget.comicTempDirs,
      CacheCleanupTarget.updateApks,
    };
    var preview = await mgr.previewCleanup(selected);
    if (!mounted) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          title: const Text('清理可重建缓存'),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '仅清理选定范围内可重建的临时与缓存文件，不会删除原书、封面、书签或阅读进度。',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                const SizedBox(height: 10),
                for (final target in CacheCleanupTarget.values)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(target.label),
                    subtitle: Text(target.description),
                    value: selected.contains(target),
                    onChanged: (v) async {
                      if (v == true) {
                        selected.add(target);
                      } else {
                        selected.remove(target);
                      }
                      final next = await mgr.previewCleanup(selected);
                      if (ctx.mounted) {
                        setModalState(() => preview = next);
                      }
                    },
                  ),
                const Divider(),
                Text(
                  '预计清理 ${preview.items.length} 项，释放 ${StorageUsageBreakdown.formatBytes(preview.estimatedReclaimBytes)}',
                  style: Theme.of(ctx).textTheme.labelMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: selected.isEmpty
                  ? null
                  : () => Navigator.pop(ctx, true),
              child: const Text('开始清理'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _busyAction = true);
    try {
      final res = await mgr.executeCleanup(selected);
      if (!mounted) return;
      final reclaimedStr = StorageUsageBreakdown.formatBytes(
        res.reclaimedBytes,
      );
      final msg = res.failures.isEmpty
          ? '已清理 ${res.deletedCount} 项，实际释放 $reclaimedStr'
          : '已释放 $reclaimedStr（${res.failures.length} 项清理失败：${res.failures.first}）';
      _showSnack(msg);
      await _refreshUsage();
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _exportBackup() async {
    if (_busyAction) return;
    setState(() => _busyAction = true);
    try {
      final store = ref.read(libraryStoreProvider);
      final mgr = StorageManagerService(store);
      final backupsDir = await mgr.backupsDirectory();
      await backupsDir.create(recursive: true);
      final ts = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '-')
          .split('.')
          .first;
      final outPath = p.join(backupsDir.path, 'LuminaRead_backup_$ts.lrbak');

      final res = await LibraryBackupService(store).exportBackup(
        outputPath: outPath,
        flushPending: () => ref.read(libraryProvider.notifier).flushProgress(),
      );
      if (!mounted) return;
      _showSnack(
        '已导出整库备份（${res.bookCount} 本书，${StorageUsageBreakdown.formatBytes(res.archiveBytes)}）：${p.basename(res.archivePath)}',
      );
      await _refreshUsage();
    } catch (e) {
      _showSnack('导出备份失败：$e');
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _importBackupWithPreflight() async {
    if (_busyAction) return;
    final picked = await FilePicker.pickFiles(
      dialogTitle: '选择 Lumina Read 备份包（.lrbak）',
      type: FileType.custom,
      allowedExtensions: const ['lrbak', 'zip'],
    );
    if (picked.isEmpty || !mounted) return;
    final path = picked.first.path;
    if (path == null || path.isEmpty) return;

    final store = ref.read(libraryStoreProvider);
    final backupSvc = LibraryBackupService(store);

    BackupPreflightReport preflight;
    try {
      preflight = await backupSvc.inspectBackup(path);
    } catch (e) {
      _showSnack('备份预检失败：$e');
      return;
    }
    if (!mounted) return;

    var policy = RestoreConflictPolicy.keepNewer;
    final proceed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          scrollable: true,
          title: const Text('恢复备份预检'),
          content: SizedBox(
            width: 440,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '备份格式 v${preflight.formatVersion} · 创建版本 ${preflight.appVersion}\n'
                  '包含书目 ${preflight.totalBooksInBackup} 本 · 书源 ${preflight.totalSourcesInBackup} 条 · 预计负载 ${StorageUsageBreakdown.formatBytes(preflight.estimatedPayloadBytes)}',
                ),
                const SizedBox(height: 8),
                Text(
                  '新增 ${preflight.newBookIds.length} 本 · 重复 ${preflight.duplicateBookIds.length} 本 · 冲突 ${preflight.conflictingBookIds.length} 本 · 缺失原件 ${preflight.missingOriginalIds.length} 本',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                if (preflight.existingLibraryCorrupted) ...[
                  const SizedBox(height: 8),
                  Text(
                    '检测到当前书库索引损坏，恢复时将先保留损坏原件副本再从备份重建书库。',
                    style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                      color: Theme.of(ctx).colorScheme.error,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
                if (preflight.reauthRequiredSources.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    '有 ${preflight.reauthRequiredSources.length} 个书源已脱敏，恢复后需重新登录。',
                    style: Theme.of(ctx).textTheme.bodySmall
                        ?.copyWith(color: Theme.of(ctx).colorScheme.primary),
                  ),
                ],
                const SizedBox(height: 12),
                DropdownButtonFormField<RestoreConflictPolicy>(
                  initialValue: policy,
                  decoration: const InputDecoration(
                    labelText: '冲突处理策略',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  items: const [
                    DropdownMenuItem(
                      value: RestoreConflictPolicy.keepNewer,
                      child: Text('保留较新进度并合并书签（推荐）'),
                    ),
                    DropdownMenuItem(
                      value: RestoreConflictPolicy.skipExisting,
                      child: Text('跳过已有书目，仅导入新增'),
                    ),
                    DropdownMenuItem(
                      value: RestoreConflictPolicy.overwrite,
                      child: Text('用备份覆盖已有进度'),
                    ),
                  ],
                  onChanged: (v) {
                    if (v != null) setModalState(() => policy = v);
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('校验并恢复'),
            ),
          ],
        ),
      ),
    );
    if (proceed != true || !mounted) return;

    setState(() => _busyAction = true);
    try {
      final res = await backupSvc.restoreBackup(
        backupPath: path,
        policy: policy,
      );
      if (!mounted) return;
      if (res.success) {
        await ref.read(libraryProvider.notifier).reloadFromStore();
        await ref.read(settingsProvider.notifier).reload();
        await ref.read(parentGroupsProvider.notifier).reload();
        await ref.read(bookSourcesProvider.notifier).reload();
        await ref.read(globalSearchPresetProvider.notifier).reload();
        if (!mounted) return;
        _showSnack(
          '恢复完成：新增 ${res.addedBooks} 本，更新 ${res.updatedBooks} 本，跳过 ${res.skippedBooks} 本',
        );
        await _refreshUsage();
      } else {
        _showSnack(res.errorMessage ?? '恢复失败');
      }
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _rescanMissingFiles() async {
    if (_busyAction) return;
    final uri = await FilePicker.pickDirectory(dialogTitle: '选择要重扫的本地书籍文件夹');
    if (uri == null || !mounted) return;
    final dirPath = uri.scheme == 'file' ? uri.toFilePath() : uri.path;
    if (dirPath.isEmpty) return;

    setState(() => _busyAction = true);
    try {
      final store = ref.read(libraryStoreProvider);
      final res = await LibraryBackupService(store)
          .rescanAndRebind(Directory(dirPath));
      if (!mounted) return;
      if (res.reboundBookIds.isNotEmpty) {
        await ref.read(libraryProvider.notifier).reloadFromStore();
      }
      _showSnack(
        '重扫完成：自动按摘要重绑 ${res.reboundBookIds.length} 本，待确认同名冲突 ${res.pendingConfirmation.length} 本，仍缺失 ${res.stillMissingBookIds.length} 本',
      );
      await _refreshUsage();
    } catch (e) {
      _showSnack('重扫失败：$e');
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _exportLegacyMergedIndex() async {
    if (_busyAction) return;
    setState(() => _busyAction = true);
    try {
      await ref.read(libraryProvider.notifier).flushProgress();
      await ref.read(libraryStoreProvider).exportLegacyMergedIndex();
      _showSnack('已将最新阅读进度合并写回旧版兼容索引（library_index.json）');
    } catch (e) {
      _showSnack('写入旧版兼容索引失败：$e');
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  String _formatTime(DateTime dt) {
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    final s = dt.second.toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (lastSavedAt, hasUnsaved, lastError) = ref.watch(
      libraryProvider.select(
        (s) => (s.lastSavedAt, s.hasUnsavedChanges, s.lastSaveError),
      ),
    );
    final usage = _usage;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.storage_rounded, size: 20, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '存储、缓存与备份',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
                IconButton(
                  tooltip: _loadingUsage ? '正在统计…' : '刷新存储统计',
                  visualDensity: VisualDensity.compact,
                  onPressed: _loadingUsage ? null : _refreshUsage,
                  icon: Icon(
                    Icons.refresh_rounded,
                    size: 18,
                    color: _loadingUsage ? scheme.outline : null,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              lastSavedAt != null
                  ? '最近成功保存：${_formatTime(lastSavedAt)}${hasUnsaved ? ' · 有待保存进度' : ' · 已同步'}'
                  : (hasUnsaved ? '有未落盘的阅读进度' : '书库与独立进度索引运行正常'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: lastError != null
                    ? scheme.error
                    : (hasUnsaved ? scheme.primary : scheme.onSurfaceVariant),
                fontWeight: (hasUnsaved || lastError != null)
                    ? FontWeight.w600
                    : FontWeight.w400,
              ),
            ),
            if (lastError != null) ...[
              const SizedBox(height: 4),
              Text(
                lastError,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: scheme.error),
              ),
            ],
            if (usage != null) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  _UsagePill(
                    label: '原书',
                    value: StorageUsageBreakdown.formatBytes(
                      usage.originalBooksBytes,
                    ),
                  ),
                  _UsagePill(
                    label: '封面',
                    value: StorageUsageBreakdown.formatBytes(usage.coversBytes),
                  ),
                  _UsagePill(
                    label: '索引',
                    value: StorageUsageBreakdown.formatBytes(
                      usage.indexAndProgressBytes,
                    ),
                  ),
                  _UsagePill(
                    label: '缓存/临时',
                    value: StorageUsageBreakdown.formatBytes(
                      usage.rebuildableCacheBytes + usage.tempFilesBytes,
                    ),
                  ),
                  _UsagePill(
                    label: '备份',
                    value: StorageUsageBreakdown.formatBytes(
                      usage.backupsBytes,
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                if (hasUnsaved || lastError != null)
                  FilledButton.icon(
                    onPressed: _busyAction
                        ? null
                        : () async {
                            final ok = await ref
                                .read(libraryProvider.notifier)
                                .retrySave();
                            _showSnack(ok ? '已成功保存待提交进度' : '重试保存失败，请检查空间');
                          },
                    icon: const Icon(Icons.sync_rounded, size: 17),
                    label: const Text('重试保存'),
                  ),
                FilledButton.tonalIcon(
                  onPressed: _busyAction ? null : _openCleanupPreviewSheet,
                  icon: const Icon(Icons.cleaning_services_outlined, size: 17),
                  label: const Text('清理缓存'),
                ),
                FilledButton.tonalIcon(
                  onPressed: _busyAction ? null : _exportBackup,
                  icon: const Icon(Icons.archive_outlined, size: 17),
                  label: const Text('导出整库备份'),
                ),
                OutlinedButton.icon(
                  onPressed: _busyAction ? null : _importBackupWithPreflight,
                  icon: const Icon(Icons.unarchive_outlined, size: 17),
                  label: const Text('恢复备份'),
                ),
                OutlinedButton.icon(
                  onPressed: _busyAction ? null : _rescanMissingFiles,
                  icon: const Icon(Icons.find_replace_rounded, size: 17),
                  label: const Text('重扫重绑'),
                ),
                OutlinedButton.icon(
                  onPressed: _busyAction ? null : _exportLegacyMergedIndex,
                  icon: const Icon(Icons.history_rounded, size: 17),
                  label: const Text('旧版兼容导出'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _UsagePill extends StatelessWidget {
  const _UsagePill({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        '$label：$value',
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: scheme.onSurfaceVariant,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
