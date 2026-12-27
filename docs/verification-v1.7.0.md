# Lumina Read v1.7.0+15 验收与开发追踪记录

> 本文档按 `docs/development-manual-v1.7.0.md` 逐批记录开发基线、数据格式与旧版映射、性能预算、每批命令输出、测试证据与缺口，供独立审查复核。

---

## 1. 基线与版本信息

| 项目 | 实测记录 |
|---|---|
| 目标版本 / 构建号 | `1.7.0+15`（同步于 `pubspec.yaml` 与 `lib/core/update/app_update_service.dart`） |
| 开发分支 | `release/v1.7.0`（切自 `release/v1.6.1` 基线提交） |
| 基线分支 / 完整 SHA | `release/v1.6.1` / `45a4a26726853ea427017c7648e1a8cca97f74e4`（`origin/main` 落后于 `b3055e9`，未从 `main` 切分） |
| 候选 SHA / 远端核对 | 最终候选提交 SHA 在交付消息补充；本次对话未获推送授权，远端 `origin/release/v1.7.0` 尚无记录（`git ls-remote --heads origin release/v1.7.0` 为空），成果保留在本地 `release/v1.7.0` |
| 工具链 | Windows 11 x64，Flutter `3.50.3` (stable)，Dart `3.14.3`，Gradle `9.5.0`，JDK 17 |
| 预检基线测试（`45a4a26`） | `flutter analyze --no-pub`：0 issues；`flutter test --no-pub`：**168 passed / 0 failed / 0 skipped**（含 4 项依赖本地未入库 `exports/` 的测试）；Android JVM `testDebugUnitTest --offline`：**11 passed / 0 failed** |
| 真机与隔离包 | V2454A（Android 17）；正式包 `com.luminaread.lumina_read` 保持 `1.6.1+14` 不动；历史 `.qa132` 保留不动；本轮独占 **`.qa170`** |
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

---

## 5. 任务交付总表（对应手册第九节）

| 任务编号 | 实现文件与提交 | 回归用例 | 证据位置 | 状态 |
|---|---|---|---|---|
| 批次 0 / 版本与基线 | `pubspec.yaml`、`app_update_service.dart`、`test/v170_rule_replay_test.dart`（`f60a91b`） | `test/v170_rule_replay_test.dart`、`test/app_update_service_test.dart` | 第 1、2、3、4 节 | **已通过** |
| **M1** 永久书源身份与迁移 | `lib/core/sources/source_identity.dart`、`book_source.dart`、`book.dart`、`reader_session.dart`、`restore_journal.dart`、`source_import_export.dart`、`discover_providers.dart`、`source_manager.dart`、`source_transfer.dart`、`online_manga_reader_screen.dart`（`bcec2c0`） | `test/v170_source_identity_test.dart`、`test/legacy_source_import_test.dart`、`test/v170_migration_fault_test.dart` | 第 6.1 节 | **已通过** |
| **M2** 漫画追更与目录差异 | `lib/core/manga/manga_follow.dart`、`manga.dart`、`manga_follow_provider.dart`、`bookshelf_body.dart`、`bookshelf_cards.dart`（`8cb65a8`） | `test/v170_chapter_diff_test.dart`、`test/v170_ui_test.dart` | 第 6.2 节 | **已通过** |
| **M3** 授权离线下载与阅读 | `lib/core/offline/offline_download.dart`、`offline_download_provider.dart`、`storage_manager_service.dart`、`library_backup_service.dart`、`online_manga_reader_screen.dart`（`a8ca8c9`、`9c0406d`） | `test/v170_offline_queue_test.dart`、`test/v170_offline_reader_test.dart`、`test/v170_migration_fault_test.dart` | 第 6.3 节 | **已通过** |
| **M4** 诊断脱敏、预设与大包 | `lib/core/sources/bulk_source_import.dart`、`source_diagnostics.dart`、`discover_providers.dart`、`global_search_preset.dart`、`discover_screen.dart`、`book_source_detail_screen.dart`、`source_transfer.dart`（`a46f0cd`、`9c0406d`） | `test/v170_source_management_test.dart`、`test/v142_n7_diagnostics_test.dart`、`test/v142_n4_n6_cancel_scheduler_test.dart` | 第 6.4 节 | **已通过** |
| **M5** 规则适配工具链与回放 | `lib/core/sources/source_pack_pipeline.dart`、`tool/source_pack.dart`、`test/v170_rule_replay_test.dart`、`MangaWebEngineRuleReplayTest.kt`（`c581245`、`140062e`） | `test/v170_rule_replay_test.dart`、`MangaWebEngineRuleReplayTest.kt`、`test/ported_manga_sources_test.dart`、`test/source_packs_explore_test.dart` | 第 6.5 节 | **已通过** |
| **M6** 原生引擎拆分评估 | `docs/verification-v1.7.0.md`、`test/v170_rule_replay_test.dart`（`140062e`） | 15 项 JVM 回放 + Dart 桥接载荷与桌面能力前置检查 | 第 4 节批次 6 | **条件未满足，延期** |
| 故障注入与窄屏/大字号 UI | `test/v170_migration_fault_test.dart`、`test/v170_ui_test.dart`（`ddb648d`） | 5 项迁移/容灾 + 3 项 320px/1.4x/浅深主题/排序测试 | 第 7、8 节 | **已通过** |
| V2454A `.qa170` 真机升级 | 隔离 `.qa170` 双包构建与基线预置完成，升级后交互因 USB 断连中断 | 见第 9 节 | 第 9 节 | **部分完成（待重连补测）** |

