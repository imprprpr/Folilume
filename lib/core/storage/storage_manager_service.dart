import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'library_store.dart';
import 'media_cache_budget.dart';

/// Selectable rebuildable cleanup categories. Never includes original books,
/// covers, active indexes, or user wallpapers.
enum CacheCleanupTarget {
  decodedImageCache('内存解码图片缓存', '可随时重新解码，不影响原书'),
  comicTempDirs('漫画临时解压目录', '压缩包阅读残留的临时目录'),
  updateApks('更新下载安装包', '缓存目录中已下载的旧安装包'),
  damagedIndexSnapshots('历史损坏索引快照', '恢复后保留的 .damaged-* 诊断副本');

  const CacheCleanupTarget(this.label, this.description);
  final String label;
  final String description;
}

@immutable
class StorageUsageBreakdown {
  const StorageUsageBreakdown({
    required this.originalBooksBytes,
    required this.coversBytes,
    required this.indexAndProgressBytes,
    required this.wallpapersBytes,
    required this.rebuildableCacheBytes,
    required this.tempFilesBytes,
    required this.backupsBytes,
    this.offlineDownloadsBytes = 0,
    this.offlineTempBytes = 0,
  });

  final int originalBooksBytes;
  final int coversBytes;
  final int indexAndProgressBytes;
  final int wallpapersBytes;
  final int rebuildableCacheBytes;
  final int tempFilesBytes;
  final int backupsBytes;
  final int offlineDownloadsBytes;
  final int offlineTempBytes;

  int get totalBytes =>
      originalBooksBytes +
      coversBytes +
      indexAndProgressBytes +
      wallpapersBytes +
      rebuildableCacheBytes +
      tempFilesBytes +
      backupsBytes +
      offlineDownloadsBytes +
      offlineTempBytes;

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

@immutable
class CacheCleanupPreviewItem {
  const CacheCleanupPreviewItem({
    required this.target,
    required this.path,
    required this.bytes,
  });

  final CacheCleanupTarget target;
  final String path;
  final int bytes;
}

@immutable
class CacheCleanupPreview {
  const CacheCleanupPreview({
    required this.items,
    required this.estimatedReclaimBytes,
  });

  final List<CacheCleanupPreviewItem> items;
  final int estimatedReclaimBytes;
}

@immutable
class CacheCleanupResult {
  const CacheCleanupResult({
    required this.reclaimedBytes,
    required this.deletedCount,
    required this.failures,
  });

  final int reclaimedBytes;
  final int deletedCount;
  final List<String> failures;
}

/// Storage accounting & safe rebuildable cache cleanup service (P6).
/// Also provides reusable directory accounting primitives for v1.7 offline
/// download capacity budgets.
class StorageManagerService {
  StorageManagerService(
    this.store, {
    Directory? cacheDirectoryOverride,
    Directory? tempDirectoryOverride,
  }) : _cacheDirOverride = cacheDirectoryOverride,
       _tempDirOverride = tempDirectoryOverride;

  final LibraryStore store;
  final Directory? _cacheDirOverride;
  final Directory? _tempDirOverride;

  Future<Directory> backupsDirectory() async {
    final vault = await store.vaultDirectory();
    return Directory(p.join(vault.path, 'backups'));
  }

  Future<Directory?> _resolveCacheDir() async {
    if (_cacheDirOverride != null) return _cacheDirOverride;
    try {
      return await getTemporaryDirectory().timeout(
        const Duration(milliseconds: 500),
      );
    } catch (_) {
      return null;
    }
  }

  Future<Directory?> _resolveTempRoot() async {
    if (_tempDirOverride != null) return _tempDirOverride;
    try {
      return await getTemporaryDirectory().timeout(
        const Duration(milliseconds: 500),
      );
    } catch (_) {
      return null;
    }
  }

