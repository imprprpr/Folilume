# Lumina Read v1.7.1+16 稳定性修复验收记录

> 严格依据 `docs/repair-handoff-v1.7.1.md` 第 1–4 节与 `docs/review-v1.7.0.md` 原始编号（B01–B03、H01–H12、M01–M04 共 19 项），逐项记录根因、实现文件与提交、复现输入、修复前后观测值、测试证据、旧版 14 项历史回归对照、真实跨版本升级/降级实测、干净副本复跑结果、构建产物摘要与未测项，交回原审查对话独立复审。保留原审查报告 `docs/review-v1.7.0.md` 未作任何改动。

---

## 1. 基线、分支与数据保护

| 项目 | 实测记录 |
|---|---|
| 目标版本 / 构建号 | `1.7.1+16`（同步于 `pubspec.yaml` 与 `lib/core/update/app_update_service.dart`） |
| 开发分支 | `release/v1.7.1`（切自 `release/v1.7.0` 基线提交；未经另行授权不推送、不合并 `main`、不打标签、不发布 Release） |
| 本轮修复基线 SHA | `2e954354fd545807b48f5257617b7e5a502f6ae8`（`release/v1.7.0`） |
| 旧版历史基线 SHA | `45a4a26726853ea427017c7648e1a8cca97f74e4`（`release/v1.6.1`，已验证为 `2e95435` 的祖先） |
| 候选 SHA | 最终完整候选 SHA 在最终交付消息中提供（避免文件自引用） |
| 原生引擎范围（M6 延期） | 延续 M6 条件延期；`git diff 2e95435..HEAD -- android/app/src/main` 为 **0 行差异**（原生生产代码完全不变） |
| 工作区未跟踪文件保护 | 完整保留全部 11 项用户原有未跟踪文件（`docs/development-handoff-v1.6-v1.7.md`、`docs/development-manual-v1.7.0.md`、`docs/open-source-manga-parser-port.md`、`docs/repair-handoff-v1.7.1.md`、`docs/review-v1.6.0.md`、`docs/review-v1.7.0.md` 及 5 个既有 `tool/*.dart` 脚本），均未修改或纳入提交 |
| 隔离与真机状态 | 开工与收口核查 `adb devices -l` 均无在线设备；未触碰正式应用 `com.luminaread.lumina_read`、`.qa132` 或 `.qa170`；所有实验仅在临时目录、临时 `git worktree` 与本地回环 HTTP 服务中执行 |

---

## 2. 19 项问题逐项修复与验证表（B01–B03、H01–H12、M01–M04）

> 状态取值严格采用：`已验证` / `部分验证` / `未验证` / `失败` / `有反证`。

