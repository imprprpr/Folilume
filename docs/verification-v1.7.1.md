# Lumina Read v1.7.1+16 稳定性修复验收记录

> 依据 `docs/repair-handoff-v1.7.1.md` 第 1–4 节与 `docs/review-v1.7.0.md` 原始编号（B01–B03、H01–H12、M01–M04 共 19 项），逐批记录复现、修复、测试证据、旧版对照与剩余风险，交回原审查对话独立复审。

---

## 1. 基线、分支与数据保护

| 项目 | 实测记录 |
|---|---|
| 目标版本 / 构建号 | `1.7.1+16`（已同步于 `pubspec.yaml` 与 `lib/core/update/app_update_service.dart`） |
| 开发分支 | `release/v1.7.1`（切自 `release/v1.7.0` 基线提交，未经另行授权不推送、不合并 `main`、不打标签、不发布 Release） |
| 本轮修复基线 SHA | `2e954354fd545807b48f5257617b7e5a502f6ae8`（`release/v1.7.0`） |
| 旧版历史基线 SHA | `45a4a26726853ea427017c7648e1a8cca97f74e4`（`release/v1.6.1`，已验证为 `2e95435` 的祖先） |
| 候选 SHA | 最终候选提交 SHA 在交付消息补充，避免文件引用自身提交 |
| 延续范围约束 | 延续 M6「条件未满足，延期」，`android/app/src/main` 原生引擎生产代码零改动；不启动下一阶段新功能 |
| 工作区未跟踪保护 | 保留所有用户本地未跟踪文件（`docs/development-handoff-v1.6-v1.7.md`、`docs/development-manual-v1.7.0.md`、`docs/open-source-manga-parser-port.md`、`docs/repair-handoff-v1.7.1.md`、`docs/review-v1.6.0.md`、`docs/review-v1.7.0.md` 及既有 5 个 `tool/*.dart` 脚本），绝不修改或纳入提交 |
| 真机与隔离包状态 | 开工核查 `adb devices` 为空；若后续接入设备，仅使用独立未占用后缀 `.qa171`，绝不触碰正式应用 `com.luminaread.lumina_read`、`.qa132` 或 `.qa170` |

---

## 2. 19 项问题逐项修复追踪表（B01–B03、H01–H12、M01–M04）

> 状态取值：`已验证` / `部分验证` / `未验证` / `失败` / `有反证`。

