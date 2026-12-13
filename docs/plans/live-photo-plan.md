# 视频转实况照片（Live Photo）实施计划

> 编写日期：2026-12-13  
> 目标工程：`lumix-ios-geo`（SwiftUI，最低部署目标 iOS 26.0）  
> 关联调研：
> - GitHub 开源选型：`docs/plans/live-photo-open-source.md`
> - Apple 官方规范核对：`docs/plans/live-photo-apple-spec.md`

## 1. 目标与范围

### 1.1 用户目标

在相册页的视频预览界面增加「转实况」入口，进入独立的视频转 Live Photo 编辑页，并支持：

1. 从当前相机视频中选择一段片段，明确设置起始位置与终止位置。
2. 从所选片段中选择任意一帧作为 Live Photo 封面（key photo）。
3. 片段总时长强制不超过 3 秒。
4. 生成真正的系统 Live Photo（照片 + 成对 MOV），而不是普通图片加视频两个独立文件。
5. 生成后保存到系统相册，或直接调起系统分享面板分享 Live Photo。

### 1.2 技术目标

- 复用相册视频预览已经缓冲到本地的源视频，避免重复访问相机。
- 不引入运行时第三方依赖，保持当前工程零外部包。
- 视频优先无损直通（remux），保留原编码、HDR 色彩、音轨与旋转信息。
- 输出前做结构校验，避免把元数据不完整、系统不识别的一对文件写入相册。
- 所有临时文件在编辑页退出后清理。

### 1.3 非目标

- 不做多段拼接、变速、滤镜、转场或实时调色。
- 不修改相册网格与普通下载流程。
- 不把生成的 Live Photo 加入 App 自己的「已导入」清单；本功能只面向系统相册与系统分享。
- 不承诺第一版完整保留所有相机 HDR 变体在第三方 App 中的表现；先保证系统相册识别与播放。
- 不承诺生成的 Live Photo 一定能设为 iOS 动态壁纸；Apple DTS 已明确壁纸存在未公开的额外要求。

## 2. Apple 官方依据与产品约束

### 2.1 3 秒时长

Apple 支持文档《Take and edit Live Photos》明确描述：Live Photo 会记录照片拍摄前 1.5 秒与拍摄后 1.5 秒，即总计约 3 秒。

- 英文：<https://support.apple.com/en-us/104966>
- 中文：<https://support.apple.com/zh-cn/104966>

Apple 对 `AVCapturePhotoOutput.isLivePhotoAutoTrimmingEnabled` 的原文进一步说明：

> “By default, a Live Photo capture is about three seconds in duration, centered on the time of the capture request.”

- <https://developer.apple.com/documentation/avfoundation/avcapturephotooutput/islivephotoautotrimmingenabled>

Apple 在 WWDC 2016 对 Live Photo 的进一步描述中，也将其称为“名义上 3 秒、约 1080p、4:3”的 QuickTime 影片。该材料同样用于解释系统相机默认行为。

**重要区分：**

- 「3 秒」是 Apple 对 Live Photo 产品形态、系统相机默认拍摄时长与自动裁剪行为的明确描述，也是本功能的产品硬约束。
- Apple 的 `PHAssetCreationRequest` / `PHLivePhoto` API 文档并没有把“视频必须 ≤ 3 秒”声明为公开导入 API 的正式硬限制。
- 因此实现上由 App 主动把片段范围限制为 `0 < duration ≤ 3.0s`，不依赖系统替我们拒绝超长片段。
- 社区对超过 3 秒的第三方导入结果并不一致；本功能不把该边界留给系统决定。

### 2.2 写入系统相册

使用 `PHAssetCreationRequest` 在同一个 creation request 中同时添加：

- `.photo`：静态封面图。
- `.pairedVideo`：与封面共享 asset identifier 的 MOV。

这是系统识别一张照片与一段视频属于同一个 Live Photo 的必要条件。权限使用 `PHPhotoLibrary.requestAuthorization(for: .readWrite)`，兼容 `.authorized` 与 `.limited`；完整权限时沿用现有「松下相机」相簿，受限权限时直接写入系统相册。

