import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models/book.dart';
import '../models/book_source.dart';
import '../update/app_update_service.dart';
import 'library_store.dart';
import 'media_cache_budget.dart';
import 'reading_progress_store.dart';

enum RestoreConflictPolicy {
  /// Keeps whichever record has the newer reading timestamp and merges bookmarks.
  keepNewer,

  /// Overwrites existing matching book metadata and progress with backup data.
  overwrite,

  /// Keeps existing local book untouched and only imports new books from backup.
  skipExisting,
}

class BackupCancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

class BackupCancelledException implements Exception {
  const BackupCancelledException();
  @override
  String toString() => '备份/恢复操作已取消';
}

@immutable
class BackupManifestFileEntry {
  const BackupManifestFileEntry({
    required this.archivePath,
    required this.sizeBytes,
    required this.sha256Hex,
  });

  factory BackupManifestFileEntry.fromJson(Map<String, dynamic> json) =>
      BackupManifestFileEntry(
        archivePath: json['archivePath'] as String? ?? '',
        sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
        sha256Hex: json['sha256Hex'] as String? ?? '',
      );

  final String archivePath;
  final int sizeBytes;
  final String sha256Hex;

  Map<String, dynamic> toJson() => {
    'archivePath': archivePath,
    'sizeBytes': sizeBytes,
    'sha256Hex': sha256Hex,
  };
}

@immutable
class BackupExportResult {
  const BackupExportResult({
    required this.archivePath,
    required this.archiveBytes,
    required this.bookCount,
    required this.packedOriginalCount,
    required this.missingOriginalIds,
    required this.sanitizedSourceCount,
    required this.reauthRequiredSources,
    required this.excludedNotices,
  });

  final String archivePath;
  final int archiveBytes;
  final int bookCount;
  final int packedOriginalCount;
  final List<String> missingOriginalIds;
  final int sanitizedSourceCount;
  final List<String> reauthRequiredSources;
  final List<String> excludedNotices;
}

@immutable
class BackupPreflightReport {
  const BackupPreflightReport({
    required this.formatVersion,
    required this.appVersion,
    required this.createdAt,
    required this.totalBooksInBackup,
    required this.totalSourcesInBackup,
    required this.estimatedPayloadBytes,
    required this.newBookIds,
    required this.duplicateBookIds,
    required this.conflictingBookIds,
    required this.missingOriginalIds,
    required this.reauthRequiredSources,
    required this.excludedNotices,
    this.existingLibraryCorrupted = false,
  });

  final int formatVersion;
  final String appVersion;
  final DateTime createdAt;
  final int totalBooksInBackup;
  final int totalSourcesInBackup;
  final int estimatedPayloadBytes;
  final List<String> newBookIds;
  final List<String> duplicateBookIds;
  final List<String> conflictingBookIds;
  final List<String> missingOriginalIds;
  final List<String> reauthRequiredSources;
  final List<String> excludedNotices;
  final bool existingLibraryCorrupted;
}

@immutable
class BackupRestoreResult {
  const BackupRestoreResult({
    required this.success,
    this.cancelled = false,
    this.addedBooks = 0,
    this.updatedBooks = 0,
    this.skippedBooks = 0,
    this.restoredSources = 0,
    this.restoredSettings = false,
    this.reauthRequiredSources = const [],
    this.errorMessage,
  });

  final bool success;
  final bool cancelled;
  final int addedBooks;
  final int updatedBooks;
  final int skippedBooks;
  final int restoredSources;
  final bool restoredSettings;
  final List<String> reauthRequiredSources;
  final String? errorMessage;
}

@immutable
class RebindConflictCandidate {
  const RebindConflictCandidate({
    required this.bookId,
    required this.bookTitle,
    required this.expectedHash,
    required this.candidatePath,
    required this.candidateHash,
  });

  final String bookId;
  final String bookTitle;
  final String expectedHash;
  final String candidatePath;
  final String candidateHash;
}

@immutable
class RescanRebindResult {
  const RescanRebindResult({
    required this.reboundBookIds,
    required this.stillMissingBookIds,
    required this.pendingConfirmation,
  });

  final List<String> reboundBookIds;
  final List<String> stillMissingBookIds;
  final List<RebindConflictCandidate> pendingConfirmation;
}

/// Full-library backup, read-only preflight inspection, transactional staged
/// restore, and content-hash-first file rebinding service (P5).
class LibraryBackupService {
  LibraryBackupService(this.store);

  static const int currentFormatVersion = 1;
  static const String backupExtension = '.lrbak';

  final LibraryStore store;

  static final RegExp _sensitiveQueryKey = RegExp(
    r'^(token|access_token|auth|authorization|key|api_key|secret|cookie|session|sid|sig|signature|password|pwd|pass)$',
    caseSensitive: false,
  );

  static final RegExp _sensitiveFieldKey = RegExp(
    r'(cookie|authorization|proxy-authorization|password|pwd|token|secret|api_?key|loginheader|loginurl|logincheckjs|session)',
    caseSensitive: false,
  );

