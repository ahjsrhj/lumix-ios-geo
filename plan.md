# lumix-ios-geo 实施计划（`plan.md`）

## 1. 项目目标

开发一款极简、省电、隐私优先的原生 iOS 应用，面向 **Panasonic LUMIX S9**（及兼容 LUMIX Lab BLE 协议的机型），实现：

1. **原生配件绑定**：使用 iOS `AccessorySetupKit` 完成 S9 蓝牙绑定，纳入系统级配件管理。
2. **无感后台自动重连**：日常无需手动打开 App；S9 电源一拨开，iPhone 通过系统底层蓝牙守护进程自动建链并后台唤醒 App。
3. **严格按需开关 GPS（核心差异化目标）**：
   - **相机未连接 / 关机时**：完全关闭 `CLLocationManager`，**零 GPS 请求、无蓝标常驻、零定位耗电**（解决类似 LumiGeo 未连相机仍持续请求定位耗电的问题）。
   - **相机开机连上时**：仅在蓝牙已连接且相机处于定位接收态时在后台启动定位，实时将坐标写入相机，照片直出带精确 EXIF 地理信息。
   - **相机关机断连时**：第一时间停止定位，并立即重新挂起蓝牙等待连接。
4. **纯本地、零冗余**：不依赖 Wi-Fi 切换，不上传任何位置数据，零第三方 SDK。

---

## 2. 技术路线与核心架构

详细协议与 iOS 机制依据见：
- BLE 握手与 GPS 报文规范：[`references/lumix-lab/ble-gps-protocol.md`](references/lumix-lab/ble-gps-protocol.md)
- 机器可读 UUID 清单：[`references/lumix-lab/ble-gps-catalog.json`](references/lumix-lab/ble-gps-catalog.json)
- iOS 后台蓝牙与定位机制笔记：[`references/ios-background-ble-location-notes.md`](references/ios-background-ble-location-notes.md)

### 2.1 状态机闭环

```text
[未绑定 Unpaired]
    │ 用户点击“添加 LUMIX 相机” -> ASAccessorySession 系统弹窗完成绑定
    │ 持久化 cameraPeripheralUUID + clientUUID(16B)
    ▼
[待机等待 Idle / PendingConnect]   ◀── GPS 彻底关闭 (stopUpdatingLocation)
    │ centralManager.connect(peripheral, options: nil)  (永不超时，由 bluetoothd 托管)
    │ App 可休眠、锁屏、甚至被系统 Jetsam 回收
    │
    │ ──► [用户打开 S9 电源] ──► iOS 后台唤醒 / 冷启 (willRestoreState -> didConnect)
    ▼
[连接握手 Handshaking]
    │ 1. discoverServices([054ac620-...]) -> discoverCharacteristics
    │ 2. 开启 Notify (GPS_ACTION_NOTIFICATION 等)
    │ 3. Read INITIAL_INFORM (4B key) -> 写加密 APP_UUID -> 写 APP_INFO -> 写加密 FRIENDLY_NAME
    │ 4. 若相机未主动发 0x01，按策略写 GPS_ACTION_START_CMD([0x01])
    ▼
[定位同步中 SyncingGPS]            ◀── 主线程启动 startUpdatingLocation()
    │ 收到 GPS_ACTION_NOTIFICATION:
    │   - 0x01: 确保 GPS 开启
    │   - 0x02: 停止 GPS（保留蓝牙连接）
    │   - 0x03: 立即补发当前/最新坐标
    │ 每次 didUpdateLocations:
    │   - 先校验 peripheral.state == .connected（否则强停 GPS 防泄漏）
    │   - 编码 16 字节 LE 包写入 GPS_INFORMATION (565b4253-...)
    │
    │ ──► [用户关闭 S9 电源 / 蓝牙超时断连] ──► didDisconnectPeripheral
    ▼
[断开清理 Disconnected]
    │ 1. 立即 stopUpdatingLocation()（秒级释放 GPS，蓝标消失）
    │ 2. 立即重新挂起 centralManager.connect(peripheral) -> 回到 [待机等待]
```

### 2.2 iOS 系统能力与 `Info.plist` 配置

- **最低部署目标**：iOS 18.0+（完整支持 `AccessorySetupKit`；兼容 iOS 26 后台状态恢复新规）
- **Capabilities / `Info.plist`**：
  - `UIBackgroundModes`：`bluetooth-central`、`location`
  - `NSAccessorySetupKitSupports`：`["Bluetooth"]`
  - `NSAccessorySetupBluetoothServices`：`["054ac620-3214-11e6-ac0d-0002a5d5c51b"]`
  - `NSLocationAlwaysAndWhenInUseUsageDescription`
  - `NSLocationWhenInUseUsageDescription`
  - `NSBluetoothAlwaysUsageDescription`

---

