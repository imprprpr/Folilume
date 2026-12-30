> 此文档记录第二轮本地候选，已省略设备序列号和个人目录。其慢搜索取消记录仅能证明恢复成功，实际点击停止的证据见第三轮验收。第三轮另修复了复审发现的边界问题。

# Folilume v1.7.4+19 第二轮稳定性修复验收报告

## 1. 候选定位与提交范围

- **独立开发仓库路径**：`E:\Folilume-dev-174-r2`
- **本地开发分支**：`repair/v1.7.4-round2`
- **交接基线 SHA**：`92244382539c03f6fdbe55205678cba486d11689`（与远端 `origin/main`、`origin/release/v1.7.4`、`HEAD` 一致；远端无 `v1.7.4` 标签）
- **被测代码候选完整 SHA**：`34bec69c17a3c7efc1e05757a488ed6fe529629d`
- **文档追加提交声明**：本报告 `docs/verification-v1.7.4-round2.md` 作为独立文档提交追加于 `34bec69c17a3c7efc1e05757a488ed6fe529629d` 之上，`git diff 34bec69c17a3c7efc1e05757a488ed6fe529629d..HEAD --stat` 仅包含本验收文档。
- **版本号与签名冻结**：版本保持 `1.7.4+19`（`pubspec.yaml` 0 改动）；`git diff 92244382539c03f6fdbe55205678cba486d11689 34bec69c17a3c7efc1e05757a488ed6fe529629d -- android/ macos/ windows/ pubspec.yaml` 为 **0 行差异**（Kotlin 书源内核、Android 签名配置、密钥库、正式包名与更新地址均未改动）。
- **只读与交付边界**：未修改 `E:\Lumina Read`（保持 `release/v1.7.2` @ `97efdd1` 及用户未提交修改原状）、`E:\Folilume-dev-174`、`E:\Folilume-audit-173`、`E:\Folilume-review174`；未合并 `main`，未推送 GitHub，未创建标签，未发布 Release；未提交任何私有样本、凭据、APK、探针或临时复现脚本。

### 逐提交清单（`9224438..34bec69`）

| 提交 SHA | 归属 | 变更文件 | 摘要 |
|---|---|---|---|
| `075c895ab8120c52b2b27c9bfcc4d563a0311f8e` | **A · P1** | `lib/core/sources/source_auth_policy.dart`, `lib/core/sources/book_source_service.dart`, `lib/core/sources/adapters/zlibrary_source_adapter.dart`, `lib/features/discover/discover_providers.dart`, `lib/features/discover/source_home_screen.dart`, `lib/features/discover/source_transfer.dart`, `test/v174_r2_a_session_lifecycle_test.dart` | 入队前同步捕获 `SourceOperationScope`（epoch/账号指纹/持久化作用域/子令牌）、注册唯一句柄防嵌套早注销、引入删除墓碑与显式 `isTemporaryPreview`、Provider 写盘前立即失效、`SourceHomeScreen` 实时解析书源状态并取消旧请求。 |
| `3d938bf3fcf6fbe84647d70b3e7285b0de0bb388` | **B · P1** | `lib/core/sources/image_request_headers.dart`, `lib/core/sources/scoped_network_image.dart`, `lib/core/sources/book_source_service.dart`, `lib/core/offline/offline_download.dart`, `test/v174_r2_b_image_credential_isolation_test.dart` | 修复 `ImageRequestHeaders.resolve` 跨端口/HTTP 回填 Cookie；补齐 `ResolvedImageRequest.headersForHop` 与大小写去重；重写 `ScopedNetworkImage` 直接使用 `HttpClient` + `followRedirects=false` 手动逐跳剥离跨源/跨端口/降级/反弹跳凭据；同步改造 `probeImageForDiagnostics`、`_sendWithRedirectsOnce` 与 `OfflineDownloadManager._downloadSinglePage`。 |
| `f03b0a9ef32f1c7adbe463ef6a0796954702db73` | **C · P1** | `lib/core/sources/adapters/book_payload_validator.dart`, `lib/core/sources/book_source_service.dart`, `lib/core/sources/adapters/zlibrary_source_adapter.dart`, `test/v174_r2_c_payload_and_import_test.dart` | 拒绝 HTTP 206 及残缺 `Content-Range`；区分 `Content-Encoding` 传输压缩与未压缩 `Content-Length`；严格校验 EPUB `META-INF/container.xml -> rootfile -> OPF -> manifest/spine -> 可读章节`；加固 DOCX/CBZ/CBT 校验；大文件（`>= 2 MiB`）采用延迟 Central Directory 读取并 `compute` 移出 UI 线程。 |
| `41bef58893183ac9b2d64b978a72ebb3fe546765` | **E · P2** | `lib/core/sources/source_auth_policy.dart`, `test/v174_r2_e_legacy_routing_test.dart` | 只要 `ruleJson` 包含 `engine` 键，仅精确字符串 `"zlibrary"` 路由至特殊适配器（`""`/空白/`null`/非字符串/其他值一律保持普通 GET）；历史兜底仅限无 `engine` 键时的精确根域或单级直属子域（拒绝 `a.b.z-lib.org`）。 |
| `36d756a9cd931e4d62068e3f0aa9692cf47c5e1c` | **F · P2** | `lib/core/sources/source_auth_policy.dart`, `lib/core/sources/book_source_service.dart`, `lib/features/discover/discover_providers.dart`, `test/v174_r2_f_cancel_budget_commit_test.dart` | `downloadOptionalCover` 透传 `RequestCancelledException`、`OfflineModeBlockedException` 与父预算耗尽的 `TimeoutException`（仅封面子预算超时或 404 时降级 `null`）；流读取超时/超限主动触发 `AbortableRequest.abortTrigger` 断开底层 TCP 连接；`DiscoverNotifier.downloadAndImport` 在封面前及 `importDownloadedBytes` 落库前二次核验令牌/离线/书源生命周期。 |
| `34bec69c17a3c7efc1e05757a488ed6fe529629d` | **额外回归修复** | `lib/features/discover/source_home_screen.dart` | 全量测试检出 `v142_n4_n6_cancel_scheduler_test.dart` 中直接推入 `SourceHomeScreen` 时 `bookSourcesProvider` 尚未完成首次水合而被误判已删除；在 `_load` 首行增加 `await ref.read(bookSourcesProvider.notifier).ready`（3 行），兼顾冷启深链与删源拦截。 |