| 编号 | 级别 | 根因摘要 | 文件与提交 | 复现输入 | 修复前后观测值 | 测试命令与证据路径 | 状态 | 剩余风险 |
|---|---|---|---|---|---|---|---|---|
| B01 | P0 | 同 ID 跨主机/协议/端口/账号更新沿用旧 Cookie 与 BasicAuth；编辑跨源与 41+ 大包未清理失效会话 | `lib/core/sources/source_identity.dart`、`lib/core/sources/bulk_source_import.dart`、`lib/features/discover/discover_providers.dart`、`lib/features/discover/source_transfer.dart`（`6ecbc11`） | 同 ID 换主机/协议/端口/账号的小包导入、42 条大包导入、编辑页改主机、仅换密码、同账号合法更新，检查回环服务最终请求头 | 修复前：同 ID 换主机被判 `update` 并携带旧 Cookie/Auth 头发送至新主机；修复后：划为 `conflict`，即使显式覆盖也清空旧凭据并清理 Dart/原生会话与取消组，大包 42 条与编辑跨源均 **0 凭据泄露**，同账号合法更新与仅换密码行为正常 | `flutter test --no-pub test/v171_p0_security_integrity_test.dart`（2 项）+ `test/v170_source_identity_test.dart` | **已验证** | 跨账号受限离线成品已由 H06 同步隔离；真实外部站点登录态未联网实测 |
| B02 | P0 | `_safeResolve` 仅校验书库根边界且 `_safeSeg` 允许目录碰撞；`MediaCacheBudget.busy` 未覆盖跟踪目录内子路径 | `lib/core/offline/offline_download.dart`、`lib/core/storage/media_cache_budget.dart`（`6ecbc11`） | 构造异常清单指向原书 `synthetic-original.txt`、书库索引、符号链接（支持平台）、另一章共享页及在用文件，同时验证易碰撞 ID（`a/b` 与 `a_b`） | 修复前：异常清单指向原书时删除原书；修复后：改为 SHA-256 不可碰撞目录键 + 严格 `vault/offline/` 归属、防逃逸/符号链接、共享引用与 `p.isWithin` 在用校验，原件/索引/共享页/在用文件 100% 保留并逐文件比对 SHA-256 一致，返回 `OfflineDeleteReport` 拒绝明细 | `flutter test --no-pub test/v171_p0_security_integrity_test.dart`（B02）+ `test/v170_offline_queue_test.dart` | **已验证** | Windows 无开发者模式跳过创建 OS 符号链接，路径规范化与真实路径边界检查已在全平台强制生效 |
| B03 | P0 | `extractWorkKey` 误用搜索参数剥离正则删掉 `key`/`p`/`q`/`page` 并丢弃主机名，致同源不同作品静默合并 | `lib/core/sources/source_identity.dart`（`6ecbc11`） | 同源 `/read?key=1` 与 `/read?key=2`、反序重加、含 `p`/`q`/重复参数、不同主机同路径、已确认重绑别名的旧 URL | 修复前：`/read?key=1` 与 `/read?key=2` 合并为 1 本；修复后：保留业务查询参数、重复参数与 `scheme://host[:port]`，仅剥离追踪/会话令牌，反序重加稳定为 2 本，不同主机同路径不合并，已确认重绑别名仍命中原书 | `flutter test --no-pub test/v171_p0_security_integrity_test.dart`（B03）+ `test/v170_source_identity_test.dart` | **已验证** | 历史上已在旧版误合并的既有书库按约束不猜测自动拆分 |
| H01 | P1 | v2 备份往返漏复制 `remoteWorkId`/`urlAliases`/`compatRevisions`/`legacyChapterKeys`；同摘要合并未重映射关注 `bookId`；恢复面板未刷新关注与离线 Provider | `lib/core/storage/library_backup_service.dart`、`lib/features/library/storage_backup_sheets.dart`、`lib/core/manga/manga_follow.dart`（`7133e39`） | v2 导出后恢复到新库、同摘要不同 ID 合并（跳过/覆盖/第三本保留）、v1 兼容导出回读及真实 `v1.6.1`/`v1.7.0` 样本往返 | 修复前：四字段归空且关注停留在旧 `bookId`；修复后：四字段 100% 保留，`backupToFinalBookId` 同步重映射关注，恢复后刷新 `mangaFollowProvider`/`offlineDownloadProvider`/`globalSearchPresetProvider`，支持 `legacyV1Compatible`（格式 1）真旧版回读 | `flutter test --no-pub test/v171_p1_transactions_privacy_test.dart`（H01）+ 第 5 节真实跨版本实测 | **已验证** | 降级到真实 v1.6.1 仅保留 v1 支持字段，v1.7 专属追更/离线元信息需留存在 v2 备份 |
| H02 | P1 | 关注章节 URL 与书目别名未脱敏进入 `.lrbak`；`DiagnosticSanitizer` 漏引号 JSON 令牌与分号多 Cookie；分享报告 `before/after` 泄露排除源敏感参数且 `{query}` 被转义 | `lib/core/storage/library_backup_service.dart`、`lib/core/sources/source_diagnostics.dart`、`lib/core/sources/source_pack_pipeline.dart`、`lib/core/sources/source_import_export.dart`（`7133e39`） | 向书源/书目/关注/脚本注入 4 类合成金丝雀敏感值，扫描 `.lrbak` 解包、诊断日志、剪贴板、CLI `share` 预览及 `report.json` | 修复前：4 类金丝雀分别在 `.lrbak`、诊断日志与 `report.json` 检出；修复后：全通道 0 泄露（含被排除源的 `before/after`），且保留业务 `?key=` 与 `{query}` 占位符 | `flutter test --no-pub test/v171_p1_transactions_privacy_test.dart`（H02）+ 干净副本 CLI `share` 冒烟（`leaks_secret=False`） | **已验证** | CLI `--mode private` 按设计面向本地私有备份，不可公开分享 |
| H03 | P1 | `MangaFollowService` 与 `OfflineDownloadManager` 读改写未在单次 `store.serial` 内执行，并发关注/入队丢更新，同任务并发 `runTask` 重复下载 | `lib/core/manga/manga_follow.dart`、`lib/core/offline/offline_download.dart`（`7133e39`） | `Future.wait` 并发关注 2 本、并发入队 2 章、3 次并发 `runTask` 同任务，交错刷新/已读/取消/恢复并重启读回 | 修复前：并发关注仅剩 1 本、并发入队仅剩 1 项、同任务重复 GET；修复后：2 本/2 章全部保留，刷新提交合并并发已读态，单飞锁使 3 次并发 `runTask` 仅 1 次 GET，重启后状态一致无迟到写入 | `flutter test --no-pub test/v171_p1_transactions_privacy_test.dart`（H03）+ `test/v170_offline_queue_test.dart` | **已验证** | 串行队列作用域为单应用进程（应用本身为单进程架构） |
| H04 | P1 | 缺来源章节 ID 时以 `ch_$orderIndex` 生成 ID 且缺版本原子切换，前插后复用错章、移位重复下载 | `lib/core/offline/offline_download.dart`、`lib/features/manga/offline_download_provider.dart`（`1c74503`） | 无 `chapter.id` 时位置 0 由 A 变为 B（前插 B，A 移至位置 1）、URL 签名令牌轮换、内容更新 v2 失败后重读 v1 及 v2 成功切换 | 修复前：前插 B 复用 A 清单（B 0 GET）；修复后：`resolveStableChapterId` 基于追更内部 ID 或规范 URL 哈希生成位置无关 ID，B 正常下载自身图片，A 移位及令牌轮换 0 重复下载，v2 失败保留可读 v1、成功原子切换 | `flutter test --no-pub test/v171_p1_chapter_identity_auth_test.dart`（H04）+ `test/v170_offline_queue_test.dart` | **已验证** | 若来源既无稳定 ID 又彻底变更 URL 且未关注，则视为新章 |
| H05 | P1 | 仅查 PNG 魔数头且启动恢复未核验完整页集，缺 1 页/同长篡改/仅 PNG 头仍标完成；阅读器未走逐页核验与单页修复 | `lib/core/parsers/media_format_utils.dart`、`lib/core/offline/offline_download.dart`、`lib/features/manga/offline_download_provider.dart`、`lib/features/reader/online_manga_reader_screen.dart`（`9ee9502`） | 12 页成品分别注入缺 1 页、同长篡改 1 字节、8 字节伪 PNG 头+32 字节 0、全删；在真实 `OnlineMangaReaderScreen` 中分别在线/离线触发修复 | 修复前：缺页/伪 PNG 头仍显示完整；修复后：`isStructurallyValidImageBytes` 校验完整图像结构，启动恢复降级为 `partial`/`failed`（全丢移除幽灵清单），其余页可读，在线修复仅请求损坏页（1 GET），离线模式严格拦截修复请求（0 GET） | `flutter test --no-pub test/v171_p1_offline_reliability_test.dart`（H05 + H05 UI，2 项） | **已验证** | 无 |
| H06 | P1 | 离线下载与读取缺少授权策略与账号作用域隔离，重绑直接改写受限清单 `sourceId` | `lib/core/offline/offline_download.dart`、`lib/features/manga/offline_download_provider.dart`、`lib/features/discover/discover_providers.dart`、`lib/features/reader/online_manga_reader_screen.dart`（`1c74503`） | 覆盖公开内容、账号受限、授权未知三策略，测试退出登录、换号 B、停用、跨域重绑、401 过期后的下载与离线读取及文件留存 | 修复前：受限成品退出/换号/跨域重绑后仍可能读取或改归新源；修复后：引入 `OfflineAccessPolicy` 与零明文 `authScopeKey`（SHA-256），受限成品在退登/换号/停用/跨域重绑后拒绝越权并冻结任务、绝不改归新账号且不擅自删除原文件，公开内容离线仍可读 | `flutter test --no-pub test/v171_p1_chapter_identity_auth_test.dart`（H06） | **已验证** | 仅覆盖本地授权作用域模型，未连真实外部付费站 |
| H07 | P1 | 生产下载未在正文流式写入前落盘强验证器，206 续传未核验 `Content-Range`/ETag，416 未舍弃单页残片 | `lib/core/offline/offline_download.dart`（`9ee9502`） | 2 章×12 页，第 1 章第 6 页由本地回环 TCP 服务端真实中途断开 socket（不靠测试钩子写残片），重启续传并验证 ETag 变化、无验证器、错误 `Content-Range`、200 与 416 | 修复前：无强验证器时发送 `Range` 或直接拼接错误 206；修复后：响应头先落盘 `.meta.json` 并逐块 flush，仅带强验证器发 `Range`+`If-Range`，重启后前 5 页 **0 额外 GET**，第 6 页通过 206 补齐，全部错误响应均仅舍弃该单页残片且 24 页最终 SHA-256 一致 | `flutter test --no-pub test/v171_p1_offline_reliability_test.dart`（H07 真实回环 TCP 断流） | **部分验证** | 桌面回环真实 TCP 断流已验证；Android 真机 `am force-stop` 进程强杀续传因未接真机待补测（见第 7 节） |
| H08 | P1 | `pageListResolver` 未捕异常致任务滞留 `running`；生产未接可用空间检测，缺少流体积上限、慢流超时、并发预留与恢复调度器 | `lib/core/offline/offline_download.dart`、`lib/features/manga/offline_download_provider.dart`、`lib/core/storage/storage_manager_service.dart`（`9ee9502`、`018dd9a`） | 取页抛 401/断网/普通异常；下载遇 401、429、关闭端口断网、磁盘满（低空间）、超上限分块流、慢流超时、重命名失败、暂停后重启与前台抢占 | 修复前：取页报错滞留 `running`，生产未传 `availableSpaceProvider`；修复后：全部异常准确归类（`waitingAuth`/`waitingNetwork`/`waitingSpace`/`failed`，0 滞留 `running`），生产接入 `probeAvailableSpaceBytes`（15s 缓存）与并发 `_reservedBytes`，`runPendingQueue` 仅继续 `queued` 任务且不覆盖用户暂停 | `flutter test --no-pub test/v171_p1_offline_reliability_test.dart`（H08）+ `test/v170_offline_queue_test.dart` | **部分验证** | Android 真机真实低存储与 `df` 权限边界因未接真机待补测（见第 7 节） |
| H09 | P1 | 显式离线开关仅存内存冷启丢失；签名 URL 脱敏后哈希失配；下载页丢目标章且子集序号覆盖全书；封面未阻断外网 | `lib/core/storage/library_store.dart`、`lib/core/storage/restore_journal.dart`、`lib/core/offline/offline_download.dart`、`lib/features/manga/offline_download_provider.dart`、`lib/features/library/widgets/book_cover_art.dart`、`lib/features/reader/reader_router.dart`、`lib/features/library/library_screen.dart`、`lib/features/library/bookshelf_body.dart`、`lib/features/reader/online_manga_reader_screen.dart`（`9ee9502`、`ad0d497`） | 12 章在线漫画（带签名 URL + 远程封面）仅下载第 3、9 章，开启显式离线后冷启新 `ProviderContainer`，分别从下载页、书签、书架进入真实 `OnlineMangaReaderScreen` 与 `BookCoverArt`，最后重联网 | 修复前：冷启丢离线开关、签名 URL 查不到离线页、子集序号覆盖全书；修复后：`lumina_offline_mode_only_v1` 持久化并阻塞加载就绪，清单存原始+规范 URL 哈希别名与 `totalBookChapters`，三入口 **0 HTTP / 0 封面 / 0 引擎调用**，精确落第 3/9 章并保持全书索引 2/8，重联网后全目录与缓存命中正常 | `flutter test --no-pub test/v171_p1_offline_reliability_test.dart`（H09 真实阅读器与封面集成）+ `test/v170_offline_reader_test.dart` | **部分验证** | Dart/Widget/封面全链路 0 请求已验证；Android 真机飞行模式冷启与原生层零流量需接入真机补测（见第 7 节） |
| H10 | P1 | 非空残缺目录无异常时直接提交并将缺失章标为移除 | `lib/core/manga/manga_follow.dart`（`1c74503`） | C01…C12 突返非空 C01…C03 且不抛异常；显式半页/末页失败；真实单章删除与 `confirmedComplete`；恢复完整目录；旧响应晚到 | 修复前：C01…C03 被判 `succeeded=true` 且 9 章标移除；修复后：引入 `TocCompleteness` 与未确认大幅截断护栏（≥4 章且突减 ≥40% 且 ≥3 章），保留原快照/已读态/`lastSuccessAt` 并标记 `tocPendingVerification`，恢复完整目录后仅新章推 1 次通知，晚到旧响应被丢弃 | `flutter test --no-pub test/v171_p1_chapter_identity_auth_test.dart`（H10，2 项）+ `test/v170_chapter_diff_test.dart` | **已验证** | 依赖 `detailedTocFetcher` 完整标记或未确认截断启发式 |
| H11 | P1 | 阅读器未接入追更章节身份且未回写 `legacyChapterKeys`；换序/换链页码归零；移除章节静默夹取到邻章覆盖进度 | `lib/core/manga/manga_follow.dart`、`lib/features/reader/online_manga_reader_screen.dart`、`lib/features/library/library_providers.dart`（`1c74503`、`ad0d497`） | C09（显示页 9 / 物理索引 8 / 比例 0.42）经历前插 2 章、倒序、改名换链，从续读与书签两入口启动真实 `OnlineMangaReaderScreen`；C09 被移除及同名双章歧义场景 | 修复前：换序/换链可能归零，移除 C09 静默跳 C10 覆盖进度；修复后：共享 `ChapterIdentityResolver`，三变换下续读与书签均精确落 C09 索引 8 比例 0.42 并回写 `legacyChapterKeys`，移除/歧义展示交互提示且取消零覆盖 | `flutter test --no-pub test/v171_p1_chapter_identity_auth_test.dart`（H11，2 项真实阅读器集成） | **已验证** | 无 |
| H12 | P1 | 小包与大包导入分开写别名、书源与分组，且按别名数量判变漏掉等量改指，缺跨文件事务回滚 | `lib/core/sources/source_identity.dart`、`lib/core/sources/bulk_source_import.dart`、`lib/features/discover/discover_providers.dart`（`7133e39`） | 在写别名后、写书源后、写分组后逐点注入故障并重启；测试等量别名改指及大包失败批重试 | 修复前：中间失败留悬空别名，等量别名改指漏落盘；修复后：统一纳入 `RestoreJournal` 事务 + `sameAliasesAs` 全表比较，任一写点失败原子回滚、重启零半批状态、重试无重复 | `flutter test --no-pub test/v171_p1_transactions_privacy_test.dart`（H12）+ `test/v170_source_management_test.dart` | **已验证** | 无 |
| M01 | P2 | 重绑无真实 UI 入口，单源详情删除仅确认名称绕过影响预览，更新/合并无逐字段保留方向，删源未取消活跃请求 | `lib/core/sources/source_identity.dart`、`lib/core/sources/bulk_source_import.dart`、`lib/features/discover/discover_providers.dart`、`lib/features/discover/source_transfer.dart`、`lib/features/discover/source_manager.dart`、`lib/features/discover/book_source_detail_screen.dart`（`018dd9a`） | 在真实导入预览切换「优先保留本地规则」与「优先新包规则」（含跨域 B01 验证）；在 `BookSourceDetailScreen` 测单源删除影响预览、取消、仅停用、重绑及旧 URL 重新加书、删除保留记录 | 修复前：单源删除仅显示名称，无重绑 UI 与字段方向；修复后：预览可选字段方向且 B01 仍生效，单源与批量均展示完整 `SourceImpactReport` 并提供取消/停用/重绑/删除保留记录，取消 **0 写入**，停用/删除触发 `cancelGroup` 停止请求，重绑后旧 URL 重加命中原书不重复 | `flutter test --no-pub test/v171_p2_ui_workflows_test.dart`（M01-A、M01-B） | **已验证** | 无 |
| M02 | P2 | 通知未接用户授权与投递确认（未发先写去重 ID），阅读器与追更列表未接入阅读中/已读/手动未读闭环 | `lib/core/manga/manga_follow.dart`、`lib/core/storage/library_store.dart`、`lib/features/manga/manga_follow_provider.dart`、`lib/features/reader/online_manga_reader_screen.dart`（`018dd9a`、`ad0d497`） | 通知权限拒绝→新章入待发→注入投递失败后切允许→重发成功→重复刷新与冷启；真实 `OnlineMangaReaderScreen` 测打开、进度条快进、跳章、预取、离线下载、逐页读完及在 `MangaFollowsSheet` 手动标未读 | 修复前：无投递回调且关闭权限前已写去重 ID，读完未读数不变；修复后：区分待发/已发/失败/拒绝，仅投递成功后写 `notifiedEventIds`，重复刷新与重启 **0 重复通知**；打开标 `reading`，快进/跳章/预取/下载不误标 `read`，真实读至末页标 `read` 且可手动标 `unread` | `flutter test --no-pub test/v171_p2_ui_workflows_test.dart`（M02-A、M02-B）+ `test/v170_chapter_diff_test.dart` | **已验证** | 通知投递当前接入应用内通知收件箱与持久权限开关，系统通知栏推送（Android NotificationChannel）待真机验收或下阶段按需接入 |
| M03 | P2 | 仅支持当前章下载与单章直删，缺多章多选、逐页实时进度推送、按书清理预览与 `.tmp-*` 单独统计 | `lib/core/offline/offline_download.dart`、`lib/core/storage/storage_manager_service.dart`、`lib/features/manga/offline_download_provider.dart`、`lib/features/reader/online_manga_reader_screen.dart`、`lib/features/library/storage_backup_sheets.dart`（`018dd9a`、`ad0d497`） | 真实阅读器目录多选下载 2 章（含 1 章首败 500 后单项重试），验证逐页进度回调 `[1,2,3]`、按书清理预览取消/确认与实际释放量；2 本并发下载+暂停 1 章+清理另一本并核对 `.tmp-*` 统计 | 修复前：无多选/按书清理 UI 且 `.tmp-*` 未入统计；修复后：目录可多选批量下载，管理器推送实时每页进度与线性进度条，失败项可单项重试，按书清理先预览后反馈实际释放字节，`offlineTempBytes` 单独统计且清理 A 书绝不影响并发下载中的 B 书及暂停任务 | `flutter test --no-pub test/v171_p2_ui_workflows_test.dart`（M03-A、M03-B） | **已验证** | 无 |
| M04 | P2 | 大包导入无进度/取消控件与退出自动取消，重试无结果反馈；备份恢复仅在预设 ID 非空时写入，致显式空预设恢复到非空库残留旧 ID | `lib/core/storage/library_backup_service.dart`、`lib/features/discover/source_transfer.dart`（`018dd9a`） | 200 条合成包筛选+第 2 批注错+重试反馈；1000 条合成包点击「取消导入」与直接退出页面自动取消；将显式清空预设备份恢复至已有 2 源预设的库并发起真实全局搜索（统计回环 HTTP 命中数）；逐测未配置/全部失效/加载中/读取失败 | 修复前：恢复显式空预设后旧预设 ID 仍残留并继续发搜索请求，大包无取消按钮；修复后：成对写入 `configured` 与 `ids`，恢复空预设后实际搜索请求为 **0**，200/1000 条大包筛选/取消/退出取消/失败重试反馈全部闭环，4 种边界态均按规拦截 | `flutter test --no-pub test/v171_p2_ui_workflows_test.dart`（M04-A、M04-B） | **已验证** | 无 |

