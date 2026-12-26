package com.luminaread.lumina_read.engine

import okhttp3.Call
import java.util.ArrayDeque
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

class SourceCancelledException(message: String = "任务已取消") : Exception(message)

enum class EnginePriority {
    INTERACTIVE,
    BACKGROUND;

    companion object {
        fun fromWire(raw: String?): EnginePriority =
            if (raw.equals("interactive", ignoreCase = true)) INTERACTIVE else BACKGROUND
    }
}

/**
 * Per-task cooperative cancellation handle and remaining-budget clock (N4).
 * Cancelling aborts any active OkHttp [Call], interrupts blocking sleeps, and
 * halts Rhino JS loops on the next instruction observation check.
 */
class EngineTaskControl(
    val taskId: String,
    val groupId: String? = null,
    val sourceId: String = "_default",
    val priority: EnginePriority = EnginePriority.BACKGROUND,
    timeoutMs: Long = 20_000L,
) {
    val deadlineNanos: Long =
        System.nanoTime() + timeoutMs.coerceIn(1L, 65_000L) * 1_000_000L

    private val cancelled = AtomicBoolean(false)
    private val activeCall = AtomicReference<Call?>(null)
    private val workerThread = AtomicReference<Thread?>(null)

    fun isCancelled(): Boolean = cancelled.get()

    fun remainingMs(): Long = (deadlineNanos - System.nanoTime()) / 1_000_000L

    fun checkActive() {
        if (cancelled.get()) {
            throw SourceCancelledException("任务已取消")
        }
        if (remainingMs() <= 0L) {
            throw SourceEngineException("请求已超过剩余预算时间")
        }
    }

    fun attachThread(thread: Thread?) {
        workerThread.set(thread)
        if (thread != null && cancelled.get()) {
            thread.interrupt()
        }
    }

    fun attachCall(call: Call?) {
        activeCall.set(call)
        if (call != null && cancelled.get()) {
            call.cancel()
        }
    }

    fun cancel() {
        if (!cancelled.compareAndSet(false, true)) return
        activeCall.getAndSet(null)?.cancel()
        workerThread.get()?.interrupt()
    }

    fun sleepCancellable(ms: Long) {
        checkActive()
        if (ms <= 0L) return
        val bounded = minOf(ms, remainingMs().coerceAtLeast(0L))
        if (bounded <= 0L) {
            checkActive()
            return
        }
        try {
            Thread.sleep(bounded)
        } catch (_: InterruptedException) {
            Thread.interrupted() // clear flag so subsequent cleanup works cleanly
            if (cancelled.get()) {
                throw SourceCancelledException("任务已取消")
            }
        }
        checkActive()
    }
}

data class NativeSchedulerStats(
    val activeGlobal: Int,
    val peakGlobal: Int,
    val queuedCount: Int,
    val activeBySource: Map<String, Int>,
    val peakBySource: Map<String, Int>,
    val totalCompleted: Int,
    val totalCancelled: Int,
)

/**
 * Priority-aware, per-source fair native task scheduler (N4/N6).
 *
 * - Enforces global concurrency cap (`globalMaxConcurrency = 4`) while capping
 *   background work (`backgroundMaxConcurrency = 3`), guaranteeing at least 1
 *   slot is always immediately available for interactive chapter/page loads.
 * - Enforces per-source caps (`2` normal, `1` when `rateLimit = true`) plus
 *   minimum spacing for rate-limited sources so slow sources never starve
 *   other sources.
 * - Supports O(1) cancellation of queued tasks and live abortion of running
 *   tasks with single-reply callback guarantee.
 */
