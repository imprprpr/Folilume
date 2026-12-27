# Lumina Read v1.7.0+15 验收与开发追踪记录

> 本文档按 `docs/development-manual-v1.7.0.md` 逐批记录开发基线、数据格式与旧版映射、性能预算、每批命令输出、测试证据与缺口，供独立审查复核。

---

## 1. 基线与版本信息

| 项目 | 实测记录 |
|---|---|
| 目标版本 / 构建号 | `1.7.0+15`（同步于 `pubspec.yaml` 与 `lib/core/update/app_update_service.dart`） |
| 开发分支 | `release/v1.7.0`（切自 `release/v1.6.1` 基线提交） |
| 基线分支 / 完整 SHA | `release/v1.6.1` / `45a4a26726853ea427017c7648e1a8cca97f74e4`（`origin/main` 落后于 `b3055e9`，未从 `main` 切分） |
| 候选 SHA / 远端核对 | 待全量验收后在交付消息补充 |
| 工具链 | Windows 11 x64，Flutter `3.50.3` (stable)，Dart `3.14.3`，Gradle `9.5.0`，JDK 17 |
| 预检基线测试（`45a4a26`） | `flutter analyze --no-pub`：0 issues；`flutter test --no-pub`：**168 passed / 0 failed / 0 skipped**（含 4 项依赖本地未入库 `exports/` 的测试）；Android JVM `testDebugUnitTest --offline`：**11 passed / 0 failed** |
| 真机与隔离包 | V2454A（`10AF5P270E003FB`，Android 17）；正式包 `com.luminaread.lumina_read` 为 `1.6.1+14`（签名 `[11d6af36]`）；历史 `.qa132` 保留不动；本轮独占 **`.qa170`** |
| 未提交工作区保护 | 保留用户本地未跟踪文件：`docs/development-handoff-v1.6-v1.7.md`、`docs/development-manual-v1.7.0.md`、`docs/open-source-manga-parser-port.md`、`docs/review-v1.6.0.md` 及既有 5 个 `tool/*.dart` 脚本，绝不整目录提交或覆盖 |

---

## 2. 数据格式设计与 v1.6.1 → v1.7.0 迁移映射表

### 2.1 存储文件与事务边界

| 文件 / 偏好键 | 格式版本 | 归属语义 | 容灾与事务覆盖 |
|---|---|---|---|
| `library_index.json` | v1（兼容旧版） | 书目目录、书签、收藏、分组、在线书目引用（新增可选 `remoteWorkId`、`urlAliases`、`sourceIdentityRevision`） | `SafeIndex`（`.bak` + `.damaged-*`）+ `RestoreJournal` |
| `reading_progress.json` | v1（兼容旧版） | 高频阅读进度、位置锚点与删除墓碑 | `ReadingProgressStore` + `RestoreJournal` |
| `book_sources.json` | v1（向后兼容旧字段） | 书源永久 ID（`id`）、`legacyIds` 历史别名、`matchKey` 匹配特征、`configVersion`、启停、覆盖与规则 | `SafeIndex` + `RestoreJournal` |
| `source_identity.json` | v1（新增） | 全局历史 `legacyId -> permanentId` 映射表、迁移版本号与中断恢复标记 | 独立原子写入（`.bak` + `.damaged-*`）+ `RestoreJournal` |
| `manga_follows.json` | v1（新增） | 漫画关注记录、稳定章节表（内部 `chapterId`、`sourceChapterId`、`urlAliases`、`legacyKeys`）、成功快照版本与时间、章节已读状态机（`unknown`/`unread`/`reading`/`read`）、已发送通知去重事件 ID | `SafeIndex` 原子写入（`.bak` + `.damaged-*`）+ `RestoreJournal` |
| `offline_manifests.json` | v1（新增） | 离线章节清单（`bookId`、`sourceId`、`chapterId`、`contentVersion`、相对路径、字节大小、SHA-256 摘要、物理页表、完成状态与时间） | `SafeIndex` 原子写入（`.bak` + `.damaged-*`）+ `RestoreJournal` |
| `offline_queue.json` | v1（新增） | 持久化下载任务队列（稳定去重键、状态、已校验页、重试次数、失败原因、更新时间；绝不持久化口令/Cookie/Authorization/短期签名） | 原子写入（`.bak`）+ 启动复核磁盘成品 |
| `offline/<bookId>/<chapterId>/` | 文件目录（新增） | 用户显式下载的授权离线图片与临时分块目录 `.tmp-<taskId>/` | 独立分区统计；普通清缓存不触碰 |
| `lumina_global_search_preset_configured_v1` | SharedPreferences（新增） | 明确区分「从未配置」「已配置部分/全部失效」「用户显式清空」「载入中」 | `RestoreJournal` 覆盖 |