| 编号 | 级别 | 根因摘要 | 实现文件与提交 | 复现输入与修复前后观测 | 回归测试与证据 | 状态 | 剩余风险 |
|---|---|---|---|---|---|---|---|
| B01 | P0 | 同 ID 跨主机/协议/端口/账号更新沿用旧 Cookie 与 BasicAuth；编辑跨源与 41+ 大包未清理失效会话 | `source_identity.dart`、`bulk_source_import.dart`、`discover_providers.dart`、`source_transfer.dart`（本批提交） | 复现：同 ID 不同主机/协议/端口/账号导入旧版返回 `update` 并带旧 Cookie/Auth 头；修复后划为 `conflict` 且显式更新亦清空旧凭据并清理 Dart/原生会话与请求组，大包 42 条与编辑跨源均 0 泄露 | `test/v171_p0_security_integrity_test.dart`（2 项）+ `v170_source_identity_test` | **已验证** | 跨账号受限离线成品冻结在第三批 H06 继续强化 |
| B02 | P0 | `_safeResolve` 仅校验整个书库边界且 `_safeSeg` 可目录碰撞，`MediaCacheBudget.busy` 未覆盖跟踪目录内子文件 | `offline_download.dart`、`media_cache_budget.dart`（本批提交） | 复现：指向根原件 `synthetic-original.txt` 的异常清单旧版会删原件；修复后改用 SHA-256 不可碰撞目录键 + 严格 `vault/offline/` 归属、防符号链接、共享引用与在用校验，原件/索引/共享页/在用文件 100% 保留且返回拒绝清单 | `test/v171_p0_security_integrity_test.dart`（B02）+ `v170_offline_*` | **已验证** | Windows 无开发者模式跳过符号链接创建，路径越界与真实路径校验已在全部平台强制执行 |
| B03 | P0 | `extractWorkKey` 误沿用搜索参数剔除正则（删 `key`/`p`/`q`/`page`）且丢弃主机名，致同源不同作品静默合并 | `source_identity.dart`（本批提交） | 复现：同源 `/read?key=1` 与 `/read?key=2` 旧版合并为 1 本；修复后保留全部业务参数、重复参数与 `scheme://host[:port]`，仅剔除已证实临时追踪/令牌参数，反序重加保持 2 本且确认重绑别名仍命中原书 | `test/v171_p0_security_integrity_test.dart`（B03）+ `v170_source_identity_test` | **已验证** | 已在旧版误合并的历史数据按约束不猜测拆分 |
| H01 | P1 | v2 备份导出与恢复漏复制 `remoteWorkId`/`urlAliases`/`compatRevisions`/`legacyChapterKeys`，同摘要异 ID 合并时关注未重映射 `bookId`，恢复面板未刷新关注/离线 Provider | `library_backup_service.dart`、`storage_backup_sheets.dart`、`manga_follow.dart`（`7133e39`） | 复现：v2 往返四字段变 `null/[]/{}` 且关注挂在旧 `bookId`；修复后完整保留四字段，建立 `backupToFinalBookId` 映射重绑关注，支持 `legacyV1Compatible` 导出（格式 1）并刷新内存 Provider | `test/v171_p1_transactions_privacy_test.dart`（H01）+ `v160_p5` | **已验证** | 真实旧版 v1.6.1 导出回读将在收口批用 `45a4a26` worktree 实跑 |
| H02 | P1 | 关注章节 URL 与书目别名未脱敏进入 `.lrbak`；`DiagnosticSanitizer` 漏引号 JSON 令牌与分号多 Cookie；`SourcePackPipeline` 分享报告 `before/after` 泄露排除源私密参数且 `{query}` 被转义 | `library_backup_service.dart`、`source_diagnostics.dart`、`source_pack_pipeline.dart`、`source_import_export.dart`（`7133e39`） | 复现：4 类金丝雀标记分别在 `.lrbak`、诊断日志和 `report.json` 中检出；修复后全通道统一脱敏、保留业务 `?key=` 与 `{query}` 占位符，全部 4 类金丝雀 0 检出 | `test/v171_p1_transactions_privacy_test.dart`（H02）+ `v170_rule_replay` | **已验证** | 私有模式（`--mode private`）按设计用于本地备份，禁止公开分享 |
| H03 | P1 | `MangaFollowService` 与 `OfflineDownloadManager` 的 load→modify→save 未包入单次 `store.serial`，并发关注/入队丢失更新，同任务并发 `runTask` 重复下载 | `manga_follow.dart`、`offline_download.dart`（`7133e39`） | 复现：`Future.wait` 并发关注 A/B 仅剩 B、并发入队两章仅剩 1 项；修复后全部读改写原子串行化且刷新提交合并并发已读态，`runTask` 单飞去重（3 次并发仅 1 次 GET） | `test/v171_p1_transactions_privacy_test.dart`（H03）+ `v170_offline_*` | **已验证** | 仅覆盖单进程 Dart 串行队列（应用为单进程架构） |
| H12 | P1 | 小包/大包导入分别写别名、书源与分组且以 `.length` 判断别名变更，缺跨文件事务回滚 | `source_identity.dart`、`bulk_source_import.dart`、`discover_providers.dart`（`7133e39`） | 复现：写书源后注入故障留下悬空别名，等量别名改指漏保存；修复后统一使用 `RestoreJournal` 原子提交 + `sameAliasesAs` 全表比较，故障注入重启零悬空且重试成功 | `test/v171_p1_transactions_privacy_test.dart`（H12）+ `v170_source_management` | **已验证** | 批量重试 UI 反馈将在第五批 M04 同步补全 |
| H10 | P1 | 非空但残缺/未完整分页的目录未抛异常时直接提交并将缺失章标为移除 | `manga_follow.dart`（`1c74503`） | 复现：C01..C12 突返 C01..C03 且无异常旧版 `succeeded=true` 并标 9 章移除；修复后引入 `TocCompleteness` 与未确认大幅截断护栏，保留原快照/已读态/`lastSuccessAt` 并标记 `tocPendingVerification`，恢复完整目录后仅推新章 1 次通知，单章真实删除与明确 `confirmedComplete` 仍正常生效 | `test/v171_p1_chapter_identity_auth_test.dart`（H10，2 项）+ `v170_chapter_diff_test` | **已验证** | 依赖 `detailedTocFetcher` 或未确认截断启发式（≥4 章且突减 ≥40% 且 ≥3 章） |
| H11 | P1 | 阅读器未接入追更章节身份且未回写 `BookItem.legacyChapterKeys`；换序且换链时页码归零；章节移除时静默夹取到邻章覆盖旧进度 | `manga_follow.dart`、`online_manga_reader_screen.dart`、`library_providers.dart`（`1c74503`） | 复现：C09（页码 9 / 索引 8 / 比例 0.42）前插/倒序/改名换链后页码被重置或移除后跳 C10；修复后共享 `ChapterIdentityResolver`，实跑 `OnlineMangaReaderScreen` 续读与书签入口均精确落 C09 索引 8 比例 0.42 并回写 `legacyChapterKeys`，移除/歧义展示交互提示且取消零覆盖 | `test/v171_p1_chapter_identity_auth_test.dart`（H11，2 项真实阅读器 Widget 集成测试） | **已验证** | 无 |
| H04 | P1 | 缺来源章节 ID 时用 `ch_$orderIndex` 当章节 ID 且无内容版本原子切换，前插后复用错章、移位重复下载 | `offline_download.dart`、`offline_download_provider.dart`（`1c74503`） | 复现：位置 0 从 A 变 B 时旧版复用 A 清单（B 0 GET）；修复后 `resolveStableChapterId` 基于追更内部 ID 或规范 URL 哈希生成位置无关 ID，前插 B 下载 B 真实图、A 移位及令牌轮换 0 重复下载，v2 内容刷新失败保留可读 v1、成功后原子切换 | `test/v171_p1_chapter_identity_auth_test.dart`（H04）+ `v170_offline_*` | **已验证** | 若同一站无 ID 且 URL 亦彻底变更需依赖追更 `internalId` 关联 |
| H06 | P1 | 下载与离线读取缺少授权作用域隔离，重绑直接改写受限清单 `sourceId` 致跨账号越权风险 | `offline_download.dart`、`offline_download_provider.dart`、`discover_providers.dart`、`online_manga_reader_screen.dart`（`1c74503`） | 复现：A 账号受限章在退登/换号 B/停用/跨域重绑后可能仍按 `bookId` 读取或被改归新源；修复后引入 `OfflineAccessPolicy` 与零明文 `authScopeKey`，区分公开/账号受限/未知策略，退登/换号/停用/跨域重绑均拒绝越权并冻结任务且不删原账号文件，公开内容离线仍可读 | `test/v171_p1_chapter_identity_auth_test.dart`（H06） | **已验证** | 仅覆盖本地账号作用域模型，未连真实外部付费站 |
| H05 | P1 | 仅校验 PNG 魔数头且启动恢复只看任意文件存在，缺 1 页/同长篡改/伪 PNG 头仍显示完成；阅读器未走 `readOfflinePage` 且无修复入口 | `media_format_utils.dart`、`offline_download.dart`、`offline_download_provider.dart`、`online_manga_reader_screen.dart`（本批提交） | 复现：12 页删 1 页或伪 PNG 头旧版仍标完成；修复后 `isStructurallyValidImageBytes` 校验 IHDR/IDAT/IEND 等完整容器结构，启动恢复对缺页/同长篡改/伪图降级为 `partial`/`failed`（全丢移出幽灵清单），阅读器经 `_OfflineVerifiedPageImage` 逐页核验并在在线时按需修复损坏页、离线时禁发修复请求 | `test/v171_p1_offline_reliability_test.dart`（H05 + H05 UI，2 项）+ `v170_offline_*` | **已验证** | 无 |
| H07 | P1 | 生产下载未在正文到达前持久化强验证器，206 续传未核验 `Content-Range` 起点/总长/ETag 且 416 未舍弃残片 | `offline_download.dart`（本批提交） | 复现：真实 TCP 中断不走测试钩子时无 `.meta.json` 验证器且错误 206 直接拼接；修复后响应头到达即落盘 `.meta.json` 并逐块刷盘，仅在有强验证器时发 `Range`+`If-Range`，严格校验 206 `Content-Range`/ETag 及 200/416 回退，2 章×12 页第 6 页真实断流重启后前 5 页 0 额外 GET、最终逐页摘要一致 | `test/v171_p1_offline_reliability_test.dart`（H07 真实回环 TCP 断流测试） | **已验证** | 真机进程强杀（`am force-stop`）需接入测试机后补测 |
| H08 | P1 | `pageListResolver` 未捕获异常致任务滞留 `running`；生产未接入真实可用空间探测、流体积与慢流空闲超时及 `waitingNetwork` 路径 | `offline_download.dart`、`offline_download_provider.dart`、`storage_manager_service.dart`（本批提交） | 复现：取页抛错后重读仍为 `running`，生产构造未传 `availableSpaceProvider`；修复后完整归类取页/下载异常（401→`waitingAuth`、断网/拒连→`waitingNetwork`、429/超限/慢流/重命名失败→`failed`），生产接入 `probeAvailableSpaceBytes` 与并发预留，新增 `runPendingQueue` 仅调度 `queued` 且前台交互优先 | `test/v171_p1_offline_reliability_test.dart`（H08） | **已验证** | 真机真实低存储告警与 Android `df` 权限需接入真机后复核 |
| H09 | P1 | 离线模式开关仅存内存冷启丢失；签名 URL 脱敏后 `chapterKey` 哈希不匹配；下载页丢目标章且子集序号覆盖全书位置；封面未拦截外网请求 | `library_store.dart`、`restore_journal.dart`、`offline_download.dart`、`offline_download_provider.dart`、`book_cover_art.dart`、`reader_router.dart`、`library_screen.dart`、`bookshelf_body.dart`、`online_manga_reader_screen.dart`（本批提交） | 复现：12 章仅下第 3、9 章（带签名 URL + 远程封面）旧版冷启丢离线开关且子集序号覆盖全书；修复后持久化 `lumina_offline_mode_only_v1` 并先于阅读/封面等待加载，清单保存原始+规范 URL 哈希别名与 `totalBookChapters`，实跑下载页/书签/书架冷启 0 HTTP/0 封面/0 引擎调用，保持全书索引 2/8 且重联网后正常 | `test/v171_p1_offline_reliability_test.dart`（H09 真实阅读器与封面集成测试）+ `v170_offline_reader_test` | **已验证** | Android 真机飞行模式下的系统级断网待接入真机后补测 |
| M01 | P2 | 待第五批完成后填写 | 待填写 | 待填写 | 待填写 | 未验证 | 待填写 |
| M02 | P2 | 待第五批完成后填写 | 待填写 | 待填写 | 待填写 | 未验证 | 待填写 |
| M03 | P2 | 待第五批完成后填写 | 待填写 | 待填写 | 待填写 | 未验证 | 待填写 |
| M04 | P2 | 待第五批完成后填写 | 待填写 | 待填写 | 待填写 | 未验证 | 待填写 |

