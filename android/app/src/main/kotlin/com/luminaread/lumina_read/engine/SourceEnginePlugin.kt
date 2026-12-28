package com.luminaread.lumina_read.engine

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.util.concurrent.atomic.AtomicLong

/**
 * Flutter <-> Android bridge for the embedded manga web-source engine.
 * Channel: `lumina_read/source_engine`
 * Methods: search / explore / bookInfo / chapters / pages / clearSession / cancelTask / ping
 */
object SourceEnginePlugin {
    private const val CHANNEL_NAME = "lumina_read/source_engine"
    private val scheduler = SourceTaskScheduler()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val taskSeq = AtomicLong(0L)

    fun register(messenger: BinaryMessenger, @Suppress("UNUSED_PARAMETER") context: Context) {
        val engine = MangaWebEngine()
        val channel = MethodChannel(messenger, CHANNEL_NAME)

        channel.setMethodCallHandler { call, result ->
            val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()

            // Fast control-plane operations never wait behind queued search tasks.
            when (call.method) {
                "ping" -> {
                    result.success("pong")
                    return@setMethodCallHandler
                }
                "clearSession" -> {
                    val sourceId = args["sourceId"] as? String ?: ""
                    engine.clearSession(sourceId)
                    result.success(true)
                    return@setMethodCallHandler
                }
                "cancelTask" -> {
                    val taskId = (args["taskId"] as? String)?.trim().orEmpty()
                    val groupId = (args["groupId"] as? String)?.trim().orEmpty()
                    if (taskId.isNotEmpty()) {
                        scheduler.cancelTask(taskId)
                    }
                    if (groupId.isNotEmpty()) {
                        scheduler.cancelGroup(groupId)
                    }
                    result.success(true)
                    return@setMethodCallHandler
                }
            }

            val sourceJson = args["sourceJson"] as? String ?: "{}"
            val meta = extractSourceMeta(sourceJson)
            val taskId = (args["taskId"] as? String)?.trim().takeIf { !it.isNullOrEmpty() }
                ?: "native_${taskSeq.incrementAndGet()}"
            val groupId = (args["groupId"] as? String)?.trim()?.takeIf { it.isNotEmpty() }
            val defaultPriority = when (call.method) {
                "bookInfo", "chapters", "chaptersDetailed", "pages", "explore" -> EnginePriority.INTERACTIVE
                else -> EnginePriority.BACKGROUND
            }
            val priority = (args["priority"] as? String)?.let { EnginePriority.fromWire(it) }
                ?: defaultPriority
            val defaultTimeoutMs = when (call.method) {
                "pages" -> 30_000L
                "bookInfo", "chapters", "chaptersDetailed" -> 25_000L
                "explore" -> 20_000L
                else -> 16_000L
            }
            val timeoutMs = (args["timeoutMs"] as? Number)?.toLong() ?: defaultTimeoutMs

            val control = EngineTaskControl(
                taskId = taskId,
                groupId = groupId,
                sourceId = meta.first,
                priority = priority,
                timeoutMs = timeoutMs,
            )

            scheduler.submit(
                control = control,
                rateLimited = meta.second,
                action = {
                    when (call.method) {
                        "search" -> engine.search(
                            sourceJson,
                            args["query"] as? String ?: "",
                            control,
                        )
                        "explore" -> engine.explore(sourceJson, control)
                        "bookInfo" -> engine.bookInfo(
                            sourceJson,
                            args["bookUrl"] as? String ?: "",
                            control,
                        )
                        "chapters" -> engine.chapters(
                            sourceJson,
                            args["bookUrl"] as? String ?: "",
                            args["bookJson"] as? String ?: "{}",
                            control,
                        )
                        "chaptersDetailed" -> engine.chaptersDetailed(
                            sourceJson,
                            args["bookUrl"] as? String ?: "",
                            args["bookJson"] as? String ?: "{}",
                            control,
                        ).toMap()
                        "pages" -> engine.pages(
                            sourceJson,
                            args["chapterUrl"] as? String ?: "",
                            args["bookJson"] as? String ?: "{}",
                            args["chapterJson"] as? String ?: "{}",
                            control,
                        )
                        else -> throw SourceEngineException("未知的引擎方法：${call.method}")
                    }
                },
                onSuccess = { value ->
                    mainHandler.post { result.success(value) }
                },
                onError = { code, message, stack ->
                    mainHandler.post { result.error(code, message, stack) }
                },
            )
        }
    }

    private fun extractSourceMeta(sourceJson: String): Pair<String, Boolean> {
        return try {
            val root = JSONObject(sourceJson)
            val id = root.optString("id", "").ifBlank {
                "source_" + (root.optString("baseUrl", "") + root.optString("name", "")).hashCode()
            }
            val rateLimit = root.optBoolean("rateLimit", false)
            id to rateLimit
        } catch (_: Throwable) {
            "_unknown" to false
        }
    }
}
