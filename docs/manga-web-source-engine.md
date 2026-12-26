# Lumina Read 网页漫画书源引擎

## 概览

Android APK 内置了 **Rhino JS + org.jsoup.Jsoup + OkHttp** 的网页漫画书源执行引擎：

- Rhino 解释执行 `@js:` 规则脚本，指令级超时 15 秒。
- Jsoup 负责 HTML/DOM 选择与解析。
- OkHttp 负责带 Cookie、User-Agent、Referer、Basic Auth 的请求。
- 解析结果通过 MethodChannel `lumina_read/source_engine` 返回 Flutter。
- 在线漫画加入书架后，由阅读页按章节懒加载图片，直接渲染到单页 / 双页 / 条漫模式。

Web 书源导入后类型为 `JS/Jsoup 网页漫画书源`（`BookSourceType.legadoJs`），完整原始 Legado JSON 保存在 `ruleJson` 字段中。

## 入口

1. 发现 → 书源管理 → 批量导入（支持 JSON 及 Base64+Zlib 压缩包）。
2. 也可在「手动新增」中选择「JS 网页漫画」，粘贴 Legado 书源 JSON。
3. 在发现页选择该书源并搜索；结果的格式标签为「在线漫画」。
4. 点击「加入书架」后，在线漫画会出现在书架；点击即可进入在线阅读页。

## 支持的规则字段

| 阶段 | Legado 字段 |
| --- | --- |
| 搜索 | `searchUrl`（普通 URL、`@js:`、`url,{...}` 选项、`{"url":...}` JSON）、`ruleSearch.bookList / name / author / coverUrl / bookUrl / intro / lastChapter / kind` |
| 详情 | `ruleBookInfo.name / author / coverUrl / intro / kind / tocUrl` |
| 目录 | `ruleToc.chapterList / chapterName / chapterUrl` |
| 图片 | `ruleContent.imageList` 或 `ruleContent.content`、`ruleContent.nextContentUrl`（多页章节最多跟进 30 页） |

URL 占位符：`{{key}}`、`{{searchKey}}`、`{key}`、`{query}`、`searchKey`、`search_key`、`{{page}}`、`{page}`、`searchPage`。

## 规则语法

- CSS 选择器与属性提取：`class.book-list@tag.a@href`、`.item img@data-src`、`#content@html`。
- 简写：`tag.a` → `a`、`class.foo` → `.foo`、`id.bar` → `#bar`。
- 属性：`text`、`ownText`、`html`、`outerHtml`、`allText`、`abs:href`、`data-src` 等。
- 首元素索引：`tag.li.0@a@href`。
- 回退与合并：`||`（取第一个非空结果）、`&&`（合并结果）。
- 正则替换：`selector@text##正则##替换`。
- JS 规则：`@js: ...`，可接在选择器后面（`class.box@html@js:result.replace(...)`）。
- JSON：`@json:$.data.items[0].title`。
- XPath：`@xpath://div[@id="content"]//img`。

## 脚本可用对象

- `org.jsoup.Jsoup` / `Jsoup`：完整 Jsoup 静态方法。
- `java.ajax(url[, headers])`、`java.post(url, body[, headers])`：走内置 OkHttp（带来源 Cookie / UA / Referer / 认证）。
- `java.get(key)` / `java.put(key, value)`：来源级变量缓存。
- `java.base64Encode` / `base64Decode` / `md5Encode` / `urlEncode` / `urlDecode` / `getCookie` / `setCookie`。
- `result`：当前 Jsoup 节点（Element / Elements / Document）或字符串。
- `baseUrl`、`url`、`bookUrl`、`key`、`page`、`book`、`chapter`、`source`、`cache`。
- 还可用 Rhino 的 `Packages.java.*`（如 `java.net.URLEncoder`、`java.util.Base64`）。

## 示例（占位域名）

```json
[
  {
    "bookSourceName": "示例网页漫画源",
    "bookSourceUrl": "https://example.com",
    "bookSourceGroup": "漫画",
    "httpUserAgent": "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 Chrome/126.0.0.0 Mobile Safari/537.36",
    "searchUrl": "https://example.com/search?q={{key}}",
    "ruleSearch": {
      "bookList": ".book-list .item",
      "name": ".title@text",
      "author": ".author@text",
      "coverUrl": "img@data-original",
      "bookUrl": "a@href",
      "intro": ".desc@text"
    },
    "ruleBookInfo": {
      "name": "h1@text",
      "author": ".author@text",
      "coverUrl": ".cover img@src",
      "intro": ".intro@text",
      "tocUrl": ""
    },
    "ruleToc": {
      "chapterList": ".chapter-list a",
      "chapterName": "text",
      "chapterUrl": "href"
    },
    "ruleContent": {
      "imageList": ".reader img@data-src",
      "nextContentUrl": ".next@href"
    }
  }
]
```

## 源码位置

- `android/app/src/main/kotlin/com/luminaread/lumina_read/engine/MangaWebEngine.kt`：规则求值与书源操作。
- `android/app/src/main/kotlin/com/luminaread/lumina_read/engine/RhinoJsRuntime.kt`：Rhino 执行与 JS 桥接。
- `android/app/src/main/kotlin/com/luminaread/lumina_read/engine/SourceEnginePlugin.kt`：MethodChannel 插件。
- `lib/core/sources/manga_source_engine.dart`：Flutter 侧桥接。
- `lib/features/reader/online_manga_reader_screen.dart`：在线阅读页。
- `android/app/proguard-rules.pro`：Rhino/Jsoup 的 R8 keep 规则。
