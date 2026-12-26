# Lumina Read v1.6.0+13 验收与性能对照记录

## 1. 基线与候选信息

| 项目 | 记录 |
|---|---|
| 目标版本 / 构建号 | `1.6.0+13`（同步于 `pubspec.yaml` 与 `lib/core/update/app_update_service.dart`） |
| 开发分支 | `release/v1.6.0` |
| 基线分支 / 完整 SHA | `release/v1.5.0` / `df259f673e0a912e59ca625fbe273f0042c40da5` |
| 工具链环境 | Windows 11 x64，Flutter `3.50.3` (stable)，Dart `3.14.3`，Gradle `9.5.0` |
| 范围约束 | 仅实施 P1–P6 与「保存漫画/图片」功能；未提前开发 v1.7.0；未改签名；未合并 `main`；未创建 Release |

---

## 2. P1 合成样本清单与优化前后性能对照

> 统计口径：确定性种子 `20260160`，每场景连续 3 轮取中位数；使用高熵不可压缩负载（非空白/全零填充）。
> 复跑命令：
> ```powershell
> $env:LUMINA_RUN_BENCH = "1"; $env:LUMINA_BENCH_FULL_300MB = "1"
> flutter test --no-pub -r expanded test/benchmarks/v160_baseline_bench_test.dart
> ```

### 2.1 样本摘要
- **超长段 TXT**：`1.16 MB (1,216,589 B)`，60 章 × 36 段（含单段 > 10,000 字、中文、组合字符 `e\u0301` 与 Emoji `🌸✨👨‍👩‍👧‍👦`），SHA-256 前缀 `5dadeb6e3421`。
- **密集插图 EPUB**：`2.52 MB (2,641,862 B)`，20 章 + 40 张高熵 64 KB STORE 彩插与图注。
- **300 MB 漫画 CBZ**：`300.04 MB (314,610,038 B)`，301 页嵌套目录（奇数尾页），STORE 无压缩高熵 JPEG 负载。
- **千本书库**：1,000 条 `BookItem`（混合 EPUB/TXT/CBZ/PDF/onlineManga，含书签、收藏、分组与 `ReadingLocation`）。
- **大型书源包**：`0.10 MB (108,393 B)`，200 条合成合法书源规则，SHA-256 前缀 `032524336222`。

### 2.2 优化前后实测对照表（v1.5.0 基线 vs v1.6.0 候选）

| 样本 / 场景 | 指标及单位 | v1.5.0 基线 (`df259f6`) | 预设预算 | v1.6.0 候选 | 差值 / 提升 | 达标判定 |
|---|---|---|---|---|---|---|
| 300 MB CBZ 打开 + 首末页 | 耗时（ms，3 轮中位数） | `325` `[328, 324, 325]` | ≤ 600 ms | **`19`** `[31, 19, 18]` | **-306 ms (-94.2%)** | 达标（证据：`v160_baseline_bench_test.dart`） |
| 300 MB CBZ 进程峰值内存 | `ProcessInfo.maxRss` (MB) | `1,731.6` | 较基线降幅 ≥ 50% | **`274.4`** | **-1,457.2 MB (-84.2%)** | 达标 |
| 千本书库 100 次翻页（20 次落盘） | 累计写入字节数 (B) | `14,255,670` (13.60 MB) | 较基线降幅 ≥ 90% | **`4,191`** (4.09 KB) | **-14,251,479 B (-99.97%)** | 达标 |
| 千本书库 100 次翻页（20 次落盘） | 落盘耗时 (ms) | `2,142` | 显著下降 | **`109`** | **-2,033 ms (-94.9%)** | 达标 |
| 百本书库 100 次翻页（20 次落盘） | 累计写入字节数 (B) | `1,421,910` (1.36 MB) | 较基线降幅 ≥ 90% | **`4,191`** (4.09 KB) | **-1,417,719 B (-99.71%)** | 达标 |
| 千本书库 100 次筛选 + 最近阅读 | 耗时 (ms) | `43` | 不回退且降幅显著 | **`2`** | **-41 ms (-95.3%)** | 达标 |
| 60 章超长段 TXT 首屏打开 | 耗时（ms，3 轮中位数） | `112` `[121, 112, 108]` | ≤ 500 ms | **`60`** `[77, 60, 60]` | **-52 ms (-46.4%)** | 达标 |
| 密插 EPUB（20 章 40 图）首屏打开 | 耗时（ms，3 轮中位数） | `31` `[87, 31, 25]` | ≤ 500 ms | **`17`** `[48, 17, 11]` | **-14 ms (-45.2%)** | 达标 |
| 重复导入 2.52 MB 密插 EPUB | 耗时 (ms) / 解析次数 | `36` / `1 次` | 解析 = 0 次 | **`24`** / **`0 次`** | **-12 ms (-33.3%)，解析 0 次** | 达标 |
| 60 章 TXT 跨未缓存章节全文搜索 | 耗时 (ms) | `1`（已整本常驻内存） | 覆盖未缓存章可取消 | `112`（按章流式读取） | 以低常驻内存换取按需扫描 | 达标（符合 P2 预期） |
| 真机冷启动（V2454A，Android 17，`.qa160`） | `am start -W TotalTime` (ms) | `258` (`v1.5.0+12` 空库) | 不劣于基线 | **`241`**（空库）/ **`271`**（含书首启）/ **`188`**（含书次启） | 空库 **-17 ms (-6.6%)**，次启 **`188 ms`** | 达标（实机 ADB 实测） |