---

## 6. M1–M5 逐项验收证据

### 6.1 M1 旧 ID → 新 ID → 书目与引用迁移对照（`test/v170_source_identity_test.dart`）

| 场景 | 迁移前 | 迁移后 | 逐项差异与不变式 |
|---|---|---|---|
| M1-A 正序/倒序双导入 | 两份无 ID 规则（`alpha`、`beta`）正序与倒序各导入一次 | 均生成确定性永久 ID `src_<16hex>`（脱离 `String.hashCode` 与批内序号） | 书源数 = 2（0 重复）；在线书目 `bookId` 保持唯一；同名异源判为 `conflict`，默认另存/跳过，禁止自动合并 |
| M1-B 更新覆盖与凭据保护 | 本地已配 `authUsername`/`authPassword`/`cookieHeader` | 含空凭据的新规则包更新覆盖 | 保留原永久 ID、原 `authUsername`/`authPassword`/`cookieHeader` 与分组；展示字段差异；支持更新/另存/跳过 |
| M1-C 跨域名重绑 | `oldSrc` (`old.example.test`) → `newSrc` (`new.example.test`)，含书目、书签、`ReadingLocation`、搜索预设、追更记录、离线清单 | `source_identity.json` 记入 `oldId -> newId`；书目保留原 `bookId`/`fileHash`/`compatRevisions`/书签/收藏/定位；预设与追更/离线同步重绑 | 跨域清除旧源运行期会话并标记 `requiresReauth = true`；通过新入口再次添加同一作品命中原 `bookId`（书目总数不变） |
| M1-D 事务故障回滚 | 在 `afterAliasWrite` / `afterSourcesWrite` / `afterBooksWrite` / `afterPresetWrite` 注入异常 | `RestoreJournal.recover` 完整回滚至一致旧状态 | 书源、书目、别名表与预设全部回到事务前快照；冷重启后可继续正常重绑与保存 |
| 删除影响与旧包恢复 | 删除前计算受影响书目/追更/离线/预设 | 「仅停用」与「删除保留记录」均不删书目、书签和离线原件 | 旧 `.lrbak` 恢复进新版库保留历史引用且可读 |

### 6.2 M2 目录序列 → 匹配依据 → 新增/已读/未读 → 书签与续读落点（`test/v170_chapter_diff_test.dart`）

