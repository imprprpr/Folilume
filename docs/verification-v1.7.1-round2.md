# Lumina Read v1.7.1+16 第二轮稳定性修复交付与验证记录

- **开发分支**：`release/v1.7.1`
- **第一轮开发基线 SHA**：`a9f9c5effc6096f98adc1649f8da3526480a5886`（与 `release/v1.7.0` `2e954354fd545807b48f5257617b7e5a502f6ae8` 的 merge-base 为后者）
- **版本与构建号**：`1.7.1+16`（保持不变；若后续真机测试需要变更构建号会明确标注回退值）
- **数据保护承诺**：全程在隔离临时目录、合成书库与独立基线克隆 `E:\lr-r2-baseline-a9f9c5e` 中执行破坏性实验；未修改原生解析核心 `android/app/src/main`，未覆盖正式应用 `com.luminaread.lumina_read`，未动私人书库，未推送/合并/打标签/发布。

---

## 1. 五批 18 项逐项验证矩阵（持续更新）

| 编号 | 状态 | 服务层 | 界面/真实入口 | 落盘重启 | 设备证据 | 基线复现（`a9f9c5e` 独立副本） | 根因与修复提交 | 回归测试与关键实测 |
|---|---|---|---|---|---|---|---|---|
| **B01** | 部分验证（缺真机） | 已验证 | 已验证 | 已验证 | 未测（当前无 ADB 设备） | `test/r2_batch1_repro_test.dart::B01-repro` 失败：`Expected: empty, Actual: 'alice_secret_pw'`（同域 A→B 同时改用户名+Cookie 残留旧密码）；另 `source_transfer.dart:603-610` 大包失效回调未冻结离线下载。 | 根因：`updateSource` 仅在 Cookie 未变时清密码；`_mergeIntoLocal` 跨主体/跨端口不彻底；`ImageRequestHeaders`/`BookSourceService` 仅比 host 未比 scheme+port；大包未调用 `freezeTasksForSource`；在途 `Set-Cookie`/下载/阅读页响应无 epoch/rev 拒写。修复见 Batch 1 提交。 | `test/v171_r2_batch1_auth_offline_test.dart`（8/8 全过，含同域同时改 user+cookie、分步、仅换密、host/scheme/port、41/51 条 UI 大包、在途 Set-Cookie/下载/阅读器迟到响应拒写、重启后真实 HTTP 头验证、无关账号 C 与第 3 本本地书 0 变动）。 |
| **H06** | 部分验证（缺真机） | 已验证 | 已验证 | 已验证 | 未测（当前无 ADB 设备） | `test/r2_batch1_repro_test.dart::H06-repro-1` 失败：`Expected: OfflineAccessPolicy.unknown, Actual: publicContent`；`H06-repro-2` 失败：账号 B 调用 `repairChapter` 未抛错且直接修复 A 清单。 | 根因：`fromJson` 缺省 `accessPolicy` 误回落为 `publicContent`；`repairChapter` 未校验读写授权、未按 `authScopeKey` 隔离临时/成品目录与清单键、提交前未复核会话变更。修复见 Batch 1 提交。 | `test/v171_r2_batch1_auth_offline_test.dart`（旧版无字段清单进入 `unknown` 待确认保留原件、已确认公开可读、B 从服务/管理页/阅读页修复均 0 解析 0 GET、B 独立下载与 A 路径/清单隔离、提交前切号/注销中止且 0 写回、恢复 A 后仅补缺页 `[0]`）。 |
| **H09** | 部分验证（缺真机） | 已验证 | 已验证 | 已验证 | 未测（当前无 ADB 设备） | `test/r2_batch1_repro_test.dart::H09-repro` 失败：保存 `offlineModeOnly=true` 后损坏 `offline_queue.json`+`.bak`，冷启 `Expected: true, Actual: <false>`。 | 根因：`_hydrate` 将离线偏好与队列/清单读取绑定在同一 `try` 块，异常时偏好被丢弃回 `false`；`loadOfflineModeOnly` 吞错返回 `false`；`resume`/原生引擎/书源客户端缺统一异步网络门禁。修复见 Batch 1 提交。 | `test/v171_r2_batch1_auth_offline_test.dart`（队列主备损坏/清单主备损坏/偏好超时/偏好异常全保真且 fail-closed；冷启不预等 Provider 下封面/下载页/阅读页/继续/重试/修复/多选下载/原生入口全链路 0 外网请求；正常首次与手动退出离线后恢复联网）。 |
| **B03** | 待修复 | — | — | — | — | `test/r2_batch2_repro_test.dart::B03-repro` 失败：`Expected: not 'manga_604e8e1791c624d8', Actual: 'manga_604e8e1791c624d8'`。 | 待 Batch 2 修复 | 待 Batch 2 填充 |
| **H04** | 待修复 | — | — | — | — | `test/r2_batch2_repro_test.dart::H04-repro` 失败：`Expected: not 'ch_c65337d0d39d24b0', Actual: 'ch_c65337d0d39d24b0'`。 | 待 Batch 2 修复 | 待 Batch 2 填充 |
| **H10** | 待修复 | — | — | — | — | `test/r2_batch2_repro_test.dart::H10-repro` 失败：`Expected: false, Actual: <true>`（12→9 仍静默移除 3 章）。 | 待 Batch 2 修复 | 待 Batch 2 填充 |
| **H11** | 待修复 | — | — | — | — | 待 Batch 2 复跑确认 | 待 Batch 2 修复 | 待 Batch 2 填充 |
| **H12** | 待修复 | — | — | — | — | 待 Batch 3 复现 | 待 Batch 3 修复 | 待 Batch 3 填充 |
| **H03** | 待修复 | — | — | — | — | 待 Batch 3 复现 | 待 Batch 3 修复 | 待 Batch 3 填充 |
| **B02** | 待修复 | — | — | — | — | 待 Batch 3 复现 | 待 Batch 3 修复 | 待 Batch 3 填充 |
| **M03** | 待修复 | — | — | — | — | 待 Batch 3 复现 | 待 Batch 3 修复 | 待 Batch 3 填充 |
| **H05** | 待修复 | — | — | — | — | 待 Batch 4 复现 | 待 Batch 4 修复 | 待 Batch 4 填充 |
| **H07** | 待修复 | — | — | — | — | 待 Batch 4 复现 | 待 Batch 4 修复 | 待 Batch 4 填充 |
| **H08** | 待修复 | — | — | — | — | 待 Batch 4 复现 | 待 Batch 4 修复 | 待 Batch 4 填充 |
| **H01** | 待修复 | — | — | — | — | 待 Batch 5 复现 | 待 Batch 5 修复 | 待 Batch 5 填充 |
| **H02** | 待修复 | — | — | — | — | 待 Batch 5 复现 | 待 Batch 5 修复 | 待 Batch 5 填充 |
| **M01** | 待修复 | — | — | — | — | 待 Batch 5 复现 | 待 Batch 5 修复 | 待 Batch 5 填充 |
| **M02** | 待修复 | — | — | — | — | 待 Batch 5 复现 | 待 Batch 5 修复 | 待 Batch 5 填充 |