  /// Computes categorized disk usage for books, covers, indexes, wallpapers,
  /// rebuildable caches, temp files, and backups.
  Future<StorageUsageBreakdown> computeUsage() async {
    final vault = await store.vaultDirectory();
    final booksBytes = await _dirSize(Directory(p.join(vault.path, 'books')));
    final coversBytes = await _dirSize(Directory(p.join(vault.path, 'covers')));
    final wallpapersBytes = await _dirSize(
      Directory(p.join(vault.path, 'wallpapers')),
    );
    final backupsBytes = await _dirSize(
      Directory(p.join(vault.path, 'backups')),
    );
    final offlineDir = Directory(p.join(vault.path, 'offline'));
    var offlineBytes = 0;
    var offlineTempBytes = 0;
    if (await offlineDir.exists()) {
      await for (final entity in offlineDir.list(followLinks: false)) {
        final base = p.basename(entity.path);
        if (base.startsWith('.tmp-')) {
          // M03: Account offline .tmp-* staging directories separately from
          // completed offline chapters so temp usage is transparent.
          if (entity is Directory) {
            offlineTempBytes += await _dirSize(entity);
          } else if (entity is File) {
            offlineTempBytes += await _safeFileLen(entity);
          }
          continue;
        }
        if (entity is Directory) {
          offlineBytes += await _dirSize(entity);
        } else if (entity is File) {
          offlineBytes += await _safeFileLen(entity);
        }
      }
    }

    var indexBytes = 0;
    if (await vault.exists()) {
      await for (final entity in vault.list(followLinks: false)) {
        if (entity is File) {
          final name = p.basename(entity.path);
          if (name.startsWith('library_index.json') ||
              name.startsWith('reading_progress.json') ||
              name.startsWith('book_sources.json') ||
              name.startsWith('source_identity.json') ||
              name.startsWith('manga_follows.json') ||
              name.startsWith('offline_manifests.json') ||
              name.startsWith('offline_queue.json')) {
            indexBytes += await _safeFileLen(entity);
          }
        }
      }
    }

    final cachePreview = await previewCleanup(const {
      CacheCleanupTarget.decodedImageCache,
      CacheCleanupTarget.updateApks,
    });
    final tempPreview = await previewCleanup(const {
      CacheCleanupTarget.comicTempDirs,
      CacheCleanupTarget.damagedIndexSnapshots,
    });
    // Exclude offline `.tmp-*` from generic tempFilesBytes so offlineTempBytes
    // is accounted cleanly in its own dedicated bucket without double-counting.
    final genericTempBytes = tempPreview.items
        .where((it) => !p.basename(it.path).startsWith('.tmp-'))
        .fold<int>(0, (sum, it) => sum + it.bytes);

    return StorageUsageBreakdown(
      originalBooksBytes: booksBytes,
      coversBytes: coversBytes,
      indexAndProgressBytes: indexBytes,
      wallpapersBytes: wallpapersBytes,
      rebuildableCacheBytes: cachePreview.estimatedReclaimBytes,
      tempFilesBytes: genericTempBytes,
      backupsBytes: backupsBytes,
      offlineDownloadsBytes: offlineBytes,
      offlineTempBytes: offlineTempBytes,
    );
  }

