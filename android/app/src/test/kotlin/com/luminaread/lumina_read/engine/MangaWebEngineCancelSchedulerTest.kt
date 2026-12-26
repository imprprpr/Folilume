package com.luminaread.lumina_read.engine

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

class MangaWebEngineCancelSchedulerTest {

    private lateinit var serverSocket: ServerSocket
    private val serverExecutor = Executors.newCachedThreadPool()
    private lateinit var baseUrl: String
    private lateinit var engine: MangaWebEngine

    private val slowArrived = AtomicReference<CountDownLatch>(CountDownLatch(1))
    private val flaky429Hits = AtomicInteger(0)
    private val always503Hits = AtomicInteger(0)
    private val notFoundHits = AtomicInteger(0)
    private val post503Hits = AtomicInteger(0)

    @Test
    fun blockedSourceAllowsOtherBackgroundWorkAndExpiresOnce() {
        val scheduler = SourceTaskScheduler(perSourceMaxConcurrency = 1)
        val gate = CountDownLatch(1)
        val otherDone = CountDownLatch(1)
        val expired = CountDownLatch(1)
        val replies = AtomicInteger()
        try {
            scheduler.submit(EngineTaskControl("first", sourceId = "a"), false,
                { gate.await(5, TimeUnit.SECONDS) }, {}, { _, _, _ -> })
            scheduler.submit(EngineTaskControl("waiting", sourceId = "a",
                priority = EnginePriority.INTERACTIVE, timeoutMs = 750), false,
                { error("must not run") }, { replies.incrementAndGet() },
                { code, _, _ ->
                    replies.incrementAndGet()
                    if (code == "TIMEOUT") expired.countDown()
                })
            scheduler.submit(EngineTaskControl("other", sourceId = "b"), false,
                { true }, { otherDone.countDown() }, { _, _, _ -> })
            assertTrue(otherDone.await(500, TimeUnit.MILLISECONDS))
            assertTrue(expired.await(2, TimeUnit.SECONDS))
            assertEquals(0, scheduler.stats().queuedCount)
            scheduler.cancelTask("waiting")
            assertEquals(1, replies.get())
        } finally {
            gate.countDown()
            scheduler.shutdown()
        }
    }

    @Before
    fun setUp() {
        engine = MangaWebEngine()
        slowArrived.set(CountDownLatch(1))
        flaky429Hits.set(0)
        always503Hits.set(0)
        notFoundHits.set(0)
        post503Hits.set(0)

        serverSocket = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        baseUrl = "http://127.0.0.1:${serverSocket.localPort}"

        serverExecutor.execute {
            while (!serverSocket.isClosed) {
                val client = try {
                    serverSocket.accept()
                } catch (_: SocketException) {
                    break
                }
                serverExecutor.execute {
                    client.use { s ->
                        val reader = BufferedReader(InputStreamReader(s.getInputStream(), Charsets.UTF_8))
                        val reqLine = reader.readLine() ?: return@use
                        val parts = reqLine.split(" ")
                        val method = parts.getOrNull(0)?.uppercase() ?: "GET"
                        val path = parts.getOrNull(1)?.substringBefore("?") ?: "/"
                        var contentLength = 0
                        while (true) {
                            val line = reader.readLine() ?: break
                            if (line.isEmpty()) break
                            if (line.lowercase().startsWith("content-length:")) {
                                contentLength = line.substringAfter(":").trim().toIntOrNull() ?: 0
                            }
                        }
                        if (contentLength > 0) {
                            val buf = CharArray(contentLength)
                            reader.read(buf, 0, contentLength)
                        }

                        val reply = when (path) {
                            "/slow" -> {
                                slowArrived.get().countDown()
                                try {
                                    Thread.sleep(4_000L)
                                } catch (_: InterruptedException) {
                                    return@use
                                }
                                HttpReply("200 OK", body = listHtml("SLOW_DONE"))
                            }
                            "/fast" -> HttpReply("200 OK", body = listHtml("FAST_OK"))
                            "/flaky-429" -> {
                                val hit = flaky429Hits.incrementAndGet()
                                if (hit <= 2) {
                                    HttpReply(
                                        "429 Too Many Requests",
                                        headers = listOf("Retry-After: 0"),
                                        body = "busy",
                                    )
                                } else {
                                    HttpReply("200 OK", body = listHtml("RECOVERED_429"))
                                }
                            }
                            "/always-503" -> {
                                always503Hits.incrementAndGet()
                                HttpReply(
                                    "503 Service Unavailable",
                                    headers = listOf("Retry-After: 0"),
                                    body = "down",
                                )
                            }
                            "/not-found" -> {
                                notFoundHits.incrementAndGet()
                                HttpReply("404 Not Found", body = "missing")
                            }
                            "/post-503" -> {
                                if (method == "POST") post503Hits.incrementAndGet()
                                HttpReply(
                                    "503 Service Unavailable",
                                    headers = listOf("Retry-After: 0"),
                                    body = "post failed",
                                )
                            }
                            else -> HttpReply("404 Not Found", body = "unknown")
                        }

                        val bodyBytes = reply.body.toByteArray(Charsets.UTF_8)
                        val sb = StringBuilder()
                        sb.append("HTTP/1.1 ${reply.status}\r\n")
                        sb.append("Content-Type: text/html; charset=utf-8\r\n")
                        for (h in reply.headers) {
                            sb.append("$h\r\n")
                        }
                        sb.append("Content-Length: ${bodyBytes.size}\r\n")
                        sb.append("Connection: close\r\n\r\n")
                        try {
                            val out = s.getOutputStream()
                            out.write(sb.toString().toByteArray(Charsets.UTF_8))
                            out.write(bodyBytes)
                            out.flush()
                        } catch (_: Throwable) {
                            // Client cancelled early — expected.
                        }
                    }
                }
            }
        }
    }