### 2.2 旧版字段兼容与回退策略

- **v1.6.1 → v1.7.0 升级**：
  - 既有 `book_sources.json` 中的 `id` 自动作为当前永久 ID；若检测到历史 `imp_<hash>_<counter>` 并通过匹配归并，旧 ID 记入 `legacyIds` 与 `source_identity.json`，在线书目、书签、进度、分组、搜索预设与后续关注/离线引用同步迁移并保留原 `bookId`。
  - 既有 `BookItem` 的 `currentPage`（1-based）、`BookmarkEntry.pageIndex`（0-based）、`ReadingLocation`、`fileHash` 完整保留；重绑来源时若 `fileHash` 需兼容旧定位修订，保留 `locationRevision` 映射并在 `ReaderSession` 兼容旧 `chapterKey`。
  - `.lrbak` 备份支持继续读取 v1.6.1 的 `formatVersion: 1`；v1.7.0 导出升级为 `formatVersion: 2`（包含 `source_identity.json`、`manga_follows.json` 与预设配置标记，默认**排除**离线图片、临时文件、运行队列、会话与签名地址）；未知高版本（`> 2`）拒绝写入。
- **降级回退至 v1.6.1**：
  - 执行「旧版兼容导出」后，`library_index.json` 与 `book_sources.json` 仍可由 v1.6.1 正常读取，保留原书、进度、书签、收藏、分组与书源配置；v1.6.1 无法识别的新增文件（`manga_follows.json`、`offline_manifests.json`、`offline_queue.json`、`source_identity.json`）在降级期间静默保留于磁盘（不破坏旧版读取），重新升级至 v1.7.0 后可继续识别；若降级期间在旧版修改/删除书目，再次升级时需重新核对关注与离线清单。

---

## 3. 性能预算（开发前设定）

| 指标 | 基线参考（v1.6.1） | v1.7.0 预设预算 |
|---|---|---|
| 300 MiB CBZ 单页打开与首末页字节读取 | 28 ms / 峰值 RSS 244–255 MiB | 不劣于基线（≤ 50 ms，RSS ≤ 270 MiB） |
| 千本书库筛选与多维排序 | 100 次进度更新后全排序一致 | 不回退，主/副进度写量分开统计 |
| 1,000 条合成书源包本地解析 + 预检 | 新增能力 | 解析与去重预检 ≤ 1,500 ms，取消延迟 ≤ 300 ms |
| 后台下载并发期间前台翻页请求等待 | 新增能力 | 前台交互优先级优先取得调度槽位，不被后台下载饿死 |
| 断网冷启动打开已下载章节 | 新增能力 | 外网请求数严格 = **0**，首图可读 ≤ 500 ms |
| M5 固定响应离线回放重复运行 | 新增能力 | 同输入两次规范化/回放输出 100% 字节一致 |

---

## 4. 逐批实施与验证流水

### 批次 0 / M5 起步（最小回放样本与版本初始化）
- **状态**：已完成
- **变更文件**：`pubspec.yaml`、`lib/core/update/app_update_service.dart`、`test/v170_rule_replay_test.dart`、`docs/verification-v1.7.0.md`
- **执行命令与结果**：
  - `flutter analyze --no-pub` → `No issues found!`（退出码 `0`）
  - `flutter test --no-pub -r expanded test/v170_rule_replay_test.dart test/app_update_service_test.dart` → **7 passed / 0 failed**（退出码 `0`）
  - 覆盖：旧平铺与嵌套 Legado 规则归一化幂等、未知字段保留、Base64+Zlib 压缩包解包、JS 脚本仅解析不执行、固定本地 HTTP 服务的 Gutendex / OPDS / CustomJSON 重复回放一致性，以及 401 / 429 / 500 / 畸形 JSON / 合法 PNG 与 HTML 冒充图片响应契约。
- **缺口**：原生 Android Kotlin 侧规则回放与 `tool/source_pack.dart` CLI 在批次 5（M5 完整工具链）补齐。

