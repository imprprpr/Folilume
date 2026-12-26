package com.luminaread.lumina_read.engine

import org.jsoup.nodes.Element
import org.jsoup.select.Elements
import org.mozilla.javascript.ConsString
import org.mozilla.javascript.Context
import org.mozilla.javascript.ContextFactory
import org.mozilla.javascript.EvaluatorException
import org.mozilla.javascript.ImporterTopLevel
import org.mozilla.javascript.NativeArray
import org.mozilla.javascript.RhinoException
import org.mozilla.javascript.Scriptable
import org.mozilla.javascript.ScriptableObject
import org.mozilla.javascript.Undefined
import org.mozilla.javascript.Wrapper

/**
 * Rhino 运行时：所有网页书源规则中的 `@js:` 都在这里执行。
 * 解释模式（optimizationLevel = -1）可在 Android 上稳定运行，并带指令超时。
 */
class RhinoJsRuntime {

    fun execute(
        code: String,
        bindings: Map<String, Any?>,
        bridge: JsBridge,
        timeoutMs: Long = 15_000L,
        taskControl: EngineTaskControl? = null,
    ): Any? {
        taskControl?.checkActive()
        val remaining = taskControl?.remainingMs()?.coerceAtLeast(200L) ?: timeoutMs
        val effectiveTimeout = minOf(timeoutMs, remaining)
        val deadline = System.nanoTime() + effectiveTimeout * 1_000_000L
        val factory = TimeoutContextFactory(deadline, taskControl)
        val cx = factory.enterContext()
        try {
            cx.optimizationLevel = -1
            cx.languageVersion = Context.VERSION_ES6
            cx.instructionObserverThreshold = 5_000
            cx.wrapFactory.isJavaPrimitiveWrap = false

            val scope = ImporterTopLevel(cx)
            installJavaBridge(cx, scope, bridge)

            for ((name, value) in bindings) {
                if (name == "java") continue
                ScriptableObject.putProperty(scope, name, toJs(cx, scope, value))
            }

            val raw = cx.evaluateString(scope, code, "manga-source-rule.js", 1, null)
            taskControl?.checkActive()
            return plain(raw)
        } catch (e: SourceCancelledException) {
            throw e
        } catch (e: RhinoException) {
            if (taskControl?.isCancelled() == true) {
                throw SourceCancelledException("JS 执行已取消")
            }
            throw SourceEngineException(
                "JS 执行失败：${e.details()}（第 ${e.lineNumber()} 行）",
                e,
            )
        } catch (e: StackOverflowError) {
            throw SourceEngineException("JS 执行栈溢出，请简化脚本", e)
        } catch (e: SourceEngineException) {
            throw e
        } catch (e: Throwable) {
            if (taskControl?.isCancelled() == true) {
                throw SourceCancelledException("JS 执行已取消")
            }
            throw SourceEngineException("JS 执行失败：${e.message ?: e.javaClass.simpleName}", e)
        } finally {
            Context.exit()
        }
    }

    private fun installJavaBridge(cx: Context, scope: ScriptableObject, bridge: JsBridge) {
        val originalJava = ScriptableObject.getProperty(scope, "java") as? Scriptable
        val javaObject = cx.newObject(scope)
        val bridgeNative = Context.javaToJS(bridge, scope) as? Scriptable
        if (bridgeNative != null) {
            for (name in JsBridge.METHOD_NAMES) {
                val fn = try {
                    ScriptableObject.getProperty(bridgeNative, name)
                } catch (_: Throwable) {
                    Scriptable.NOT_FOUND
                }
                if (fn !== Scriptable.NOT_FOUND && fn != null) {
                    ScriptableObject.putProperty(javaObject, name, fn)
                }
            }
        }
        if (originalJava != null) {
            for (sub in SUB_PACKAGES) {
                val pkg = try {
                    originalJava.get(sub, originalJava)
                } catch (_: Throwable) {
                    Scriptable.NOT_FOUND
                }
                if (pkg !== Scriptable.NOT_FOUND && pkg != null) {
                    ScriptableObject.putProperty(javaObject, sub, pkg)
                }
            }
        }
        ScriptableObject.putProperty(scope, "java", javaObject)
    }

    private fun toJs(cx: Context, scope: Scriptable, value: Any?): Any? {
        return when (value) {
            null -> null
            is Elements -> Context.javaToJS(value, scope)
            is Map<*, *> -> {
                val obj = cx.newObject(scope)
                for ((k, v) in value) {
                    if (k != null) {
                        ScriptableObject.putProperty(obj, k.toString(), toJs(cx, scope, v))
                    }
                }
                obj
            }
            is List<*> -> cx.newArray(scope, value.map { toJs(cx, scope, it) }.toTypedArray())
            is Array<*> -> cx.newArray(scope, value.map { toJs(cx, scope, it) }.toTypedArray())
            else -> Context.javaToJS(value, scope)
        }
    }

    companion object {
        private val SUB_PACKAGES = listOf(
            "net", "util", "lang", "io", "text", "nio", "math", "security", "time",
        )

        /**
         * 把 Rhino 返回值转换成 Kotlin 侧可直接传递的普通对象。
         * Element / Elements 保留 Java 对象，供规则继续调用 text()/attr()/select()。
         */
        fun plain(value: Any?): Any? {
            return when (value) {
                null, is Undefined -> null
                is Wrapper -> {
                    val unwrapped = try {
                        value.unwrap()
                    } catch (_: Throwable) {
                        value
                    }
                    if (unwrapped === value) value else plain(unwrapped)
                }
                is ConsString -> value.toString()
                is NativeArray -> (0 until value.length.toInt()).map { plain(value.get(it, value)) }
                is Element -> value
                is Elements -> value.toList()
                is Scriptable -> {
                    val ids = try {
                        value.ids
                    } catch (_: Throwable) {
                        emptyArray()
                    }
                    if (ids.isEmpty()) {
                        try {
                            Context.toString(value)
                        } catch (_: Throwable) {
                            null
                        }
                    } else {
                        val map = LinkedHashMap<String, Any?>()
                        for (id in ids) {
                            val prop = try {
                                value.get(id.toString(), value)
                            } catch (_: Throwable) {
                                Scriptable.NOT_FOUND
                            }
                            if (prop !== Scriptable.NOT_FOUND && prop != null) {
                                map[id.toString()] = plain(prop)
                            }
                        }
                        map
                    }
                }
                is Map<*, *> -> {
                    val map = LinkedHashMap<String, Any?>()
                    for ((k, v) in value) {
                        if (k != null) map[k.toString()] = plain(v)
                    }
                    map
                }
                is Collection<*> -> value.map { plain(it) }
                is Array<*> -> value.map { plain(it) }
                is CharSequence -> value.toString()
                else -> value
            }
        }
    }

    private class TimeoutContextFactory(
        private val deadlineNanos: Long,
        private val taskControl: EngineTaskControl?,
    ) : ContextFactory() {
        override fun makeContext(): Context {
            val cx = super.makeContext()
            cx.optimizationLevel = -1
            cx.languageVersion = Context.VERSION_ES6
            cx.instructionObserverThreshold = 5_000
            cx.wrapFactory.isJavaPrimitiveWrap = false
            return cx
        }

        override fun observeInstructionCount(cx: Context, instructionCount: Int) {
            if (taskControl?.isCancelled() == true) {
                throw SourceCancelledException("JS 执行已取消")
            }
            if (System.nanoTime() > deadlineNanos) {
                throw EvaluatorException("JS 执行超时（15 秒）")
            }
        }
    }
}
