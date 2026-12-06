# Lumix Geo

面向 Panasonic LUMIX S9 的隐私优先 iOS BLE GPS 同步应用。目标是在相机未连接时完全关闭定位，仅在相机开机并建立 BLE 连接后同步坐标。

当前仓库是 Phase 0 的最小工程骨架：可编译的 SwiftUI App、iOS 18+ 工程配置、BLE/定位权限声明，以及推标签自动构建 IPA 的 GitHub Actions 工作流。BLE 握手、AccessorySetupKit 配对与 GPS 写入尚未实现。

## 环境

- macOS + Xcode 16 或更高版本
- iOS 18.0+
- 真机调试需要 Apple Developer 账号与签名配置

## 本地运行

```sh
open LumixGeo.xcodeproj
```

在 Xcode 的 `Signing & Capabilities` 中选择自己的 Team，并按需修改 `PRODUCT_BUNDLE_IDENTIFIER`。首次运行前请在 iPhone 上授予蓝牙与“始终”定位权限。

## GitHub Actions 打包

工作流位于 `.github/workflows/build-ipa.yml`，触发方式：

```sh
git tag v0.1.0
git push origin v0.1.0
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
├── App/              # App 入口与 Info.plist
├── UI/               # SwiftUI 界面骨架
└── Resources/        # Asset Catalog
```

协议与 iOS 后台机制资料见 `plan.md` 和 `references/`。