### 批次 1 / M1（永久书源身份与引用迁移）
- **状态**：已完成
- **变更文件**：`lib/core/models/book_source.dart`、`lib/core/models/book.dart`、`lib/features/reader/reader_session.dart`、`lib/core/storage/restore_journal.dart`、`lib/core/storage/library_store.dart`、`lib/core/sources/source_identity.dart`、`lib/core/sources/source_import_export.dart`、`lib/features/library/library_providers.dart`、`lib/features/discover/discover_providers.dart`、`lib/features/discover/source_manager.dart`、`lib/features/discover/source_transfer.dart`、`lib/features/reader/online_manga_reader_screen.dart`、`test/v170_source_identity_test.dart`
- **执行命令与结果**：
  - `flutter analyze --no-pub` → `No issues found!`（退出码 `0`）
  - `flutter test --no-pub -r expanded test/v170_source_identity_test.dart test/legacy_source_import_test.dart` → **8 passed / 0 failed**（退出码 `0`）
  - 覆盖：M1-A 反序双导入稳定永久 ID（`src_<16hex>`）与同书不重复、同名异源冲突禁止自动合并；M1-B 更新保留永久 ID/现有凭据、字段差异预览、另存/跳过；M1-C 域名重绑保留原 `bookId`/收藏/书签/`ReadingLocation`/预设、跨域清旧会话并标记 `requiresReauth`、新入口重加命中原书；M1-D 在写入别名表、书目与预设之间注入故障并冷重启，`RestoreJournal` 完整回滚至一致旧状态；删除影响预览、仅停用与删除保记录及旧 `.lrbak` 备份恢复。
- **缺口**：M2 关注记录与 M3 离线清单的重绑联动钩子在批次 2、3 注册接入。

### 批次 2 / M2（漫画关注、追更与目录差异）
- **状态**：已完成
- **变更文件**：`lib/core/models/manga.dart`、`lib/core/manga/manga_follow.dart`、`lib/features/manga/manga_follow_provider.dart`、`lib/features/library/bookshelf_body.dart`、`lib/features/library/bookshelf_cards.dart`、`lib/features/discover/discover_providers.dart`、`test/v170_chapter_diff_test.dart`
- **执行命令与结果**：
  - `flutter analyze --no-pub` → `No issues found!`（退出码 `0`）
  - `flutter test --no-pub -r compact test/v170_chapter_diff_test.dart test/v170_source_identity_test.dart test/bookshelf_batch_selection_test.dart test/widget_test.dart` → **34 passed / 0 failed**（退出码 `0`）
  - 覆盖：M2-A..M2-F 全部目录回放、已读状态机、取消关注保书目、并发慢响应乱序拒绝、单源退避隔离与漫画页追更入口。
- **缺口**：系统后台定时推送受 Android Doze / OEM 限制，采用应用内主动/手动刷新 + 用户自愿开关与去重事件表，不承诺精确到点后台唤醒。

### 批次 3 / M3（授权内容离线下载与零外网阅读）
- **状态**：已完成
- **变更文件**：`lib/core/offline/offline_download.dart`、`lib/features/manga/offline_download_provider.dart`、`lib/core/storage/storage_manager_service.dart`、`lib/core/storage/library_backup_service.dart`、`lib/features/discover/discover_providers.dart`、`lib/features/library/bookshelf_body.dart`、`lib/features/reader/online_manga_reader_screen.dart`、`test/v170_offline_queue_test.dart`、`test/v170_offline_reader_test.dart`
- **执行命令与结果**：
  - `flutter analyze --no-pub` → `No issues found!`（退出码 `0`）
  - `flutter test --no-pub -r compact test/v170_offline_queue_test.dart test/v170_offline_reader_test.dart test/v160_p5_backup_restore_rebind_test.dart test/v161_storage_test.dart` → **21 passed / 0 failed**（退出码 `0`）
  - 覆盖：M3-A 连点三次仅 1 任务 12 成品、单图仅请求 1 次且队列/清单零凭据明文；M3-B 前 5 页落盘第 6 页写一半中断后重启，前 5 页重下 = 0 且第 6 页走 HTTP `Range` 续传；M3-C 飞行模式冷启动读取 2 章 24 页与书签定位，外网请求数严格 = **0**，清普通缓存后仍可读；M3-D 破坏第 4 页仅修复第 4 页（1 次 GET）、401 暂停鉴权、200 误返 HTML 拒落盘、空间不足暂停、无 `Content-Length` 兼容；M3-E/M3-F 暂停重启不自动续跑、取消清理不复活、2 本书旧备份恢复至 3 本书库保留第 3 本及其有效离线成品。
- **缺口**：真机飞行模式实测将在批次 7（V2454A `.qa170`）经用户确认或可控断网条件下执行。

