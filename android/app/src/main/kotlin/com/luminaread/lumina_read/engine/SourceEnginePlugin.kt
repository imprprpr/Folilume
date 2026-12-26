package com.luminaread.lumina_read.engine

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * Flutter <-> Android bridge for the embedded manga web-source engine.
 * Channel: `lumina_read/source_engine`
 * Methods: search / explore / bookInfo / chapters / pages / ping
 */
object SourceEnginePlugin {
    private const val CHANNEL_NAME = "lumina_read/source_engine"
    private val executor = Executors.newFixedThreadPool(3)
    private val mainHandler = Handler(Looper.getMainLooper())

    fun register(messenger: BinaryMessenger, @Suppress("UNUSED_PARAMETER") context: Context) {
        val engine = MangaWebEngine()
        val channel = MethodChannel(messenger, CHANNEL_NAME)

        channel.setMethodCallHandler { call, result ->
            executor.execute {
                try {
                    val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                    val sourceJson = args["sourceJson"] as? String ?: "{}"
                    val value: Any? = when (call.method) {
                        "search" -> engine.search(sourceJson, args["query"] as? String ?: "")
                        "explore" -> engine.explore(sourceJson)
                        "bookInfo" -> engine.bookInfo(
                            sourceJson,
                            args["bookUrl"] as? String ?: "",
                        )
                        "chapters" -> engine.chapters(
                            sourceJson,
                            args["bookUrl"] as? String ?: "",
                            args["bookJson"] as? String ?: "{}",
                        )
                        "pages" -> engine.pages(
                            sourceJson,
                            args["chapterUrl"] as? String ?: "",
                            args["bookJson"] as? String ?: "{}",
                            args["chapterJson"] as? String ?: "{}",
                        )
                        "ping" -> "pong"
                        else -> throw SourceEngineException("未知的引擎方法：${call.method}")
                    }
                    mainHandler.post { result.success(value) }
                } catch (t: Throwable) {
                    val message = t.message ?: t.javaClass.simpleName
                    val stack = t.stackTraceToString().take(2000)
                    mainHandler.post { result.error("ENGINE_ERROR", message, stack) }
                }
            }
        }
    }
}
