# 参考材料索引（`references/`）

本目录集中保存用于开发 **LUMIX S9 iOS 无感后台 BLE 定位同步 App** 的协议逆向资料与 iOS 系统机制笔记。

> 说明：官方 APK 与 `decompiled/` 下的反编译产物已写入 `.gitignore`，仅用于本地协议研究，不提交至公开仓库。

## 目录内容

| 路径 | 内容说明 |
| --- | --- |
| [`lumix-lab/ble-gps-protocol.md`](lumix-lab/ble-gps-protocol.md) | 基于 LUMIX Lab 3.1.0 静态反编译整理的 BLE 服务/特征 UUID、身份握手、16 字节 GPS 报文格式与时钟同步报文规范 |
| [`lumix-lab/ble-gps-catalog.json`](lumix-lab/ble-gps-catalog.json) | 机器可读的 BLE UUID、命令码、字节布局清单（可直接对照编写 Swift 协议层与单元测试） |
| [`lumix-lab/protocol-catalog.json`](lumix-lab/protocol-catalog.json) | 来自 `fnos-lumix-sync` 的完整 LUMIX Lab 协议总览（含 BLE 与 HTTPS） |
| [`lumix-lab/findings.md`](lumix-lab/findings.md) | **反编译结论汇总**：断链检测机制（无 HTTP 轮询）、HTTPS 接口清单、401 处理、卡槽结论与变更记录 |
| [`lumix-lab/获取与分析状态.md`](lumix-lab/获取与分析状态.md) | LUMIX Lab 3.1.0 APK 样本哈希、签名与反编译复现信息 |
| [`lumix-lab/decompiled/`](lumix-lab/decompiled/) | **完整 jadx 反编译产物**（约 13495 个 `.java`，87 MB，本地研究用，已 gitignore）。分析前先确认此目录已有产物，勿重复反编译 |
| [`lumix-lab/decompiled-legacy/`](lumix-lab/decompiled-legacy/) | 早期另一版 jadx 抽取的 13 个关键类，命名规则不同，仅供对照（已 gitignore） |
| [`lumix-lab/Panasonic LUMIX Lab_3.1.0.apk`](lumix-lab/Panasonic%20LUMIX%20Lab_3.1.0.apk) | 官方 Android 样本（硬链接自 `fnos-lumix-sync`，不占额外空间，已 gitignore） |
| [`ios-background-ble-location-notes.md`](ios-background-ble-location-notes.md) | iOS 18 / iOS 26 `AccessorySetupKit` + `CoreBluetooth` 状态恢复 + `CoreLocation` 按需后台定位的设计要点与避坑记录 |

## 外部开源与生态参考

- **`TomaszBojanowski/gpxcam-t1000e`**：基于 Seeed SenseCAP T1000-E 实机验证 LUMIX Lab 协议（含 LUMIX S9 / S5II / GH7）的开源 BLE GPS 固件。
- **`tobiasbrummer/lux-lat-long-log`**：ESP32 开源 LUMIX BLE GPS 记录器（偏旧代 LUMIX Sync 协议，可作对照）。
- **Apple 官方文档**：
  - `AccessorySetupKit`（`ASAccessorySession`、`ASDiscoveryDescriptor`）
  - `CoreBluetooth` Background Processing & State Preservation and Restoration（TN3115）
  - `CoreLocation` Background Location Updates（`authorizedAlways`、`allowsBackgroundLocationUpdates`）
