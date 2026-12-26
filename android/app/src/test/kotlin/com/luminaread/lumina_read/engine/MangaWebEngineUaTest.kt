package com.luminaread.lumina_read.engine

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors

class MangaWebEngineUaTest {

    private lateinit var serverSocket: ServerSocket
    private val serverExecutor = Executors.newCachedThreadPool()
    private lateinit var baseUrl: String
    private val observedUserAgents = CopyOnWriteArrayList<String>()
    private val engine = MangaWebEngine()

    @Before
    fun setUp() {
        observedUserAgents.clear()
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
                        val requestLine = reader.readLine() ?: return@use
                        val path = requestLine.split(" ").getOrNull(1)?.substringBefore("?") ?: "/"
                        var ua = ""
                        while (true) {
                            val line = reader.readLine() ?: break
                            if (line.isEmpty()) break
                            val colon = line.indexOf(':')
                            if (colon > 0) {
                                val name = line.substring(0, colon).trim()
                                if (name.equals("User-Agent", ignoreCase = true)) {
                                    ua = line.substring(colon + 1).trim()
                                }
                            }
                        }
                        observedUserAgents.add(ua)

                        val html = when (path) {
                            "/search" -> """
                                <html><body>
                                  <div class="list">
                                    <div class="item">
                                      <a class="title" href="/book/1">测试漫画</a>
                                    </div>
                                  </div>
                                </body></html>
                            """.trimIndent()
                            "/chapter/1" -> """
                                <html><body>
                                  <div class="pages">
                                    <img data-src="$baseUrl/img/1.jpg" />
                                  </div>
                                </body></html>
                            """.trimIndent()
                            else -> "<html><body>Not Found</body></html>"
                        }
                        val status = if (path == "/search" || path == "/chapter/1") "200 OK" else "404 Not Found"
                        val bodyBytes = html.toByteArray(Charsets.UTF_8)
                        val responseHeader =
                            "HTTP/1.1 $status\r\n" +
                                "Content-Type: text/html; charset=utf-8\r\n" +
                                "Content-Length: ${bodyBytes.size}\r\n" +
                                "Connection: close\r\n\r\n"
                        val out = socket.getOutputStream()
                        out.write(responseHeader.toByteArray(Charsets.UTF_8))
                        out.write(bodyBytes)
                        out.flush()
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

    @Test
    fun resolveEffectiveUserAgentFollowsFiveLayerPrecedence() {
        val basePayload = JSONObject().apply {
            put("id", "src_1")
            put("name", "Layer Test")
            put("baseUrl", baseUrl)
            put("userAgent", "SourceOverrideUA/2.0")
            put("globalDefaultUserAgent", "GlobalDefaultUA/4.0")
            put("appDefaultUserAgent", "LuminaAppDefault/1.0")
            put("headers", JSONObject().put("User-Agent", "SourceOverrideUA/2.0"))
            put("rules", JSONObject().put("httpUserAgent", "RuleBuiltInUA/3.0"))
        }

        val fullSpec = engine.parseSource(basePayload.toString())
        // 1. Single-request explicit header (case-insensitive) wins over all layers
        assertEquals(
            "SingleRequestUA/1.0",
            engine.resolveEffectiveUserAgent(
                fullSpec,
                mapOf("user-agent" to "SingleRequestUA/1.0"),
            ),
        )

        // 2. Source independent UA wins over rule built-in & global default
        assertEquals("SourceOverrideUA/2.0", engine.resolveEffectiveUserAgent(fullSpec))

        // 3. Rule built-in httpUserAgent wins over global default when source UA is blank
        basePayload.put("userAgent", "   ")
        basePayload.put("headers", JSONObject())
        val ruleSpec = engine.parseSource(basePayload.toString())
        assertEquals("RuleBuiltInUA/3.0", engine.resolveEffectiveUserAgent(ruleSpec))

        // 3b. Rule built-in header JSON User-Agent also wins over global default
        basePayload.put(
            "rules",
            JSONObject().put("header", """{"user-agent":"RuleHeaderUA/3.5"}"""),
        )
        val ruleHeaderSpec = engine.parseSource(basePayload.toString())
        assertEquals("RuleHeaderUA/3.5", engine.resolveEffectiveUserAgent(ruleHeaderSpec))

        // 4. Global default wins over app built-in when source & rule UA are blank
        basePayload.put("rules", JSONObject().put("httpUserAgent", "  "))
        val globalSpec = engine.parseSource(basePayload.toString())
        assertEquals("GlobalDefaultUA/4.0", engine.resolveEffectiveUserAgent(globalSpec))

        // 5. App built-in default when all upper layers are blank
        basePayload.put("globalDefaultUserAgent", "\t ")
        val appSpec = engine.parseSource(basePayload.toString())
        assertEquals("LuminaAppDefault/1.0", engine.resolveEffectiveUserAgent(appSpec))
    }

    @Test
    fun legacyV141PayloadWithoutUserAgentFieldStillHonorsSourceHeaders() {
        val legacyPayload = JSONObject().apply {
            put("id", "legacy_v141")
            put("name", "Legacy Payload")
            put("baseUrl", baseUrl)
            put("headers", JSONObject().put("User-Agent", "LegacyHeaderUA/1.4.1"))
            put("rules", JSONObject().put("httpUserAgent", "RuleUA/1.0"))
        }

        val spec = engine.parseSource(legacyPayload.toString())
        assertFalse(spec.hasExplicitUserAgentField)
        assertEquals("LegacyHeaderUA/1.4.1", engine.resolveEffectiveUserAgent(spec))
        assertEquals(
            "PerRequestUA/9.0",
            engine.resolveEffectiveUserAgent(spec, mapOf("USER-AGENT" to "PerRequestUA/9.0")),
        )
    }

    @Test
    fun blankSingleRequestUserAgentIsTreatedAsUnsetAndNeverDuplicatesKey() {
        val payload = JSONObject().apply {
            put("id", "dedup")
            put("name", "Dedup")
            put("baseUrl", baseUrl)
            put("userAgent", "SourceUA/2.0")
            put("headers", JSONObject().put("user-agent", "SourceUA/2.0"))
            put("rules", JSONObject())
        }
        val spec = engine.parseSource(payload.toString())

        val withBlankSpecUa = engine.buildMergedRequestHeaders(
            spec,
            mapOf("user-agent" to "   "),
        )
        assertEquals("SourceUA/2.0", withBlankSpecUa["User-Agent"])
        assertEquals(1, withBlankSpecUa.keys.count { it.equals("User-Agent", true) })

        val withExplicitSpecUa = engine.buildMergedRequestHeaders(
            spec,
            mapOf("user-agent" to "OverrideReqUA/8.0"),
        )
        assertEquals("OverrideReqUA/8.0", withExplicitSpecUa["User-Agent"])
        assertEquals(1, withExplicitSpecUa.keys.count { it.equals("User-Agent", true) })
    }

    @Test
    fun liveHttpRequestsRespectLayeredUaAndSingleRequestOverride() {
        fun makeSourceJson(
            userAgent: String = "",
            globalUa: String = "",
            ruleUa: String = "",
            searchUrl: String = "$baseUrl/search?k={{key}}",
        ): String {
            val rules = JSONObject().apply {
                put("searchUrl", searchUrl)
                if (ruleUa.isNotEmpty()) put("httpUserAgent", ruleUa)
                put(
                    "ruleSearch",
                    JSONObject()
                        .put("bookList", ".list .item")
                        .put("name", ".title@text")
                        .put("bookUrl", "a@href"),
                )
                put(
                    "ruleContent",
                    JSONObject().put("imageList", ".pages img@data-src"),
                )
            }
            return JSONObject().apply {
                put("id", "live_http")
                put("name", "Live HTTP")
                put("baseUrl", baseUrl)
                put("userAgent", userAgent)
                put("globalDefaultUserAgent", globalUa)
                put("appDefaultUserAgent", "LuminaRead/1.0 (Test)")
                put("headers", JSONObject())
                put("rules", rules)
            }.toString()
        }

        // Baseline: unconfigured global UA -> app default
        val r1 = engine.search(makeSourceJson(), "test")
        assertEquals(1, r1.size)
        assertEquals("LuminaRead/1.0 (Test)", observedUserAgents.last())

        // Global default applies when source & rule UA are blank
        engine.search(makeSourceJson(globalUa = "GlobalNativeUA/1.4.2"), "test")
        assertEquals("GlobalNativeUA/1.4.2", observedUserAgents.last())

        // Rule httpUserAgent beats global default
        engine.search(
            makeSourceJson(globalUa = "GlobalNativeUA/1.4.2", ruleUa = "RuleNativeUA/1.0"),
            "test",
        )
        assertEquals("RuleNativeUA/1.0", observedUserAgents.last())

        // Single-request searchUrl explicit headers beat source + rule + global
        engine.search(
            makeSourceJson(
                userAgent = "SourceNativeUA/2.0",
                globalUa = "GlobalNativeUA/1.4.2",
                ruleUa = "RuleNativeUA/1.0",
                searchUrl = """$baseUrl/search?k={{key}},{"headers":{"user-agent":"SingleReqNativeUA/9.0"}}""",
            ),
            "test",
        )
        assertEquals("SingleReqNativeUA/9.0", observedUserAgents.last())

        // Blank single-request UA falls back to source UA
        engine.search(
            makeSourceJson(
                userAgent = "SourceNativeUA/2.0",
                searchUrl = """$baseUrl/search?k={{key}},{"headers":{"User-Agent":"   "}}""",
            ),
            "test",
        )
        assertEquals("SourceNativeUA/2.0", observedUserAgents.last())

        // pages() attaches resolved layered UA to returned image headers
        val bundle = engine.pages(
            makeSourceJson(globalUa = "GlobalImageUA/5.0"),
            "$baseUrl/chapter/1",
            """{"title":"测试漫画","bookUrl":"$baseUrl/book/1"}""",
            """{"title":"第1话","url":"$baseUrl/chapter/1"}""",
        )
        assertEquals("GlobalImageUA/5.0", observedUserAgents.last())
        @Suppress("UNCHECKED_CAST")
        val images = bundle["images"] as List<Map<String, Any?>>
        assertEquals(1, images.size)
        @Suppress("UNCHECKED_CAST")
        val imgHeaders = images[0]["headers"] as Map<String, String>
        assertEquals("GlobalImageUA/5.0", imgHeaders["User-Agent"])
        assertTrue(imgHeaders["Referer"]?.contains("/chapter/1") == true)
    }
}
