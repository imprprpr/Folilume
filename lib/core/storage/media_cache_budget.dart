import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;

/// Tiered memory & disk budget manager for comic archives, decoded bitmaps,
/// and temporary extraction directories. Also exposed for P6 storage cleanup
/// and future v1.7 offline cache accounting.
class MediaCacheBudget {
  MediaCacheBudget._();

  static final MediaCacheBudget instance = MediaCacheBudget._();

  /// Max compressed image bytes retained inside a single open comic archive LRU.
  int maxCompressedBytes = 48 * 1024 * 1024; // 48 MB

  /// Max decoded bitmap bytes in Flutter's global [ImageCache].
  int maxDecodedBitmapBytes = 96 * 1024 * 1024; // 96 MB

  /// Max disk budget for temporary archive extraction / rebuildable media cache.
  int get diskLimit => maxDiskCacheBytes.clamp(0, maxExtractTotalBytes);
  static final _active = <String>{};
  static void track(Directory dir) => _active.add(p.canonicalize(dir.path));
  static void release(Directory dir) =>
      _active.remove(p.canonicalize(dir.path));
  static final _readers = <String, int>{};

  static void Function() hold(Iterable<String> paths) {
    final keys = paths.map(p.canonicalize).toSet();
    for (final key in keys) {
      _readers.update(key, (count) => count + 1, ifAbsent: () => 1);
    }
    var released = false;
    return () {
      if (released) return;
      released = true;
      for (final key in keys) {
        final count = _readers[key]!;
        if (count == 1) {
          _readers.remove(key);
        } else {
          _readers[key] = count - 1;
        }
      }
    };
  }

  static bool busy(String path) {
    if (p.basename(path) == '.restore-undo') return true;
    final canon = p.canonicalize(path);
    if (_active.contains(canon)) return true;
    for (final tracked in [..._active, ..._readers.keys]) {
      if (tracked == canon ||
          p.isWithin(tracked, canon) ||
          p.isWithin(canon, tracked)) {
        return true;
      }
    }
    return false;
  }

  int maxDiskCacheBytes = 256 * 1024 * 1024; // 256 MB

  /// Extraction safety guards for TAR / CBR / CB7 archives.
  int maxExtractTotalBytes = 512 * 1024 * 1024; // 512 MB
  int maxExtractSingleEntryBytes = 64 * 1024 * 1024; // 64 MB
  int maxExtractFileCount = 4000;

  /// Applies [maxDecodedBitmapBytes] to Flutter's global [ImageCache].
  void applyImageCacheBudget() {
    try {
      final cache = PaintingBinding.instance.imageCache;
      if (cache.maximumSizeBytes > maxDecodedBitmapBytes) {
        cache.maximumSizeBytes = maxDecodedBitmapBytes;
      }
    } catch (_) {
      // Safe no-op in pure Dart unit tests without binding.
    }
  }

  /// Computes a viewport-aware decode width for static comic/illustration images.
  /// Returns `null` for animated formats (GIF/WebP/APNG) so animation playback
  /// is never flattened or corrupted.
  int? computeTargetDecodeWidth({
    required double viewportWidth,
    required double devicePixelRatio,
    required bool isDoublePage,
    bool isAnimated = false,
  }) {
    if (isAnimated) return null;
    if (!viewportWidth.isFinite || viewportWidth <= 0) return 1440;
    final dpr = devicePixelRatio.isFinite && devicePixelRatio > 0
        ? devicePixelRatio
        : 2.0;
    final perSlotWidth = isDoublePage ? viewportWidth * 0.52 : viewportWidth;
    return (perSlotWidth * dpr).round().clamp(360, 2400);
  }

  /// Rejects archive entry paths attempting directory traversal (Zip-Slip),
  /// absolute paths, drive letters, or NUL bytes.
  static bool isSafeArchiveEntryPath(String rawPath) {
    if (rawPath.isEmpty || rawPath.contains('\u0000')) return false;
    final normalized = rawPath.replaceAll('\\', '/');
    if (normalized.startsWith('/') || normalized.startsWith('~')) return false;
    if (RegExp(r'^[a-zA-Z]:').hasMatch(normalized)) return false;
    final segments = normalized.split('/');
    for (final seg in segments) {
      if (seg == '..') return false;
    }
    return true;
  }

  /// Sweeps orphaned `lumina_comic_*` extraction temp directories left behind
  /// by abnormal process termination or crashes.
  Future<int> cleanupOrphanedComicTempDirs({Directory? tempRoot}) async {
    final root = tempRoot ?? Directory.systemTemp;
    if (!await root.exists()) return 0;
    var reclaimedBytes = 0;
    try {
      await for (final entity in root.list(followLinks: false)) {
        if (entity is Directory &&
            !busy(entity.path) &&
            p.basename(entity.path).startsWith('lumina_comic_')) {
          reclaimedBytes += await _directorySize(entity);
          try {
            await entity.delete(recursive: true);
          } catch (_) {
            // Ignore in-use directories.
          }
        }
      }
    } catch (_) {
      // Ignore permission errors on shared system temp roots.
    }
    return reclaimedBytes;
  }

  static Future<int> _directorySize(Directory dir) async {
    var total = 0;
    try {
      await for (final entity in dir.list(recursive: true)) {
        if (entity is File) {
          total += await entity.length();
        }
      }
    } catch (_) {}
    return total;
  }
}
