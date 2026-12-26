import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../sources/request_scheduler.dart';

/// Semantic version parsed from `pubspec.yaml` or GitHub Release tags
/// (e.g. `v1.4.2`, `1.4.2+9`, `v1.5.0-beta.1+12`).
@immutable
class AppVersion implements Comparable<AppVersion> {
  const AppVersion({
    required this.major,
    required this.minor,
    required this.patch,
    this.preRelease,
    this.buildNumber,
    required this.raw,
  });

  final int major;
  final int minor;
  final int patch;
  final String? preRelease;
  final int? buildNumber;
  final String raw;

  static final RegExp _pattern = RegExp(
    r'^[vV]?(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:-([0-9A-Za-z.\-]+))?(?:\+(\d+))?$',
  );

  static AppVersion? tryParse(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return null;
    final match = _pattern.firstMatch(trimmed);
    if (match == null) return null;
    final major = int.tryParse(match.group(1) ?? '');
    if (major == null) return null;
    final minor = int.tryParse(match.group(2) ?? '0') ?? 0;
    final patch = int.tryParse(match.group(3) ?? '0') ?? 0;
    final pre = match.group(4)?.trim();
    final build = match.group(5) != null ? int.tryParse(match.group(5)!) : null;
    return AppVersion(
      major: major,
      minor: minor,
      patch: patch,
      preRelease: (pre != null && pre.isNotEmpty) ? pre : null,
      buildNumber: build,
      raw: trimmed,
    );
  }

  String get displayLabel {
    final base = '$major.$minor.$patch';
    final prePart = preRelease != null ? '-$preRelease' : '';
    final buildPart = buildNumber != null ? '+$buildNumber' : '';
    return 'v$base$prePart$buildPart';
  }

  bool isNewerThan(AppVersion current) => compareTo(current) > 0;

  @override
  int compareTo(AppVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    if (patch != other.patch) return patch.compareTo(other.patch);

    // Stable release ranks higher than pre-release on the same major.minor.patch.
    if (preRelease == null && other.preRelease != null) return 1;
    if (preRelease != null && other.preRelease == null) return -1;
    if (preRelease != null && other.preRelease != null) {
      final preCmp = _comparePreRelease(preRelease!, other.preRelease!);
      if (preCmp != 0) return preCmp;
    }

    // Only compare build numbers when both sides provide them so a GitHub tag
    // `v1.4.2` does not falsely trigger an update over installed `1.4.2+9`.
    if (buildNumber != null && other.buildNumber != null) {
      return buildNumber!.compareTo(other.buildNumber!);
    }
    return 0;
  }

  static int _comparePreRelease(String a, String b) {
    final partsA = a.split('.');
    final partsB = b.split('.');
    final len = partsA.length < partsB.length ? partsA.length : partsB.length;
    for (var i = 0; i < len; i++) {
      final numA = int.tryParse(partsA[i]);
      final numB = int.tryParse(partsB[i]);
      if (numA != null && numB != null) {
        if (numA != numB) return numA.compareTo(numB);
      } else {
        final cmp = partsA[i].compareTo(partsB[i]);
        if (cmp != 0) return cmp;
      }
    }
    return partsA.length.compareTo(partsB.length);
  }

  @override
  String toString() => displayLabel;
}

@immutable
class InstalledAppInfo {
  const InstalledAppInfo({
    required this.versionName,
    required this.buildNumber,
    required this.packageName,
    required this.platformName,
    this.supportedAbis = const <String>[],
  });

  final String versionName;
  final int buildNumber;
  final String packageName;
  final String platformName;
  final List<String> supportedAbis;

  bool get isQaBuild =>
      packageName.endsWith('.qa132') || versionName.contains('-stage');

  AppVersion get parsedVersion =>
      AppVersion.tryParse('$versionName+$buildNumber') ??
      AppVersion(
        major: 1,
        minor: 4,
        patch: 2,
        buildNumber: buildNumber,
        raw: '$versionName+$buildNumber',
      );

  String get displayVersion => 'v$versionName+$buildNumber';
}