### 独立复审检出命令

```powershell
git clone --no-hardlinks E:\Folilume-dev-174-r2 E:\Folilume-r2-review
Set-Location E:\Folilume-r2-review
git checkout --detach 34bec69c17a3c7efc1e05757a488ed6fe529629d
git diff --check 92244382539c03f6fdbe55205678cba486d11689 HEAD
git diff 92244382539c03f6fdbe55205678cba486d11689 HEAD -- android/ macos/ windows/ pubspec.yaml
```

---

## 2. 独立反例基线重放与修复后对照

独立复审脚本来源：`E:\Folilume-review174\src\`（只读核对 SHA-256 后分别在基线 `9224438` 独立副本与最终代码候选 `34bec69` 独立副本重放，未提交至仓库）。

| 脚本 | 源文件 SHA-256 | 基线 `9224438` 结果 | 候选 `34bec69` 结果 | 脱敏日志路径 |
|---|---|---|---|---|
| `review_cases.dart` | `5D4D52BC37E05A342F8FF10F06C7E66DF03F16195E424E2A11453D26E282CC18` | **PASS**（6/6，exit=0） | **PASS**（6/6，exit=0） | `baseline_review_cases.log` / `final_34bec69_review_cases.log` |
| `review_queue.dart` | `67A6A950CFAC7D9A9ACFD9E28FB5DE3FF6AD3684AFEEF8488B59A176D8750AC4` | **FAIL**（0/2，exit=1；`remove=false/true` 均发出 `/eapi/user/login` + `/eapi/book/search` 且 `restored=true`） | **PASS**（2/2，exit=0；两种模式均抛 `RequestCancelledException`，`paths=[] restored=false`） | `baseline_review_queue.log` / `final_34bec69_review_queue.log` |
| `review_more.dart` | `EFBEF8345BD20E778363249BD99D27D2D4C76E464B1BA32AB7669FECFC179059` | **FAIL**（0/8，exit=1；8 项全部复现失败） | **PASS**（8/8，exit=0；8 项全部转绿） | `baseline_review_more.log` / `final_34bec69_review_more.log` |
| `review_import.dart` | `147CF8C8F96BE6AF2E691F8A8B9FF5C15D10FEE5F892BF461BDF8624A7D16C12` | **FAIL**：接受伪 EPUB（`provider accepted fake epub`，书库 1 -> 2） | **拦截成功**：在 `ZLibrarySourceAdapter.downloadBytes` 落库前即抛 `InvalidBookPayloadException: EPUB 缺少 META-INF/container.xml 容器清单，拒绝导入伪装归档`（注：脚本该用例未包裹 `expectLater(throwsA)`，故以抛出目标异常退出，未进入 `fail('provider accepted fake epub')` 且零写库） | `baseline_review_import.log` / `final_34bec69_review_import.log` |

---

## 3. 五项问题矩阵与 D 项回归

| 编号 | 基线反例输入与失败表现 | 根因 | 生产修复路径 | 永久回归测试（正/反例） | 修复前后结果 | 真机证据（`.qa174r2` Release） | 残留风险 |
|---|---|---|---|---|---|---|---|
| **A · P1**（排队/同拍清会话、切号、停用、删除、删后重建、旧页引用） | `review_queue.dart`（同拍未调度前 `clearSession` 仍发 login+search 并 `restored=true`）；`review_more.dart`（`hasPersistedSource=false` 误判为未保存预览继续发请求）。 | `searchOrBrowse`/`downloadBytes` 在 `_scheduler.run` 回调内才捕获 epoch 并注册令牌；同令牌嵌套注销会提前清除外层跟踪；`hasPersistedSource=false` 误走预览豁免；`BookSourcesNotifier` 写盘后才清会话；`SourceHomeScreen` 长期持有旧 `widget.source`。 | `source_auth_policy.dart` 新增 `SourceOperationScope`；`book_source_service.dart` 在入队前同步捕获 epoch/账号指纹/持久化作用域并注册唯一 `_TrackedTokenEntry` 句柄，引入 `_deletedSourceIds` 墓碑与显式 `isTemporaryPreview`；`zlibrary_source_adapter.dart` 在详情补全与二跳下载全程校验 `validateScope()`；`discover_providers.dart` 增加 O(1) `bookSourcesByIdProvider` 并在写盘前立即取消/失效；`source_home_screen.dart` 按 `bookSourcesByIdProvider` 实时解析并监听会话/删除变化。 | `test/v174_r2_a_session_lifecycle_test.dart`（7 用例覆盖同拍 `remove=false/true`、删除后永不误判预览 vs 显式临时预览、容量 1 满队列 5 种生命周期变更 [`clear`/`disable`/`delete`/`switch_account`/`delete_and_recreate_same_id`]、详情补全中途失效、二跳下载中途失效、`SourceHomeScreen` 删源后零污染 UI 回归）+ `test/v174_review_cases_test.dart` A + `test/v171_r2_batch1_auth_offline_test.dart` | **FAIL -> PASS**（`review_queue` 2/2、`review_more` deleted scope PASS、新增 7 用例 + 既有 32 回归全过） | `QA明文登录拦截` 详情页执行 `清除本源会话` 与 `编辑账号(_b)` 保存均成功生效无崩溃；`QA慢响应取消` 取消后立即切回 `QA普通JSON` 恢复加载。排队同拍竞态由自动化与独立脚本精确覆盖。 | 显式 `isTemporaryPreview: true` 仅用于临时未落盘试测；生产持久化源全部走严格作用域检查。 |
| **B · P1**（图片跨端口、HTTP、重定向、重试与快照凭据隔离） | `review_more.dart`：`https://books.invalid:8443/c.jpg` 仍带 `Cookie`；`http://books.invalid/c.jpg` 仍带手工 `Cookie`；`ScopedNetworkImage` 委托 Flutter `NetworkImage` 自动跟 302 转发 `Cookie`/`Authorization`。 | `image_request_headers.dart` 剥离后仍无条件查 `cookieStore.cookieHeaderFor`（RFC 6265 忽略端口，HTTP 手工 Cookie `secure=false`）；`scoped_network_image.dart` 委托默认 `followRedirects=true`；`probeImageForDiagnostics` 与 `offline_download.dart` 未手动逐跳洗头。 | `image_request_headers.dart` 对会话源仅在严格 HTTPS 同源同有效端口（含 `:443`）才允许查 Cookie 并禁止 Basic；普通源同样拦截 HTTPS->HTTP 降级与同主机跨端口 Cookie/Auth，补齐大小写去重与 `ResolvedImageRequest.headersForHop`；`scoped_network_image.dart` 改用 `HttpClient` + `followRedirects=false` 逐跳洗头并锁存跨源剥离；同步加固 `probeImageForDiagnostics`、`_sendWithRedirectsOnce` 与 `OfflineDownloadManager._downloadSinglePage`。 | `test/v174_r2_b_image_credential_isolation_test.dart`（6 用例覆盖 `:443` 放行、`:8443`/HTTP/降级/兄弟子域/跨域/大小写重复头/重试/旧快照，以及真实双端口回环 `HttpServer` + `HttpOverrides` 驱动 `ScopedNetworkImage`、`RemoteBookCard`、`BookCoverArt`、`probeImageForDiagnostics`、`downloadOptionalCover` 与 `OfflineDownloadManager` 经 302 同源/跨端口/跨主机/反弹/HTTPS降级验证仅记录布尔泄露状态）+ `test/v142_n3_n5_session_image_test.dart` | **FAIL -> PASS**（`review_more` 跨端口与 HTTP 两项均转绿，新增 6 用例 + N3/N5 6 用例全过） | **真机双端口实测 PASS**：`QA Basic认证` 封面经 `127.0.0.1:18742/basic/cover-redirect.png` 302 跳转至 `127.0.0.1:18743/redirected-cover.png`；`ScopedNetworkImage` 渲染与 `downloadOptionalCover` 均命中 18743（`secondary_total_requests=2`），**`secondary_leaked_cookie_count=0`、`secondary_leaked_auth_count=0`**；同时 `Basic跨端口重定向封面书` 正常入库阅读。 | 真机回环为 HTTP 跨端口重定向，HTTPS->HTTP 降级与 `:443/:8443` 边界由 `HttpOverrides` 与 `MockClient` 自动化测试覆盖。 |
| **C · P1**（伪 EPUB、HTTP 206 分段与大文件校验性能） | `review_more.dart` & `review_import.dart`：仅含 `login.html` 的 153B ZIP 被当 EPUB 入库（书库 1 -> 2）；HTTP 206 `bytes 0-119/10000` 120B TXT 被当完整书接受。 | `book_payload_validator.dart` 放行任意 2xx（含 206），且认为 ZIP 内含任意 `.html` 即有效 EPUB；大文件全量同步 `ZipDecoder().decodeBytes(verify: true)` 易阻塞 UI 与抬高内存。 | `book_payload_validator.dart` 显式拒绝 `statusCode == 206` 与残缺 `Content-Range`；识别 `Content-Encoding`（gzip 等不误伤，未压缩截断必拒）；EPUB 强制校验 `mimetype`（若有）-> `META-INF/container.xml` -> `rootfile full-path` -> `OPF <package>` -> `<manifest>` + `<spine>` -> 至少一个可读章节；加固 DOCX（双核心 XML）、CBZ（真实图片魔数与 CRC）与 CBT（512B TAR 校验和）；`> 4 MiB` 归档延迟解析 Central Directory 并仅抽检结构/首尾项，`>= 2 MiB` 经 `validateAsync` (`compute`) 离主线程执行。 | `test/v174_r2_c_payload_and_import_test.dart`（5 用例覆盖伪 `login.html` ZIP、仅 `mimetype`、篡改 `mimetype`、缺 OPF、断 spine、位翻转损坏、多目录合法 EPUB、HTTP 206 直连与二跳、残缺 `Content-Range`、合法 `gzip`、DOCX/CBZ/CBT 正反例、真实临时 `LibraryStore` 端到端 `DiscoverNotifier.downloadAndImport` 保护既有 `0.42` 进度/书签/收藏/文件 SHA-256 及重开校验、以及 >6 MiB EPUB/CBZ 异步校验性能） | **FAIL -> PASS**（`review_more` epub+txt PASS、`review_import` 落库前抛 `InvalidBookPayloadException`、新增 5 用例全过） | **真机实测 PASS**：在 `QA普通JSON` 分别点击 `伪装EPUB登录ZIP`（`fake_epub_hits=1`）和 `HTTP206分段残缺TXT`（`http_206_hits=1`）加入书架，UI 均明确拒绝，书架藏书保持 `全部 (2)` 未污染；既有 `合成星海奇航R2` 正常保留。 | 历史极端不合规（缺少 `container.xml` 或损坏 OPF）的伪 EPUB 将被明确拒收而非静默写入坏文件。 |
| **E · P2**（特殊书源显式字段与历史单级子域收紧） | `review_more.dart`：`{"engine":""}` 与 `{"engine":null}` 在 `z-lib.org` 仍跌落到历史启发式被切为 Z-Library；`a.b.z-lib.org` 多级子域匹配 `endsWith('.$domain')`。 | `detectSpecialEngine` 对空/null `engine` 未提前返回 `null`；历史主机匹配未限制单级 DNS 标签。 | `source_auth_policy.dart`：只要 `ruleJson` 含 `engine` 键，仅字符串 `"zlibrary"` 返回特殊引擎，其余（`""`/空白/`null`/数字/布尔/数组/对象/其他名）直接返回 `null`；无 `engine` 键时仅允许精确根域或单级直属子域（`!prefix.contains('.')` + DNS 标签正则），并校验无 `userInfo`/有效端口/同源 `/eapi/book/`。 | `test/v174_r2_e_legacy_routing_test.dart`（完整正反矩阵：11 种 `engine` 非 zlibrary 取值及损坏 JSON × 10 种负向主机/多级子域/近似域/HTTP/跨端口/协议相对/查询串文本 × 3 种正向显式与合法历史源，校验 HTTP 方法、请求数、参数与 Basic Auth） | **FAIL -> PASS**（`review_more` `engine:""`/`engine:null` 全过，新增全矩阵测试全过） | **真机实测 PASS**：`QA普通JSON` 配置 `ruleJson: {"engine":""}`，真机浏览与加载严格保持普通 GET（`engine_empty_get_hits=1`、`eapi_login_hits=0`）。 | 依赖三级以上子域且未显式声明 `"engine":"zlibrary"` 的历史配置不再自动识别，需显式配置 `"engine":"zlibrary"`。 |
| **F · P2**（可选封面取消/预算传播、真实 Socket 中止与入库前边界检查） | `review_more.dart`：已取消令牌传给 `downloadOptionalCover` 返回 `null` 而非抛出取消异常；`DiscoverNotifier.downloadAndImport` 在封面下载后、落库前未复核取消/超时/离线/书源变更；慢流超时时 `IOClient` 未提前触发 `abortTrigger`。 | `downloadOptionalCover` 以宽泛 `catch (_) {}` 吞掉 `RequestCancelledException`/`OfflineModeBlockedException`/父超时；`_readStreamBytesBounded` 未在超时/超限时完成 `hopAbort`；`downloadAndImport` 未绑定书源生命周期令牌亦未做落库前二次门禁。 | `book_source_service.dart`：`downloadOptionalCover` 严格透传 `RequestCancelledException`、`OfflineModeBlockedException` 和父预算耗尽的 `TimeoutException`（仅封面短子预算超时或 404 时降级 `null`）；新增 `attachSourceLifecycleToken`；`_readStreamBytesBounded` 超时/超限/取消立即触发 `onAbort` 完成 `hopAbort` 关闭底层连接；`discover_providers.dart` 在 `downloadBytes` 前、封面前和 `importDownloadedBytes` 落库前均执行 `assertCommitAllowed()`。 | `test/v174_r2_f_cancel_budget_commit_test.dart`（涵盖 `downloadOptionalCover` 6 种异常/降级分支；主文件完成后慢封面期间注入 7 种故障 [`cancel`/`parent_timeout`/`offline_toggle`/`clear_session`/`disable_source`/`delete_source`/`switch_account`] 断言 0 入库 0 残留文件；404 封面降级正常入库；真实回环 `ServerSocket` 慢流验证 cancel 与 timeout 均在 OS 层面断开底层 TCP Socket 并释放容量 1 调度槽）+ `test/v174_review_cases_test.dart` F（100ms vs 240ms POST） | **FAIL -> PASS**（`review_more` cancelled cover PASS，新增 10 用例含真实 TCP 断链实证全过） | **真机实测 PASS**：`QA慢响应取消` 检索中途取消并立即切回 `QA普通JSON` 恢复加载；慢封面期间 7 类落库前故障注入与真实 TCP 断链由本地自动化测试完整覆盖。 | 无已知阻塞；封面 404 或仅 12s 子预算超时且主预算未耗时仍会友好降级无封面入库。 |
| **D · P1 回归**（HTTPS 同源登录、Secure Cookie、公开 CDN 凭据剥离与普通 HTTP 兼容） | 首轮已修，本轮要求持续零回归。 | — | 保留全部 `SourceAuthPolicy.resolveHttpsSameOriginEndpoint`、`validateSessionTargetUri`、`forceSecureCookies` 逻辑，并在 `ImageRequestHeaders` 与 `ScopedNetworkImage` 中进一步加固 HTTPS->HTTP 降级拦截。 | `test/v174_review_cases_test.dart` D + `test/v174_stability_fault_test.dart` D（4 用例）+ `test/v174_r2_b_image_credential_isolation_test.dart` HTTPS 降级重定向测试 | **PASS（持续零回归）** | **真机实测 PASS**：`QA明文登录拦截`（HTTP + `engine: zlibrary`）被本地拒绝显示 `SourceSecurityException: Z-Library 书源地址 拒绝明文 HTTP，仅允许 HTTPS`，受控服务端 `eapi_login_hits=0`；普通 HTTP `QA普通JSON` 持续正常可用。 | 未在真机连接公网真实第三方 HTTPS Z-Library 生产站点（受安全隔离边界约束，见第 6 节）。 |

