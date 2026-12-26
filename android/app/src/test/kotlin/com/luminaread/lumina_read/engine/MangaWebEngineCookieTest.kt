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
import java.util.concurrent.atomic.AtomicLong

class MangaWebEngineCookieTest {

    private lateinit var primarySocket: ServerSocket
    private lateinit var foreignSocket: ServerSocket
    private val executor = Executors.newCachedThreadPool()
    private lateinit var primaryBase: String
    private lateinit var foreignBase: String
    private val nowMillis = AtomicLong(System.currentTimeMillis())
    private lateinit var engine: MangaWebEngine

    private val primarySeenCookies = CopyOnWriteArrayList<String>()
    private val foreignSeenCookies = CopyOnWriteArrayList<String>()
    private val foreignSeenAuth = CopyOnWriteArrayList<String>()

    @Before
    fun setUp() {
        primarySeenCookies.clear()
        foreignSeenCookies.clear()
        foreignSeenAuth.clear()
        nowMillis.set(System.currentTimeMillis())
        engine = MangaWebEngine(clock = { nowMillis.get() })

        primarySocket = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        primaryBase = "http://127.0.0.1:${primarySocket.localPort}"

        foreignSocket = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        foreignBase = "http://localhost:${foreignSocket.localPort}"

        startServer(primarySocket) { path, headers ->
            val cookie = headers["cookie"].orEmpty()
            primarySeenCookies.add(cookie)
            when (path) {
                "/login-a" -> HttpReply(
                    status = "302 Found",
                    headers = listOf(
                        "Set-Cookie: sid=alice; Path=/",
                        "Location: /search",
                    ),
                    body = "",
                )
                "/login-b" -> HttpReply(
                    status = "302 Found",
                    headers = listOf(
                        "Set-Cookie: sid=bob; Path=/",
                        "Location: /search",
                    ),
                    body = "",
                )
                "/short-cookie" -> HttpReply(
                    status = "200 OK",
                    headers = listOf("Set-Cookie: temp=ok; Path=/; Max-Age=10"),
                    body = listHtml("ShortCookie"),
                )
                "/logout" -> HttpReply(
                    status = "200 OK",
                    headers = listOf("Set-Cookie: sid=; Path=/; Max-Age=0"),
                    body = listHtml("LoggedOut"),
                )
                "/cross-redir" -> HttpReply(
                    status = "302 Found",
                    headers = listOf("Location: $foreignBase/landing"),
                    body = "",
                )
                "/search" -> HttpReply(
                    status = "200 OK",
                    body = listHtml("COOKIE:$cookie"),
                )
                else -> HttpReply(status = "404 Not Found", body = "not found")
            }
        }

        startServer(foreignSocket) { _, headers ->
            foreignSeenCookies.add(headers["cookie"].orEmpty())
            foreignSeenAuth.add(headers["authorization"].orEmpty())
            HttpReply(status = "200 OK", body = listHtml("FOREIGN_OK"))
        }
    }

