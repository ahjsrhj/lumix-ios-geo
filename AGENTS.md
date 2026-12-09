# AGENTS.md

本文件为在本仓库工作的 AI 代理（Codex / Claude 等）与人类协作者提供项目专属约定。
根目录与各子目录下的 `AGENTS.md` 逐级生效，越靠近文件的指令优先级越高。

---

## 1. 环境记忆

- "nas" 指 `root@10.0.0.2`，可用 `ssh root@10.0.0.2` 免密登录。
- NAS 上 iOS 构建产物目录为 `/vol1/1000/DSM/ipa`，文件命名沿用 `LumixGeo-<tag>.ipa`。
- 本机（Linux 容器）**没有 Xcode / iOS SDK**，`xcodebuild` 不可用。
  - 可用的最低校验：`swiftc -parse <file>`（仅语法，不做类型检查）。
  - 类型检查、单元测试、Archive 只能靠 CI（`.github/workflows/build-ipa.yml`，`macos-26`）。
  - 因此改动后应明确告知用户"已做语法校验、未做真机编译"，不要声称已通过编译。

## 2. `/tmp` 使用规范

- 用完立即清理：任务结束前删除自己在 `/tmp` 下创建的目录和文件。
- 反编译等大体积中间产物**不要**放 `/tmp`，应放 `references/lumix-lab/decompiled/`（见第 3 节）。

---

## 3. LUMIX Lab 反编译产物（重要）

### 3.1 目录约定

| 路径 | 内容 | 是否入库 |
| --- | --- | --- |
| `references/lumix-lab/Panasonic LUMIX Lab_3.1.0.apk` | 官方 Android 样本 | 否（gitignore） |
| `references/lumix-lab/decompiled/` | **完整 jadx 反编译产物**（约 13495 个 `.java`，87 MB） | 否（gitignore） |
| `references/lumix-lab/decompiled-legacy/` | 早期另一版 jadx 抽取的 13 个关键类（命名规则不同，仅供对照） | 否（gitignore） |

**在开始任何协议 / 行为分析前，先确认 `references/lumix-lab/decompiled/` 是否已存在产物；存在则直接检索，不要重复反编译。**

### 3.2 什么时候才需要重新反编译

仅在以下情况才重跑 jadx（约 3~5 分钟）：

- 换了 APK 版本（当前样本为 3.1.0，`versionCode=22`）；
- `references/lumix-lab/decompiled/` 为空或被误删；
- 需要 resources（本次用的是 `--no-res`，仅反编译代码）。

重跑命令：

```sh
cd /root/Workspace/lumix-ios-geo
/opt/jadx/bin/jadx -d references/lumix-lab/decompiled \
  --no-res --no-imports -j 8 \
  "references/lumix-lab/Panasonic LUMIX Lab_3.1.0.apk"
```

- 已知会报 `finished with errors, count: 25`，属正常（部分类 jadx 无法完全还原），不影响结论。
- 工具位置：`/opt/jadx/bin/jadx`（1.5.1）、`/usr/share/java/*`（baksmali 2.5.2）。

### 3.3 检索技巧

- **不要相信类名的语义**：jadx 会把混淆类名重命名为 `C3984s2`、`InterfaceC2329a`、`RunnableC3994t2` 等，
  名字毫无意义，必须读实现。
- 先用字符串常量定位（端点路径、UUID、广播 action），再顺着调用链读：
  - 端点定义：`h6/InterfaceC2329a.java`（Retrofit 接口，含 `media/gallery/*`、`auth`、`remote/camcmd`）。
  - HTTP 客户端：`h6/h.java`（超时、401 处理、证书校验）。
  - BLE：`H5/a.java`（UUID→名称映射）、`H5/d.java`、`H5/j.java`（扫描 / GATT 回调）。
  - 相册：`com/panasonic/jp/lumixlab/controller/activity/CameraGalleryActivity.java`、
    `com/panasonic/jp/lumixlab/controller/fragment/CameraWifiConnectFragment.java`、
    `com/panasonic/jp/lumixlab/service/LlcService.java`、`L5/*`（各接口回调）。
  - 网络状态：`I5/b.java`、`I5/c.java`、`I5/e.java`、`z5/C3984s2.java`、`z5/A2.java`。