---

## 4. 自动化、干净副本与性能对比验证

全部最终验收命令均在基于代码候选 **`34bec69c17a3c7efc1e05757a488ed6fe529629d`** 新建的干净副本 **`E:\Folilume-verify-174-r2`** 执行（`git status` 干净，无未提交改动）。

### 4.1 自动化与原生单测汇总

| 验证类别 | 执行命令 | 退出码 | 实测结果（含跳过说明） | 原始日志 |
|---|---|---|---|---|
| 补丁与边界检查 | `git diff --check 9224438..34bec69` 与 `-- android/ macos/ windows/ pubspec.yaml` | `0` | 0 格式错误；`android/`、`macos/`、`windows/`、`pubspec.yaml` **0 行差异** | 终端记录 |
| 静态分析 | `dart analyze lib test` | `0` | **`No issues found!`** | `clean_dart_analyze.log` |
| 全量 Flutter 测试 | `flutter test --no-pub --timeout 60s -j 2 -r expanded` | `0` | **`324 passed, 5 skipped, 0 failed`**（5 项跳过均为未挂载私有 `exports/*.json` 目录时的条件跳过） | `clean_flutter_test_full.log` |
| 私有样本兼容性补测（只读） | 临时挂载 `E:\Lumina Read\exports` 只读联接并运行 `test/ported_manga_sources_test.dart`、`test/source_packs_explore_test.dart`、`test/zlibrary_source_test.dart`，完成后立即移除联接 | `0` | **`11 passed, 0 skipped, 0 failed`**（覆盖全部 5 项私有 `exports/*.json` 样本，未入库） | `clean_private_exports_test.log` |
| Android JVM 单元测试 | `.\gradlew.bat :app:testDebugUnitTest --offline --rerun-tasks` | `0` | **BUILD SUCCESSFUL**；JUnit XML 核对：**`16 tests, 0 failures, 0 errors, 0 skipped`**（CancelScheduler 5 + Cookie 2 + RuleReplay 5 + Ua 4） | `clean_android_jvm.log` |

