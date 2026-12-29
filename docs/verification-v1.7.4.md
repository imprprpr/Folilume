# Folilume v1.7.4+19 稳定性修复与验收报告

## 1. 基线、候选提交与合并状态

- **验收日期**：2026-12-29
- **目标仓库**：`https://github.com/imprprpr/Folilume.git`
- **合并基线（`origin/main`）**：`1177f9389e5fbb4ae21bd6a6c03a2d0e5da82564`
- **原工作区保护**：`E:\Lumina Read`（`release/v1.7.2` @ `97efdd1caf2e04b8ed11d6b347865244d6845995`）全程只读未改动；原审查目录 `E:\Folilume-audit-173` 原样保留。
- **独立开发副本**：`E:\Folilume-dev-174`（分支 `release/v1.7.4`）
- **独立干净复验副本**：`E:\Folilume-verify-174`（分离 HEAD 严格检出代码候选 SHA）
- **独立升级基线副本**：`E:\Folilume-base-173`（严格检出 `origin/main` `1177f9389e5fbb4ae21bd6a6c03a2d0e5da82564` 构建 `.qa174` `v1.7.3+18` 升级前包）
- **已验收代码候选 SHA**：`df44fb394970817a6e1bb32b675e4b4191b35696`
  1. `ad4eb48` `fix(sources): isolate Z-Library adapter and harden session auth, payload, and timeout handling`
  2. `2e12e4c` `test(sources): add v1.7.4 review cases, synthetic import, and fault-injection suites`
  3. `df44fb3` `chore(release): bump Folilume candidate metadata to v1.7.4+19`
- **文档追加提交声明**：本报告 `docs/verification-v1.7.4.md` 作为独立文档提交追加在 `df44fb394970817a6e1bb32b675e4b4191b35696` 之上，与已验收代码候选仅有本验收文档差异（`git diff df44fb394970817a6e1bb32b675e4b4191b35696..HEAD --stat` 仅包含 `docs/verification-v1.7.4.md`）。
- **门禁与合并结论**：**全部关键验收（未修基线复现 → 修复后 A–F 原始用例转绿 → 扩展故障注入 → 全量 Flutter / Android JVM → 候选 SHA 干净副本 → 实体真机 `.qa174` 隔离包升级、全链路与千源 Release 性能回归）均已通过**；允许快进合并 `release/v1.7.4` 至 `main` 并推送 GitHub（不强推、不打 Tag、不发布 GitHub Release、不迁移签名、不触碰手机正式应用）。

### 输入文件 SHA-256 开工核对（与交接手册 100% 一致）

| 输入文件 | 实测 SHA-256 | 结论 |
|---|---|---|
| `E:\Lumina Read\lib\core\sources\book_source_service.dart` | `7FEE4D1E358B18BB1DCFF6155A7541E26F1D71FBC5F60265AE9977C8D9306B7E` | 与交接表逐字节一致 |
| `E:\Lumina Read\test\zlibrary_source_test.dart` | `12677B526D0D8168BF42B5B36CA4CF2327125382D423B131890AE1F59A088B02` | 与交接表逐字节一致 |
| `E:\Folilume-audit-173\src\review_cases.dart` | `5D4D52BC37E05A342F8FF10F06C7E66DF03F16195E424E2A11453D26E282CC18` | 与交接表逐字节一致 |

---

## 2. 架构拆分与变更文件清单

- **内核与平台边界**：`git diff 1177f9389e5fbb4ae21bd6a6c03a2d0e5da82564..df44fb394970817a6e1bb32b675e4b4191b35696 -- android/ macos/ windows/` 为 **0 行差异**（未修改 Kotlin 解析内核、未修改签名配置、未夹带平台生成文件、旧 `pubspec.yaml` BOM 或私有工具；总变更 14 个代码/测试/版本文件，`+4600 / -170` 行）。