    @After
    fun tearDown() {
        try {
            serverSocket.close()
        } catch (_: Throwable) {
        }
        serverExecutor.shutdownNow()
    }

    private data class HttpReply(
        val status: String,
        val headers: List<String> = emptyList(),
        val body: String,
    )

    private fun listHtml(title: String): String = """
        <html><body>
          <div class="list">
            <div class="item">
              <a class="title" href="/book/1">$title</a>
            </div>
          </div>
        </body></html>
    """.trimIndent()

    private fun makeSourceJson(
        id: String,
        searchUrl: String,
        bookListRule: String = ".list .item",
        rateLimit: Boolean = false,
    ): String {
        return JSONObject().apply {
            put("id", id)
            put("name", id)
            put("baseUrl", baseUrl)
            put("rateLimit", rateLimit)
            put(
                "rules",
                JSONObject().apply {
                    put("searchUrl", searchUrl)
                    put(
                        "ruleSearch",
                        JSONObject()
                            .put("bookList", bookListRule)
                            .put("name", ".title@text")
                            .put("bookUrl", "a@href"),
                    )
                },
            )
        }.toString()
    }

    @Test
    fun abortsInFlightOkHttpCallAndRespectsRemainingBudget() {
        val src = makeSourceJson(id = "slow_src", searchUrl = "$baseUrl/slow")
        val control = EngineTaskControl(
            taskId = "cancel_http_1",
            sourceId = "slow_src",
            timeoutMs = 15_000L,
        )
        val caught = AtomicReference<Throwable?>(null)
        val done = CountDownLatch(1)
        val startedAt = System.nanoTime()

        val worker = Thread {
            try {
                engine.search(src, "test", taskControl = control)
            } catch (t: Throwable) {
                caught.set(t)
            } finally {
                done.countDown()
            }
        }
        worker.start()

        assertTrue("Server should receive /slow request", slowArrived.get().await(2, TimeUnit.SECONDS))
        Thread.sleep(60L)
        control.cancel()

        assertTrue("Cancelled OkHttp call should exit promptly", done.await(1, TimeUnit.SECONDS))
        val elapsedMs = (System.nanoTime() - startedAt) / 1_000_000L
        assertTrue("Expected cancel exit < 1200ms, got ${elapsedMs}ms", elapsedMs < 1_200L)
        assertTrue(
            "Expected SourceCancelledException, got ${caught.get()}",
            caught.get() is SourceCancelledException,
        )

        // Now verify remaining timeout budget bounds a slow request without hanging 30s
        slowArrived.set(CountDownLatch(1))
        val shortControl = EngineTaskControl(
            taskId = "budget_http_2",
            sourceId = "slow_src",
            timeoutMs = 350L,
        )
        val budgetStart = System.nanoTime()
        var budgetError: Throwable? = null
        try {
            engine.search(src, "test", taskControl = shortControl)
        } catch (t: Throwable) {
            budgetError = t
        }
        val budgetElapsedMs = (System.nanoTime() - budgetStart) / 1_000_000L
        assertTrue("Budget error should be SourceEngineException, got $budgetError", budgetError is SourceEngineException)
        assertTrue("Budget timeout should finish < 1800ms, got ${budgetElapsedMs}ms", budgetElapsedMs < 1_800L)
    }