> **样本去重说明**：`test/v174_r2_a`–`f` 为 5 组新增永久回归文件（共 30 个测试），与原 `test/v174_review_cases_test.dart`（6 个）、`test/v174_stability_fault_test.dart`（17 个）、`test/zlibrary_source_test.dart`（7 个）及全仓其余测试合计 324 项通过 + 5 项私有样本条件跳过（私有补测 11 项全绿），无任何断言弱化或无条件跳过。

### 4.2 性能与内存对照（首轮 `9224438` vs 第二轮 `34bec69`）

#### A. 宿主 VM 大归档校验、千源查找与取消响应基准（3 次运行实测）

| 指标 | 首轮 `9224438` | 第二轮 `34bec69` | 对比结论 |
|---|---|---|---|
| **16 MiB Deflate 压缩 CBZ 校验耗时**（冷/温/温） | `24 / 1 / 1 ms` | `26 / 3 / 2 ms`（增加首尾图魔数与 CRC 校验） | 温态 `2–3 ms`，`>= 2 MiB` 经 `validateAsync` 离主线程（UI 阻塞 `0 ms`） |
| **16 MiB Deflate 压缩 EPUB 校验耗时**（冷/温/温） | `1 / 0 / 0 ms`（仅浅查扩展名） | `47 / 1 / 1 ms`（完整 XML `container.xml -> OPF -> manifest/spine -> 章节` 校验） | 温态 `1 ms`，在彻底封堵伪 EPUB 同时保持毫秒级延迟 |
| **20 MiB Stored CBZ / EPUB 校验耗时**（冷/温/温） | CBZ `13/1/0 ms`，EPUB `1/1/0 ms` | CBZ `20/2/1 ms`，EPUB `52/2/1 ms` | 延迟 Central Directory 解析不展开中间页，峰值 RSS 仅增 ~`7–10 MiB` |
| **1,000 源 O(1) 映射 5,000 次查找耗时** | `2.01 ms` | **`1.83 ms`** | O(1) 索引查询稳定 < 2 ms |
| **取消响应延迟（5 次，`cancel -> 抛出`）** | `[3518, 306, 298, 303, 272] µs` | **`[3377, 246, 272, 309, 295] µs`**（温态 ~`0.28 ms`） | 亚毫秒级取消响应 |