### 额外新增与防御性微调（非 19 项外的代码变动说明）
1. `lib/core/storage/storage_manager_service.dart`：`probeAvailableSpaceBytes` 将 15 秒缓存冷却时间覆盖到探测超时/空返回情形，避免极端环境下多页下载逐页重复拉起系统探测子进程。
2. `lib/features/manga/offline_download_provider.dart`、`lib/features/manga/manga_follow_provider.dart`：在 `!store.usesSeparatedProgress`（纯内存测试库）下跳过磁盘 Vault 恢复探测，保持现有纯内存 Widget 测试零回归。
3. `lib/core/manga/manga_follow.dart`、`lib/features/manga/manga_follow_provider.dart`：`markChapterStateByChapter` 返回最新 `MangaFollowRecord?`，阅读器切章写完阅读态后直接更新内存态，省去一次冗余磁盘全量重读。

---

## 3. 全量与干净副本验证结果（第 4.2 节）

### 3.1 干净副本独立复跑（`git worktree add --detach` 自提交 `ad0d4978c0028ebf37be829e1c892615438d9f4d`）

| 验证项 | 命令 | 结果 | 详情 / 跳过原因 |
|---|---|---|---|
| 离线依赖解析 | `flutter pub get --offline` | **通过（退出码 0）** | 无外网依赖 |
| 静态分析 | `flutter analyze --no-pub` | **0 issues（4.1s）** | 无错误、无警告、无 info |
| 全量 Flutter 测试（干净副本） | `flutter test --no-pub -r compact` | **228 passed / 0 failed / 4 skipped（1m16s）** | 基线 v1.7.0 为 201 passed + 4 私有样本另测；本候选新增 **27 项** v1.7.1 回归与故障注入用例全部通过。跳过的 4 项均为依赖本地未入库私有样本的既有测试（与基线一致） |
| CLI 分享脱敏冒烟 | `dart run tool/source_pack.dart --input <syn> --output <tmp> --mode share` | **通过（退出码 0）** | `total=1, valid=1, exported=0, shareExcluded=1`，`report.json` 中 3 类合成敏感值检出为 **`leaks_secret=False`** |

