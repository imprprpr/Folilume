import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../parsers/media_format_utils.dart';
import '../sources/image_request_headers.dart';

@immutable
class MediaSaveResult {
  const MediaSaveResult({
    required this.saved,
    this.cancelled = false,
    this.savedPath,
    this.displayName,
    this.message = '',
  });

  final bool saved;
  final bool cancelled;
  final String? savedPath;
  final String? displayName;
  final String message;
}

@immutable
class BatchMediaSaveResult {
  const BatchMediaSaveResult({
    required this.savedCount,
    required this.failedCount,
    required this.cancelled,
    this.targetDirectory,
    this.message = '',
  });

  final int savedCount;
  final int failedCount;
  final bool cancelled;
  final String? targetDirectory;
  final String message;
}

/// Cross-platform service for saving viewed comic pages, online manga images,
/// and light-novel illustrations to the user's photo gallery (Android MediaStore)
/// or local disk (Windows / macOS).
class MediaSaveService {
  MediaSaveService({
    MethodChannel? channel,
    this.httpClient,
    this.fallbackDirectoryResolver,
  }) : _channel = channel ?? const MethodChannel('lumina_read/media_save');

  static final MediaSaveService instance = MediaSaveService();

  final MethodChannel _channel;
  final http.Client? httpClient;
  final Future<Directory?> Function()? fallbackDirectoryResolver;