| 文件 | 变更类型 | 职责与核心改动 |
|---|---|---|
| `lib/core/sources/source_auth_policy.dart` | 新增 | 无副作用共用识别、认证模式、HTTPS 同源端点/重定向校验、账号指纹及敏感信息脱敏策略（`BookSourceService`、`ZLibrarySourceAdapter` 与 `ImageRequestHeaders` 共用，无反向依赖）。 |
| `lib/core/sources/adapters/book_payload_validator.dart` | 新增 | 统一下载电子书内容校验器（直返与二跳共用），校验 HTTP 状态、非空、长度截断、上限体积、HTML/登录页/伪装 MIME、错误 JSON/XML 及 EPUB/PDF/MOBI/CBR/CB7/DOCX/FB2/RTF/TXT 结构。 |
| `lib/core/sources/adapters/zlibrary_source_adapter.dart` | 新增 | 独立承载特殊会话书源（Z-Library eAPI）的配置、会话登录、列表解析、有界去重并发格式补全与二跳文件下载，经注入的 `AdapterHttpSender` 复用统一网络层，不重复抢占容量为 1 的调度队列。 |
| `lib/core/sources/book_source_service.dart` | 重构 | 保留全部公开接口；移除 500+ 行内联 Z-Library 逻辑；统一 GET/POST 可中止传输（`AbortableRequest` + 共享剩余预算 + 分块流式限长读取）；新增按 `sourceId` 追踪并取消在途请求；下载接入 `BookPayloadValidator`。 |
| `lib/core/sources/source_cookie_store.dart` | 修复 | `setScriptCookie` 在 HTTPS URI 下默认 `secure: true`；`saveFromSetCookieHeaders` 与 `setScriptCookie` 支持 `forceSecure` 强制安全传输标记。 |
| `lib/core/sources/image_request_headers.dart` | 修复 | 接入共用 `SourceAuthPolicy.allowsBasicAuth`；禁止会话登录源从账号密码派生 `Basic Authorization` 或透传跨源/降级私密头，保留普通 Basic 书源与合法同源 HTTPS 会话。 |
| `lib/features/discover/discover_providers.dart` | 修复 | `bookSourceServiceProvider` 接入持久化书源状态校验；`_invalidateSourceRuntime`、`_stopAndInvalidateSources` 与 `toggleEnabled(false)` 统一调用 `bookSourceServiceProvider.clearSession` 清理会话并取消在途请求；`downloadAndImport` 传入 `expectedExtension`。 |
| `pubspec.yaml` / `lib/core/update/app_update_service.dart` / `README.md` | 同步 | 版本更新为 `1.7.4+19`（无 BOM），同步 `fallbackVersionName='1.7.4'` / `fallbackBuildNumber=19` 与 `README.md` 版本演进说明。 |
| `test/v174_review_cases_test.dart` | 新增 | 原样复制 `E:\Folilume-audit-173\src\review_cases.dart`（未弱化任何断言）。 |
| `test/zlibrary_source_test.dart` | 纳入并增强 | 将旧 5 字节 ZIP 占位正向测试升级为合法最小 EPUB 归档（保留原请求路径与字节一致性断言），新增 5 字节截断 ZIP 负例与无凭据合成导入用例。 |
| `test/v174_stability_fault_test.dart` | 新增 | 覆盖 A–F 全分支故障注入、真实临时 `LibraryStore` 端到端下载入库验证、有界详情补全与异常脱敏测试。 |
| `test/app_update_service_test.dart` | 补充 | 保留既有测试并新增 `v1.7.3+18` 识别 `Folilume-v1.7.4+19.apk`（跳过 QA 包）及备用版本常量校验。 |

---

## 3. 六项必修复问题与补充项前后对照