> 注：干净副本中未包含未入库的 `android/gradlew.bat`，Android JVM 强制重跑见下方工作区实测（`android/app/src/main` 为 0 差异）。

### 3.2 工作区全量验证（含本机 4 项私有样本与 Android JVM 强制重跑）

| 验证项 | 命令 | 结果 | 详情 |
|---|---|---|---|
| 差异空白/冲突检查 | `git diff --check 2e95435..HEAD` | **0 问题** | 无尾随空白或冲突标记 |
| 原生生产代码差异 | `git diff 2e95435..HEAD -- android/app/src/main` | **0 行差异** | 严格延续 M6 延期约束 |
| 静态分析 | `flutter analyze --no-pub` | **0 issues（5.2s）** | 无错误无警告 |
| 全量 Flutter 测试（工作区） | `flutter test --no-pub -r expanded` | **232 passed / 0 failed / 0 skipped（57s）** | 含全部 228 项公共测试 + 4 项本地私有样本测试，全部通过 |
| Android JVM 单元测试 | `.\gradlew.bat :app:testDebugUnitTest --offline --rerun-tasks` | **15 passed / 0 failed / 0 skipped（1m3s）** | `MangaWebEngineCancelSchedulerTest` 5/5、`MangaWebEngineCookieTest` 2/2、`MangaWebEngineRuleReplayTest` 4/4、`MangaWebEngineUaTest` 4/4（136 tasks 全部实际执行） |
| 差异隐私审计 | 扫描 `git diff 2e95435..HEAD` 文本 | **通过** | 0 命中本机用户名、绝对用户目录、私有路径或真实凭据 |