  /// Previews exact rebuildable files and bytes that will be deleted for [targets].
  /// Strictly limits candidates to owned rebuildable files/directories.
  Future<CacheCleanupPreview> previewCleanup(
    Set<CacheCleanupTarget> targets,
  ) async {
    final items = <CacheCleanupPreviewItem>[];
    var total = 0;

    if (targets.contains(CacheCleanupTarget.decodedImageCache)) {
      var memBytes = 0;
      try {
        memBytes = PaintingBinding.instance.imageCache.currentSizeBytes;
      } catch (_) {}
      if (memBytes > 0) {
        items.add(
          CacheCleanupPreviewItem(
            target: CacheCleanupTarget.decodedImageCache,
            path: '<memory:imageCache>',
            bytes: memBytes,
          ),
        );
        total += memBytes;
      }
    }

    if (targets.contains(CacheCleanupTarget.comicTempDirs)) {
      final tempRoot = await _resolveTempRoot();
      if (tempRoot != null && await tempRoot.exists()) {
        try {
          await for (final entity in tempRoot.list(followLinks: false)) {
            if (entity is Directory &&
                !MediaCacheBudget.busy(entity.path) &&
                p.basename(entity.path).startsWith('lumina_comic_')) {
              final sz = await _dirSize(entity);
              items.add(
                CacheCleanupPreviewItem(
                  target: CacheCleanupTarget.comicTempDirs,
                  path: entity.path,
                  bytes: sz,
                ),
              );
              total += sz;
            }
          }
        } catch (_) {}
      }
      // Also check orphaned vault .import-* / .restore-* / offline .tmp-* temp dirs
      // (strictly skipping active/busy directories tracked in MediaCacheBudget, M03).
      final vault = await store.vaultDirectory();
      for (final parent in [
        vault,
        Directory(p.join(vault.path, 'books')),
        Directory(p.join(vault.path, 'offline')),
      ]) {
        if (!await parent.exists()) continue;
        final isOfflineParent = p.basename(parent.path) == 'offline';
        try {
          await for (final entity in parent.list(followLinks: false)) {
            final base = p.basename(entity.path);
            final isTempDir = isOfflineParent
                ? base.startsWith('.tmp-')
                : (base.startsWith('.import-') || base.startsWith('.restore-'));
            if (entity is Directory &&
                !MediaCacheBudget.busy(entity.path) &&
                isTempDir) {
              final sz = await _dirSize(entity);
              items.add(
                CacheCleanupPreviewItem(
                  target: CacheCleanupTarget.comicTempDirs,
                  path: entity.path,
                  bytes: sz,
                ),
              );
              total += sz;
            }
          }
        } catch (_) {}
      }
    }

    if (targets.contains(CacheCleanupTarget.updateApks)) {
      final cacheDir = await _resolveCacheDir();
      if (cacheDir != null) {
        final updDir = Directory(p.join(cacheDir.path, 'updates'));
        if (await updDir.exists()) {
          try {
            await for (final entity in updDir.list(followLinks: false)) {
              if (entity is File) {
                final sz = await _safeFileLen(entity);
                items.add(
                  CacheCleanupPreviewItem(
                    target: CacheCleanupTarget.updateApks,
                    path: entity.path,
                    bytes: sz,
                  ),
                );
                total += sz;
              }
            }
          } catch (_) {}
        }
      }
    }

    if (targets.contains(CacheCleanupTarget.damagedIndexSnapshots)) {
      final vault = await store.vaultDirectory();
      if (await vault.exists()) {
        try {
          await for (final entity in vault.list(followLinks: false)) {
            if (entity is File &&
                p.basename(entity.path).contains('.damaged-')) {
              final sz = await _safeFileLen(entity);
              items.add(
                CacheCleanupPreviewItem(
                  target: CacheCleanupTarget.damagedIndexSnapshots,
                  path: entity.path,
                  bytes: sz,
                ),
              );
              total += sz;
            }
          }
        } catch (_) {}
      }
    }

    return CacheCleanupPreview(items: items, estimatedReclaimBytes: total);
  }