  static String sanitizeFileName(String raw, {required String extension}) {
    final ext = extension.toLowerCase().replaceAll('.', '').trim();
    final safeExt = ext.isEmpty ? 'jpg' : ext;
    var base = raw.trim();
    if (base.isEmpty) {
      base = 'lumina_${DateTime.now().millisecondsSinceEpoch}';
    }
    // Strip existing image extension if already present.
    base = base.replaceFirst(
      RegExp(
        r'\.(jpg|jpeg|png|webp|gif|apng|bmp|heic|heif|avif)$',
        caseSensitive: false,
      ),
      '',
    );
    base = base
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
        .replaceAll(RegExp(r'\s+'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    if (base.isEmpty) {
      base = 'lumina_image';
    }
    if (base.length > 72) {
      base = base.substring(0, 72);
    }
    return '$base.$safeExt';
  }

  static String mimeTypeForExtension(String ext) {
    switch (ext.toLowerCase().replaceAll('.', '')) {
      case 'png':
      case 'apng':
        return 'image/png';
      case 'webp':
        return 'image/webp';
      case 'gif':
        return 'image/gif';
      case 'bmp':
        return 'image/bmp';
      case 'heic':
        return 'image/heic';
      case 'heif':
        return 'image/heif';
      case 'avif':
        return 'image/avif';
      case 'jpg':
      case 'jpeg':
      default:
        return 'image/jpeg';
    }
  }

  /// Saves raw image bytes to Android MediaStore (`Pictures/Lumina Read/...`)
  /// or prompts a save location on desktop (or writes to [overrideDirectory]
  /// in batch/test mode).
  Future<MediaSaveResult> saveImageBytes({
    required Uint8List bytes,
    required String suggestedName,
    String subFolder = 'Lumina Read',
    Directory? overrideDirectory,
  }) async {
    if (bytes.isEmpty) {
      return const MediaSaveResult(saved: false, message: '图片数据为空，无法保存');
    }
    final ext = MediaFormatUtils.detectImageExtension(bytes);
    final fileName = sanitizeFileName(suggestedName, extension: ext);
    final mime = mimeTypeForExtension(ext);

    if (overrideDirectory != null) {
      await overrideDirectory.create(recursive: true);
      final target = _uniqueFilePath(overrideDirectory.path, fileName);
      await File(target).writeAsBytes(bytes, flush: true);
      return MediaSaveResult(
        saved: true,
        savedPath: target,
        displayName: p.basename(target),
        message: '已保存至 $target',
      );
    }

    if (!kIsWeb && Platform.isAndroid) {
      try {
        final raw = await _channel.invokeMapMethod<String, dynamic>(
          'saveImageToGallery',
          <String, dynamic>{
            'bytes': bytes,
            'fileName': fileName,
            'mimeType': mime,
            'subFolder': subFolder,
          },
        );
        final uri = raw?['uri'] as String?;
        final path = raw?['path'] as String?;
        return MediaSaveResult(
          saved: true,
          savedPath: path ?? uri,
          displayName: fileName,
          message: uri?.startsWith('file:') == true
              ? '已保存到应用目录（$path），卸载前请另存'
              : '已保存到相册（Pictures/$subFolder/$fileName）',
        );
      } on PlatformException catch (e) {
        return MediaSaveResult(
          saved: false,
          message: '保存图片失败：${e.message ?? e.code}',
        );
      }
    }

    // Desktop (Windows / macOS / Linux): let user pick save destination or use fallback dir.
    if (fallbackDirectoryResolver != null) {
      final dir = await fallbackDirectoryResolver!();
      if (dir == null) {
        return const MediaSaveResult(
          saved: false,
          cancelled: true,
          message: '已取消保存',
        );
      }
      await dir.create(recursive: true);
      final target = _uniqueFilePath(dir.path, fileName);
      await File(target).writeAsBytes(bytes, flush: true);
      return MediaSaveResult(
        saved: true,
        savedPath: target,
        displayName: p.basename(target),
        message: '已保存至 $target',
      );
    }

    try {
      final pickedUri = await FilePicker.saveFile(
        dialogTitle: '保存图片',
        fileName: fileName,
        bytes: bytes,
      );
      if (pickedUri == null) {
        return const MediaSaveResult(
          saved: false,
          cancelled: true,
          message: '已取消保存',
        );
      }
      final pickedPath = pickedUri.scheme == 'file'
          ? pickedUri.toFilePath()
          : pickedUri.toString();
      return MediaSaveResult(
        saved: true,
        savedPath: pickedPath,
        displayName: p.basename(pickedPath),
        message: '已保存至 $pickedPath',
      );
    } catch (_) {
      final fallback =
          await getDownloadsDirectory() ??
          await getApplicationDocumentsDirectory();
      final outDir = Directory(p.join(fallback.path, subFolder));
      await outDir.create(recursive: true);
      final target = _uniqueFilePath(outDir.path, fileName);
      await File(target).writeAsBytes(bytes, flush: true);
      return MediaSaveResult(
        saved: true,
        savedPath: target,
        displayName: p.basename(target),
        message: '已保存至 $target',
      );
    }
  }

  /// Downloads an online manga image using ONLY its scoped [ResolvedImageRequest]
  /// headers (never leaking credentials across sources) and saves it to device.
  Future<MediaSaveResult> downloadAndSaveOnlineImage({
    required ResolvedImageRequest request,
    required String suggestedName,
    String subFolder = 'Lumina Read',
    Directory? overrideDirectory,
  }) async {
    final uri = Uri.tryParse(request.url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return const MediaSaveResult(saved: false, message: '图片链接无效，无法保存');
    }
    final client = httpClient ?? http.Client();
    final ownsClient = httpClient == null;
    try {
      final resp = await client
          .send(http.Request('GET', uri)..headers.addAll(request.headers))
          .timeout(const Duration(seconds: 25));
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return MediaSaveResult(
          saved: false,
          message: '图片下载失败（HTTP ${resp.statusCode}）',
        );
      }
      const limit = 32 * 1024 * 1024;
      if ((resp.contentLength ?? 0) > limit) {
        await resp.stream.listen(null).cancel();
        return const MediaSaveResult(saved: false, message: '图片超过 32 MB，已中止保存');
      }
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in resp.stream.timeout(
        const Duration(seconds: 25),
      )) {
        if (buffer.length + chunk.length > limit) {
          return const MediaSaveResult(
            saved: false,
            message: '图片超过 32 MB，已中止保存',
          );
        }
        buffer.add(chunk);
      }
      final bytes = buffer.takeBytes();
      if (bytes.isEmpty || !MediaFormatUtils.isLikelyImageBytes(bytes)) {
        return const MediaSaveResult(saved: false, message: '返回内容不是有效图片，已中止保存');
      }
      return await saveImageBytes(
        bytes: bytes,
        suggestedName: suggestedName,
        subFolder: subFolder,
        overrideDirectory: overrideDirectory,
      );
    } catch (e) {
      return MediaSaveResult(saved: false, message: '下载保存失败：$e');
    } finally {
      if (ownsClient) {
        client.close();
      }
    }
  }