| 编号 | 问题与故障输入 | 未修基线实测（重放） | v1.7.4 修复方案与实测结果 |
|---|---|---|---|
| **A · P1-01** | 迟到登录响应在清除会话/换号/停用/删除/取消后重新写入 `Set-Cookie` 或 JSON `remix_*` Cookie，甚至继续后续请求。 | **FAIL**：`v174_review_cases_test.dart` 用例 A 失败，清会话后 `cookieHeaderFor` 非空。 | 登录前固定 `startEpoch` 与 `accountFingerprint`；响应后、解析前、写 Cookie 前及每一后续步骤前核对 epoch/账号/取消状态；`Set-Cookie` 与 `setScriptCookie` 均传 `expectedEpoch`；`clearSession`/`toggleEnabled(false)`/`removeSource` 立即取消在途请求。**PASS**：A 原始用例 + 清除/A→B 换号/停用/删除/取消 5 项故障测试全部通过，B 账号会话不受旧 A 响应影响。 |
| **B · P1-03** | 会话登录源在封面加载（发现页/首页/轮播/重试/缓存快照/封面下载）时仍从 `authUsername`/`authPassword` 派生 `Authorization: Basic`。 | **FAIL**：`v174_review_cases_test.dart` 用例 B 失败，返回含 `Authorization` 头。 | 抽出无副作用 `SourceAuthPolicy.allowsBasicAuth` 供 `ImageRequestHeaders` 与 `BookSourceService` 共用；会话源拒绝 Basic 派生并剥离过期 Basic/跨源/降级私密头；保留普通 OPDS/customJson 的同源 Basic 认证。**PASS**：B 原始用例 + 全入口/跨源/降级/普通 Basic 正反例 + 真机 `QA Basic认证` OPDS 目录/封面/文件正向验证全过。 |
| **C · P2-01** | HTTP 200 HTML 登录页、伪装 MIME、错误 JSON、空包、截断包（如 5 字节 ZIP 头）被当成有效书籍字节返回。 | **FAIL**：`v174_review_cases_test.dart` 用例 C 失败，HTML 被接收为非空书籍字节。 | `BookPayloadValidator` 统一校验直返与二跳下载：拒绝非 2xx/204、空体、超限、`Content-Length` 截断、HTML/登录页/伪装 MIME、错误 JSON/XML，并按格式校验容器结构（`ZipDecoder` 验证 EPUB/DOCX/CBZ/ZIP、`%PDF-`+`%%EOF` 等）。**PASS**：C 原始用例 + 9 类直返/二跳非法载荷负例 + 合法 EPUB/PDF/TXT 正例 + 真实 `LibraryStore` 临时库端到端 `downloadAndImport`（拒绝导入不写库、不改既有书与 0.42 进度、零临时文件残留）+ 真机 HTML 登录页与截断 EPUB 拒绝入库全过。 |
| **D · P1-02** | HTTP 明文地址仍发出含凭据 POST；脚本 Cookie 默认 `secure: false`；`resolve` 允许绝对路径切换目标或降级重定向。 | **FAIL**：`v174_review_cases_test.dart` 用例 D 失败，向 `http://books.invalid` 实际发出了请求。 | `SourceAuthPolicy.resolveHttpsSameOriginEndpoint` 与 `validateSessionTargetUri` 严格校验 `https`、精确 host 与有效端口，发送前拦截明文 HTTP、协议相对地址、越界路径、非预期端口及降级/跨源重定向（拒绝时目标收到 **0 个请求**）；登录产生的 `Set-Cookie` 与脚本 Cookie 强制 `secure: true`；允许二跳合法 HTTPS 公开文件 CDN 且彻底剥离 `Cookie`/`Authorization`/`Origin`/`Referer`；普通无凭据 HTTP 书源保持可用。**PASS**：D 原始用例 + 全套反证测试 + 真机 `QA明文登录拦截` 实测拒绝且 `/eapi/` 命中 `0` 次全过。 |
| **E · P1-04** | 对整条 `baseUrl` 做 `z-lib.`/`z-library.` 子串匹配导致普通 `customJson` 书源被误切 POST。 | **FAIL**：`v174_review_cases_test.dart` 用例 E 失败，预期 `GET` 实际发 `POST`。 | 优先按 `ruleJson["engine"] == "zlibrary"` 显式识别；显式其他引擎或损坏 `ruleJson` 不切换；仅在无 `engine` 字段时启用严格历史兼容（精确已知 HTTPS 域名/子域 + 同源 `/eapi/book/` 路径）。**PASS**：E 原始用例 + 路径/查询串/近似前缀后缀主机/损坏 JSON/其他引擎 6 组反证全保 `GET` 与原参数且请求次数为 1。 |
| **F · P2-02** | POST 使用固定 30s 超时且不可中止，100ms 预算面对 240ms 延迟仍成功返回空列表；`send` 与读流各自吃满固定超时。 | **FAIL**：`v174_review_cases_test.dart` 用例 F 失败，返回 `[]` 而非 `TimeoutException`。 | 统一 `_sendWithSessionDetailed`：GET/POST 共用 `AbortableRequest`（同时挂接取消信号与截止定时器）、`_raceAbortOrTimeout` 与 `_readStreamBytesBounded`，发送、读流、登录、搜索、补全与下载共享剩余预算，零吞没 `RequestCancelledException`/`TimeoutException`/`OfflineModeBlockedException`。**PASS**：F 原始用例 + 慢头/慢流/中途取消/中途离线/容量为 1 限流队列防自锁/队列释放与后续恢复 + 真机 6 源并发检索中途停止慢源与立即恢复全过。 |
| **补充项 1** | 缺失格式时串行请求放大（最高 100 次）且异常吞没；Z-Library 网页 `href` 末尾 `.html` 在回退猜扩展名时误判为 `html`。 | 存在串行放大与 `.html` 误判风险。 | 对缺失格式按 `(id, hash)` 去重，限额上限默认 8 条（限流源 4 条）、受控小并发（≤3，限流源 1），剩余预算不足自动跳过且不吞取消/超时/离线异常；修复 `_guessExtension` 不把 `.html` 详情链接当作 `html` 书籍格式。**PASS**。 |
| **补充项 2** | 异常或诊断文本可能回显密码、Cookie 或签名 URL 查询参数。 | 缺少适配器错误脱敏。 | `SourceAuthPolicy.redactSensitiveText` 在抛出异常前统一脱敏账号、密码、Cookie、Basic/Bearer 与 URL 查询参数。**PASS**。 |

