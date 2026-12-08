# Lumix Geo

面向 Panasonic LUMIX S9 的隐私优先 iOS BLE GPS 同步应用。目标是在相机未连接时完全关闭定位，仅在相机开机并建立 BLE 连接后同步坐标。

## 当前状态

Phase 0–2 源码已落地，并按 [`docs/plans/v1.0-plan.md`](docs/plans/v1.0-plan.md) 推进 v1.0（底部 Dock · 蓝牙控制 · 无线相册）：

- LUMIX BLE 握手、16 字节 GPS 报文与 10 字节实验性对时报文的编解码。
- 标准 `CoreBluetooth` 相机发现、绑定、4 字节 `addressToken` 随机地址（RPA）认回与低功耗后台广播监听。
- `CBCentralManager` 状态恢复、串行 GATT 队列与按真实特征属性自适应的写入策略（DC-S9 FW 2.01 实测为 `WriteWithResponse`）。
- 按需启停的后台定位、两步“始终允许”定位授权引导、写入节流、5 分钟缓存坐标补发与 5s/25s 心跳保活。
- 连接态/GPS 状态面板、200 条本地诊断日志、精度档位、可选对时与通知。
- 底部 3-Tab Dock（定位 / 控制 / 相册）与 iOS 26/27 Liquid Glass 视觉令牌。
- 纯 BLE 遥控：快门武装状态机、Bulb 滑动锁定、录像启停、镜头 / SD 卡槽 / Wi-Fi 频段遥测与对时。
- 无线相册：BLE 读取 Wi-Fi 凭证（4 字节逆序 XOR 解密）→ 触发相机 AP → 自动 / 手动双轨入网 → TLS 指纹校验 + `/auth` → 分页浏览、连拍展开、缩略图缓存、Range 分块下载与本地已导入管理。
- App 内 Wi-Fi 工作流锁：相册建链期间抑制「相机开 Wi-Fi 自动让出蓝牙」，避免自相残杀。

已在 **iPhone + Panasonic LUMIX DC-S9（FW 2.01）** 上实机验证前台配对、异或握手、GPS 同步、相机 GPS 图标点亮及照片 EXIF 写入；后台锁屏自动重连、关机停定位与长时待机零耗电仍在真机验收中，进度见 [`plan.md`](plan.md)。v1.0 的控制页与相册页能力需按计划第六节在真机逐项验收。

## 环境

- macOS + Xcode 26 或更高版本（Liquid Glass SDK）
- iOS 26.0+（原生适配 iOS 27）
- 真机 iPhone（完整 BLE 流程与后台恢复不能在模拟器验证）
- 真机调试需要 Apple Developer 账号与签名配置

> 自动加入相机 Wi-Fi 需要 `com.apple.developer.networking.HotspotConfiguration` 能力（付费开发者账号）。使用免费个人证书重签时需剔除 `LumixGeo/App/LumixGeo.entitlements` 中该键；App 会自动降级为「展示 SSID + 复制密码 + 引导手动连接」流程。

## 本地运行

```sh
open LumixGeo.xcodeproj
```

在 Xcode 的 `Signing & Capabilities` 中选择自己的 Team，并按需修改 `PRODUCT_BUNDLE_IDENTIFIER`。首次运行：

1. 首次启动按提示授予蓝牙与“始终允许”定位权限（App 会自动依次触发系统两步弹窗）。
2. 打开 S9 电源，确认其未连接官方 LUMIX Lab。
3. 点击“添加 LUMIX 相机”，在附近相机列表中选中 S9 完成绑定。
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
git tag v0.5.3
git push origin v0.5.3
```

构建任务会：

1. 在 `macos-26` runner 上执行无签名 Release Archive。
2. 将 `.app` 打包成 `Payload/*.ipa`。
3. 上传 IPA 与 SHA-256 到 Actions Artifacts。
4. 为 tag 创建 GitHub Release，并附加 IPA 与校验文件。

该 IPA 是**无签名包**，适合验证构建产物，不能直接安装到未越狱的 iPhone。需要真机安装或 TestFlight 时，应补充 Apple 证书、Provisioning Profile 与签名密钥。

## 当前目录

```text
LumixGeo/
├── App/              # App/AppDelegate 入口、Info.plist 与 entitlements
├── Protocol/         # BLE 握手、GPS/对时报文与控制/会话纯模型
├── Services/         # 配对、BLE、定位、协调器、控制、Wi-Fi 与相册服务
├── Network/          # 相机 HTTPS 客户端（TLS Pinning）与相册接口模型
├── Storage/          # 相机设置、坐标缓存、诊断日志与已导入清单
├── UI/               # Dock、定位/控制/相册三页、Liquid Glass 主题、配对与诊断页
├── Tests/            # 协议单元测试
└── Resources/        # Asset Catalog
```

协议与 iOS 后台机制资料见 [`plan.md`](plan.md) 和 [`references/`](references/)。