#### B. 真机 `vivo V2454A`（1,005 书源 Release 隔离包）对照

| 指标 | 首轮 `.qa174`（`df44fb3`） | 第二轮 `.qa174r2`（`34bec69`） | 结论 |
|---|---|---|---|
| 1,000 源批量导入耗时 | `4.3 s` | **`4.3 s`**（`1005 条子书源`） | 无退化 |
| `dumpsys gfxinfo framestats`（84 活跃帧） | Janky `0 (0.00%)` · P50 `2.00 ms` · P95 `3.15 ms` · Max `4.63 ms` | **Janky `0 (0.00%)` · Missed Vsync `0` · Slow UI `0` · P50 `1.97 ms` · P95 `3.16 ms` · Max `5.71 ms` · Active Interval P95 `11.07 ms`** | 零掉帧、零卡顿，稳态 90Hz 流畅度保持 |
| 1,005 源常驻内存（`dumpsys meminfo`） | — | **`TOTAL PSS: 107,003 KB` (~104.5 MiB) · `TOTAL RSS: 257,400 KB` · Native `17.4 MiB` · Dalvik `10.4 MiB`** | 内存占用平稳受控 |
| `logcat *:E`（过滤应用/Flutter/AndroidRuntime） | `0` 条应用错误 | **`0` 条应用错误** | 零崩溃零未捕获异常 |