  /// Executes cleanup for [targets] and reports actual reclaimed bytes & failures.
  Future<CacheCleanupResult> executeCleanup(
    Set<CacheCleanupTarget> targets,
  ) async {
    final preview = await previewCleanup(targets);
    var reclaimed = 0;
    var deleted = 0;
    final failures = <String>[];

    for (final item in preview.items) {
      if (item.target == CacheCleanupTarget.decodedImageCache) {
        try {
          PaintingBinding.instance.imageCache.clear();
          PaintingBinding.instance.imageCache.clearLiveImages();
          reclaimed += item.bytes;
          deleted++;
        } catch (e) {
          failures.add('内存图片缓存清理失败：$e');
        }
        continue;
      }

      try {
        if (MediaCacheBudget.busy(item.path)) continue;
        final type = FileSystemEntity.typeSync(item.path, followLinks: false);
        if (type == FileSystemEntityType.directory) {
          await Directory(item.path).delete(recursive: true);
          reclaimed += item.bytes;
          deleted++;
        } else if (type == FileSystemEntityType.file) {
          await File(item.path).delete();
          reclaimed += item.bytes;
          deleted++;
        }
      } catch (e) {
        failures.add('${p.basename(item.path)}：$e');
      }
    }

    if (reclaimed > 0) {
      invalidateAvailableSpaceCache();
    }

    return CacheCleanupResult(
      reclaimedBytes: reclaimed,
      deletedCount: deleted,
      failures: failures,
    );
  }

  static final _spaceProbes = <String, Future<int?>>{};
  static final _lastSpaceProbe = <String, ({DateTime at, int bytes})>{};
  static const int _spaceCacheMinBytes = 64 * 1024 * 1024;

  /// Clears cached free-space readings after storage cleanup or before explicit
  /// user-triggered retries so reclaimed space is observed immediately (H08).
  static void invalidateAvailableSpaceCache() => _lastSpaceProbe.clear();

  /// Deduplicates simultaneous probes and caches roomy reads per location.
  /// Tight (< 64 MiB) readings are never cached so post-cleanup retries observe
  /// recovered storage immediately.
  static Future<int?> probeAvailableSpaceBytes(
    Directory dir, {
    bool forceRefresh = false,
  }) {
    final target = dir.absolute.path;
    final drive = Platform.isWindows
        ? RegExp(r'^([A-Za-z]):').firstMatch(target)?.group(1)
        : null;
    final key = drive?.toUpperCase() ?? target;
    final cached = _lastSpaceProbe[key];
    if (!forceRefresh &&
        cached != null &&
        DateTime.now().difference(cached.at) < const Duration(seconds: 15)) {
      return Future.value(cached.bytes);
    }
    return _spaceProbes.putIfAbsent(key, () async {
      try {
        final bytes = await _readAvailableSpace(dir, drive);
        if (bytes != null && bytes >= _spaceCacheMinBytes) {
          _lastSpaceProbe[key] = (at: DateTime.now(), bytes: bytes);
        } else {
          _lastSpaceProbe.remove(key);
        }
        return bytes;
      } finally {
        _spaceProbes.remove(key);
      }
    });
  }

  static Future<int?> _readAvailableSpace(Directory dir, String? drive) async {
    try {
      if (Platform.isWindows) {
        if (drive == null) return null;
        final res = await Process.run('powershell.exe', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          "([System.IO.DriveInfo]::new('$drive')).AvailableFreeSpace",
        ]).timeout(const Duration(seconds: 6));
        if (res.exitCode != 0) return null;
        final value = int.tryParse(res.stdout.toString().trim());
        return value != null && value >= 0 ? value : null;
      }
      final target = await dir.exists()
          ? dir.absolute.path
          : dir.parent.absolute.path;
      final res = await Process.run('df', [
        '-k',
        target,
      ]).timeout(const Duration(seconds: 6));
      if (res.exitCode != 0) return null;
      final lines = res.stdout.toString().trim().split('\n');
      if (lines.length < 2) return null;
      final cols = lines.last.trim().split(RegExp(r'\s+'));
      final kb = cols.length >= 4 ? int.tryParse(cols[3]) : null;
      return kb != null && kb >= 0 ? kb * 1024 : null;
    } catch (_) {
      return null;
    }
  }

  static Future<int> _dirSize(Directory dir) async {
    if (!await dir.exists()) return 0;
    var total = 0;
    try {
      await for (final entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is File) {
          total += await _safeFileLen(entity);
        }
      }
    } catch (_) {}
    return total;
  }

  static Future<int> _safeFileLen(File f) async {
    try {
      return await f.length();
    } catch (_) {
      return 0;
    }
  }
}
