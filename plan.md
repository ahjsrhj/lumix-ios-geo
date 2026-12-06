# lumix-ios-geo 实施计划（`plan.md`）

> **实施状态（2026-12-06）**：Phase 0–2 源码已落地并在 **iPhone + Panasonic LUMIX DC-S9（FW 2.01）** 上完成前台配对、异或握手、GPS 实时同步与实拍照片 EXIF 验证。下文中 `[x]` 表示已完成源码实现及对应阶段验证，`[ ]` 表示仍待真机长时间/后台场景确认。

## 1. 项目目标

开发一款极简、省电、隐私优先的原生 iOS 应用，面向 **Panasonic LUMIX S9**（及兼容 LUMIX Lab BLE 协议的机型），实现：

1. **标准 CoreBluetooth 稳定直连**：通过扫描 LUMIX 广播服务（`054AC620-...`）与松下厂商标识（`0x003A`）绑定相机，并持久化 4 字节稳定地址标识（`addressToken`）以兼容 S9 重启轮换 BLE 随机地址（RPA）。（注：已真机验证 `AccessorySetupKit` 与无 SMP Bonding 的 S9 不兼容，详见第 5 节。）
2. **无感后台自动重连**：日常无需手动打开 App；待机期间在 `bluetoothd` 硬件层挂起连接与带 Service UUID 过滤的低功耗广播监听（`scanForPeripherals(withServices: [054AC620-...], options: nil)`），S9 电源一拨开即自动认回随机地址并建链唤醒 App。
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
    │ 用户点击“添加 LUMIX 相机” -> CoreBluetooth 扫描并选中 LUMIX 相机
    │ 持久化 cameraPeripheralUUID + addressToken(4B) + clientUUID(16B)
    ▼
[待机等待 Idle / WaitingForCamera] ◀── GPS 彻底关闭 (stopUpdatingLocation)
    │ centralManager.connect(peripheral, options: nil)
    │ + scanForPeripherals(withServices: [054ac620-...], options: nil) (硬件过滤，应对 S9 RPA 轮换)
    │ App 可休眠、锁屏、甚至被系统 Jetsam 回收（willRestoreState 恢复扫描与连接）
    │
    │ ──► [用户打开 S9 电源] ──► iOS 后台唤醒 / 冷启 (didDiscover/addressToken -> didConnect)
    ▼
[连接握手 Handshaking]
    │ 1. discoverServices([1fe71b85-...]) -> discoverCharacteristics (38 个特征)
    │ 2. 开启 Notify (忽略无 CCCD 导致的属性不存在报错)
    │ 3. Read INITIAL_INFORM (4B key) -> 写加密 APP_UUID -> 写 APP_INFO -> 写加密 FRIENDLY_NAME
    │ 4. 相机主动推送 GPS_ACTION_NOTIFICATION = 0x01（若 1 秒未收到再兜底写 GPS_ACTION_START_CMD([0x01])）
    ▼
[定位同步中 SyncingGPS]            ◀── 主线程启动 startUpdatingLocation() + 5s/25s 心跳保活
    │ 收到 GPS_ACTION_NOTIFICATION:
    │   - 0x01: 确保 GPS 开启
    │   - 0x02: 停止 GPS（保留蓝牙连接）
    │   - 0x03: 立即补发当前/最新坐标
    │ 每次 didUpdateLocations / 周期心跳:
    │   - 先校验 peripheral.state == .connected（否则强停 GPS 防泄漏）
    │   - 编码 16 字节 LE 包按特征真实属性（S9 为 WriteWithResponse）写入 GPS_INFORMATION (565b4253-...)
    │
    │ ──► [用户关闭 S9 电源 / 蓝牙超时断连] ──► didDisconnectPeripheral
    ▼
[断开清理 Disconnected]
    │ 1. 立即 stopUpdatingLocation() + 停止心跳（秒级释放 GPS，蓝标消失）
    │ 2. 立即重新挂起 connect + 低功耗服务过滤监听 -> 回到 [待机等待]
```

### 2.2 iOS 系统能力与 `Info.plist` 配置

- **最低部署目标**：iOS 18.0+（兼容 iOS 26 后台状态恢复）
- **Capabilities / `Info.plist`**：
  - `UIBackgroundModes`：`bluetooth-central`、`location`
  - `NSLocationAlwaysAndWhenInUseUsageDescription`
  - `NSLocationWhenInUseUsageDescription`
  - `NSBluetoothAlwaysUsageDescription`
  - *不配置 `NSAccessorySetupKitSupports`*：实测该键会接管蓝牙授权流程并使无 SMP Bonding 的 S9 无法在 CoreBluetooth 中建立连接。

---

## 3. 建议代码目录结构

```text
lumix-ios-geo/
├── plan.md
├── references/                        # 协议规范、JSON 清单、iOS 笔记与本地样本
└── LumixGeo/                          # Xcode / SwiftUI iOS 工程（已创建）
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