写入前用 `PHAssetCreationRequest.supportsAssetResourceTypes([.photo, .pairedVideo])` 做资源类型预检。该 API 只验证组合合法，不验证文件内容；真正的容器与元数据错误仍由 `performChanges` 的 completion 返回。

### 2.3 配对元数据

静态图与 MOV 必须共享同一个 identifier：

1. 静态图：
   - `kCGImagePropertyMakerAppleDictionary["17"] = assetIdentifier`
2. MOV 资源级元数据：
   - key space：`mdta`
   - key：`com.apple.quicktime.content.identifier`
   - value：同一个 `assetIdentifier`
3. MOV 定时元数据轨：
   - key：`com.apple.quicktime.still-image-time`
   - 数据类型：`com.apple.metadata.datatype.int8`
   - value：`0`
   - 时间范围起点：封面帧在“裁剪后视频”中的相对时间，即 `coverTime - trimStart`

说明：

- 这些 key 是 Apple 生态长期使用的事实标准，但并非都有公开头文件中的具名常量。实现中集中封装，后续 iOS 大版本升级必须真机回归。
- 视频内容标识写入 `mdta` key space 的 `com.apple.quicktime.content.identifier`；`still-image-time` 没有公开具名常量。
- `AVMutableMetadataItem` 写入时同时设置 `identifier` 与 `key` / `keySpace`，且三者都指向同一个 `mdta/<key>`。只设置其中一套在部分 iOS 版本可能让 `AVAssetWriter` 或 `AVAssetWriterInputMetadataAdaptor` 因格式描述不匹配抛出 Objective-C 异常。
- `still-image-time` 采用定时元数据轨（`AVAssetWriterInputMetadataAdaptor`），而不是资源级 float 元数据，兼容系统相册的“设为主要照片”与长按播放定位。
- 图片与视频使用相同文件名主干（`IMG_<uuid>.heic/jpg` 与 `IMG_<uuid>.mov`），降低第三方接收端只按文件名配对时的兼容风险。

## 3. 开源选型结论

详细对比见 `docs/plans/live-photo-open-source.md`。结论：

- 不直接引入第三方库。
- 参考 MIT 项目的已验证实现：
  - `shoal-rat/Lively`：`AVAssetReader` + `AVAssetWriter` 直通 remux、定时元数据轨、相册保存。
  - `ylongw/live-photo-maker`：`coverOffset` 与 HDR 封面色彩保留思路。
  - `kleash/liveloom`：用 `PHLivePhoto.request` 组装 `PHLivePhoto` 后交给 `UIActivityViewController`。
- 不复制无 License 或 License 不清晰项目的源码。

最终实现为项目内轻量 `LivePhotoComposer`，运行时零第三方依赖。

## 4. 总体流程

```text
视频预览页
  └─ 点击「转实况」
       ├─ 停止当前预览播放/缓冲
       └─ 打开 LivePhotoEditorView
            ├─ 优先取 CameraAlbumService 已缓存的本地视频
            │    └─ 无缓存时调用 prepareVideoPreviewURL（复用相机 Range 下载）
            ├─ 读取时长与旋转后的画面比例
            ├─ 用户设置 start / end / cover
            │    ├─ end - start 始终 ≤ 3.0s
            │    └─ cover 始终位于 [start, end]
            ├─ 生成
            │    ├─ AVAssetExportSession 裁剪片段
            │    │    ├─ 首选 Passthrough
            │    │    ├─ 失败回退 HEVCHighestQuality
            │    │    └─ 再失败回退 HighestQuality
            │    ├─ AVAssetImageGenerator 从原视频截取封面帧
            │    ├─ 写封面 MakerApple["17"]
            │    ├─ AVAssetReader/Writer 直通 remux
            │    │    ├─ 视频轨 + 音轨 outputSettings = nil
            │    │    ├─ 保留 preferredTransform
            │    │    ├─ 写 content.identifier
            │    │    └─ 写 still-image-time 定时元数据轨
            │    └─ 校验图片标识、视频标识、元数据轨、时长
            ├─ PHLivePhoto.request 组装可预览/可分享对象
            └─ 保存到相册 / UIActivityViewController 分享
```