@immutable
class ReleaseAsset {
  const ReleaseAsset({
    required this.name,
    required this.downloadUrl,
    required this.sizeBytes,
    this.contentType = '',
    this.digest,
  });

  final String name;
  final String downloadUrl;
  final int sizeBytes;
  final String contentType;
  final String? digest;

  factory ReleaseAsset.fromGitHubJson(Map<String, dynamic> json) {
    return ReleaseAsset(
      name: (json['name'] as String? ?? '').trim(),
      downloadUrl: (json['browser_download_url'] as String? ?? '').trim(),
      sizeBytes: (json['size'] as num?)?.toInt() ?? 0,
      contentType: (json['content_type'] as String? ?? '').trim(),
      digest: (json['digest'] as String?)?.trim(),
    );
  }

  /// Extracts a 64-hex SHA-256 string from GitHub's native `digest` field
  /// (`sha256:...`) when present.
  String? get sha256FromDigest {
    final raw = digest?.trim() ?? '';
    if (raw.isEmpty) return null;
    final cleaned = raw.toLowerCase().startsWith('sha256:')
        ? raw.substring(7).trim()
        : raw;
    return RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(cleaned)
        ? cleaned.toLowerCase()
        : null;
  }

  String get formattedSize {
    if (sizeBytes <= 0) return '大小未知';
    if (sizeBytes < 1024 * 1024) {
      return '${(sizeBytes / 1024).toStringAsFixed(0)} KB';
    }
    return '${(sizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

@immutable
class AppReleaseInfo {
  const AppReleaseInfo({
    required this.tagName,
    required this.name,
    required this.body,
    required this.htmlUrl,
    this.publishedAt,
    required this.isPrerelease,
    required this.version,
    required this.assets,
    this.matchedAsset,
    this.expectedSha256,
  });

  final String tagName;
  final String name;
  final String body;
  final String htmlUrl;
  final DateTime? publishedAt;
  final bool isPrerelease;
  final AppVersion version;
  final List<ReleaseAsset> assets;
  final ReleaseAsset? matchedAsset;
  final String? expectedSha256;

  AppReleaseInfo copyWith({
    ReleaseAsset? matchedAsset,
    String? expectedSha256,
  }) {
    return AppReleaseInfo(
      tagName: tagName,
      name: name,
      body: body,
      htmlUrl: htmlUrl,
      publishedAt: publishedAt,
      isPrerelease: isPrerelease,
      version: version,
      assets: assets,
      matchedAsset: matchedAsset ?? this.matchedAsset,
      expectedSha256: expectedSha256 ?? this.expectedSha256,
    );
  }
}

enum UpdateCheckStatus {
  upToDate,
  updateAvailable,
  noReleaseYet,
  rateLimited,
  networkError,
}

@immutable
class UpdateCheckResult {
  const UpdateCheckResult({
    required this.status,
    required this.currentInfo,
    this.latestRelease,
    required this.message,
    required this.checkedAt,
  });

  final UpdateCheckStatus status;
  final InstalledAppInfo currentInfo;
  final AppReleaseInfo? latestRelease;
  final String message;
  final DateTime checkedAt;

  bool get hasUpdate =>
      status == UpdateCheckStatus.updateAvailable && latestRelease != null;
}

@immutable
class UpdateDownloadProgress {
  const UpdateDownloadProgress({
    required this.receivedBytes,
    required this.totalBytes,
  });

  final int receivedBytes;
  final int totalBytes;

  double? get fraction =>
      totalBytes > 0 ? (receivedBytes / totalBytes).clamp(0.0, 1.0) : null;

  String get formattedProgress {
    final recMb = (receivedBytes / (1024 * 1024)).toStringAsFixed(1);
    if (totalBytes <= 0) return '$recMb MB';
    final totMb = (totalBytes / (1024 * 1024)).toStringAsFixed(1);
    final pct = ((receivedBytes / totalBytes).clamp(0.0, 1.0) * 100).round();
    return '$recMb MB / $totMb MB ($pct%)';
  }
}

enum UpdateInstallOutcome {
  launchedInstaller,
  needsUnknownSourcesPermission,
  openedFile,
  unsupported,
}

/// Checks GitHub Releases for newer versions of Lumina Read, matches the best
/// binary asset for the current OS & CPU ABI, streams downloads with SHA-256
/// verification, and invokes the native platform installer.
class AppUpdateService {
  AppUpdateService({
    http.Client? client,
    this.repoOwner = defaultRepoOwner,
    this.repoName = defaultRepoName,
    String? apiBaseUrl,
    this.appInfoLoader,
    this.tempDirLoader,
  }) : _client = client ?? http.Client(),
       _apiBaseUrl = apiBaseUrl ?? 'https://api.github.com';

  static const String defaultRepoOwner = 'imprprpr';
  static const String defaultRepoName = 'Lumina-Read';
  static const String fallbackVersionName = '1.5.0';
  static const int fallbackBuildNumber = 12;
  static const String releasesPageUrl =
      'https://github.com/$defaultRepoOwner/$defaultRepoName/releases';
  static const MethodChannel _channel = MethodChannel('lumina_read/app_update');

  final http.Client _client;
  final String repoOwner;
  final String repoName;
  final String _apiBaseUrl;
  final Future<InstalledAppInfo> Function()? appInfoLoader;
  final Future<Directory> Function()? tempDirLoader;

  String get repoReleasesUrl =>
      'https://github.com/$repoOwner/$repoName/releases';

  Future<InstalledAppInfo> getInstalledAppInfo() async {
    if (appInfoLoader != null) {
      return appInfoLoader!();
    }
    if (Platform.isAndroid) {
      try {
        final raw = await _channel.invokeMapMethod<String, dynamic>(
          'getAppInfo',
        );
        if (raw != null) {
          final versionName =
              (raw['versionName'] as String?)?.trim().isNotEmpty == true
              ? (raw['versionName'] as String).trim()
              : fallbackVersionName;
          final buildNumber =
              (raw['versionCode'] as num?)?.toInt() ?? fallbackBuildNumber;
          final packageName =
              (raw['packageName'] as String?)?.trim() ??
              'com.luminaread.lumina_read';
          final abis = (raw['supportedAbis'] as List<dynamic>? ?? const [])
              .map((e) => e.toString())
              .where((e) => e.isNotEmpty)
              .toList(growable: false);
          return InstalledAppInfo(
            versionName: versionName,
            buildNumber: buildNumber,
            packageName: packageName,
            platformName: 'android',
            supportedAbis: abis,
          );
        }
      } catch (_) {
        // Fallback to compile-time constants if channel is unavailable (e.g. tests).
      }
    }
    return InstalledAppInfo(
      versionName: fallbackVersionName,
      buildNumber: fallbackBuildNumber,
      packageName: 'com.luminaread.lumina_read',
      platformName: Platform.operatingSystem,
    );
  }

  /// Queries GitHub Releases `/releases/latest` (falling back gracefully when
  /// the repository has no published releases yet or hits API rate limits).
  Future<UpdateCheckResult> checkForUpdates({
    RequestToken? token,
    bool includePrereleases = false,
  }) async {
    final current = await getInstalledAppInfo();
    final effectiveToken =
        token ?? RequestToken(timeout: const Duration(seconds: 15));
    final endpoint = includePrereleases
        ? '$_apiBaseUrl/repos/$repoOwner/$repoName/releases?per_page=10'
        : '$_apiBaseUrl/repos/$repoOwner/$repoName/releases/latest';

    try {
      final request =
          http.AbortableRequest(
              'GET',
              Uri.parse(endpoint),
              abortTrigger: effectiveToken.onCancelled,
            )
            ..headers.addAll({
              'Accept': 'application/vnd.github+json',
              'X-GitHub-Api-Version': '2022-11-28',
              'User-Agent': 'LuminaRead/${current.versionName}',
            });

      final timeout =
          effectiveToken.remainingTimeout ?? const Duration(seconds: 15);
      final streamed = await _client.send(request).timeout(timeout);
      final response = await http.Response.fromStream(streamed)
          .timeout(timeout);
      effectiveToken.throwIfCancelled();

      if (response.statusCode == 404) {
        return UpdateCheckResult(
          status: UpdateCheckStatus.noReleaseYet,
          currentInfo: current,
          message: 'GitHub 仓库暂未发布正式 Release（当前已安装 ${current.displayVersion}）',
          checkedAt: DateTime.now(),
        );
      }

      if (response.statusCode == 403 || response.statusCode == 429) {
        return UpdateCheckResult(
          status: UpdateCheckStatus.rateLimited,
          currentInfo: current,
          message:
              'GitHub 接口请求频率受限（HTTP ${response.statusCode}），请稍后再试或直接前往浏览器查看',
          checkedAt: DateTime.now(),
        );
      }

      if (response.statusCode < 200 || response.statusCode >= 300) {
        return UpdateCheckResult(
          status: UpdateCheckStatus.networkError,
          currentInfo: current,
          message: '检查更新失败（GitHub 返回 HTTP ${response.statusCode}）',
          checkedAt: DateTime.now(),
        );
      }

      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
      Map<String, dynamic>? releaseJson;
      if (decoded is Map<String, dynamic>) {
        releaseJson = decoded;
      } else if (decoded is List) {
        for (final item in decoded.whereType<Map<String, dynamic>>()) {
          if (item['draft'] == true) continue;
          if (!includePrereleases && item['prerelease'] == true) continue;
          releaseJson = item;
          break;
        }
      }

      if (releaseJson == null) {
        return UpdateCheckResult(
          status: UpdateCheckStatus.noReleaseYet,
          currentInfo: current,
          message: 'GitHub 仓库暂未发布可用版本（当前已安装 ${current.displayVersion}）',
          checkedAt: DateTime.now(),
        );
      }

      final release = _parseRelease(releaseJson, current);
      if (release == null) {
        return UpdateCheckResult(
          status: UpdateCheckStatus.networkError,
          currentInfo: current,
          message: '无法解析最新 Release 版本号',
          checkedAt: DateTime.now(),
        );
      }

      final isNewer = release.version.isNewerThan(current.parsedVersion);
      if (!isNewer) {
        return UpdateCheckResult(
          status: UpdateCheckStatus.upToDate,
          currentInfo: current,
          latestRelease: release,
          message: '当前已是最新版本（${current.displayVersion}）',
          checkedAt: DateTime.now(),
        );
      }

      // Attempt to resolve companion SHA-256 checksum if not already found.
      var enriched = release;
      if (release.matchedAsset != null && release.expectedSha256 == null) {
        final remoteSha = await _tryFetchCompanionSha256(
          release,
          release.matchedAsset!,
          effectiveToken,
          current,
        );
        if (remoteSha != null) {
          enriched = release.copyWith(expectedSha256: remoteSha);
        }
      }

      return UpdateCheckResult(
        status: UpdateCheckStatus.updateAvailable,
        currentInfo: current,
        latestRelease: enriched,
        message: '发现新版本 ${enriched.version.displayLabel}',
        checkedAt: DateTime.now(),
      );
    } on RequestCancelledException {
      rethrow;
    } on http.RequestAbortedException {
      throw RequestCancelledException(
        taskId: effectiveToken.taskId,
        reason: effectiveToken.cancelReason,
      );
    } on TimeoutException {
      return UpdateCheckResult(
        status: UpdateCheckStatus.networkError,
        currentInfo: current,
        message: '连接 GitHub 超时，请检查网络/代理或点击前往浏览器查看',
        checkedAt: DateTime.now(),
      );
    } catch (e) {
      return UpdateCheckResult(
        status: UpdateCheckStatus.networkError,
        currentInfo: current,
        message: '检查更新失败：${e.toString().replaceFirst('Exception: ', '')}',
        checkedAt: DateTime.now(),
      );
    }
  }

  AppReleaseInfo? _parseRelease(
    Map<String, dynamic> json,
    InstalledAppInfo current,
  ) {
    final tag = (json['tag_name'] as String? ?? '').trim();
    final name = (json['name'] as String? ?? tag).trim();
    final body = (json['body'] as String? ?? '').trim();
    final htmlUrl = (json['html_url'] as String? ?? repoReleasesUrl).trim();
    final isPrerelease = json['prerelease'] as bool? ?? false;
    final publishedAt = DateTime.tryParse(
      json['published_at'] as String? ?? '',
    );

    final assets = (json['assets'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(ReleaseAsset.fromGitHubJson)
        .where((a) => a.name.isNotEmpty && a.downloadUrl.isNotEmpty)
        .toList(growable: false);

    final matchedAsset = selectBestAsset(assets, current);

    // Prefer build number from tag if present, else infer `+N` from matched APK filename
    // (e.g. `LuminaRead-v1.4.3+10.apk`) so same-semver builds still compare cleanly.
    var parsedVersion = AppVersion.tryParse(tag) ?? AppVersion.tryParse(name);
    if (parsedVersion == null) return null;
    if (parsedVersion.buildNumber == null && matchedAsset != null) {
      final assetBuild = _extractBuildNumberFromFilename(matchedAsset.name);
      if (assetBuild != null) {
        parsedVersion = AppVersion(
          major: parsedVersion.major,
          minor: parsedVersion.minor,
          patch: parsedVersion.patch,
          preRelease: parsedVersion.preRelease,
          buildNumber: assetBuild,
          raw: parsedVersion.raw,
        );
      }
    }

    String? sha256Hint = matchedAsset?.sha256FromDigest;
    if (sha256Hint == null && matchedAsset != null && body.isNotEmpty) {
      sha256Hint = extractSha256FromText(
        body,
        matchedAsset.name,
        allowUnnamed:
            assets.where((a) => a.name.toLowerCase().endsWith('.apk')).length ==
            1,
      );
    }

    return AppReleaseInfo(
      tagName: tag.isNotEmpty ? tag : parsedVersion.displayLabel,
      name: name.isNotEmpty ? name : tag,
      body: body,
      htmlUrl: htmlUrl,
      publishedAt: publishedAt,
      isPrerelease: isPrerelease,
      version: parsedVersion,
      assets: assets,
      matchedAsset: matchedAsset,
      expectedSha256: sha256Hint,
    );
  }

  static int? _extractBuildNumberFromFilename(String filename) {
    final m = RegExp(r'\+(\d+)(?:[-.]|$)').firstMatch(filename);
    return m != null ? int.tryParse(m.group(1)!) : null;
  }

  /// Selects the best binary asset from [assets] for the running OS & ABI.
  static ReleaseAsset? selectBestAsset(
    List<ReleaseAsset> assets,
    InstalledAppInfo current,
  ) {
    if (assets.isEmpty) return null;
    final platform = current.platformName.toLowerCase();

    if (platform == 'android') {
      final apks = assets
          .where((a) => a.name.toLowerCase().endsWith('.apk'))
          .toList();
      if (apks.isEmpty) return null;

      // Formal builds skip QA/debug APKs unless only QA APKs were uploaded.
      final filtered = current.isQaBuild
          ? apks
          : apks.where((a) {
              final n = a.name.toLowerCase();
              return !n.contains('-qa') && !n.contains('debug');
            }).toList();
      final pool = filtered.isNotEmpty ? filtered : apks;

      ReleaseAsset? best;
      var bestScore = -1;
      for (final asset in pool) {
        final score = _scoreAndroidApk(asset.name, current.supportedAbis);
        if (score > bestScore) {
          bestScore = score;
          best = asset;
        }
      }
      return bestScore >= 0 ? best : null;
    }

    if (platform == 'windows') {
      ReleaseAsset? best;
      var bestScore = -1;
      for (final asset in assets) {
        final n = asset.name.toLowerCase();
        var score = -1;
        if (n.endsWith('.exe') || n.endsWith('.msix') || n.endsWith('.msi')) {
          score = 100;
        } else if (n.endsWith('.zip') &&
            (n.contains('win') ||
                (!n.contains('mac') &&
                    !n.contains('darwin') &&
                    !n.contains('linux') &&
                    !n.contains('android')))) {
          score = n.contains('win') ? 85 : 65;
        }
        if (score > bestScore) {
          bestScore = score;
          best = asset;
        }
      }
      return best;
    }

    if (platform == 'macos') {
      ReleaseAsset? best;
      var bestScore = -1;
      for (final asset in assets) {
        final n = asset.name.toLowerCase();
        var score = -1;
        if (n.endsWith('.dmg')) {
          score = 100;
        } else if (n.endsWith('.pkg')) {
          score = 90;
        } else if (n.endsWith('.zip') &&
            (n.contains('mac') || n.contains('darwin') || n.contains('osx'))) {
          score = 80;
        }
        if (score > bestScore) {
          bestScore = score;
          best = asset;
        }
      }
      return best;
    }

    return null;
  }

  static int _scoreAndroidApk(String filename, List<String> supportedAbis) {
    final lower = filename.toLowerCase();
    const knownAbis = <String, List<String>>{
      'arm64-v8a': ['arm64-v8a', 'arm64', 'aarch64'],
      'armeabi-v7a': ['armeabi-v7a', 'armv7', 'armeabi'],
      'x86_64': ['x86_64', 'x64', 'amd64'],
      'x86': ['x86', 'i686'],
    };

    String? detectedAbi;
    for (final entry in knownAbis.entries) {
      if (entry.value.any(lower.contains)) {
        detectedAbi = entry.key;
        break;
      }
    }

    // Fat/universal APK (e.g. `LuminaRead-v1.4.3+10.apk`) works on every device.
    if (detectedAbi == null) {
      return lower.contains('universal') ? 92 : 90;
    }

    if (supportedAbis.isEmpty) {
      return detectedAbi == 'arm64-v8a' ? 95 : 50;
    }
    final idx = supportedAbis.indexOf(detectedAbi);
    if (idx < 0) return -1; // Incompatible ABI for this device.
    return idx == 0 ? 100 : (80 - idx * 5);
  }

  /// Parses a SHA-256 hex digest for [assetName] from a `SHA256SUMS.txt` file,
  /// `<asset>.sha256` file, or Markdown release notes.
  static String? extractSha256FromText(
    String text,
    String assetName, {
    bool allowUnnamed = true,
  }) {
    if (assetName.isEmpty) return null;
    final hex = RegExp(r'\b[0-9a-fA-F]{64}\b');
    final name = RegExp(
      r'(?:^|[\s*(\x60|\[])' +
          RegExp.escape(assetName) +
          r'(?=$|[\s):\x60|\]])',
      caseSensitive: false,
    );
    final matches = <String>{};
    for (final line in text.split('\n')) {
      if (!name.hasMatch(line)) continue;
      final digests = hex.allMatches(line);
      if (digests.length != 1 ||
          RegExp(r'\.apk\b', caseSensitive: false).allMatches(line).length >
              1) {
        continue;
      }
      matches.add(digests.single.group(0)!.toLowerCase());
    }
    if (matches.isNotEmpty) return matches.length == 1 ? matches.single : null;
    if (!allowUnnamed ||
        hex.allMatches(text).length != 1 ||
        RegExp(r'\.apk\b', caseSensitive: false).hasMatch(text)) {
      return null;
    }
    final lone = RegExp(
      r'^(?:sha-?256\s*[:=：]\s*\x60?)?([a-f0-9]{64})\x60?$',
      caseSensitive: false,
      multiLine: true,
    ).firstMatch(text.trim());
    return lone?.group(1)?.toLowerCase();
  }

  Future<String?> _tryFetchCompanionSha256(
    AppReleaseInfo release,
    ReleaseAsset targetAsset,
    RequestToken token,
    InstalledAppInfo current,
  ) async {
    final targetLower = targetAsset.name.toLowerCase();
    ReleaseAsset? checksumAsset;
    for (final candidate in release.assets) {
      final n = candidate.name.toLowerCase();
      if (n == '$targetLower.sha256' ||
          n == '$targetLower.sha256sum' ||
          n == 'sha256sums.txt' ||
          n == 'sha256sums' ||
          n == 'checksums.txt') {
        checksumAsset = candidate;
        break;
      }
    }
    if (checksumAsset == null) return null;

    try {
      final req = http.AbortableRequest(
        'GET',
        Uri.parse(checksumAsset.downloadUrl),
        abortTrigger: token.onCancelled,
      )..headers['User-Agent'] = 'LuminaRead/${current.versionName}';
      final streamed = await _client
          .send(req)
          .timeout(const Duration(seconds: 8));
      final resp = await http.Response.fromStream(streamed)
          .timeout(const Duration(seconds: 8));
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
        return extractSha256FromText(
          body,
          targetAsset.name,
          allowUnnamed:
              checksumAsset.name.toLowerCase().startsWith('$targetLower.') ||
              release.assets
                      .where((a) => a.name.toLowerCase().endsWith('.apk'))
                      .length ==
                  1,
        );
      }
    } catch (_) {
      // Optional checksum file fetch failure should not block checking updates.
    }
    return null;
  }

  /// Streams [asset] into the app's temporary `updates/` directory with live
  /// progress callbacks, cooperative cancellation, and optional SHA-256 verification.
  Future<File> downloadAsset({
    required ReleaseAsset asset,
    String? expectedSha256,
    RequestToken? token,
    void Function(UpdateDownloadProgress progress)? onProgress,
  }) async {
    final effectiveToken =
        token ?? RequestToken(timeout: const Duration(minutes: 10));
    effectiveToken.throwIfCancelled();

    final baseTemp = tempDirLoader != null
        ? await tempDirLoader!()
        : await getTemporaryDirectory();
    final updatesDir = Directory(p.join(baseTemp.path, 'updates'));
    if (!await updatesDir.exists()) {
      await updatesDir.create(recursive: true);
    }

    final safeName = asset.name.replaceAll(RegExp(r'[^0-9A-Za-z._+\-]'), '_');
    final finalFile = File(p.join(updatesDir.path, safeName));
    final partFile = File('${finalFile.path}.part');
    if (await partFile.exists()) {
      await partFile.delete();
    }

    effectiveToken.throwIfCancelled();
    effectiveToken.throwIfTimedOut();
    final stopped = Completer<void>();
    void stop() {
      if (!stopped.isCompleted) stopped.complete();
    }

    effectiveToken.addOnCancel(stop);
    final remaining =
        effectiveToken.remainingTimeout ?? const Duration(minutes: 10);
    final timer = Timer(remaining, stop);
    void checkActive() {
      effectiveToken.throwIfCancelled();
      effectiveToken.throwIfTimedOut();
      if (stopped.isCompleted) throw TimeoutException('更新包下载超时');
    }

    // Race headers and body against the same absolute deadline, including
    // transports that ignore AbortableRequest while waiting for a chunk.
    Future<T> guarded<T>(Future<T> operation) => Future.any<T>([
      operation,
      stopped.future.then<T>((_) {
        checkActive();
        throw TimeoutException('更新包下载超时');
      }),
    ]);
    StreamSubscription<List<int>>? subscription;
    IOSink? sink;
    try {
      final request = http.AbortableRequest(
        'GET',
        Uri.parse(asset.downloadUrl),
        abortTrigger: stopped.future,
      )..headers['User-Agent'] = 'LuminaRead/$fallbackVersionName';
      final streamed = await guarded(
        _client.send(request).timeout(const Duration(seconds: 30)),
      );
      if (streamed.statusCode != 200) {
        unawaited(
          streamed.stream.listen(null).cancel().catchError((Object _) {}),
        );
        throw Exception('下载更新包失败（HTTP ${streamed.statusCode}）');
      }
      final total = streamed.contentLength ?? asset.sizeBytes;
      var received = 0;
      final digest = Completer<Digest>();
      final hash = sha256.startChunkedConversion(_SingleDigestSink(digest));
      final file = sink = partFile.openWrite();
      final done = Completer<void>();
      void fail(Object error, StackTrace stack) {
        if (!done.isCompleted) done.completeError(error, stack);
      }

      file.done.then<void>((_) {}, onError: fail);
      subscription = streamed.stream.listen(
        (chunk) {
          if (done.isCompleted || stopped.isCompleted) return;
          try {
            checkActive();
            received += chunk.length;
            if (asset.sizeBytes > 0 && received > asset.sizeBytes) {
              throw Exception('更新包大小与发布信息不符');
            }
            file.add(chunk);
            hash.add(chunk);
            onProgress?.call(
              UpdateDownloadProgress(
                receivedBytes: received,
                totalBytes: total,
              ),
            );
          } catch (e, st) {
            fail(e, st);
          }
        },
        onError: fail,
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
      await guarded(done.future);
      checkActive();
      await file.flush();
      await file.close();
      sink = null;
      hash.close();
      final actual = (await digest.future).toString().toLowerCase();
      if (received == 0 ||
          (asset.sizeBytes > 0 && received != asset.sizeBytes) ||
          (streamed.contentLength != null &&
              received != streamed.contentLength)) {
        throw Exception('更新包大小与发布信息不符');
      }
      final expected = (expectedSha256 ?? asset.sha256FromDigest)
          ?.trim()
          .toLowerCase();
      if (expected != null && expected.isNotEmpty && expected != actual) {
        throw Exception('安装包 SHA-256 校验失败，已自动删除损坏文件');
      }
      checkActive();
      final result = await partFile.rename(finalFile.path);
      if (stopped.isCompleted ||
          effectiveToken.remainingTimeout == Duration.zero) {
        await result.delete();
        checkActive();
      }
      return result;
    } catch (_) {
      final expired = stopped.isCompleted;
      stop();
      unawaited(subscription?.cancel().catchError((Object _) {}));
      try {
        await sink?.close();
      } catch (_) {}
      if (await partFile.exists()) await partFile.delete();
      effectiveToken.throwIfCancelled();
      if (expired) throw TimeoutException('更新包下载超时');
      rethrow;
    } finally {
      timer.cancel();
      effectiveToken.removeOnCancel(stop);
    }
  }

  /// Launches the OS installer for a downloaded update package.
  Future<UpdateInstallOutcome> installDownloadedFile(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw Exception('找不到已下载的安装包，请重新下载');
    }

    if (Platform.isAndroid) {
      final canInstall =
          await _channel.invokeMethod<bool>('canRequestPackageInstalls') ??
          true;
      if (!canInstall) {
        await _channel.invokeMethod<void>('openUnknownSourcesSettings');
        return UpdateInstallOutcome.needsUnknownSourcesPermission;
      }
      await _channel.invokeMethod<void>('installApk', {'filePath': filePath});
      return UpdateInstallOutcome.launchedInstaller;
    }

    if (Platform.isWindows) {
      final lower = filePath.toLowerCase();
      if (lower.endsWith('.exe') ||
          lower.endsWith('.msi') ||
          lower.endsWith('.msix')) {
        await Process.start(
          filePath,
          const [],
          mode: ProcessStartMode.detached,
        );
      } else {
        await Process.start('explorer.exe', [
          '/select,',
          filePath,
        ], mode: ProcessStartMode.detached);
      }
      return UpdateInstallOutcome.openedFile;
    }

    if (Platform.isMacOS) {
      await Process.start('open', [filePath], mode: ProcessStartMode.detached);
      return UpdateInstallOutcome.openedFile;
    }

    return UpdateInstallOutcome.unsupported;
  }
}

class _SingleDigestSink implements Sink<Digest> {
  _SingleDigestSink(this._completer);

  final Completer<Digest> _completer;

  @override
  void add(Digest data) {
    if (!_completer.isCompleted) {
      _completer.complete(data);
    }
  }

  @override
  void close() {}
}