    @Test
    fun cancelsRhinoInfiniteLoopScriptPromptly() {
        val src = makeSourceJson(
            id = "js_loop_src",
            searchUrl = "$baseUrl/fast",
            bookListRule = "@js: var x = 0; while (true) { x++; } result;",
        )
        val control = EngineTaskControl(
            taskId = "cancel_js_1",
            sourceId = "js_loop_src",
            timeoutMs = 15_000L,
        )
        val caught = AtomicReference<Throwable?>(null)
        val done = CountDownLatch(1)
        val startedAt = System.nanoTime()

        Thread {
            try {
                engine.search(src, "loop", taskControl = control)
            } catch (t: Throwable) {
                caught.set(t)
            } finally {
                done.countDown()
            }
        }.start()

        Thread.sleep(150L)
        control.cancel()

        assertTrue("Cancelled Rhino loop should halt promptly", done.await(1500, TimeUnit.MILLISECONDS))
        val elapsedMs = (System.nanoTime() - startedAt) / 1_000_000L
        assertTrue("Expected Rhino cancel < 1500ms, got ${elapsedMs}ms", elapsedMs < 1_500L)
        assertTrue(
            "Expected SourceCancelledException, got ${caught.get()}",
            caught.get() is SourceCancelledException,
        )
    }

    @Test
    fun boundedRetriesRecover429StopOnPersistent503AndSkipPostOr404() {
        // 1. 429 twice -> 200 OK on 3rd attempt
        val flakySrc = makeSourceJson(id = "flaky_429", searchUrl = "$baseUrl/flaky-429")
        val res = engine.search(flakySrc, "q")
        assertEquals(1, res.size)
        assertEquals("RECOVERED_429", res[0]["title"])
        assertEquals(3, flaky429Hits.get())

        // 2. Persistent 503 stops cleanly after 1 + 2 = 3 attempts
        val fail503Src = makeSourceJson(id = "fail_503", searchUrl = "$baseUrl/always-503")
        var err503: Throwable? = null
        try {
            engine.search(fail503Src, "q")
        } catch (t: Throwable) {
            err503 = t
        }
        assertTrue(err503 is SourceEngineException)
        assertEquals(3, always503Hits.get())

        // 3. 404 fails immediately without retry
        val fail404Src = makeSourceJson(id = "fail_404", searchUrl = "$baseUrl/not-found")
        var err404: Throwable? = null
        try {
            engine.search(fail404Src, "q")
        } catch (t: Throwable) {
            err404 = t
        }
        assertTrue(err404 is SourceEngineException)
        assertEquals(1, notFoundHits.get())

        // 4. POST 503 NEVER retries (non-idempotent)
        val postUrl = """$baseUrl/post-503,{"method":"POST","body":"q={{key}}"}"""
        val postSrc = makeSourceJson(id = "post_503", searchUrl = postUrl)
        var errPost: Throwable? = null
        try {
            engine.search(postSrc, "hello")
        } catch (t: Throwable) {
            errPost = t
        }
        assertTrue(errPost is SourceEngineException)
        assertEquals(1, post503Hits.get())
    }