## 3. 建议代码目录结构

```text
lumix-ios-geo/
├── plan.md
├── references/                        # 协议规范、JSON 清单、iOS 笔记与本地样本
└── LumixGeo/                          # Xcode / SwiftUI iOS 工程（后续创建）
    ├── App/
    │   ├── LumixGeoApp.swift          # App 入口 & AppDelegate（同步初始化 BLE 恢复管理器）
    │   └── Info.plist
    ├── Protocol/
    │   ├── LumixBLEUUIDs.swift        # 主服务与所有 GATT Characteristic UUID 常量
    │   ├── LumixHandshakeCodec.swift  # pad()、4字节块反转 XOR 变换、32B APP_INFO 编码
    │   ├── LumixGPSPacket.swift       # 16 字节 GPS_INFORMATION 编解码（含单元测试）
    │   └── LumixTimePacket.swift      # (P2) 10 字节 TIME_INFORMATION 编码
    ├── Services/
    │   ├── AccessoryPairingService.swift  # AccessorySetupKit 配对与已授权配件读取
    │   ├── LumixBLEManager.swift          # CoreBluetooth 状态恢复、挂起重连、串行 GATT 队列
    │   ├── OnDemandLocationService.swift  # 主线程 CoreLocation、按需启停、防泄漏校验、缓存兜底
    │   └── GeoSyncCoordinator.swift       # 总协调器：串联 BLE 状态机、握手、GPS 写入与日志
    ├── Storage/
    │   ├── CameraStore.swift          # 持久化相机 UUID、clientUUID、型号/序列号与同步开关
    │   └── EventLogStore.swift        # 环形本地诊断日志（方便排查后台唤醒与断连耗电）
    ├── UI/
    │   ├── ContentView.swift          # 主界面：当前连接态、GPS 启停状态、最近一次写入坐标与时间
    │   ├── PairingView.swift          # 权限引导（始终定位 + AccessorySetupKit 配对）
    │   └── DiagnosticsView.swift      # 实时日志、手动触发单次写入、EXIF/报文调试页
    └── Tests/
        └── LumixCodecTests.swift      # 握手 XOR 与 16 字节 GPS 报文单元测试
```

---

## 4. 分阶段开发与验证计划

### Phase 0：协议编解码 + 真机前台最小闭环（P0，最优先验证）
**目标**：不追求后台，先在真机前台验证“连上 S9 → 拍一张照 → 照片 EXIF 出现正确经纬度”。

- [ ] 新建 Xcode iOS 工程（SwiftUI，iOS 18+），配齐权限与后台模式。
- [ ] 实现 `LumixHandshakeCodec` 与 `LumixGPSPacket`，编写单元测试校验：
  - `pad()` + `xorTransform()` 与 `LUMIX Lab` `C1768k2.d/e` 字节输出完全一致。
  - `GPS_INFORMATION` 16 字节小端序报文（GPS Epoch、Lat/Lon `* 1e7`、Alt、`0x41 0x00`）完全一致。
- [ ] 实现基础 BLE 扫描/配对与 GATT 读写串行队列（逐条执行 Read/Write，避免并发丢包）。
- [ ] **真机 S9 关键验证项**（实测记录回写到 `references/lumix-lab/ble-gps-protocol.md`）：
  1. 首次配对是否需要相机屏幕点击确认，配对后重连是否还必须重走 `INITIAL_INFORM -> APP_UUID -> APP_INFO -> FRIENDLY_NAME` 全链。
  2. 开启 Notify 后，S9 开机是否会自动发 `GPS_ACTION_NOTIFICATION = 0x01`，还是需要 App 主动写 `GPS_ACTION_START_CMD = [0x01]`。
  3. 写入 `GPS_INFORMATION` 后，S9 屏幕上的 GPS 图标是否亮起；实拍照片导入手机/电脑后，检查 EXIF 的经纬度、海拔、GPS 时间戳是否准确（确认是否需要 18s 闰秒补偿）。

### Phase 1：AccessorySetupKit + 无感后台重连 + 按需零耗电 GPS（P1，核心体验）
**目标**：跑通“平时零定位耗电 → 退后台/锁屏 → S9 开机自动连上写坐标 → S9 关机秒停定位”。

- [ ] 接入 `AccessorySetupKit`（`ASAccessorySession` + `ASDiscoveryDescriptor` 过滤 `054ac620-...`），替换原始扫描配对流程。
- [ ] 实现 CoreBluetooth 状态保存与恢复：
  - `AppDelegate` 的 `didFinishLaunchingWithOptions` 中**同步**重建 `CBCentralManager(restoreIdentifier:)`。
  - 实现 `willRestoreState`，无缝接管被系统恢复的已连接/待连接外设与代理。
  - 断连、蓝牙重新开启、启动就绪时统一只挂 `centralManager.connect(peripheral, options: nil)`，不做后台轮询扫描。