---

## 4. 旧版 v1.6.1 的 14 项历史回归对照表

> 沿用 `docs/verification-v1.6.1.md` 原编号，确认原生生产代码（`android/app/src/main`）零变更，并列出在 v1.7.1 候选中的实际回归证据。

| 旧编号 | 回归核验结论（v1.7.1） | 证据来源 |
|---|---|---|
| B1 恢复回滚 | **无回归且已补齐 H12 缺口**：原有恢复日志与写失败回滚全部通过；小包/大包书源导入现亦纳入统一 `RestoreJournal` 事务，新增 `lumina_offline_mode_only_v1` 纳入日志偏好快照 | `test/v161_storage_test.dart`、`test/v170_migration_fault_test.dart`、`test/v171_p1_transactions_privacy_test.dart`（H12） |
| B2 损坏隔离 | **无回归且已堵住 B02 越界**：主备索引恢复与 `.damaged-*` 隔离全通；离线清单清理严格限制于 `vault/offline/` 归属目录 | `test/v161_storage_test.dart`、`test/v170_migration_fault_test.dart`、`test/v171_p0_security_integrity_test.dart`（B02） |
| H1 管理操作刷盘 | **无回归且已堵住 H03 丢更新**：原失败拦截与脏状态保护全通；追更与离线队列读改写已全部串行化 | `test/v161_storage_test.dart`、`test/v171_p1_transactions_privacy_test.dart`（H03） |
| H2 恢复后写入 | **无回归且已堵住 H01 刷新缺口**：恢复后重载与继续写入全通；恢复界面现同步刷新 `mangaFollowProvider`、`offlineDownloadProvider` 与 `globalSearchPresetProvider` | `test/v161_storage_test.dart`、`test/v171_p1_transactions_privacy_test.dart`（H01） |
| H3 同摘要合并 | **无回归且已补齐 H01 重映射**：原同摘要沿用本地 ID 全通；追更记录随 `backupToFinalBookId` 同步重映射 | `test/v161_storage_test.dart`、`test/v171_p1_transactions_privacy_test.dart`（H01） |
| H4 CBZ/EPUB 缓存 | **无回归**：原按次流式读取代码零改动，旧套件与基准测试通过（300 MiB 真机内存未在本轮重测，见第 7 节） | `test/v161_readers_test.dart`、`test/benchmarks/v160_baseline_bench_test.dart` |
| H5 TXT 分行分节 | **无回归**：解析路径零改动，旧套件全通 | `test/v161_readers_test.dart`、`test/widget_test.dart` |
| H6 脱敏 | **无回归且已堵住 H02 泄露**：原允许列表测试全通；备份、诊断、分享报告与 CLI 全通道脱敏强化并保住 `?key=` 与 `{query}` | `test/v161_storage_test.dart`、`test/v171_p1_transactions_privacy_test.dart`（H02） |
| H7 合并失败与重试 | **无回归且已补齐 H12/M04**：原导入合并失败重试全通；大包中间落盘故障回滚与失败批重试反馈均已验证 | `test/v161_storage_test.dart`、`test/v171_p1_transactions_privacy_test.dart`（H12）、`test/v171_p2_ui_workflows_test.dart`（M04） |
| M1 后台索引 | **无回归**：TXT/EPUB 后台索引路径零改动，旧套件全通 | `test/v161_readers_test.dart` |
| M2 压缩包及清理 | **无回归且已堵住 B02/M03**：归档限流与在用保护全通，`MediaCacheBudget.busy` 改为 `p.isWithin` 覆盖子路径，离线 `.tmp-*` 单列统计且在用目录不可清理 | `test/v161_readers_test.dart`、`test/v171_p0_security_integrity_test.dart`（B02）、`test/v171_p2_ui_workflows_test.dart`（M03-B） |
| M3 进度排序 | **无回归且已堵住 H09 坐标覆盖**：千本全排序与 100 次翻页写量复跑通过（主文件 `4,191 B` / 全填千本 `3,401,090 B`）；离线子集阅读保持全书章序与进度 | `test/v161_storage_test.dart`、`test/v160_p4_progress_separation_test.dart`、`test/v171_p1_offline_reliability_test.dart`（H09） |
| M4 预检及恢复 | **无回归且已补齐 H01/M04**：旧预检与窄屏测试全通，真实 `v1.6.1`/`v1.7.0` 备份双向验证通过，显式空预设恢复成对保存 | `test/v161_restore_ui_test.dart`、`test/v160_p5_backup_restore_rebind_test.dart`、`test/v171_p2_ui_workflows_test.dart`（M04-B） |
| M5 图片另存 | **无回归且已补齐 H08**：原另存流限与原生保存代码零改动，离线下载链路独立补齐流体积上限、慢流超时与空间预算 | `test/v161_readers_test.dart`、`test/v171_p1_offline_reliability_test.dart`（H08） |