- 判定"是否轮询"时搜 `postDelayed` / `scheduleAtFixedRate` / `ScheduledExecutor` / `Timer(`，
  但必须确认它是真的周期性探测，而不是一次性超时或 UI 动画。

### 3.4 结论沉淀（强制）

**每次反编译得到的可靠结论，必须写入 `references/lumix-lab/` 下的文档，不得只留在对话里。**
反编译产物本身不入库，文档才是唯一可长期依赖的知识载体 —— 不记录就等于下次要重跑 3~5 分钟。

| 文档 | 用途 |
| --- | --- |
| `references/lumix-lab/findings.md` | **本仓库反编译结论汇总（新增结论默认写这里）** |
| `references/lumix-lab/ble-gps-protocol.md` | BLE / GPS / 时钟同步协议规范（UUID、报文布局、实测结论） |
| `references/lumix-lab/ble-gps-catalog.json` | 机器可读的 BLE UUID 与命令码清单 |
| `references/lumix-lab/protocol-catalog.json` | 完整协议总览（含 BLE 与 HTTPS） |
| `references/lumix-lab/获取与分析状态.md` | 样本哈希、签名、反编译复现方式 |

写结论时必须满足：

1. **标注证据位置**：写成 `h6/h.java`、`MainActivity.java:184` 这样可回溯的形式。
2. **区分证据等级**：
   - 「静态」= 反编译代码可证（写明类/方法）；
   - 「实测」= 真机日志或 EXIF 验证（写明机型固件，如 DC-S9 FW 2.01）；
   - 「推断」= 尚未证实、需真机确认（必须明确标注，避免被当成事实）。
3. **记反例与坑**：例如"某接口返回体没有 X 字段""某状态码不代表 Y"，这类否定结论同样重要。
4. **推翻旧结论要留痕**：说明原结论错在哪、依据什么改的，不要静默覆盖。
5. **不要写入敏感信息**：Wi-Fi 密码、auth token、设备标识、用户照片一律不得入库。

---

## 4. 代码约定

- Swift 5.0，最低部署目标 iOS 26.0（Liquid Glass / `glassEffect` 等 API 依赖）。
- UI 全部 SwiftUI；BLE / 定位 / Wi-Fi / 相册分别由 `Services/` 下的 `@MainActor` ObservableObject 承载，
  由 `GeoSyncCoordinator` 统一聚合并透传 `objectWillChange`。
- 注释用中文，说明**为什么**这么做（尤其真机踩坑结论），不要复述代码。
- 不要主动 `git commit`、不要新建分支，除非用户明确要求。
- 不要顺手修无关问题；发现无关 bug 在最终回复里提示即可。
- 修改 `CameraWiFiState` 等被 `switch` 穷举的枚举时，必须同步所有分支（视图层容易漏）。

---

## 5. 已知易错点（来自真机与反编译）

- **`URLSession` 取消抛的是 `URLError(.cancelled)`**，不是 `CancellationError`。
  只判断 `CancellationError` 会把"关闭预览 / 返回列表"误记成"与相机通信失败"。
  统一走 `CameraHTTPSClient.isCancellation(_:)`。
- **LUMIX Lab 没有任何 HTTP 轮询看门狗**，断链全靠系统网络事件
  （`NetworkCallback.onLost` / `WIFI_STATE_CHANGED`）与 BLE 断开回调驱动。
  我方对应实现是 `NWPathMonitor`；切勿再引入周期性 `media/gallery/count` 探测。
- **相机嵌入式 HTTPS 服务很脆弱**：批量下载必须串行，缩略图并发要限流，
  额外插入的探测请求可能打断正在进行的传输。
- **超时 ≠ 掉线**：相机繁忙时会超时，应归为 busy，不能据此判定链路断开。
- **卡槽**：该机型无卡槽概念，相册不暴露任何卡槽切换入口；
  控制页的"存储卡槽"读的是相机 BLE 特征 `SD_CARD_SLOTS_INFO`（硬件状态），属展示而非切换。