---

## 5. Android 隔离真机验收与数据/签名安全证据

### 5.1 设备、隔离包与签名核验

- **真机设备**：`vivo V2454A`（`product:PD2454`），Android `17`（API `37`），`arm64-v8a`，无 Root。
- **隔离构建方式**：仅在独立构建进程设置 `$env:LUMINA_APP_ID_SUFFIX = '.qa174r2'`，由干净副本构建无探针 Release APK（`--release --target-platform android-arm64`）。
- **受控服务**：双端口本地回环 `v174_r2_qa_server.py`（`127.0.0.1:18742` 主服务 + `127.0.0.1:18743` 跨端口重定向凭据审计端），经 `adb reverse tcp:18742` 与 `adb reverse tcp:18743` 接入；全合成数据与虚构凭据，未修改手机系统网络/代理/根证书。

| 产物 | 来源 SHA | `aapt dump badging` 精确包名与版本 | 文件大小 | APK SHA-256 | `apksigner` 证书 SHA-256 |
|---|---|---|---|---|---|
| 升级基线 APK | `v1.7.3` (`1177f93`) | `com.luminaread.lumina_read.qa174r2` · `1.7.3` (`versionCode=18`) | `32,033,759 B` | `ACA9494AF7E00B77843967BF3F8A51CF923F1C0585AEE07D3DE4642F03C14DA3` | `7596f3285e391cf54494b0b2a3a0124a15885ffc27864561f0d669ccad4a809d` |
| 第二轮候选 APK | `34bec69c17a3c7efc1e05757a488ed6fe529629d` | `com.luminaread.lumina_read.qa174r2` · `1.7.4` (`versionCode=19`) | `32,295,903 B` | `023B797AEFDF182F4A83B261A6B52B7F7F251FF5D3BAB9261BA1B0C750DE31AC` | `7596f3285e391cf54494b0b2a3a0124a15885ffc27864561f0d669ccad4a809d` |