---

## 5. 真实跨版本升级与降级兼容实测（第 4.3 节）

> 严格在独立临时 `git worktree` 中使用**真实历史提交代码**生成旧版书库与 `.lrbak` 备份，绝未用新版本模拟旧版；验证完成后已清理所有临时工作区与样本目录。

1. **阶段 1 — 真实 `v1.6.1 (45a4a26)` 生成样本**：
   - 真实导入本地 TXT 原件（`bookId=43116b5d0fdbd81e`，SHA-256 `43116b5d0fdbd81ec0e78e2bf53de1de16cb30b56cebca800a47ea81dd5dfdc5`，第 2 章第 3 页 + 书签）与在线漫画（`bookId=bk_manga_v161`，第 9 话、显示页 9 / 物理索引 8 / 比例 `0.42` + 对应书签 + 书源 + 预设 + 字号 `20.0`），导出格式 v1 备份（`3,372 B`，SHA-256 `29dc0cfd1a45add1eee2a7857ac2765e18a8e742c3dd051a1c0446fc9d5ad124`）。
2. **阶段 2 — 真实 `v1.7.0 (2e95435)` 生成样本**：
   - 真实生成本地 TXT 原件（`bookId=54173f9c913b85ee`，SHA-256 `54173f9c913b85ee303032870419d8d8b9e04e857fed385c8d776bc94a8cca8c`）与在线漫画（`bk_manga_v170`，含 `remoteWorkId`、`urlAliases`、`compatRevisions`、`legacyChapterKeys`、追更记录、离线 PNG 原件 SHA-256 `63ef318d96b5d0d0ceba6e04a4e622b1158335cdc67c49e27839132c6f655058` 及别名表 `src_v161_old_alias -> src_v170_perm`），导出格式 v2 备份（`3,996 B`，SHA-256 `9ffeadb41b5132bd214b27bb83e9658099c6cdfc5164f2300f855ed1a993f1d8`）。