---

## 4. 自动化与干净副本验证记录

### 4.1 开发副本（`E:\Folilume-dev-174`）

| 验证项 | 执行命令 | 实测结果 |
|---|---|---|
| 未修基线 A–F 重放 | `flutter test --no-pub -r expanded test/v174_review_cases_test.dart` | **0 passed / 6 failed**（A–F 与 `cases.log` 完全一致） |
| 修复后静态分析 | `dart analyze lib test` | **No issues found!**（退出码 `0`） |
| 原始审查用例 A–F | `flutter test --no-pub -r expanded test/v174_review_cases_test.dart` | **6 passed / 0 failed** |
| Z-Library 与故障注入专项 | `flutter test --no-pub -r expanded test/zlibrary_source_test.dart test/v174_stability_fault_test.dart test/app_update_service_test.dart` | **33 passed / 1 skipped（本地 `exports/Z-Library_书源.json`） / 0 failed** |
| Flutter 全量测试（无私有样本） | `flutter test --no-pub --timeout 60s -j 2 -r expanded` | **294 passed / 5 skipped / 0 failed**（完整日志留于仓库外 scratch） |
| 本地私有样本补跑（临时只读挂接后立即解除） | `flutter test --no-pub -j 1 -r expanded test/ported_manga_sources_test.dart test/source_packs_explore_test.dart test/zlibrary_source_test.dart` | **11 passed / 0 skipped / 0 failed**（覆盖全部 5 项私有 `exports/*.json` 用例；与全量去重合计 **299 passed / 0 failed / 0 skipped**） |
| Android 原生 JVM 单元测试 | `.\gradlew.bat :app:testDebugUnitTest --offline`（JDK 17） | **BUILD SUCCESSFUL**；JUnit XML 核对：`MangaWebEngineCancelSchedulerTest` (5/0/0/0)、`MangaWebEngineCookieTest` (2/0/0/0)、`MangaWebEngineRuleReplayTest` (5/0/0/0)、`MangaWebEngineUaTest` (4/0/0/0)，合计 **16 passed / 0 failures / 0 errors / 0 skipped** |
| 空白/换行规范检查 | `git diff --check` | 退出码 `0` |

> **干净副本 5 项条件跳过明细（均未计入干净副本 294 通过数）**：
> 1. `test/ported_manga_sources_test.dart`：`exports/开源解析移植_Venera.json`
> 2. `test/source_packs_explore_test.dart`：`exports/日漫图源_整理.json`
> 3. `test/source_packs_explore_test.dart`：`exports/图源_可用整理.json`
> 4. `test/source_packs_explore_test.dart`：`exports/图源_完整848_适配.json`
> 5. `test/zlibrary_source_test.dart`：`exports/Z-Library_书源.json`（另已新增永久可运行的无凭据合成导入测试 `Synthetic credential-free Z-Library JSON imports cleanly`）