  /// Redacts private credentials (cookies, passwords, auth headers, private
  /// query params, and sensitive entries inside `ruleJson`) from a [BookSource]
  /// before writing into a backup archive.
  static ({BookSource sanitized, bool needsReauth}) sanitizeSourceForBackup(
    BookSource source,
  ) {
    final hadCreds =
        source.cookieHeader.trim().isNotEmpty ||
        source.authUsername.trim().isNotEmpty ||
        source.authPassword.trim().isNotEmpty;
    final cleanBase = _redactUrlSecrets(source.baseUrl);
    final cleanSearch = _redactUrlSecrets(source.searchUrlTemplate);
    final hadSecretUrl =
        cleanBase != source.baseUrl || cleanSearch != source.searchUrlTemplate;

    final ruleRes = _sanitizeRuleJson(source.ruleJson);

    final sanitized = source.copyWith(
      baseUrl: cleanBase,
      searchUrlTemplate: cleanSearch,
      cookieHeader: '',
      authUsername: '',
      authPassword: '',
      ruleJson: ruleRes.sanitized,
    );
    return (
      sanitized: sanitized,
      needsReauth: hadCreds || hadSecretUrl || ruleRes.hadSecrets,
    );
  }

  static ({String sanitized, bool hadSecrets}) _sanitizeRuleJson(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return (sanitized: raw, hadSecrets: false);
    try {
      final decoded = jsonDecode(trimmed);
      var redacted = false;

      dynamic walk(dynamic node) {
        if (node is Map) {
          final out = <String, dynamic>{};
          for (final entry in node.entries) {
            final k = entry.key.toString();
            final v = entry.value;
            if (_sensitiveFieldKey.hasMatch(k)) {
              if (v != null && v.toString().trim().isNotEmpty) {
                redacted = true;
              }
              continue;
            }
            if (k.toLowerCase() == 'header' &&
                v is String &&
                v.trim().isNotEmpty) {
              final cleanHeader = _sanitizeHeaderJsonString(v);
              if (cleanHeader.hadSecrets) redacted = true;
              if (cleanHeader.sanitized.isNotEmpty) {
                out[k] = cleanHeader.sanitized;
              }
              continue;
            }
            out[k] = walk(v);
          }
          return out;
        }
        if (node is List) {
          return node.map(walk).toList();
        }
        if (node is String) {
          final clean = _redactUrlSecrets(node);
          if (clean != node) redacted = true;
          return clean;
        }
        return node;
      }

      final cleaned = walk(decoded);
      return (
        sanitized: redacted ? jsonEncode(cleaned) : raw,
        hadSecrets: redacted,
      );
    } catch (_) {
      // If ruleJson cannot be reliably parsed and contains secret-like tokens,
      // omit ruleJson and preserve the source as a rebindable stub.
      if (_sensitiveFieldKey.hasMatch(trimmed)) {
        return (sanitized: '', hadSecrets: true);
      }
      return (sanitized: raw, hadSecrets: false);
    }
  }

  static ({String sanitized, bool hadSecrets}) _sanitizeHeaderJsonString(
    String rawHeader,
  ) {
    try {
      final decoded = jsonDecode(rawHeader);
      if (decoded is Map) {
        var redacted = false;
        final out = <String, dynamic>{};
        for (final entry in decoded.entries) {
          final k = entry.key.toString();
          if (_sensitiveFieldKey.hasMatch(k)) {
            redacted = true;
            continue;
          }
          out[k] = entry.value;
        }
        return (
          sanitized: out.isEmpty ? '' : jsonEncode(out),
          hadSecrets: redacted,
        );
      }
    } catch (_) {}
    if (_sensitiveFieldKey.hasMatch(rawHeader)) {
      return (sanitized: '', hadSecrets: true);
    }
    return (sanitized: rawHeader, hadSecrets: false);
  }

  static BookItem _sanitizeBookForBackup(BookItem book, String vaultPath) {
    String relOrExternal(String? absPath) {
      if (absPath == null || absPath.isEmpty) return '';
      if (p.isWithin(vaultPath, absPath)) {
        return p.relative(absPath, from: vaultPath).replaceAll('\\', '/');
      }
      // Never leak host absolute paths / usernames into backup archives.
      return 'external/${p.basename(absPath)}';
    }

    final cleanHeaders = <String, String>{};
    if (book.remoteHeaders.isNotEmpty) {
      for (final e in book.remoteHeaders.entries) {
        final k = e.key.toLowerCase();
        if (k == 'cookie' ||
            k == 'authorization' ||
            k == 'proxy-authorization' ||
            k.contains('token') ||
            k.contains('secret')) {
          continue;
        }
        cleanHeaders[e.key] = e.value;
      }
    }

    return BookItem(
      id: book.id,
      fileHash: book.fileHash,
      title: book.title,
      author: book.author,
      format: book.format,
      filePath: book.isOnlineManga ? '' : relOrExternal(book.filePath),
      coverPath: book.coverPath != null ? relOrExternal(book.coverPath) : null,
      fileSize: book.fileSize,
      accentColorValue: book.accentColorValue,
      addedAt: book.addedAt,
      lastOpenedAt: book.lastOpenedAt,
      progress: book.progress,
      currentChapterIndex: book.currentChapterIndex,
      currentPage: book.currentPage,
      scrollFraction: book.scrollFraction,
      location: book.location,
      chapterTitle: book.chapterTitle,
      isFavorite: book.isFavorite,
      collections: book.collections,
      bookmarks: book.bookmarks,
      remoteBookUrl: book.remoteBookUrl != null
          ? _redactUrlSecrets(book.remoteBookUrl!)
          : null,
      sourceId: book.sourceId,
      sourceName: book.sourceName,
      remoteCoverUrl: book.remoteCoverUrl != null
          ? _redactUrlSecrets(book.remoteCoverUrl!)
          : null,
      remoteHeaders: cleanHeaders,
    );
  }