### 批次 4 / M4（分阶段诊断、统一脱敏、搜索预设防扩权与大包分批管理）
- **状态**：已完成
- **变更文件**：`lib/core/sources/bulk_source_import.dart`、`lib/core/sources/source_diagnostics.dart`、`lib/core/sources/book_source_service.dart`、`lib/features/discover/discover_providers.dart`、`lib/features/discover/global_search_preset.dart`、`lib/features/discover/discover_screen.dart`、`lib/features/discover/book_source_detail_screen.dart`、`lib/features/discover/source_transfer.dart`、`test/v170_source_management_test.dart`
- **执行命令与结果**：
  - `flutter analyze --no-pub` → `No issues found!`（退出码 `0`）
  - `flutter test --no-pub -r expanded test/v170_source_management_test.dart test/v142_n7_diagnostics_test.dart test/v142_n4_n6_cancel_scheduler_test.dart` → **14 passed / 0 failed**（退出码 `0`）
  - 覆盖：M4-A 五阶段健康诊断（搜索/详情/目录/取页/图片，OPDS 标示「不适用」，前置失败标示后续「未执行」，不改写/自动停用书源）；M4-B 统一脱敏覆盖账号、密码、Cookie、Basic/Bearer、查询词、路径参数、签名 URL 与响应正文；M4-C 预设状态机区分载入中/读取失败/从未配置/部分失效/全部失效（发出 0 请求）/显式清空/恢复默认，并覆盖停用、删除与重绑；M4-D/E 200 条与 1,000 条合成包分组与类型筛选、跨批去重、批次写入失败仅重试失败批（最终 198 唯一有效源）、区分已导入与未联网验证，以及 1,000 条预览（< 1,500ms）与协作取消（< 300ms）。
- **缺口**：真机界面滚动与大包导入交互将在批次 7 实测。

### 批次 5 / M5（规则适配工具链与 Dart/Kotlin 双端离线回放）
- **状态**：已完成
- **变更文件**：`lib/core/sources/source_pack_pipeline.dart`、`tool/source_pack.dart`、`test/v170_rule_replay_test.dart`、`android/app/src/test/kotlin/com/luminaread/lumina_read/engine/MangaWebEngineRuleReplayTest.kt`
- **执行命令与结果**：
  - `flutter analyze --no-pub` → `No issues found!`（退出码 `0`）
  - `flutter test --no-pub -r expanded test/v170_rule_replay_test.dart test/ported_manga_sources_test.dart test/source_packs_explore_test.dart` → **8 passed / 0 failed**（完整工作区存在未入库本地 `exports/`，故 `ported_manga_sources_test` 1 项与 `source_packs_explore_test` 3 项均正常执行通过；将在批次 7 干净副本复测并如实记录无 `exports/` 时的 4 项跳过）
  - `.\gradlew.bat :app:testDebugUnitTest --offline` → `BUILD SUCCESSFUL`（**15 passed / 0 failed**，在原有 11 项基础上新增 `MangaWebEngineRuleReplayTest` 4 项全链路 JVM 回放用例）
  - 工具链命令：`dart run tool/source_pack.dart --input <file> --output <dir> [--dry-run] [--mode share|private] [--license <spdx>] [--help]`（退出码 `0`=成功、`2`=参数/覆盖保护错误、`3`=文件/格式/零有效源失败；`--dry-run` 不写盘且不修改输入；正式导出分离 `sources.share.json` 与 `sources.private.json` 并附 `report.json` 记录工具版本、许可、输入 SHA-256、逐项统计与语义差异；二次规范化严格幂等；正序/倒序/压缩包/Dart 导入导出永久 ID 100% 一致；脚本与未知字段原样保留且解析阶段不执行脚本）。
  - 双端契约对照：`MangaWebEngineRuleReplayTest` 覆盖搜索（UTF-8 编码、正则替换 `##`、`||` 回退、自定义 UA）、302 重定向详情页、目录顺序、多页 `nextContentUrl` 图片顺序与 Referer/UA、POST 表单与 Rhino `@js:` + `org.jsoup.Jsoup`、401/500/缺失 `bookList` 异常分类，以及预取消零请求。
- **缺口**：仅私有未入库大包样本的 4 项测试在干净副本中按条件跳过（核心合成回放完全不依赖私有样本）。

### 批次 6 / M6（原生引擎拆分进入条件评估）
- **状态**：**条件未满足，延期**（保持 `MangaWebEngine.kt` 与 `SourceEnginePlugin.kt` 现有稳定入口与全部 MethodChannel 签名零破坏，未勾选已完成）
- **变更文件**：`test/v170_rule_replay_test.dart`（补充 Dart 桥接载荷契约与桌面端不支持能力前置提示测试）、`docs/verification-v1.7.0.md`
- **覆盖表与进入条件核查**：