### 5.2 同后缀原地升级（`v1.7.3+18` -> `v1.7.4+19`）与数据完整性对照

| 核验项 | 升级前（`v1.7.3+18 .qa174r2`） | 升级后（`v1.7.4+19 .qa174r2`，`adb install -r`） | 结论 |
|---|---|---|---|
| 安装与升级元数据 | `versionCode=18`, `versionName=1.7.3`, `firstInstallTime=2026-12-30 00:13:34`, `lastUpdateTime=2026-12-30 00:13:34` | `versionCode=19`, `versionName=1.7.4`, `firstInstallTime=2026-12-30 00:13:34`（不变）, `lastUpdateTime=2026-12-30 00:16:57` | **PASS** |
| 合成小说与阅读进度 | `合成星海奇航R2`（EPUB），翻至 `第 1 章 星海观测` 第 `3/4` 页 | 书架保留 `全部 (2)`，`合成星海奇航R2` 进度 **`17%`** 完整保留 | **PASS** |
| 书签与摘录 | 1 条：`合成星海奇航R2 · 第 1 章 星海观测` | `书签与摘录` 完整保留同条书签及正文摘录 | **PASS** |
| 合成漫画、追更与离线章节 | `合成星尘漫记R2`（在线漫画，`25%`），已离线保存 `第 1 话 星尘分镜`（2 页） | 升级后 `漫画书架 (1)`、`25%`、`离线 (1章)` 全部保留；切至离线冷启后正常打开 `第 1 话 星尘分镜 · 第 1 / 2 页`；在线状态新增第 3 话追更刷新正常 | **PASS** |
| 书源配置 | `qa_core_r2` 组 `5` 条书源 | `书源管理 (5)` 完整保留 | **PASS** |

> **非 Root Release 私有目录摘要局限说明**：Release 包不可通过 `run-as` 读取 `/data/user/0/com.luminaread.lumina_read.qa174r2` 内部文件字节摘要；真机侧通过升级前后实机阅读器续读定位（17%/25%）、书签摘录、离线章节（`离线 (1章)` 断网冷启打开）及书源总数作为替代验证；逐文件 SHA-256 比特级不变性及重开 `LibraryStore` 持久化校验已由本地真实临时目录集成测试 `test/v174_r2_c_payload_and_import_test.dart` 完整覆盖。

