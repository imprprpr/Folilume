> 本文保留第三轮本地提交标识。发布分支的 d07f8e9 与本地 a07a616 业务代码及测试相同。最终发行信息见 release-review-v1.7.4.md。

# Folilume v1.7.4+19 第三轮修复与验证

本地分支 repair/v1.7.4-round3，基于第二轮文档提交 5147251627f5df2e5951ef8d4960f4587cc16de7。实际测试的代码为 **a07a61670ef4cab92ed3d34254aeb096c7696acd**。本轮不合入 main，不推送或发布。开发工作树位于 E:/Folilume-dev-174-r3，干净复验副本位于 E:/Folilume-verify-174-r3，日志目录为 E:/Folilume-qa174-r3。旧工作区 E:/Lumina Read 未切换分支。

## 第二轮复审反例与修复

| 输入 | 生产修复与验证 |
|---|---|
| A · 删除后旧搜索卡片还能入库 | 在全局、单源及来源首页为结果保留内存中的会话代次。绑定源缺失、停用或同 ID 重建后旧结果被拒绝。临时库删除和同 ID 重建均断言零请求、零入库、无残留下载锁。未改变旧书库序列化。 |
| A · 删除落盘失败导致后续操作被拦 | 单删、批删和删除父组共用保存逻辑，失败时撤销原有源的删除标记并继续隔离旧任务。注入 FileSystemException，确认磁盘、Provider 均保留原源，重新获取结果后下载成功。 |
| B · 图片重定向携带自定义密钥 | 离开允许的请求范围后，仅转发有限公开头。图片保留无查询串、用户信息和片段的 HTTP(S) Referer，兼容防盗链。双端口 HttpServer 测试确认合成 X-Api-Key 在源站出现且在跳转端消失，同时保留 Cookie、Authorization 与反弹测试。 |
| C · 第二章缺失，或唯一 XHTML 只有一个字节 | 逐项解析阅读顺序，核对章节存在性、解压、CRC 和 HTML/SVG 文档边界。缺失的非线性补充项允许跳过，至少需有可用文档。两类坏样本均通过真实 DiscoverNotifier 和临时库验证拒绝、零书目与零 EPUB 落盘。同步拒绝越界 Content-Range，保留独立离线续传路径。 |
| F · 最后检查时取消仍落库 | 网络策略等待后复核取消、超时、离线、账号和会话。将同一检查传至 LibraryStore 串行队列及临时文件更名前。模拟最终网络检查中取消和写完临时文件后取消，均未提交书目，清理暂存文件。最终更名作为媒体提交边界，此后不因迟到取消删除已提交文件。 |

永久测试在 test/v174_r3_boundaries_test.dart，另增强 test/v174_r2_b_image_credential_isolation_test.dart 的真实跨端口用例。没有放宽旧断言。第二轮取证脚本中的旧成功断言与新预期不兼容，因此以指定拒绝异常、持久化状态和永久测试判定。probes.log 记录已删除、缺章节、单字节、提交期间取消四类拒绝及删除回滚后的恢复；import.log 记录伪 EPUB 因缺少 container.xml 被拒绝。第一次试验发现过滤过严会移除合法 Referer，已在最终代码修正并复跑。

## 性能与兼容边界

ZIP 格式即使压缩后小于 2 MiB 也交给后台 isolate。区分 OPF 等 XML 元数据 8 MiB 与单章 32 MiB，正文按去重条目累计限制 512 MiB。原始 9 MiB 高压缩比章节通过，旧 6 MiB 输入的宿主同步调用耗时由第二轮 12.474 / 11.511 / 11.274 ms 降到 0.405 / 0.372 / 0.439 ms。见 extra.log 与 E:/Folilume-review174-r2/perf.log。该指标只计调用至返回 Future 的同步部分，不代表完整验证时长、真实设备帧时或峰值内存。

结构检查不能替代完整 EPUB 渲染。极端超大章节、非标准格式、非 HTML/SVG 正文或异常长的文档前后缀仍可能被拒绝。未改本地导入解析器、书源规则、Kotlin 内核、签名或正式包标识。

## 复验入口

~~~powershell
git diff --check 5147251 a07a616
flutter pub get --offline
dart analyze lib test
flutter test --no-pub --timeout 60s -j 2 -r expanded
flutter test --no-pub -r expanded test/v174_r3_boundaries_test.dart test/v174_r2_b_image_credential_isolation_test.dart
~~~

构建仅在 QA 进程中使用 LUMINA_APP_ID_SUFFIX=.qa174r2 和 flutter build apk --release --no-pub --target-platform android-arm64。首次构建在代码仍有调整时完成，未安装；实际安装的是提交后的重新构建，见 build_final.log、identity.log。

## 自动化实测