    @Test
    fun schedulerEnforcesPriorityFairnessCapsAndSingleReplyOnCancel() {
        val scheduler = SourceTaskScheduler(
            globalMaxConcurrency = 4,
            backgroundMaxConcurrency = 3,
            perSourceMaxConcurrency = 2,
            rateLimitedPerSourceMaxConcurrency = 1,
            rateLimitSpacingMs = 30L,
        )
        try {
            val bgStarted = CountDownLatch(3)
            val bgGate = CountDownLatch(1)
            val bgDone = CountDownLatch(3)
            val bgReplies = Array(3) { AtomicInteger(0) }

            // Fill all 3 background slots with 3 distinct sources
            for (i in 0 until 3) {
                val ctrl = EngineTaskControl(
                    taskId = "bg_run_$i",
                    groupId = "running_group",
                    sourceId = "src_$i",
                    priority = EnginePriority.BACKGROUND,
                )
                scheduler.submit(
                    control = ctrl,
                    rateLimited = (i == 0),
                    action = {
                        bgStarted.countDown()
                        bgGate.await(5, TimeUnit.SECONDS)
                        "bg_$i"
                    },
                    onSuccess = {
                        bgReplies[i].incrementAndGet()
                        bgDone.countDown()
                    },
                    onError = { _, _, _ ->
                        bgReplies[i].incrementAndGet()
                        bgDone.countDown()
                    },
                )
            }
            assertTrue("3 background tasks should occupy all background slots", bgStarted.await(2, TimeUnit.SECONDS))

            // Queue 2 background tasks in group "g_cancel"
            val cancelCodes = CopyOnWriteArrayList<String>()
            val queuedReplies = Array(2) { AtomicInteger(0) }
            val queuedDone = CountDownLatch(2)
            for (i in 0 until 2) {
                val ctrl = EngineTaskControl(
                    taskId = "bg_queued_$i",
                    groupId = "g_cancel",
                    sourceId = "src_q_$i",
                    priority = EnginePriority.BACKGROUND,
                )
                scheduler.submit(
                    control = ctrl,
                    rateLimited = false,
                    action = { "should_not_run" },
                    onSuccess = {
                        queuedReplies[i].incrementAndGet()
                        queuedDone.countDown()
                    },
                    onError = { code, _, _ ->
                        cancelCodes.add(code)
                        queuedReplies[i].incrementAndGet()
                        queuedDone.countDown()
                    },
                )
            }
            assertEquals(2, scheduler.stats().queuedCount)

            // Submit an INTERACTIVE task -> must start & complete IMMEDIATELY via 4th reserved slot!
            val interactiveDone = CountDownLatch(1)
            val interactiveResult = AtomicReference<Any?>(null)
            scheduler.submit(
                control = EngineTaskControl(
                    taskId = "interactive_page_1",
                    sourceId = "reader_src",
                    priority = EnginePriority.INTERACTIVE,
                ),
                rateLimited = false,
                action = { "INTERACTIVE_OK" },
                onSuccess = {
                    interactiveResult.set(it)
                    interactiveDone.countDown()
                },
                onError = { _, _, _ -> interactiveDone.countDown() },
            )
            assertTrue("Interactive task should bypass blocked background pool", interactiveDone.await(1, TimeUnit.SECONDS))
            assertEquals("INTERACTIVE_OK", interactiveResult.get())
            assertEquals(4, scheduler.stats().peakGlobal)

            // Cancel queued group -> exits immediately with CANCELLED & single callback per task
            val cancelledCount = scheduler.cancelGroup("g_cancel")
            assertEquals(2, cancelledCount)
            assertTrue("Queued tasks should cancel immediately", queuedDone.await(1, TimeUnit.SECONDS))
            assertEquals(listOf("CANCELLED", "CANCELLED"), cancelCodes)
            assertEquals(0, scheduler.stats().queuedCount)

            // Calling cancel again is idempotent (no duplicate callbacks!)
            scheduler.cancelGroup("g_cancel")
            assertEquals(1, queuedReplies[0].get())
            assertEquals(1, queuedReplies[1].get())

            // Release running background tasks -> active slots return to 0
            bgGate.countDown()
            assertTrue("Running background tasks should finish", bgDone.await(2, TimeUnit.SECONDS))
            Thread.sleep(60L)
            val finalStats = scheduler.stats()
            assertEquals(0, finalStats.activeGlobal)
            assertEquals(0, finalStats.queuedCount)
            assertEquals(1, finalStats.peakBySource["src_0"])
            assertEquals(1, bgReplies[0].get())
            assertEquals(1, bgReplies[1].get())
            assertEquals(1, bgReplies[2].get())
        } finally {
            scheduler.shutdown()
        }
    }
}