### 5.3 正式应用 `com.luminaread.lumina_read` 零触碰核对与清理确认

| 检查时机 | `versionName` | `versionCode` | `firstInstallTime` | `lastUpdateTime` | 对比差异 |
|---|---|---|---|---|---|
| 真机测试前只读基线 | `1.7.3` | `18` | `2026-12-26 01:13:33` | `2026-12-28 23:09:25` | `formal_app_before.log` |
| 清理 `.qa174r2` 后终核 | `1.7.3` | `18` | `2026-12-26 01:13:33` | `2026-12-28 23:09:25` | **`Compare-Object` 0 行差异（100% 一致）** |

- 已卸载隔离包 `com.luminaread.lumina_read.qa174r2`（`Success`），`pm list packages com.luminaread.lumina_read` 仅余正式包 `com.luminaread.lumina_read`。
- 已清理 `/sdcard/Download/FolilumeQA174R2` 与 `/sdcard/qa174r2_ui.xml`。
- 已执行 `adb reverse --remove tcp:18742` 与 `tcp:18743`（`adb reverse --list` 为空），并停止本地双端口 QA 服务与 ADB 守护进程。

---

## 6. 原始证据路径、验证分层与未测项说明

### 仓库外原始证据目录（全部脱敏，未入库）
原始日志保留在本地验收目录，未随发行包分发。
- 独立反例基线与修复后日志：`baseline_review_{cases,queue,more,import}.log`、`final_34bec69_review_{cases,queue,more,import}.log`
- 干净副本全量测试日志：`clean_dart_analyze.log`、`clean_flutter_test_full.log`、`clean_private_exports_test.log`、`clean_android_jvm.log`
- 宿主性能对比日志：`perf_bench_r1_9224438.log`、`perf_bench_r2_34bec69.log`、`perf_deflate_r1_9224438.log`、`perf_deflate_r2_34bec69.log`
- 真机构建与验收日志：`build_r2_qa174r2_apk.log`、`build_base173_qa174r2_apk.log`、`device_phase1_2.log`、`device_phase3_4.log`、`device_gfxinfo_1005.log`、`device_meminfo_1005.log`、`formal_app_before.log`、`formal_app_after.log`
- 受控双端口测试服务与脚本：`v174_r2_qa_server.py`、`qa174r2_uiauto.py`、`qa174r2_phase1_2.py`、`qa174r2_phase3_4.py`
- 隔离包成品：`Folilume-v1.7.3+18-base-qa174r2-release.apk`、`Folilume-v1.7.4+19-r2-qa174r2-release.apk`

### 明确未测项与证据边界
1. **公网真实第三方 HTTPS Z-Library 生产站点真机链路**：受安全规范约束（禁止使用私人账号、禁止关闭 TLS 校验、禁止在私人设备安装自签根证书），真机侧未对公网真实 Z-Library 生产站点发起外发登录；HTTPS 同源校验、Secure Cookie、HTTPS->HTTP 降级重定向及 `:443/:8443` 端口边界由 `MockClient` 与 `HttpOverrides` 自动化测试覆盖，真机侧实际覆盖了 HTTP 明文拦截（`eapi_login_hits=0`）与 HTTP 双端口 302 跨端口重定向凭据零泄露（`secondary_leaked_cookie_count=0`、`secondary_leaked_auth_count=0`）。
2. **真机 Release 私有目录逐文件 SHA-256**：无 Root 权限下以实机续读、书签、离线章节冷启可读替代，比特级摘要不变性由本地真实 `LibraryStore` 测试覆盖。
3. **Windows / macOS 桌面端真机 GUI 手工回归**：本轮聚焦 Android 真机与全套 Dart/Flutter + Android JVM 自动化，未执行桌面端 GUI 手工操作（且 `windows/`、`macos/` 目录 0 改动）。
4. **Impeller `SurfaceFlinger --latency` 额外复采脚本**：本轮真机已通过 `dumpsys gfxinfo com.luminaread.lumina_read.qa174r2 framestats` 采集 84 活跃帧（0 掉帧、P95 渲染 `3.16 ms`、活跃帧间隔 P95 `11.07 ms`）与 `dumpsys meminfo`；清理前追加的一次独立 `SurfaceFlinger --latency` 内联命令因 PowerShell 引号转义未产出二次采样，相关真机流畅度以已落盘的 `device_gfxinfo_1005.log`（84 帧，0% Janky）为实测依据，未夸大。