### 4.2 候选 SHA 全新干净副本复验（`E:\Folilume-verify-174` @ `df44fb394970817a6e1bb32b675e4b4191b35696`）

| 验证项 | 实测结果 |
|---|---|
| `dart analyze lib test` | **No issues found!** |
| `flutter test --no-pub --timeout 60s -j 2 -r expanded` | **294 passed / 5 skipped / 0 failed** |
| `.\gradlew.bat :app:testDebugUnitTest --offline` | **16 passed / 0 failures / 0 errors / 0 skipped** |
| 隔离 Release QA 构建（仅进程内 `$env:LUMINA_APP_ID_SUFFIX = '.qa174'`） | `flutter build apk --release --no-pub` 成功（157.5s），产物 `Folilume-v1.7.4+19-qa174.apk`（90,510,133 字节） |
| `aapt.exe dump badging` 包名/版本核验（候选） | 精确包名 `com.luminaread.lumina_read.qa174`，`versionCode='19'`，`versionName='1.7.4'`，`application-label:'Folilume'`，SHA-256 `4024F2863A6EFF7EBE387E92668BD758A0EC8E42FFCE37B8C3C4C3EF884E3153` |
| `aapt.exe dump badging` 包名/版本核验（基线升级源） | 精确包名 `com.luminaread.lumina_read.qa174`，`versionCode='18'`，`versionName='1.7.3'`，`application-label:'Folilume'`，SHA-256 `1ADD8FAE7D687DE4FBE1798BAA7A97EAFD31823BB37177CC8BA342054DA40D44` |
| `apksigner verify --print-certs` | 沿用现有 `Android Debug` 证书（SHA-256 `7596f3285e391cf54494b0b2a3a0124a15885ffc27864561f0d669ccad4a809d`），签名配置零变更 |

---

## 5. 实体真机隔离包（`.qa174`）完整验收记录

### 5.1 测试设备、环境隔离与正式应用保护

- **实体设备**：`vivo V2454A`（`product:PD2454`, serial `10AF5P270E003FB`），Android `17`（API `37`），`arm64-v8a`，当前用户 `USER=0`，屏幕 `1080×2376`，显示模式 `mActiveModeId=4`（支持 `60 / 90 / 120 Hz` 动态刷新，测试窗口实测活跃刷新周期 `11.11 ms` = **`90.0 Hz`**）。
- **构建类型**：无探针、无测试钩子的真实 **Release** 隔离包（`com.luminaread.lumina_read.qa174`）。
- **受控测试服务**：本地回环 Python 服务 `127.0.0.1:18740` 经单一端口映射 `adb reverse tcp:18740 tcp:18740` 接入，仅含合成 EPUB/TXT/PNG、合成 5 核心源（`qa_core.json`）及合成千源包（`qa_1000.json`），零真实账号、零私有书源、未切换手机网络/代理、未安装自签根证书。
- **正式应用 `com.luminaread.lumina_read` 测试前后只读核对（100% 未变更）**：

| 检查时机 | `versionName` | `versionCode` | `firstInstallTime` | `lastUpdateTime` | 结果 |
|---|---|---|---|---|---|
| 开工只读基线 | `1.7.3` | `18` | `2026-12-26 01:13:33` | `2026-12-28 23:09:25` | 已记录 |
| 升级 `.qa174` 后复核 | `1.7.3` | `18` | `2026-12-26 01:13:33` | `2026-12-28 23:09:25` | 完全一致 |
| 全部测试与清理结束后终核 | `1.7.3` | `18` | `2026-12-26 01:13:33` | `2026-12-28 23:09:25` | **完全一致** |

### 5.2 同后缀原地升级验证（`v1.7.3+18` → `v1.7.4+19`，`com.luminaread.lumina_read.qa174`）