## 5. 文件改动清单

### 5.1 新增

| 文件 | 作用 |
| --- | --- |
| `LumixGeo/Services/LivePhotoComposer.swift` | 纯时间模型、视频信息读取、片段裁剪、封面帧写入、Live Photo MOV 封装、结构校验、`PHLivePhoto` 组装 |
| `LumixGeo/UI/Album/LivePhotoEditorView.swift` | 视频预览、起止范围、封面帧、生成进度、Live Photo 预览、保存与分享 |
| `LumixGeo/Tests/LivePhotoComposerTests.swift` | 时间范围钳制、3 秒上限、封面钳制与 coverOffset 的单元测试 |

### 5.2 修改

| 文件 | 改动 |
| --- | --- |
| `LumixGeo/UI/Album/PhotoPreviewView.swift` | 视频页增加「转实况」玻璃胶囊按钮；打开编辑页前停止预览播放/缓冲 |
| `LumixGeo/Storage/ImportedAssetStore.swift` | 新增 `saveLivePhotoToPhotoLibrary(imageURL:videoURL:)`，复用权限与「松下相机」相簿逻辑 |
| `LumixGeo/App/Info.plist` | 相册读/写权限文案补充「生成的实况照片」与「松下相机」相簿用途，不新增权限键 |
| `LumixGeo.xcodeproj/project.pbxproj` | 手工登记新增 Swift 文件到 App/Tests target |
| `docs/plans/live-photo-plan.md` | 本计划 |

`Info.plist` 已有 `NSPhotoLibraryAddUsageDescription` 与 `NSPhotoLibraryUsageDescription`，本功能只更新写入权限文案，不新增权限键。

## 6. 关键实现设计

### 6.1 时间模型

`LivePhotoSelection` 只处理秒值与纯逻辑：

- `maximumDuration = 3.0`
- `minimumDuration = min(0.5, sourceDuration)`，短视频也允许生成。
- 初始化时统一钳制 start / end / cover。
- `updatingStart`：起点变化时优先保持终点；若终点已越过 `start + 3.0` 或落在最小片段之前，则推到 `min(sourceDuration, start + 3.0)`，避免窗口异常缩成最小片段。
- `updatingEnd`：终点不能超过 `start + 3.0`，也不能小于 `start + minSpan`。
- `updatingCover`：封面必须位于当前片段内。
- `coverOffset`：返回相对裁剪后视频的封面时间，并对片段末尾保留约 1/30 秒安全退避。

该模型可在 Linux/CI 中做纯单元测试，不依赖 AVFoundation 真机能力。

### 6.2 源视频获取

- 编辑页打开后先调用 `CameraAlbumService.cachedVideoPreviewURL(for:)`。
- 若没有缓存，调用现有 `prepareVideoPreviewURL(for:onProgress:)`，复用相机 Range 分块下载、交互式传输互斥与临时目录。
- 视频预览页在进入编辑页前先停止 `AVPlayer` 与未完成的缓冲任务，避免编辑页与预览页同时访问相机。

### 6.3 片段裁剪

1. 用 `AVURLAsset.load(.duration)` 获取真实时长。
2. 构造 `CMTimeRange(start: start, duration: min(end - start, 3.0))`。
3. 依次尝试：
   - `AVAssetExportPresetPassthrough`（优先无损、保留 HDR/编码/音轨）
   - `AVAssetExportPresetHEVCHighestQuality`
   - `AVAssetExportPresetHighestQuality`
4. 每个 fallback 输出独立 `.mov` 临时文件；失败时删除半成品。
5. 最终 remux 再以 3.0 秒为上限设置 `AVAssetReader.timeRange` 与 `writer.endSession`，确保产品层硬上限。

### 6.4 封面帧