3. **阶段 3 — `v1.7.1` 原地升级与备份恢复**：
   - 原地打开真实 `v1.6.1` 与 `v1.7.0` 书库、以及向空库分别恢复 `v1.6.1 (formatVersion=1)` 与 `v1.7.0 (formatVersion=2)` 备份：原件 SHA-256、离线 PNG 完整性、第 9 页 / 索引 8 / 比例 `0.42` 书签定位、`remoteWorkId`/`urlAliases`/`compatRevisions`/`legacyChapterKeys`、追更记录、书源别名与阅读设置 **100% 无损保留**。
   - 从 `v1.7.1` 分别导出 `legacyV1Compatible: true`（格式 v1，`3,251 B`）与标准 v2（格式 v2，`4,079 B`）。
4. **阶段 4 — 真实 `v1.6.1 (45a4a26)` 降级可读范围实测**：
   - 真实 `v1.6.1` 检视 `v1.7.1` 的格式 v2 备份：明确抛出 `FormatException` 拒绝读取，不崩溃、不破坏现有书库。
   - 真实 `v1.6.1` 恢复 `v1.7.1` 的 `legacyV1Compatible: true`（格式 v1）备份：**全部 2 本书无损恢复**，TXT 原件 SHA-256 完全一致，漫画第 9 页 / 索引 8 / 书签比例 `0.42` 与书源 `src_v170_perm` 均正常可读（v1.7 专属的追更/离线清单不写入 v1 格式，属于明确的降级边界）。