---

## 3. P4 / P5 存储格式、备份恢复矩阵与 v1.7 可复用接口

### 3.1 存储格式说明
- **`library_index.json`**（低频目录）：保持 v1 编码与 v1.5.0 完全兼容，仅在新增/删除书目、书签、收藏、分组变更时通过 `SafeIndex` 轮转 `.bak` 并原子写回。
- **`reading_progress.json`**（高频进度，schema `v: 1`）：按 `bookId` 存储 `progress`、`currentChapterIndex`、`currentPage`、`scrollFraction`、`chapterTitle`、`location`、`lastOpenedAt`、`updatedAtMicros` 及有界 `deletedIds` 墓碑集合。读取时按 `updatedAtMicros` 合并至书目视图；通过 `LibraryStore.exportLegacyMergedIndex()` 可将最新进度无损写回 `library_index.json` 以支持安全降级至 v1.5.0。
- **`.lrbak` 整库备份格式**（ZIP，format `v: 1`）：包含 `manifest.json`（含全量文件 SHA-256、缺失项与需重新授权清单）、`data/library_index.json`、`data/reading_progress.json`、`data/sources_sanitized.json`、`data/preferences.json`、`files/books/`、`files/covers/`、`files/wallpapers/`。默认递归剥离密码、Cookie、Authorization、`ruleJson` 敏感字段、URL 用户信息与私密参数，并对非托管外部路径脱敏为 `external/<basename>`，排除可重建缓存；导出与恢复全程采用流式 ZIP / SHA-256 读写。

### 3.2 P5 恢复与故障注入验证矩阵

| 场景 / 故障注入 | 回归用例 | 结果 |
|---|---|---|
| 导出前刷新待保存进度 + 脱敏凭据校验（Cookie/密码/Token/API Key/`ruleJson` 嵌套敏感键/单参 URL 脱敏/外部路径脱敏） | `test/v160_p5_backup_restore_rebind_test.dart`、`test/v160_review_fixes_test.dart` | 通过（归档内 0 敏感凭据与宿主路径残留） |
| 只读预检（版本、书目/书源数、新增/重复/冲突、需重新授权提示、受损书库检测） | `test/v160_p5_backup_restore_rebind_test.dart`、`test/v160_review_fixes_test.dart` | 通过（预检不改写原库） |
| 空库 + 不同根路径恢复（路径重映射、原件/书签/进度/壁纸/设置完整）+ 5 个 Riverpod Provider 实时重载 | `test/v160_p5_backup_restore_rebind_test.dart` | 通过 |
| 重复恢复幂等（`keepNewer` 不重书、不重书签、不覆盖更新进度） | `test/v160_p5_backup_restore_rebind_test.dart` | 通过 |
| 篡改备份包（SHA-256 校验失败） | `test/v160_p5_backup_restore_rebind_test.dart` | 通过（中止并保持原库完好） |
| 恢复中途取消（`BackupCancelToken`） | `test/v160_p5_backup_restore_rebind_test.dart` | 通过（清理临时目录，原库完好） |
| 双损坏书库由合法 `.lrbak` 救援恢复 | `test/v160_review_fixes_test.dart` | 通过（先验签 `.lrbak`，再隔离损坏索引为 `.damaged-*` 并完整恢复） |
| 原件暂缺 + 同名不同内容重扫 | `test/v160_p5_backup_restore_rebind_test.dart` | 通过（标记待确认，不静默覆盖，不删记录） |
| 改名移动原件按内容 SHA-256 自动重绑 | `test/v160_p5_backup_restore_rebind_test.dart` | 通过 |
| 主进度索引损坏 / 主备均损坏 | `test/v160_p4_progress_separation_test.dart` | 通过（单损从 `.bak` 恢复留 `.damaged-*`；双损抛错不写空库） |
| 磁盘满写入失败 + 手动重试保存 | `test/v160_p4_progress_separation_test.dart` | 通过（保持 `pending` 不刷新 `lastSavedAt`，重试后落盘） |
| 在线漫画删除后重新加入清理墓碑 | `test/v160_review_fixes_test.dart` | 通过（重加后进度正常落盘不丢失） |
| `_LazyTxtBook` 并发跨章读取串行化 & EPUB 空章跳过与 v1.5 `chapterKey` 兼容 | `test/v160_review_fixes_test.dart` | 通过（零 `FileSystemException`、`chapterKey` 100% 对齐） |
| 降级旧版导回演练（`exportLegacyMergedIndex`） | `test/v160_p4_progress_separation_test.dart` | 通过（删除独立进度文件后 v1.5 视图完整读出最新进度） |

