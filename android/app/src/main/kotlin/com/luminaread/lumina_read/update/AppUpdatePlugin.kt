package com.luminaread.lumina_read.update

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Native Android bridge for Lumina Read's GitHub Release in-app updater.
 *
 * Channel: `lumina_read/app_update`
 * - `getAppInfo`: returns actual installed `versionName`, `versionCode`,
 *   `packageName`, and `supportedAbis`.
 * - `canRequestPackageInstalls`: checks Android 8+ unknown-sources permission.
 * - `openUnknownSourcesSettings`: opens the app-scoped unknown-sources page.
 * - `installApk`: hands the verified cached APK to Android's package installer
 *   via a package-scoped [FileProvider].
 */
class AppUpdatePlugin private constructor(
    private val context: Context,
) : MethodChannel.MethodCallHandler {

    companion object {
        private const val CHANNEL = "lumina_read/app_update"

        fun register(messenger: BinaryMessenger, context: Context) {
            val channel = MethodChannel(messenger, CHANNEL)
            channel.setMethodCallHandler(AppUpdatePlugin(context.applicationContext))
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getAppInfo" -> {
                try {
                    val pkgName = context.packageName
                    val pkgInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        context.packageManager.getPackageInfo(
                            pkgName,
                            PackageManager.PackageInfoFlags.of(0),
                        )
                    } else {
                        @Suppress("DEPRECATION")
                        context.packageManager.getPackageInfo(pkgName, 0)
                    }
                    val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                        pkgInfo.longVersionCode
                    } else {
                        @Suppress("DEPRECATION")
                        pkgInfo.versionCode.toLong()
                    }
                    result.success(
                        mapOf(
                            "versionName" to (pkgInfo.versionName ?: "1.4.2"),
                            "versionCode" to versionCode,
                            "packageName" to pkgName,
                            "supportedAbis" to Build.SUPPORTED_ABIS.toList(),
                        ),
                    )
                } catch (t: Throwable) {
                    result.error("APP_INFO_ERROR", t.message ?: "无法读取应用版本", null)
                }
            }

            "canRequestPackageInstalls" -> {
                val allowed = Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                    context.packageManager.canRequestPackageInstalls()
                result.success(allowed)
            }

            "openUnknownSourcesSettings" -> {
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        val intent = Intent(
                            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:${context.packageName}"),
                        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        context.startActivity(intent)
                    }
                    result.success(true)
                } catch (t: Throwable) {
                    result.error("SETTINGS_ERROR", t.message ?: "无法打开授权设置", null)
                }
            }

            "installApk" -> {
                val filePath = call.argument<String>("filePath")?.trim().orEmpty()
                if (filePath.isEmpty()) {
                    result.error("INVALID_ARG", "缺少 APK 文件路径", null)
                    return
                }
                val file = File(filePath)
                if (!file.exists() || !file.isFile) {
                    result.error("FILE_NOT_FOUND", "更新安装包不存在：$filePath", null)
                    return
                }
                try {
                    val authority = "${context.packageName}.update_fileprovider"
                    val uri = FileProvider.getUriForFile(context, authority, file)
                    val intent = Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(uri, "application/vnd.android.package-archive")
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    context.startActivity(intent)
                    result.success(true)
                } catch (t: Throwable) {
                    result.error(
                        "INSTALL_ERROR",
                        t.message ?: "无法唤起系统安装器",
                        null,
                    )
                }
            }

            else -> result.notImplemented()
        }
    }
}
