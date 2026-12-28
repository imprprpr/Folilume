import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../features/manga/offline_download_provider.dart';
import '../../features/settings/settings_provider.dart';
import '../sources/request_scheduler.dart';
import 'app_update_service.dart';

final appUpdateServiceProvider = Provider<AppUpdateService>(
  (ref) => AppUpdateService(),
);

@immutable
class AppUpdateState {
  const AppUpdateState({
    this.currentInfo,
    this.isChecking = false,
    this.isDownloading = false,
    this.downloadProgress,
    this.downloadedFilePath,
    this.downloadedTag,
    this.lastResult,
    this.error,
    this.statusHint,
  });

  final InstalledAppInfo? currentInfo;
  final bool isChecking;
  final bool isDownloading;
  final UpdateDownloadProgress? downloadProgress;
  final String? downloadedFilePath;
  final String? downloadedTag;
  final UpdateCheckResult? lastResult;
  final String? error;
  final String? statusHint;

  AppReleaseInfo? get availableRelease =>
      lastResult?.hasUpdate == true ? lastResult!.latestRelease : null;

  bool get hasDownloadedForAvailable =>
      availableRelease != null &&
      downloadedTag == availableRelease!.tagName &&
      downloadedFilePath != null &&
      File(downloadedFilePath!).existsSync();

  AppUpdateState copyWith({
    InstalledAppInfo? currentInfo,
    bool? isChecking,
    bool? isDownloading,
    UpdateDownloadProgress? downloadProgress,
    bool clearDownloadProgress = false,
    String? downloadedFilePath,
    bool clearDownloadedFile = false,
    String? downloadedTag,
    UpdateCheckResult? lastResult,
    String? error,
    bool clearError = false,
    String? statusHint,
    bool clearStatusHint = false,
  }) {
    return AppUpdateState(
      currentInfo: currentInfo ?? this.currentInfo,
      isChecking: isChecking ?? this.isChecking,
      isDownloading: isDownloading ?? this.isDownloading,
      downloadProgress: clearDownloadProgress
          ? null
          : (downloadProgress ?? this.downloadProgress),
      downloadedFilePath: clearDownloadedFile
          ? null
          : (downloadedFilePath ?? this.downloadedFilePath),
      downloadedTag: clearDownloadedFile
          ? null
          : (downloadedTag ?? this.downloadedTag),
      lastResult: lastResult ?? this.lastResult,
      error: clearError ? null : (error ?? this.error),
      statusHint: clearStatusHint ? null : (statusHint ?? this.statusHint),
    );
  }
}

class AppUpdateNotifier extends Notifier<AppUpdateState> {
  static const String _lastSilentCheckKey = 'lumina_update_last_check_ms';
  static const Duration _silentCheckCooldown = Duration(hours: 24);

  RequestToken? _checkToken;
  RequestToken? _downloadToken;

  @override
  AppUpdateState build() {
    ref.onDispose(() {
      _checkToken?.cancel(reason: 'disposed');
      _downloadToken?.cancel(reason: 'disposed');
    });
    ref.listen(
      offlineDownloadProvider.select((offline) => offline.blocksNetwork),
      (_, blocked) {
        if (!blocked) return;
        _checkToken?.cancel(reason: 'offline_mode');
        _downloadToken?.cancel(reason: 'offline_mode');
      },
    );
    _loadCurrentInfo();
    return const AppUpdateState();
  }

  Future<void> _loadCurrentInfo() async {
    final info = await ref.read(appUpdateServiceProvider).getInstalledAppInfo();
    if (!ref.mounted) return;
    state = state.copyWith(currentInfo: info);
  }

