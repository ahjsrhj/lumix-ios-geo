# Lumix Geo

面向 Panasonic LUMIX S9 的隐私优先 iOS BLE GPS 同步应用。目标是在相机未连接时完全关闭定位，仅在相机开机并建立 BLE 连接后同步坐标。

## 当前状态

Phase 0–2 源码已落地：

- LUMIX BLE 握手、16 字节 GPS 报文与 10 字节实验性对时报文的编解码。
- `AccessorySetupKit` 系统配件配对与移除。
- `CBCentralManager` 状态恢复、断连后重新挂起连接、串行 GATT 队列。
- 按需启停的后台定位、写入节流、5 分钟缓存坐标补发。
- 连接态/GPS 状态面板、200 条本地诊断日志、精度档位、可选对时与通知。

当前开发环境为 Linux，没有 Xcode，因此**尚未完成 iOS 编译和 S9 真机验收**。已完成的是 Swift 语法解析、协议单元测试、工程/Info.plist/Scheme 解析。真机验收项见 [`plan.md`](plan.md)，不要把静态验证结果当作实机结论。

## 环境

- macOS + Xcode 16 或更高版本
- iOS 18.0+
- 真机 iPhone（`AccessorySetupKit` 与完整 BLE 流程不能在模拟器验证）
- 真机调试需要 Apple Developer 账号与签名配置

## 本地运行

```sh
open LumixGeo.xcodeproj
```

在 Xcode 的 `Signing & Capabilities` 中选择自己的 Team，并按需修改 `PRODUCT_BUNDLE_IDENTIFIER`。首次运行：

1. 授予定位权限，并在系统设置中确认改为“始终允许”。
2. 打开 S9 电源，确认其未连接官方 LUMIX Lab。
3. 点击“添加 LUMIX 相机”，通过系统配件卡片完成配对。
4. 日常直接切回桌面，不要在多任务界面手动上滑强杀 App。

运行协议单元测试：

```sh
xcodebuild test \
  -project LumixGeo.xcodeproj \
  -scheme LumixGeo \
  -destination 'platform=iOS Simulator,name=iPhone 16'
```

实际模拟器名称按本机 Xcode 调整。

## GitHub Actions 打包

工作流位于 `.github/workflows/build-ipa.yml`，触发方式：

```sh
git tag v0.3.3
git push origin v0.3.3
```

构建任务会：

1. 在 `macos-15` runner 上执行无签名 Release Archive。
2. 将 `.app` 打包成 `Payload/*.ipa`。
3. 上传 IPA 与 SHA-256 到 Actions Artifacts。
4. 为 tag 创建 GitHub Release，并附加 IPA 与校验文件。

该 IPA 是**无签名包**，适合验证构建产物，不能直接安装到未越狱的 iPhone。需要真机安装或 TestFlight 时，应补充 Apple 证书、Provisioning Profile 与签名密钥。

## 当前目录

```text
LumixGeo/
├── App/              # App/AppDelegate 入口与 Info.plist
├── Protocol/         # BLE 握手、GPS 与对时报文编解码
├── Services/         # ASK 配对、BLE、定位、协调器与通知
├── Storage/          # 相机设置、坐标缓存与诊断日志
├── UI/               # 主界面、配对引导与诊断页
├── Tests/            # 协议单元测试
└── Resources/        # Asset Catalog
```

协议与 iOS 后台机制资料见 [`plan.md`](plan.md) 和 [`references/`](references/)。
