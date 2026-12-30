<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/brand/folilume-dark.png">
  <img src="assets/brand/folilume-light.png" width="108" alt="Folilume">
</picture>

# Folilume

**阅读，自有光芒。**

Lumina Read 已更名为 Folilume。旧版用户请保留原应用，直接覆盖安装即可继续使用原书库。

<p align="center">
  <img src="docs/images/bookshelf_dark.png" alt="深色书架主页" width="23.5%" />
  <img src="docs/images/reader_settings.png" alt="牛皮纸阅读与外观亮度面板" width="23.5%" />
  <img src="docs/images/comic_reader.png" alt="漫画按需阅读与存图" width="23.5%" />
  <img src="docs/images/storage_backup.png" alt="存储统计、整库备份与应用内更新" width="23.5%" />
</p>

**专为 Android · Windows · macOS 打造的跨平台电子书与漫画阅读器，融合 Google AI-Era 视觉语言与流式大书库内核**

[![License](https://img.shields.io/badge/License-Apache--2.0-3B82F6?style=flat)](LICENSE)
[![Release](https://img.shields.io/github/v/release/imprprpr/Folilume?color=10B981)](https://github.com/imprprpr/Folilume/releases/latest)
[![Flutter](https://img.shields.io/badge/Flutter-3.50%2B-02569B?style=flat)](https://flutter.dev/)
[![Dart](https://img.shields.io/badge/Dart-3.14%2B-0175C2?style=flat)](https://dart.dev/)
[![Riverpod](https://img.shields.io/badge/Riverpod-3.5%2B-6366F1?style=flat)](https://riverpod.dev/)
[![Kotlin](https://img.shields.io/badge/Kotlin-JVM%2017-7F52FF?style=flat)](https://kotlinlang.org/)
[![Platforms](https://img.shields.io/badge/Platforms-Android%20%7C%20Windows%20%7C%20macOS-F59E0B?style=flat)](#快速上手)

[项目简介](#项目简介) · [实机演示](#实机演示) · [特性速览](#特性速览) · [技术栈](#技术栈) · [架构总览](#架构总览) · [性能实测](#性能实测) · [快速上手](#快速上手) · [备份与更新](#备份与更新) · [版本演进](#版本演进) · [常见排查 (FAQ)](#常见排查-faq)

</div>

---

## 项目简介

在多设备间长期阅读电子书、轻小说与高清漫画时，通常会遇到几个反复出现的痛点：

- **格式碎片化**：小说散落在 EPUB / TXT / MOBI / AZW3 / FB2 / DOCX / PDF，漫画分散在 CBZ / CBR / CB7，不同格式往往需要装好几个阅读器。
- **大文件卡顿与爆内存**：几百 MB 的单行本漫画或长篇 TXT 一次性解包进内存，首屏慢、切页掉帧甚至直接 OOM 闪退。
- **高频翻页拖慢大书库**：藏书上百本后，每次翻页都整库重写索引，不仅耗时，断电或异常退出还容易损坏整个书架数据。
- **迁移与护眼体验割裂**：换机备份容易漏原书或误带敏感登录凭据；夜间与长时间阅读缺少真正自然的纸质纹理、壁纸取色与手势控光。

**Folilume** 围绕以上痛点构建了一套三端统一的本地优先阅读与管理体系：以 **Flutter + Material 3 Expressive** 驱动界面，以**流式按需解析 + 独立进度索引 + 脱敏整库备份**保障大文件与大书库的流畅与安全，并在 Android 侧内置原生 **Rhino + Jsoup + OkHttp** 网页书源与漫画压缩包引擎。

---

## 实机演示

> 以下均为 Android 17（V2454A）运行 `v1.6.0+13` 的真实实机截屏（点击图片可查看大图）。

| 浅色书架外观 | 牛皮纸质感正文与阅读栏 | 动态主题色与 7 套纸质预设 |
| :---: | :---: | :---: |
| <img src="docs/images/bookshelf_light.png" alt="浅色书架外观" width="260" /> | <img src="docs/images/reader_kraft.png" alt="牛皮纸质感正文与阅读栏" width="260" /> | <img src="docs/images/appearance_themes.png" alt="动态主题色与 7 套纸质预设" width="260" /> |
| 浅/深双外观即时切换、最近续读卡片与多维排序 | 牛皮纸纤维纹理、书内搜索、书签与章节快进 | 4 套光谱主题色、7 套纸质实时预览与分层 UA |

---

## 特性速览

### 1. 全格式电子书阅读与精准重排续读
- **主流格式全覆盖**：支持 **EPUB 2/3、TXT（UTF-8 / GBK / UTF-16 自动探测）、PDF（PDFium 高清渲染）、MOBI / AZW3 / KF8、FB2、DOCX、HTML、Markdown、RTF**。
- **按章流式加载与全文搜索**：EPUB / TXT 支持按章按需加载，不把整本书常驻内存；支持跨未缓存章节的可取消全文检索与同章多命中高亮跳转。
- **轻小说插图专属优化**：保留原色画框排版、分页独立插图页、纸质色彩融合（`BlendMode.multiply`）及全屏缩放灯箱。
- **跨排版精准定位**：保存结构化阅读锚点（`ReadingLocation`），调节字号、行距或切换翻页模式后仍按原文位置无漂移续读；书签优先保存选中文本，未选中时自动摘录附近上下文。

### 2. 漫画按需解码与一键保存图片
- **本地漫画零全量解压**：CBZ 基于 `InputFileStream` 按需单页解码，结合字节数 + 页数双上限 LRU 缓存、单页损坏隔离重试及 Zip-Slip / 解压上限安全防护；Android 侧原生支持 **CBR (RAR4)** 与 **CB7 (7z)**，同时兼容动图格式展示。
- **多模式漫画阅读**：支持单页、双页跨页、条漫瀑布流、日漫右→左（RTL）翻页、翻页边缘直跳下一章及护眼纸色滤镜；跨模式共享物理页序定位。
- **保存读取到的漫画或图片**：支持在**本地漫画**（保存当前页 / 按页序批量导出整本）、**在线漫画**与**轻小说插图灯箱**中一键存图；Android 端通过后台线程写入系统相册 `Pictures/Folilume/`（MediaStore），桌面端直接写入本地文件。

### 3. Google AI-Era 视觉、纸质与护眼体系
- **7 套护眼纸质材质**：经典白、**牛皮纸（程序化纤维纹理）**、护眼暖黄、羊皮古卷、松烟灰绿、柔暗黑、OLED 纯黑。
- **三种翻页动效**：仿真翻页、平滑翻页、直屏滚动，配合丝滑过渡动效与页面衔接。
- **自定义壁纸动态配色**：支持上传自定义背景图片，自动提取主色调生成协调的 Material 3 配色方案。
- **双轨护眼调光**：Android 窗口级硬件亮度 + 桌面/极暗软件调光层 + 暖光护眼开关；阅读页左侧边缘上下滑动手势实时调光。

### 4. 大书库管理、可扩展书源与 N1–N7 网络隔离
- **高效书架管理**：支持三端原生文件选择器与桌面窗口拖放导入、流式 SHA-256 哈希去重（重复文件解析 0 次）、批量导入失败项一键重试、长按批量整理/删除，以及书架与漫画页独立的 6 种持久化排序方式。
- **自定义父书源与全局并发搜索**：不捆绑内置书源，支持自定义父书源分类、批量导入/删除，以及勾选预设书源并发全局检索（按书源分组横向滑动浏览）。
- **Android 原生书源引擎（N1–N7）**：支持分层 User-Agent、按书源隔离 Cookie 会话（重定向跨域自动剥离凭据）、统一图片请求头与作用域缓存键（`ScopedNetworkImage`）、Dart/Android 双侧任务取消令牌与优先级并发调度，以及 7 阶段连通性诊断与脱敏诊断报告导出。

---

## 技术栈

| 层级 | 核心技术与依赖 | 版本 / 说明 |
|---|---|---|
| **跨平台 UI 框架** | Flutter · Dart · Material 3 Expressive | Flutter `3.50.3` / Dart `^3.14.3` / `material_ui ^1.1.0` |
| **状态管理与响应层** | Riverpod | `flutter_riverpod ^3.5.0`（细分 Provider、`select` 窄粒度监听、书架记忆化排序） |
| **电子书解析与排版** | 自研流式解析引擎 · `xml` · `html` · `charset` | `xml ^7.2.0`、`html ^0.15.8`、`charset ^2.0.1`（按章懒加载 + 正文定位锚点） |
| **PDF 渲染引擎** | `pdfrx`（PDFium） | `pdfrx ^3.8.2`（高分屏清晰渲染、缩放与护眼色彩滤镜） |
| **漫画流式与压缩包** | `archive` · Commons Compress · XZ · Junrar | `archive ^4.8.0`（`InputFileStream` 随机读）；Android 原生 `commons-compress 1.21` / `xz 1.9` / `junrar 7.5.5` |
| **Android 原生书源内核** | Kotlin · Rhino · Jsoup · OkHttp | Kotlin JVM 17、`org.mozilla:rhino 1.7.15`、`org.jsoup:jsoup 1.18.3`、`okhttp 4.12.0` |
| **系统与平台集成** | Android MediaStore · FileProvider · 桌面拖放 | `MediaSavePlugin.kt`（后台线程池写相册）、`AppUpdatePlugin.kt`、`file_picker ^13.6.3`、`desktop_drop ^0.8.0`、`screen_brightness ^2.1.12` |
| **数据存储与安全容灾** | 双索引分离 · `.lrbak` 流式备份 · SHA-256 | `library_index.json` + `reading_progress.json`（`.bak` / `.damaged-*` 保护）、`crypto ^3.0.8`、`shared_preferences ^2.5.6` |
| **测试与质量工程** | `flutter_test` · `flutter_lints` · JUnit 4 | `flutter_lints ^6.0.0`、`junit 4.13.2`（145 项 Flutter 回归测试 + 11 项 Android JVM 单测 + 确定性性能基准） |

> 注：Android 网页漫画书源引擎（Rhino / Jsoup / OkHttp）与 CBR / CB7 原生解压运行于 Android 端；桌面端（Windows / macOS）专注于本地电子书、PDF 与 CBZ 漫画阅读，仓库不包含任何第三方私有书源包或版权样本。

---

## 架构总览

```text
Folilume/
├── lib/
│   ├── core/
│   │   ├── models/          # BookItem、ReadingLocation、BookSource、Manga 模型
│   │   ├── motion/          # FolilumeMotion 页面衔接与交互动效系统
│   │   ├── parsers/         # EPUB/TXT 懒加载句柄、CBZ 流式解码、MOBI/AZW3/FB2/DOCX/RTF 解析
│   │   ├── platform/        # 双轨亮度控制、MediaSaveService（跨平台存图/相册导出）
│   │   ├── sources/         # 分层 UA、隔离 Cookie、作用域图片缓存、任务调度与 N7 诊断
│   │   ├── storage/         # LibraryStore、ReadingProgressStore、LibraryBackupService、StorageManagerService、MediaCacheBudget
│   │   ├── theme/           # Google AI-Era 动态主题、壁纸取色、7 套纸质材质
│   │   └── update/          # GitHub Releases 自动检查更新、ABI 匹配与 SHA-256 校验
│   └── features/
│       ├── library/         # 书架、漫画页、批量管理、多维排序、文件导入与拖放
│       ├── reader/          # 流式阅读器、PDF 阅读器、本地/在线漫画共用视口与灯箱存图
│       ├── discover/        # 全局并发搜索、父书源管理、导入导出与连通性诊断
│       ├── settings/        # 外观主题、存储统计/清缓存/备份恢复卡片、版本更新入口
│       └── update/          # 应用内更新弹窗与下载进度条
├── android/app/src/main/kotlin/com/luminaread/lumina_read/
│   ├── engine/              # MangaWebEngine、RhinoJsRuntime、SourceTaskScheduler、ArchiveExtractorPlugin
│   ├── media/               # MediaSavePlugin（后台单线程 MediaStore 相册写入）
│   └── update/              # AppUpdatePlugin（包信息读取与 FileProvider 安装唤起）
├── test/                    # 145 项单元/组件/故障注入测试 + benchmarks/ 确定性性能基准
└── docs/                    # 架构审查、开发路线图、网页书源设计、v1.6.0 性能与验收报告
```

延伸技术文档：
- [架构审查文档](docs/architecture-review.md)
- [网页漫画书源引擎设计](docs/manga-web-source-engine.md)
- [v1.6.0 性能对照与验收报告](docs/verification-v1.6.0.md)
- [后续迭代开发路线图](docs/development-roadmap.md)

---

## 性能实测

以下数据来自确定性高熵合成样本（种子 `20260160`，每场景连续 3 轮取中位数，完整报告见 [verification-v1.6.0.md](docs/verification-v1.6.0.md)）：

| 测试样本 / 场景 | 指标 | v1.5.0 基线 | v1.6.0+13 | 提升幅度 |
|---|---|---:|---:|---:|
| 300 MB 漫画 CBZ 首末页打开 | 耗时（3 轮中位数） | `325 ms` | **`19 ms`** | **-94.2%** |
| 300 MB 漫画 CBZ 进程峰值内存 | `ProcessInfo.maxRss` | `1,731.6 MB` | **`274.4 MB`** | **-84.2%** |
| 千本书库 100 次翻页（20 次落盘） | 累计写入字节 | `13.60 MB` | **`4.09 KB`** | **-99.97%** |
| 千本书库 100 次翻页（20 次落盘） | 落盘总耗时 | `2,142 ms` | **`109 ms`** | **-94.9%** |
| 千本书库 100 次筛选 + 最近阅读 | 计算耗时 | `43 ms` | **`2 ms`** | **-95.3%** |
| 60 章超长段 TXT 首屏打开 | 耗时（3 轮中位数） | `112 ms` | **`60 ms`** | **-46.4%** |
| 重复导入 2.52 MB 密插 EPUB | 元数据解析次数 | `1 次` | **`0 次`** | **哈希去重免解析** |
| Android 真机冷启动（V2454A） | `am start -W TotalTime` | `258 ms` | **`229 ms`** | **-11.2%** |

---

## 快速上手

### 方式一：直接安装 Android 正式版

前往 [GitHub Releases](https://github.com/imprprpr/Folilume/releases/latest) 下载最新安装包：

- [Folilume-v1.7.4+19.apk](https://github.com/imprprpr/Folilume/releases/download/v1.7.4/Folilume-v1.7.4%2B19.apk) 支持 arm64-v8a、armeabi-v7a 和 x86_64。升级前建议先导出整库备份。
- 校验文件：`SHA256SUMS.txt`

### 方式二：从源码本地运行与测试

环境要求：**Flutter `3.50.3+`**（Dart `3.14.3+`）、Android 构建需 **JDK 17** 与 Android SDK。

```powershell
# 1. 拉取依赖与静态检查
flutter pub get
flutter analyze --no-pub

# 2. 运行全量 Flutter 回归测试
flutter test --no-pub

# 3. 运行 Android 原生引擎 JVM 单元测试
cd android
.\gradlew.bat :app:testDebugUnitTest --offline
cd ..

# 4. 运行桌面端或移动端
flutter run -d windows       # Windows 首次构建需在系统设置开启“开发者模式”
flutter run -d macos         # macOS 环境运行
flutter run -d <device-id>   # Android 真机/模拟器（先运行 flutter devices 查看 ID）

# 5. 构建 Android 正式包（自动输出带版本号的 Folilume-v<ver>+<code>.apk）
flutter build apk --release
```

复跑 P1 性能基准对照：

```powershell
$env:LUMINA_RUN_BENCH = "1"; $env:LUMINA_BENCH_FULL_300MB = "1"
flutter test --no-pub -r expanded test/benchmarks/v160_baseline_bench_test.dart
```

---

## 备份与更新

- **双索引分离与容灾**：书目目录（`library_index.json`）与高频进度（`reading_progress.json`）独立存储，均采用 `.bak` 轮转 + 原子替换；单份损坏自动由备份恢复并留存 `.damaged-*` 诊断副本；双损坏时拒绝写空库并可通过合法 `.lrbak` 备份安全救援恢复。
- **`.lrbak` 整库脱敏备份与重绑**：在「外观 → 存储、缓存与备份」中可一键流式导出整库备份（自动剥离密码、Cookie、Token、URL 凭据与宿主外部路径），导入前提供只读预检与 SHA-256 完整性校验；原件移动或改名后可通过「重扫重绑」按内容哈希自动重新关联。
- **安全降级兼容**：「旧版兼容导出」可将独立进度无损回写至 `library_index.json`，确保必要时可平滑回退至 v1.5.0。
- **应用内更新**：在「外观 → 应用版本与更新」中直接检查 GitHub Releases 最新版本，自动匹配设备平台与 CPU ABI、校验 SHA-256 摘要并唤起系统安装器。

---

## 版本演进

### v1.7.4+19

- 删除书源后阻止旧搜索结果继续下载。删除保存失败时恢复书源可用性。
- 修复图片跨站重定向时转发自定义凭据的问题，并在文件最终写入前再次确认任务仍有效。
- 将 ZIP 校验移到后台，检查 EPUB 阅读顺序中的必需章节，兼容较大章节。
- 将特殊会话书源（Z-Library eAPI）独立拆分至 `lib/core/sources/adapters/`，并抽出与封面加载共用的无副作用识别及认证策略 `SourceAuthPolicy`。
- 修复清除会话/切号/停用/删除后迟到登录响应重新写入 Cookie 的会话版本竞态，强制会话 Cookie 仅在 HTTPS 传输且拦截明文 HTTP 登录与降级重定向。
- 修复封面请求对会话登录源错误派生 Basic Authorization 的问题，同时保留普通 Basic 书源与合法同源会话。
- 收紧特殊书源识别规则，避免普通 customJson 书源因 URL 路径或查询串文本被误判切流。
- 统一校验直返与二跳电子书下载内容（拦截 200 登录页 HTML、伪装 MIME、错误 JSON、空内容与截断文件），并让 POST、流读取、补全与下载共享调用方剩余超时预算和底层中止机制。

### v1.7.3+18

- 发现页新增「找图源」，可按名称、分组或域名在本地筛选。全局模式可进入图源首页，单源模式可直接选用，选中项会显示在标签栏首位。
- 图源标签、搜索结果和管理列表按需加载，减少大量图源下的界面卡顿。
- 预设书源筛选后，分组复选框仅调整当前匹配项，保留同组其他选择。

### v1.7.2+17

- 产品更名为 Folilume，更新 Android、Windows 和 macOS 的显示名称及 GitHub 更新入口。
- 启用黑白折页 F 图标。欢迎页随应用主题切换，Android 桌面图标的显示效果取决于启动器。
- 保留原应用标识、书库路径和备份格式。新图片保存到 `Pictures/Folilume/`，已有相册不移动。

### v1.7.1+16

- 支持漫画追更、多页目录、离线下载、断点续传和损坏页修复。改进书源导入、账号隔离与旧版备份兼容性。
- [查看验收记录](docs/verification-v1.7.1-round2.md)

### v1.6.0+13
- **P1–P6 性能与数据安全架构升级**：流式 SHA-256 去重导入、EPUB/TXT 按章按需阅读、CBZ 按需流式解码与双上限缓存预算、高频阅读进度独立存储与故障重试、`.lrbak` 脱敏整库备份/只读预检/哈希重绑、存储空间统计与安全清缓存、千本书架记忆化提速。
- **新增图片与漫画保存**：本地漫画单页/整本导出、在线漫画单页保存与轻小说插图灯箱保存，Android 后台线程直写系统相册 `Pictures/Lumina Read/`。
- **质量与实机验证**：`flutter analyze` 0 issues、`flutter test` 145 passed、Android JVM 11 passed，并在 Android 17（V2454A）完成非空书库原地升级与 MediaStore 相册落盘全链路验证。

<details>
<summary>查看历史版本记录（v1.5.0+12 ~ v1.3.2+6）</summary>

#### v1.5.0+12
- 新增结构化阅读锚点 `ReadingLocation`，支持文本重排无漂移续读、书内搜索同章多命中高亮跳转、选中摘录书签；漫画单页/双页/RTL 共用物理页序、条漫记录图内比例、在线目录插章按原章节标识恢复。

#### v1.4.4+11
- 修复窄窗口插图分页异常；图片缓存区分会话刷新前后请求头；Dart 与 Android 调度器支持排队超时清理与跨源公平调度；应用内更新加强文件名摘要匹配与失败清理。

#### v1.4.3+10
- 接入 GitHub Releases 应用内自动检查更新、流式下载、SHA-256 校验与系统安装器唤起。

#### v1.4.2+9
- 完成 N1–N7 书源网络兼容架构（分层 UA、按源隔离 Cookie、作用域图片缓存、双侧任务取消与优先级调度、7 阶段连通性诊断）；适配多格式轻小说插图排版与全屏缩放灯箱；新增书架/漫画长按批量多选管理与独立 6 种排序。

#### v1.4.1+8
- 重构 13 个输入弹窗生命周期，彻底修复键盘收起与弹窗退出动画重叠导致的红屏与重复提交问题。

#### v1.4.0+7
- 重构发现页、书源管理、导入去重与漫画公共视口 `ComicViewport`，拆分独立设置与进度状态管理。

#### v1.3.2+6
- 修复长段落分页截断与书签跳转定位；引入索引 `.bak` 轮转与损坏保护机制；书源分享剥离敏感凭据。

</details>

---

## 常见排查 (FAQ)

- **Windows 首次运行报插件符号链接错误？**
  运行 `start ms-settings:developers` 开启 Windows「开发者模式」后重新执行 `flutter run -d windows`。
- **为什么“清理缓存”不会删掉我的书和进度？**
  清理操作严格限定在内存解码图缓存、漫画临时解压目录、旧更新安装包与历史 `.damaged-*` 诊断副本范围内，执行前会弹窗预览可释放大小，绝不触碰原书、封面、书签或阅读进度。
- **恢复 `.lrbak` 备份后为什么部分书源需要重新登录？**
  为防止备份文件泄露隐私，导出时默认剥离密码、Cookie、Token 与 URL 鉴权参数，恢复后在对应书源中重新登录即可。
- **为什么仓库不附带默认书源？**
  Folilume 定位为通用本地阅读器与可扩展工具，不包含任何第三方内置书源或版权内容，用户可自行按需配置与分组管理。
- **Android 本地构建签名说明**
  当前公开 Release APK 沿用仓库开发签名以便平滑原地覆盖升级；如需自定义独立分发渠道，请在 `android/app/build.gradle.kts` 中配置独立签名密钥。

---

## 开源协议

本项目基于 [Apache License 2.0](LICENSE) 开源。
