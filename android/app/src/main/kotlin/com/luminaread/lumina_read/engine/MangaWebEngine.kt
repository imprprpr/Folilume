package com.luminaread.lumina_read.engine

import android.util.Base64
import android.util.Log
import okhttp3.Cookie
import okhttp3.CookieJar
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import org.jsoup.Jsoup
import org.jsoup.nodes.Document
import org.jsoup.nodes.Element
import org.jsoup.parser.Parser
import org.jsoup.select.Elements
import java.net.URI
import java.net.URLDecoder
import java.net.URLEncoder
import java.nio.charset.Charset
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

class SourceEngineException(message: String, cause: Throwable? = null) : Exception(message, cause)

class SourceSpec(
    val id: String,
    val name: String,
    val baseUrl: String,
    val headers: Map<String, String>,
    val rules: JSONObject,
    val rateLimit: Boolean,
    val userAgent: String = "",
    val hasExplicitUserAgentField: Boolean = false,
    val globalDefaultUserAgent: String = "",
    val appDefaultUserAgent: String = "",
    val manualCookieHeader: String = "",
)

data class HttpSpec(
    val method: String = "GET",
    val url: String,
    val body: String? = null,
    val headers: Map<String, String> = emptyMap(),
)

class FetchedPage(
    val finalUrl: String,
    val body: String,
    val document: Document,
    val rawBytes: ByteArray,
)

/**
 * 内置网页漫画书源执行引擎。
 *
 * - 规则语法兼容 Legado 常见写法：CSS 选择器、`@css:`、`@js:`、`@json:`、
 *   `tag.` / `class.` / `id.` 简写、`||` / `&&` 组合、`##regex##replace`。
 * - 脚本上下文提供 `org.jsoup.Jsoup`、`Packages.org.jsoup.*`、`Jsoup` 变量，
 *   以及 `java.ajax/post/get/put/base64Encode/...`。
 * - 所有操作在插件的后台线程池中执行，Rhino 指令级超时 15 秒。
 */