---

## 6. 构建产物摘要与回退方法

| 项目 | 实测值 |
|---|---|
| 正式候选 APK（未入库、未安装） | `LuminaRead-v1.7.1+16.apk`（`build/app/outputs/flutter-apk/app-release.apk` 同源副本） |
| 产物大小 | `89,270,904 B`（`85.14 MiB`） |
| APK SHA-256 | `7e30f4cb002300494b05f973863c01aa76a8c7f06d13113880899abeab83abba` |
| `aapt2 dump badging` | `package: name='com.luminaread.lumina_read' versionCode='16' versionName='1.7.1'`，`application-label:'Lumina Read'` |
| `apksigner verify --print-certs` | 校验通过；沿用项目现有签名（`CN=Android Debug`，证书 SHA-256：`7596f3285e391cf54494b0b2a3a0124a15885ffc27864561f0d669ccad4a809d`） |
| 已知构建提示 | `desktop_drop` 插件仍输出 AGP 9 Built-in Kotlin 迁移提示（第三方插件基线既有，与 v1.6.1/v1.7.0 一致） |

### 回退方法
- **代码回退**：本地分支 `release/v1.7.1` 尚未推送、未合并 `main`、未打标签。如需回退至修复前基线，直接切回 `release/v1.7.0`（`2e954354fd545807b48f5257617b7e5a502f6ae8`）或历史上个稳定版 `release/v1.6.1`（`45a4a26726853ea427017c7648e1a8cca97f74e4`）即可。
- **用户数据回退**：若已升级至 v1.7.1 需降级至 v1.6.1，可先在「外观 → 存储、缓存与备份」使用旧版兼容导出（格式 v1 `.lrbak`），再在 v1.6.1 中通过预检恢复原书、书源、进度与书签（见第 5 节实测边界）。

---

## 7. 未测项与真机补测步骤（诚实留白）

因本轮开发全过程 `adb devices -l` 未检测到已连接的测试手机，以下**物理 Android 真机专项**目前为**未验证**，不宣称全量真机通过：

1. 隔离包 `.qa171` 同签名原地升级（从旧版 `.qa171` 升至 `1.7.1+16`）前后摘要对照。
2. 真机系统级飞行模式断网冷启（验证原生网络层与 Dart 层均零外网流量）。
3. 真机下载中途 `adb shell am force-stop com.luminaread.lumina_read.qa171` 进程强杀后续传。
4. 真机低存储空间下的真实 `df` 权限与空间不足拦截、按书清理实测释放量。
5. 真机通知权限交互、320 px 窄屏手工触摸交互，以及三轮冷热启动耗时与进程峰值内存（`dumpsys meminfo`）。
6. 真实旧 Android 系统（Android 9/10 以下）存图与 300 MiB CBZ 真机内存峰值复测。

### 接入真机后的隔离补测命令（绝不触碰正式包、`qa132` 或 `qa170`）
```powershell
# 1. 确认设备连接
adb devices -l

# 2. 构建独立隔离 QA 包（.qa171）并核验包名/版本号/签名
$env:LUMINA_APP_ID_SUFFIX = ".qa171"
flutter build apk --release --no-pub
aapt2 dump badging build\app\outputs\flutter-apk\app-release.apk | Select-String "^package:"
apksigner verify --print-certs build\app\outputs\flutter-apk\app-release.apk

# 3. 仅安装至独立隔离包（绝不安装覆盖 com.luminaread.lumina_read）
adb install -r build\app\outputs\flutter-apk\app-release.apk
Remove-Item Env:LUMINA_APP_ID_SUFFIX

# 4. 隔离包内执行：合成库升级 -> 飞行模式冷启 -> 下载强杀续传 -> 通知 -> 清理 -> 三轮冷热启动与 dumpsys meminfo
# 5. 完成后仅卸载临时隔离包（可选）：adb uninstall com.luminaread.lumina_read.qa171
```