| 职责边界 | 现有 JVM / Dart 回放覆盖 | 尚缺回放样本（阻断拆分的证据缺口） | 风险说明 |
|---|---|---|---|
| 会话管理 (`SourceCookieManager`) | `MangaWebEngineCookieTest` (2 项)：同域/跨域隔离、`Max-Age=0` 注销墓碑、脚本 vs 服务端 Cookie、会话清除 | 跨 302 跨域重定向跳转期间的 Cookie/Authorization 剥离实测 | 单独抽出而其他模块未完成全覆盖易产生隐蔽循环依赖 |
| 请求调度与取消 (`SourceTaskScheduler`) | `MangaWebEngineCancelSchedulerTest` (5 项) + `RuleReplayTest` 预取消 (1 项)：并发限流、交互抢占、队列超时、429/503 有限重试、POST 不重试、取消中断 | 无显著缺口（`SourceTaskScheduler.kt` 已是独立文件） | 已独立，无需额外拆分 |
| 网络传输与编码 (`fetch` / `decodeBody`) | `MangaWebEngineUaTest` (4 项) + `RuleReplayTest` (302、UTF-8、POST、401/500) | GBK / GB18030 / Shift-JIS 字符集探测与响应解压缩边界样本、跨主机 302 凭据剥离样本 | 拆出传输层若编码回退顺序偏差会导致老旧中文/日漫站点乱码 |
| 请求构造 (`buildSearchRequest` / `buildExploreRequest`) | 静态模板 `{{key}}`、POST JSON/表单体、5 层 UA 合并 | `exploreUrl` 内嵌 `@js:` 动态返回 `Map`/`headers` 字符串、非 UTF-8 表单编码、翻页 `{{page}}` 规则样本 | 依赖 `RuleEvaluator.runJsRaw`，在规则求值未全量锁定前强行拆离易引入循环引用 |
| 规则求值 (`RuleEvaluator`，~975 行) | CSS 选择器、`||` 回退、`##regex##rep` 正则替换、多页 `nextContentUrl` 顺序 | `@json:` JSONPath、`&&` 合并、`%%` 交错合并、`tag.`/`class.`/`id.` 简写、`@css:` 前缀与复杂 HTML 属性提取边界样本 | 占比最大且承载 848+ 外部规则方言，缺少全方言回放即拆分有极高回归风险 |
| 脚本桥 (`JsBridge` / `JsSource` / `JsCache`) | 基础 `@js:` 与 `org.jsoup.Jsoup` DOM 解析 | `java.ajax` / `java.post` / `java.base64Encode` / `java.md5Encode` / `java.hexDecodeToString` / `java.put/get` / `JsSource` 持久化变量 / `JsCache` TTL 回放样本 | 与 `MangaWebEngine` 实例状态耦合，缺脚本桥全套回放易破坏登录态和加密解密规则 |
| MethodChannel 桥接 (`SourceEnginePlugin`) | Dart 侧载荷契约 + 桌面端不支持能力前置提示 + Android 实机集成 | Robolectric / Android Instrumentation 级 `MethodChannel` 全量自动化回放 | 纯 JVM 单测无法覆盖 `android.os.Handler(Looper.getMainLooper())` 主线程派发 |

- **延期决定与补测计划**：
  1. 严格遵循手册第七节 M6 准则（*"缺样本则交付补测计划、覆盖表、延期原因和风险，标为‘条件未满足，延期’。不能勾选已完成"*），本轮**不强行拆分 `MangaWebEngine.kt`**，避免在规则方言与脚本桥缺少完整等价证明的前提下破坏 848+ 线上图源兼容性。
  2. 已在本轮（M5）先建立 `MangaWebEngineRuleReplayTest.kt`（使 JVM 测试从 11 项提升至 15 项），并验证桌面端在调用前明确抛出/提示不支持 Android 原生 JS/Jsoup 引擎，同时保留 OPDS / Gutendex / CustomJSON 正常运行。
  3. 下一阶段补测计划：在独立分支补齐上述 7 项缺失的合成 JVM/Instrumentation 回放样本（目标覆盖 `RuleEvaluator` 与 `JsBridge` 所有公开方法），达成全方言 0 差异后再按「网络传输 → 请求构造 → 规则求值 → 脚本桥 → 会话管理」顺序逐类纯移动提交。