- 从“原视频”而不是裁剪后视频截帧，使用绝对 `cover` 时间。
- `AVAssetImageGenerator`：
  - `appliesPreferredTrackTransform = true`
  - `requestedTimeToleranceBefore/After = .zero`
  - `dynamicRangePolicy = .matchSource`（iOS 18+ 公开 API，工程最低 iOS 26）
  - `maximumSize = 4096 × 4096`：避免 6K / Open Gate 素材抽全尺寸 HDR 帧时瞬时占用数百 MB 内存导致 jetsam；视频轨仍保留原分辨率
- 优先写 HEIC；若设备或 ImageIO 不支持，回退 JPEG。
- 写入：
  - `kCGImagePropertyMakerAppleDictionary["17"] = identifier`
  - `kCGImageDestinationLossyCompressionQuality = 0.92`
  - `kCGImageDestinationOptimizeColorForSharing = false`，避免 HDR / 广色域封面被静默转为 SDR。

### 6.5 MOV 封装

- `AVAssetReader` + `AVAssetWriter(fileType: .mov)`。
- 视频轨与音轨使用 `outputSettings: nil` 直通，不重编码。
- 保留视频轨 `preferredTransform`。
- `writer.metadata` 写资源级 `content.identifier`。
- 创建 `CMMetadataFormatDescription` 与 `AVAssetWriterInputMetadataAdaptor`，写 `still-image-time`：
  - 时间范围 `CMTimeRange(start: coverOffset, duration: 1/30s)`
  - `int8` 值 `0`
- 音视频样本在独立串行队列并发泵送，避免整条轨道互相阻塞。

### 6.6 生成后校验

封装完成后必须校验：

1. 图片 `MakerApple["17"]` 存在且等于本次 identifier。
2. MOV 资源级 `content.identifier` 存在且一致。
3. MOV 至少包含一条 metadata track。
4. metadata track 能实际读出 `still-image-time` 标记，且标记时间与所选封面帧的 `coverOffset` 误差不超过 0.05 秒。
5. 视频时长有限且不超过 3.0 秒（允许极小 timescale 误差，UI 侧仍严格钳制 3.0）。

任一项失败都返回可读错误，不进入保存/分享。

### 6.7 保存与分享

保存：

- `PHPhotoLibrary.requestAuthorization(for: .readWrite)`。
- `.authorized` / `.limited` 均允许。
- `PHAssetCreationRequest` 同时添加 `.photo` 与 `.pairedVideo`。
- 完整权限时加入现有「松下相机」相簿。

分享：

- 先用 `PHLivePhoto.request(withResourceFileURLs: [imageURL, videoURL], ...)` 组装 `PHLivePhoto`。
- 过滤 `PHLivePhotoInfoIsDegradedKey == true` 的中间回调。
- `UIActivityViewController(activityItems: [livePhoto], applicationActivities: nil)`。
- 不直接分享两个文件 URL，否则接收方只会收到“图片 + 视频”。
- Apple 文档对该 API 的正式承诺是加载“从已拍摄 Live Photo 导出的同一组文件”；第三方生成文件能否通过校验仍以真机回归为准，因此保存能力不能依赖分享预览是否成功。

### 6.8 临时文件生命周期

- 每次生成创建唯一目录 `LumixLivePhoto-<UUID>/`。
- 编辑页退出、重新生成、或替换选择时清理旧目录。
- 分享完成后不立即删除当前结果，允许用户再次保存/分享；最终在编辑页退出时统一清理。
- 打开编辑页时清理超过 24 小时的遗留 `LumixLivePhoto-*` 目录，避免异常退出后长期积累。

## 7. UI 设计

### 7.1 视频预览页入口

- 仅在 `item.mediaType?.isVideo == true` 时显示。
- 位于视频页右下、底部操作栏上方的玻璃胶囊按钮：`转实况`。
- 只在控件可见、未打开信息面板、未拖拽关闭时显示。
- 点击时：
  1. 停止预览播放。
  2. 取消未完成的视频缓冲。
  3. 打开 `LivePhotoEditorView`。

### 7.2 编辑页

