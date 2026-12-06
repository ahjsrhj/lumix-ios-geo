# iOS 18 / iOS 26 后台 BLE 自动重连与按需 GPS 机制笔记

本文档记录在 iOS 上实现 **“未连接相机时零 GPS 耗电，相机开机后自动唤醒连接并同步定位，关机立刻停定位”** 的系统级规则与关键避坑点。

---

## 1. 为什么必须采用三件套组合

| 模块 | 职责 | 关键配置 |
| --- | --- | --- |
| **`AccessorySetupKit`** | 原生系统配件卡片配对；授予 iOS 26 下 CoreBluetooth 后台冷启/状态恢复资格 | `NSAccessorySetupKitSupports = ["Bluetooth"]`<br>`NSAccessorySetupBluetoothServices = ["054ac620-3214-11e6-ac0d-0002a5d5c51b"]` |
| **`CoreBluetooth`** | 由系统守护进程 `bluetoothd` 托管永不超时的挂起连接，在 S9 开机广播时自动建链并后台唤醒/冷启 App | `UIBackgroundModes`: `bluetooth-central`<br>`CBCentralManagerOptionRestoreIdentifierKey` |
| **`CoreLocation`** | **仅在 S9 已连接期间** 在后台启动定位，将坐标写入 `GPS_INFORMATION`；S9 断连即停止 | `UIBackgroundModes`: `location`<br>权限必须为 **`.authorizedAlways`**<br>`allowsBackgroundLocationUpdates = true` |

---

## 2. 实现“零空转定位耗电”的核心原则

1. **禁止用持续定位给 App 保活**
   - 不少同类 App（例如 LumiGeo）为了省去 CoreBluetooth 状态恢复的复杂度，或为了兼容“使用期间”定位权限，在未连接相机时也保持 `CLLocationManager` 运行，导致待机耗电增加且状态栏常驻定位图标。
   - 本项目的铁律：**待机（未连相机）状态下 `CLLocationManager` 必须处于完全停止状态**，把等待相机开机的任务 100% 交给 `bluetoothd` 的挂起连接（`centralManager.connect(peripheral, options: nil)`）。
2. **挂起式 `connect()` 永不超时**
   - 不要在后台持续 `scanForPeripherals`（后台扫描会被严重节流且更耗电）。
   - 首次通过 `AccessorySetupKit` 拿到 S9 的 `CBPeripheral.identifier` 后持久化存储。每次断连（`didDisconnectPeripheral`）或 App 启动且蓝牙 `.poweredOn` 时，通过 `retrievePeripherals(withIdentifiers:)` 取回外设并立刻调用 `centralManager.connect(peripheral, options: nil)`。
   - 只要这个 pending connect 挂在 `bluetoothd` 里，即便 App 被系统挂起或因内存压力回收（Jetsam），S9 一开机广播，iOS 就会自动建链并回调 `willRestoreState` → `didConnect`。
3. **后台冷启动定位必须拥有 `.authorizedAlways` 权限**
   - `CLBackgroundActivitySession`（iOS 17+）虽然支持“使用期间”权限，但必须在 App **前台**启动，无法在蓝牙后台唤醒时从零开启。
   - 因此必须引导用户将定位权限设为 **「始终」**，并开启 `allowsBackgroundLocationUpdates = true`、`pausesLocationUpdatesAutomatically = false`（仅连接期间），这样在 `didConnect` 后台回调里调用 `startUpdatingLocation()` 才能立即生效并持续收到坐标更新。

---

## 3. 工程避坑清单

1. **主线程 RunLoop 陷阱（极高发 Bug）**
   - `CLLocationManager` 必须在 **主线程** 初始化，并且 `startUpdatingLocation()` / `stopUpdatingLocation()` 必须切回 `DispatchQueue.main` 调用。如果在 CoreBluetooth 的私有后台队列里直接创建或启动 `CLLocationManager`，会导致代理回调静默失效。
2. **启动顺序与 `willRestoreState` 同步初始化**
   - App 被系统后台冷启时，必须在 `application(_:didFinishLaunchingWithOptions:)`（或 SwiftUI `@main` 初始化早期）**同步**使用同一个 `CBCentralManagerOptionRestoreIdentifierKey` 重建 `CBCentralManager`，否则会丢掉 `willRestoreState` 恢复的已连接外设。
3. **防 GPS 泄漏的双重保险**
   - 正常路径：`didDisconnectPeripheral` 回调里第一时间执行 `stopUpdatingLocation()`，随后立刻重新发起 `connect(peripheral)`。
   - 兜底路径：每次 `didUpdateLocations` 触发时都检查 `activePeripheral?.state == .connected`，若非已连接状态则立刻 `stopUpdatingLocation()`。
4. **开机首张照片冷定位优化**
   - 平时 GPS 完全关闭，相机开机瞬间定位模块冷启动通常需要 1~3 秒。
   - 优化策略：`didConnect` 完成握手后，若 `locationManager.location` 存在且时间戳在 5 分钟内、水平精度可接受（如 `<= 100m`），可先立即写入一次缓存坐标给相机兜底；1~3 秒后精准 GPS 锁定立刻覆盖刷新。
5. **iOS 平台不可绕过的系统边界**
   - **手动强杀限制**：用户如果在多任务界面亲手上滑划掉 App，iOS 会禁用 CoreBluetooth 状态恢复，直到下次手动打开 App。日常应“打开过一次后直接切回桌面”，不要手动划掉。
   - **蓝牙开关差异**：控制中心关闭蓝牙与系统设置关闭蓝牙在状态回调上表现不同，需在 `centralManagerDidUpdateState` 回到 `.poweredOn` 时自动补挂 `connect(peripheral)`。
   - **蓝色定位指示标**：S9 连上且后台开启 GPS 期间，iPhone 状态栏/灵动岛会出现蓝色定位指示标（iOS 隐私强制机制）；S9 关机断连约 2~6 秒后自动消失。
   - **与官方 LUMIX Lab 互斥**：S9 同一时间仅维持一个 BLE 中心连接，日常使用本 App 时避免同时开启官方 LUMIX Lab 的后台自动连接。
