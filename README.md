# Lumina Read

跨平台电子书与漫画阅读器（**Windows · macOS · Android**），基于 **Flutter + Material 3 Expressive** 与 **Google AI-Era Visual Identity** 设计语言构建。

## 已实现核心能力

- **多格式导入与解析**
  - **EPUB 2 / EPUB 3**：纯 Dart 流式排版引擎，支持封面提取、NCX/NAV 目录大纲、插图纸质融合（`BlendMode.multiply`）、书内全文搜索、桌面双栏与书签。
  - **TXT**：自动识别 UTF-8 / GBK / UTF-16 编码，智能正则分章。
  - **FB2**：FictionBook 2 XML 电子书与内嵌封面解析。
  - **PDF**：集成 `pdfrx`（PDFium），支持高分屏清晰渲染、页码跳转与纸质色彩滤镜。
  - **CBZ / ZIP 漫画**：流式按需解码与自然页码排序，支持单页、桌面双页跨页、条漫瀑布流、日漫右→左翻页及护眼纸色滤镜。
  - 支持**桌面窗口拖放导入**与三端原生文件选择器，SHA-256 自动去重。
- **7 套纸质材质与护眼亮度**
  - 经典白、**牛皮纸**（程序化纤维纹理）、护眼暖黄、羊皮古卷、松烟灰绿、柔暗黑、OLED 纯黑；
  - 双轨亮度控制（Android 窗口级硬件亮度 + 桌面/极暗软件调光层）+ 暖光护眼开关；阅读页左侧边缘上下滑动可手势调亮度。
- **Google AI-Era 视觉设计**
  - Material 3 动态光谱主题色（Google 蓝青 / AI 光谱紫 / 牛皮暖琥珀 / 护眼松烟绿）、浅/深壳体切换、桌面侧边栏与移动端底部导航自适应。

## 本地运行指南

建议使用 Flutter 3.50.3 或兼容版本，先将 Flutter 加入 PATH。Android 网页漫画引擎依赖原生 Rhino 与 Jsoup，桌面端不执行该类书源。仓库不附带个人书源包和研究样本。

```powershell
flutter pub get
flutter analyze
flutter test

# 2. Windows 桌面端运行（首次构建插件需在 Windows 设置中开启“开发者模式”）
# 可运行 start ms-settings:developers 打开设置
flutter run -d windows

# 3. Android 真机或模拟器运行
flutter devices
# 使用上一步列出的设备 ID
flutter run -d <device-id>

# 4. macOS 运行（需在 macOS 环境下）
flutter run -d macos
```

## v1.3.2+6

- 修复长段落分页丢失尾部、书签跳转到上次进度、书签缩略封面溢出等问题。
- 保持原有书库索引格式，按提交顺序合并异步导入和阅读状态。书库与书源索引替换前保留上一份 .bak。损坏时优先验证备份，保留损坏原件后恢复。无有效备份时停止写入。
- 分享使用独立字段列表，不包含本机登录字段。疑似敏感地址和脚本会被跳过。分享码不适合用作完整备份。
- 备份索引不能替代整库备份，升级前建议保留完整 lumina_vault 与偏好设置。旧分页书签只含章页，排版变化可能改变对应文字。
- 本地 exports 目录中的可选书源样本存在时才进行对应回放。可通过 LUMINA_TEST_EPUB 指定个人测试文件。
- Android 本地 release 沿用开发签名，用于测试。正式分发需要独立管理签名和升级策略。