class MangaWebEngine(
    private val clock: () -> Long = { System.currentTimeMillis() },
) {

    internal val cookieManager = SourceCookieManager(clock)
    private val variables = ConcurrentHashMap<String, ConcurrentHashMap<String, Any?>>()
    private val rhino = RhinoJsRuntime()
    private val currentTask = ThreadLocal<EngineTaskControl?>()
    private val client: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .writeTimeout(20, TimeUnit.SECONDS)
        .callTimeout(70, TimeUnit.SECONDS)
        .followRedirects(true)
        .followSslRedirects(true)
        .retryOnConnectionFailure(false)
        // Prevent OkHttp's internal RetryAndFollowUpInterceptor from silently
        // doubling 503 + Retry-After: 0 attempts (including on POST); our
        // explicit bounded retry loop below is the single source of truth.
        .addNetworkInterceptor { chain ->
            val res = chain.proceed(chain.request())
            if (res.code == 503) {
                val retryAfter = res.header("Retry-After")
                if (retryAfter != null) {
                    return@addNetworkInterceptor res.newBuilder()
                        .removeHeader("Retry-After")
                        .header("X-Lumina-Retry-After", retryAfter)
                        .build()
                }
            }
            res
        }
        .build()

    private fun <T> withTaskControl(control: EngineTaskControl?, block: () -> T): T {
        val previous = currentTask.get()
        if (control != null) currentTask.set(control)
        return try {
            control?.checkActive()
            block()
        } finally {
            if (previous == null) currentTask.remove() else currentTask.set(previous)
        }
    }

    internal fun sleepForScript(ms: Long) {
        val bounded = ms.coerceIn(0L, 5_000L)
        val control = currentTask.get()
        if (control != null) {
            control.sleepCancellable(bounded)
        } else {
            try {
                Thread.sleep(bounded)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
    }

    // ---------------------------------------------------------------------
    // Public engine operations
    // ---------------------------------------------------------------------

    fun search(
        sourceJson: String,
        query: String,
        taskControl: EngineTaskControl? = null,
    ): List<Map<String, Any?>> = withTaskControl(taskControl) {
        val source = parseSource(sourceJson)
        val rules = source.rules
        val page = fetch(buildSearchRequest(source, query), source)
        val ruleSearch = rules.obj("ruleSearch") ?: JSONObject()
        val listRule = ruleSearch.str("bookList")
        if (listRule.isBlank()) {
            throw SourceEngineException("书源缺少 ruleSearch.bookList 列表规则")
        }
        val evaluator = RuleEvaluator(this, source, key = query, rawBody = page.body)
        val items = evaluator.evaluateItems(listRule, rootForPage(page), page.finalUrl)
        val results = ArrayList<Map<String, Any?>>()
        val seen = HashSet<String>()

        for (item in items) {
            currentTask.get()?.checkActive()
            val title = evaluator.evaluateString(
                ruleSearch.str("name"),
                item,
                page.finalUrl,
                fallback = evaluator.textOf(item).take(120),
            )
            if (title.isBlank()) continue
            val bookUrlRaw = evaluator.evaluateString(ruleSearch.str("bookUrl"), item, page.finalUrl)
            val bookUrl = resolveUrl(page.finalUrl, bookUrlRaw.ifBlank { evaluator.linkOf(item) })
            if (bookUrl.isBlank()) continue
            if (!seen.add(bookUrl)) continue

            val author = evaluator.evaluateString(ruleSearch.str("author"), item, page.finalUrl)
            val coverUrl = evaluator.evaluateString(ruleSearch.str("coverUrl"), item, page.finalUrl)
            val intro = evaluator.evaluateString(ruleSearch.str("intro"), item, page.finalUrl)
            val latest = evaluator.evaluateString(ruleSearch.str("lastChapter"), item, page.finalUrl)
            val kind = evaluator.evaluateString(ruleSearch.str("kind"), item, page.finalUrl)

            results.add(
                linkedMapOf<String, Any?>(
                    "title" to title,
                    "author" to author.ifBlank { "未知作者" },
                    "coverUrl" to resolveUrl(page.finalUrl, coverUrl).ifBlank { null },
                    "bookUrl" to bookUrl,
                    "intro" to intro,
                    "latestChapter" to latest,
                    "kind" to kind,
                ),
            )
            if (results.size >= 200) break
        }
        results
    }

    fun explore(
        sourceJson: String,
        taskControl: EngineTaskControl? = null,
    ): List<Map<String, Any?>> = withTaskControl(taskControl) {
        val source = parseSource(sourceJson)
        val rules = source.rules
        val exploreRule = rules.obj("ruleExplore")?.takeIf { it.str("bookList").isNotBlank() }
        val searchRule = rules.obj("ruleSearch")?.takeIf { it.str("bookList").isNotBlank() }
        if (exploreRule == null && searchRule == null) {
            throw SourceEngineException("书源缺少 ruleExplore.bookList 或 ruleSearch.bookList 列表规则")
        }
        val page = fetch(buildExploreRequest(source), source)
        val rule = exploreRule ?: searchRule ?: return@withTaskControl emptyList()
        try {
            readBookList(source, page, rule, "")
        } catch (e: SourceCancelledException) {
            throw e
        } catch (_: Throwable) {
            emptyList()
        }
    }

    private fun readBookList(
        source: SourceSpec,
        page: FetchedPage,
        rule: JSONObject,
        key: String,
    ): List<Map<String, Any?>> {
        val listRule = rule.str("bookList")
        val evaluator = RuleEvaluator(this, source, key = key, rawBody = page.body)
        val items = evaluator.evaluateItems(listRule, rootForPage(page), page.finalUrl)
        val results = ArrayList<Map<String, Any?>>()
        val seen = HashSet<String>()

        for (item in items) {
            val title = evaluator.evaluateString(
                rule.str("name"),
                item,
                page.finalUrl,
                fallback = evaluator.textOf(item).take(120),
            )
            if (title.isBlank()) continue
            val bookUrlRaw = evaluator.evaluateString(rule.str("bookUrl"), item, page.finalUrl)
            val bookUrl = resolveUrl(page.finalUrl, bookUrlRaw.ifBlank { evaluator.linkOf(item) })
            if (bookUrl.isBlank()) continue
            if (!seen.add(bookUrl)) continue

            val author = evaluator.evaluateString(rule.str("author"), item, page.finalUrl)
            val coverUrl = evaluator.evaluateString(rule.str("coverUrl"), item, page.finalUrl)
            val intro = evaluator.evaluateString(rule.str("intro"), item, page.finalUrl)
            val latest = evaluator.evaluateString(rule.str("lastChapter"), item, page.finalUrl)
            val kind = evaluator.evaluateString(rule.str("kind"), item, page.finalUrl)

            results.add(
                linkedMapOf<String, Any?>(
                    "title" to title,
                    "author" to author.ifBlank { "未知作者" },
                    "coverUrl" to resolveUrl(page.finalUrl, coverUrl).ifBlank { null },
                    "bookUrl" to bookUrl,
                    "intro" to intro,
                    "latestChapter" to latest,
                    "kind" to kind,
                ),
            )
            if (results.size >= 500) break
        }
        return results
    }

    fun bookInfo(
        sourceJson: String,
        bookUrl: String,
        taskControl: EngineTaskControl? = null,
    ): Map<String, Any?> = withTaskControl(taskControl) {
        val source = parseSource(sourceJson)
        val rules = source.rules
        val page = fetch(HttpSpec(url = bookUrl), source)
        val rule = rules.obj("ruleBookInfo") ?: JSONObject()
        val bookContext = linkedMapOf<String, Any?>(
            "bookUrl" to bookUrl,
            "url" to bookUrl,
        )
        val evaluator = RuleEvaluator(this, source, book = bookContext, rawBody = page.body)
        val root = rootForPage(page)
        val title = evaluator.evaluateString(
            rule.str("name"),
            root,
            page.finalUrl,
            fallback = page.document.title().trim(),
        )
        val author = evaluator.evaluateString(rule.str("author"), root, page.finalUrl)
        val cover = evaluator.evaluateString(rule.str("coverUrl"), root, page.finalUrl)
        val intro = evaluator.evaluateString(rule.str("intro"), root, page.finalUrl)
        val kind = evaluator.evaluateString(rule.str("kind"), root, page.finalUrl)
        val tocRaw = evaluator.evaluateString(rule.str("tocUrl"), root, page.finalUrl)
        val tocUrl = resolveUrl(page.finalUrl, tocRaw).ifBlank { page.finalUrl }
        linkedMapOf<String, Any?>(
            "title" to title,
            "author" to author.ifBlank { "未知作者" },
            "coverUrl" to resolveUrl(page.finalUrl, cover).ifBlank { null },
            "intro" to intro,
            "kind" to kind,
            "tocUrl" to tocUrl,
            "bookUrl" to bookUrl,
        )
    }

    fun chapters(
        sourceJson: String,
        bookUrl: String,
        bookJson: String,
        taskControl: EngineTaskControl? = null,
    ): List<Map<String, Any?>> =
        chaptersDetailed(sourceJson, bookUrl, bookJson, taskControl).chapters

    data class ChapterListResult(
        val chapters: List<Map<String, Any?>>,
        val completeness: String,
        val errorMessage: String? = null,
    ) {
        fun toMap(): Map<String, Any?> = mapOf(
            "chapters" to chapters,
            "completeness" to completeness,
            "errorMessage" to errorMessage,
        )
    }

    fun chaptersDetailed(
        sourceJson: String,
        bookUrl: String,
        bookJson: String,
        taskControl: EngineTaskControl? = null,
    ): ChapterListResult = withTaskControl(taskControl) {
        val source = parseSource(sourceJson)
        val rules = source.rules
        val book = parseJsonObject(bookJson)
        var tocUrl = book.str("tocUrl")
        if (tocUrl.isBlank()) {
            tocUrl = bookInfo(sourceJson, bookUrl, taskControl)["tocUrl"]?.toString() ?: bookUrl
        }
        val ruleToc = rules.obj("ruleToc") ?: JSONObject()
        val listRule = ruleToc.str("chapterList")
        if (listRule.isBlank()) {
            throw SourceEngineException("书源缺少 ruleToc.chapterList 章节列表规则")
        }
        val bookContext = LinkedHashMap<String, Any?>()
        bookContext.putAll(jsonToMap(book))
        bookContext["bookUrl"] = bookUrl
        bookContext["url"] = bookUrl
        if (!bookContext.containsKey("title")) {
            bookContext["title"] = book.str("name")
        }
        val nextRule = ruleToc.str("nextTocUrl").ifBlank { ruleToc.str("nextUrl") }
        val chapters = ArrayList<Map<String, Any?>>()
        val seen = HashSet<String>()
        val visited = HashSet<String>()
        val redirects = HashSet<String>()
        fun partial(reason: String) = ChapterListResult(chapters, "partial", reason)

        var currentUrl = normalizeUrl(tocUrl).substringBefore('#')
        for (pageNumber in 1..30) {
            val control = currentTask.get()
            if (control?.isCancelled() == true) {
                throw SourceCancelledException("任务已取消")
            }
            if (pageNumber > 1 && control != null && control.remainingMs() <= 0L) {
                return@withTaskControl partial("第 ${pageNumber} 页目录请求超时")
            }
            control?.checkActive()
            if (!visited.add(currentUrl)) {
                return@withTaskControl partial("目录分页重复，无法确认末页")
            }
            val page = try {
                fetch(HttpSpec(url = currentUrl), source)
            } catch (e: SourceEngineException) {
                if (currentTask.get()?.isCancelled() == true) {
                    throw SourceCancelledException("任务已取消")
                }
                if (pageNumber == 1) throw e
                return@withTaskControl partial("第 ${pageNumber} 页目录请求失败")
            }
            if (!redirects.add(page.finalUrl)) {
                return@withTaskControl partial("分页重定向重复，无法确认末页")
            }
            val evaluator = RuleEvaluator(this, source, pageNumber = pageNumber,
                book = bookContext, rawBody = page.body)
            val root = rootForPage(page)
            val items = evaluator.evaluateItems(listRule, root, page.finalUrl)
            val previousSize = chapters.size
            for (item in items) {
                currentTask.get()?.checkActive()
                val title = evaluator.evaluateString(
                    ruleToc.str("chapterName"),
                    item,
                    page.finalUrl,
                    fallback = evaluator.textOf(item),
                )
                if (title.isBlank()) continue
                val rawUrl = evaluator.evaluateString(ruleToc.str("chapterUrl"), item, page.finalUrl)
                val url = resolveUrl(page.finalUrl, rawUrl.ifBlank { evaluator.linkOf(item) })
                if (url.isBlank() || url.startsWith("javascript", ignoreCase = true)) continue
                if (!seen.add(url)) continue
                chapters.add(linkedMapOf("title" to title, "url" to url))
            }
            if (nextRule.isBlank()) {
                return@withTaskControl ChapterListResult(chapters, "unknown")
            }
            if (chapters.size == previousSize) {
                return@withTaskControl partial("第 ${pageNumber} 页目录为空或与前页重复")
            }
            val nextRaw = evaluator.evaluateString(nextRule, root, page.finalUrl)
            if (nextRaw.isBlank()) {
                return@withTaskControl ChapterListResult(chapters, "confirmed_complete")
            }
            val nextUrl = resolveUrl(page.finalUrl, nextRaw).substringBefore('#')
            if (!isAbsoluteHttp(nextUrl)) {
                return@withTaskControl partial("目录分页链接无效")
            }
            currentUrl = nextUrl
        }
        partial("目录分页达到 30 页上限，无法确认末页")
    }

    fun pages(
        sourceJson: String,
        chapterUrl: String,
        bookJson: String,
        chapterJson: String,
        taskControl: EngineTaskControl? = null,
    ): Map<String, Any?> = withTaskControl(taskControl) {
        val source = parseSource(sourceJson)
        val rules = source.rules
        val book = parseJsonObject(bookJson)
        val chapter = parseJsonObject(chapterJson)
        val ruleContent = rules.obj("ruleContent") ?: JSONObject()
        val imageRule = ruleContent.str("imageList").ifBlank { ruleContent.str("content") }
        if (imageRule.isBlank()) {
            throw SourceEngineException("书源缺少 ruleContent.imageList 或 ruleContent.content 图片规则")
        }
        val nextRule = ruleContent.str("nextContentUrl")

        val bookContext = LinkedHashMap<String, Any?>()
        bookContext.putAll(jsonToMap(book))
        val bookUrl = book.str("bookUrl").ifBlank { book.str("url") }
        bookContext["bookUrl"] = bookUrl
        bookContext["url"] = bookUrl

        val chapterContext = LinkedHashMap<String, Any?>()
        chapterContext.putAll(jsonToMap(chapter))
        chapterContext["url"] = chapterUrl
        chapterContext["chapterUrl"] = chapterUrl
        if (!chapterContext.containsKey("title")) {
            chapterContext["title"] = chapter.str("title")
        }

        val images = ArrayList<Map<String, Any?>>()
        val seenImages = HashSet<String>()
        val visitedPages = HashSet<String>()
        var currentUrl = normalizeUrl(chapterUrl)
        var pageIndex = 1

        while (pageIndex <= 30 && visitedPages.add(currentUrl)) {
            currentTask.get()?.checkActive()
            val page = fetch(HttpSpec(url = currentUrl), source)
            val evaluator = RuleEvaluator(
                this,
                source,
                pageNumber = pageIndex,
                book = bookContext,
                chapter = chapterContext,
                rawBody = page.body,
            )
            val root = rootForPage(page)
            val imageUrls = evaluator.extractImages(imageRule, root, page.finalUrl)
            for (raw in imageUrls) {
                val resolved = resolveUrl(page.finalUrl, raw)
                if (resolved.isBlank()) continue
                if (seenImages.add(resolved)) {
                    images.add(
                        linkedMapOf(
                            "url" to resolved,
                            "headers" to imageHeaders(resolved, page.finalUrl, source),
                        ),
                    )
                }
            }
            if (nextRule.isBlank()) break
            val nextRaw = evaluator.evaluateString(nextRule, root, page.finalUrl)
            val nextUrl = resolveUrl(page.finalUrl, nextRaw)
            if (nextUrl.isBlank() || nextUrl == currentUrl) break
            currentUrl = nextUrl
            pageIndex += 1
        }

        linkedMapOf(
            "chapterTitle" to chapter.str("title"),
            "images" to images,
        )
    }

    // ---------------------------------------------------------------------
    // HTTP / cookies / charset
    // ---------------------------------------------------------------------

    fun fetchTextForScript(url: String, source: SourceSpec, headers: Map<String, String>): String {
        return fetch(HttpSpec(url = url, headers = headers), source).body
    }

    fun postTextForScript(
        url: String,
        body: String,
        source: SourceSpec,
        headers: Map<String, String>,
    ): String {
        val merged = LinkedHashMap<String, String>()
        merged.putAll(headers)
        if (merged.keys.none { it.equals("Content-Type", true) }) {
            merged["Content-Type"] = if (isJsonBody(merged, body)) {
                "application/json; charset=utf-8"
            } else {
                "application/x-www-form-urlencoded; charset=utf-8"
            }
        }
        return fetch(HttpSpec(method = "POST", url = url, body = body, headers = merged), source).body
    }

    fun getCookie(source: SourceSpec, url: String): String {
        val httpUrl = normalizeUrl(url).toHttpUrlOrNull() ?: return ""
        return cookieManager.cookieHeaderFor(source, httpUrl)
    }

    fun setCookie(source: SourceSpec, url: String, cookie: String) {
        val httpUrl = normalizeUrl(url).toHttpUrlOrNull() ?: return
        cookieManager.setScriptCookie(source.id, httpUrl, cookie)
    }

    /** Clears runtime server & script session cookies for [sourceId]. */
    fun clearSession(sourceId: String) {
        cookieManager.clearSession(sourceId)
    }

    fun executeJs(code: String, bindings: Map<String, Any?>, bridge: JsBridge): Any? {
        return rhino.execute(code, bindings, bridge, taskControl = currentTask.get())
    }

    fun getVariable(sourceId: String, key: String): Any? = variables[sourceId]?.get(key)

    fun putVariable(sourceId: String, key: String, value: Any?) {
        val map = variables.getOrPut(sourceId) { ConcurrentHashMap() }
        if (value == null) map.remove(key) else map[key] = value
    }

    /**
     * Resolves the effective User-Agent following the locked N1/N2 5-layer precedence:
     * 1. Single-request explicit header (`specHeaders['User-Agent']`, case-insensitive)
     * 2. Source independent UA (`source.userAgent`, or `source.headers['User-Agent']` for v1.4.1 legacy payloads)
     * 3. Rule built-in UA (`rules['httpUserAgent']` or `rules['header'/'headers']['User-Agent']`)
     * 4. User global default UA (`source.globalDefaultUserAgent`)
     * 5. App built-in default UA (`source.appDefaultUserAgent`, then native [DEFAULT_UA])
     *
     * Blank or whitespace-only values at any layer are treated as unset.
     */
    internal fun resolveEffectiveUserAgent(
        source: SourceSpec,
        specHeaders: Map<String, String> = emptyMap(),
    ): String {
        findHeaderIgnoreCase(specHeaders, "User-Agent")?.let { return it }

        if (source.hasExplicitUserAgentField) {
            if (source.userAgent.isNotBlank()) return source.userAgent
        } else {
            findHeaderIgnoreCase(source.headers, "User-Agent")?.let { return it }
        }

        extractRuleUserAgent(source.rules)?.let { return it }

        if (source.globalDefaultUserAgent.isNotBlank()) {
            return source.globalDefaultUserAgent
        }

        findHeaderIgnoreCase(source.headers, "User-Agent")?.let { return it }
        if (source.appDefaultUserAgent.isNotBlank()) {
            return source.appDefaultUserAgent
        }
        return DEFAULT_UA
    }

    internal fun buildMergedRequestHeaders(
        source: SourceSpec,
        specHeaders: Map<String, String> = emptyMap(),
    ): Map<String, String> {
        val mergedHeaders = LinkedHashMap<String, String>()
        for ((name, value) in source.headers) {
            if (name.equals("User-Agent", true)) continue
            putHeaderIgnoreCase(mergedHeaders, name, value)
        }
        for ((name, value) in specHeaders) {
            if (name.equals("User-Agent", true)) continue
            putHeaderIgnoreCase(mergedHeaders, name, value)
        }
        mergedHeaders["User-Agent"] = resolveEffectiveUserAgent(source, specHeaders)
        if (mergedHeaders.keys.none { it.equals("Accept-Language", true) }) {
            mergedHeaders["Accept-Language"] = "zh-CN,zh;q=0.9,en;q=0.7"
        }
        if (mergedHeaders.keys.none { it.equals("Referer", true) } && source.baseUrl.isNotBlank()) {
            mergedHeaders["Referer"] = source.baseUrl
        }
        return mergedHeaders
    }

    private fun fetch(spec: HttpSpec, source: SourceSpec): FetchedPage {
        val control = currentTask.get()
        control?.checkActive()
        if (source.rateLimit) {
            if (control != null) {
                control.sleepCancellable(250L)
            } else {
                try {
                    Thread.sleep(250)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                }
            }
        }
        val resolvedUrl = if (isAbsoluteHttp(spec.url)) spec.url else resolveUrl(source.baseUrl, spec.url)
        val httpUrl = normalizeUrl(resolvedUrl).toHttpUrlOrNull()
            ?: throw SourceEngineException("无效的 URL：$resolvedUrl")
        val baseHttpUrl = normalizeUrl(source.baseUrl).toHttpUrlOrNull()
        val sameOriginHost = baseHttpUrl != null &&
            baseHttpUrl.host.equals(httpUrl.host, ignoreCase = true)

        val mergedHeaders = buildMergedRequestHeaders(source, spec.headers)
        val explicitSpecCookie = findHeaderIgnoreCase(spec.headers, "Cookie")
        val explicitSpecAuth = findHeaderIgnoreCase(spec.headers, "Authorization")

        val builder = Request.Builder().url(httpUrl)
        for ((name, value) in mergedHeaders) {
            if (name.isBlank() || value.isBlank()) continue
            if (name.equals("Content-Length", true) ||
                name.equals("Host", true) ||
                name.equals("Connection", true)
            ) {
                continue
            }
            if (name.equals("Cookie", true) && explicitSpecCookie == null) {
                continue
            }
            if (name.equals("Authorization", true) &&
                explicitSpecAuth == null &&
                !sameOriginHost
            ) {
                continue
            }
            try {
                builder.header(name, value)
            } catch (_: Throwable) {
                // Ignore illegal header names/values and keep fetching.
            }
        }

        val method = spec.method.trim().uppercase().ifBlank { "GET" }
        if (method == "POST" || method == "PUT" || method == "PATCH") {
            val bodyText = spec.body ?: ""
            val contentType = mergedHeaders.entries
                .firstOrNull { it.key.equals("Content-Type", true) }
                ?.value
                ?: if (isJsonBody(mergedHeaders, bodyText)) {
                    "application/json; charset=utf-8"
                } else {
                    "application/x-www-form-urlencoded; charset=utf-8"
                }
            val requestBody = bodyText.toRequestBody(contentType.toMediaTypeOrNull())
            when (method) {
                "PUT" -> builder.put(requestBody)
                "PATCH" -> builder.patch(requestBody)
                else -> builder.post(requestBody)
            }
        } else if (method == "GET") {
            builder.get()
        } else {
            builder.method(method, null)
        }

        val request = builder.build()
        val allowRetry = method == "GET"
        val maxRetries = 2

        for (attempt in 0..maxRetries) {
            control?.checkActive()
            val remainingMs = control?.remainingMs()?.coerceAtLeast(300L)
            val clientBuilder = client.newBuilder()
                .cookieJar(cookieManager.jarFor(source))
            if (remainingMs != null) {
                clientBuilder
                    .callTimeout(remainingMs, TimeUnit.MILLISECONDS)
                    .readTimeout(minOf(30_000L, remainingMs), TimeUnit.MILLISECONDS)
                    .connectTimeout(minOf(20_000L, remainingMs), TimeUnit.MILLISECONDS)
            }
            val call = clientBuilder.build().newCall(request)
            control?.attachCall(call)
            try {
                call.execute().use { response ->
                    val bodyBytes = response.body?.bytes() ?: ByteArray(0)
                    val finalUrl = response.request.url.toString()
                    if (!response.isSuccessful) {
                        val retryable = allowRetry &&
                            attempt < maxRetries &&
                            (response.code == 429 || response.code == 502 ||
                                response.code == 503 || response.code == 504)
                        if (retryable) {
                            val retryAfterMs = parseRetryAfterMs(
                                response.header("X-Lumina-Retry-After")
                                    ?: response.header("Retry-After"),
                            )
                            val backoff = computeNativeBackoffMs(attempt, retryAfterMs, control)
                            if (backoff != null) {
                                sleepBeforeRetry(backoff, control)
                                continue
                            }
                        }
                        val snippet = try {
                            String(bodyBytes, Charsets.UTF_8).replace(Regex("\\s+"), " ").take(120)
                        } catch (_: Throwable) {
                            ""
                        }
                        throw SourceEngineException("HTTP ${response.code} ${response.message}：$finalUrl $snippet")
                    }
                    val declaredCharset = parseCharsetFromContentType(response.header("Content-Type") ?: "")
                    val bodyText = decodeBody(bodyBytes, declaredCharset)
                    val document = try {
                        Jsoup.parse(bodyText, finalUrl)
                    } catch (e: Throwable) {
                        throw SourceEngineException("HTML 解析失败：$finalUrl", e)
                    }
                    return FetchedPage(finalUrl, bodyText, document, bodyBytes)
                }
            } catch (e: SourceCancelledException) {
                throw e
            } catch (e: SourceEngineException) {
                throw e
            } catch (e: java.io.IOException) {
                if (control?.isCancelled() == true) {
                    throw SourceCancelledException("任务已取消")
                }
                if (allowRetry && attempt < maxRetries) {
                    val backoff = computeNativeBackoffMs(attempt, null, control)
                    if (backoff != null) {
                        sleepBeforeRetry(backoff, control)
                        continue
                    }
                }
                throw SourceEngineException("网络请求失败：${e.message ?: e.javaClass.simpleName}", e)
            } finally {
                control?.attachCall(null)
            }
        }
        throw SourceEngineException("网络请求重试已达上限")
    }

    private fun parseRetryAfterMs(raw: String?): Long? {
        val text = raw?.trim().orEmpty()
        if (text.isEmpty()) return null
        val secs = text.toLongOrNull() ?: return null
        return (secs.coerceIn(0L, 60L)) * 1_000L
    }

    private fun computeNativeBackoffMs(
        attempt: Int,
        retryAfterMs: Long?,
        control: EngineTaskControl?,
    ): Long? {
        if (control?.isCancelled() == true) return null
        val base = retryAfterMs ?: (350L * (1 shl attempt.coerceIn(0, 3)))
        var delay = base.coerceIn(50L, 2_000L)
        if (control != null) {
            val budget = control.remainingMs() - 400L
            if (budget <= 0L) return null
            delay = minOf(delay, budget)
        }
        return delay
    }

    private fun sleepBeforeRetry(delayMs: Long, control: EngineTaskControl?) {
        if (control != null) {
            control.sleepCancellable(delayMs)
        } else {
            try {
                Thread.sleep(delayMs)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
    }

    internal fun imageHeaders(
        imageUrl: String,
        referer: String,
        source: SourceSpec,
    ): Map<String, String> {
        val httpUrl = normalizeUrl(imageUrl).toHttpUrlOrNull()
        val baseHttpUrl = normalizeUrl(source.baseUrl).toHttpUrlOrNull()
        val sameOriginHost = httpUrl != null &&
            baseHttpUrl != null &&
            baseHttpUrl.host.equals(httpUrl.host, ignoreCase = true)

        val headers = LinkedHashMap<String, String>()
        for ((name, value) in source.headers) {
            if (name.equals("Content-Type", true) ||
                name.equals("Content-Length", true) ||
                name.equals("User-Agent", true) ||
                name.equals("Cookie", true)
            ) {
                continue
            }
            if (name.equals("Authorization", true) && !sameOriginHost) {
                continue
            }
            putHeaderIgnoreCase(headers, name, value)
        }
        headers["User-Agent"] = resolveEffectiveUserAgent(source)
        putHeaderIgnoreCase(headers, "Referer", referer)
        putHeaderIgnoreCase(headers, "Accept", "image/avif,image/webp,image/apng,image/*,*/*;q=0.8")

        if (httpUrl != null) {
            val matchedCookies = cookieManager.cookieHeaderFor(source, httpUrl)
            if (matchedCookies.isNotBlank()) {
                putHeaderIgnoreCase(headers, "Cookie", matchedCookies)
            }
        }
        return headers
    }

    private fun parseCharsetFromContentType(value: String): Charset? {
        val match = CHARSET_REGEX.find(value) ?: return null
        return try {
            Charset.forName(match.groupValues[1])
        } catch (_: Throwable) {
            null
        }
    }

    private fun decodeBody(bytes: ByteArray, declared: Charset?): String {
        if (declared != null) return String(bytes, declared)
        if (bytes.size >= 3 &&
            bytes[0] == 0xEF.toByte() &&
            bytes[1] == 0xBB.toByte() &&
            bytes[2] == 0xBF.toByte()
        ) {
            return String(bytes, 3, bytes.size - 3, Charsets.UTF_8)
        }
        if (bytes.size >= 2 && bytes[0] == 0xFF.toByte() && bytes[1] == 0xFE.toByte()) {
            return String(bytes, 2, bytes.size - 2, Charsets.UTF_16LE)
        }
        if (bytes.size >= 2 && bytes[0] == 0xFE.toByte() && bytes[1] == 0xFF.toByte()) {
            return String(bytes, 2, bytes.size - 2, Charsets.UTF_16BE)
        }
        val head = String(bytes, 0, minOf(bytes.size, 4096), Charsets.ISO_8859_1)
        val match = CHARSET_REGEX.find(head)
        if (match != null) {
            try {
                return String(bytes, Charset.forName(match.groupValues[1]))
            } catch (_: Throwable) {
                // fall through to UTF-8
            }
        }
        return String(bytes, Charsets.UTF_8)
    }

    // ---------------------------------------------------------------------
    // Source parsing / search url building
    // ---------------------------------------------------------------------

    internal fun parseSource(sourceJson: String): SourceSpec {
        val root = try {
            JSONObject(sourceJson)
        } catch (e: Throwable) {
            throw SourceEngineException("书源配置不是有效 JSON", e)
        }
        val rules = root.optJSONObject("rules") ?: JSONObject()
        val headers = LinkedHashMap<String, String>()
        val headersObj = root.optJSONObject("headers")
        if (headersObj != null) {
            val keys = headersObj.keys()
            while (keys.hasNext()) {
                val key = keys.next()
                if (!headersObj.isNull(key)) {
                    headers[key] = headersObj.opt(key)?.toString() ?: ""
                }
            }
        }
        val id = root.str("id").ifBlank {
            "source_" + (root.str("baseUrl") + root.str("name")).hashCode()
        }
        val baseUrl = root.str("baseUrl").ifBlank { rules.str("bookSourceUrl") }
        if (baseUrl.isBlank()) {
            throw SourceEngineException("书源缺少 baseUrl / bookSourceUrl")
        }
        val name = root.str("name").ifBlank { rules.str("bookSourceName", "未命名书源") }
        val rateLimit = root.has("rateLimit") && !root.isNull("rateLimit") &&
            root.optBoolean("rateLimit", false)
        val hasExplicitUserAgentField = root.has("userAgent")
        val userAgent = root.str("userAgent").trim()
        val globalDefaultUserAgent = root.str("globalDefaultUserAgent").trim()
        val appDefaultUserAgent = root.str("appDefaultUserAgent").trim()
        val manualCookieHeader = root.str("cookieHeader").trim().ifBlank {
            findHeaderIgnoreCase(headers, "Cookie").orEmpty()
        }
        return SourceSpec(
            id = id,
            name = name,
            baseUrl = baseUrl,
            headers = headers,
            rules = rules,
            rateLimit = rateLimit,
            userAgent = userAgent,
            hasExplicitUserAgentField = hasExplicitUserAgentField,
            globalDefaultUserAgent = globalDefaultUserAgent,
            appDefaultUserAgent = appDefaultUserAgent,
            manualCookieHeader = manualCookieHeader,
        )
    }

    private fun buildExploreRequest(source: SourceSpec): HttpSpec {
        val raw = source.rules.str("exploreUrl")
            .replace("<js>", "@js:", ignoreCase = true)
            .replace("</js>", "", ignoreCase = true)
            .trim()
        if (raw.isBlank()) return HttpSpec(url = source.baseUrl)
        val jsIndex = jsMarkerIndex(raw)
        if (jsIndex >= 0) {
            val code = raw.substring(jsIndex + 4)
            val evaluator = RuleEvaluator(this, source, key = "", pageNumber = 1)
            val rawValue = evaluator.runJsRaw(code, null, source.baseUrl)
            val spec = specFromJsValue(rawValue)
            if (spec != null) {
                val url = replacePlaceholders(spec.url, "", 1, encodeForUrl = false)
                return HttpSpec(
                    method = spec.method,
                    url = if (isAbsoluteHttp(url)) url else resolveUrl(source.baseUrl, url),
                    body = spec.body,
                    headers = spec.headers,
                )
            }
        }
        val spec = parseUrlSpec(raw)
        val url = replacePlaceholders(spec.url, "", 1, encodeForUrl = false)
        return HttpSpec(
            method = spec.method,
            url = if (isAbsoluteHttp(url)) url else resolveUrl(source.baseUrl, url),
            body = spec.body,
            headers = spec.headers,
        )
    }

    private fun buildSearchRequest(source: SourceSpec, query: String): HttpSpec {
        val rules = source.rules
        val rawSearch = rules.str("searchUrl").ifBlank { rules.str("searchUrlTemplate") }.trim()
        if (query.isBlank() || rawSearch.isBlank()) {
            return HttpSpec(url = source.baseUrl)
        }

        val jsIndex = jsMarkerIndex(rawSearch)
        if (jsIndex >= 0) {
            val code = rawSearch.substring(jsIndex + 4)
            val evaluator = RuleEvaluator(this, source, key = query, pageNumber = 1)
            val raw = evaluator.runJsRaw(code, null, source.baseUrl)
            val spec = specFromJsValue(raw) ?: return HttpSpec(url = source.baseUrl)
            val url = replacePlaceholders(spec.url, query, 1, encodeForUrl = true)
            val body = spec.body?.let {
                replacePlaceholders(it, query, 1, encodeForUrl = !isJsonBody(spec.headers, it))
            }
            val headers = spec.headers.mapValues { (_, value) ->
                replacePlaceholders(value, query, 1, encodeForUrl = true)
            }
            return HttpSpec(
                method = spec.method,
                url = if (isAbsoluteHttp(url)) url else resolveUrl(source.baseUrl, url),
                body = body,
                headers = headers,
            )
        }

        val spec = parseUrlSpec(rawSearch)
        val url = replacePlaceholders(spec.url, query, 1, encodeForUrl = true)
        val body = spec.body?.let {
            replacePlaceholders(it, query, 1, encodeForUrl = !isJsonBody(spec.headers, it))
        }
        val headers = spec.headers.mapValues { (_, value) ->
            replacePlaceholders(value, query, 1, encodeForUrl = true)
        }
        return HttpSpec(
            method = spec.method,
            url = if (isAbsoluteHttp(url)) url else resolveUrl(source.baseUrl, url),
            body = body,
            headers = headers,
        )
    }

    private fun parseUrlSpec(raw: String): HttpSpec {
        val text = raw.trim()
        if (text.startsWith("{")) {
            try {
                return specFromJson(JSONObject(text))
            } catch (_: Throwable) {
                // treat as plain url below
            }
        }
        val marker = text.lastIndexOf(",{")
        if (marker > 0) {
            val options = text.substring(marker + 1).trim()
            try {
                val obj = JSONObject(options)
                return specFromJson(obj, fallbackUrl = text.substring(0, marker).trim())
            } catch (_: Throwable) {
                // treat as plain url below
            }
        }
        return HttpSpec(url = text)
    }

    private fun specFromJson(obj: JSONObject, fallbackUrl: String = ""): HttpSpec {
        val url = obj.str("url").ifBlank { fallbackUrl }
        val method = obj.str("method", "GET").uppercase().ifBlank { "GET" }
        val body = if (obj.has("body") && !obj.isNull("body")) obj.opt("body")?.toString() else null
        val headers = jsonHeaders(obj.optJSONObject("headers"))
        return HttpSpec(method = method, url = url, body = body, headers = headers)
    }

    private fun specFromJsValue(raw: Any?): HttpSpec? {
        return when (raw) {
            null -> null
            is Map<*, *> -> {
                val url = raw["url"]?.toString() ?: raw["URL"]?.toString() ?: ""
                val method = raw["method"]?.toString()?.uppercase() ?: "GET"
                val body = raw["body"]?.toString()
                val headers = when (val headerValue = raw["headers"]) {
                    is Map<*, *> -> headerValue.entries.associate {
                        it.key.toString() to (it.value?.toString() ?: "")
                    }
                    is String -> parseHeadersString(headerValue)
                    else -> emptyMap()
                }
                HttpSpec(method, url, body, headers)
            }
            is String -> parseUrlSpec(raw)
            else -> null
        }
    }

    private fun isJsonBody(headers: Map<String, String>, body: String): Boolean {
        val contentType = headers.entries
            .firstOrNull { it.key.equals("Content-Type", true) }
            ?.value
            ?: ""
        val trimmed = body.trimStart()
        return contentType.contains("json", ignoreCase = true) ||
            trimmed.startsWith("{") ||
            trimmed.startsWith("[")
    }

    private fun replacePlaceholders(
        input: String,
        key: String,
        page: Int,
        encodeForUrl: Boolean,
    ): String {
        val keyValue = if (encodeForUrl) encodeQueryComponent(key) else escapeJsonString(key)
        val pageValue = page.toString()
        var result = input
        result = result.replace("{{key}}", keyValue)
        result = result.replace("{{searchKey}}", keyValue)
        result = result.replace("{key}", keyValue)
        result = result.replace("{query}", keyValue)
        result = result.replace("searchKey", keyValue)
        result = result.replace("search_key", keyValue)
        result = result.replace("{{page}}", pageValue)
        result = result.replace("{page}", pageValue)
        result = result.replace("searchPage", pageValue)
        return result
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    private fun parseJsonObject(json: String): JSONObject {
        val text = json.trim()
        if (text.isEmpty() || text == "null") return JSONObject()
        return try {
            JSONObject(text)
        } catch (_: Throwable) {
            JSONObject()
        }
    }

    private fun firstHref(element: Element): String {
        if (element.hasAttr("href")) return element.attr("href")
        return element.selectFirst("a[href]")?.attr("href") ?: ""
    }

    private fun rootForPage(page: FetchedPage): Any? {
        return if (looksLikeJsonBody(page.body)) page.body else page.document
    }
}

// -------------------------------------------------------------------------
// Rule evaluator
// -------------------------------------------------------------------------

class RuleEvaluator(
    private val engine: MangaWebEngine,
    private val source: SourceSpec,
    private val key: String = "",
    private val pageNumber: Int = 1,
    private val book: Map<String, Any?> = emptyMap(),
    private val chapter: Map<String, Any?> = emptyMap(),
    private val rawBody: String? = null,
) {

    fun textOf(value: Any?): String = when (value) {
        is Element -> value.text().trim()
        is Map<*, *> -> value["name"]?.toString()?.trim()
            ?: value["title"]?.toString()?.trim()
            ?: value["text"]?.toString()?.trim()
            ?: ""
        is String -> value.trim()
        else -> value?.toString()?.trim() ?: ""
    }

    fun linkOf(value: Any?): String = when (value) {
        is Element -> {
            if (value.hasAttr("href")) {
                value.attr("href")
            } else {
                value.selectFirst("a[href]")?.attr("href") ?: ""
            }
        }
        is Map<*, *> -> value["url"]?.toString()
            ?: value["bookUrl"]?.toString()
            ?: value["href"]?.toString()
            ?: ""
        else -> ""
    }

    fun evaluateString(
        rule: String,
        root: Any?,
        pageUrl: String,
        fallback: String = "",
    ): String {
        if (rule.isBlank()) return fallback
        return evaluateStrings(rule, root, pageUrl).firstOrNull { it.isNotBlank() } ?: fallback
    }

    fun evaluateStrings(rule: String, root: Any?, pageUrl: String): List<String> {
        val r = rule.trim()
        if (r.isEmpty()) return defaultStrings(root)

        val jsIndex = jsMarkerIndex(r)
        if (jsIndex >= 0) {
            val prefix = r.substring(0, jsIndex).trim()
            val code = r.substring(jsIndex + 4)
            val contextValue = if (prefix.isEmpty()) root else jsResultContext(prefix, root, pageUrl)
            val raw = runJsRaw(code, contextValue, pageUrl)
            return stringsFromValue(raw)
        }

        if (r.contains("##")) {
            return applyRegexTransform(r, root, pageUrl)
        }
        val orParts = if (r.contains("||")) splitTopLevel(r, "||") else emptyList()
        if (orParts.size > 1) {
            for (part in orParts) {
                val values = evaluateStrings(part, root, pageUrl)
                if (values.any { it.isNotBlank() }) return values
            }
            return emptyList()
        }
        val andParts = if (r.contains("&&")) splitTopLevel(r, "&&") else emptyList()
        if (andParts.size > 1) {
            val merged = ArrayList<String>()
            for (part in andParts) {
                merged.addAll(evaluateStrings(part, root, pageUrl))
            }
            return merged.filter { it.isNotBlank() }
        }
        if (r.startsWith("//") || r.startsWith("/")) {
            return rawXPathStrings(r, root, pageUrl)
        }
        val lower = r.lowercase()
        if (lower.startsWith("@xpath:")) {
            val xpath = r.substring(7).trim()
            return extractStrings(selectXpath(root, xpath), null, pageUrl)
        }
        if (lower.startsWith("@json:") || r.startsWith("\$.") || r.startsWith("\$[")) {
            val expr = if (lower.startsWith("@json:")) r.substring(6).trim() else r.trim()
            val json = parseJsonAny(root) ?: return emptyList()
            val picked = pickJsonPathNodes(json, expr)
            return jsonValueToStrings(picked)
        }

        val css = runCss(r, root, pageUrl)
        return extractStrings(css.elements, css.terminal, pageUrl)
    }

    /**
     * 列表规则求值：既可以是 HTML Element 列表，也可以是 JSON / JS 返回的对象数组。
     */
    fun evaluateItems(rule: String, root: Any?, pageUrl: String): List<Any?> {
        val r = rule.trim()
        if (r.isEmpty()) return defaultItems(root)
        if (r.startsWith("-") && r.length > 1 && !r.startsWith("--")) {
            return evaluateItems(r.substring(1).trim(), root, pageUrl).reversed()
        }

        val jsIndex = jsMarkerIndex(r)
        if (jsIndex >= 0) {
            val prefix = r.substring(0, jsIndex).trim()
            val code = r.substring(jsIndex + 4)
            val contextValue = if (prefix.isEmpty()) {
                root
            } else {
                evaluateItems(prefix, root, pageUrl).firstOrNull() ?: root
            }
            val raw = runJsRaw(code, contextValue, pageUrl)
            return itemsFromValue(raw, pageUrl)
        }
        val orParts = if (r.contains("||")) splitTopLevel(r, "||") else emptyList()
        if (orParts.size > 1) {
            for (part in orParts) {
                val values = evaluateItems(part, root, pageUrl)
                if (values.isNotEmpty()) return values
            }
            return emptyList()
        }
        val andParts = if (r.contains("&&")) splitTopLevel(r, "&&") else emptyList()
        if (andParts.size > 1) {
            val merged = ArrayList<Any?>()
            for (part in andParts) {
                merged.addAll(evaluateItems(part, root, pageUrl))
            }
            return merged
        }
        if (r.startsWith("//") || r.startsWith("/")) {
            return rawXPathElements(r, root).map { it as Any? }
        }
        val lower = r.lowercase()
        if (lower.startsWith("@json:") ||
            r.startsWith("\$.") ||
            r.startsWith("\$[") ||
            r.startsWith("\$..")
        ) {
            val expr = if (lower.startsWith("@json:")) r.substring(6).trim() else r.trim()
            val json = parseJsonAny(root) ?: return emptyList()
            val nodes = pickJsonPathNodes(json, expr)
            return jsonValueToItems(nodes)
        }
        val css = runCss(r, root, pageUrl)
        return css.elements.toList()
    }

    fun evaluateElements(rule: String, root: Any?, pageUrl: String): List<Element> {
        val r = rule.trim()
        if (r.isEmpty()) return defaultElements(root)
        if (r.startsWith("-") && r.length > 1 && !r.startsWith("--")) {
            return evaluateElements(r.substring(1).trim(), root, pageUrl).reversed().toList()
        }

        val jsIndex = jsMarkerIndex(r)
        if (jsIndex >= 0) {
            val prefix = r.substring(0, jsIndex).trim()
            val code = r.substring(jsIndex + 4)
            val contextValue = if (prefix.isEmpty()) {
                root
            } else {
                evaluateElements(prefix, root, pageUrl).firstOrNull() ?: root
            }
            val raw = runJsRaw(code, contextValue, pageUrl)
            return elementsFromValue(raw, pageUrl)
        }
        val orParts = if (r.contains("||")) splitTopLevel(r, "||") else emptyList()
        if (orParts.size > 1) {
            for (part in orParts) {
                val values = evaluateElements(part, root, pageUrl)
                if (values.isNotEmpty()) return values
            }
            return emptyList()
        }
        val andParts = if (r.contains("&&")) splitTopLevel(r, "&&") else emptyList()
        if (andParts.size > 1) {
            val merged = ArrayList<Element>()
            for (part in andParts) {
                merged.addAll(evaluateElements(part, root, pageUrl))
            }
            return merged
        }
        if (r.startsWith("//") || r.startsWith("/")) {
            return rawXPathElements(r, root)
        }
        if (r.lowercase().startsWith("@xpath:")) {
            return selectXpath(root, r.substring(7).trim())
        }
        val css = runCss(r, root, pageUrl)
        return css.elements.toList()
    }

    fun extractImages(rule: String, root: Any?, pageUrl: String): List<String> {
        val r = rule.trim()
        if (r.isEmpty()) return emptyList()

        val jsIndex = jsMarkerIndex(r)
        if (jsIndex >= 0) {
            val prefix = r.substring(0, jsIndex).trim()
            val code = r.substring(jsIndex + 4)
            val contextValue = if (prefix.isEmpty()) root else jsResultContext(prefix, root, pageUrl)
            val raw = runJsRaw(code, contextValue, pageUrl)
            return imagesFromValue(raw)
        }
        val orParts = if (r.contains("||")) splitTopLevel(r, "||") else emptyList()
        if (orParts.size > 1) {
            for (part in orParts) {
                val images = extractImages(part, root, pageUrl)
                if (images.isNotEmpty()) return images
            }
            return emptyList()
        }
        val andParts = if (r.contains("&&")) splitTopLevel(r, "&&") else emptyList()
        if (andParts.size > 1) {
            val merged = ArrayList<String>()
            for (part in andParts) {
                merged.addAll(extractImages(part, root, pageUrl))
            }
            return merged
        }
        if (r.startsWith("//") || r.startsWith("/")) {
            return rawXPathImages(r, root, pageUrl)
        }
        if (r.contains("##")) {
            val parts = r.split("##", limit = 3)
            val base = extractImages(parts[0], root, pageUrl)
            if (parts.size < 2 || parts[1].isBlank()) return base
            val regex = try {
                Regex(parts[1])
            } catch (_: Throwable) {
                return base
            }
            val replacement = if (parts.size >= 3) parts[2] else ""
            return base.map { it.replace(regex, replacement) }
        }

        val css = runCss(r, root, pageUrl)
        val out = ArrayList<String>()
        if (css.terminal != null) {
            val terminal = css.terminal
            val values = extractStrings(css.elements, terminal, pageUrl)
            for (value in values) {
                when {
                    terminal.equals("html", true) || terminal.equals("outerHtml", true) -> {
                        out.addAll(extractImageUrlsFromHtml(value, pageUrl))
                    }
                    terminal.equals("text", true) ||
                        terminal.equals("allText", true) ||
                        terminal.equals("ownText", true) -> {
                        out.addAll(parseImageCandidates(value))
                    }
                    else -> out.addAll(parseImageCandidates(value))
                }
            }
        } else {
            for (element in css.elements) {
                out.addAll(imagesFromElement(element))
            }
            if (out.isEmpty()) {
                for (element in css.elements) {
                    out.addAll(parseImageCandidates(element.text()))
                }
            }
        }
        return out
    }

    fun runJsRaw(code: String, result: Any?, pageUrl: String): Any? {
        val bindings = LinkedHashMap<String, Any?>()
        // Legacy Legado/图源 scripts expect page-level `result` to be raw HTML/JSON text.
        val effectiveResult = if (result is Document && rawBody != null) rawBody else result
        bindings["result"] = effectiveResult
        if (effectiveResult is Elements) bindings["elements"] = effectiveResult
        bindings["baseUrl"] = pageUrl
        bindings["url"] = pageUrl
        bindings["bookUrl"] = book["bookUrl"]?.toString() ?: pageUrl
        bindings["key"] = key
        bindings["page"] = pageNumber
        bindings["book"] = book
        bindings["chapter"] = chapter
        bindings["source"] = JsSource(engine, source)
        bindings["cache"] = JsCache(engine, source.id)
        bindings["Jsoup"] = Jsoup::class.java
        val bridge = JsBridge(engine, source)
        return engine.executeJs(code, bindings, bridge)
    }

    private fun jsResultContext(prefix: String, root: Any?, pageUrl: String): Any? {
        if (prefix.isEmpty()) return root
        val tokens = splitTopLevel(prefix, "@")
        val last = tokens.lastOrNull()?.trim() ?: ""
        val lastIsTerminal = tokens.size > 1 && isTerminalToken(last, tokens.size - 1, tokens)
        val lowerPrefix = prefix.lowercase()
        val isJsonOrXpath = lowerPrefix.startsWith("@xpath:") ||
            lowerPrefix.startsWith("@json:") ||
            prefix.startsWith("\$.") ||
            prefix.startsWith("\$[")
        return if (lastIsTerminal || isJsonOrXpath) {
            evaluateStrings(prefix, root, pageUrl).firstOrNull() ?: root
        } else {
            evaluateElements(prefix, root, pageUrl).firstOrNull() ?: root
        }
    }

    private fun applyRegexTransform(rule: String, root: Any?, pageUrl: String): List<String> {
        val parts = rule.split("##", limit = 3)
        if (parts.size < 2) return evaluateStrings(rule, root, pageUrl)
        val base = parts[0]
        val pattern = parts[1]
        val replacement = if (parts.size >= 3) parts[2] else ""
        val values = evaluateStrings(base, root, pageUrl)
        if (pattern.isBlank()) return values
        val regex = try {
            Regex(pattern)
        } catch (_: Throwable) {
            return values
        }
        return values.map { it.replace(regex, replacement) }
    }

    private fun defaultStrings(root: Any?): List<String> = when (root) {
        is Element -> listOf(root.text().trim()).filter { it.isNotBlank() }
        is Elements -> root.map { it.text().trim() }.filter { it.isNotBlank() }
        is List<*> -> root.flatMap { defaultStrings(it) }
        is String -> if (root.isNotBlank()) listOf(root) else emptyList()
        else -> if (root != null) listOf(root.toString()) else emptyList()
    }

    private fun defaultElements(root: Any?): List<Element> = when (root) {
        is Element -> listOf(root)
        is Elements -> root.toList()
        is List<*> -> root.flatMap { defaultElements(it) }
        else -> emptyList()
    }

    private fun stringsFromValue(value: Any?): List<String> = when (value) {
        null -> emptyList()
        is String -> listOf(value)
        is Number, is Boolean -> listOf(value.toString())
        is Element -> listOf(value.text())
        is Elements -> value.map { it.text() }
        is Map<*, *> -> listOfNotNull(
            value["text"]?.toString()
                ?: value["title"]?.toString()
                ?: value["url"]?.toString()
                ?: value["src"]?.toString()
        )
        is Iterable<*> -> value.flatMap { stringsFromValue(it) }
        is Array<*> -> value.flatMap { stringsFromValue(it) }
        else -> listOf(value.toString())
    }

    private data class CssResult(val elements: Elements, val terminal: String?)

    private fun runCss(rule: String, root: Any?, pageUrl: String): CssResult {
        var r = rule.trim()
        if (r.lowercase().startsWith("@css:")) r = r.substring(5).trim()
        if (r.lowercase().startsWith("@sel:")) r = r.substring(5).trim()
        val tokens = splitTopLevel(r, "@")
        if (tokens.isEmpty()) return CssResult(Elements(), null)
        val last = tokens.last().trim()
        val rootElements = Elements(*defaultElements(root).toTypedArray())
        // Legado 规则里 "text" / "html" / "href" 这类单独属性规则表示对当前节点取值。
        if (tokens.size == 1 && isTerminalToken(last, 0, tokens)) {
            return CssResult(rootElements, last)
        }
        val terminal = tokens.size > 1 && isTerminalToken(last, tokens.size - 1, tokens)
        val selectorTokens = if (terminal) tokens.dropLast(1) else tokens

        var current: Elements? = null
        for (index in selectorTokens.indices) {
            var selector = selectorTokens[index].trim()
            if (selector.isEmpty()) {
                if (current == null) current = rootElements
                continue
            }
            selector = normalizeSelector(selector)
            current = if (index == 0) {
                selectFrom(root, selector, pageUrl)
            } else {
                val base = current ?: rootElements
                val next = Elements()
                base.forEach { element ->
                    next.addAll(selectFrom(element, selector, pageUrl))
                }
                next
            }
        }
        return CssResult(current ?: Elements(), if (terminal) last else null)
    }

    private fun selectFrom(root: Any?, selector: String, pageUrl: String): Elements {
        val base: Element = when (root) {
            is Document -> root
            is Element -> root
            is Elements -> root.firstOrNull()
            is List<*> -> root.firstOrNull { it is Element } as? Element
            is String -> if (root.trimStart().startsWith("<")) Jsoup.parse(root, pageUrl) else null
            else -> null
        } ?: return Elements()
        if (selector.isBlank()) return Elements(base)
        val indexMatch = LEGACY_INDEX_REGEX.find(selector)
        val actualSelector = if (indexMatch != null && indexMatch.groupValues[1].isNotBlank()) {
            indexMatch.groupValues[1]
        } else {
            selector
        }
        val selected = try {
            base.select(actualSelector)
        } catch (_: Throwable) {
            return Elements()
        }
        val index = indexMatch?.groupValues?.get(2)?.toIntOrNull()
        if (index == null) return selected
        if (index < 0 || index >= selected.size) return Elements()
        return Elements(selected[index])
    }

    private fun selectXpath(root: Any?, xpath: String): List<Element> {
        val base: Element = when (root) {
            is Document -> root
            is Element -> root
            is Elements -> root.firstOrNull()
            is String -> if (root.trimStart().startsWith("<")) Jsoup.parse(root) else null
            else -> null
        } ?: return emptyList()
        return try {
            base.selectXpath(xpath).toList()
        } catch (_: Throwable) {
            emptyList()
        }
    }

    private fun normalizeSelector(raw: String): String {
        val s = raw.trim()
        if (s.startsWith("tag.")) return s.substring(4)
        if (s.startsWith("class.")) return "." + s.substring(6)
        if (s.startsWith("id.")) return "#" + s.substring(3)
        if (s.startsWith("text.")) {
            val text = s.substring(5).replace("\"", "\\\"")
            return ":contains(\"$text\")"
        }
        return s
    }

    private fun isTerminalToken(token: String, index: Int, tokens: List<String>): Boolean {
        if (token.startsWith("abs:")) return true
        if (token in KNOWN_TERMINALS) return true
        if (token.startsWith("tag.") || token.startsWith("class.") || token.startsWith("id.")) return false
        if (token.startsWith(".") ||
            token.startsWith("#") ||
            token.startsWith("[") ||
            token.startsWith("*")
        ) {
            return false
        }
        if (token.contains(' ') ||
            token.contains('>') ||
            token.contains(':') ||
            token.contains('[') ||
            token.contains('.')
        ) {
            return false
        }
        if (token in TAG_TOKENS) return false
        return index == tokens.size - 1
    }

    private fun extractStrings(
        elements: List<Element>,
        terminal: String?,
        pageUrl: String,
    ): List<String> {
        if (elements.isEmpty()) return emptyList()
        if (terminal == null) {
            return elements.map { it.text().trim() }.filter { it.isNotBlank() }
        }
        val values: List<String> = when {
            terminal.equals("text", true) -> elements.map { it.text().trim() }
            terminal.equals("ownText", true) -> elements.map { it.ownText().trim() }
            terminal.equals("html", true) -> elements.map { it.html() }
            terminal.equals("outerHtml", true) -> elements.map { it.outerHtml() }
            terminal.equals("allText", true) ->
                listOf(elements.joinToString(" ") { it.text() }.trim())
            terminal.equals("textNodes", true) ->
                listOf(elements.joinToString("\n") { it.text().trim() })
            terminal.startsWith("abs:", true) -> {
                val attr = terminal.substring(4)
                elements.map {
                    it.absUrl(attr).ifBlank { resolveUrl(pageUrl, it.attr(attr)) }
                }
            }
            else -> elements.map { it.attr(terminal).trim() }
        }
        return values.filter { it.isNotBlank() }
    }

    private fun imagesFromElement(element: Element): List<String> {
        val out = ArrayList<String>()
        if (element.tagName().equals("img", true)) {
            imageUrlOf(element)?.let { out.add(it) }
            return out
        }
        for (img in element.select("img")) {
            imageUrlOf(img)?.let { out.add(it) }
        }
        for (source in element.select("source[srcset], source[src], video[poster]")) {
            val raw = source.attr("srcset").ifBlank {
                source.attr("src").ifBlank { source.attr("poster") }
            }
            if (raw.isNotBlank()) {
                out.add(raw.substringBefore(',').trim().substringBefore(' '))
            }
        }
        if (out.isEmpty()) {
            val match = CSS_URL_REGEX.find(element.attr("style"))
            if (match != null) out.add(match.groupValues[1].trim().trim('"', '\''))
        }
        return out.filter { it.isNotBlank() }
    }

    private fun imageUrlOf(element: Element): String? {
        for (attr in IMAGE_ATTRS) {
            val raw = element.attr(attr).trim()
            if (raw.isEmpty()) continue
            val candidate = if (attr.endsWith("srcset", true)) {
                raw.substringBefore(',').trim().substringBefore(' ')
            } else {
                raw
            }
            if (usableImageUrl(candidate)) return candidate
        }
        return null
    }

    private fun usableImageUrl(raw: String): Boolean {
        val value = raw.trim()
        if (value.isEmpty()) return false
        if (value.startsWith("data:", true) ||
            value.startsWith("javascript:", true) ||
            value.startsWith("blob:", true)
        ) {
            return false
        }
        val lower = value.lowercase()
        return !lower.contains("blank.gif") &&
            !lower.contains("loading.gif") &&
            !lower.contains("spacer.gif")
    }

    private fun imagesFromValue(value: Any?): List<String> = when (value) {
        null -> emptyList()
        is String -> parseImageCandidates(value)
        is Element -> imagesFromElement(value)
        is Elements -> value.flatMap { imagesFromElement(it) }
        is Map<*, *> -> {
            val url = value["url"] ?: value["src"] ?: value["image"]
            if (url != null) parseImageCandidates(url.toString()) else emptyList()
        }
        is Iterable<*> -> value.flatMap { imagesFromValue(it) }
        is Array<*> -> value.flatMap { imagesFromValue(it) }
        else -> emptyList()
    }

    private fun parseImageCandidates(input: String): List<String> {
        val text = input.replace("&amp;", "&").trim()
        if (text.isEmpty()) return emptyList()
        val out = ArrayList<String>()
        if (text.contains("<img", true) ||
            text.contains("<source", true) ||
            text.contains("<picture", true)
        ) {
            out.addAll(extractImageUrlsFromHtml(text, ""))
            if (out.isNotEmpty()) return out
        }
        if (text.startsWith("[") || text.startsWith("{")) {
            val parsed = try {
                if (text.startsWith("[")) JSONArray(text) else JSONObject(text)
            } catch (_: Throwable) {
                null
            }
            if (parsed != null) {
                val values = when (parsed) {
                    is JSONArray -> (0 until parsed.length()).map { parsed.opt(it) }
                    is JSONObject -> listOfNotNull(
                        parsed.opt("url"),
                        parsed.opt("src"),
                        parsed.opt("image"),
                    )
                    else -> emptyList()
                }
                for (value in values) {
                    if (value == null || value == JSONObject.NULL) continue
                    out.addAll(parseImageCandidates(value.toString()))
                }
                if (out.isNotEmpty()) return out
            }
        }
        for (line in text.split(Regex("[\\r\\n]+"))) {
            val candidate = line.trim().trim(',', ';', '"', '\'')
            if (isLikelyImageUrl(candidate)) {
                out.add(candidate)
            } else {
                URL_REGEX.findAll(candidate).forEach { out.add(it.value) }
            }
        }
        return out
    }

    private fun extractImageUrlsFromHtml(html: String, pageUrl: String): List<String> {
        val document = try {
            Jsoup.parseBodyFragment(html, pageUrl)
        } catch (_: Throwable) {
            return emptyList()
        }
        val out = ArrayList<String>()
        for (img in document.select("img")) {
            imageUrlOf(img)?.let { out.add(it) }
        }
        for (node in document.select("source[srcset], source[src], video[poster]")) {
            val raw = node.attr("srcset").ifBlank {
                node.attr("src").ifBlank { node.attr("poster") }
            }
            if (raw.isNotBlank()) {
                out.add(raw.substringBefore(',').trim().substringBefore(' '))
            }
        }
        return out
    }

    private fun isLikelyImageUrl(raw: String): Boolean {
        val value = raw.trim()
        if (value.length < 2) return false
        if (value.startsWith("data:", true) || value.startsWith("javascript:", true)) return false
        if (value.startsWith("http://", true) ||
            value.startsWith("https://", true) ||
            value.startsWith("//")
        ) {
            return true
        }
        if (value.startsWith("/") || value.startsWith("./") || value.startsWith("../")) {
            return true
        }
        val path = value.substringBefore('?').lowercase()
        return IMAGE_EXTENSIONS.any { path.endsWith(it) }
    }

    private fun elementsFromValue(value: Any?, pageUrl: String): List<Element> = when (value) {
        null -> emptyList()
        is Element -> listOf(value)
        is Elements -> value.toList()
        is List<*> -> value.flatMap { elementsFromValue(it, pageUrl) }
        is Array<*> -> value.flatMap { elementsFromValue(it, pageUrl) }
        is String -> {
            val trimmed = value.trim()
            if (trimmed.isEmpty()) {
                emptyList()
            } else if (trimmed.startsWith("[")) {
                val parsed = try {
                    JSONArray(trimmed)
                } catch (_: Throwable) {
                    null
                }
                if (parsed != null) {
                    (0 until parsed.length()).flatMap { elementsFromValue(parsed.opt(it), pageUrl) }
                } else {
                    elementsFromHtml(trimmed, pageUrl)
                }
            } else {
                elementsFromHtml(trimmed, pageUrl)
            }
        }
        else -> emptyList()
    }

    private fun elementsFromHtml(html: String, pageUrl: String): List<Element> {
        val document = try {
            Jsoup.parseBodyFragment(html, pageUrl)
        } catch (_: Throwable) {
            return emptyList()
        }
        val body = document.body()
        var children = body.children().toList()
        if (children.size == 1) {
            val only = children.first()
            val wrapper = only.tagName().lowercase()
            if ((wrapper == "ul" || wrapper == "ol" || wrapper == "dl" ||
                    wrapper == "tbody" || wrapper == "table") &&
                only.children().isNotEmpty()
            ) {
                children = only.children().toList()
            }
        }
        return children
    }

    private fun parseJsonAny(root: Any?): Any? = when (root) {
        is JSONObject, is JSONArray -> root
        is String -> {
            val text = root.trim()
            if (text.startsWith("[")) {
                try {
                    JSONArray(text)
                } catch (_: Throwable) {
                    null
                }
            } else {
                try {
                    JSONObject(text)
                } catch (_: Throwable) {
                    null
                }
            }
        }
        is Map<*, *> -> root
        else -> null
    }

    private fun pickJsonPathNodes(root: Any?, path: String): List<Any?> {
        var current: List<Any?> = listOf(jsonAnyToPlain(root))
        var p = path.trim()
        if (p.startsWith("$")) p = p.substring(1)
        while (p.isNotEmpty()) {
            if (p.startsWith("..")) {
                p = p.substring(2)
                val end = nextSegmentEnd(p)
                if (end <= 0) break
                val key = p.substring(0, end)
                p = p.substring(end)
                current = current.flatMap { node ->
                    val collected = ArrayList<Any?>()
                    collectDescendants(node, key, collected)
                    collected
                }
                continue
            }
            if (p.startsWith(".")) {
                p = p.substring(1)
                continue
            }
            if (p.startsWith("[")) {
                val end = p.indexOf(']')
                if (end < 0) break
                val rawKey = p.substring(1, end).trim()
                p = p.substring(end + 1)
                val key = rawKey.trim('\'', '"')
                current = current.flatMap { node ->
                    when {
                        key == "*" -> childValues(node)
                        else -> {
                            val index = key.toIntOrNull()
                            if (index != null) {
                                listOfNotNull(indexValue(node, index))
                            } else {
                                listOfNotNull(keyValue(node, key))
                            }
                        }
                    }
                }
                continue
            }
            val end = nextSegmentEnd(p)
            if (end <= 0) break
            val key = p.substring(0, end)
            p = p.substring(end)
            current = current.flatMap { node -> listOfNotNull(keyValue(node, key)) }
        }
        return current
    }

    private fun nextSegmentEnd(segment: String): Int {
        val dot = segment.indexOf('.')
        val bracket = segment.indexOf('[')
        val end = listOf(dot, bracket).filter { it >= 0 }.minOrNull()
        return end ?: segment.length
    }

    private fun keyValue(node: Any?, key: String): Any? = when (node) {
        is JSONObject -> if (node.has(key)) node.opt(key) else null
        is Map<*, *> -> node[key]
        else -> null
    }

    private fun indexValue(node: Any?, index: Int): Any? = when (node) {
        is JSONArray -> if (index >= 0 && index < node.length()) node.opt(index) else null
        is List<*> -> if (index >= 0 && index < node.size) node[index] else null
        else -> null
    }

    private fun childValues(node: Any?): List<Any?> = when (node) {
        is JSONArray -> (0 until node.length()).map { node.opt(it) }
        is JSONObject -> {
            val out = ArrayList<Any?>()
            val keys = node.keys()
            while (keys.hasNext()) out.add(node.opt(keys.next()))
            out
        }
        is List<*> -> node.toList()
        is Map<*, *> -> node.values.toList()
        else -> emptyList()
    }

    private fun collectDescendants(node: Any?, key: String, out: MutableList<Any?>) {
        when (node) {
            is JSONObject -> {
                if (node.has(key)) out.add(node.opt(key))
                val keys = node.keys()
                while (keys.hasNext()) collectDescendants(node.opt(keys.next()), key, out)
            }
            is JSONArray -> for (i in 0 until node.length()) {
                collectDescendants(node.opt(i), key, out)
            }
            is Map<*, *> -> {
                if (node.containsKey(key)) out.add(node[key])
                for (value in node.values) collectDescendants(value, key, out)
            }
            is List<*> -> for (value in node) collectDescendants(value, key, out)
        }
    }

    private fun defaultItems(root: Any?): List<Any?> = when (root) {
        is Element -> listOf(root)
        is Elements -> root.toList()
        is List<*> -> root.flatMap { defaultItems(it) }
        is Map<*, *> -> listOf(root)
        is JSONObject -> listOf(jsonAnyToPlain(root))
        is JSONArray -> (0 until root.length()).map { jsonAnyToPlain(root.opt(it)) }
        else -> emptyList()
    }

    private fun itemsFromValue(value: Any?, pageUrl: String): List<Any?> = when (value) {
        null -> emptyList()
        is Element -> listOf(value)
        is Elements -> value.toList()
        is Map<*, *> -> listOf(value)
        is JSONObject -> listOf(jsonAnyToPlain(value))
        is JSONArray -> (0 until value.length()).flatMap { itemsFromValue(value.opt(it), pageUrl) }
        is List<*> -> value.flatMap { itemsFromValue(it, pageUrl) }
        is Array<*> -> value.flatMap { itemsFromValue(it, pageUrl) }
        is String -> {
            val trimmed = value.trim()
            when {
                trimmed.isEmpty() -> emptyList()
                trimmed.startsWith("[") -> {
                    val parsed = try {
                        JSONArray(trimmed)
                    } catch (_: Throwable) {
                        null
                    }
                    if (parsed != null) {
                        itemsFromValue(parsed, pageUrl)
                    } else {
                        elementsFromHtml(trimmed, pageUrl)
                    }
                }
                trimmed.startsWith("{") -> {
                    val parsed = try {
                        JSONObject(trimmed)
                    } catch (_: Throwable) {
                        null
                    }
                    if (parsed != null) {
                        listOf(jsonAnyToPlain(parsed))
                    } else {
                        elementsFromHtml(trimmed, pageUrl)
                    }
                }
                else -> elementsFromHtml(trimmed, pageUrl)
            }
        }
        else -> emptyList()
    }

    private fun jsonValueToItems(value: Any?): List<Any?> = when (value) {
        null, JSONObject.NULL -> emptyList()
        is JSONArray -> (0 until value.length()).flatMap { jsonValueToItems(value.opt(it)) }
        is JSONObject -> listOf(jsonAnyToPlain(value))
        is List<*> -> value.flatMap { jsonValueToItems(it) }
        is Map<*, *> -> listOf(jsonAnyToPlain(value))
        is Element -> listOf(value)
        else -> listOf(value)
    }

    private fun rawXPathStrings(rule: String, root: Any?, pageUrl: String): List<String> {
        val attrMatch = XPATH_ATTR_REGEX.find(rule)
        if (attrMatch != null) {
            val xpath = rule.substring(0, attrMatch.range.first)
            return extractStrings(
                selectXpath(root, xpath),
                attrMatch.groupValues[1],
                pageUrl,
            )
        }
        var xpath = rule
        if (xpath.endsWith("/text()")) xpath = xpath.removeSuffix("/text()")
        return extractStrings(selectXpath(root, xpath), null, pageUrl)
    }

    private fun rawXPathElements(rule: String, root: Any?): List<Element> {
        val attrMatch = XPATH_ATTR_REGEX.find(rule)
        val xpath = if (attrMatch != null) rule.substring(0, attrMatch.range.first) else rule
        return selectXpath(root, xpath)
    }

    private fun rawXPathImages(rule: String, root: Any?, pageUrl: String): List<String> {
        val attrMatch = XPATH_ATTR_REGEX.find(rule)
        if (attrMatch != null) {
            val xpath = rule.substring(0, attrMatch.range.first)
            val values = extractStrings(
                selectXpath(root, xpath),
                attrMatch.groupValues[1],
                pageUrl,
            )
            return values.flatMap { parseImageCandidates(it) }
        }
        var xpath = rule
        if (xpath.endsWith("/text()")) xpath = xpath.removeSuffix("/text()")
        return selectXpath(root, xpath).flatMap { imagesFromElement(it) }
    }

    private fun jsonValueToStrings(value: Any?): List<String> = when (value) {
        null, JSONObject.NULL -> emptyList()
        is JSONArray -> (0 until value.length()).flatMap { jsonValueToStrings(value.opt(it)) }
        is JSONObject -> listOf(value.toString())
        is Iterable<*> -> value.flatMap { jsonValueToStrings(it) }
        is String -> if (value.isBlank()) emptyList() else listOf(value)
        else -> listOf(value.toString())
    }

    companion object {
        private val LEGACY_INDEX_REGEX = Regex("^(.*)\\.(\\d+)$")
        private val XPATH_ATTR_REGEX = Regex("/@([A-Za-z_][\\w-]*)\\s*$")
        private val CSS_URL_REGEX = Regex("url\\(([^)]+)\\)")
        private val URL_REGEX = Regex("(https?:)?//[^\\s\"'<>]+", RegexOption.IGNORE_CASE)
        private val IMAGE_EXTENSIONS = listOf(
            ".jpg", ".jpeg", ".png", ".webp", ".gif", ".bmp", ".avif",
        )
        private val IMAGE_ATTRS = listOf(
            "data-original",
            "data-src",
            "data-lazy-src",
            "data-url",
            "data-echo",
            "data-lazy",
            "data-original-src",
            "data-actualsrc",
            "data-srcset",
            "srcset",
            "src",
        )
        private val KNOWN_TERMINALS = setOf(
            "text", "ownText", "html", "outerHtml", "allText", "textNodes",
            "href", "src", "data-src", "data-original", "data-lazy-src",
            "data-url", "data-echo", "data-actualsrc", "data-srcset",
            "srcset", "alt", "title", "content", "value", "poster", "datetime",
            "name", "class", "id", "style",
        )
        private val TAG_TOKENS = setOf(
            "a", "img", "span", "div", "p", "li", "ul", "ol", "dd", "dt", "dl",
            "h1", "h2", "h3", "h4", "h5", "h6", "tr", "td", "th", "table",
            "tbody", "strong", "em", "b", "i", "small", "source", "video", "audio",
            "section", "article", "header", "footer", "nav", "figure",
            "figcaption", "blockquote", "code", "pre", "script",
        )
    }
}

// -------------------------------------------------------------------------
// JS API exposed as `java.*`, `source.*`, `cache.*`
// -------------------------------------------------------------------------

class JsBridge(
    private val engine: MangaWebEngine,
    private val source: SourceSpec,
) {
    fun ajax(url: String): String = engine.fetchTextForScript(url, source, emptyMap())

    fun ajax(url: String, headers: Any?): String =
        engine.fetchTextForScript(url, source, headersMap(headers))

    fun post(url: String, body: String): String =
        engine.postTextForScript(url, body, source, emptyMap())

    fun post(url: String, body: String, headers: Any?): String =
        engine.postTextForScript(url, body, source, headersMap(headers))

    private fun headersMap(value: Any?): Map<String, String> {
        return when (value) {
            null -> emptyMap()
            is String -> parseHeadersString(value)
            is Map<*, *> -> value.entries.associate {
                it.key.toString() to (it.value?.toString() ?: "")
            }
            is org.mozilla.javascript.Scriptable -> {
                val out = LinkedHashMap<String, String>()
                val ids = try {
                    value.ids
                } catch (_: Throwable) {
                    emptyArray()
                }
                for (id in ids) {
                    val prop = try {
                        value.get(id.toString(), value)
                    } catch (_: Throwable) {
                        null
                    }
                    if (prop != null && prop !== org.mozilla.javascript.Scriptable.NOT_FOUND) {
                        out[id.toString()] = try {
                            org.mozilla.javascript.Context.toString(prop)
                        } catch (_: Throwable) {
                            prop.toString()
                        }
                    }
                }
                out
            }
            else -> parseHeadersString(value.toString())
        }
    }

    fun get(key: String): Any? = engine.getVariable(source.id, key)

    fun put(key: String, value: Any?): Any? {
        val plain = RhinoJsRuntime.plain(value)
        engine.putVariable(source.id, key, plain)
        return plain
    }

    fun log(message: Any?) {
        Log.d("LuminaSource", message?.toString() ?: "null")
    }

    fun base64Encode(text: String): String =
        Base64.encodeToString(text.toByteArray(Charsets.UTF_8), Base64.NO_WRAP)

    fun base64Decode(text: String): String {
        return try {
            String(Base64.decode(text, Base64.DEFAULT), Charsets.UTF_8)
        } catch (_: Throwable) {
            ""
        }
    }

    fun md5Encode(text: String): String {
        return try {
            val digest = MessageDigest.getInstance("MD5").digest(text.toByteArray(Charsets.UTF_8))
            digest.joinToString("") { "%02x".format(it) }
        } catch (_: Throwable) {
            ""
        }
    }

    fun urlEncode(text: String): String {
        return try {
            URLEncoder.encode(text, "UTF-8")
        } catch (_: Throwable) {
            text
        }
    }

    fun urlDecode(text: String): String {
        return try {
            URLDecoder.decode(text, "UTF-8")
        } catch (_: Throwable) {
            text
        }
    }

    fun getCookie(url: String): String = engine.getCookie(source, url)

    fun setCookie(url: String, cookie: String) {
        engine.setCookie(source, url, cookie)
    }

    fun sleep(ms: Int) {
        engine.sleepForScript(ms.toLong())
    }

    companion object {
        val METHOD_NAMES = listOf(
            "ajax", "post", "get", "put", "log", "base64Encode", "base64Decode",
            "md5Encode", "urlEncode", "urlDecode", "getCookie", "setCookie", "sleep",
        )
    }
}

class JsSource(
    private val engine: MangaWebEngine,
    private val spec: SourceSpec,
) {
    val id: String get() = spec.id
    val name: String get() = spec.name
    val baseUrl: String get() = spec.baseUrl
    val bookSourceUrl: String get() = spec.baseUrl
    val bookSourceName: String get() = spec.name

    fun getKey(): String = spec.id

    fun getVariable(key: String): Any? = engine.getVariable(spec.id, key)

    fun setVariable(key: String, value: Any?): Any? {
        val plain = RhinoJsRuntime.plain(value)
        engine.putVariable(spec.id, key, plain)
        return plain
    }
}

class JsCache(
    private val engine: MangaWebEngine,
    private val sourceId: String,
) {
    fun get(key: String): Any? = engine.getVariable(sourceId, key)

    fun put(key: String, value: Any?): Any? {
        val plain = RhinoJsRuntime.plain(value)
        engine.putVariable(sourceId, key, plain)
        return plain
    }
}

// -------------------------------------------------------------------------
// Top-level helpers
// -------------------------------------------------------------------------

private const val DEFAULT_UA =
    "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36"

private fun findHeaderIgnoreCase(headers: Map<String, String>, name: String): String? {
    for ((k, v) in headers) {
        if (k.trim().equals(name, ignoreCase = true)) {
            val trimmed = v.trim()
            if (trimmed.isNotEmpty()) return trimmed
        }
    }
    return null
}

private fun putHeaderIgnoreCase(target: LinkedHashMap<String, String>, name: String, value: String) {
    val cleanName = name.trim()
    val cleanValue = value.trim()
    if (cleanName.isEmpty() || cleanValue.isEmpty()) return
    val existingKey = target.keys.firstOrNull { it.equals(cleanName, ignoreCase = true) }
    if (existingKey != null && existingKey != cleanName) {
        target.remove(existingKey)
    }
    target[cleanName] = cleanValue
}

private fun extractRuleUserAgent(rules: JSONObject): String? {
    val direct = rules.str("httpUserAgent").trim()
    if (direct.isNotEmpty()) return direct
    for (field in listOf("header", "headers")) {
        if (!rules.has(field) || rules.isNull(field)) continue
        val raw = rules.opt(field) ?: continue
        val parsed = when (raw) {
            is JSONObject -> jsonHeaders(raw)
            is String -> parseHeadersString(raw)
            else -> emptyMap()
        }
        findHeaderIgnoreCase(parsed, "User-Agent")?.let { return it }
    }
    return null
}

private val CHARSET_REGEX = Regex(
    "charset\\s*=\\s*[\"']?([A-Za-z0-9_\\-]+)",
    RegexOption.IGNORE_CASE,
)

private fun jsMarkerIndex(rule: String): Int = rule.lowercase().indexOf("@js:")

private fun looksLikeJsonBody(body: String): Boolean {
    val text = body.trimStart()
    return text.startsWith("{") || text.startsWith("[")
}

private fun JSONObject.str(key: String, def: String = ""): String {
    if (!has(key) || isNull(key)) return def
    val value = opt(key) ?: return def
    if (value == JSONObject.NULL) return def
    return value.toString()
}

private fun JSONObject.obj(key: String): JSONObject? {
    if (!has(key) || isNull(key)) return null
    return when (val value = opt(key)) {
        is JSONObject -> value
        is String -> try {
            JSONObject(value)
        } catch (_: Throwable) {
            null
        }
        else -> null
    }
}

private fun parseHeadersString(value: String): Map<String, String> {
    val text = value.trim()
    if (text.isEmpty()) return emptyMap()
    return try {
        if (text.startsWith("{")) {
            jsonHeaders(JSONObject(text))
        } else {
            val out = LinkedHashMap<String, String>()
            for (line in text.split('\n')) {
                val index = line.indexOf(':')
                if (index > 0) {
                    out[line.substring(0, index).trim()] = line.substring(index + 1).trim()
                }
            }
            out
        }
    } catch (_: Throwable) {
        emptyMap()
    }
}

private fun jsonHeaders(obj: JSONObject?): Map<String, String> {
    if (obj == null) return emptyMap()
    val out = LinkedHashMap<String, String>()
    val keys = obj.keys()
    while (keys.hasNext()) {
        val key = keys.next()
        if (!obj.isNull(key)) out[key] = obj.opt(key)?.toString() ?: ""
    }
    return out
}

private fun jsonToMap(obj: JSONObject): LinkedHashMap<String, Any?> {
    val map = LinkedHashMap<String, Any?>()
    val keys = obj.keys()
    while (keys.hasNext()) {
        val key = keys.next()
        map[key] = if (obj.isNull(key)) null else jsonAnyToPlain(obj.opt(key))
    }
    return map
}

private fun jsonAnyToPlain(value: Any?): Any? = when (value) {
    null, JSONObject.NULL -> null
    is JSONObject -> jsonToMap(value)
    is JSONArray -> (0 until value.length()).map { jsonAnyToPlain(value.opt(it)) }
    is Map<*, *> -> value.entries.associate {
        it.key.toString() to jsonAnyToPlain(it.value)
    }
    else -> value
}

private fun splitTopLevel(input: String, operator: String): List<String> {
    if (operator.isEmpty()) return listOf(input)
    val out = ArrayList<String>()
    val buffer = StringBuilder()
    var square = 0
    var round = 0
    var curly = 0
    var quote: Char? = null
    var escaping = false
    var index = 0
    while (index < input.length) {
        val ch = input[index]
        if (escaping) {
            buffer.append(ch)
            escaping = false
            index += 1
            continue
        }
        if (ch == '\\') {
            buffer.append(ch)
            escaping = true
            index += 1
            continue
        }
        if (quote != null) {
            buffer.append(ch)
            if (ch == quote) quote = null
            index += 1
            continue
        }
        if (ch == '\'' || ch == '"') {
            quote = ch
            buffer.append(ch)
            index += 1
            continue
        }
        when (ch) {
            '[' -> square += 1
            ']' -> if (square > 0) square -= 1
            '(' -> round += 1
            ')' -> if (round > 0) round -= 1
            '{' -> curly += 1
            '}' -> if (curly > 0) curly -= 1
        }
        if (square == 0 && round == 0 && curly == 0 && input.startsWith(operator, index)) {
            out.add(buffer.toString())
            buffer.clear()
            index += operator.length
            continue
        }
        buffer.append(ch)
        index += 1
    }
    out.add(buffer.toString())
    return out
}

private fun resolveUrl(base: String, reference: String): String {
    var ref = reference.trim()
    if (ref.isEmpty()) return ""
    ref = try {
        Parser.unescapeEntities(ref, false)
    } catch (_: Throwable) {
        ref
    }
    if (isAbsoluteHttp(ref) || ref.startsWith("data:", true) || ref.startsWith("javascript:", true)) {
        return ref
    }
    return try {
        URI(base).resolve(ref.replace(" ", "%20")).toString()
    } catch (_: Throwable) {
        when {
            ref.startsWith("//") -> {
                val scheme = base.substringBefore("://", "https")
                "$scheme:$ref"
            }
            ref.startsWith("/") -> {
                try {
                    val uri = URI(base)
                    "${uri.scheme}://${uri.authority}$ref"
                } catch (_: Throwable) {
                    ref
                }
            }
            else -> base.substringBeforeLast('/', base).trimEnd('/') + "/" + ref
        }
    }
}

private fun isAbsoluteHttp(value: String): Boolean {
    return value.startsWith("http://", true) || value.startsWith("https://", true)
}

private fun normalizeUrl(raw: String): String {
    val text = raw.trim()
    return if (text.startsWith("//")) "https:$text" else text
}

private fun encodeQueryComponent(value: String): String {
    return try {
        URLEncoder.encode(value, "UTF-8").replace("+", "%20")
    } catch (_: Throwable) {
        value
    }
}

private fun escapeJsonString(value: String): String {
    val out = StringBuilder()
    for (ch in value) {
        when (ch) {
            '\\' -> out.append("\\\\")
            '"' -> out.append("\\\"")
            '\n' -> out.append("\\n")
            '\r' -> out.append("\\r")
            '\t' -> out.append("\\t")
            else -> if (ch.code < 0x20) {
                out.append(String.format("\\u%04x", ch.code))
            } else {
                out.append(ch)
            }
        }
    }
    return out.toString()
}

internal enum class CookieOrigin { MANUAL, SERVER, SCRIPT }

internal data class ScopedCookieEntry(
    val cookie: Cookie,
    val origin: CookieOrigin,
    val deleted: Boolean = false,
)

/**
 * Per-source RFC 6265 cookie manager (N3):
 * - Partitions runtime (`SERVER` / `SCRIPT`) cookies strictly by `sourceId`.
 * - Keeps manual `BookSource.cookieHeader` scoped host-only to `source.baseUrl`
 *   so credentials never leak across domains or unrelated CDNs.
 * - Tracks server/script logouts (`Max-Age=0` / expired) with tombstones so
 *   logged-out manual cookies are not silently re-sent until session reset.
 */
internal class SourceCookieManager(
    private val clock: () -> Long = { System.currentTimeMillis() },
) {
    private val runtimeBySource = LinkedHashMap<String, MutableList<ScopedCookieEntry>>()

    fun jarFor(source: SourceSpec): CookieJar = object : CookieJar {
        override fun saveFromResponse(url: HttpUrl, cookies: List<Cookie>) {
            saveRuntimeCookies(source.id, cookies, CookieOrigin.SERVER)
        }

        override fun loadForRequest(url: HttpUrl): List<Cookie> {
            return matchingCookiesFor(source, url)
        }
    }

    fun saveRuntimeCookies(sourceId: String, cookies: List<Cookie>, origin: CookieOrigin) {
        if (sourceId.isBlank() || cookies.isEmpty()) return
        val now = clock()
        synchronized(runtimeBySource) {
            val list = runtimeBySource.getOrPut(sourceId) { mutableListOf() }
            for (cookie in cookies) {
                list.removeAll {
                    it.cookie.name == cookie.name &&
                        it.cookie.domain.equals(cookie.domain, ignoreCase = true) &&
                        it.cookie.path == cookie.path
                }
                if (cookie.expiresAt <= now) {
                    list.add(ScopedCookieEntry(cookie, origin, deleted = true))
                } else {
                    list.add(ScopedCookieEntry(cookie, origin, deleted = false))
                }
            }
        }
    }

    fun setScriptCookie(sourceId: String, url: HttpUrl, rawCookie: String) {
        val trimmed = rawCookie.trim()
        if (sourceId.isBlank() || trimmed.isEmpty()) return
        val hasAttrs = Regex(
            ";\\s*(domain|path|expires|max-age|secure|httponly|samesite)\\b",
            RegexOption.IGNORE_CASE,
        ).containsMatchIn(trimmed)
        if (hasAttrs) {
            val parsed = try {
                Cookie.parse(url, trimmed)
            } catch (_: Throwable) {
                null
            }
            if (parsed != null) {
                saveRuntimeCookies(sourceId, listOf(parsed), CookieOrigin.SCRIPT)
                return
            }
        }
        val manualList = parsePlainCookiePairs(url.host, trimmed, secure = false)
        if (manualList.isNotEmpty()) {
            saveRuntimeCookies(sourceId, manualList, CookieOrigin.SCRIPT)
        }
    }

    fun matchingCookiesFor(source: SourceSpec, url: HttpUrl): List<Cookie> {
        val now = clock()
        val matched = ArrayList<Cookie>()
        val shadowedNames = HashSet<String>()

        synchronized(runtimeBySource) {
            val list = runtimeBySource[source.id]
            if (list != null) {
                list.removeAll { !it.deleted && it.cookie.expiresAt <= now }
                for (entry in list) {
                    if (entry.deleted) {
                        if (domainMatches(entry.cookie, url.host) &&
                            pathMatches(entry.cookie.path, url.encodedPath)
                        ) {
                            shadowedNames.add(entry.cookie.name)
                        }
                        continue
                    }
                    if (entry.cookie.expiresAt > now && entry.cookie.matches(url)) {
                        matched.add(entry.cookie)
                        shadowedNames.add(entry.cookie.name)
                    }
                }
            }
        }

        val manualHost = normalizeUrl(source.baseUrl).toHttpUrlOrNull()?.host
        if (!manualHost.isNullOrBlank() && source.manualCookieHeader.isNotBlank()) {
            for (manual in parsePlainCookiePairs(manualHost, source.manualCookieHeader, secure = false)) {
                if (manual.name in shadowedNames) continue
                if (manual.matches(url)) {
                    matched.add(manual)
                }
            }
        }

        matched.sortByDescending { it.path.length }
        return matched
    }

    fun cookieHeaderFor(source: SourceSpec, url: HttpUrl): String {
        return matchingCookiesFor(source, url).joinToString("; ") { "${it.name}=${it.value}" }
    }

    fun clearSession(sourceId: String) {
        if (sourceId.isBlank()) return
        synchronized(runtimeBySource) {
            runtimeBySource.remove(sourceId)
        }
    }

    private fun domainMatches(cookie: Cookie, requestHost: String): Boolean {
        val host = requestHost.lowercase()
        val domain = cookie.domain.lowercase()
        return if (cookie.hostOnly) {
            host == domain
        } else {
            host == domain || host.endsWith(".$domain")
        }
    }

    private fun pathMatches(cookiePath: String, requestPath: String): Boolean {
        val req = requestPath.ifEmpty { "/" }
        if (req == cookiePath) return true
        if (req.startsWith(cookiePath)) {
            if (cookiePath.endsWith("/")) return true
            return req.length > cookiePath.length && req[cookiePath.length] == '/'
        }
        return false
    }

    private fun parsePlainCookiePairs(
        host: String,
        cookieHeader: String,
        secure: Boolean,
    ): List<Cookie> {
        val out = ArrayList<Cookie>()
        val seen = LinkedHashMap<String, Cookie>()
        for (part in cookieHeader.split(';')) {
            val trimmed = part.trim()
            if (trimmed.isEmpty()) continue
            val index = trimmed.indexOf('=')
            if (index <= 0) continue
            val name = trimmed.substring(0, index).trim()
            val value = trimmed.substring(index + 1).trim()
            if (name.isEmpty()) continue
            if (name.equals("domain", true) ||
                name.equals("path", true) ||
                name.equals("expires", true) ||
                name.equals("max-age", true) ||
                name.equals("samesite", true) ||
                name.equals("secure", true) ||
                name.equals("httponly", true)
            ) {
                continue
            }
            try {
                val builder = Cookie.Builder()
                    .name(name)
                    .value(value)
                    .hostOnlyDomain(host)
                    .path("/")
                if (secure) builder.secure()
                seen[name] = builder.build()
            } catch (_: Throwable) {
                // Ignore malformed cookie fragments.
            }
        }
        out.addAll(seen.values)
        return out
    }
}