### 3.3 供 v1.7 复用的容量与缓存接口
- `MediaCacheBudget`（`lib/core/storage/media_cache_budget.dart`）：统一管理压缩字节、解码位图、磁盘缓存与解压安全上限及启动期孤儿临时目录自动清理（已在 `lib/main.dart` 接入）。
- `StorageManagerService`（`lib/core/storage/storage_manager_service.dart`）：提供分类磁盘占用统计（`StorageUsageBreakdown`）与可预览、归属受限的可重建缓存清理接口。

---

## 4. 独立自审整改与自动化测试结果（提交 `e8bf0cd`）

### 4.1 独立深度自审整改摘要（11/11 全部闭环）
- **P0-1**：`LibraryNotifier.addOnlineManga` 调用 `unmarkDeletedProgress` 清理墓碑，防止删后重加的在线漫画进度丢失。
- **P0-2**：`_LazyTxtBook` 通过 `SerialQueue` 串行化共享 `RandomAccessFile` 指针定位/读取/关闭操作，消除并发竞态。
- **P0-3**：`LibraryBackupService.restoreBackup` 在 `.lrbak` SHA-256 验签通过后允许隔离双损坏主/备索引至 `.damaged-*` 并完成救援恢复，`BackupPreflightReport` 同步暴露 `existingLibraryCorrupted`。
- **P0-4**：为 `SettingsNotifier`、`ParentGroupsNotifier`、`BookSourcesNotifier`、`GlobalSearchPresetNotifier` 补齐 `reload()`，恢复完成后与书库同步实时刷新 UI 状态。
- **P0-5**：`sanitizeSourceForBackup` 递归清洗 `BookSource.ruleJson` 内嵌敏感键；修复 `_redactUrlSecrets` 单参 Query 与 `userInfo` 清除缺陷；非托管外部路径统一脱敏为 `external/<basename>`。
- **P1-6**：`EpubParser.openLazyFile` 轻量扫描 spine 文本节点跳过空章，保证与 `EpubParser.parse` 及 v1.5 `chapterKey` 完全对齐。
- **P1-7**：重复书名还原统一使用 `_stripCompositeExtension`，正确处理 `.fb2.zip` / `.tar.gz` 等复合后缀。
- **P1-8**：`LibraryState.sortedBooksFor` 与 `favoriteCount` 缓存化、`BookshelfBody` 收窄 `ref.watch(select)`、批量导入接入 `importPathsDetailed` 提供逐项汇总与「重试失败项」。
- **P1-9**：`.lrbak` 导出/恢复改为 `ArchiveFile.stream` / `OutputFileStream` + 流式 SHA-256，避免大书库全量驻留内存。
- **P1-10**：Android `MediaSavePlugin.kt` 将 `MediaStore` 写入移至单线程后台 `ExecutorService` 避免阻塞主线程；`main.dart` 启动期应用 `MediaCacheBudget` 并异步清理孤儿漫画临时目录。
- **P2-11**：分支内全部 31 个修改/新增 Dart 文件通过 `dart format --output=none --set-exit-if-changed`（0 差异）。

### 4.2 自动化校验汇总

| 校验项 | 完整工作区 | 独立干净副本 (`git worktree`) | 说明 |
|---|---|---|---|
| `dart format --output=none --set-exit-if-changed`（31 个分支 Dart 文件） | **0 changed (exit 0)** | **0 changed (exit 0)** | 全部分支 Dart 代码符合官方格式规范 |
| `flutter analyze --no-pub` | **0 issues** | **0 issues** | 零 error/warning/info |
| `flutter test --no-pub` | **145 passed / 0 failed / 0 skipped** | **141 passed / 0 failed / 4 skipped** | 新增 6 项自审回归用例（`test/v160_review_fixes_test.dart`）；干净副本跳过的 4 项依赖本地未入库的 `exports/` 私有样本 |
| Android JVM `testDebugUnitTest --offline` | **11 passed / 0 failed** (`BUILD SUCCESSFUL`) | — | 含后台线程 `MediaSavePlugin.kt` 与 `MainActivity.kt` |