| 验收项 | 升级前（`v1.7.3+18 .qa174`） | 升级后（`v1.7.4+19 .qa174`，`adb install -r`） | 结论 |
|---|---|---|---|
| 应用安装版本 | `versionCode=18`, `versionName=1.7.3`（`firstInstallTime=2026-12-29 21:50:11`） | `versionCode=19`, `versionName=1.7.4`（`firstInstallTime` 不变，`lastUpdateTime=2026-12-29 21:58:31`） | **PASS** |
| 合成小说与阅读进度 | `合成星海奇航`（EPUB），书架显示 **27%**，阅读至 `第 1 章 星海观测` 第 `4 / 5` 页 | 书架保留 `全部 (2)`，进度仍为 **27%**；打开直接续读至 `第 1 章 星海观测` 第 `4 / 5` 页（第 13–17 段） | **PASS** |
| 书签与摘录 | 1 条：`合成星海奇航 · 第 1 章 星海观测`（`第1章第13段：这是一段用于 Folilume v1.7.4 真机隔离验收的合成测试文本…`） | `书签与摘录` 完整保留同一书签与摘录正文 | **PASS** |
| 合成漫画、追更与离线章节 | `合成星尘漫记`（在线漫画，25%），`追更 (1)`，`离线 (1章)`（`第 1 话 星尘分镜`，2/2 页，`8.2 KB`） | `漫画书架 (1)`、`25%`、`追更 (1)`、`离线 (1章)`（`8.2 KB · 断网可读`）全部保留；受控服务章节由 2 话增至 3 话后，点击 `刷新全部` 成功检出 `最新：第 3 话 星尘分镜` | **PASS** |
| 书源配置 | `qa_core` 组 `5` 条书源 | `书源管理 (5)` 完整保留 | **PASS** |

### 5.3 核心入口、鉴权、载荷校验、取消恢复与离线零请求实测

全部操作均经由真实 Release UI 入口（发现页、图源首页、书源详情、加入书架、漫画离线面板）执行：

| 测试场景 | 实测 UI 行为与受控服务端计数 | 结论 |
|---|---|---|
| **HTML 伪装页拒绝导入** | 在 `QA普通JSON` 首页点击 `伪装登录页测试书`（`200 text/html` 登录页）`加入书架` → 弹出错误提示 `加入失败：InvalidBookPayloadException: 服务端返回了 HTML 页面（可能未登录或会话已失效），非电子书文件`；书架仍保持 `全部 (2)`，既有 `合成星海奇航`（27%）未受影响。 | **PASS** |
| **截断 ZIP 拒绝导入** | 点击 `截断文件测试书`（5 字节 `50 4B 03 04 01`）`加入书架` → 弹出错误提示 `加入失败：InvalidBookPayloadException: EPUB 文件头损坏或被截断（非完整 ZIP 容器）`；书架仍为 `全部 (2)`。 | **PASS** |
| **普通 Basic Auth OPDS 正向兼容** | 在 `QA Basic认证` 首页加载 `Basic授权合成书` 并 `加入书架`，于书架打开正文 `第一章 合成授权书目`（`1 / 8` 页）正常可读；受控服务端计数：`basic_auth_ok_catalog=1`、`basic_auth_ok_cover=2`、`basic_auth_ok_file=1`、`basic_auth_rejected=0`。 | **PASS** |
| **HTTP 特殊会话源明文拒绝** | 在 `QA明文登录拦截`（HTTP 地址 + `engine: zlibrary` + 合成假凭据）进入首页 → 明确拦截显示 `加载失败：SourceSecurityException: Z-Library 书源地址 拒绝明文 HTTP，仅允许 HTTPS`；受控服务端计数 **`eapi_login_hits = 0`**。 | **PASS** |
| **书源详情清会话与切账号 UI** | 在 `QA明文登录拦截` 书源详情页点击 `清除本源会话` → 确认 `清除会话` → 提示 `已清除 QA明文登录拦截 的运行期会话`；在 `访问认证` 编辑修改用户名并保存后重触发首页，仍拦截且 **`eapi_login_hits = 0`**，无崩溃。 | **PASS** |
| **并发搜索中途取消与立即恢复** | 1,005 源状态下在 `全局并发搜书` 选择 6 个预设源（5 个快速源 + 1 个 6s 延迟源 `QA慢响应取消`）发起搜索 → 服务端 `/plain/search=5`、`/slow/search=1`，UI 显示 `并发检索中（5 / 6 个书源）· 已发现 15 本`；4.33s 时点击 `停止` → 立即切换为 `已停止检索（已完成 5 / 6 个书源 · 已发现 15 本）` 且已得 15 本结果完整保留；随即切回单源进入 `QA普通JSON` 首页，`合成星海奇航` 立即加载成功（调度队列已释放、无卡死）。 | **PASS** |
| **离线模式冷启与零请求增量** | 在 `离线下载与阅读` 开启 `离线模式` → 仅对 `com.luminaread.lumina_read.qa174` 执行 `am force-stop` → 重置受控服务计数为 `0` → 冷启动 `.qa174` → 离线打开 `合成星尘漫记` 第 1 话（`第 1 话 星尘分镜 · 第 1 / 2 页`）正常显示，且 `离线下载本章` 按钮自动置灰禁用；再切换至发现页尝试进入 `QA普通JSON` 首页及在 `QA慢响应取消` 输入 `1234` 发起搜索，均明确拦截提示 `当前处于离线模式，已禁止发起外网请求`；最终核对受控服务端计数：**`total_requests = 0`（请求增量严格为 0）**。 | **PASS** |