- [x] 新建 Xcode iOS 工程（SwiftUI，iOS 18+），配齐权限与后台模式。
- [x] 实现 `LumixHandshakeCodec` 与 `LumixGPSPacket`，编写单元测试校验：
  - `pad()` + `xorTransform()` 与 `LUMIX Lab` `C1768k2.d/e` 字节输出完全一致。
  - `GPS_INFORMATION` 16 字节小端序报文（GPS Epoch、Lat/Lon `* 1e7`、Alt、`0x41 0x00`）完全一致。
- [x] 实现标准 CoreBluetooth 扫描绑定、GATT 读写串行队列与基于特征真实属性的写入选择（`preferredWriteType(for:preferWithResponse: true)`）。
- [x] **真机 S9（FW 2.01）前台关键验证项**（已回写到 `references/lumix-lab/ble-gps-protocol.md`）：
  1. 首次直连无需 BLE SMP 绑定，连接后发现 `1fe71b85-...` 下 38 个特征，完成 `INITIAL_INFORM -> APP_UUID -> APP_INFO -> FRIENDLY_NAME` 握手即可就绪。
  2. Notify 特征无 CCCD（`0x2902`），但忽略 `setNotifyValue` 报错后 S9 仍会在握手完成后立刻主动发 `GPS_ACTION_NOTIFICATION = 0x01`。
  3. S9 的 `GPS_INFORMATION` / `GPS_ACTION_START_CMD` / `TIME_INFORMATION` 真实属性仅为 `Write`（无 `WriteWithoutResponse`），以 `.withResponse` 写入约 60 ms 确认，相机 GPS 图标点亮，实拍照片 EXIF 成功写入经纬度。
- [ ] **真机 S9 遗留细节**：核对实拍照片 EXIF `GPSTimeStamp` 是否需要 18 秒 GPS 闰秒补偿。

### Phase 1：无感后台重连 + 按需零耗电 GPS（P1，核心体验）
**目标**：跑通“平时零定位耗电 → 退后台/锁屏 → S9 开机自动连上写坐标 → S9 关机秒停定位”。

- [x] 放弃不兼容的 `AccessorySetupKit`，改为标准 CoreBluetooth 扫描绑定 + `addressToken` 持久化（应对 S9 重启轮换随机地址）。
- [x] 实现 CoreBluetooth 状态保存与恢复：
  - `AppDelegate` 的 `didFinishLaunchingWithOptions` 中**同步**重建 `CBCentralManager(restoreIdentifier:)`。
  - 实现 `willRestoreState`，无缝接管被系统恢复的已连接/待连接外设及后台广播监听（`CBCentralManagerRestoredStateScanServicesKey`），并将所有 BLE 调用延迟到 `.poweredOn` 后执行。
  - 待机期仅挂起 `centralManager.connect(peripheral, options: nil)` + 单一广播 UUID 过滤扫描（`054AC620-...`, `options: nil`），完全交给 `bluetoothd` 硬件层过滤，不唤醒 App CPU。
- [x] 实现 `OnDemandLocationService`：
  - 严格在主线程创建与启停 `CLLocationManager`，并用两步权限请求（`使用期间` → 自动弹 `始终允许`）降低用户配置门槛（已真机验证 2 秒完成授权）。
  - 仅在 `GeoSyncCoordinator` 进入 `SyncingGPS` 时调用 `startUpdatingLocation()`（高精度 `Best / 5m`，均衡 `NearestTenMeters / 15m`，写入节流最小间隔 2 秒）+ 5 秒/25 秒心跳保活。
  - 连上瞬间若存在 5 分钟内且精度 `<= 100m` 的缓存坐标，先立即写入一次缓解冷启动首张照片丢定位问题。
  - `didDisconnectPeripheral` / `GPS_ACTION_NOTIFICATION == 0x02` / 异常校验失败时立即调用 `stopUpdatingLocation()`。
- [ ] **真机后台与功耗验收**：
  1. **待机零定位测试**：关闭 S9，退回桌面锁屏观察 1 小时，确认状态栏无定位蓝标、日志无任何 `didUpdateLocations`、iOS 电池统计无定位耗电。
  2. **挂起唤醒测试**：App 退后台并锁屏 30 分钟后打开 S9 电源，确认无需碰手机，几秒内 S9 屏幕 GPS 图标亮起，日志记录 `didConnect -> startUpdatingLocation -> writeGPS`。
  3. **冷启恢复测试**：通过大量打开其他重负载 App 触发 iOS Jetsam 回收本 App（注意不是手动上滑强杀），再打开 S9，确认 `willRestoreState` 成功冷启 App 并恢复定位写入。
  4. **关机停定位测试**：拨关 S9 电源，确认 2~6 秒内触发 `didDisconnectPeripheral`、立即 `stopUpdatingLocation()`、蓝标消失，再开机可再次秒连。