class SourceTaskScheduler(
    private val globalMaxConcurrency: Int = 4,
    private val backgroundMaxConcurrency: Int = 3,
    private val perSourceMaxConcurrency: Int = 2,
    private val rateLimitedPerSourceMaxConcurrency: Int = 1,
    private val rateLimitSpacingMs: Long = 250L,
    private val workerPool: ExecutorService = Executors.newCachedThreadPool(),
) {
    private data class QueuedTask(
        val control: EngineTaskControl,
        val rateLimited: Boolean,
        val action: () -> Any?,
        val onSuccess: (Any?) -> Unit,
        val onError: (String, String, String?) -> Unit,
        val replied: AtomicBoolean,
        var expiry: ScheduledFuture<*>? = null,
    )

    private val lock = Any()
    private val deadlines = ScheduledThreadPoolExecutor(1).apply {
        removeOnCancelPolicy = true
    }
    private var activeGlobal = 0
    private var activeBackground = 0
    private var peakGlobal = 0
    private var totalCompleted = 0
    private var totalCancelled = 0

    private val activeBySource = HashMap<String, Int>()
    private val peakBySource = HashMap<String, Int>()
    private val nextAllowedAt = ConcurrentHashMap<String, Long>()
    private val interactiveQueue = ArrayDeque<QueuedTask>()
    private val backgroundQueue = ArrayDeque<QueuedTask>()
    private val runningControls = ConcurrentHashMap<String, EngineTaskControl>()

    fun submit(
        control: EngineTaskControl,
        rateLimited: Boolean,
        action: () -> Any?,
        onSuccess: (Any?) -> Unit,
        onError: (String, String, String?) -> Unit,
    ) {
        val task = QueuedTask(
            control = control,
            rateLimited = rateLimited,
            action = action,
            onSuccess = onSuccess,
            onError = onError,
            replied = AtomicBoolean(false),
        )
        var toDispatch: QueuedTask? = null
        synchronized(lock) {
            if (control.isCancelled()) {
                totalCancelled++
                deliverErrorOnce(task, "CANCELLED", "任务已取消", null)
                return
            }
            if (canStartLocked(control.sourceId, control.priority, rateLimited)) {
                markActiveLocked(control)
                toDispatch = task
            } else {
                val queue = if (control.priority == EnginePriority.INTERACTIVE) interactiveQueue else backgroundQueue
                queue.addLast(task)
                task.expiry = deadlines.schedule({
                    if (synchronized(lock) { queue.remove(task) }) {
                        deliverErrorOnce(task, "TIMEOUT", "请求排队超时", null)
                    }
                }, control.deadlineNanos - System.nanoTime(), TimeUnit.NANOSECONDS)
            }
        }
        toDispatch?.let { dispatch(it) }
    }

    fun cancelTask(taskId: String): Boolean {
        if (taskId.isBlank()) return false
        var matched = false
        val removed = ArrayList<QueuedTask>()
        synchronized(lock) {
            if (removeMatchingLocked(interactiveQueue, removed) { it.control.taskId == taskId }) {
                matched = true
            }
            if (removeMatchingLocked(backgroundQueue, removed) { it.control.taskId == taskId }) {
                matched = true
            }
            totalCancelled += removed.size
        }
        for (q in removed) {
            q.control.cancel()
            deliverErrorOnce(q, "CANCELLED", "任务已取消", null)
        }
        runningControls[taskId]?.let {
            it.cancel()
            matched = true
        }
        drainQueues()
        return matched
    }

    fun cancelGroup(groupId: String): Int {
        if (groupId.isBlank()) return 0
        var count = 0
        val removed = ArrayList<QueuedTask>()
        synchronized(lock) {
            removeMatchingLocked(interactiveQueue, removed) { it.control.groupId == groupId }
            removeMatchingLocked(backgroundQueue, removed) { it.control.groupId == groupId }
            totalCancelled += removed.size
            count += removed.size
        }
        for (q in removed) {
            q.control.cancel()
            deliverErrorOnce(q, "CANCELLED", "任务已取消", null)
        }
        for (ctrl in runningControls.values) {
            if (ctrl.groupId == groupId) {
                ctrl.cancel()
                count++
            }
        }
        drainQueues()
        return count
    }

    fun stats(): NativeSchedulerStats = synchronized(lock) {
        NativeSchedulerStats(
            activeGlobal = activeGlobal,
            peakGlobal = peakGlobal,
            queuedCount = interactiveQueue.size + backgroundQueue.size,
            activeBySource = HashMap(activeBySource),
            peakBySource = HashMap(peakBySource),
            totalCompleted = totalCompleted,
            totalCancelled = totalCancelled,
        )
    }

    fun shutdown() {
        deadlines.shutdownNow()
        workerPool.shutdownNow()
    }

    private fun canStartLocked(
        sourceId: String,
        priority: EnginePriority,
        rateLimited: Boolean,
    ): Boolean {
        if (activeGlobal >= globalMaxConcurrency) return false
        if (priority == EnginePriority.BACKGROUND) {
            val bgCap = minOf(backgroundMaxConcurrency, globalMaxConcurrency)
            if (activeBackground >= bgCap) return false
        }
        val cap = if (rateLimited) rateLimitedPerSourceMaxConcurrency else perSourceMaxConcurrency
        return (activeBySource[sourceId] ?: 0) < cap
    }

    private fun markActiveLocked(control: EngineTaskControl) {
        activeGlobal++
        if (control.priority == EnginePriority.BACKGROUND) activeBackground++
        if (activeGlobal > peakGlobal) peakGlobal = activeGlobal
        val nextSrc = (activeBySource[control.sourceId] ?: 0) + 1
        activeBySource[control.sourceId] = nextSrc
        val prevPeak = peakBySource[control.sourceId] ?: 0
        if (nextSrc > prevPeak) peakBySource[control.sourceId] = nextSrc
        runningControls[control.taskId] = control
    }

    private fun dispatch(task: QueuedTask) {
        workerPool.execute {
            val control = task.control
            control.attachThread(Thread.currentThread())
            var wasCancelled = false
            try {
                control.checkActive()
                if (task.rateLimited && rateLimitSpacingMs > 0L) {
                    val now = System.currentTimeMillis()
                    val earliest = nextAllowedAt[control.sourceId] ?: 0L
                    if (earliest > now) {
                        control.sleepCancellable(earliest - now)
                    }
                    nextAllowedAt[control.sourceId] = System.currentTimeMillis() + rateLimitSpacingMs
                }
                control.checkActive()
                val value = task.action()
                control.checkActive()
                deliverSuccessOnce(task, value)
            } catch (e: SourceCancelledException) {
                wasCancelled = true
                deliverErrorOnce(task, "CANCELLED", e.message ?: "任务已取消", null)
            } catch (t: Throwable) {
                if (control.isCancelled()) {
                    wasCancelled = true
                    deliverErrorOnce(task, "CANCELLED", "任务已取消", null)
                } else {
                    val message = t.message ?: t.javaClass.simpleName
                    val stack = t.stackTraceToString().take(2000)
                    deliverErrorOnce(task, "ENGINE_ERROR", message, stack)
                }
            } finally {
                control.attachCall(null)
                control.attachThread(null)
                runningControls.remove(control.taskId)
                release(control, wasCancelled)
            }
        }
    }

    private fun release(control: EngineTaskControl, wasCancelled: Boolean) {
        synchronized(lock) {
            activeGlobal = (activeGlobal - 1).coerceAtLeast(0)
            if (control.priority == EnginePriority.BACKGROUND) {
                activeBackground = (activeBackground - 1).coerceAtLeast(0)
            }
            val nextSrc = (activeBySource[control.sourceId] ?: 1) - 1
            if (nextSrc <= 0) {
                activeBySource.remove(control.sourceId)
            } else {
                activeBySource[control.sourceId] = nextSrc
            }
            if (wasCancelled) totalCancelled++ else totalCompleted++
        }
        drainQueues()
    }

    private fun drainQueues() {
        val toDispatch = ArrayList<QueuedTask>()
        val cancelledDuringDrain = ArrayList<QueuedTask>()
        synchronized(lock) {
            drainSingleQueueLocked(interactiveQueue, toDispatch, cancelledDuringDrain)
            drainSingleQueueLocked(backgroundQueue, toDispatch, cancelledDuringDrain)
            totalCancelled += cancelledDuringDrain.size
        }
        for (c in cancelledDuringDrain) {
            deliverErrorOnce(c, "CANCELLED", "任务已取消", null)
        }
        for (t in toDispatch) {
            dispatch(t)
        }
    }

    private fun drainSingleQueueLocked(
        queue: ArrayDeque<QueuedTask>,
        toDispatch: MutableList<QueuedTask>,
        cancelledOut: MutableList<QueuedTask>,
    ) {
        if (queue.isEmpty()) return
        val deferred = ArrayList<QueuedTask>()
        while (queue.isNotEmpty()) {
            val item = queue.removeFirst()
            if (item.control.isCancelled()) {
                item.expiry?.cancel(false)
                cancelledOut.add(item)
                continue
            }
            if (canStartLocked(item.control.sourceId, item.control.priority, item.rateLimited)) {
                item.expiry?.cancel(false)
                markActiveLocked(item.control)
                toDispatch.add(item)
            } else {
                deferred.add(item)
            }
        }
        for (item in deferred) {
            queue.addLast(item)
        }
    }

    private fun removeMatchingLocked(
        queue: ArrayDeque<QueuedTask>,
        removedOut: MutableList<QueuedTask>,
        predicate: (QueuedTask) -> Boolean,
    ): Boolean {
        var found = false
        val iter = queue.iterator()
        while (iter.hasNext()) {
            val item = iter.next()
            if (predicate(item)) {
                iter.remove()
                item.expiry?.cancel(false)
                removedOut.add(item)
                found = true
            }
        }
        return found
    }

    private fun deliverSuccessOnce(task: QueuedTask, value: Any?) {
        if (task.replied.compareAndSet(false, true)) {
            task.onSuccess(value)
        }
    }

    private fun deliverErrorOnce(
        task: QueuedTask,
        code: String,
        message: String,
        details: String?,
    ) {
        if (task.replied.compareAndSet(false, true)) {
            task.onError(code, message, details)
        }
    }
}
