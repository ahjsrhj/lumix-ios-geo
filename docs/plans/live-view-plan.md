# 相机实时监看（Live View）并行施工计划

> **状态**：v2 精简并行施工版（已按 4 轮评审与架构瘦身结论收敛，保留全部已证实协议约束与高风险缺陷修复，裁剪 Phase 0 未实测前的过度抽象，按零文件冲突拆分为多子代理并行施工波次）。
> **前提**：本仓运行在 Linux 容器，无 Xcode / iOS SDK；本机仅可做 `swiftc -parse` 语法校验与纯 Foundation 单测，完整类型检查、Simulator 单测与真机包依赖 `macos-26` CI。

---

## 一、目标与范围

### 1.1 目标

在现有「控制」Tab（[CameraControlView.swift](../../LumixGeo/UI/Control/CameraControlView.swift)）接入基于 Wi-Fi + UDP/DTLS 的实时监看，并在开工前完成 3 项已定位的底层前置修复与 Phase 0 真机探针基础设施：

1. 控制页在相机 Wi-Fi 就绪时自动显示实时画面（不强制切换到相册页建链）；
2. 高频视频帧直写 `CALayer.contents`，不触发 `GeoSyncCoordinator.objectWillChange` 全局重绘；
3. 与相册、BLE 快门、定位保活安全共存；通过 `LiveViewFeature.isEnabled` 灰度开关控制发布（Release 默认关闭，待 Phase 0/5 DC-S9 真机验收后开启）；
4. 提供独立 `LIVEVIEW_PROBE` 真机探针包入口，用于验证 DC-S9 DTLS 1.2 套件、证书指纹、`recmode`/`playmode` 与延迟基线。

### 1.2 明确不做（首版）

- 不在监看页重做完整遥控参数面板（光圈/ISO/对焦框/触摸对焦留待后续版本）；
- 不承诺固定帧率或低延迟指标（受相机 `liveviewsize` 与无线环境制约）；
- 不在 Phase 0 实测前引入过度抽象：不建 4 个 `URLSession`、不建双向 `CameraSessionArbiter`、不建全 6 路径 `SessionTeardownBarrier`、不重构相册 3 语义 `pendingReset` 状态机、不加 `playmode` debounce、不做多层自动重试/自动软重启、不维护 Linux 影子状态机。

---

## 二、已证实协议边界与待实测项

详细反编译证据见 [`references/lumix-lab/findings.md`](../../references/lumix-lab/findings.md)（§1.4、§2.5、§5、§10）。

### 2.1 静态已证实（直接按规约实现）

1. **HTTPS 控制命令顺序**：
   - 启动：`POST remote/stop-stream`（清残留，0 字节空 body）→ `POST remote/camcmd`（`{"Command":"recmode"}`，200ms 重试）→ `POST remote/start-stream`（`{"UDPPortNumber": <1234…2048>}`）→ `POST remote/get-lvport`（0 字节空 body，取 `LvPort` 满足 `0 < port < 65535`）。
   - 正常退出：`POST remote/stop-stream`（best-effort）→ `POST remote/camcmd`（`{"Command":"playmode"}`，恢复相册可用性）。
   - **全局无参数停流约束**：`remote/stop-stream` 无 body/streamID 参数，属相机全局停流命令；`streamID` 仅做本地去重与旧帧丢弃，顺序隔离靠客户端串行控制队列。
   - **严格响应校验**：监看 4 类接口严禁复用现有宽松 `validate(header:)`，必须校验 `Header != nil && Header.ResponseCode == 200`；`start-stream` 另校验 `Data.Result == 0`（默认 `-1`）；`get-lvport` 校验 `LvPort` 非空且 `0 < port < 65535`。
2. **UDP 与 DTLS 封装**：
   - 本地端口区间 `1234…2048`（首次自增发 `1235`，`2048` 回绕 `1234` 并立即发出）。
   - 媒体层为客户端发起的 DTLS 1.0/1.2 over UDP（`ea/C1936v.b`、`f5/C1985c3`、`f5/C1974a2`），支持 15 个证书套件（无 PSK、无 DES/3DES；注：Apple TLS 不支持其中 4 个 DHE 套件）。
   - 远端主机优先使用鉴权快照的 `snapshot.baseURL.host ?? "192.168.54.1"`，端口为 `LvPort`。