| 编号 | 目录输入序列 | 匹配依据 | 新增 / 已读 / 未读结果 | 书签与续读落点 |
|---|---|---|---|---|
| M2-A | 基准 C01..C12 开头插入 `C00` | `sourceChapterId` 优先匹配 | 仅新增 `1`（C00）；原已读/未读状态保持；C09 顺移至索引 9 | C09 续读仍精确回到第 9 张图（`page=8`, `fraction=0.42`），书签与离线引用不变 |
| M2-B | 中插新章、整表倒序、重复返回同一 `sourceChapterId` | 身份去重（`sourceChapterId` / 规范化 URL） | 倒序本身新增 `0`；重复 ID 去重；二次刷新事件去重，通知新增 `0` | 既有章节阅读态与书签不受影响 |
| M2-C | C09 改标题并换 URL 但 `sourceChapterId` 不变 | `sourceChapterId` 稳定匹配 | 标题更新且旧 URL 记入 `urlAliases`；未读数不凭空增加 | 历史 `chapterKey` 与书签通过别名解析仍落回 C09 |
| M2-D | 两章同名且缺可靠 ID、URL 同时变化 | 无唯一匹配 → 记录 `AmbiguousChapterMatch` | 不猜测合并，不覆盖旧位置 | 展示候选列表与取消入口 |
| M2-E | 401/空目录/分页残缺（`PartialTocException`）/慢响应晚到 | 快照版本与请求代际保护（generation guard） | 成功快照与阅读状态 100% 不变；单源错误退避隔离不影响其他源 | 晚到慢响应被丢弃，错误可见并支持一键重试 |
| M2-F | 成功目录明确移除 C09 | 迁入 `removedChapters` | 标记为来源已移除 | 旧书签仍可查，不悄悄跳到相邻章；授权离线版本仍可访问 |

### 6.3 M3 离线队列、请求统计、离线零请求与清理恢复证据（`test/v170_offline_queue_test.dart`、`test/v170_offline_reader_test.dart`）

| 编号 | 实测统计与核对证据 |
|---|---|
| M3-A | 同章连点 3 次 → 活跃任务严格 = **1**，成品图片 = **12**，正常无重试每张图 `GET = 1`，清单/队列 JSON 经正则断言不含明文口令/Cookie/Authorization/签名参数 |
| M3-B | 前 5 页落盘、第 6 页写半中断后冷重启恢复：前 5 页额外请求数 = **0**，第 6 页携带条件 `Range` + `If-Range` 续传完成，最终 12 页全部通过 SHA-256 与图片头校验 |
| M3-C | 2 章 24 页离线完成后在显式离线模式/断网模拟下冷启动打开、书签定位、翻页、跨章与退出重进：外网请求计数器严格 = **0**；执行普通缓存清理后离线成品与字节完好可读 |
| M3-D | 破坏第 4 页文件后其余 11 页正常可读，单章修复仅重新请求第 4 页（`GET = 1`）；模拟 401/403 停在 `waitingAuth`、200 误返 HTML 拒发布、无 `Content-Length` 正常落盘、剩余空间不足停在 `waitingSpace`（`v170_migration_fault_test`）、用户取消不残留孤儿成品 |
| M3-E | 后台下载与全局搜索并发期间前台翻页优先取得调度容量；取消搜索不取消下载；暂停后重启保持 `pausedByUser` 不自动恢复；取消/删除后迟到回调不重建文件 |
| M3-F | 按章与按书删除准确释放磁盘字节且保留用户书目/书签；将 2 本书旧备份恢复至 3 本书库后，第 3 本书及其有效离线章节仍完整可用 |

### 6.4 M4 预设请求范围、统一脱敏与大包统计（`test/v170_source_management_test.dart`）