- 顶部：关闭、标题「视频转实况」、文件名、「最长 3 秒」胶囊。
- 视频预览：自定义 `AVPlayerLayer`，无系统控件；播放按钮 + 时间码；只循环所选片段。
- 片段范围卡片：
  - 起点 Slider
  - 终点 Slider
  - 实时显示 `duration / 3.0s`
  - 说明「拖动起点会自动把终点收进 3 秒范围」
- 封面帧卡片：
  - 封面缩略图
  - 封面 Slider（限制在片段内）
  - 显示封面在片段内的相对偏移
- 结果卡片：
  - `PHLivePhotoView` 长按预览
  - 生成状态与错误
- 底部固定操作栏：
  - 未生成：`生成实况照片`
  - 生成中：线性进度 + 阶段文案
  - 已生成：`保存到相册`、`分享`

视觉继续使用现有 `GlassAmbientCanvas`、`liquidGlassCard()`、`liquidGlassCapsule()`、`liquidGlassCircle()`，保持与相册预览页一致。

## 8. 测试与验收

### 8.1 本机可做

```sh
swiftc -parse LumixGeo/Services/LivePhotoComposer.swift
swiftc -parse LumixGeo/UI/Album/LivePhotoEditorView.swift
swiftc -parse LumixGeo/UI/Album/PhotoPreviewView.swift
swiftc -parse LumixGeo/Storage/ImportedAssetStore.swift
swiftc -parse LumixGeo/Tests/LivePhotoComposerTests.swift
git diff --check
```

本机 Linux 无 Xcode / iOS SDK，`xcodebuild` 不可用。语法校验不等于类型检查或真机编译，最终构建依赖 GitHub Actions `macos-26`。

### 8.2 单元测试

- 默认片段不超过 3 秒。
- 短视频片段不会被错误扩展到 3 秒。
- `updatingStart` 优先保持合法终点；起点越过终点时使用当前可用的最大窗口。
- `updatingEnd` 不超过 `start + 3.0`。
- `updatingCover` 被钳制在片段内。
- `coverOffset` 等于 `cover - start`，并处理末尾安全退避。

### 8.3 CI / 真机验收

1. 用一台 LUMIX 相机导入 MP4 与 MOV 各一段（包含音频、竖拍、HEVC/HDR 更佳）。
2. 打开视频预览，确认「转实况」只在视频页出现。
3. 未播放视频时直接进入编辑页，确认会从相机缓冲并显示进度。
4. 选择任意 3 秒以内片段，拖动起点/终点，确认时长始终 ≤ 3.0 秒。
5. 选择片段开头、中间、末尾附近作为封面，确认缩略图变化。
6. 生成后确认系统相册出现**一个** Live Photo，而不是一张照片 + 一个视频。
7. 在相册长按播放，确认播放的是所选片段且封面为所选帧。
8. 在系统相册中「设为主要照片」，确认定位到所选封面帧。
9. 确认音轨保留、旋转方向正确。
10. 保存到相册成功；系统分享面板显示为 Live Photo，AirDrop 到另一台 iPhone 后仍可长按播放。
11. 拒绝相册权限、断开相机、选择超短视频时都有可读错误，不崩溃。
12. 编辑页退出后检查临时目录已清理。

## 9. 风险与应对

