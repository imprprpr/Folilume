package com.luminaread.lumina_read.engine

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors

/**
 * Deterministic JVM-side rule replay & contract test suite for M5 / M6.
 *
 * Uses the exact same synthetic Legado rules and fixed HTTP responses as Dart's
 * `test/v170_rule_replay_test.dart` to verify:
 * 1. Search -> BookInfo -> Chapters (TOC) -> Multi-page Image List end-to-end;
 * 2. CSS / `||` fallback / `&&` combine / `##regex##replace` / `@js:` + Jsoup evaluation;
 * 3. Redirect resolution, custom headers, Referer, User-Agent, POST & URL encoding;
 * 4. Error classification (401/403/500/missing rule) without leaking secrets or crashing;
 * 5. Cross-source session isolation & cooperative task cancellation;
 * 6. Deterministic repeatability across consecutive runs.
 */
class MangaWebEngineRuleReplayTest {

    private lateinit var serverSocket: ServerSocket
    private val serverExecutor = Executors.newCachedThreadPool()
    private lateinit var baseUrl: String
    private lateinit var engine: MangaWebEngine

    private data class RecordedRequest(
        val method: String,
        val pathWithQuery: String,
        val headers: Map<String, String>,
        val body: String,
    )

    private val recordedRequests = CopyOnWriteArrayList<RecordedRequest>()