3. **UDP 载荷与分片重组**：
   - 固定头 32 字节（Big-Endian），后接 `exheadersize` 字节扩展区；所有切片按 `data.startIndex` 偏移读取（严禁假设 `startIndex == 0`）；越界（`totalsize < 32 + exheadersize` 或 `totalsize > data.count`）立即丢弃并复位。
   - **直通分支**：严格字节匹配 `seqno == 0xFFFF_FFFF && dataflag == 0x00` 时整包直接输出；`seqno == 0xFFFF_FFFF && dataflag != 0x00` 清空缓冲并回到等首片。
   - **分片重组**：首片条件 `seqno == 0 && (dataflag & 1) == 1`；续片检查连续 `seqno` 与相同 `pts`（无符号 `UInt32`，支持 `pts == 0` 及 `>= 0x8000_0000`）；收齐尾片 `(dataflag & 2) != 0` 后校验 `Σ 分片载荷 == totaldatasize`。
   - **双分支截取**：单片/直通走包尾 `totalsize - 32 - exheadersize`（对齐 `Q0.l()`）；多片重组走 `totaldatasize`（对齐 `Q0.m()`），均不依赖 `dataoffset`。
   - 朝向：`Q0.rotate` 映射 `3 → 180°`、`6 → 90°`、`8 → 270°`（真机再确认是否需叠加其他偏移）。
