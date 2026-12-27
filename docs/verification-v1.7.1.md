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
| H01 | P1 | v2 备份导出与恢复漏复制 `remoteWorkId`/`urlAliases`/`compatRevisions`/`legacyChapterKeys`，同摘要异 ID 合并时关注未重映射 `bookId`，恢复面板未刷新关注/离线 Provider | `library_backup_service.dart`、`storage_backup_sheets.dart`、`manga_follow.dart`（本批提交） | 复现：v2 往返四字段变 `null/[]/{}` 且关注挂在旧 `bookId`；修复后完整保留四字段，建立 `backupToFinalBookId` 映射重绑关注，支持 `legacyV1Compatible` 导出（格式 1）并刷新内存 Provider | `test/v171_p1_transactions_privacy_test.dart`（H01）+ `v160_p5` | **已验证** | 真实旧版 v1.6.1 导出回读将在收口批用 `45a4a26` worktree 实跑 |
| H02 | P1 | 关注章节 URL 与书目别名未脱敏进入 `.lrbak`；`DiagnosticSanitizer` 漏引号 JSON 令牌与分号多 Cookie；`SourcePackPipeline` 分享报告 `before/after` 泄露排除源私密参数且 `{query}` 被转义 | `library_backup_service.dart`、`source_diagnostics.dart`、`source_pack_pipeline.dart`、`source_import_export.dart`（本批提交） | 复现：4 类金丝雀标记分别在 `.lrbak`、诊断日志和 `report.json` 中检出；修复后全通道统一脱敏、保留业务 `?key=` 与 `{query}` 占位符，全部 4 类金丝雀 0 检出 | `test/v171_p1_transactions_privacy_test.dart`（H02）+ `v170_rule_replay` | **已验证** | 私有模式（`--mode private`）按设计用于本地备份，禁止公开分享 |
| H03 | P1 | `MangaFollowService` 与 `OfflineDownloadManager` 的 load→modify→save 未包入单次 `store.serial`，并发关注/入队丢失更新，同任务并发 `runTask` 重复下载 | `manga_follow.dart`、`offline_download.dart`（本批提交） | 复现：`Future.wait` 并发关注 A/B 仅剩 B、并发入队两章仅剩 1 项；修复后全部读改写原子串行化且刷新提交合并并发已读态，`runTask` 单飞去重（3 次并发仅 1 次 GET） | `test/v171_p1_transactions_privacy_test.dart`（H03）+ `v170_offline_*` | **已验证** | 仅覆盖单进程 Dart 串行队列（应用为单进程架构） |
| H12 | P1 | 小包/大包导入分别写别名、书源与分组且以 `.length` 判断别名变更，缺跨文件事务回滚 | `source_identity.dart`、`bulk_source_import.dart`、`discover_providers.dart`（本批提交） | 复现：写书源后注入故障留下悬空别名，等量别名改指漏保存；修复后统一使用 `RestoreJournal` 原子提交 + `sameAliasesAs` 全表比较，故障注入重启零悬空且重试成功 | `test/v171_p1_transactions_privacy_test.dart`（H12）+ `v170_source_management` | **已验证** | 批量重试 UI 反馈将在第五批 M04 同步补全 |
| H10 | P1 | 待第三批完成后填写 | 待填写 | 待填写 | 待填写 | 未验证 | 待填写 |
| H11 | P1 | 待第三批完成后填写 | 待填写 | 待填写 | 待填写 | 未验证 | 待填写 |
| H04 | P1 | 待第三批完成后填写 | 待填写 | 待填写 | 待填写 | 未验证 | 待填写 |
| H06 | P1 | 待第三批完成后填写 | 待填写 | 待填写 | 待填写 | 未验证 | 待填写 |
| H05 | P1 | 待第四批完成后填写 | 待填写 | 待填写 | 待填写 | 未验证 | 待填写 |
| H07 | P1 | 待第四批完成后填写 | 待填写 | 待填写 | 待填写 | 未验证 | 待填写 |
| H08 | P1 | 待第四批完成后填写 | 待填写 | 待填写 | 待填写 | 未验证 | 待填写 |
| H09 | P1 | 待第四批完成后填写 | 待填写 | 待填写 | 待填写 | 未验证 | 待填写 |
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
- **验证命令与结果**：
  - `flutter analyze --no-pub` → `No issues found!`（退出码 `0`）
  - `flutter test --no-pub -r compact test/v171_p1_transactions_privacy_test.dart test/v160_p5_backup_restore_rebind_test.dart test/v161_storage_test.dart test/v170_source_management_test.dart test/v170_rule_replay_test.dart` → **30 passed / 0 failed**（退出码 `0`）