### 5.4 千图源发现页 Release 性能与交互回归（1,005 条合成书源）

- **批量导入**：经 `书源管理` 导入 `qa_1000.json`（1,000 条合成书源），预览确认后批量导入耗时 **`4.3 s`** 自动完成，发现页更新为 `书源管理 (1005)`。
- **预设筛选与分组折叠**：在 `全局并发搜索预设书源`（1,005 源）输入 `0888` 即时筛出 `qa_1000 · 已选 0 / 1` 与 `QA千源定位目标-0888`；点击 `清空预设` 归零（0 请求）；点击 `推荐前 5 个` 并折叠 `qa_1000` 组后可顺畅勾选 `qa_core` 组书源。
- **找图源单源选中**：在 `单源浏览` 点击 `找图源` 检索 `0888` 并点击 `QA千源定位目标-0888`，立即将该源置顶至单源首位并切换搜索框提示为 `在「QA千源定位目标-0888」中搜索书名…`。
- **真机 Release 帧时实测（`vivo V2454A` · `1080×2376` · 活跃 `90.0 Hz` / `11.11 ms` 周期 · Release 构建）**：

| 测量场景与采集方式 | 活跃帧数 / 样本 | P50 | P90 | P95 | P99 | 最大活跃帧间隔 / 渲染耗时 | 卡顿 / 超 16.7ms / 异常 |
|---|---|---|---|---|---|---|---|
| **多源并发结果卡竖向 + 横向滚动**（1,005 源常驻，5 源 15 本真实卡片，Impeller `SurfaceFlinger --latency`） | 63 呈现帧（62 活跃间隔） | `11.06 ms` | `11.07 ms` | **`11.07 ms`** | `11.07 ms` | **`11.07 ms`** | `>16.7ms`: **0** · `>25ms`: **0** |
| **1,005 源 `找图源` 列表连续快速滑动**（Impeller `SurfaceFlinger --latency`） | 62 呈现帧（61 活跃间隔） | `11.06 ms` | `11.07 ms` | **`11.07 ms`** | `11.07 ms` | **`11.07 ms`** | `>16.7ms`: **0** · `>25ms`: **0** |
| **1,005 源单源横条 + 弹窗交互切换**（HWUI `dumpsys gfxinfo framestats`） | 84 帧 | `2.00 ms` | `2.75 ms` | **`3.15 ms`** | `4.63 ms` | **`4.63 ms`**（渲染耗时） | Janky: **`0 (0.00%)`** · Missed Vsync: **0** · Slow UI: **0** |
| **Logcat 崩溃 / 异常检查**（`logcat -d *:E` 过滤包名/Flutter/AndroidRuntime） | — | — | — | — | — | — | **0 条错误或未捕获异常** |

### 5.5 测试后环境清理确认

1. 已停止本地受控 QA 服务（`127.0.0.1:18740`）。
2. 已执行 `adb reverse --remove tcp:18740`，确认 `adb reverse --list` 为空。
3. 已仅删除本次创建的 `/sdcard/Download/FolilumeQA174` 与 `/sdcard/qa174_ui.xml`。
4. 已仅卸载隔离测试包 `com.luminaread.lumina_read.qa174`（`Success`），确认 `pm list packages | Select-String luminaread` 仅余正式包 `com.luminaread.lumina_read`。
5. 已终核正式包 `com.luminaread.lumina_read` 元数据与测试前逐字段完全一致。