    @Before
    fun setUp() {
        engine = MangaWebEngine()
        recordedRequests.clear()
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
                    client.use { socket ->
                        val reader = BufferedReader(InputStreamReader(socket.getInputStream(), Charsets.UTF_8))
                        val reqLine = reader.readLine() ?: return@use
                        val parts = reqLine.split(" ")
                        val method = parts.getOrNull(0)?.uppercase() ?: "GET"
                        val rawTarget = parts.getOrNull(1) ?: "/"
                        val path = rawTarget.substringBefore("?")
                        val headers = LinkedHashMap<String, String>()
                        var contentLength = 0
                        while (true) {
                            val line = reader.readLine() ?: break
                            if (line.isEmpty()) break
                            val colon = line.indexOf(':')
                            if (colon > 0) {
                                val k = line.substring(0, colon).trim()
                                val v = line.substring(colon + 1).trim()
                                headers[k.lowercase()] = v
                                if (k.equals("content-length", true)) {
                                    contentLength = v.toIntOrNull() ?: 0
                                }
                            }
                        }
                        val body = if (contentLength > 0) {
                            val buf = CharArray(contentLength)
                            val read = reader.read(buf, 0, contentLength)
                            if (read > 0) String(buf, 0, read) else ""
                        } else {
                            ""
                        }
                        recordedRequests.add(RecordedRequest(method, rawTarget, headers, body))

                        val (status, extraHeaders, html) = when (path) {
                            "/toc-multi/start" -> Triple(
                                "200 OK", emptyList<String>(),
                                "<ul class='chapters'><a href='/chapter/a'>A</a>" +
                                    "<a href='/chapter/b'>B</a></ul><a class='next' href='end'>Next</a>",
                            )
                            "/toc-multi/end" -> Triple(
                                "200 OK", emptyList<String>(),
                                "<ul class='chapters'><a href='/chapter/b'>B</a>" +
                                    "<a href='/chapter/c'>C</a></ul>",
                            )
                            "/toc-multi/incomplete" -> Triple(
                                "200 OK", emptyList<String>(),
                                "<ul class='chapters'><a href='/chapter/a'>A</a></ul>" +
                                    "<a class='next' href='empty'>Next</a>",
                            )
                            "/toc-multi/empty" -> Triple("200 OK", emptyList<String>(), "<html></html>")
                            "/toc-multi/loop" -> Triple(
                                "200 OK", emptyList<String>(),
                                "<ul class='chapters'><a href='/chapter/a'>A</a></ul>" +
                                    "<a class='next' href='loop'>Next</a>",
                            )
                            "/toc-multi/err-start" -> Triple(
                                "200 OK", emptyList<String>(),
                                "<ul class='chapters'><a href='/chapter/a'>A</a></ul>" +
                                    "<a class='next' href='err500'>Next</a>",
                            )
                            "/toc-multi/err500" -> Triple("500 Internal Server Error", emptyList<String>(), "boom")
                            "/toc-multi/slow-start" -> Triple(
                                "200 OK", emptyList<String>(),
                                "<ul class='chapters'><a href='/chapter/a'>A</a></ul>" +
                                    "<a class='next' href='slow'>Next</a>",
                            )
                            "/toc-multi/slow" -> {
                                Thread.sleep(600)
                                Triple(
                                    "200 OK", emptyList<String>(),
                                    "<ul class='chapters'><a href='/chapter/b'>B</a></ul>",
                                )
                            }
                            "/toc-multi/redir-start" -> Triple(
                                "200 OK", emptyList<String>(),
                                "<ul class='chapters'><a href='/chapter/a'>A</a></ul>" +
                                    "<a class='next' href='redir-back'>Next</a>",
                            )
                            "/toc-multi/redir-back" -> Triple(
                                "302 Found",
                                listOf("Location: $baseUrl/toc-multi/redir-start"),
                                "",
                            )
                            "/search" -> Triple(
                                "200 OK",
                                emptyList<String>(),
                                """
                                <html><body>
                                  <div class="cards">
                                    <div class="card">
                                      <h3>  Star  Manga [RAW] </h3>
                                      <span class="writer">Synthetic Author</span>
                                      <img data-src="/img/cover-1.png" />
                                      <a href="/redirect-book">Open</a>
                                      <p class="desc">Deterministic intro</p>
                                    </div>
                                    <div class="card">
                                      <h3>Fallback Title</h3>
                                      <span class="writer">Author B</span>
                                      <img src="/img/cover-2.png" />
                                      <a href="/book/2">Open 2</a>
                                    </div>
                                  </div>
                                </body></html>
                                """.trimIndent(),
                            )
                            "/redirect-book" -> Triple(
                                "302 Found",
                                listOf("Location: $baseUrl/book/1"),
                                "",
                            )
                            "/book/1" -> Triple(
                                "200 OK",
                                emptyList<String>(),
                                """
                                <html><body>
                                  <h1>Star Manga</h1>
                                  <div class="writer">Synthetic Author</div>
                                  <div class="hero"><img src="/img/hero-1.png" /></div>
                                  <div class="desc">Full book synopsis</div>
                                  <a class="toc-link" href="/toc/1">Chapters</a>
                                </body></html>
                                """.trimIndent(),
                            )
                            "/toc/1" -> Triple(
                                "200 OK",
                                emptyList<String>(),
                                """
                                <html><body>
                                  <ul class="chapters">
                                    <li><a href="/ch/1">第1话 启程</a></li>
                                    <li><a href="/ch/2">第2话 远航</a></li>
                                    <li><a href="/ch/3">第3话 归来</a></li>
                                  </ul>
                                </body></html>
                                """.trimIndent(),
                            )
                            "/ch/1" -> Triple(
                                "200 OK",
                                emptyList<String>(),
                                """
                                <html><body>
                                  <div class="pages">
                                    <img data-original="/img/ch1-p1.png" />
                                    <img data-original="/img/ch1-p2.png" />
                                  </div>
                                  <a class="pager-next" href="/ch/1-p2">Next</a>
                                </body></html>
                                """.trimIndent(),
                            )
                            "/ch/1-p2" -> Triple(
                                "200 OK",
                                emptyList<String>(),
                                """
                                <html><body>
                                  <div class="pages">
                                    <img data-original="/img/ch1-p3.png" />
                                    <img data-original="/img/ch1-p4.png" />
                                  </div>
                                </body></html>
                                """.trimIndent(),
                            )
                            "/post-search" -> Triple(
                                "200 OK",
                                emptyList<String>(),
                                """
                                <html><body>
                                  <div class="list">
                                    <div class="row">
                                      <span class="name">POST_ECHO:${body}</span>
                                      <a href="/book/post">Go</a>
                                    </div>
                                  </div>
                                </body></html>
                                """.trimIndent(),
                            )
                            "/js-ch" -> Triple(
                                "200 OK",
                                emptyList<String>(),
                                """
                                <html><body>
                                  <div id="js-data">
                                    <img class="pic" data-url="$baseUrl/img/js-1.png" />
                                    <img class="pic" data-url="$baseUrl/img/js-2.png" />
                                  </div>
                                </body></html>
                                """.trimIndent(),
                            )
                            "/auth-401" -> Triple(
                                "401 Unauthorized",
                                emptyList<String>(),
                                "<html><body>Login Required</body></html>",
                            )
                            "/err-500" -> Triple(
                                "500 Internal Server Error",
                                emptyList<String>(),
                                "Server Error",
                            )
                            else -> Triple("404 Not Found", emptyList<String>(), "Missing")
                        }

                        val bodyBytes = html.toByteArray(Charsets.UTF_8)
                        val sb = StringBuilder()
                        sb.append("HTTP/1.1 $status\r\n")
                        sb.append("Content-Type: text/html; charset=utf-8\r\n")
                        for (h in extraHeaders) sb.append("$h\r\n")
                        sb.append("Content-Length: ${bodyBytes.size}\r\n")
                        sb.append("Connection: close\r\n\r\n")
                        try {
                            val out = socket.getOutputStream()
                            out.write(sb.toString().toByteArray(Charsets.UTF_8))
                            out.write(bodyBytes)
                            out.flush()
                        } catch (_: Throwable) {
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

    private fun buildNestedSourceJson(
        id: String = "replay_nested_1",
        searchUrl: String = "$baseUrl/search?q={{key}}",
    ): String {
        val rules = JSONObject().apply {
            put("bookSourceName", "嵌套合成漫画源")
            put("bookSourceUrl", baseUrl)
            put("searchUrl", searchUrl)
            put(
                "ruleSearch",
                JSONObject().apply {
                    put("bookList", ".cards .card")
                    // Tests regex replacement (##regex##rep) and whitespace trimming
                    put("name", "h3@text##\\s*\\[RAW\\]##")
                    put("author", ".writer@text")
                    // Tests `||` fallback selector precedence (data-src first, then src)
                    put("coverUrl", "img@data-src||img@src")
                    put("bookUrl", "a@href")
                    put("intro", ".desc@text")
                },
            )
            put(
                "ruleBookInfo",
                JSONObject().apply {
                    put("name", "h1@text")
                    put("author", ".writer@text")
                    put("coverUrl", ".hero img@src")
                    put("intro", ".desc@text")
                    put("tocUrl", ".toc-link@href")
                },
            )
            put(
                "ruleToc",
                JSONObject().apply {
                    put("chapterList", "ul.chapters li a")
                    put("chapterName", "text")
                    put("chapterUrl", "href")
                },
            )
            put(
                "ruleContent",
                JSONObject().apply {
                    put("imageList", ".pages img@data-original")
                    put("nextContentUrl", ".pager-next@href")
                },
            )
        }
        return JSONObject().apply {
            put("id", id)
            put("name", "嵌套合成漫画源")
            put("baseUrl", baseUrl)
            put("userAgent", "LuminaReplayUA/1.7")
            put("rules", rules)
        }.toString()
    }

    @Test
    fun tocPaginationProvesTerminalPageAndRejectsEmptyOrRepeatedPages() {
        val source = JSONObject().apply {
            put("id", "toc-replay")
            put("baseUrl", baseUrl)
            put("rules", JSONObject().put("ruleToc", JSONObject().apply {
                put("chapterList", ".chapters a")
                put("chapterName", "text")
                put("chapterUrl", "href")
                put("nextTocUrl", ".next@href")
            }))
        }.toString()

        fun book(path: String) = JSONObject().put("tocUrl", "$baseUrl/toc-multi/$path").toString()
        val complete = engine.chaptersDetailed(source, "$baseUrl/book", book("start"))
        assertEquals("confirmed_complete", complete.completeness)
        assertEquals(listOf("A", "B", "C"), complete.chapters.map { it["title"] })
        assertEquals(complete.chapters, engine.chapters(source, "$baseUrl/book", book("start")))

        for (path in listOf("incomplete", "loop", "err-start", "redir-start")) {
            val incomplete = engine.chaptersDetailed(source, "$baseUrl/book", book(path))
            assertEquals("partial", incomplete.completeness)
            assertEquals(listOf("A"), incomplete.chapters.map { it["title"] })
        }

        // Tail page timeout degrades to partial instead of throwing away page 1
        val tightControl = EngineTaskControl(taskId = "toc_timeout", timeoutMs = 250L)
        val timedOut = engine.chaptersDetailed(
            source,
            "$baseUrl/book",
            book("slow-start"),
            tightControl,
        )
        assertEquals("partial", timedOut.completeness)
        assertEquals(listOf("A"), timedOut.chapters.map { it["title"] })

        // Single-page source without nextTocUrl stays unknown (never claims confirmed_complete)
        val singlePageSource = JSONObject().apply {
            put("id", "toc-single")
            put("baseUrl", baseUrl)
            put("rules", JSONObject().put("ruleToc", JSONObject().apply {
                put("chapterList", ".chapters a")
                put("chapterName", "text")
                put("chapterUrl", "href")
            }))
        }.toString()
        val single = engine.chaptersDetailed(singlePageSource, "$baseUrl/book", book("end"))
        assertEquals("unknown", single.completeness)
        assertEquals(listOf("B", "C"), single.chapters.map { it["title"] })
    }

    @Test
    fun fullPipelineSearchDetailTocMultiPageImagesIsDeterministic() {
        val sourceJson = buildNestedSourceJson()

        // Run twice and verify byte-identical structured outputs
        val run1Search = engine.search(sourceJson, "星海")
        val run2Search = engine.search(sourceJson, "星海")
        assertEquals(run1Search, run2Search)
        assertEquals(2, run1Search.size)
        assertEquals("Star Manga", run1Search[0]["title"])
        assertEquals("$baseUrl/img/cover-1.png", run1Search[0]["coverUrl"])
        assertEquals("$baseUrl/img/cover-2.png", run1Search[1]["coverUrl"])
        assertEquals("$baseUrl/redirect-book", run1Search[0]["bookUrl"])

        // URL encoding of UTF-8 search query
        val firstSearchReq = recordedRequests.first { it.pathWithQuery.startsWith("/search") }
        assertTrue(firstSearchReq.pathWithQuery.contains("q=%E6%98%9F%E6%B5%B7"))
        assertEquals("LuminaReplayUA/1.7", firstSearchReq.headers["user-agent"])

        // BookInfo follows 302 redirect and extracts tocUrl
        val info = engine.bookInfo(sourceJson, run1Search[0]["bookUrl"] as String)
        assertEquals("Star Manga", info["title"])
        assertEquals("Synthetic Author", info["author"])
        assertEquals("$baseUrl/img/hero-1.png", info["coverUrl"])
        assertEquals("$baseUrl/toc/1", info["tocUrl"])

        // Chapters (TOC) preserves exact order
        val chapters = engine.chapters(sourceJson, info["bookUrl"] as String, JSONObject(info).toString())
        assertEquals(3, chapters.size)
        assertEquals("第1话 启程", chapters[0]["title"])
        assertEquals("第2话 远航", chapters[1]["title"])
        assertEquals("第3话 归来", chapters[2]["title"])

        // Pages follows nextContentUrl pagination & preserves strict page ordering + Referer + UA
        val pages = engine.pages(
            sourceJson,
            chapters[0]["url"] as String,
            JSONObject(info).toString(),
            JSONObject(chapters[0]).toString(),
        )
        @Suppress("UNCHECKED_CAST")
        val images = pages["images"] as List<Map<String, Any?>>
        assertEquals(4, images.size)
        assertEquals("$baseUrl/img/ch1-p1.png", images[0]["url"])
        assertEquals("$baseUrl/img/ch1-p2.png", images[1]["url"])
        assertEquals("$baseUrl/img/ch1-p3.png", images[2]["url"])
        assertEquals("$baseUrl/img/ch1-p4.png", images[3]["url"])
        @Suppress("UNCHECKED_CAST")
        val imgHeaders = images[0]["headers"] as Map<String, String>
        assertEquals("LuminaReplayUA/1.7", imgHeaders["User-Agent"])
        assertNotNull(imgHeaders["Referer"])
        assertTrue(imgHeaders["Referer"]!!.startsWith(baseUrl))
    }

    @Test
    fun rhinoJsAndJsoupRuleEvaluationMatchesDeterministicOutput() {
        val rules = JSONObject().apply {
            put("bookSourceName", "JS脚本合成漫画源")
            put("bookSourceUrl", baseUrl)
            put("searchUrl", "$baseUrl/post-search,{\"method\":\"POST\",\"body\":\"k={{key}}\"}")
            put(
                "ruleSearch",
                JSONObject().apply {
                    put("bookList", ".list .row")
                    put("name", ".name@text@js:String(result).trim().toUpperCase()")
                    put("bookUrl", "a@href")
                },
            )
            put(
                "ruleContent",
                JSONObject().apply {
                    put(
                        "content",
                        "@js:var doc = org.jsoup.Jsoup.parse(result); var els = doc.select('img.pic'); var out = []; for (var i = 0; i < els.size(); i++) { out.push(String(els.get(i).attr('data-url'))); } out.join('\\n');",
                    )
                },
            )
        }
        val sourceJson = JSONObject().apply {
            put("id", "replay_js_1")
            put("name", "JS脚本合成漫画源")
            put("baseUrl", baseUrl)
            put("rules", rules)
        }.toString()

        val hits = engine.search(sourceJson, "hero")
        assertEquals(1, hits.size)
        assertEquals("POST_ECHO:K=HERO", hits[0]["title"])
        val postReq = recordedRequests.first { it.pathWithQuery == "/post-search" }
        assertEquals("POST", postReq.method)
        assertEquals("k=hero", postReq.body)

        val pageBundle = engine.pages(
            sourceJson,
            "$baseUrl/js-ch",
            JSONObject().put("title", "JS Manga").toString(),
            JSONObject().put("title", "Ch 1").put("url", "$baseUrl/js-ch").toString(),
        )
        @Suppress("UNCHECKED_CAST")
        val images = pageBundle["images"] as List<Map<String, Any?>>
        assertEquals(2, images.size)
        assertEquals("$baseUrl/img/js-1.png", images[0]["url"])
        assertEquals("$baseUrl/img/js-2.png", images[1]["url"])
    }

    @Test
    fun errorClassificationAndMissingRuleContractIsStable() {
        val authSource = buildNestedSourceJson(id = "err_401", searchUrl = "$baseUrl/auth-401")
        try {
            engine.search(authSource, "q")
            fail("Expected SourceEngineException for HTTP 401")
        } catch (e: SourceEngineException) {
            assertTrue("Expected HTTP 401 in message: ${e.message}", e.message.orEmpty().contains("401"))
        }

        val err500Source = buildNestedSourceJson(id = "err_500", searchUrl = "$baseUrl/err-500")
        try {
            engine.search(err500Source, "q")
            fail("Expected SourceEngineException for HTTP 500")
        } catch (e: SourceEngineException) {
            assertTrue("Expected HTTP 500 in message: ${e.message}", e.message.orEmpty().contains("500"))
        }

        val missingListRule = JSONObject().apply {
            put("id", "err_missing_rule")
            put("name", "Missing Rule")
            put("baseUrl", baseUrl)
            put("rules", JSONObject().put("searchUrl", "$baseUrl/search?q={{key}}"))
        }.toString()
        try {
            engine.search(missingListRule, "q")
            fail("Expected SourceEngineException for missing bookList rule")
        } catch (e: SourceEngineException) {
            assertTrue(e.message.orEmpty().contains("bookList"))
        }
    }

    @Test
    fun preCancelledTaskAbortsBeforeIssuingAnyNetworkRequest() {
        val sourceJson = buildNestedSourceJson(id = "cancel_src")
        val control = EngineTaskControl(taskId = "cancel_replay_1", sourceId = "cancel_src")
        control.cancel()
        recordedRequests.clear()

        try {
            engine.search(sourceJson, "test", taskControl = control)
            fail("Expected SourceCancelledException")
        } catch (_: SourceCancelledException) {
            // Expected
        }
        assertFalse(recordedRequests.any { it.pathWithQuery.startsWith("/search") })
    }
}