4. **必须顺带修复的既有代码缺陷**：
   - **证书 Pin 拒绝被 `-999` 吞掉**：[CameraHTTPSClient.swift](../../LumixGeo/Network/CameraHTTPSClient.swift#L781-L787) 取消 challenge 会抛 `NSURLErrorCancelled`（`-999`），被 `isCancellation(_:)` 吞掉导致 `.certificateMismatch` 从未抛出。须按 `taskIdentifier` 记录 `pinRejectedTasks` 并显式映射为 `.certificateMismatch`（不触发自动重连）。
   - **BLE 抖动击穿 Wi-Fi 自动让出**：[CameraSessionManager.swift](../../LumixGeo/Services/CameraSessionManager.swift#L131-L136) 在 BLE 短暂抖动时会清空 `wifiWorkflowState`，恢复后若收到 `AP_STATE=0x01` 会触发 15 分钟自动让出并拆毁 Wi-Fi。须在 `WiFiWorkflowState.shouldAutoYield` 补 `isInAppSessionAlive` 保护，并在 BLE 恢复 `.ready` 且 Wi-Fi 仍 `.ready` 时重新 `markInAppWiFiConnected`。
   - **`LumixGeoTests` 依赖断裂**：现有测试 target 缺少 `TEST_HOST` / `BUNDLE_LOADER` 与 App target 依赖，且 `AppDelegate` 未短路单测启动；需改为 Hosted Unit Test 并补 CI PR/`push` 测试 workflow。

### 2.2 待 Phase 0 真机探针实测（结论回写 `findings.md` §10.9）

1. `NWConnection`（`NWParameters(dtls:udp:)`）与 DC-S9 DTLS 1.2 握手是否兼容（成功即证源端口 == `LvPort`；失败则切未 `connect` BSD `sendto(ClientHello)` + `recvfrom` 查源端口）；ServerHello 精确套件编号与叶证书指纹是否与 HTTPS `pinnedFingerprint` 一致；
2. 发/不发 `camcmd recmode`、`playmode` 对起流与相册 `media/gallery/*` 的真实影响；
3. 各接口实测延迟 p50/p95（用于校准超时值）、0 字节空 body 与 `{}` 对照、`Authorization` 引号格式；
4. BLE 快门 / `.inactive` disarm / Bulb 长曝光与推流是否互斥、机身菜单/录像合法停帧时长、横竖拍 `Q0.rotate` 真实值。

---

## 三、精简后的总体架构

```mermaid
flowchart TD
    Main["MainTabView\n唯一生命周期入口\ndesiredLiveViewRunning\n(.onChange initial: true)"] -->|"setDesiredRunning(_:)"| LV["CameraLiveViewService\n低频状态机 + 单条串行启停队列"]
    UI["LiveViewCard 子视图\n@ObservedObject 局部观察"] --> LV
    LV --> SINK["CALayerLiveViewFrameSink\n后台急切解码 + 单槽合并\n无隐式动画写 CALayer.contents"]
    LV --> HTTP["CameraHTTPSClient\n单 liveViewSession + 独立 Pin Delegate\nOSAllocatedUnfairLock + compare-and-clear"]
    LV --> TP["CameraLiveViewTransport\nLiveViewTransport 协议\nNWConnection DTLS/UDP"]
    WiFi["CameraWiFiManager\nsessionGeneration + disconnectAndWait\n断链同步关 UDP（不卡 2s）"] --> LV
    Album["CameraAlbumService\nSet<PrefetchPauseReason>\n轻量 isCameraTransferBusy"] -.->|"单向退让 + waitUntilStoppedIfNeeded"| LV
    Coord["GeoSyncCoordinator\n持有 LV（不进 forwardChanges）\n同步低频 isLiveViewOwningSession"] --> Main
```

### 3.1 状态机（v1 精简版）

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> waitingWiFi: desiredRunning && !wifiReady
    idle --> blockedByAlbumTransfer: desiredRunning && wifiReady && albumBusy
    idle --> startingStream: desiredRunning && wifiReady && !albumBusy
    waitingWiFi --> blockedByAlbumTransfer: wifiReady && albumBusy
    waitingWiFi --> startingStream: wifiReady && !albumBusy
    waitingWiFi --> idle: !desiredRunning
    blockedByAlbumTransfer --> startingStream: !albumBusy && desiredRunning
    blockedByAlbumTransfer --> waitingWiFi: !wifiReady
    blockedByAlbumTransfer --> idle: !desiredRunning
    startingStream --> requestingPort: recmode + start-stream 成功
    requestingPort --> receiving: 拿到 LvPort + DTLS 握手收包
    receiving --> stalled: 连续 5s 无包（非 Bulb 锁定）
    stalled --> receiving: 恢复收到有效包
    startingStream --> stopping: !desiredRunning / 离态 / 超时 / 失败
    requestingPort --> stopping: !desiredRunning / 离态 / EADDRINUSE / 超时 / 失败
    receiving --> stopping: !desiredRunning / 离态 / 硬错误
    stalled --> stopping: !desiredRunning / 离态 / 停帧超 15s / 硬错误
    stopping --> startingStream: 正常退出后快速切回 (desiredRunning && wifiReady && !albumBusy)
    stopping --> idle: !desiredRunning
    stopping --> waitingWiFi: !wifiReady
    stopping --> blockedByAlbumTransfer: albumBusy
    stopping --> failed: 错误或超时
    failed --> startingStream: 仅用户显式 retry()（自动推进下一个端口）
    failed --> blockedByAlbumTransfer: 仅用户显式 retry() && albumBusy
    failed --> waitingWiFi: !wifiReady
    failed --> idle: !desiredRunning
```

关键约束：
- `setDesiredRunning(true)` 严格幂等且**绝不自动离开 `.failed`**；离开 `.failed` 仅允许用户手动调用 `retry()`（并自动递增到下一个本地端口）。
- `stalled` 保持 socket 并保留最后一帧提示「画面暂停」；v1 不自动软重启，超扩展静默阈值（15s）进 `stopping → failed` 由用户重试；Bulb 锁定时暂停静默计时、解锁后重启计时。
- `EADDRINUSE` 明确挂在 `requestingPort --> stopping`（因为 `NWConnection` 在 `start()` 时才内核 bind）；首版直接报错 `failed` 并在用户 `retry()` 时自动换下一端口，不引入复杂跨步自动重试循环。
- 所有 UDP/DTLS 错误、`stop-stream`/`playmode` 失败、本地意图取消**严禁调用 `wifiManager.reportCommunicationFailure`**。
- 断链（`fail` / BLE 断开 / `NWPathMonitor` 失联）时立即同步关闭 UDP socket 并释放状态，**不**在已死链路上盲等 2 秒 HTTP `stop-stream`；正常退出（切 Tab / 关 sheet / 退后台 / 主动点断开）经串行队列 best-effort 发 `stop-stream`（2s）+ `playmode`（3s，Task deadline 截断）。

---

## 四、并行施工方案与共享接口契约

### 4.1 波次与零冲突文件归属

所有子代理通过 `herdr-subagent` 启动（默认临时子代理）。**同一波次内各子代理编辑的文件完全互斥**，每波完成后由 `codex`（`auto/minimax-m4`）集中代码审查。

| 波次 / 轨道 | 执行模型 | 独占文件（零重叠） | 任务目标 |
| --- | --- | --- | --- |
| **W1-A：CI 与单测基建** | `codex` (`auto/deepseek-v4.1-flash`) | `.github/workflows/build-ipa.yml`<br>`.github/workflows/test.yml`（新）<br>`LumixGeo/App/AppDelegate.swift` | `build-ipa.yml` 增加 `enable_liveview_probe` → `LIVEVIEW_PROBE` 与 `LumixGeo-<tag>-probe.ipa`；新增 PR/`push` Simulator 单测 workflow（`macos-26`、`runtime >= iOS 26.0`、上传 `.xcresult`）；`AppDelegate` 单测短路 |
| **W1-B：协议模型、解析器与纯单测** | `agy` (`gemini-4-neon-high`) | `LumixGeo/Protocol/LumixLiveViewModels.swift`（新）<br>`LumixGeo/Protocol/LumixLiveViewParser.swift`（新）<br>`LumixGeo/Tests/LumixLiveViewTests.swift`（新） | 纯 Foundation（不 import UIKit/CoreGraphics/Network，Linux 可跑）：全部协议模型、Big-Endian 解析与分片重组、`Q0.l()`/`Q0.m()` + `Σ == totaldatasize`、`Q0.rotate`、纯 SHA-256 Pin 校验（`#if canImport(CryptoKit)` + 纯 Swift fallback）、`1234…2048` 端口分配器 + 完整单测 |
| **W1-C：BLE 抖动让出修复** | `codex` (`auto/deepseek-v4.1-flash`) | `LumixGeo/Protocol/LumixControlModels.swift`<br>`LumixGeo/Tests/LumixCodecTests.swift` | `WiFiWorkflowState.shouldAutoYield` 补 `isInAppSessionAlive: Bool = false` 参数；更新并新增 BLE 抖动回归测试 |
| **W1-D：HTTPS 监看通道与 Pin/401 修复** | `agy` (`gemini-4-neon-high`) | `LumixGeo/Network/CameraHTTPSClient.swift` | 修复 Pin `-999` 被 `isCancellation` 吞掉（独立轻量 delegate + `pinRejectedTasks` → `.certificateMismatch`）；新增单个 `liveViewSession` + `OSAllocatedUnfairLock`；保留会话级 `authHeaderStyle` 学习并拷贝到快照；统一 compare-and-clear；实现 4 个快照方法（严格 `ResponseCode == 200`）；`postEmpty` 改默认 0 字节 `Data()`；提供 `URLSessionConfiguration` 测试注入缝 |
| **W1-E：相册最小并发保护** | `codex` (`auto/deepseek-v4.1-flash`) | `LumixGeo/Services/CameraAlbumService.swift`<br>`LumixGeo/UI/Album/CameraAlbumView.swift`<br>`LumixGeo/UI/Album/BurstGroupView.swift` | `Set<PrefetchPauseReason>` 替代 `isMainPrefetchPausedForPreview`（覆盖主/连拍双循环，`resetSession` 保留 `.liveView`）；派生轻量 `isCameraTransferBusy`；`CameraAlbumView` 增加 `isActive: Bool = true`、`isLiveViewOwning: Bool = false`、`onWaitLiveViewStopped: (() async -> Void)? = nil` 与文件/类型作用域 `AlbumLoadKey` |
| **W1-F：UDP/DTLS 传输与 CALayer 画布** | `agy` (`gemini-4-neon-high`) | `LumixGeo/Network/CameraLiveViewTransport.swift`（新）<br>`LumixGeo/UI/Control/LiveViewFrameSink.swift`（新） | `LiveViewTransport` 协议 + `NWConnection` DTLS 1.2/UDP 实现（`requiredLocalEndpoint`、禁复用、等 `.cancelled`、leaf cert SHA-256 verify block、5s/15s 被动静默事件 + Bulb 暂停）；`LiveViewFrameSink` 协议 + `CALayerLiveViewFrameSink` + 稳定 `UIViewRepresentable`（后台急切解码、单槽合并、禁隐式动画、`streamID` 过滤） |
| **W1-G：Phase 0 自包含探针 UI** | `codex` (`auto/deepseek-v4.1-flash`) | `LumixGeo/UI/LiveViewProbeView.swift`（新）<br>`LumixGeo/UI/DiagnosticsView.swift` | `#if DEBUG \|\| LIVEVIEW_PROBE` 自包含协议探针（`NWConnection` DTLS 1.2 实测、失败后未 connect BSD `sendto`/`recvfrom` 探测源端口、`recmode`/`playmode` 开关对照、耗时记录、证书指纹与套件输出、JPEG SOI/EOI 与 `Q0.rotate` 诊断）；`DiagnosticsView` 增加 `LiveViewFeature.isEnabled` 灰度开关与探针入口 |
| **W1 Review** | `codex` (`auto/minimax-m4`) | 只读审查 Wave 1 全部改动 | 检查跨轨道契约一致性、Swift 5 / Sendable / 并发安全与潜在 Bug |
| **W2-A：监看核心服务与 Wi-Fi Teardown** | `agy` (`gemini-4-neon-high`) | `LumixGeo/Services/CameraLiveViewService.swift`（新）<br>`LumixGeo/Services/CameraWiFiManager.swift` | 串行启停队列（`stop → recmode → start → get-lvport` / 正常退出 `stop + playmode`）、`setDesiredRunning(_:)`、`retry()`、`waitUntilStoppedIfNeeded()`、`stalled`、`DispatchQueue.main` + 单条 `AsyncStream`、`ownsCameraSession` 变更回调；`CameraWiFiManager` 增加 `sessionGeneration`、`disconnectAndWait()` 与断链同步 `onWillReset`（只关 UDP 不盲等） |
| **W2-B：控制页 LiveViewCard** | `codex` (`auto/deepseek-v4.1-flash`) | `LumixGeo/UI/Control/LiveViewCard.swift`（新） | 独立 `@ObservedObject var service: CameraLiveViewService` 子视图，承载 `LiveViewFrameSink` 画布，处理未连 Wi-Fi（禁用态 / `resumeAfterManualJoin()`）、连接中、相册阻塞、监看中、画面暂停 `stalled`、失败态手动 `retry()`，与 `waitingCard` 去重 |
| **W2-C：协调器与视图单点接线** | `agy` (`gemini-4-neon-high`) | `LumixGeo/Services/GeoSyncCoordinator.swift`<br>`LumixGeo/UI/MainTabView.swift`<br>`LumixGeo/UI/Control/CameraControlView.swift` | `GeoSyncCoordinator` 持有 `liveViewService`（不进 `forwardChanges`）、同步低频 `@Published private(set) var isLiveViewOwningSession`、新增 `connectCameraWiFi()`、防重入异步 `disconnectCameraAlbum()`、BLE 恢复 `.ready` 重新 `markInAppWiFiConnected` 并传 `isInAppSessionAlive`；`MainTabView` 单点派生 `desiredLiveViewRunning`（`.onChange(..., initial: true)`）并向 `CameraAlbumView` 传 `isActive` / `isLiveViewOwning` / `onWaitLiveViewStopped`；`CameraControlView` 方案 A 挂载 `LiveViewCard` |
| **W3-A：工程登记与 Hosted Test 改造** | `codex` (`auto/deepseek-v4.1-flash`) | `LumixGeo.xcodeproj/project.pbxproj` | 登记全部新增 Swift 文件；将 `LumixGeoTests` 升级为 Hosted Unit Test（补 `TEST_HOST`、`BUNDLE_LOADER`、`PBXTargetDependency` 并清理测试 target 重复编译的 App 源文件） |
| **W3 Review & 验证** | `codex` (`auto/minimax-m4`) + 主代理 | 全量只读审查 + 本地校验 | `minimax-m4` 最终全量代码审查；主代理执行全部 Swift 文件 `swiftc -parse` 与 Linux 纯 Foundation `LumixLiveViewTests` 编译运行 |

### 4.2 跨轨道冻结接口契约（并行施工必须严格遵守）

1. **`LumixLiveViewModels.swift`（W1-B 定义，W1-D / W1-F / W1-G / W2 共同引用）**：
   - `enum LiveViewFeature { static let defaultsKey = "lumix.liveView.enabled"; static var isEnabled: Bool { get set } }`（默认 `false`）
   - `enum LiveViewCameraCommand: String, Sendable, Equatable { case recmode, playmode }`
   - `enum LiveViewAuthHeaderStyle: String, Sendable, Equatable { case quoted, unquoted }`
   - `struct LiveViewSessionSnapshot: Sendable, Equatable { let baseURL: URL; let authToken: String; let authHeaderStyle: LiveViewAuthHeaderStyle; let pinnedFingerprint: Data; let sessionGeneration: UInt64; let streamID: UUID }`
   - `enum LiveViewFailureReason: Equatable, Sendable { case certificateMismatch; case authenticationExpired; case cameraOccupied; case timeout(String); case transportError(String); case cameraRejected(code: Int, message: String); case unknown(String); var displayMessage: String }`
   - `enum LiveViewStreamState: Equatable, Sendable { case idle, waitingWiFi, blockedByAlbumTransfer, startingStream, requestingPort, receiving, stalled, stopping, failed(LiveViewFailureReason); var ownsCameraSession: Bool }`
   - `enum LiveViewFrameOrientation: Int, Sendable, Equatable { case up = 0, right = 90, down = 180, left = 270 }`
   - `struct LiveViewFrame: Sendable { let streamID: UUID; let jpegData: Data; let pts: UInt32; let orientation: LiveViewFrameOrientation; let rawRotate: UInt8?; let receivedAt: Date }`
   - `struct LiveViewResponseHeader: Decodable, Sendable, Equatable`（`responseCode: Int`, `messages: [String]?`）
   - `struct LiveViewStartStreamRequest: Encodable, Sendable`（`udpPortNumber: Int`, JSON key `"UDPPortNumber"`）
   - `struct LiveViewResultData: Decodable, Sendable, Equatable`（`result: Int?`）
   - `struct LiveViewStartStreamResponse: Decodable, Sendable`（`header: LiveViewResponseHeader?`, `data: LiveViewResultData?`, `var resultCode: Int`）
   - `struct LiveViewStopStreamResponse: Decodable, Sendable`（同上）
   - `struct LiveViewPortData: Decodable, Sendable, Equatable`（`lvPort: Int?`, `result: Int?`）
   - `struct LiveViewPortResponse: Decodable, Sendable`（`header: LiveViewResponseHeader?`, `data: LiveViewPortData?`, `var validPort: UInt16?`）
   - `struct LiveViewCommandResponse: Decodable, Sendable`（`header: LiveViewResponseHeader?`, `var isSuccess: Bool`）
   - `struct LiveViewPortAllocator: Sendable`（`mutating func nextPort() -> UInt16`，`1234...2048` 首次返回 `1235`）
2. **`LumixLiveViewParser.swift`（W1-B 定义）**：
   - `enum LumixLiveViewPinVerifier { static func sha256Fingerprint(of derData: Data) -> Data; static func matches(leafCertificateDER: Data, expectedFingerprint: Data) -> Bool }`
   - `struct LumixLiveViewPacketHeader: Sendable, Equatable`
   - `struct LumixLiveViewReassembler: Sendable`（`init(streamID: UUID = UUID())`, `mutating func reset(streamID: UUID)`, `mutating func ingest(_ datagram: Data, receivedAt: Date = Date()) -> LiveViewFrame?`）
3. **`CameraHTTPSClient.swift`（W1-D 暴露给 W2-A / W1-G）**：
   - `func makeLiveViewSnapshot(sessionGeneration: UInt64, streamID: UUID) -> LiveViewSessionSnapshot?`
   - `func sendLiveViewCommand(_ command: LiveViewCameraCommand, snapshot: LiveViewSessionSnapshot, timeout: TimeInterval = 5, mutatesLiveAuthState: Bool = true) async throws -> LiveViewCommandResponse`
   - `func startLiveView(udpPort: UInt16, snapshot: LiveViewSessionSnapshot, timeout: TimeInterval = 10) async throws -> LiveViewStartStreamResponse`
   - `func fetchLiveViewPort(snapshot: LiveViewSessionSnapshot, timeout: TimeInterval = 5) async throws -> UInt16`
   - `func stopLiveView(snapshot: LiveViewSessionSnapshot, timeout: TimeInterval = 2) async throws -> LiveViewStopStreamResponse`
4. **`CameraLiveViewTransport.swift` & `LiveViewFrameSink.swift`（W1-F 暴露给 W2-A / W2-B）**：
   - `enum LiveViewTransportEvent: Sendable { case connected; case stalled; case silenceTimeout; case failed(LiveViewFailureReason) }`
   - `protocol LiveViewTransport: AnyObject, Sendable { func start(localPort: UInt16, remoteHost: String, remotePort: UInt16, expectedCertificateFingerprint: Data, onPacket: @escaping @Sendable (Data) -> Void, onEvent: @escaping @Sendable (LiveViewTransportEvent) -> Void) async throws; func stop() async; func setSilenceTimerPaused(_ paused: Bool) }`
   - `@MainActor protocol LiveViewFrameSink: AnyObject { func enqueue(_ frame: LiveViewFrame); func reset(for streamID: UUID) }`
   - `@MainActor final class CALayerLiveViewFrameSink: LiveViewFrameSink` + `struct LiveViewCanvasView: UIViewRepresentable { let sink: CALayerLiveViewFrameSink }`
5. **`CameraAlbumService.swift`（W1-E 暴露给 W2-A / W2-C）**：
   - `enum PrefetchPauseReason: Hashable, Sendable { case preview, liveView }`
   - `@Published private(set) var isCameraTransferBusy: Bool`
   - `func beginPrefetchPause(_ reason: PrefetchPauseReason)` / `func endPrefetchPause(_ reason: PrefetchPauseReason)`
6. **`CameraLiveViewService.swift`（W2-A 暴露给 W2-B / W2-C）**：
   - `@Published private(set) var state: LiveViewStreamState = .idle`
   - `@Published private(set) var diagnosticsSummary: String = ""`
   - `let frameSink: CALayerLiveViewFrameSink`
   - `var ownsCameraSession: Bool { state.ownsCameraSession }`
   - `var onOwnershipChanged: ((Bool) -> Void)?`
   - `func setDesiredRunning(_ desired: Bool)`
   - `func retry()`
   - `func stopForUserDisconnect() async`
   - `func waitUntilStoppedIfNeeded() async`
   - `func handleImmediateLinkDrop()`（断链时同步关 UDP、复位状态，不阻塞 2 秒）

---

## 五、Phase 0 实测后的按需增强项（明确后置）

以下增强仅在 Phase 0 / Phase 5 DC-S9 真机实测确认存在实际痛点时再补入，不阻塞 v1：

1. 若 `NWConnection` DTLS 1.2 不兼容相机套件/证书：评估自备 DTLS 栈或 BSD socket 兜底方案；
2. 若机身菜单/模式拨盘停帧频发且用户不愿点重试：在 `stalled` 超时后加限次软重启；
3. 若快速来回切 Tab 导致机身模式切换卡顿：再引入可被相册抢占打断的 `playmode` debounce；
4. 若相册与监看之间需支持复杂多设备码 10 自动重试或 `liveviewsize` 动态降档：按 Phase 0 实测数据补齐；
5. 若 Phase 0 确认 `Q0` 遥测字段足够稳定：按需喂入控制页 `telemetryCard`。

---

## 六、验收标准

1. **本地与 CI**：
   - 全部新增/修改 `.swift` 文件通过 `swiftc -parse`；
   - `LumixLiveViewTests.swift` 纯 Foundation 测试在 Linux 容器直接编译运行全绿；
   - `macos-26` CI：`test.yml`（`LumixGeoTests` Hosted Test 含既有 `LumixCodecTests` 与新增测试）与 `build-ipa.yml`（普通包 + `enable_liveview_probe=true` 探针包）全绿；
2. **核心行为**：
   - 启动严格按 `stop-stream → camcmd recmode → start-stream → get-lvport` 串行执行，正常退出发 `stop-stream` + `camcmd playmode`；断链路径同步关 UDP 不盲等 2 秒；
   - Pin 不匹配显式映射为 `.certificateMismatch`（不被 `-999` 吞掉、不自动重连）；旧快照迟到 401 走 compare-and-clear 绝不清空新 token；
   - 高频视频帧直写 `CALayerLiveViewFrameSink`，`GeoSyncCoordinator.objectWillChange` 触发次数为 0；
   - BLE 抖动恢复后自动恢复 `markInAppWiFiConnected` 不触发 15 分钟让出；
   - 切到相册 Tab 时 `CameraAlbumView` 响应 `isLiveViewOwning: true → false` 并等待停流完成后正常加载；控制页建链不触发后台相册 Tab 抢加载；
3. **DC-S9 真机验证与沉淀**：
   - 用 `LumixGeo-<tag>-probe.ipa` 完成 §2.2 全部实测项，并将结论按「【实测】DC-S9 FW x.xx」写回 `references/lumix-lab/findings.md` §10.9，全部验收通过后再将 `LiveViewFeature.isEnabled` 默认值切为开启。