| 风险 | 影响 | 应对 |
| --- | --- | --- |
| `still-image-time` 等 key 未公开文档化 | 未来 iOS 可能改变识别规则 | 集中封装、生成后校验、每次 iOS 大版本真机回归 |
| metadata item 只设置 `identifier` 或只设置 `key/keySpace` | AVFoundation 可能抛 Objective-C 异常，表现为点击生成后闪退 | 三者同时设置；metadata adaptor append 前等待 ready；CI 增加完整封装集成测试 |
| 6K / Open Gate HDR 封面抽帧内存峰值 | 可能被系统 jetsam 终止 | 封面长边限制 4096；视频轨仍保持原分辨率 |
| Passthrough 裁剪不按帧精确 | 片段可能多/少少量帧 | 最终 remux 再次以 3.0 秒为上限裁剪；UI 严格限制 |
| HDR / 10-bit 色彩被降级 | 封面与系统相册观感不一致 | HEIC + `OptimizeColorForSharing=false` + `dynamicRangePolicy=.matchSource`；后续按真机样本补充色彩配置 |
| 相机源视频旋转/像素比例异常 | 预览或封面方向错误 | 统一使用 `preferredTransform`；封面生成开启 `appliesPreferredTrackTransform` |
| 相机 HTTPS 连接脆弱 | 编辑页缓冲失败或干扰预览 | 进入编辑页前取消预览任务；只复用现有单路视频缓冲逻辑，不新增探测请求 |
| `PHLivePhoto.request` 只回调 degraded 版本 | 分享按钮拿到占位对象 | 只接受非 degraded 回调；失败时保留保存能力 |
| `PHLivePhoto.request` 对第三方文件的校验边界未公开 | 预览/分享可能失败 | 保存与分享解耦；分享失败时仍允许保存，错误可读 |
| 临时文件残留 | 占用存储 | 编辑页退出清理；打开编辑页时清理超过 24 小时的遗留目录 |
| 相册权限受限 | 无法加入「松下相机」相簿 | `.limited` 时直接写入系统相册，不阻断主流程 |

## 10. 实施顺序

1. 新增 `LivePhotoComposer.swift` 与纯时间模型。
2. 新增 `ImportedAssetStore.saveLivePhotoToPhotoLibrary`。
3. 新增 `LivePhotoEditorView`。
4. 在 `PhotoPreviewView` 视频页接入入口与编辑页。
5. 登记 `project.pbxproj`。
6. 增加 `LivePhotoComposerTests`。
7. 执行语法校验与 `git diff --check`。
8. 推送后依赖 `macos-26` CI 做类型检查与 Archive，再按真机清单验收。

## 11. 本次落地状态（2026-12-13）

已完成：

- 新增 `LivePhotoComposer`：片段裁剪、封面抽取、HEIC/JPEG 封面、配对 MOV、结构校验、`PHLivePhoto` 组装。
- 新增 `LivePhotoEditorView`：视频预览、起止 Slider、封面 Slider、生成进度、Live Photo 预览、保存与分享。
- 视频预览页新增「转实况」入口。
- `ImportedAssetStore` 新增 `.photo + .pairedVideo` 同请求保存。
- 新增纯时间模型测试 `LivePhotoComposerTests`。
- 新增模拟器集成测试：现场生成短视频并完整跑通裁剪、封面、配对 MOV 与元数据校验。
- 针对真机「点击生成实况后闪退」补强：metadata item 同时写 `identifier` / `key` / `keySpace`；adaptor 改为 input 挂载 writer 后再创建并等待 ready；`PHLivePhoto.request` 增加加锁防二次 resume 与 30 秒超时；封面长边限制 4096。
- 新增文件已登记进 `LumixGeo.xcodeproj/project.pbxproj` 的 App / Tests target。

已执行：

- `swiftc -parse`：新增与修改 Swift 文件全部通过语法解析。
- 将 `LivePhotoSelection` 抽出到 Linux 可执行片段，实际验证默认 3 秒、起点越过终点时使用最大可用窗口、合法终点保持、封面钳制、末尾安全偏移与非有限时长处理。
- `git diff --check`：通过。

尚未执行：

- 本机无 Xcode / iOS SDK，未做 Swift 类型检查、单元测试、Archive 或真机编译。
- 需依赖 `macos-26` CI 与真机完成第 8.3 节验收，重点确认 HEIC/HDR、Passthrough 裁剪精度、`still-image-time` 定位、保存与分享。
- 真机反馈「点击生成实况后闪退」时尚未取得 `.ips` 崩溃日志；本轮修复基于 AVFoundation 元数据路径静态分析，需重新构建复测。若仍复现，优先抓取 `Exception Type` 与 `Last Exception Backtrace`，或导出诊断页「实况」分类日志。