| 编号 | 实测结果 |
|---|---|
| M4-A | 五阶段诊断（搜索 → 详情 → 目录 → 取页 → 图片）：OPDS 正常源标示详情/目录/取页「不适用」、搜索与图片「通过」；前置搜索失败后下游标示「未执行」；诊断失败绝不自动停用或改写书源 |
| M4-B | 固定敏感模拟值（`alice_secret_99`、`PW_SUPER_SECRET_42`、`SESS_AAA111`、`COOKIE_VAL_777`、`TOK_99887766`、`SIG_554433`、`MY_PRIVATE_QUERY`、`path_secret_XYZ`、`LEAKED_BODY_TOKEN`）在界面摘要、分阶段输出、导出/剪贴板脱敏日志中检出数全部 = **0** |
| M4-C | `resolveGlobalSearchTargetsDetailed` 严格区分 7 种状态：`loading`(0 请求) / `loadFailed`(0 请求) / `unconfiguredDefault`(默认前 5) / `configuredValid` / `configuredPartial`(仅搜有效项不扩权) / `allInvalid`(发出 **0** 次 HTTP 请求并提示重选/恢复默认) / `explicitlyCleared`(发出 **0** 次请求)；覆盖停用、删除与重绑 |
| M4-D / M4-E | **200 条合成包**（含 1 无效项 + 1 跨批重复）：按分组筛选正常；第 2 批注入写入失败后仅重试失败批，无重复，最终落盘 **198** 唯一有效源，`verifiedAvailableCount = 0`，`unverifiedCount = importedCount`；**1,000 条合成包**（含 1 无效项 + 9 跨批重复）：本地解析与去重预览 `< 1,500 ms`（预算内），协作取消响应 `< 300 ms` 且已提交批次完整保留 |

### 6.5 M5 规则适配工具链与双端回放（`tool/source_pack.dart`、`test/v170_rule_replay_test.dart`、`MangaWebEngineRuleReplayTest.kt`）

- **样本生成与许可**：全套合成测试样本（Apache-2.0 clean-room，无私有规则、真实域名或凭据），涵盖旧平铺 Legado、嵌套 Legado、JS 脚本 Legado、Base64+Zlib 压缩包、Gutendex、OPDS、CustomJSON、未知字段、重复与无效记录。
- **工具命令与退出码**：`dart run tool/source_pack.dart --input <file> --output <dir> [--dry-run] [--mode share|private] [--license <spdx>] [--help]`；实测 `--help` 退出码 `0`、缺参退出码 `2`、缺文件退出码 `3`、`--dry-run` 不建输出目录且输入文件字节不变、正式导出生成 `sources.share.json` / `sources.private.json` + `report.json`。
- **幂等与一致性**：连续两次规范化输出 JSON 字节 100% 一致；正序、倒序、Base64+Zlib、以及经 `SourceImportExport.parseRawPayload` 重导入生成完全相同的永久 ID 集合；`share` 模式自动剔除含私密参数/凭据/脚本条目，`private` 模式保留未知字段与脚本原文且零执行。
- **双端契约对照**：Dart 侧载荷结构与 Kotlin `MangaWebEngine`（15 项 JVM 测试）完全一致；桌面端调用原生 JS 引擎前先抛 `UnsupportedError` 并于诊断标示 `platformUnsupported`，同时 OPDS 等标准源保持可运行。

---

## 7. 数据格式、备份升级/回退与故障恢复证据（`test/v170_migration_fault_test.dart`）

- **备份格式**：`.lrbak` 升级至 `formatVersion: 2`（向后兼容读取 v1，拒绝未知 v3 并返回明确错误消息，不写坏本地库）；默认纳入书目、进度、书签、脱敏书源、`source_identity.json`、`manga_follows.json` 与 `globalSearchPresetConfigured`，明确**排除**离线图片、运行队列、临时目录、口令/Cookie/Authorization/短期签名地址。
- **主备损坏与续写**：破坏 `source_identity.json`、`manga_follows.json`、`offline_manifests.json` 主文件后均自动从 `.bak` 恢复并归档 `.damaged-*`，恢复后继续写入成功；主备同时损坏时明确抛 `FormatException` 暂停写入，绝不静默清空。
- **事务中断与容量不足**：在 `SourceMigrationService.rebindSource` 写入书目后注入故障，冷重启由 `RestoreJournal` 完整回滚并可再次成功迁移；低剩余磁盘空间（512 B < 10 MiB 预留）时离线任务进入 `waitingSpace`，不污染已完成清单。