---

## 3. 分批实施与验证流水

### 批次 0（版本与追踪基线初始化）
- 创建 `release/v1.7.1` 分支（基于 `2e954354fd545807b48f5257617b7e5a502f6ae8`），版本号升至 `1.7.1+16`（提交 `86106dd`）。

### 第一批（P0 阻断：B01、B02、B03）
- **提交**：`6ecbc11`
- **验证命令与结果**：
  - `flutter analyze --no-pub` → `No issues found!`（退出码 `0`）
  - `flutter test --no-pub -r expanded test/v171_p0_security_integrity_test.dart test/v170_source_identity_test.dart test/v170_offline_queue_test.dart test/v170_offline_reader_test.dart test/v170_source_management_test.dart` → **20 passed / 0 failed**（退出码 `0`）

### 第二批（P1 事务与隐私：H01、H02、H03、H12）
- **提交**：`7133e39`
- **验证命令与结果**：
  - `flutter analyze --no-pub` → `No issues found!`（退出码 `0`）
  - `flutter test --no-pub -r compact test/v171_p1_transactions_privacy_test.dart test/v160_p5_backup_restore_rebind_test.dart test/v161_storage_test.dart test/v170_source_management_test.dart test/v170_rule_replay_test.dart` → **30 passed / 0 failed**（退出码 `0`）

### 第三批（P1 章节身份与授权隔离：H10、H11、H04、H06）
- **提交**：`1c74503`
- **验证命令与结果**：
  - `flutter analyze --no-pub` → `No issues found!`（退出码 `0`）
  - `flutter test --no-pub -r expanded test/v171_p1_chapter_identity_auth_test.dart test/v170_chapter_diff_test.dart test/v170_offline_queue_test.dart test/v170_offline_reader_test.dart` → **19 passed / 0 failed**（退出码 `0`）

### 第四批（P1 离线链路可靠性：H05、H07、H08、H09）
- **验证命令与结果**：
  - `flutter analyze --no-pub` → `No issues found!`（退出码 `0`）
  - `flutter test --no-pub --timeout 45s -r expanded test/v171_p1_offline_reliability_test.dart test/v170_offline_queue_test.dart test/v170_offline_reader_test.dart test/v171_p1_chapter_identity_auth_test.dart` → **16 passed / 0 failed**（退出码 `0`）
