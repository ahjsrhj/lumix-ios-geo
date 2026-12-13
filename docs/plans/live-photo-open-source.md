# iOS 视频转 Live Photo（实况照片）开源组件与 App 选型调研

> 调研日期：2026-12-13  
> 目标项目：SwiftUI / iOS 26（零或极简第三方依赖，关注完整「视频 → Live Photo 生成、写入相册、分享」链路，排除仅支持播放/选择 Live Photo 的库）  
> 调研方法：通过 GitHub API 与源码静态审查，核验仓库 License、最近提交、实现语言、框架依赖、是否调用私有 API 及具体实现细节，所有结论均附可回溯 URL。

---

## 一、快速结论与选型建议

1. **生态现状**：GitHub 上面向 iOS 且支持 SwiftPM、严格并发（Swift 6 / iOS 26）、零废弃 API 的「开箱即用型独立视频转 Live Photo SPM 库」**几乎不存在**。绝大多数老牌库停留在 Swift 4/5 + CocoaPods + `MobileCoreServices`（已废弃）阶段，或缺少 License；而 2025–2026 年较新的高质量实现主要以 **开源 SwiftUI App** 形式存在（MIT 协议，代码模块化清晰，可直接拆解复用核心 Service）。
2. **推荐选型策略（针对本项目 SwiftUI / iOS 26）**：
   - **首选方案：自研轻量 `LivePhotoService`（约 250–350 行纯 Swift、零第三方依赖），组合借鉴三个 MIT 开源项目的已验证核心模块**：
     - **核心转换与无损封装骨架**：参考 [`shoal-rat/Lively`](https://github.com/shoal-rat/Lively)（MIT，纯 SwiftUI + async/await + `AVAssetReader`/`AVAssetWriter` passthrough remux + HEIC 封面 + `PHAssetCreationRequest`）。
     - **封面帧对齐与 HDR 保留**：参考 [`ylongw/live-photo-maker`](https://github.com/ylongw/live-photo-maker)（MIT），修正 `Lively` 中 `still-image-time` 写死视频中点的问题，并将 `kCGImageDestinationOptimizeColorForSharing: false` 用于保留 HLG/PQ HDR 封面色彩空间（相机素材尤其重要）。
     - **系统分享实况照片**：参考 [`kleash/liveloom`](https://github.com/kleash/liveloom)（MIT）的 [`ResultView.swift`](https://github.com/kleash/liveloom/blob/main/Liveloom/ResultView.swift) —— 通过 `PHLivePhoto.request(withResourceFileURLs:...)` 装配 `PHLivePhoto` 后交由 `UIActivityViewController(activityItems: [livePhoto])` 分享（规避 SwiftUI `ShareLink` 无法直接导出 `PHLivePhoto` 的已知限制）。
   - **不建议直接引入第三方 Pod / 老牌库的原因**：
     - `LimitPoint/LivePhoto` **无 License** 且停留在 Swift 4 废弃 API；
     - `TouSC/Video2LivePhoto` **无 License**、强依赖静态 `metadata.mov` 且强制重编码为 1080×1920（丢弃原画质与音轨）；
     - `Weang/WLPhotoPicker` 虽有 `Package.swift` 但实测 SPM 入口为空壳（仅 CocoaPods 可用），且夹带整套 UIKit 相册 UI；
     - `QuintGao/GKLivePhotoManager` 为 Objective-C + CocoaPods，同样依赖静态 `metadata.mov` 且不支持自选片段/封面帧。

---

## 二、候选项目总览对比

| # | 项目（GitHub） | 类型 | License | 最近提交 | Stars | 语言 / 集成方式 | 截取片段 | 选封面帧 | Paired 生成 | 写入相册 | 分享 | 私有 API | 综合推荐度 |
|---|---|---|---|---|---:|---|---|---|---|---|---|---|---|
| 1 | [shoal-rat/Lively](https://github.com/shoal-rat/Lively) | iOS App | MIT | 2026-07-19 | 4 | Swift 5 / SwiftUI，源码复用 | 支持 | 支持 | 支持（无损直通 + HEIC） | 支持（`.addOnly`） | 仅分享 MP4 | 否* | **强烈推荐（核心代码首选参考）** |
| 2 | [LimitPoint/LivePhoto](https://github.com/LimitPoint/LivePhoto) | 单文件库 | **无（版权保留）** | 2025-03-20 | 482 | Swift（Swift 4 遗留），单文件 | 不支持 | 仅自动中点或外部传图 | 支持（重编码 H.264 + JPEG） | 支持 | 不支持 | 否* | 仅作原理对照（有版权与废弃 API 风险） |
| 3 | [TouSC/Video2LivePhoto](https://github.com/TouSC/Video2LivePhoto) | iOS 示例/工具 | **无** | 2024-06-20 | 136 | Swift + Obj-C 混编，源码拷贝 | 仅固定截 3s | 仅固定 0.5s | 支持（HEIC + `metadata.mov`） | 支持 | 不支持 | 否* | 仅限「iOS 17+ 锁屏壁纸」参考 |
| 4 | [muhammadahmad665/live-wallpaper](https://github.com/muhammadahmad665/live-wallpaper) | iOS App | MIT | 2026-07-16 | 28 | SwiftUI + Obj-C 桥接，源码复用 | 支持（+变速） | 不支持（固定 0.5s） | 支持（复用 TouSC 链路） | 支持 | 不支持 | 否* | 仅作裁剪 UI 参考（底层受限） |
| 5 | [Weang/WLPhotoPicker](https://github.com/Weang/WLPhotoPicker) | iOS 组件库 | MIT | 2025-01-22 | 36 | Swift（UIKit），仅 CocoaPods 可用 | 不支持 | 仅外部传入 `UIImage` | 支持（重编码 H.264 + JPEG） | 支持 | 不支持 | 否* | 不推荐（SPM 入口为空壳、偏重 UIKit） |
| 6 | [QuintGao/GKLivePhotoManager](https://github.com/QuintGao/GKLivePhotoManager) | iOS 工具库 | MIT | 2025-04-15 | 7 | Objective-C，CocoaPods | 仅超长自动截断（3s/6s） | 仅首帧或外部传图 | 支持（重编码 H.264 + `metadata.mov`） | 支持 | 不支持 | 否* | 不推荐（Obj-C + 丢音轨 + 无自选帧） |
| 7 | [kleash/liveloom](https://github.com/kleash/liveloom) | iOS App | MIT | 2026-11-13 | 1 | Swift / SwiftUI，源码复用 | 支持（多段拼贴裁剪） | 固定中点帧 | 支持（H.264/HEVC + JPEG） | 支持 | **支持原生 Live Photo 分享** | 否* | **推荐参考其 `PHLivePhoto` 分享实现** |
| 8 | [ylongw/live-photo-maker](https://github.com/ylongw/live-photo-maker) | macOS App（核心跨平台） | MIT | 2026-03-15 | 4 | Swift / SwiftUI，核心逻辑可移植 iOS | 支持 | 支持（精准对齐 `still-image-time`） | 支持（HEIC + Passthrough/HEVC + HDR） | 支持（`.addOnly`） | 导出文件 | 否* | **强烈推荐参考其 HDR 与封面偏移处理** |

> \* **关于「私有 API」的统一说明**：上述所有项目均**未链接任何私有 Framework、未调用私有 Selector 或私有符号**，均基于公开框架（`AVFoundation`、`CoreMedia`、`ImageIO`、`Photos`、`UniformTypeIdentifiers`）。但生成 Apple Live Photo 依赖三个 Apple 未在公开头文件提供具名常量的元数据键：
> - 静态图 EXIF MakerApple 字典键：`kCGImagePropertyMakerAppleDictionary["17"]`（存放配对 UUID）；
> - 视频容器级元数据键：`mdta/com.apple.quicktime.content.identifier`（存放同一 UUID）；
> - 视频定时元数据轨键：`mdta/com.apple.quicktime.still-image-time`（标记封面帧时刻）。
>
> 这是 Apple 生态自 iOS 9.1 起通行的事实标准，App Store 审核长期允许（如大量商业实况照片 App 均采用此方案），但严格来说属于「未公开文档化的元数据约定」，未来大版本需保持真机验证。

---

## 三、候选项目逐个深度分析

### 1. `shoal-rat/Lively`（综合最佳 iOS SwiftUI 参考）

- **GitHub URL**：<https://github.com/shoal-rat/Lively>
- **License**：MIT（[LICENSE](https://github.com/shoal-rat/Lively/blob/main/LICENSE)）
- **最近维护情况**：2026-07-19 最新提交（`9aa9249`），4★，未归档；面向 iOS 17+，采用 Swift 5 + `@Observable` + `async/await` + `Sendable`，代码结构极干净且含架构文档（[ARCHITECTURE.md](https://github.com/shoal-rat/Lively/blob/main/docs/ARCHITECTURE.md)）。
- **实现语言 / 依赖**：纯 Swift + SwiftUI，**零第三方依赖**；仅依赖 `AVFoundation`、`CoreImage`、`CoreMedia`、`CoreTransferable`、`ImageIO`、`Photos`、`PhotosUI`、`UniformTypeIdentifiers`。以 App 形式组织（无 `Package.swift`），但核心引擎全部隔离在 [`Lively/Core/`](https://github.com/shoal-rat/Lively/tree/main/Lively/Core) 下，可直接抽取复用。
- **支持的能力**：
  - **从视频截取片段**：支持。[`VideoConverter.swift`](https://github.com/shoal-rat/Lively/blob/main/Lively/Core/VideoConverter.swift) 使用 `AVAssetExportSession` 优先走 `AVAssetExportPresetPassthrough` 无损截取指定 `CMTimeRange`，失败自动回退 `AVAssetExportPresetHighestQuality`；配合 [`VideoConvertView.swift`](https://github.com/shoal-rat/Lively/blob/main/Lively/Views/VideoConvertView.swift) 提供胶片缩略图条区间裁剪。
  - **选择封面帧**：支持。在 `VideoConvertView` 中可拖动选择 `keyTime`，`VideoConverter.captureStill` 使用 `AVAssetImageGenerator`（`appliesPreferredTrackTransform = true`、零容差、并规避视频末尾最后 3 帧采样失败的坑）导出 0.9 质量 HEIC。
  - **生成 paired photo+video**：支持。[`LivePhotoAssembler.swift`](https://github.com/shoal-rat/Lively/blob/main/Lively/Core/LivePhotoAssembler.swift) 是目前开源里写得最现代的封装器之一：
    - 静态图：通过 `CGImageDestinationAddImageFromSource` 保留原有 EXIF/GPS/方向信息，并在 `kCGImagePropertyMakerAppleDictionary["17"]` 合并写入 UUID（不覆盖其他 MakerApple 字段）；
    - 视频：用 `AVAssetReader` + `AVAssetWriter` 对视频轨和音轨做 **`outputSettings: nil` 无损直通（passthrough）remux**，不重编码、保留音轨与 `preferredTransform`，通过 `withTaskGroup` 并发拷贝音视频样本，同时写入 asset 级 `com.apple.quicktime.content.identifier` 与定时元数据轨 `com.apple.quicktime.still-image-time`；
    - 内存预览：[`LivePhotoExporter.swift`](https://github.com/shoal-rat/Lively/blob/main/Lively/Core/LivePhotoExporter.swift) 正确处理了 `PHLivePhoto.request` 会先回调 degraded 版本再回调最终版本的问题。
  - **写入系统相册**：支持。`LivePhotoExporter.saveToPhotoLibrary` 仅请求 `.addOnly` 权限（不索取完整相册读权限），通过 `PHAssetCreationRequest` 添加 `.photo` 与 `.pairedVideo`。
  - **分享**：部分支持。[`ExportPanelView.swift`](https://github.com/shoal-rat/Lively/blob/main/Lively/Views/Panels/ExportPanelView.swift) 仅提供「Share as Video」（导出 `.mp4` 分享），未实现将 `PHLivePhoto` 对象直接分享给系统 Share Sheet。
- **是否使用私有 API**：否（仅使用上述标准元数据键）。
- **已知限制**：
  1. `LivePhotoAssembler.writeVideo` 中 [`still-image-time` 的时间戳写死为视频中点](https://github.com/shoal-rat/Lively/blob/main/Lively/Core/LivePhotoAssembler.swift#L342-L344)（`duration / 2`），未把用户选择的 `keyTime` 相对偏移透传进来，导致相册内播放过渡与「设为主要照片」定位可能和用户所选封面帧有偏差（改造成传参非常简单）。
  2. `AVAssetExportSession` 进度轮询使用传统 `exportAsynchronously` + `Task` 轮询；在 iOS 18+ / iOS 26 上建议升级为 `session.states(updateInterval:)` + `session.export(to:as:)` 新异步 API。
  3. 静态图导出未设置 `kCGImageDestinationOptimizeColorForSharing: false`，对 HDR 视频（HLG/PQ）截取封面时可能被降为 SDR。
  4. 未测试/未专门针对 iOS 17+ 锁屏「实况壁纸」的严格动态识别规则做适配。

---

### 2. `LimitPoint/LivePhoto`（最经典的单文件 Swift 参考）

- **GitHub URL**：<https://github.com/LimitPoint/LivePhoto>
- **License**：**无开源协议（All Rights Reserved）**。仓库根目录无 `LICENSE` 文件，[`LivePhoto.swift`](https://github.com/LimitPoint/LivePhoto/blob/master/LivePhoto.swift) 头部标注 `Copyright © 2018 Limit Point LLC. All rights reserved.`。**商业或闭源/开源分发直接拷贝代码存在明确的版权风险**。
- **最近维护情况**：2025-03-20 有一次小修（`0263052`："Reset audioReader to nil if no audio"），482★ / 59 Forks，未归档；但整体代码停留在 2018 年 Swift 4 时代。
- **实现语言 / 依赖**：Swift（UIKit + Swift 4 风格），零第三方依赖，仅依赖 `UIKit`、`AVFoundation`、`MobileCoreServices`、`Photos`、`ImageIO`。单文件 `LivePhoto.swift`（无 SPM / CocoaPods 配置）。
- **支持的能力**：
  - **从视频截取片段**：不支持（整段视频直接转换）。
  - **选择封面帧**：部分支持。可外部传入 `imageURL`；若为 `nil` 则自动读取视频 `still-image-time` 或默认取 50% 中点帧（`generateKeyPhoto`）。
  - **生成 paired photo+video**：支持。写入 `kCGImagePropertyMakerAppleDictionary["17"]`（仅输出 JPEG）、重编码视频为 H.264 并写入 `com.apple.quicktime.content.identifier` 与 `still-image-time` 定时元数据轨，返回 `(PHLivePhoto?, (pairedImage: URL, pairedVideo: URL)?)`。
  - **写入系统相册**：支持（`LivePhoto.saveToLibrary` 使用 `PHAssetCreationRequest`）。
  - **分享**：不支持（需调用方自行处理返回的 `PHLivePhoto` 或文件 URL）。
- **是否使用私有 API**：否（仅使用标准元数据键）。
- **已知限制**：
  1. **版权不明确**：无 MIT/Apache 等许可声明，不建议直接复制源码进入项目。
  2. **大量 Swift 4 废弃/编译报错 API**：直接包含 `UIImageJPEGRepresentation`、`kCMTimeZero`、`CMTimeRangeMake`、`CMTimeMake`、`AVVideoCodecH264`、`kUTTypeJPEG`、`UTTypeCopyPreferredTagWithClass`（`MobileCoreServices` 已废弃），在 Swift 5/6 + iOS 26 SDK 下无法直接编译。
  3. **画质与性能损失**：视频解码为 `32BGRA` 再用 H.264 无码率配置重编码，图片强制转 JPEG，丢失 HEVC/HDR 与原始画质；且通过共享单例属性 `var audioReader / videoReader / assetWriter` 保存状态，并发调用会互相覆盖崩溃。
  4. `cacheDirectory` 存在经典路径 bug：`FileManager.default.fileExists(atPath: fullDirectory.absoluteString)`（误用 `absoluteString` 而非 `.path`）。

---

### 3. `TouSC/Video2LivePhoto`（iOS 17+ 锁屏实况壁纸流派上游）

- **GitHub URL**：<https://github.com/TouSC/Video2LivePhoto>
- **License**：**无开源协议**（仓库根目录无 `LICENSE` 文件，GitHub API 识别为 `null`）。
- **最近维护情况**：2024-06-20 最新提交（`599a14d`），136★ / 31 Forks，未归档；明确面向 iOS 17+ 实况壁纸需求。
- **实现语言 / 依赖**：Swift + Objective-C 混编（需 Bridging Header），零第三方依赖；依赖 `AVFoundation`、`ImageIO`、`Photos`、`UniformTypeIdentifiers`、`MobileCoreServices`、`UIKit`，以及一个随包内置的二进制模板文件 [`metadata.mov`](https://github.com/TouSC/Video2LivePhoto/blob/main/Video2LivePhoto/Util/metadata.mov)。
- **支持的能力**：
  - **从视频截取片段**：仅支持硬编码裁剪前 3 秒（[`LivePhotoUtil.m`](https://github.com/TouSC/Video2LivePhoto/blob/main/Video2LivePhoto/Util/LivePhotoUtil.m) 中固定 `targetDuration:3`，并再加速压缩至 `CMTimeMake(550, 600)` 约 0.917s 以迎合 iOS 17 壁纸动画时长限制）。
  - **选择封面帧**：不支持（`LivePhotoUtil.m` 写死取 `0.5s` 处单帧）。
  - **生成 paired photo+video**：支持。[`Converter4Image.swift`](https://github.com/TouSC/Video2LivePhoto/blob/main/Video2LivePhoto/Util/Converter4Image.swift) 在 iOS 17+ 使用 `UIImage.heicData()` 输出 HEIC 并写入 MakerApple `"17"`；[`Converter4Video.swift`](https://github.com/TouSC/Video2LivePhoto/blob/main/Video2LivePhoto/Util/Converter4Video.swift) 通过读取内置 `metadata.mov` 的完整 metadata 轨道复制到目标 `.mov`，规避手工构造定时元数据轨在 iOS 17 锁屏壁纸校验中失败的问题。
  - **写入系统相册**：支持（`LivePhotoUtil.m` 内直接调用 `PHAssetCreationRequest`）。
  - **分享**：不支持。
- **是否使用私有 API**：否（仅使用标准元数据键与公开框架）。
- **已知限制**：
  1. **无 License**，存在版权风险。
  2. **强制破坏原视频规格**：`LivePhotoUtil.m` 硬编码缩放到 `1080×1920`、加速到 ~0.92s、重编码为 H.264，且 `Converter4Video.write` **只拷贝了 `.video` 和 `.metadata` 轨道，完全丢弃了音频轨道**。
  3. **强依赖静态二进制 `metadata.mov`**：metadata 轨道时间戳与时长固定，不适合通用长度/自定义封面帧的相机视频转实况照片。
  4. **回调嵌套与权限缺失**：4 层嵌套回调且 `LivePhotoUtil.m` 写入相册前未做权限检查；仍混编 Objective-C。

---

### 4. `muhammadahmad665/live-wallpaper`（开源 SwiftUI 实况壁纸 App）

- **GitHub URL**：<https://github.com/muhammadahmad665/live-wallpaper>
- **License**：MIT（[LICENSE](https://github.com/muhammadahmad665/live-wallpaper/blob/main/LICENSE)）
- **最近维护情况**：2026-07-16 最新提交（`88ed192`），28★ / 8 Forks，未归档；面向 iOS SwiftUI。
- **实现语言 / 依赖**：Swift（SwiftUI）+ Objective-C 桥接，零第三方依赖；依赖 `PhotosUI`、`AVFoundation`、`Photos`、`ImageIO`、`UniformTypeIdentifiers`、`MobileCoreServices` + 内置 [`metadata.mov`](https://github.com/muhammadahmad665/live-wallpaper/blob/main/live%20Wallpaper/metadata.mov)。
- **支持的能力**：
  - **从视频截取片段**：支持。[`VideoProcessor.swift`](https://github.com/muhammadahmad665/live-wallpaper/blob/main/live%20Wallpaper/Utils/VideoProcessor.swift) + [`WallpaperViewModel.swift`](https://github.com/muhammadahmad665/live-wallpaper/blob/main/live%20Wallpaper/ViewModel/WallpaperViewModel.swift) 支持自定义 `startTime`/`endTime`（推荐 ≤5s）和倍速调节（`speedMultiplier`），配套 SwiftUI 滑块组件（`RangeSlider.swift`、`VideoTrimmingComponent.swift`）。
  - **选择封面帧**：不支持（保存时走 `LivePhotoUtil.m`，固定抽取 0.5s 帧）。
  - **生成 paired photo+video**：支持。需注意仓库里同时存在两套代码：一套是未完全接入的 [`LivePhotoCreator.swift`](https://github.com/muhammadahmad665/live-wallpaper/blob/main/live%20Wallpaper/Utils/LivePhotoCreator.swift)，实际主流程 `VideoProcessor.saveAsLivePhoto` 调用的是移植自 `TouSC/Video2LivePhoto` 的 [`LivePhotoUtil.m`](https://github.com/muhammadahmad665/live-wallpaper/blob/main/live%20Wallpaper/LivePhotoUtil.m) + `Converter4Image.swift` + `Converter4Video.swift` + `metadata.mov`。
  - **写入系统相册**：支持（通过 `LivePhotoUtil.m` 写入相册）。
  - **分享**：不支持。
- **是否使用私有 API**：否。
- **已知限制**：
  1. **底层继承了 `TouSC/Video2LivePhoto` 的全部局限**：强制 1080×1920 竖屏裁剪/缩放、固定加速、丢弃音频、依赖 `metadata.mov`、仍需 Obj-C Bridging Header。
  2. **代码冗余与潜在协议来源问题**：仓库内 `LivePhotoCreator.swift`、`VideoProcessor.convertToLivePhoto` 与 `LivePhotoUtil.m` 三套逻辑并存；且其虽声明 MIT License，但直接包含了无 License 的 `TouSC/Video2LivePhoto` 代码（`Converter4Image`/`Converter4Video`/`LivePhotoUtil.m`），直接搬运该部分代码存在上游许可传导风险。
  3. 裁剪后再次在 `LivePhotoUtil.m` 中做 `duration -> accelerate -> resize -> remux` 多次转码，耗时与画质损耗大。

---

### 5. `Weang/WLPhotoPicker`（Swift 相册组件，含独立 `LivePhotoGenerator`）

- **GitHub URL**：<https://github.com/Weang/WLPhotoPicker>
- **License**：MIT（[LICENSE](https://github.com/Weang/WLPhotoPicker/blob/master/LICENSE)）
- **最近维护情况**：2025-01-22 最新提交（`fd39005`），36★ / 8 Forks，未归档；支持实况与视频互转。
- **实现语言 / 依赖**：Swift（主 UI 基于 UIKit），零第三方依赖，仅依赖 `UIKit`、`AVFoundation`、`MobileCoreServices`、`Photos`、`ImageIO`。提供 `WLPhotoPicker.podspec`（CocoaPods）。
- **支持的能力**：
  - **从视频截取片段**：不支持（`LivePhotoGenerator` 直接处理完整 `videoURL`）。
  - **选择封面帧**：部分支持。[`LivePhotoGenerator.swift`](https://github.com/Weang/WLPhotoPicker/blob/master/WLPhotoPicker/Classes/Core/Tools/Generator/LivePhotoGenerator.swift) 允许外部传入可选 `placeholder: UIImage?`，不传则自动取视频缩略图。
  - **生成 paired photo+video**：支持。`LivePhotoGenerator.createLivePhotoFrom(_:isMute:placeholder:progress:completion:)` 生成带 MakerApple `"17"` 的 JPEG 与带 `content.identifier` + `still-image-time` 的 H.264 MOV，支持静音开关（`isMute`），返回 `LivePhotoGeneratorRsult(livePhoto, imageURL, videoURL)`。
  - **写入系统相册**：支持。[`AssetSaveManager+SaveLivePhoto.swift`](https://github.com/Weang/WLPhotoPicker/blob/master/WLPhotoPicker/Classes/Core/Tools/Save/AssetSaveManager+SaveLivePhoto.swift) 封装了 `PHAssetCreationRequest` 并返回新建的 `PHAsset`。
  - **分享**：不支持。
- **是否使用私有 API**：否。
- **已知限制**：
  1. **SPM 入口实际不可用**：虽然仓库根目录存在 [`Package.swift`](https://github.com/Weang/WLPhotoPicker/blob/master/Package.swift)，但实测其唯一源文件 [`Sources/WLPhotoPicker/WLPhotoPicker.swift`](https://github.com/Weang/WLPhotoPicker/blob/master/Sources/WLPhotoPicker/WLPhotoPicker.swift) 只是 `"Hello, World!"` 占位模板，真正代码在 `WLPhotoPicker/Classes/`（仅通过 CocoaPods 暴露）。
  2. **实现细节偏旧**：使用已废弃的 `kUTTypeJPEG`（`MobileCoreServices`）、`asset.tracks(withMediaType:)` 同步加载 API、强制解码 32BGRA 后以 H.264 重编码（且 `expectsMediaDataInRealTime = true` 易导致非实时转码丢帧或质量下降）。
  3. **组件耦合重**：若作为库引入会带入整套 UIKit 选图、涂鸦、滤镜和自定义相机代码；且类型名有拼写错误（`LivePhotoGeneratorRsult`）。

---

### 6. `QuintGao/GKLivePhotoManager`（独立 Objective-C Live Photo 工具库）

- **GitHub URL**：<https://github.com/QuintGao/GKLivePhotoManager>
- **License**：MIT（[LICENSE](https://github.com/QuintGao/GKLivePhotoManager/blob/main/LICENSE)）
- **最近维护情况**：2025-04-15 最新提交（`80eef8f`），7★，未归档；已发布至 `1.0.7`，包含 `PrivacyInfo.xcprivacy` 隐私清单（适配苹果隐私清单要求）。
- **实现语言 / 依赖**：Objective-C（CocoaPods 集成，[GKLivePhotoManager.podspec](https://github.com/QuintGao/GKLivePhotoManager/blob/main/GKLivePhotoManager.podspec)），零第三方依赖（主库无第三方依赖，仅 Example 含 Pods）；依赖 `Photos`、`AVFoundation`、`UniformTypeIdentifiers`、`MobileCoreServices` 以及内置 [`GKLivePhotoManager.bundle/metadata.mov`](https://github.com/QuintGao/GKLivePhotoManager/blob/main/GKLivePhotoManager/Resources/GKLivePhotoManager.bundle/metadata.mov)。
- **支持的能力**：
  - **从视频截取片段**：仅支持自动长度截断（[`GKLivePhotoManager.h`](https://github.com/QuintGao/GKLivePhotoManager/blob/main/GKLivePhotoManager/GKLivePhotoManager.h) 声明 iOS 16 前最长截断为 3s，iOS 16+ 最长 6s），不支持用户自选起止区间。
  - **选择封面帧**：部分支持。可传入外部 `imagePath`；否则自动抽取视频帧。
  - **生成 paired photo+video**：支持。[`GKLivePhotoManager.m`](https://github.com/QuintGao/GKLivePhotoManager/blob/main/GKLivePhotoManager/GKLivePhotoManager.m) 支持传入本地视频或相册 `PHAsset`（视频/实况），通过读取 bundle 内 `metadata.mov` 封装 MOV，同时生成 HEIC/JPEG 封面，并可创建 `PHLivePhoto` 对象。
  - **写入系统相册**：支持（`saveLivePhotoWithVideoPath:imagePath:completion:`）。
  - **分享**：不支持。
- **是否使用私有 API**：否。
- **已知限制**：
  1. **不支持 SwiftPM**：仅支持 CocoaPods，在纯 SwiftUI / SPM 工程中集成成本高。
  2. **无音频拷贝 + 强制 H.264 重编码**：`exportVideoWithUrlAsset:` 仅加载 `.video` 轨（解码 32BGRA 后以 H.264 写入）与 `metadata.mov` 的 `.metadata` 轨，丢失音频且消耗性能。
  3. **单路径覆写 + 权限处理过旧**：输出写死在 `Documents/GKLivePhoto/livephoto.mov` 固定路径，无法并发转换；`saveLivePhoto` 仍使用已废弃的 `[PHPhotoLibrary requestAuthorization:]` 且未放行 `.limited` 状态。

---

### 7. `kleash/liveloom`（SwiftUI 实况生成与原生分享参考）

- **GitHub URL**：<https://github.com/kleash/liveloom>
- **License**：MIT（[LICENSE](https://github.com/kleash/liveloom/blob/main/LICENSE)）
- **最近维护情况**：2026-11-13 最新提交，1★，未归档；面向现代 iPhone/iPad SwiftUI（含大量单元测试 `ExportTests.swift`、`ShareUITests.swift` 及 `PrivacyInfo.xcprivacy`）。
- **实现语言 / 依赖**：纯 Swift + SwiftUI，零第三方依赖；依赖 `AVFoundation`、`CoreImage`、`ImageIO`、`Photos`、`PhotosUI`、`UniformTypeIdentifiers`、`UIKit`（仅用于 Share Sheet 桥接）。
- **支持的能力**：
  - **从视频截取片段**：支持（面向拼贴场景，按单个 clip 的 trim 起点与总时长 `length` 截取合成）。
  - **选择封面帧**：不支持手动选帧（固定取合成序列的中间帧 `keyIndex` 作为封面）。
  - **生成 paired photo+video**：支持。[`Collage.swift`](https://github.com/kleash/liveloom/blob/main/Liveloom/Collage.swift#L416-L505) 通过 `AVAssetWriter` 输出 H.264/HEVC（宽度 >1080 自动切 HEVC）并写入 `mdta/com.apple.quicktime.still-image-time`（payload `-1` 与系统相机一致）和 `com.apple.quicktime.content.identifier`，同时写出携带 MakerApple `"17"` 的 0.92 质量 JPEG。
  - **写入系统相册**：支持（`PHAssetCreationRequest`）。
  - **分享**：**完整支持原生 Live Photo 分享**。[`ResultView.swift`](https://github.com/kleash/liveloom/blob/main/Liveloom/ResultView.swift#L103-L110) 明确总结并实现了 iOS SwiftUI 下的正确做法：
    - 不能用 SwiftUI 的 `ShareLink(items:)` 直接分享 `PHLivePhoto`（`PHLivePhoto` 的 `Transferable` 不支持导出分享，而直接分享 `[photoURL, videoURL]` 只会被接收方当成「一张图 + 一个视频」）；
    - 正确做法是用 `PHLivePhoto.request(withResourceFileURLs: [photoURL, videoURL], ...)` 组装为 `PHLivePhoto` 实例，再传入 `UIActivityViewController(activityItems: [livePhoto], applicationActivities: nil)`，系统分享面板才会以 `com.apple.live-photo` 单个实况项目呈现（支持 AirDrop、信息、保存为实况照片等）。
- **是否使用私有 API**：否。
- **已知限制**：
  1. 定位是「多素材动态拼贴 App」，采用逐帧 `CIContext` 渲染重编码为 30fps SDR（BT.709）无音频视频，不适合直接拿来做「单视频无损转 Live Photo」。
  2. 静态图仅输出 JPEG（非 HEIC），且无音轨保留。

---

### 8. `ylongw/live-photo-maker`（高价值补充参考：HDR 保留与精准 `still-image-time`）

- **GitHub URL**：<https://github.com/ylongw/live-photo-maker>
- **License**：MIT（[LICENSE](https://github.com/ylongw/live-photo-maker/blob/main/LICENSE)）
- **最近维护情况**：2026-03-15 最新提交（`477e744`），4★，未归档；原生 SwiftUI 应用（虽面向 macOS 13+/15+，但核心转换与写入服务完全不依赖 AppKit，直接兼容 iOS 26）。
- **实现语言 / 依赖**：纯 Swift + SwiftUI，零第三方依赖；核心 [`LivePhotoCreator.swift`](https://github.com/ylongw/live-photo-maker/blob/main/LivePhotoMaker/Services/LivePhotoCreator.swift) 仅依赖 `AVFoundation`、`CoreGraphics`、`ImageIO`、`Photos`、`UniformTypeIdentifiers`。
- **支持的能力**：
  - **从视频截取片段**：支持（时间轴双向滑块裁剪 + 预设时长/规格）。
  - **选择封面帧**：支持，且将用户选择的 `coverOffset = coverTime - startTime` 写入视频元数据。
  - **生成 paired photo+video**：支持。具备两项对相机视频（如 LUMIX 10-bit HLG/PQ 或高画质素材）极具价值的细节：
    1. 写 HEIC 封面时显式设置 `kCGImageDestinationOptimizeColorForSharing: false`，防止 ImageIO 把广色域 / HLG `CGImage` 静默降采样为 sRGB；
    2. 对 HDR 视频截取封面帧采用 `dynamicRangePolicy = .matchSource`（iOS 18+ / macOS 15+ 公开 API）。
  - **写入系统相册**：支持（`PHPhotoLibrary.requestAuthorization(for: .addOnly)` + `PHAssetCreationRequest`）。
  - **分享**：桌面端为导出本地 HEIC+MOV 文件，未集成 iOS Share Sheet。
- **是否使用私有 API**：否。
- **已知限制**：
  1. **UI 层为 macOS 专属**（窗口/侧边栏/DMG 打包），仅 `Services/` 核心逻辑可直接迁移到 iOS。
  2. **视频元数据写法需真机实测校验**：`LivePhotoCreator.writeVideoWithContentIdentifier` 通过 `AVAssetExportSession(presetName: AVAssetExportPresetPassthrough)` 将 `com.apple.quicktime.still-image-time` 作为 **容器级 `float32` 元数据项** 写入，而非传统相机/iOS 常用的 **定时元数据轨（`AVAssetWriterInputMetadataAdaptor` + `int8` + `CMTimeRange`）**。该写法在 macOS Photos 可用，但在 iOS 26 系统相册中「设为主要照片 / 长按播放过渡 / 锁屏壁纸」的兼容性不如定时元数据轨稳妥 —— **移植到 iOS 时建议保留其 HDR 策略与 `coverOffset` 理念，但视频封装仍采用 `shoal-rat/Lively` 的定时元数据轨（将 `CMTimeRange(start: coverOffset, ...)` 设为真实封面时刻）**。

---

## 四、已排查但排除的高星仓库说明

调研中同时核查了 GitHub 上与 `LivePhoto` 相关的高星 Swift 仓库，确认以下项目**不适合**本次视频转 Live Photo 选型：

1. **[longitachi/ZLPhotoBrowser](https://github.com/longitachi/ZLPhotoBrowser)**（4991★，Apache-2.0，2026-12 活跃）：仅支持选择、预览和导出系统已有 Live Photo，**不包含视频转 Live Photo 生成能力**。
2. **[SilenceLove/HXPhotoPicker](https://github.com/SilenceLove/HXPhotoPicker)**（3423★，MIT，2026-06 活跃）：虽然内部包含 [`Picker+LivePhotoTools.swift`](https://github.com/SilenceLove/HXPhotoPicker/blob/master/Sources/HXPhotoPicker/Picker/Util/Picker+LivePhotoTools.swift) 可给图片+视频写配对元数据，但它是内部工具（主要用于将网络图+网络视频合成为预览用 `PHLivePhoto`），实现上存在主/当前线程 `while writer.status == .writing { RunLoop.current.run(...) }` 阻塞轮询、无裁剪/选封面流程、强制 H.264 重编码及已废弃 `MobileCoreServices` API 等问题，且引入整套 UIKit 选图框架过重。
3. **[OlegAba/LPLivePhotoGenerator](https://github.com/OlegAba/LPLivePhotoGenerator)**（5★，MIT，2021-11）：作者已正式归档（Archived）并标注 DEPRECATED。
4. **[AFathi/ARVideoKit](https://github.com/AFathi/ARVideoKit)**（1645★，Apache-2.0，2022-10）：专用于 ARKit 画面录制，不适用于通用相册/相机视频文件转换。

---

## 五、面向本项目（SwiftUI / iOS 26）的落地建议

考虑到本项目最低部署目标已是 **iOS 26.0**、纯 SwiftUI 架构，且需要对接相机导入的视频素材（可能包含高码率 HEVC / 10-bit HLG / 不同旋转方向 / 音频轨），**不建议引入任何外部开源库**，建议直接自研轻量模块（约 300 行代码），具体技术选型如下：

1. **视频截取（Clip Trimming）**：
   - 使用 `AVAssetExportSession` 的现代化异步接口（`await session.export(to:as:)` 与 `session.states(updateInterval:)`，无轮询）；
   - 优先 `AVAssetExportPresetPassthrough` 无损截取到 `.mov`，失败时自动回退 `AVAssetExportPresetHEVCHighestQuality`（或 `AVAssetExportPresetHighestQuality`），参考 `shoal-rat/Lively` 的 `VideoConverter.swift`。
2. **封面帧抽取（Key Frame Capture）**：
   - 使用 `AVAssetImageGenerator.image(at:)`（`appliesPreferredTrackTransform = true`、零容差、对视频末尾做安全退避防采样失败）；
   - 针对相机 HDR 视频设置 `dynamicRangePolicy = .matchSource`，写入 HEIC 时设置 `kCGImageDestinationOptimizeColorForSharing: false` 保留色彩空间（参考 `ylongw/live-photo-maker`）；
   - 在 `kCGImagePropertyMakerAppleDictionary` 中合并写入 `"17": assetIdentifier`（保留原图或补写的 EXIF/GPS 信息，不粗暴覆盖整个字典）。
3. **Paired MOV 封装（Remux）**：
   - 参考 `shoal-rat/Lively` 的 `LivePhotoAssembler.swift`：用 `AVAssetReader` + `AVAssetWriter` 对视频轨与音轨做 `outputSettings: nil` 无损直通拷贝，保留 `preferredTransform` 与原音轨；
   - 写入容器级 `mdta/com.apple.quicktime.content.identifier`（UTF-8）与定时元数据轨 `mdta/com.apple.quicktime.still-image-time`（`int8`）；
   - `AVMutableMetadataItem` 写入时同时设置 `identifier` 与 `key` / `keySpace`，三者指向同一个 `mdta/<key>`；只设置其中一套在部分 iOS 版本可能触发 AVFoundation 的 Objective-C 异常；
   - **关键改进**：将定时元数据轨的 `AVTimedMetadataGroup.timeRange.start` 设为**用户选定的封面帧在截取后片段中的相对时间 `coverOffset`**（而非写死中点或 `0`），保证系统相册长按动画与「设为主要照片」行为一致。
4. **预览与写入系统相册**：
   - 预览：通过 `PHLivePhoto.request(withResourceFileURLs: [pairedPhotoURL, pairedVideoURL], ...)` 构造内存 `PHLivePhoto`（注意过滤 `PHLivePhotoInfoIsDegradedKey == true` 的中间回调），并用 `UIViewRepresentable` 包装 `PHLivePhotoView` 展示长按预览；
   - 写入：用 `PHAssetCreationRequest` 写入 `.photo` 与 `.pairedVideo`。本项目为了复用「松下相机」相簿，使用 `.readWrite` 权限；若独立组件不需要相簿归类，可降为 `.addOnly`。
5. **分享能力**：
   - **原生实况照片分享**：参考 `kleash/liveloom` 的 `ResultView.swift`，通过 `UIViewControllerRepresentable` 调起 `UIActivityViewController(activityItems: [phLivePhoto], applicationActivities: nil)`，确保接收方拿到完整的 `com.apple.live-photo`；
   - **兼容分享（可选）**：同时提供「分享为视频（MP4/MOV）」按钮（可用 SwiftUI 原生 `ShareLink`），照顾不支持 Live Photo 的外部 App。
6. **真机必测项（因 Linux 环境无 iOS SDK）**：
   - 相机拍出的 4K / HEVC / HLG / 竖拍（带 `preferredTransform`）素材转换后，在 iOS 26 系统「照片」App 中检查：实况角标显示、长按有声播放、编辑页「设为主要照片」是否可用、AirDrop 传给另一台 iPhone 是否仍保持为 Live Photo。