  /// Checks GitHub Releases for a newer version.
  /// When [silent] is `true`, honors the user's `autoCheckUpdates` preference,
  /// enforces a 24-hour cooldown, and suppresses notifications for ignored tags.
  Future<UpdateCheckResult?> checkForUpdates({bool silent = false}) async {
    if (state.isChecking) return state.lastResult;

    final settings = ref.read(settingsProvider);
    if (silent) {
      if (!settings.autoCheckUpdates) return null;
      final prefs = await SharedPreferences.getInstance();
      final lastMs = prefs.getInt(_lastSilentCheckKey) ?? 0;
      if (lastMs > 0 &&
          DateTime.now().millisecondsSinceEpoch - lastMs <
              _silentCheckCooldown.inMilliseconds) {
        return null;
      }
    }

    if (!await ref
        .read(offlineDownloadProvider.notifier)
        .ensureNetworkAllowed()) {
      if (ref.mounted && !silent) {
        state = state.copyWith(error: '离线模式下已暂停检查更新');
      }
      return null;
    }
    if (!ref.mounted || state.isChecking) return null;

    _checkToken?.cancel(reason: 'recheck');
    final token = RequestToken(timeout: const Duration(seconds: 15));
    _checkToken = token;

    state = state.copyWith(
      isChecking: true,
      clearError: true,
      clearStatusHint: true,
    );

    try {
      final result = await ref
          .read(appUpdateServiceProvider)
          .checkForUpdates(token: token);
      if (!ref.mounted || token.isCancelled) return null;

      if (silent &&
          (result.status == UpdateCheckStatus.upToDate ||
              result.status == UpdateCheckStatus.updateAvailable ||
              result.status == UpdateCheckStatus.noReleaseYet)) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt(
          _lastSilentCheckKey,
          DateTime.now().millisecondsSinceEpoch,
        );
      }

      if (silent &&
          (result.status == UpdateCheckStatus.networkError ||
              result.status == UpdateCheckStatus.rateLimited)) {
        state = state.copyWith(
          currentInfo: result.currentInfo,
          isChecking: false,
        );
        return null;
      }

      state = state.copyWith(
        currentInfo: result.currentInfo,
        isChecking: false,
        lastResult: result,
        clearError: true,
      );

      if (silent &&
          result.hasUpdate &&
          settings.ignoredUpdateTag == result.latestRelease!.tagName) {
        return null;
      }
      return result;
    } on RequestCancelledException {
      if (ref.mounted) {
        state = state.copyWith(isChecking: false);
      }
      return null;
    } catch (e) {
      if (!ref.mounted || token.isCancelled) return null;
      state = state.copyWith(
        isChecking: false,
        error: e.toString().replaceFirst('Exception: ', ''),
      );
      return null;
    } finally {
      if (identical(_checkToken, token)) _checkToken = null;
    }
  }

  Future<UpdateInstallOutcome?> downloadAndInstall() async {
    final release = state.availableRelease;
    final asset = release?.matchedAsset;
    if (release == null || asset == null) return null;

    if (state.hasDownloadedForAvailable) {
      return await installDownloaded();
    }
    if (state.isDownloading) return null;
    if (!await ref
        .read(offlineDownloadProvider.notifier)
        .ensureNetworkAllowed()) {
      if (ref.mounted) {
        state = state.copyWith(error: '离线模式下已暂停下载更新');
      }
      return null;
    }
    if (!ref.mounted || state.isDownloading) return null;

    _downloadToken?.cancel(reason: 'restart_download');
    final token = RequestToken(timeout: const Duration(minutes: 10));
    _downloadToken = token;

    state = state.copyWith(
      isDownloading: true,
      downloadProgress: UpdateDownloadProgress(
        receivedBytes: 0,
        totalBytes: asset.sizeBytes,
      ),
      clearError: true,
      statusHint: '正在下载 ${asset.name}…',
    );

    try {
      final file = await ref
          .read(appUpdateServiceProvider)
          .downloadAsset(
            asset: asset,
            expectedSha256: release.expectedSha256,
            token: token,
            onProgress: (p) {
              if (!ref.mounted || token.isCancelled) return;
              state = state.copyWith(downloadProgress: p);
            },
          );
      if (!ref.mounted || token.isCancelled) return null;

      state = state.copyWith(
        isDownloading: false,
        downloadedFilePath: file.path,
        downloadedTag: release.tagName,
        statusHint: release.expectedSha256 != null
            ? '下载完成且 SHA-256 校验通过，正在调起安装器…'
            : '下载完成，正在调起系统安装器…',
      );
      return await installDownloaded();
    } on RequestCancelledException {
      if (ref.mounted) {
        state = state.copyWith(
          isDownloading: false,
          clearDownloadProgress: true,
          statusHint: '已取消下载',
        );
      }
      return null;
    } catch (e) {
      if (!ref.mounted || token.isCancelled) return null;
      state = state.copyWith(
        isDownloading: false,
        clearDownloadProgress: true,
        error: e.toString().replaceFirst('Exception: ', ''),
        clearStatusHint: true,
      );
      return null;
    } finally {
      if (identical(_downloadToken, token)) _downloadToken = null;
    }
  }

  void cancelDownload() {
    _downloadToken?.cancel(reason: 'user_cancelled');
    _downloadToken = null;
  }

  Future<UpdateInstallOutcome?> installDownloaded() async {
    final path = state.downloadedFilePath;
    if (path == null) return null;
    try {
      final outcome = await ref
          .read(appUpdateServiceProvider)
          .installDownloadedFile(path);
      if (!ref.mounted) return outcome;
      switch (outcome) {
        case UpdateInstallOutcome.needsUnknownSourcesPermission:
          state = state.copyWith(
            statusHint: '请在系统设置中允许「安装未知应用」，返回后再次点击「立即安装」即可（无需重新下载）',
            clearError: true,
          );
        case UpdateInstallOutcome.launchedInstaller:
          state = state.copyWith(
            statusHint: '已唤起系统安装器，请按提示完成更新',
            clearError: true,
          );
        case UpdateInstallOutcome.openedFile:
          state = state.copyWith(statusHint: '已打开更新安装包', clearError: true);
        case UpdateInstallOutcome.unsupported:
          state = state.copyWith(
            statusHint: '当前平台不支持直接拉起安装器，请前往浏览器下载',
            clearError: true,
          );
      }
      return outcome;
    } catch (e) {
      if (!ref.mounted) return null;
      state = state.copyWith(
        error: e.toString().replaceFirst('Exception: ', ''),
      );
      return null;
    }
  }

  Future<bool> openReleasePage() async {
    final url =
        state.lastResult?.latestRelease?.htmlUrl ??
        ref.read(appUpdateServiceProvider).repoReleasesUrl;
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    return launchUrl(uri, mode: LaunchMode.externalApplication);
  }
}

final appUpdateProvider = NotifierProvider<AppUpdateNotifier, AppUpdateState>(
  AppUpdateNotifier.new,
);
