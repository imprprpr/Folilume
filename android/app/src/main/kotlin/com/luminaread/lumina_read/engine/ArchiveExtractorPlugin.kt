package com.luminaread.lumina_read.engine

import com.github.junrar.Archive
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.apache.commons.compress.archivers.sevenz.SevenZFile
import java.io.File
import java.io.FileOutputStream
import java.io.OutputStream
import java.util.concurrent.Executors

/**
 * Native Android extractor for CB7 (.7z / .cb7) and CBR (.rar / .cbr) comic archives.
 * Runs off the main UI thread so importing/opening large archives stays fluid at 120fps.
 */
class ArchiveExtractorPlugin : MethodChannel.MethodCallHandler {
    private val executor = Executors.newSingleThreadExecutor()

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "usableSpace") {
            val path = call.argument<String>("outputDir")
            result.success(path?.let { File(it).usableSpace })
            return
        }
        if (call.method != "extractArchive") {
            result.notImplemented()
            return
        }
        val archivePath = call.argument<String>("archivePath")
        val outputDirPath = call.argument<String>("outputDir")
        if (archivePath.isNullOrBlank() || outputDirPath.isNullOrBlank()) {
            result.error("INVALID_ARGS", "archivePath 和 outputDir 不能为空", null)
            return
        }

        executor.execute {
            try {
                val archiveFile = File(archivePath)
                val outDir = File(outputDirPath).apply { mkdirs() }
                val extracted = extractArchive(archiveFile, outDir,
                    call.argument<Int>("maxBytes") ?: 256 * 1024 * 1024,
                    call.argument<Int>("maxEntry") ?: 64 * 1024 * 1024,
                    call.argument<Int>("maxFiles") ?: 4000)
                android.os.Handler(android.os.Looper.getMainLooper()).post {
                    result.success(extracted)
                }
            } catch (t: Throwable) {
                android.os.Handler(android.os.Looper.getMainLooper()).post {
                    result.error(
                        "EXTRACT_FAILED",
                        t.message ?: "无法解压该 RAR/7Z 压缩包（RAR5 固实压缩建议转为 CBZ/CB7）",
                        null,
                    )
                }
            }
        }
    }

    private fun extractArchive(archiveFile: File, outDir: File, maxBytes: Int, maxEntry: Int, maxFiles: Int): List<String> {
        val header = ByteArray(7)
        archiveFile.inputStream().use { it.read(header) }
        val is7z = header[0] == 0x37.toByte() &&
            header[1] == 0x7A.toByte() &&
            header[2] == 0xBC.toByte() &&
            header[3] == 0xAF.toByte() &&
            header[4] == 0x27.toByte() &&
            header[5] == 0x1C.toByte()

        val isRar = header[0] == 0x52.toByte() &&
            header[1] == 0x61.toByte() &&
            header[2] == 0x72.toByte() &&
            header[3] == 0x21.toByte()

        val outFiles = mutableListOf<String>()
        val canonicalOut = outDir.canonicalPath

        var total = 0L
        fun bounded(target: File): OutputStream {
            require(outFiles.size < maxFiles) { "解压文件过多" }
            require(target.createNewFile()) { "重复文件名" }
            return object : OutputStream() {
                val output = FileOutputStream(target)
                var size = 0L
                var available = 0L
                override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)
                override fun write(bytes: ByteArray, off: Int, len: Int) {
                    require(size + len <= maxEntry && total + len <= maxBytes) { "超过漫画解压预算" }
                    if (available < len) {
                        available = minOf(maxOf(len.toLong(), 4L * 1024 * 1024), outDir.usableSpace - 16L * 1024 * 1024)
                        require(available >= len) { "设备可用空间不足" }
                    }
                    output.write(bytes, off, len)
                    available -= len
                    total += len
                    size += len
                }
                override fun close() = output.close()
            }
        }

        fun safeTarget(entryName: String): File? {
            val clean = entryName.replace('\\', '/').trimStart('/')
            if (clean.isEmpty()) return null
            val target = File(outDir, clean)
            require(target.canonicalPath.startsWith(canonicalOut + File.separator)) { "压缩路径异常" }
            target.parentFile?.mkdirs()
            return target
        }

        if (is7z) {
            SevenZFile(archiveFile).use { sevenZ ->
                val buffer = ByteArray(16 * 1024)
                var entry = sevenZ.nextEntry
                while (entry != null) {
                    if (!entry.isDirectory) {
                        val target = safeTarget(entry.name)
                        if (target != null) {
                            bounded(target).use { fos ->
                                while (true) {
                                    val read = sevenZ.read(buffer)
                                    if (read <= 0) break
                                    fos.write(buffer, 0, read)
                                }
                            }
                            outFiles.add(target.absolutePath)
                        }
                    }
                    entry = sevenZ.nextEntry
                }
            }
            return outFiles
        }

        if (isRar) {
            // Check RAR5 magic: Rar!\x1A\x07\x01
            if (header.size >= 7 &&
                header[4] == 0x1A.toByte() &&
                header[5] == 0x07.toByte() &&
                header[6] == 0x01.toByte()
            ) {
                throw IllegalArgumentException(
                    "该文件为 RAR5 压缩格式，移动端暂仅支持 RAR4/CBZ/CBT/CB7；请用电脑端打开或另存为 CBZ/CB7。",
                )
            }
            Archive(archiveFile).use { rar ->
                var fh = rar.nextFileHeader()
                while (fh != null) {
                    if (!fh.isDirectory) {
                        val name = fh.fileName ?: ""
                        val target = safeTarget(name)
                        if (target != null) {
                            bounded(target).use { fos ->
                                rar.extractFile(fh, fos)
                            }
                            outFiles.add(target.absolutePath)
                        }
                    }
                    fh = rar.nextFileHeader()
                }
            }
            return outFiles
        }

        throw IllegalArgumentException("不支持的压缩包魔数格式")
    }

    companion object {
        private const val CHANNEL_NAME = "com.luminaread/archive_extractor"

        fun register(messenger: BinaryMessenger) {
            MethodChannel(messenger, CHANNEL_NAME)
                .setMethodCallHandler(ArchiveExtractorPlugin())
        }
    }
}