- [ ] 实现 `OnDemandLocationService`：
  - 严格在主线程创建与启停 `CLLocationManager`。
  - 仅在 `GeoSyncCoordinator` 进入 `SyncingGPS` 时调用 `startUpdatingLocation()`（默认 `desiredAccuracy = kCLLocationAccuracyBest` 或 `NearestTenMeters`，`distanceFilter = 10` 米，写入节流最小间隔 2 秒）。
  - 连上瞬间若存在 5 分钟内且精度 `<= 100m` 的缓存坐标，先立即写入一次缓解冷启动首张照片丢定位问题。
  - `didDisconnectPeripheral` / `GPS_ACTION_NOTIFICATION == 0x02` / 异常校验失败时立即调用 `stopUpdatingLocation()`。
- [ ] **真机后台与功耗验收**：
  1. **待机零定位测试**：关闭 S9，退回桌面锁屏观察 1 小时，确认状态栏无定位蓝标、日志无任何 `didUpdateLocations`、iOS 电池统计无定位耗电。
  2. **挂起唤醒测试**：App 退后台并锁屏 30 分钟后打开 S9 电源，确认无需碰手机，几秒内 S9 屏幕 GPS 图标亮起，日志记录 `didConnect -> startUpdatingLocation -> writeGPS`。
  3. **冷启恢复测试**：通过大量打开其他重负载 App 触发 iOS Jetsam 回收本 App（注意不是手动上滑强杀），再打开 S9，确认 `willRestoreState` 成功冷启 App 并恢复定位写入。
  4. **关机停定位测试**：拨关 S9 电源，确认 2~6 秒内触发 `didDisconnectPeripheral`、立即 `stopUpdatingLocation()`、蓝标消失，再开机可再次秒连。

### Phase 2：体验打磨与可选增强（P2）
- [ ] **简洁状态面板与诊断日志**：展示连接态、上次写入时间/精度/坐标、GPS 开关状态、近 200 条带时间戳的状态迁移日志（支持一键导出排查）。
- [ ] **可选省电档位**：提供“高精度（Best / 5m）”与“均衡省电（10m / 15m 过滤）”切换。
- [ ] **可选相机自动对时**：实机验证 `C0615v.b` 字节序后，支持每次连上 S9 自动通过 `TIME_INFORMATION` 校准相机时钟。
- [ ] **可选静默状态通知**：可选开关，相机连上并首次写入有效坐标后发一条轻量通知（或灵动岛提示），不用看相机屏幕也知道定位已生效。

---

## 5. 关键风险与应对策略

| 风险项 | 原因 | 应对策略 |
| --- | --- | --- |
| **用户手动划掉 App 导致无法唤醒** | iOS 安全铁律：Force Quit 会禁用 CoreBluetooth 状态恢复 | UI 引导提示“日常切回桌面即可，不要上滑强杀”；无第三方绕过手段 |
| **定位权限只给了“使用期间”** | 蓝牙后台唤醒时无法冷启 `startUpdatingLocation()` | 在 `PairingView` 明确分步引导授予「始终允许」，并在主界面醒目提示权限缺失 |
| **与官方 LUMIX Lab 抢占蓝牙** | S9 同一时间仅维持一个 BLE 主控连接 | 使用前关闭官方 LUMIX Lab 后台自动连接，或单独在 S9 蓝牙菜单中管理配对设备 |
| **首次配对需要 BLE Bonding / 相机弹窗** | 取决于 S9 固件是否强制加密链路绑定 | P0 阶段直接真机验证：确认是否需要进入 S9 的「配对新设备」界面完成系统级 BLE 绑定 |
| **开机 1~3 秒冷定位导致首张照片缺坐标** | 待机期间 GPS 完全关闭 | 连上瞬间先发新鲜缓存坐标兜底，精确 GPS 锁定后立即覆写 |
| **后台位置回调卡死泄漏耗电** | 极端断连异常或状态机错乱 | 在 `didDisconnect`、`centralManagerDidUpdateState != .poweredOn`、`didUpdateLocations` 三处同时设置强制停 GPS 护栏 |

---

## 6. 下一步行动

1. 确认你手头已有 **macOS + Xcode 16+（或支持 iOS 18/26 SDK 的 Xcode）** 以及 **Apple 开发者账号**（免费账号可真机调试 7 天重签，付费账号可长期自签/TestFlight）。
2. 进入 **Phase 0**：在 `lumix-ios-geo/` 下生成最小可编译的 SwiftUI + CoreBluetooth + CoreLocation 源码与单元测试，先在真机 S9 上跑通前台写入 EXIF 定位，再切入 Phase 1 的 `AccessorySetupKit` 与全后台零耗电状态恢复验证。