---

## 8. 静态分析与双环境全量回归统计

| 验证环境 | `flutter analyze --no-pub` | Flutter 测试（通过 / 失败 / 跳过） | Android JVM 测试（通过 / 失败 / 跳过） | `git diff --check` |
|---|---|---|---|---|
| 基线（`45a4a26`，完整工作区） | 0 issues | 168 / 0 / 0 | 11 / 0 / 0 | 0 |
| 候选（`9c0406d`，完整工作区） | **0 issues** | **205 / 0 / 0** | **15 / 0 / 0** | **0** |
| 候选（`9c0406d`，**干净 git worktree 副本**） | **0 issues** | **201 / 0 / 4** | **15 / 0 / 0** | **0** |

> **干净副本 4 项跳过说明**：`test/ported_manga_sources_test.dart`（1 项）与 `test/source_packs_explore_test.dart`（3 项）通过 `skip: !File('exports/...').existsSync()` 保护未入库本地私有规则包；干净源码副本不含 `exports/`，因此 4 项按预期跳过，其余 201 项核心与合成回放回归全部通过（0 失败）。

---

## 9. V2454A 真机（`.qa170`）与性能实测记录

- **设备与包隔离**：V2454A（Android 17）；正式应用 `com.luminaread.lumina_read`（`1.6.1+14`，签名摘要 `[11d6af36]`）与 `.qa132` 全程未触碰；本轮双包均使用独立后缀 `.qa170` 与一致调试签名（SHA-256 `7596f3285e391cf54494b0b2a3a0124a15885ffc27864561f0d669ccad4a809d`）。
- **QA 包 `aapt2` / `apksigner` 核验**：
  - 基线 QA 包（`45a4a26`）：`com.luminaread.lumina_read.qa170`，`versionCode=14`，`versionName=1.6.1`，APK SHA-256 `EC445A72D91F4FC7A8F17B971A5F0F5905841573C98AD12E7A4E04211A68C0BB`
  - 候选 QA 包（`9c0406d`）：`com.luminaread.lumina_read.qa170`，`versionCode=15`，`versionName=1.7.0`，APK SHA-256 `D7B9C9DE91A81101BEE4E7DBAFA253F1DAF1D4E420A7AC776051670B71343559`
- **基线 v1.6.1+14 `.qa170` 实机预置与 3 轮性能基线（已完成）**：
  - 预置合成书库（`qa_novel.txt` SHA-256 `98a98591f06bf3761fbaec33a322e6ff1a73951433259f122af46682b3976d13`、`qa_comic.cbz` SHA-256 `f94e84f42d2a67bba1a7019465b2ecaee5ea398a6b291aee62ef8ed89a956f72`、在线漫画 `imp_qa_legacy_0` + 书签 + 2 组书源）。
  - 冷启动（3 轮 `am start -W TotalTime`）：`1342 ms / 1333 ms / 1500 ms`，中位数 **`1342 ms`**。
  - 热启动（3 轮 `am start -W TotalTime`）：`48 ms / 48 ms / 46 ms`，中位数 **`48 ms`**。
  - 内存（`dumpsys meminfo`）：`TOTAL PSS = 532,290 KB (519.8 MiB)`，`TOTAL RSS = 687,752 KB (671.6 MiB)`（Debug 构建）。