  /// Batch-saves a list of comic pages (local or already-loaded bytes).
  Future<BatchMediaSaveResult> saveComicPages({
    required int pageCount,
    required Future<Uint8List?> Function(int index) loadPageBytes,
    required String bookTitle,
    String? chapterLabel,
    bool Function()? isCancelled,
    void Function(int completed, int total)? onProgress,
    Directory? overrideDirectory,
  }) async {
    if (pageCount <= 0) {
      return const BatchMediaSaveResult(
        savedCount: 0,
        failedCount: 0,
        cancelled: false,
        message: '没有可保存的图片',
      );
    }

    Directory? desktopTargetDir = overrideDirectory;
    final safeFolder = _sanitizeFolderSegment(
      chapterLabel != null && chapterLabel.trim().isNotEmpty
          ? '${bookTitle}_$chapterLabel'
          : bookTitle,
    );

    if (desktopTargetDir == null && !kIsWeb && !Platform.isAndroid) {
      if (fallbackDirectoryResolver != null) {
        desktopTargetDir = await fallbackDirectoryResolver!();
      } else {
        final chosenUri = await FilePicker.pickDirectory(
          dialogTitle: '选择漫画图片保存目录',
        );
        if (chosenUri == null) {
          return const BatchMediaSaveResult(
            savedCount: 0,
            failedCount: 0,
            cancelled: true,
            message: '已取消保存',
          );
        }
        final chosenPath = chosenUri.scheme == 'file'
            ? chosenUri.toFilePath()
            : chosenUri.path;
        desktopTargetDir = Directory(p.join(chosenPath, safeFolder));
      }
      if (desktopTargetDir == null) {
        return const BatchMediaSaveResult(
          savedCount: 0,
          failedCount: 0,
          cancelled: true,
          message: '已取消保存',
        );
      }
      await desktopTargetDir.create(recursive: true);
    }

    var saved = 0;
    var failed = 0;
    for (var i = 0; i < pageCount; i++) {
      if (isCancelled != null && isCancelled()) {
        return BatchMediaSaveResult(
          savedCount: saved,
          failedCount: failed,
          cancelled: true,
          targetDirectory: desktopTargetDir?.path,
          message: '已取消（已保存 $saved 页）',
        );
      }
      try {
        final bytes = await loadPageBytes(i);
        if (bytes == null || bytes.isEmpty) {
          failed++;
        } else {
          final pageNum = (i + 1).toString().padLeft(4, '0');
          final res = await saveImageBytes(
            bytes: bytes,
            suggestedName: '${safeFolder}_p$pageNum',
            subFolder: 'Lumina Read/$safeFolder',
            overrideDirectory: desktopTargetDir,
          );
          if (res.saved) {
            saved++;
          } else {
            failed++;
          }
        }
      } catch (_) {
        failed++;
      }
      onProgress?.call(i + 1, pageCount);
    }

    return BatchMediaSaveResult(
      savedCount: saved,
      failedCount: failed,
      cancelled: false,
      targetDirectory:
          desktopTargetDir?.path ?? 'Pictures/Lumina Read/$safeFolder',
      message: failed == 0 ? '已保存全部 $saved 页图片' : '已保存 $saved 页，失败 $failed 页',
    );
  }

  static String _sanitizeFolderSegment(String raw) {
    var s = raw
        .trim()
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
        .replaceAll(RegExp(r'\s+'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    if (s.isEmpty) s = 'Comic';
    if (s.length > 48) s = s.substring(0, 48);
    return s;
  }

  static String _uniqueFilePath(String dir, String fileName) {
    var candidate = p.join(dir, fileName);
    if (!File(candidate).existsSync()) return candidate;
    final ext = p.extension(fileName);
    final stem = p.basenameWithoutExtension(fileName);
    for (var n = 1; n <= 999; n++) {
      candidate = p.join(dir, '${stem}_$n$ext');
      if (!File(candidate).existsSync()) return candidate;
    }
    return p.join(dir, '${stem}_${DateTime.now().millisecondsSinceEpoch}$ext');
  }
}
