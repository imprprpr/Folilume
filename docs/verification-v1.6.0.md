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
| 真机冷启动（V2454A，Android 17，`.qa160`） | `am start -W TotalTime` (ms) | `258` (`v1.5.0+12`) | 不劣于基线 | **`241`** (`v1.6.0+13`) | **-17 ms (-6.6%)** | 达标（实机 ADB 实测） |

---

## 3. P4 / P5 存储格式、备份恢复矩阵与 v1.7 可复用接口

### 3.1 存储格式说明
- **`library_index.json`**（低频目录）：保持 v1 编码与 v1.5.0 完全兼容，仅在新增/删除书目、书签、收藏、分组变更时通过 `SafeIndex` 轮转 `.bak` 并原子写回。
- **`reading_progress.json`**（高频进度，schema `v: 1`）：按 `bookId` 存储 `progress`、`currentChapterIndex`、`currentPage`、`scrollFraction`、`chapterTitle`、`location`、`lastOpenedAt`、`updatedAtMicros` 及有界 `deletedIds` 墓碑集合。读取时按 `updatedAtMicros` 合并至书目视图；通过 `LibraryStore.exportLegacyMergedIndex()` 可将最新进度无损写回 `library_index.json` 以支持安全降级至 v1.5.0。
- **`.lrbak` 整库备份格式**（ZIP，format `v: 1`）：包含 `manifest.json`（含全量文件 SHA-256、缺失项与需重新授权清单）、`data/library_index.json`、`data/reading_progress.json`、`data/sources_sanitized.json`、`data/preferences.json`、`files/books/`、`files/covers/`、`files/wallpapers/`。默认剥离密码、Cookie、Authorization 与私密 URL 参数，排除可重建缓存。

### 3.2 P5 恢复与故障注入验证矩阵

| 场景 / 故障注入 | 回归用例 | 结果 |
|---|---|---|
| 导出前刷新待保存进度 + 脱敏凭据校验（Cookie/密码/Token/API Key） | `test/v160_p5_backup_restore_rebind_test.dart` | 通过（归档内 0 敏感凭据残留） |
| 只读预检（版本、书目/书源数、新增/重复/冲突、需重新授权提示） | `test/v160_p5_backup_restore_rebind_test.dart` | 通过（预检不改写原库） |
| 空库 + 不同根路径恢复（路径重映射、原件/书签/进度/壁纸/设置完整） | `test/v160_p5_backup_restore_rebind_test.dart` | 通过 |
| 重复恢复幂等（`keepNewer` 不重书、不重书签、不覆盖更新进度） | `test/v160_p5_backup_restore_rebind_test.dart` | 通过 |
| 篡改备份包（SHA-256 校验失败） | `test/v160_p5_backup_restore_rebind_test.dart` | 通过（中止并保持原库完好） |
| 恢复中途取消（`BackupCancelToken`） | `test/v160_p5_backup_restore_rebind_test.dart` | 通过（清理临时目录，原库完好） |
| 原件暂缺 + 同名不同内容重扫 | `test/v160_p5_backup_restore_rebind_test.dart` | 通过（标记待确认，不静默覆盖，不删记录） |
| 改名移动原件按内容 SHA-256 自动重绑 | `test/v160_p5_backup_restore_rebind_test.dart` | 通过 |
| 主进度索引损坏 / 主备均损坏 | `test/v160_p4_progress_separation_test.dart` | 通过（单损从 `.bak` 恢复留 `.damaged-*`；双损抛错不写空库） |
| 磁盘满写入失败 + 手动重试保存 | `test/v160_p4_progress_separation_test.dart` | 通过（保持 `pending` 不刷新 `lastSavedAt`，重试后落盘） |
| 降级旧版导回演练（`exportLegacyMergedIndex`） | `test/v160_p4_progress_separation_test.dart` | 通过（删除独立进度文件后 v1.5 视图完整读出最新进度） |

### 3.3 供 v1.7 复用的容量与缓存接口
- `MediaCacheBudget`（`lib/core/storage/media_cache_budget.dart`）：统一管理压缩字节、解码位图、磁盘缓存与解压安全上限及孤儿临时目录清理。
- `StorageManagerService`（`lib/core/storage/storage_manager_service.dart`）：提供分类磁盘占用统计（`StorageUsageBreakdown`）与可预览、归属受限的可重建缓存清理接口。

---

## 4. 自动化测试与干净副本结果

| 校验项 | 完整工作区 | 独立干净副本 (`git worktree`) | 说明 |
|---|---|---|---|
| `flutter analyze --no-pub` | **0 issues** | **0 issues** | 零 error/warning/info |
| `flutter test --no-pub` | **139 passed / 0 failed / 0 skipped** | **135 passed / 0 failed / 4 skipped** | 干净副本跳过的 4 项为 `ported_manga_sources_test.dart` 与 `source_packs_explore_test.dart`（依赖本地未入库的 `exports/` 私有样本） |
| Android JVM `testDebugUnitTest --offline` | **11 passed / 0 failed** (`BUILD SUCCESSFUL`) | — | 含新编译的 `MediaSavePlugin.kt` 与 `MainActivity.kt` |

---

## 5. 构建产物与真机验证状态

| 产物 | 路径 | 大小 | SHA-256 |
|---|---|---|---|
| 正式候选包 (`com.luminaread.lumina_read`) | `build/app/outputs/flutter-apk/LuminaRead-v1.6.0+13.apk` | `82.88 MB` | `3B36305E57745584EF31627936CC67B694393FB70DAF47BE9DCC6DED5722DE4D` |
| 隔离 QA 基线包 (`com.luminaread.lumina_read.qa160` v1.5.0+12) | `build/app/outputs/flutter-apk/LuminaRead-v1.5.0+12-qa160-baseline.apk` | `80.3 MB` | `00A9085096144709AD32C930E6BD71E17046D41FA74A8B0BE45E545FEF8AD2A9` |
| 隔离 QA 候选包 (`com.luminaread.lumina_read.qa160` v1.6.0+13) | `build/app/outputs/flutter-apk/LuminaRead-v1.6.0+13-qa160.apk` | `82.9 MB` | `AABD70549C86BDF28F879F36D304794C790DA0B443798AC10A0413F55D6E675F` |

- **真机验证结果（V2454A / Android 17，隔离包 `com.luminaread.lumina_read.qa160`）**：
  1. 洁净安装 `v1.5.0+12` `.qa160` 基线包（`versionCode=12`，签名 `[11d6af36]`），冷启动 `TotalTime=258 ms`。
  2. 执行 `adb install -r` 原地升级至 `v1.6.0+13` `.qa160` 候选包（`versionCode=13`，签名 `[11d6af36]` 连续一致），冷启动 `TotalTime=241 ms`。
  3. 切至「外观」页，实机核验「存储、缓存与备份」卡片与「应用版本与更新」（实时显示 `v1.6.0+13`）排版完整无溢出；实机点击「导出整库备份」成功生成 `LuminaRead_backup_2026-12-26T19-35-28.lrbak`（`1.7 KB`）且「备份」占用 Pill 实时刷新为 `1.7 KB`；点击「清理缓存」正常弹出可重建缓存预览弹窗。
  4. `adb logcat -d` 审计关键崩溃/异常 **0** 条；手机上的正式应用 `com.luminaread.lumina_read` 保持 `1.5.0 (code=12)`、签名 `[11d6af36]` 全程未改动。
- **未测范围**：真机 300 MB CBZ 实机翻页帧耗时 P95、Android `MediaStore` 实机相册落盘人工抽检、Windows 桌面端打包运行与 macOS 沙盒/授权未在本轮实机验证，已如实标注。