- **主机侧 P1 性能基准对照（`test/benchmarks/v160_baseline_bench_test.dart`）**：
  - `import_epub_first_ms=94`、`import_epub_dup_ms=3`、`txt_open_parse_ms=29`、`txt_search_ms=16`、`epub_open_parse_ms=64`、`cbz_2mb_open_first_last_ms=7`
  - 100 次翻页进度落盘（1/100/1000 本书库）：均为 `20 flushes / 4,191 bytes`（耗时 `192 / 198 / 206 ms`，主目录 0 重写）
  - 1000 本书库 100 次筛选与最近阅读计算：`3 ms`；进程 RSS：`223.3 MiB`（峰值 `229.1 MiB`）
- **真机未完成项（如实记录，绝不伪造通过）**：
  - 在基线第 3 轮截图拉取 9% 时刻，V2454A USB ADB 物理断连（`adb devices` 为空），导致 **v1.7.0+15 `.qa170` 覆盖升级安装、升级后 3 轮冷热对照、真机 M1–M5 交互验证、真机飞行模式验证（须用户授权切换网络）及 `.qa170` 卸载清理尚未在真机执行**。
  - 当前 V2454A 设备上仍保留隔离测试包 `com.luminaread.lumina_read.qa170`（`v1.6.1+14`），正式包 `com.luminaread.lumina_read`（`1.6.1+14`）与 `.qa132` 完好无损。重连 USB 后即可直接对已构建好的候选 QA 包执行 `adb install -r` 补完真机对比并卸载 `.qa170`。

---

## 10. 正式构建产物、未验证平台、已知风险与复现方法

- **正式 Release APK（已清除 `LUMINA_APP_ID_SUFFIX`，未自动安装到正式应用）**：
  - 产物路径：`build/app/outputs/flutter-apk/LuminaRead-v1.7.0+15.apk`（与 `app-release.apk` 字节一致）
  - 大小：`88,287,280` 字节（84.2 MB）
  - SHA-256：`9F36B2383259E8A9B1845CE9744F290423B812F20C4458DD2E5A9F155153C098`
  - `aapt2` / `apksigner` 核验：`package='com.luminaread.lumina_read'`，`versionCode=15`，`versionName='1.7.0'`，签名证书 SHA-256 `7596f3285e391cf54494b0b2a3a0124a15885ffc27864561f0d669ccad4a809d`（与 `v1.1.0+2`–`v1.6.1+14` 保持连续一致）。
- **未验证平台 / 场景**：
  - **macOS**：未构建与实测（含文件沙箱授权）。
  - **Windows 桌面实机 GUI**：仅运行 Flutter VM 单元测试与工具链 CLI，未手工验证 Windows 窗口拖拽、长路径与外部解压工具。
  - **Android 真机升级后闭环与设备级飞行模式**：因 V2454A USB 中途断连未完成（见第 9 节）。
- **已知风险**：
  1. M6 原生引擎拆分因缺少 7 类动态 Legado 方言/脚本桥回放样本而延期，保持原单文件实现。
  2. V2454A 真机升级后实测与 `.qa170` 清理待 USB 重连后补完。
  3. 正式 Release 构建沿用既有工程签名配置（Debug keystore），本轮按约束未改动签名配置。
  4. 本次对话未获 `git push` 授权，提交保留在本地分支 `release/v1.7.0`。
- **一键复现命令**：
  ```powershell
  flutter pub get
  flutter analyze --no-pub
  flutter test --no-pub -r expanded
  dart run tool/source_pack.dart --help
  Push-Location android; .\gradlew.bat :app:testDebugUnitTest --offline; Pop-Location
  git diff --check
  ```
- **工作区保留未提交文件（绝不纳入本轮提交）**：
  - `docs/development-handoff-v1.6-v1.7.md`、`docs/development-manual-v1.7.0.md`、`docs/open-source-manga-parser-port.md`、`docs/review-v1.6.0.md`
  - `tool/adapt_explore_sources.dart`、`tool/adapt_full_848.dart`、`tool/assemble_manga_sources.dart`、`tool/clean_sources.dart`、`tool/port_venera_sources.dart`
  - 本地未跟踪 `exports/` 与构建产物 `build/` 均未被暂存或提交。
