package com.luminaread.lumina_read.media

import android.content.ContentValues
import android.content.Context
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.Executors

/**
 * Lightweight Android MediaStore bridge for saving comic pages, online manga
 * images, and light-novel illustrations to `Pictures/Lumina Read/...`.
 * Disk & MediaStore I/O run on a dedicated background thread so saving large
 * or batch comic images never blocks the Android UI thread.
 */
class MediaSavePlugin private constructor(
    private val context: Context,
) : MethodChannel.MethodCallHandler {

    companion object {
        private const val CHANNEL_NAME = "lumina_read/media_save"

        fun register(messenger: BinaryMessenger, context: Context) {
            val channel = MethodChannel(messenger, CHANNEL_NAME)
            channel.setMethodCallHandler(MediaSavePlugin(context.applicationContext))
        }
    }

    private val ioExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "saveImageToGallery" -> {
                val bytes = call.argument<ByteArray>("bytes")
                val fileName = call.argument<String>("fileName") ?: "lumina_image.jpg"
                val mimeType = call.argument<String>("mimeType") ?: "image/jpeg"
                val subFolder = call.argument<String>("subFolder") ?: "Lumina Read"
                if (bytes == null || bytes.isEmpty()) {
                    result.error("EMPTY_BYTES", "图片数据为空", null)
                    return
                }
                ioExecutor.execute {
                    try {
                        val saved = saveToGallery(bytes, fileName, mimeType, subFolder)
                        mainHandler.post { result.success(saved) }
                    } catch (e: Exception) {
                        mainHandler.post {
                            result.error("SAVE_FAILED", e.message ?: e.toString(), null)
                        }
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun saveToGallery(
        bytes: ByteArray,
        fileName: String,
        mimeType: String,
        subFolder: String,
    ): Map<String, String> {
        val cleanSub = subFolder
            .replace("\\", "/")
            .split("/")
            .filter { it.isNotBlank() && it != "." && it != ".." }
            .joinToString("/")
            .ifEmpty { "Lumina Read" }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val relativePath = "${Environment.DIRECTORY_PICTURES}/$cleanSub"
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, fileName)
                put(MediaStore.Images.Media.MIME_TYPE, mimeType)
                put(MediaStore.Images.Media.RELATIVE_PATH, relativePath)
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val resolver = context.contentResolver
            val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("无法创建相册媒体记录")
            try {
                resolver.openOutputStream(uri)?.use { out ->
                    out.write(bytes)
                    out.flush()
                } ?: throw IllegalStateException("无法打开相册输出流")
                val done = ContentValues().apply {
                    put(MediaStore.Images.Media.IS_PENDING, 0)
                }
                check(resolver.update(uri, done, null, null) > 0) { "保存相册记录失败" }
                return mapOf(
                    "uri" to uri.toString(),
                    "path" to "$relativePath/$fileName",
                )
            } catch (e: Exception) {
                resolver.delete(uri, null, null)
                throw e
            }
        }

        // Legacy fallback for API 24–28: app-scoped external Pictures directory.
        val baseDir = context.getExternalFilesDir(Environment.DIRECTORY_PICTURES)
            ?: context.filesDir
        val outDir = File(baseDir, cleanSub).apply { mkdirs() }
        var target = File(outDir, fileName)
        val original = target
        var index = 1
        while (!target.createNewFile()) {
            target = File(outDir, "${original.nameWithoutExtension}_${index++}.${original.extension}")
        }
        try {
            FileOutputStream(target).use { it.write(bytes) }
        } catch (e: Exception) {
            target.delete()
            throw e
        }
        MediaScannerConnection.scanFile(
            context,
            arrayOf(target.absolutePath),
            arrayOf(mimeType),
            null,
        )
        return mapOf(
            "uri" to target.toURI().toString(),
            "path" to target.absolutePath,
        )
    }
}