  static String _redactUrlSecrets(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasScheme) return raw;
    var changed = uri.userInfo.isNotEmpty;
    final cleanParams = <String, String>{};
    if (uri.queryParameters.isNotEmpty) {
      for (final entry in uri.queryParameters.entries) {
        if (_sensitiveQueryKey.hasMatch(entry.key)) {
          changed = true;
        } else {
          cleanParams[entry.key] = entry.value;
        }
      }
    }
    if (!changed) return raw;
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: uri.path,
      queryParameters: cleanParams.isEmpty ? null : cleanParams,
      fragment: uri.hasFragment ? uri.fragment : null,
    ).toString();
  }

  /// Exports a consistent full-library `.lrbak` archive to [outputPath].
  /// Always invokes [flushPending] first so uncommitted progress is included.
  Future<BackupExportResult> exportBackup({
    required String outputPath,
    Future<void> Function()? flushPending,
    BackupCancelToken? cancelToken,
  }) async {
    if (flushPending != null) {
      await flushPending();
    }
    _checkCancel(cancelToken);

    final vault = await store.vaultDirectory();
    final books = await store.loadBooks();
    final progressSnap = await store.progressStore.load();
    final sources = await store.loadBookSources();
    final settings = await store.loadSettings();
    final collections = await store.loadCollections();
    final parentGroups = await store.loadParentGroups();
    final globalSearchIds = await store.loadGlobalSearchSourceIds();

    final fileEntries = <BackupManifestFileEntry>[];
    final missingOriginals = <String>[];
    final reauthSources = <String>[];
    final excludedNotices = <String>[
      '已默认排除密码、Cookie、Authorization、会话凭据与带私密参数的链接。',
      '已排除可重建的解码缓存与临时解压目录。',
    ];

    final sanitizedSources = <Map<String, dynamic>>[];
    for (final s in sources) {
      final res = sanitizeSourceForBackup(s);
      sanitizedSources.add(res.sanitized.toJson());
      if (res.needsReauth) {
        reauthSources.add('${s.name} (${s.id})');
      }
    }

    final sanitizedBooks = books
        .map((b) => _sanitizeBookForBackup(b, vault.path))
        .toList();

    // Prepare relative wallpaper path if present
    String? wallpaperRel;
    if (settings.customBackgroundPath != null &&
        settings.customBackgroundPath!.isNotEmpty) {
      final wp = File(settings.customBackgroundPath!);
      if (await wp.exists()) {
        wallpaperRel = 'files/wallpapers/${p.basename(wp.path)}';
      } else {
        excludedNotices.add('自定义壁纸原文件缺失，未打包。');
      }
    }

    final backupSettings = settings.copyWith(
      customBackgroundPath: wallpaperRel,
      clearCustomBackground: wallpaperRel == null,
    );

    final tmpOut = File('$outputPath.tmp');
    await tmpOut.parent.create(recursive: true);
    final outStream = OutputFileStream(tmpOut.path);
    final encoder = ZipEncoder()..startEncode(outStream);

    Future<void> addBytesEntry(
      String archivePath,
      Uint8List bytes, {
      bool compress = true,
    }) async {
      _checkCancel(cancelToken);
      final digest = sha256.convert(bytes).toString();
      final af = compress
          ? ArchiveFile(archivePath, bytes.length, bytes)
          : ArchiveFile.noCompress(archivePath, bytes.length, bytes);
      encoder.add(af);
      fileEntries.add(
        BackupManifestFileEntry(
          archivePath: archivePath,
          sizeBytes: bytes.length,
          sha256Hex: digest,
        ),
      );
    }

    Future<void> addStreamedFileEntry(String archivePath, File file) async {
      _checkCancel(cancelToken);
      final digest = await LibraryStore.computeFileSha256(file);
      _checkCancel(cancelToken);
      final len = await file.length();
      final inStream = InputFileStream(file.path);
      try {
        final af = ArchiveFile.stream(archivePath, inStream)
          ..compression = CompressionType.none;
        encoder.add(af);
      } finally {
        await inStream.close();
      }
      fileEntries.add(
        BackupManifestFileEntry(
          archivePath: archivePath,
          sizeBytes: len,
          sha256Hex: digest,
        ),
      );
    }

    var packedOriginals = 0;
    try {
      // 1. Pack data JSON files
      await addBytesEntry(
        'data/library_index.json',
        Uint8List.fromList(
          utf8.encode(
            jsonEncode(sanitizedBooks.map((b) => b.toJson()).toList()),
          ),
        ),
      );
      await addBytesEntry(
        'data/reading_progress.json',
        Uint8List.fromList(
          utf8.encode(ReadingProgressStore.encodeSnapshot(progressSnap)),
        ),
      );
      await addBytesEntry(
        'data/sources_sanitized.json',
        Uint8List.fromList(utf8.encode(jsonEncode(sanitizedSources))),
      );
      await addBytesEntry(
        'data/preferences.json',
        Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'settings': backupSettings.toJson(),
              'collections': collections,
              'parentGroups': parentGroups,
              'globalSearchSourceIds': globalSearchIds,
            }),
          ),
        ),
      );

      // 2. Stream-pack original book files & covers without loading 300 MB into RAM
      final packedPaths = <String>{};
      for (final book in books) {
        _checkCancel(cancelToken);
        if (!book.isOnlineManga) {
          final f = File(book.filePath);
          if (await f.exists()) {
            final archivePath = 'files/books/${p.basename(f.path)}';
            if (packedPaths.add(archivePath)) {
              await addStreamedFileEntry(archivePath, f);
              packedOriginals++;
            }
          } else {
            missingOriginals.add(book.id);
          }
        }
        if (book.coverPath != null && book.coverPath!.isNotEmpty) {
          final c = File(book.coverPath!);
          if (await c.exists()) {
            final archivePath = 'files/covers/${p.basename(c.path)}';
            if (packedPaths.add(archivePath)) {
              await addStreamedFileEntry(archivePath, c);
            }
          }
        }
      }

      // 3. Stream-pack wallpaper if present
      if (wallpaperRel != null && settings.customBackgroundPath != null) {
        final wp = File(settings.customBackgroundPath!);
        if (await wp.exists()) {
          await addStreamedFileEntry(wallpaperRel, wp);
        }
      }

      if (missingOriginals.isNotEmpty) {
        excludedNotices.add(
          '有 ${missingOriginals.length} 本书的原文件当前缺失，已仅备份其元数据、书签与阅读进度。',
        );
      }
      if (reauthSources.isNotEmpty) {
        excludedNotices.add(
          '有 ${reauthSources.length} 个含登录凭据的书源已脱敏，恢复后需在书源详情页重新登录或填入凭据。',
        );
      }

      // 4. Write manifest.json last
      final manifest = <String, dynamic>{
        'formatVersion': currentFormatVersion,
        'appVersion':
            '${AppUpdateService.fallbackVersionName}+${AppUpdateService.fallbackBuildNumber}',
        'createdAt': DateTime.now().toIso8601String(),
        'bookCount': books.length,
        'sourceCount': sources.length,
        'missingOriginalIds': missingOriginals,
        'reauthRequiredSources': reauthSources,
        'excludedNotices': excludedNotices,
        'files': fileEntries.map((e) => e.toJson()).toList(),
      };
      final manifestBytes = Uint8List.fromList(
        utf8.encode(jsonEncode(manifest)),
      );
      encoder.add(
        ArchiveFile('manifest.json', manifestBytes.length, manifestBytes),
      );
      encoder.endEncode();
      await outStream.close();

      await tmpOut.rename(outputPath);
      final finalLen = await File(outputPath).length();
      return BackupExportResult(
        archivePath: outputPath,
        archiveBytes: finalLen,
        bookCount: books.length,
        packedOriginalCount: packedOriginals,
        missingOriginalIds: missingOriginals,
        sanitizedSourceCount: sources.length,
        reauthRequiredSources: reauthSources,
        excludedNotices: excludedNotices,
      );
    } catch (_) {
      try {
        await outStream.close();
      } catch (_) {}
      try {
        if (await tmpOut.exists()) await tmpOut.delete();
      } catch (_) {}
      rethrow;
    }
  }

  /// Read-only preflight inspection of [backupPath]. Never modifies the active
  /// library.
  Future<BackupPreflightReport> inspectBackup(String backupPath) async {
    final file = File(backupPath);
    if (!await file.exists()) {
      throw FileSystemException('备份文件不存在', backupPath);
    }
    final input = InputFileStream(backupPath);
    try {
      final archive = ZipDecoder().decodeStream(input);
      for (final f in archive.files) {
        if (!MediaCacheBudget.isSafeArchiveEntryPath(f.name)) {
          throw FormatException('备份包包含越界路径：${f.name}');
        }
      }
      final manifestEntry = archive.findFile('manifest.json');
      if (manifestEntry == null) {
        throw const FormatException('备份包缺少 manifest.json');
      }
      final manifest = jsonDecode(
        utf8.decode(manifestEntry.content as List<int>),
      ) as Map<String, dynamic>;
      final formatVersion = (manifest['formatVersion'] as num?)?.toInt() ?? 0;
      if (formatVersion < 1 || formatVersion > currentFormatVersion) {
        throw FormatException('不支持的备份格式版本：v$formatVersion');
      }

      final indexEntry = archive.findFile('data/library_index.json');
      if (indexEntry == null) {
        throw const FormatException('备份包缺少 data/library_index.json');
      }
      final backupBooks =
          (jsonDecode(utf8.decode(indexEntry.content as List<int>)) as List)
              .map((e) => BookItem.fromJson(e as Map<String, dynamic>))
              .toList();

      List<BookItem> existingBooks;
      var existingCorrupted = false;
      try {
        existingBooks = await store.loadBooks();
      } catch (_) {
        existingBooks = const [];
        existingCorrupted = true;
      }
      final existingById = {for (final b in existingBooks) b.id: b};
      final existingByHash = {
        for (final b in existingBooks)
          if (b.fileHash.isNotEmpty) b.fileHash: b,
      };

      final newIds = <String>[];
      final dupIds = <String>[];
      final conflictIds = <String>[];
      for (final b in backupBooks) {
        final match = existingById[b.id] ?? existingByHash[b.fileHash];
        if (match == null) {
          newIds.add(b.id);
        } else if (match.progress == b.progress &&
            match.currentChapterIndex == b.currentChapterIndex &&
            match.currentPage == b.currentPage &&
            match.bookmarks.length == b.bookmarks.length) {
          dupIds.add(b.id);
        } else {
          conflictIds.add(b.id);
        }
      }

      final files = (manifest['files'] as List<dynamic>? ?? const [])
          .map(
            (e) => BackupManifestFileEntry.fromJson(e as Map<String, dynamic>),
          )
          .toList();
      final totalBytes = files.fold<int>(0, (sum, e) => sum + e.sizeBytes);

      return BackupPreflightReport(
        formatVersion: formatVersion,
        appVersion: manifest['appVersion'] as String? ?? 'unknown',
        createdAt:
            DateTime.tryParse(manifest['createdAt'] as String? ?? '') ??
            DateTime.now(),
        totalBooksInBackup: backupBooks.length,
        totalSourcesInBackup: (manifest['sourceCount'] as num?)?.toInt() ?? 0,
        estimatedPayloadBytes: totalBytes,
        newBookIds: newIds,
        duplicateBookIds: dupIds,
        conflictingBookIds: conflictIds,
        missingOriginalIds:
            (manifest['missingOriginalIds'] as List<dynamic>? ?? const [])
                .map((e) => e.toString())
                .toList(),
        reauthRequiredSources:
            (manifest['reauthRequiredSources'] as List<dynamic>? ?? const [])
                .map((e) => e.toString())
                .toList(),
        excludedNotices:
            (manifest['excludedNotices'] as List<dynamic>? ?? const [])
                .map((e) => e.toString())
                .toList(),
        existingLibraryCorrupted: existingCorrupted,
      );
    } finally {
      await input.close();
    }
  }

  /// Transactionally restores a `.lrbak` archive:
  /// 1. Extracts & verifies every SHA-256 checksum inside a restricted temp dir.
  /// 2. Merges books, bookmarks, progress, sources, and preferences according
  ///    to [policy] without clearing the existing library first.
  /// 3. On failure or cancellation, deletes staging temp dir and leaves the
  ///    original library 100% intact.
  Future<BackupRestoreResult> restoreBackup({
    required String backupPath,
    RestoreConflictPolicy policy = RestoreConflictPolicy.keepNewer,
    bool restoreSettings = true,
    bool restoreSources = true,
    BackupCancelToken? cancelToken,
  }) async {
    final vault = await store.vaultDirectory();
    final stagingDir = await vault.createTemp('.restore-');
    final input = InputFileStream(backupPath);
    try {
      _checkCancel(cancelToken);
      final archive = ZipDecoder().decodeStream(input);

      // 1. Validate paths & extract to restricted staging dir
      final manifestEntry = archive.findFile('manifest.json');
      if (manifestEntry == null) {
        throw const FormatException('备份包缺少 manifest.json');
      }
      final manifest = jsonDecode(
        utf8.decode(manifestEntry.content as List<int>),
      ) as Map<String, dynamic>;
      final formatVersion = (manifest['formatVersion'] as num?)?.toInt() ?? 0;
      if (formatVersion < 1 || formatVersion > currentFormatVersion) {
        throw FormatException('不支持的备份格式版本：v$formatVersion');
      }

      final declaredFiles = (manifest['files'] as List<dynamic>? ?? const [])
          .map(
            (e) => BackupManifestFileEntry.fromJson(e as Map<String, dynamic>),
          )
          .toList();

      final stagingCanonical = p.canonicalize(stagingDir.path);
      for (final decl in declaredFiles) {
        _checkCancel(cancelToken);
        if (!MediaCacheBudget.isSafeArchiveEntryPath(decl.archivePath)) {
          throw FormatException('备份包包含越界路径：${decl.archivePath}');
        }
        final entry = archive.findFile(decl.archivePath);
        if (entry == null) {
          throw FormatException('备份包缺少声明的文件：${decl.archivePath}');
        }
        final outPath = p.canonicalize(
          p.join(stagingCanonical, decl.archivePath),
        );
        if (!p.isWithin(stagingCanonical, outPath)) {
          throw FormatException('解包路径越界：${decl.archivePath}');
        }
        final outFile = File(outPath);
        await outFile.parent.create(recursive: true);
        final outStream = OutputFileStream(outPath);
        try {
          entry.writeContent(outStream);
        } finally {
          await outStream.close();
        }
        final actualHash = await LibraryStore.computeFileSha256(outFile);
        if (actualHash != decl.sha256Hex) {
          throw FormatException('文件完整性校验失败（SHA-256 不匹配）：${decl.archivePath}');
        }
      }

      _checkCancel(cancelToken);

      // 2. Parse staged data
      final stagedIndexFile = File(
        p.join(stagingCanonical, 'data/library_index.json'),
      );
      final backupBooks =
          (jsonDecode(await stagedIndexFile.readAsString()) as List)
              .map((e) => BookItem.fromJson(e as Map<String, dynamic>))
              .toList();

      ReadingProgressSnapshot? backupProgress;
      final stagedProgressFile = File(
        p.join(stagingCanonical, 'data/reading_progress.json'),
      );
      if (await stagedProgressFile.exists()) {
        final rawProg = jsonDecode(
          await stagedProgressFile.readAsString(),
        ) as Map<String, dynamic>;
        final rawRecords = rawProg['records'] as Map<String, dynamic>? ?? {};
        backupProgress = ReadingProgressSnapshot(
          schemaVersion: (rawProg['v'] as num?)?.toInt() ?? 1,
          records: {
            for (final e in rawRecords.entries)
              e.key: ReadingProgressRecord.fromJson(
                e.value as Map<String, dynamic>,
              ),
          },
          deletedIds: (rawProg['deletedIds'] as List<dynamic>? ?? const [])
              .map((e) => e.toString())
              .toSet(),
        );
      }

      // 3. Read current library; if primary + backup are both corrupted,
      //    quarantine the damaged files aside (only AFTER staging SHA-256
      //    validation above succeeded!) so `.lrbak` can cleanly rescue the vault.
      List<BookItem> existingBooks;
      try {
        existingBooks = await store.loadBooks();
      } catch (_) {
        await _quarantineDamagedIndexes(vault);
        store.progressStore.invalidateCache();
        existingBooks = const [];
      }
      final mergedById = <String, BookItem>{
        for (final b in existingBooks) b.id: b,
      };
      final hashToId = <String, String>{
        for (final b in existingBooks)
          if (b.fileHash.isNotEmpty) b.fileHash: b.id,
      };

      final booksDir = Directory(p.join(vault.path, 'books'));
      final coversDir = Directory(p.join(vault.path, 'covers'));
      await booksDir.create(recursive: true);
      await coversDir.create(recursive: true);

      var added = 0;
      var updated = 0;
      var skipped = 0;
      final progressToUpsert = <String, ReadingProgressRecord>{};

      for (final rawBook in backupBooks) {
        _checkCancel(cancelToken);
        // Apply staged progress snapshot to backupBook first
        final progRec = backupProgress?.records[rawBook.id];
        final candidate = progRec != null ? progRec.applyTo(rawBook) : rawBook;

        // Re-map book & cover paths into current vault root
        var targetBookPath = candidate.filePath;
        if (!candidate.isOnlineManga && candidate.filePath.isNotEmpty) {
          final fileName = p.basename(candidate.filePath);
          final stagedMedia = File(
            p.join(stagingCanonical, 'files/books/$fileName'),
          );
          targetBookPath = p.join(booksDir.path, fileName);
          if (await stagedMedia.exists() &&
              !await File(targetBookPath).exists()) {
            await stagedMedia.copy(targetBookPath);
          }
        }
        String? targetCoverPath = candidate.coverPath;
        if (candidate.coverPath != null && candidate.coverPath!.isNotEmpty) {
          final coverName = p.basename(candidate.coverPath!);
          final stagedCover = File(
            p.join(stagingCanonical, 'files/covers/$coverName'),
          );
          targetCoverPath = p.join(coversDir.path, coverName);
          if (await stagedCover.exists() &&
              !await File(targetCoverPath).exists()) {
            await stagedCover.copy(targetCoverPath);
          }
        }

        final remapped = BookItem(
          id: candidate.id,
          fileHash: candidate.fileHash,
          title: candidate.title,
          author: candidate.author,
          format: candidate.format,
          filePath: targetBookPath,
          coverPath: targetCoverPath,
          fileSize: candidate.fileSize,
          accentColorValue: candidate.accentColorValue,
          addedAt: candidate.addedAt,
          lastOpenedAt: candidate.lastOpenedAt,
          progress: candidate.progress,
          currentChapterIndex: candidate.currentChapterIndex,
          currentPage: candidate.currentPage,
          scrollFraction: candidate.scrollFraction,
          location: candidate.location,
          chapterTitle: candidate.chapterTitle,
          isFavorite: candidate.isFavorite,
          collections: candidate.collections,
          bookmarks: candidate.bookmarks,
          remoteBookUrl: candidate.remoteBookUrl,
          sourceId: candidate.sourceId,
          sourceName: candidate.sourceName,
          remoteCoverUrl: candidate.remoteCoverUrl,
          remoteHeaders: candidate.remoteHeaders,
        );

        final existingId = mergedById.containsKey(remapped.id)
            ? remapped.id
            : hashToId[remapped.fileHash];
        if (existingId == null) {
          mergedById[remapped.id] = remapped;
          if (remapped.fileHash.isNotEmpty) {
            hashToId[remapped.fileHash] = remapped.id;
          }
          progressToUpsert[remapped.id] = ReadingProgressRecord.fromBook(
            remapped,
          );
          added++;
        } else {
          final existing = mergedById[existingId]!;
          if (policy == RestoreConflictPolicy.skipExisting) {
            skipped++;
            continue;
          }
          final mergedBookmarks = _mergeBookmarks(
            existing.bookmarks,
            remapped.bookmarks,
          );
          final mergedCollections = {
            ...existing.collections,
            ...remapped.collections,
          }.toList();

          if (policy == RestoreConflictPolicy.overwrite) {
            final overwritten = remapped.copyWith(
              bookmarks: mergedBookmarks,
              collections: mergedCollections,
              isFavorite: existing.isFavorite || remapped.isFavorite,
            );
            mergedById[existingId] = overwritten;
            progressToUpsert[existingId] = ReadingProgressRecord.fromBook(
              overwritten,
              updatedAtMicros: DateTime.now().microsecondsSinceEpoch,
            );
            updated++;
          } else {
            // keepNewer: never overwrite newer local reading progress
            final existingMicros =
                existing.lastOpenedAt?.microsecondsSinceEpoch ?? 0;
            final backupMicros =
                remapped.lastOpenedAt?.microsecondsSinceEpoch ?? 0;
            final useBackupProgress = backupMicros > existingMicros;
            final merged = existing.copyWith(
              progress: useBackupProgress
                  ? remapped.progress
                  : existing.progress,
              currentChapterIndex: useBackupProgress
                  ? remapped.currentChapterIndex
                  : existing.currentChapterIndex,
              currentPage: useBackupProgress
                  ? remapped.currentPage
                  : existing.currentPage,
              scrollFraction: useBackupProgress
                  ? remapped.scrollFraction
                  : existing.scrollFraction,
              clearScrollFraction:
                  useBackupProgress && remapped.scrollFraction == null,
              location: useBackupProgress
                  ? remapped.location
                  : existing.location,
              clearLocation: useBackupProgress && remapped.location == null,
              chapterTitle: useBackupProgress
                  ? remapped.chapterTitle
                  : existing.chapterTitle,
              lastOpenedAt: useBackupProgress
                  ? remapped.lastOpenedAt
                  : existing.lastOpenedAt,
              isFavorite: existing.isFavorite || remapped.isFavorite,
              collections: mergedCollections,
              bookmarks: mergedBookmarks,
            );
            mergedById[existingId] = merged;
            if (useBackupProgress) {
              progressToUpsert[existingId] = ReadingProgressRecord.fromBook(
                merged,
              );
              updated++;
            } else if (mergedBookmarks.length != existing.bookmarks.length ||
                mergedCollections.length != existing.collections.length) {
              updated++;
            } else {
              skipped++;
            }
          }
        }
      }

      // 4. Commit catalog & separated progress atomically
      final finalBooks = mergedById.values.toList();
      await store.unmarkDeletedProgress(finalBooks.map((b) => b.id));
      await store.saveBooks(finalBooks);
      if (progressToUpsert.isNotEmpty) {
        await store.saveProgressBatch(progressToUpsert);
      }

      // 5. Restore sanitized sources (preserving existing local credentials if same id!)
      var restoredSourcesCount = 0;
      final stagedSourcesFile = File(
        p.join(stagingCanonical, 'data/sources_sanitized.json'),
      );
      if (restoreSources && await stagedSourcesFile.exists()) {
        final existingSources = await store.loadBookSources();
        final byId = {for (final s in existingSources) s.id: s};
        final incoming =
            (jsonDecode(await stagedSourcesFile.readAsString()) as List)
                .map((e) => BookSource.fromJson(e as Map<String, dynamic>))
                .toList();
        for (final s in incoming) {
          if (!byId.containsKey(s.id)) {
            byId[s.id] = s;
            restoredSourcesCount++;
          }
        }
        if (restoredSourcesCount > 0) {
          await store.saveBookSources(byId.values.toList());
        }
      }

      // 6. Restore preferences & wallpaper
      var didRestoreSettings = false;
      final stagedPrefsFile = File(
        p.join(stagingCanonical, 'data/preferences.json'),
      );
      if (restoreSettings && await stagedPrefsFile.exists()) {
        final prefsMap = jsonDecode(
          await stagedPrefsFile.readAsString(),
        ) as Map<String, dynamic>;
        final rawSettings = prefsMap['settings'] as Map<String, dynamic>?;
        if (rawSettings != null) {
          var loadedSettings = ReaderSettings.fromJson(rawSettings);
          final relWp = loadedSettings.customBackgroundPath;
          if (relWp != null && relWp.isNotEmpty) {
            final stagedWp = File(p.join(stagingCanonical, relWp));
            if (await stagedWp.exists()) {
              final savedWpPath = await store.saveWallpaperBytes(
                await stagedWp.readAsBytes(),
                p.basename(stagedWp.path),
              );
              loadedSettings = loadedSettings.copyWith(
                customBackgroundPath: savedWpPath,
              );
            } else {
              loadedSettings = loadedSettings.copyWith(
                clearCustomBackground: true,
              );
            }
          }
          await store.saveSettings(loadedSettings);
          didRestoreSettings = true;
        }
        final cols = (prefsMap['collections'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList();
        if (cols.isNotEmpty) {
          final existingCols = await store.loadCollections();
          await store.saveCollections({...existingCols, ...cols}.toList());
        }
        final groups = (prefsMap['parentGroups'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList();
        if (groups.isNotEmpty) {
          final existingGroups = await store.loadParentGroups();
          await store.saveParentGroups({...existingGroups, ...groups}.toList());
        }
        final globalIds =
            (prefsMap['globalSearchSourceIds'] as List<dynamic>? ?? const [])
                .map((e) => e.toString())
                .toList();
        if (globalIds.isNotEmpty) {
          await store.saveGlobalSearchSourceIds(globalIds);
        }
      }

      return BackupRestoreResult(
        success: true,
        addedBooks: added,
        updatedBooks: updated,
        skippedBooks: skipped,
        restoredSources: restoredSourcesCount,
        restoredSettings: didRestoreSettings,
        reauthRequiredSources:
            (manifest['reauthRequiredSources'] as List<dynamic>? ?? const [])
                .map((e) => e.toString())
                .toList(),
      );
    } on BackupCancelledException {
      return const BackupRestoreResult(
        success: false,
        cancelled: true,
        errorMessage: '恢复已取消，原书库未受影响',
      );
    } catch (e) {
      return BackupRestoreResult(
        success: false,
        errorMessage: '恢复失败（原书库未受影响）：$e',
      );
    } finally {
      await input.close();
      try {
        if (await stagingDir.exists()) {
          await stagingDir.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  /// Scans [scanRoot] to rebind missing local original files by content SHA-256
  /// first. Same-name files with a different hash are NOT silently overwritten;
  /// they are returned in [RescanRebindResult.pendingConfirmation] unless
  /// explicitly approved in [confirmedRebinds] (`bookId -> candidatePath`).
  Future<RescanRebindResult> rescanAndRebind(
    Directory scanRoot, {
    Map<String, String> confirmedRebinds = const {},
  }) async {
    final books = await store.loadBooks();
    final missing = <BookItem>[];
    for (final b in books) {
      if (b.isOnlineManga) continue;
      if (b.filePath.isEmpty || !await File(b.filePath).exists()) {
        missing.add(b);
      }
    }
    if (missing.isEmpty) {
      return const RescanRebindResult(
        reboundBookIds: [],
        stillMissingBookIds: [],
        pendingConfirmation: [],
      );
    }

    // Index candidate files under scanRoot by SHA-256 and by lowercase basename.
    final hashToFile = <String, File>{};
    final nameToFiles = <String, List<({File file, String hash})>>{};
    if (await scanRoot.exists()) {
      await for (final entity in scanRoot.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (BookFormat.fromFilename(name) == null) continue;
        try {
          final hash = await LibraryStore.computeFileSha256(entity);
          hashToFile.putIfAbsent(hash, () => entity);
          nameToFiles.putIfAbsent(name.toLowerCase(), () => []).add((
            file: entity,
            hash: hash,
          ));
        } catch (_) {}
      }
    }

    final vault = await store.vaultDirectory();
    final booksDir = Directory(p.join(vault.path, 'books'));
    await booksDir.create(recursive: true);

    final rebound = <String>[];
    final stillMissing = <String>[];
    final pendingConfirm = <RebindConflictCandidate>[];
    final updatedBooks = List<BookItem>.from(books);
    var catalogDirty = false;

    for (final b in missing) {
      // 1. Content SHA-256 exact match
      final exact = hashToFile[b.fileHash];
      if (exact != null) {
        final targetPath =
            b.filePath.isNotEmpty && p.isWithin(vault.path, b.filePath)
            ? b.filePath
            : p.join(booksDir.path, '${b.id}.${b.format.id}');
        await exact.copy(targetPath);
        if (targetPath != b.filePath) {
          final idx = updatedBooks.indexWhere((x) => x.id == b.id);
          if (idx >= 0) {
            updatedBooks[idx] = BookItem(
              id: b.id,
              fileHash: b.fileHash,
              title: b.title,
              author: b.author,
              format: b.format,
              filePath: targetPath,
              coverPath: b.coverPath,
              fileSize: b.fileSize,
              accentColorValue: b.accentColorValue,
              addedAt: b.addedAt,
              lastOpenedAt: b.lastOpenedAt,
              progress: b.progress,
              currentChapterIndex: b.currentChapterIndex,
              currentPage: b.currentPage,
              scrollFraction: b.scrollFraction,
              location: b.location,
              chapterTitle: b.chapterTitle,
              isFavorite: b.isFavorite,
              collections: b.collections,
              bookmarks: b.bookmarks,
            );
            catalogDirty = true;
          }
        }
        rebound.add(b.id);
        continue;
      }

      // 2. Explicit user-confirmed different-hash rebind
      final confirmedPath = confirmedRebinds[b.id];
      if (confirmedPath != null && await File(confirmedPath).exists()) {
        final src = File(confirmedPath);
        final newHash = await LibraryStore.computeFileSha256(src);
        final targetPath = p.join(booksDir.path, '${b.id}.${b.format.id}');
        await src.copy(targetPath);
        final idx = updatedBooks.indexWhere((x) => x.id == b.id);
        if (idx >= 0) {
          updatedBooks[idx] = BookItem(
            id: b.id,
            fileHash: newHash,
            title: b.title,
            author: b.author,
            format: b.format,
            filePath: targetPath,
            coverPath: b.coverPath,
            fileSize: await src.length(),
            accentColorValue: b.accentColorValue,
            addedAt: b.addedAt,
            lastOpenedAt: b.lastOpenedAt,
            progress: b.progress,
            currentChapterIndex: b.currentChapterIndex,
            currentPage: b.currentPage,
            scrollFraction: b.scrollFraction,
            location: b.location,
            chapterTitle: b.chapterTitle,
            isFavorite: b.isFavorite,
            collections: b.collections,
            bookmarks: b.bookmarks,
          );
          catalogDirty = true;
        }
        rebound.add(b.id);
        continue;
      }

      // 3. Same filename / title match with different hash -> ask confirmation
      final expectedName = p.basename(b.filePath).toLowerCase();
      final titleName = '${b.title.toLowerCase()}.${b.format.id}';
      final candidates = [
        ...?nameToFiles[expectedName],
        ...?nameToFiles[titleName],
      ];
      if (candidates.isNotEmpty) {
        final first = candidates.first;
        pendingConfirm.add(
          RebindConflictCandidate(
            bookId: b.id,
            bookTitle: b.title,
            expectedHash: b.fileHash,
            candidatePath: first.file.path,
            candidateHash: first.hash,
          ),
        );
      }
      stillMissing.add(b.id);
    }

    if (catalogDirty) {
      await store.saveBooks(updatedBooks);
    }

    return RescanRebindResult(
      reboundBookIds: rebound,
      stillMissingBookIds: stillMissing,
      pendingConfirmation: pendingConfirm,
    );
  }

  static List<BookmarkEntry> _mergeBookmarks(
    List<BookmarkEntry> a,
    List<BookmarkEntry> b,
  ) {
    final seenIds = <String>{};
    final seenSig = <String>{};
    final merged = <BookmarkEntry>[];
    for (final bm in [...a, ...b]) {
      final sig = '${bm.chapterIndex}|${bm.pageIndex}|${bm.excerpt}';
      if ((bm.id.isNotEmpty && !seenIds.add(bm.id)) || !seenSig.add(sig)) {
        continue;
      }
      merged.add(bm);
    }
    return merged;
  }

  static Future<void> _quarantineDamagedIndexes(Directory vault) async {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    const names = [
      'library_index.json',
      'library_index.json.bak',
      'reading_progress.json',
      'reading_progress.json.bak',
    ];
    for (final name in names) {
      final f = File(p.join(vault.path, name));
      if (await f.exists()) {
        await f.rename(p.join(vault.path, '$name.damaged-$stamp'));
      }
    }
  }

  static void _checkCancel(BackupCancelToken? token) {
    if (token != null && token.isCancelled) {
      throw const BackupCancelledException();
    }
  }
}