- 独立副本 dart analyze lib test 无问题，git diff --check 通过。full.log 记录 335 通过、5 条件跳过、0 失败。extra.log 单独补跑私有样本、原始六项和外部注入等共 49 项通过，含重复用例。仅补计 Venera、9/130/848 三个图源包和 Z-Library 共 5 项。去重后合计 340 项。私有样本只读离线使用，不随提交上传。
- Android 使用本机 Gradle 9.5.0 在独立副本 android 目录执行 :app:testDebugUnitTest --offline --rerun-tasks，136 项构建任务执行成功，4 份 XML 合计 16 项单测通过，零失败、错误和跳过。见 jvm.log。构建输出仍提示既有 Android Gradle 插件与 Kotlin 迁移事项，本轮未调整构建配置。
- 基线与本轮测试复用相同合成库夹具。除源删除、文件校验、取消及自定义头测试外，也回归普通 OPDS Basic、HTTPS 同源限制、合法公开 CDN、旧规则识别与限流调度。上述结果不意味着全部真实第三方书源在线可用。

## 隔离设备

V2454A，Android 用户 0。开始时确认旧 QA 后缀未占用，以同一后缀 com.luminaread.lumina_read.qa174r2 先安装旧版 +18，再原地升级 +19。两个 APK 均经包名、版本、签名核对。测试 APK 文件 SHA-256 为 583A171CB626FA7219698DA7CCDD67860ECE43200AD84CF4CCF55774076D1BA2，证书 SHA-256 为 7596f3285e391cf54494b0b2a3a0124a15885ffc27864561f0d669ccad4a809d，沿用原 Debug 签名。所有设备数据均为合成数据。

1. seed.log、before.log、after.log、upgrade.log 记录升级。旧版导入小说、建立书签、添加在线漫画并离线保存一章。升级后显示小说 17%、漫画 25%，书签摘录与离线一章仍可见。未读取正式书库或对手机私有目录做逐文件散列。
2. device.log 记录普通 GET、伪 EPUB 和 HTTP 206 均显示明确拒绝原因，失败后书架仍为两本。普通 Basic 正向下载并进入阅读器。双端口回环中第二端口收到两次请求，Cookie 与 Authorization 计数均为零。X-Api-Key 另用宿主双端口测试验证，未在手机注入此头。
3. HTTP 会话登录明文入口显示拒绝并由服务端确认登录命中 0，完成清本源会话和合成账号编辑。并发时序和 HTTPS 正向只由合成自动化覆盖，不使用真实第三方账号。
4. 取消测试第一次通过键盘回车尝试，服务端计数 0，强制断言失败，记录在 device.log。保留相同源与输入，改用可见搜索按钮。retry.log 确认 GET /slow/search 为 1、点击“停止搜索”、停止控件消失、普通源恢复。服务端模拟延迟 14 秒，回写时发生 ConnectionAbortedError（server.log 第 440 行对应慢响应处理），延迟窗口后普通源结果仍在。手机验证搜索取消，最终写入窗口取消由合成故障注入覆盖。
5. 仅启用应用内离线模式并强停隔离包。冷启后漫画第 1 话第 1/2 页可读，访问普通源显示离线拦截，主、次服务端请求增量均为 0，随后关闭应用内离线模式。没有修改系统飞行模式或代理。
6. 1,000 条合成源导入约 4.3 秒，总计 1,005 条。预设筛选和“找图源”均命中 0888。retry.log 的 HWUI 84 帧内渲染 P95 3.36 ms，最大 4.54 ms，0 Janky；跨操作间隔最大 420.47 ms，含空闲，不作为滚动开销。PSS 单点 102,591 KB。应用日志有两条 libbinder 初始化 E 级消息，未见 Flutter 未捕获异常。
7. 初次 SurfaceFlinger 采样只有刷新周期；修正图层名后首个手势被键盘占用，首行未变化，scroll.log 不计作滚动。收起键盘重新操作并确认首行从 1000 到 0968，见 visible.log 和 present0.log。62 个有效呈现时间戳，61 个间隔 P95 11.065 ms、最大 11.066 ms，无超过 16.7 ms 的间隔。仅代表这段滚动样本。
8. 测完核对设备、用户、完整包名和更新时间，卸载本次创建的 QA 包、清除三份合成输入及 UI 临时文件、移除本次两个端口映射、停止本机测试服务。手机正式应用前后均为 1.7.3+18，lastUpdateTime=2026-12-28 23:09:25，见 formal_after.log。正式应用未覆盖、启动或清理。

本次交付限本地分支。保留宿主证据供复核，未将 APK、手机原始日志、私有书源或测试探针提交至仓库。尚未进行真实第三方认证、桌面端 GUI 验证或面向所有旧格式的穷举测试。