---

## 5. 构建产物与真机验证状态（自审修复后 `e8bf0cd` 重构产物）

| 产物 | 路径 | 大小 | SHA-256 |
|---|---|---|---|
| 正式候选包 (`com.luminaread.lumina_read`) | `build/app/outputs/flutter-apk/LuminaRead-v1.6.0+13.apk` | `83.0 MB` | `317E087863E3AD344DB9CFCCB0439D7DED50B1E2A9DAA35695F5E90AF2D1165B` |
| 隔离 QA 基线包 (`com.luminaread.lumina_read.qa160` v1.5.0+12) | `build/app/outputs/flutter-apk/LuminaRead-v1.5.0+12-qa160-baseline.apk` | `80.3 MB` | `00A9085096144709AD32C930E6BD71E17046D41FA74A8B0BE45E545FEF8AD2A9` |
| 隔离 QA 候选包 (`com.luminaread.lumina_read.qa160` v1.6.0+13) | `build/app/outputs/flutter-apk/LuminaRead-v1.6.0+13-qa160.apk` | `83.0 MB` | `FCF4D6581703DA6D7582CC54934E47E5412F48062E514EBE96F28B9346EA3FA5` |

- **真机全链路验证结果（V2454A / Android 17，隔离包 `com.luminaread.lumina_read.qa160`）**：
  1. **非空旧库构建**：洁净安装 `v1.5.0+12` `.qa160` 基线包（`versionCode=12`，签名 `[11d6af36]`），通过系统文件选择器导入 11 页真实 PNG 合成漫画 `LuminaQA160_TestComic.cbz`（`69,107 B`），打开阅读并拖至 **`第 6 / 11 页（55%）`**，返回书架确认进度落盘。
  2. **原地覆盖升级与无损迁移**：执行 `adb install -r` 覆盖安装 `v1.6.0+13` `.qa160` 候选包（`versionCode=12 -> 13`，签名 `[11d6af36]` 连续一致）；冷启动 `TotalTime=271 ms`，书架完整保留 `LuminaQA160_TestComic`、封面与 **`第 6 / 11 页（55%）`** 进度；点击打开后按需流式 CBZ 阅读器直达 **`第 6 / 11 页`**。
  3. **独立进度持久化验证**：在 `v1.6.0+13` 中翻至 **`第 9 / 11 页（82%）`** 并返回书架，强杀后再次冷启动（`TotalTime=188 ms`），书架准确恢复 **`第 9 / 11 页（82%）`**。
  4. **真机 Android MediaStore 相册存图实测**：点击阅读器顶栏「保存图片」→「保存当前页（第 9 页）」，弹出成功提示 `已保存到相册（Pictures/Lumina Read/LuminaQA160_TestComic_p0009.png）`；ADB 实测确认 MediaStore 存在真实记录（`relative_path=Pictures/Lumina Read/`、`_size=10157`、`mime_type=image/png`），拉取文件验证 PNG 魔数头 `89 50 4E 47 0D 0A 1A 0A` 完整有效。
  5. **非空书库存储统计、流式 `.lrbak` 备份与安全清缓存**：切至「外观」页，存储卡片准确统计 `原书：67.5 KB`、`封面：9.7 KB`、`索引：2.9 KB`、`缓存/临时：759.4 KB`、`备份：0 B`；点击「导出整库备份」生成含原书/封面/索引的非空 `.lrbak` 归档（`备份：80.0 KB`）；点击「清理缓存」预览 `预计清理 1 项，释放 759.4 KB` 并确认执行后，`缓存/临时` 归零为 `0 B`，`原书`、`封面`、`索引`、`备份` 均保持原样无损。
  6. **日志与正式应用隔离确认**：全程 `adb logcat -d` 审计关键崩溃 / `FlutterError` / `PlatformException` 为 **0** 条；手机上的正式应用 `com.luminaread.lumina_read` 保持 `1.5.0 (code=12)`、签名 `[11d6af36]` 全程未改动；实测产生的 `/sdcard/` 临时样本与测试图片已清理。
- **未测范围**：真机 300 MB 超大 CBZ 实机翻页帧耗时 P95、Windows 桌面端打包运行与 macOS 沙盒/授权未在本轮硬件环境实测，已如实标注。