---

## 6. 仓库外证据路径、明确未测项与残留风险

### 仓库外证据文件（未提交至 Git 仓库）
- 全量 Flutter 测试日志（开发副本）：`C:\Users\16896863\.gemini\antigravity\brain\a802e72a-0118-4d49-9a46-4ea27bc7ee70\scratch\v174-full-flutter-test.log`
- 全量 Flutter 测试日志（候选 SHA 干净副本）：`C:\Users\16896863\.gemini\antigravity\brain\a802e72a-0118-4d49-9a46-4ea27bc7ee70\scratch\v174-clean-clone-flutter-test.log`
- 受控测试服务与真机自动化脚本：`C:\Users\16896863\.gemini\antigravity\brain\a802e72a-0118-4d49-9a46-4ea27bc7ee70\scratch\v174_qa_server.py`、`qa174_uiauto.py`、`qa174_phase3_flows.py`、`qa174_phase3b.py`、`qa174_phase4_perf1000.py`、`qa174_final_cancel_scroll.py`
- 隔离包产物（仓库外独立构建目录）：`E:\Folilume-verify-174\build\app\outputs\flutter-apk\Folilume-v1.7.4+19-qa174.apk`、`E:\Folilume-base-173\build\app\outputs\flutter-apk\Folilume-v1.7.3+18-qa174.apk`

### 明确未测项与证据局限
1. **真实公网第三方 HTTPS Z-Library 登录后搜索/二跳 CDN 下载链路**：遵循零真实账号、不接触私有生产服务、禁止关闭 TLS 校验及不在私人手机安装自签根证书的安全要求，本次未在真机向真实第三方 Z-Library 生产站点发起外发登录；该链路的完整 HTTPS 登录、迟到响应拦截（A）、封面零 Basic（B）、降级/跨域重定向拦截与 HTTPS 公开 CDN 剥离私密头（D）、POST 预算中止（F）由进程内 `MockClient` 自动化测试（`test/v174_review_cases_test.dart`、`test/zlibrary_source_test.dart`、`test/v174_stability_fault_test.dart`）覆盖，真机侧实际覆盖了 HTTP 明文拦截（0 外发）、普通 Basic OPDS 正向、HTML/截断载荷拒绝、清会话/切号 UI、并发取消恢复、离线零请求与升级兼容。
2. **Windows / macOS 桌面端真机 GUI 实测**：本次交付范围以 Android 隔离真机与 Dart/Flutter + Android JVM 自动化为主，未在 macOS 物理机上运行桌面端 GUI 手工回归（且 `macos/` 与 `windows/` 目录零改动）。

### 残留风险
- **非标准损坏 EPUB 的严格拒绝**：对于历史上缺少合法 ZIP EOCD 结构的轻度损坏 EPUB/CBZ 响应，新 `BookPayloadValidator` 会明确拒绝入库而非静默写入损坏文件（符合 C · P2-01 安全目标）。

---

## 7. 独立复审命令

```powershell
# 在全新克隆中复核基线、候选代码提交与文档提交关系
git clone https://github.com/imprprpr/Folilume.git Folilume-review-174
Set-Location .\Folilume-review-174
git log 1177f9389e5fbb4ae21bd6a6c03a2d0e5da82564..HEAD --oneline
git diff df44fb394970817a6e1bb32b675e4b4191b35696..HEAD --stat
git diff 1177f9389e5fbb4ae21bd6a6c03a2d0e5da82564..df44fb394970817a6e1bb32b675e4b4191b35696 -- android/ macos/ windows/

# 静态分析与自动化全量复验
flutter pub get --offline
dart analyze lib test
flutter test --no-pub -r expanded test/v174_review_cases_test.dart
flutter test --no-pub -r expanded test/zlibrary_source_test.dart test/v174_stability_fault_test.dart test/app_update_service_test.dart
flutter test --no-pub --timeout 60s -j 2 -r expanded
git diff --check

# Android 原生引擎单元测试
Set-Location .\android
.\gradlew.bat :app:testDebugUnitTest --offline
```