### Phase 2：体验打磨与可选增强（P2）
- [x] **简洁状态面板与诊断日志**：展示连接态、上次写入时间/精度/坐标、GPS 开关状态、近 200 条带时间戳的状态迁移日志（支持一键导出排查）。
- [x] **可选省电档位**：提供“高精度（Best / 5m）”与“均衡省电（NearestTenMeters / 15m 过滤）”切换。
- [x] **可选相机自动对时**：源码已实现，默认关闭；使用 UTC 年月日时分秒、原始时区偏移（不含 DST）和独立夏令时标志。`TIME_INFORMATION` 仍属实验性功能，需 S9 实机确认字节序。
- [x] **可选静默状态通知**：可选开关，相机连上并首次写入有效坐标后发一条轻量通知，不用看相机屏幕也知道定位已生效。

---

## 5. 关键风险与应对策略

| 风险项 | 原因 | 应对策略 |
| --- | --- | --- |
| **用户手动划掉 App 导致无法唤醒** | iOS 安全铁律：Force Quit 会禁用 CoreBluetooth 状态恢复 | UI 引导提示“日常切回桌面即可，不要上滑强杀”；无第三方绕过手段 |
| **定位权限只给了“使用期间”** | 蓝牙后台唤醒时无法冷启 `startUpdatingLocation()` | 在 `PairingView` 明确分步引导授予「始终允许」，并在主界面醒目提示权限缺失 |
| **与官方 LUMIX Lab 抢占蓝牙** | S9 同一时间仅维持一个 BLE 主控连接 | 使用前关闭官方 LUMIX Lab 后台自动连接，或单独在 S9 蓝牙菜单中管理配对设备 |
| **首次配对 / `AccessorySetupKit` 兼容性** | DC-S9 不支持 BLE SMP Bonding 且重启轮换 RPA，`AccessorySetupKit` 实测无法建立 GATT 连接 | 采用标准 CoreBluetooth（与官方 LUMIX Lab 一致），持久化松下厂商数据中的 4 字节 `addressToken` 以在 RPA 轮换后自动认回相机 |
| **Android 与 iOS 写入类型差异** | Android `LUMIX Lab` 用 `setWriteType(1)`，但 S9 特征属性仅声明 `Write`（无 `WriteWithoutResponse`） | iOS 端按 `characteristic.properties` 动态选择并优先 `.withResponse`，避免 CoreBluetooth 静默丢包 |
| **开机 1~3 秒冷定位导致首张照片缺坐标** | 待机期间 GPS 完全关闭 | 连上瞬间先发新鲜缓存坐标兜底，精确 GPS 锁定后立即覆写 |
| **后台位置回调卡死泄漏耗电** | 极端断连异常或状态机错乱 | 在 `didDisconnect`、`centralManagerDidUpdateState != .poweredOn`、`didUpdateLocations` 三处同时设置强制停 GPS 护栏 |

---

## 6. 当前验证状态

### 已在 Linux 环境完成

- 全部 Swift 源码通过 `swiftc -frontend -parse` 语法解析。
- 协议测试 11/11 通过：握手 pad/XOR、APP_INFO、GPS 报文编解码、GPS Epoch、海拔、非法数值、Data 切片索引、时间报文与时区夏令时偏移。
- `Info.plist` 与 Xcode Scheme 通过 XML/plist 解析，Xcode 工程文件可被解析。
- `git diff --check` 通过。

### 待 macOS + Xcode 完成

```sh
xcodebuild -list -project LumixGeo.xcodeproj

xcodebuild build \
  -project LumixGeo.xcodeproj \
  -scheme LumixGeo \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO

xcodebuild test \
  -project LumixGeo.xcodeproj \
  -scheme LumixGeo \
  -destination 'platform=iOS Simulator,name=iPhone 16'
```

重点检查 `AccessorySetupKit` SDK 签名、Swift 并发隔离警告，以及真实编译错误。

### 已在 DC-S9（FW 2.01）真机完成

- [x] 两步定位权限弹窗（`使用期间` → 自动升级 `始终允许`）。
- [x] 标准 CoreBluetooth 发现 S9、建立连接、发现 `1fe71b85-...` 下 38 个特征并完成 4 步异或握手。
- [x] 实测确认 S9 主动发送 `GPS_ACTION_NOTIFICATION = 0x01`，且 `GPS_INFORMATION` / `GPS_ACTION_START_CMD` / `TIME_INFORMATION` 属性仅为 `Write`。
- [x] `.withResponse` 写入约 60 ms 确认，S9 GPS 图标点亮，实拍照片 EXIF 出现地理位置。

### 待 S9 真机继续完成

- [ ] 核对照片 EXIF `GPSTimeStamp` 是否需要 18 秒 GPS 闰秒补偿。
- [ ] 关机断连 2–6 秒内停止定位、状态栏蓝标消失。
- [ ] 后台锁屏唤醒、S9 重启切换 RPA 后自动重连、Jetsam 冷启状态恢复。
- [ ] 待机 1 小时零定位蓝标、零定位回调、无异常定位耗电。
- [ ] `TIME_INFORMATION` 年份/时区偏移/夏令时字节序。