    @After
    fun tearDown() {
        try {
            primarySocket.close()
        } catch (_: Throwable) {
        }
        try {
            foreignSocket.close()
        } catch (_: Throwable) {
        }
        executor.shutdownNow()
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

    private fun startServer(
        socket: ServerSocket,
        handler: (path: String, headers: Map<String, String>) -> HttpReply,
    ) {
        executor.execute {
            while (!socket.isClosed) {
                val client = try {
                    socket.accept()
                } catch (_: SocketException) {
                    break
                }
                executor.execute {
                    client.use { s ->
                        val reader = BufferedReader(InputStreamReader(s.getInputStream(), Charsets.UTF_8))
                        val reqLine = reader.readLine() ?: return@use
                        val path = reqLine.split(" ").getOrNull(1)?.substringBefore("?") ?: "/"
                        val headers = LinkedHashMap<String, String>()
                        while (true) {
                            val line = reader.readLine() ?: break
                            if (line.isEmpty()) break
                            val idx = line.indexOf(':')
                            if (idx > 0) {
                                headers[line.substring(0, idx).trim().lowercase()] =
                                    line.substring(idx + 1).trim()
                            }
                        }
                        val reply = handler(path, headers)
                        val bodyBytes = reply.body.toByteArray(Charsets.UTF_8)
                        val sb = StringBuilder()
                        sb.append("HTTP/1.1 ${reply.status}\r\n")
                        sb.append("Content-Type: text/html; charset=utf-8\r\n")
                        for (h in reply.headers) {
                            sb.append("$h\r\n")
                        }
                        sb.append("Content-Length: ${bodyBytes.size}\r\n")
                        sb.append("Connection: close\r\n\r\n")
                        val out = s.getOutputStream()
                        out.write(sb.toString().toByteArray(Charsets.UTF_8))
                        out.write(bodyBytes)
                        out.flush()
                    }
                }
            }
        }
    }

    private fun makeSourceJson(
        id: String,
        searchUrl: String,
        manualCookie: String = "",
        authHeader: String = "",
    ): String {
        val headers = JSONObject()
        if (manualCookie.isNotEmpty()) headers.put("Cookie", manualCookie)
        if (authHeader.isNotEmpty()) headers.put("Authorization", authHeader)
        return JSONObject().apply {
            put("id", id)
            put("name", id)
            put("baseUrl", primaryBase)
            put("userAgent", "")
            put("cookieHeader", manualCookie)
            put("headers", headers)
            put(
                "rules",
                JSONObject().apply {
                    put("searchUrl", searchUrl)
                    put(
                        "ruleSearch",
                        JSONObject()
                            .put("bookList", ".list .item")
                            .put("name", ".title@text")
                            .put("bookUrl", "a@href"),
                    )
                },
            )
        }.toString()
    }

    @Test
    fun isolatesTwoSourcesOnSameDomainAcrossLoginLogoutClearAndRedirects() {
        val srcA = makeSourceJson(
            id = "source_a",
            searchUrl = "$primaryBase/{{key}}",
            manualCookie = "sid=manual_a; pref=1",
            authHeader = "Basic YWxpY2U6cHc=",
        )
        val srcB = makeSourceJson(
            id = "source_b",
            searchUrl = "$primaryBase/{{key}}",
        )

        // 1. Source A logs in via 302 redirect -> server cookie overrides manual sid
        val resA = engine.search(srcA, "login-a")
        val titleA = resA[0]["title"].toString()
        assertTrue(titleA.contains("sid=alice"))
        assertTrue(titleA.contains("pref=1"))
        assertFalse(titleA.contains("manual_a"))

        // 2. Source B logs in on the EXACT same domain -> isolated from Source A
        val resB = engine.search(srcB, "login-b")
        assertEquals("COOKIE:sid=bob", resB[0]["title"])

        // 3. Cross-host redirect (127.0.0.1 -> localhost) leaks ZERO Cookie or Authorization
        val redirRes = engine.search(srcA, "cross-redir")
        assertEquals("FOREIGN_OK", redirRes[0]["title"])
        assertEquals("", foreignSeenCookies.last())
        assertEquals("", foreignSeenAuth.last())

        // 4. Logout on Source A (Max-Age=0) suppresses even manual sid=manual_a
        engine.search(srcA, "logout")
        val afterLogoutA = engine.search(srcA, "search")[0]["title"].toString()
        assertFalse(afterLogoutA.contains("sid="))
        assertTrue(afterLogoutA.contains("pref=1"))
        // Source B remains logged in untouched
        assertEquals("COOKIE:sid=bob", engine.search(srcB, "search")[0]["title"])

        // 5. clearSession(source_a) clears runtime logout tombstone while retaining manual config
        engine.clearSession("source_a")
        val afterClearA = engine.search(srcA, "search")[0]["title"].toString()
        assertTrue(afterClearA.contains("sid=manual_a"))
        assertTrue(afterClearA.contains("pref=1"))
        // Source B is still untouched
        assertEquals("COOKIE:sid=bob", engine.search(srcB, "search")[0]["title"])
    }

    @Test
    fun respectsCookieExpiryAndImageHeadersCrossDomainIsolation() {
        val src = makeSourceJson(
            id = "expiry_src",
            searchUrl = "$primaryBase/{{key}}",
            manualCookie = "manual=1",
            authHeader = "Basic dGVzdDp0ZXN0",
        )
        engine.search(src, "short-cookie")
        val spec = engine.parseSource(src)

        // Before expiry: same-host image gets both runtime and manual cookies without duplicates
        val sameHostHeaders = engine.imageHeaders(
            "$primaryBase/img/1.jpg",
            "$primaryBase/chapter/1",
            spec,
        )
        val sameCookie = sameHostHeaders["Cookie"].orEmpty()
        assertTrue(sameCookie.contains("temp=ok"))
        assertTrue(sameCookie.contains("manual=1"))
        assertEquals(1, sameHostHeaders.keys.count { it.equals("Cookie", true) })
        assertEquals("Basic dGVzdDp0ZXN0", sameHostHeaders["Authorization"])

        // Foreign CDN image gets Referer + UA, but ZERO Cookie & ZERO Authorization
        val cdnHeaders = engine.imageHeaders(
            "https://cdn.other.example/img/1.jpg",
            "$primaryBase/chapter/1",
            spec,
        )
        assertEquals("$primaryBase/chapter/1", cdnHeaders["Referer"])
        assertFalse(cdnHeaders.keys.any { it.equals("Cookie", true) })
        assertFalse(cdnHeaders.keys.any { it.equals("Authorization", true) })

        // Advance clock past Max-Age=10 -> temp cookie expired
        nowMillis.addAndGet(15_000L)
        val afterExpiryHeaders = engine.imageHeaders(
            "$primaryBase/img/1.jpg",
            "$primaryBase/chapter/1",
            spec,
        )
        assertFalse(afterExpiryHeaders["Cookie"].orEmpty().contains("temp=ok"))
        assertTrue(afterExpiryHeaders["Cookie"].orEmpty().contains("manual=1"))
    }
}
