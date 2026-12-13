# Apple Live Photo 规范调研（第三方生成 / 导入）

- 调研日期：2026-12-13
- 适用范围：第三方 App 生成静态图 + 配对视频，并通过 PhotoKit 导入系统相册
- 结论一句话：**Apple 没有公开规定“Live Photo 视频最长 3 秒”这一硬上限；3 秒是系统相机 / `AVCapturePhotoOutput` 的默认或名义拍摄时长。第三方导入的编码、尺寸、时长矩阵也没有完整官方文档，必须真机实测。**

## 证据标记

- 【官方文档】：Apple 支持页面、Apple Developer API 文档、WWDC 官方转录。
- 【实测/社区经验】：开源实现、ExifTool 标签定义、开发者社区可复现结论；不代表 Apple 承诺。
- 【推断】：根据现有证据做出的兼容性判断，尚未由 Apple 文档或本项目真机验证。
- Apple DTS 在开发者论坛的回复会注明“论坛回复”，它比普通社区帖权威，但不等于正式 API 文档。

---

## 1. 结论摘要

| 问题 | 结论 | 证据等级 |
| --- | --- | --- |
| Live Photo 视频是否最长 3 秒？ | **官方没有“最长 3 秒”的原文。** 官方只说拍摄时记录按下快门前后各 1.5 秒；API 文档说默认约 3 秒，且自动裁剪会更短。 | 【官方文档】 |
| 3 秒能否作为第三方导入上限？ | 不能把它写成 Apple 的硬性校验。它是兼容性建议，不是公开的导入限制。 | 【推断】 |
| 如何用 PhotoKit 创建？ | 在 `PHPhotoLibrary.performChanges` 的 change block 内，用**同一个** `PHAssetCreationRequest` 同时添加 `.photo` 与 `.pairedVideo`。 | 【官方文档】 |
| 静态图与视频靠什么配对？ | 静态图写 MakerApple 字典的 `"17"`（十进制 17 / `0x0011`），视频写 `mdta` 的 `com.apple.quicktime.content.identifier`，两者值必须是同一个 asset identifier 字符串。 | 常量与 API【官方文档】；具体写法【实测/社区经验】 |
| 视频还需要什么？ | 通常还需要 timed metadata：`mdta/com.apple.quicktime.still-image-time`，用于标记静态图在视频时间轴上的时刻。 | 【实测/社区经验】 |
| 系统相册对第三方文件的编码 / 尺寸 / 时长要求？ | 官方只明确资源组合与“数据无效会报错”；没有公开完整的编码、时长、尺寸、码率、帧率、音轨矩阵。 | 【官方文档】+【推断】 |
| 能播放是否等于能设为动态壁纸？ | 不等于。Apple DTS 明确称动态壁纸有未公开要求，并建议不要逆向。 | Apple 论坛回复；【推断】用于区分能力边界 |

---

## 2. 时长：官方原文与准确含义

### 2.1 Apple 支持页面：拍摄前后各 1.5 秒

英文原文：

> “With Live Photos, your iPhone records what happens 1.5 seconds before and after you take a picture.”

中文原文：

> “拍摄实况照片时，iPhone 会录下拍照前后各 1.5 秒所发生的一切。”

来源：

- https://support.apple.com/en-us/104966
- https://support.apple.com/zh-cn/104966

【官方文档】这说明系统相机拍摄 Live Photo 时，以按下快门为中心，记录前后各约 1.5 秒；它描述的是**拍摄行为**，不是 PhotoKit 导入时的文件时长校验。

### 2.2 `AVCapturePhotoOutput`：默认约 3 秒，且会自动裁剪

Apple 对 `isLivePhotoAutoTrimmingEnabled` 的原文：

> “By default, a Live Photo capture is about three seconds in duration, centered on the time of the capture request. If the user moves the camera during capture, iOS analyzes the capture and automatically trims the duration of the Live Photo to avoid capturing excess movement.”

来源：

- https://developer.apple.com/documentation/avfoundation/avcapturephotooutput/islivephotoautotrimmingenabled

【官方文档】关键词是 **“about three seconds”** 和 **“capture”**：

1. 约 3 秒是 `AVCapturePhotoOutput` 的默认拍摄时长；
2. 开启自动裁剪后，成片可能短于 3 秒；
3. 该文档没有说“超过 3 秒的配对视频不能导入 Photos”。

### 2.3 WWDC 2016 Session 501：名义上的 3 秒电影

Apple WWDC 2016 Session 501 的官方转录中有：

> “it's nominally a short movie, a three-second movie with 1.5 seconds coming before the still and 1.5 coming after the still”

同一场转录还用 **“roughly 1080p”** 描述 Live Photo 视频的拍摄分辨率。

来源：

- https://developer.apple.com/videos/play/wwdc2016/501/

【官方文档｜WWDC 转录】这里的 **nominally**（名义上）进一步说明 3 秒是系统拍摄的 nominal duration，而不是第三方文件导入的硬上限。

### 2.4 时长结论

**不能写“Apple 官方规定 Live Photo 视频最长 3 秒”。**

准确表述应为：

- 系统相机 / `AVCapturePhotoOutput` 默认拍摄约 3 秒；
- 自动裁剪后可能更短；
- Apple 没有公开声明第三方导入的 paired video 最长 3 秒；
- 第三方文件超过 3 秒时，系统是否接受、是否裁剪、是否影响编辑 / 分享 / 壁纸，官方未规定，必须实测。

【推断】为了最大兼容性，生成 3 秒左右的视频是合理默认值；但这是工程建议，不是 Apple 规范。

---

## 3. 用 `PHAssetCreationRequest` 创建 Live Photo

### 3.1 官方模型：一个 asset，两个资源

Apple 的 “Capturing and saving Live Photos” 原文：

> “A Live Photo appears to users in the Photos app as a single asset, but it’s actually composed of separate files: the primary still image, and a movie file containing motion and sound from the moments before and after.”

> “Use the `PHAssetCreationRequest` class to create a single Photos asset consisting of media from multiple files—in the case of a Live Photo, the still image and its paired video. As in Saving captured photos, you’ll need to wrap that request in a `PHPhotoLibrary` change block...”

来源：

- https://developer.apple.com/documentation/avfoundation/capturing-and-saving-live-photos

`PHAssetCreationRequest` 文档还明确：

> “If you instantiate or use this class outside a photo library change block, Photos throws an exception.”

来源：

- https://developer.apple.com/documentation/photos/phassetcreationrequest

### 3.2 官方要求清单

【官方文档】

1. 必须在 `PHPhotoLibrary.performChanges(_:completionHandler:)` 或 `performChangesAndWait(_:)` 的 change block 内创建和使用 `PHAssetCreationRequest`。
2. 用 `PHAssetCreationRequest.forAsset()` 创建请求。
3. **同一个 request** 添加静态图资源：`addResource(with: .photo, ...)`。
4. **同一个 request** 添加配对视频资源：`addResource(with: .pairedVideo, ...)`。
5. Apple 示例中静态图用 `Data`，配对视频用文件 `URL`，并设置 `PHAssetResourceCreationOptions.shouldMoveFile = true`，避免把视频从 App 沙盒复制进相册时产生额外拷贝。
6. Photos 在 change block 真正执行时才导入并校验资源；数据无效或资源组合无效时，会在 completion handler 报错。

`.pairedVideo` 的官方定义：

> “Provides the original video data component of a Live Photo asset.”

来源：

- https://developer.apple.com/documentation/photos/phassetresourcetype/pairedvideo

### 3.3 官方代码骨架

以下骨架按 Apple 文档整理；实际项目应补充权限、错误处理和资源清理：

```swift
import Photos
import UIKit

func saveLivePhoto(stillImageData: Data, movieURL: URL) {
    PHPhotoLibrary.requestAuthorization { status in
        guard status == .authorized || status == .limited else { return }

        // 可选的类型预检：只验证资源类型组合，不验证文件内容。
        let resourceTypes: [NSNumber] = [
            NSNumber(value: PHAssetResourceType.photo.rawValue),
            NSNumber(value: PHAssetResourceType.pairedVideo.rawValue)
        ]
        guard PHAssetCreationRequest.supportsAssetResourceTypes(resourceTypes) else {
            return
        }

        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()

            // 静态图
            request.addResource(with: .photo,
                                data: stillImageData,
                                options: nil)

            // 配对视频：官方示例使用文件 URL + shouldMoveFile
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = true
            request.addResource(with: .pairedVideo,
                                fileURL: movieURL,
                                options: options)
        }) { success, error in
            if let error {
                // 这里可能收到“数据无效”或“资源组合无效”的错误。
                print("Live Photo import failed: \(error)")
            }
        }
    }
}
```

### 3.4 `supportsAssetResourceTypes` 不是内容校验

Apple 原文：

> “This method verifies only that the collection of asset resource types is valid (for example, ensuring that you do not attempt to construct a photo asset without image data), so it is still possible for an asset creation request to fail if the data itself is incomplete or invalid.”

来源：

- https://developer.apple.com/documentation/photos/phassetcreationrequest/supportsassetresourcetypes(_:)

【官方文档】因此：

- `supportsAssetResourceTypes([.photo, .pairedVideo])` 返回 `true`，只代表“Photos 支持这种资源类型组合”；
- 不代表视频容器、编码、时长、尺寸、metadata 一定合格；
- 真正的失败可能延迟到 `performChanges` 的 completion handler。

### 3.5 `PHLivePhoto.request` 的官方边界

Apple 原文：

> “This method can load a `PHLivePhoto` object only from the same set of files exported from a previously captured Live Photo asset. When you use this method, Photos validates that the files and their metadata can be loaded as a Live Photo.”

来源：

- https://developer.apple.com/documentation/photos/phlivephoto/request(withresourcefileurls:placeholderimage:targetsize:contentmode:resulthandler:)

【官方文档】该 API 的正式用途是加载“从已拍摄 Live Photo 导出的一组文件”，并且只接受静态图 URL 和视频 URL 两个文件。它会在加载时校验文件和 metadata。

【推断】用 `PHLivePhoto.request` 预览第三方生成的文件，可以作为“metadata 是否被系统识别”的实测手段；但 Apple 没有承诺任意第三方文件都能通过，因此不能把它的成功当成规范保证。

### 3.6 文档示例的一个坑

Apple 的 “Capturing and saving Live Photos” 示例中出现：

```swift
guard error != nil else {
    print("Error capturing Live Photo still: \(error!)")
    return
}
```

这个条件与正常错误处理相反，疑似文档示例笔误。生产代码应写成 `guard error == nil else { ... }`。

【推断】这是对示例代码的静态判断，不是 Apple API 规范；不要直接照抄该 `guard`。

---

## 4. 静态图与配对视频的共享 identifier

### 4.1 总表

| 资源 | 写入位置 | 实际 key / 值 | 证据等级 |
| --- | --- | --- | --- |
| 静态图 | ImageIO 的 MakerApple 字典 | `kCGImagePropertyMakerAppleDictionary = ["17": assetIdentifier]` | 常量【官方文档】；`"17"` 语义【实测/社区经验】 |
| 视频（movie-level metadata） | QuickTime `mdta` key space | `com.apple.quicktime.content.identifier = assetIdentifier` | 常量【官方文档】；字面 key 与写入方式【实测/社区经验】 |
| 视频（timed metadata track） | QuickTime `mdta` key space | `com.apple.quicktime.still-image-time` | 【实测/社区经验】 |

其中 `assetIdentifier` 必须是**同一个字符串**，通常是 UUID 字符串。不要一边写 UUID 对象、一边写带花括号或不同大小写的变体。

### 4.2 静态图：`kCGImagePropertyMakerAppleDictionary` 与 `"17"`

Apple 的 ImageIO 常量：

- https://developer.apple.com/documentation/imageio/kcgimagepropertymakerappledictionary

【官方文档】`kCGImagePropertyMakerAppleDictionary` 是写入 Apple 相机 maker-specific 属性的字典键；官方没有在该页面公开说明其中每个子键的语义。

【实测/社区经验】Live Photo 的静态图需要在 MakerApple 字典中写入：

```swift
let assetIdentifier = UUID().uuidString
let makerApple: [String: Any] = [
    "17": assetIdentifier
]
let properties: [CFString: Any] = [
    kCGImagePropertyMakerAppleDictionary: makerApple
]
```

关键点：

- `"17"` 是**十进制 17**，对应 MakerApple tag `0x0011`。
- 不要把它写成 `0x0017`。`0x0017` 是另一个 ExifTool 标签，通常对应 `LivePhotoVideoIndex`，不是 asset identifier。
- 实际写入时使用字符串键 `"17"`；不要依赖整数键在序列化时的行为。
- 该值应与视频的 `com.apple.quicktime.content.identifier` 完全一致。

写入静态图（JPEG / HEIC）时，通过 `CGImageDestination` 的 properties 传入上述字典。示意：

```swift
guard let destination = CGImageDestinationCreateWithURL(
    photoURL as CFURL,
    UTType.jpeg.identifier as CFString,
    1,
    nil
) else { throw LivePhotoError.imageDestinationFailed }

CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
guard CGImageDestinationFinalize(destination) else {
    throw LivePhotoError.imageWriteFailed
}
```

【实测/社区经验】如果静态图没有这个 `"17"` 值，或它与视频的 content identifier 不一致，系统通常无法把两个文件识别为同一个 Live Photo；具体失败表现可能是导入失败、只显示静态图，或 `PHLivePhoto.request` 返回 `nil`。

### 4.3 视频：`com.apple.quicktime.content.identifier`

Apple 公开了类型常量：

- https://developer.apple.com/documentation/avfoundation/avmetadataidentifier/quicktimemetadatacontentidentifier

【官方文档】`AVMetadataIdentifier.quickTimeMetadataContentIdentifier` 表示 QuickTime 的内容标识 metadata；该常量在 iOS 9.0+ 可用。

【实测/社区经验】Live Photo 视频实际写入的 key 是：

```text
com.apple.quicktime.content.identifier
```

它位于 QuickTime 的 `mdta` key space，值为与静态图 `"17"` 相同的 asset identifier 字符串。

推荐用 `AVMutableMetadataItem` 写，并让 `identifier` 与 `key` / `keySpace` 指向同一个 `mdta/<key>`：

```swift
let item = AVMutableMetadataItem()
item.key = "com.apple.quicktime.content.identifier" as NSString
item.keySpace = .quickTimeMetadata
item.identifier = .quickTimeMetadataContentIdentifier
item.value = assetIdentifier as NSString
item.dataType = "com.apple.metadata.datatype.UTF-8"
```

注意：

- `identifier` 在语义上等价于 `keySpace/key`，但 `AVAssetWriter` 的不同写入路径会分别读取这两套字段。社区已验证的写法是三者同时设置，且值完全一致；只设置一套在部分 iOS 版本可能触发 `NSInvalidArgumentException`。
- 定时元数据轨的 item 也应同时设置 `identifier = "mdta/com.apple.quicktime.still-image-time"`、`key` 与 `keySpace`，否则 `AVAssetWriterInputMetadataAdaptor` 可能因 item 不在 format hint 中而抛异常。
- 若用 `AVAssetWriter` 重封装，通常把 movie-level metadata 挂到 `AVAssetWriter.metadata`；具体写入位置仍需用工具检查是否为 `mdta`。
- 若用 ffmpeg，普通 `-metadata` 不一定写入正确的 `mdta` key space；必须检查输出文件的 metadata 结构，不能只看命令成功。

【推断】Apple 公开了常量，但没有在 `PHAssetCreationRequest` 的 Live Photo 导入文档中逐字写出“必须使用此 key”。实际格式与社区实现一致，但“官方导入强制要求”这一说法应谨慎，最好通过真机验证。

### 4.4 视频：`com.apple.quicktime.still-image-time`

【实测/社区经验】Live Photo 视频通常还包含一条 timed metadata track，key 为：

```text
com.apple.quicktime.still-image-time
```

它用于告诉系统：静态图对应视频时间轴上的哪个时刻。

关键点：

- 该 key 目前没有找到 Apple 公开的具名 Swift / Objective-C 常量，属于事实标准。
- 真正决定封面时刻的是 timed metadata sample 的 `timeRange.start`，不是 payload 的某个固定数值。
- 社区实现中 payload 常见为 `-1`、`0xFF` 或 `0`，并不完全一致；不要依赖 payload 数值判断。
- 如果缺少该 track，系统可能仍能导入，但封面时间 / 播放起点可能不对；是否直接拒绝导入，官方没有说明。

【推断】为了让“关键照片”时间可控，应显式写入该 timed metadata；不要假设系统会自动取第一帧。

### 4.5 iOS 版本约束

| API / 常量 | 最低版本 | 说明 |
| --- | --- | --- |
| `PHAssetCreationRequest` | iOS 9.0 | 创建多资源 asset |
| `PHAssetResourceType.pairedVideo` | iOS 9.1 | Live Photo 的配对视频资源 |
| `PHLivePhoto` / `PHLivePhoto.request` | iOS 9.1 | 预览 / 加载 Live Photo |
| `kCGImagePropertyMakerAppleDictionary` | iOS 7.0 | ImageIO 的 MakerApple 字典 |
| `AVMetadataIdentifier.quickTimeMetadataContentIdentifier` | iOS 9.0 | 视频 content identifier 常量 |
| `AVCapturePhotoSettings.livePhotoMovieFileURL` | iOS 10.0 | 拍摄路径指定视频输出 URL |
| `AVCapturePhotoOutput.availableLivePhotoVideoCodecTypes` | iOS 11.0 | 查询拍摄可用的 Live Photo 视频编码 |

来源：

- https://developer.apple.com/documentation/photos/phassetcreationrequest
- https://developer.apple.com/documentation/photos/phassetresourcetype/pairedvideo
- https://developer.apple.com/documentation/photos/phlivephoto/request(withresourcefileurls:placeholderimage:targetsize:contentmode:resulthandler:)
- https://developer.apple.com/documentation/imageio/kcgimagepropertymakerappledictionary
- https://developer.apple.com/documentation/avfoundation/avmetadataidentifier/quicktimemetadatacontentidentifier
- https://developer.apple.com/documentation/avfoundation/avcapturephotooutput/availablelivephotovideocodectypes

本项目最低部署目标为 iOS 26.0，因此上述 API 均可直接使用，不需要为这些版本写 `#available` 分支。

---

## 5. 第三方生成的 Live Photo：系统到底要求什么？

### 5.1 官方明确的部分

【官方文档】

1. **资源组合**：同一个 `PHAssetCreationRequest` 中必须有 `.photo` 与 `.pairedVideo`。
2. **执行位置**：必须在 `PHPhotoLibrary` 的 change block 中执行；在 block 外使用 `PHAssetCreationRequest` 会抛异常。
3. **数据校验**：Photos 在执行 change block 时校验数据；无效数据或无效资源组合会在 completion handler 报错。
4. **预检边界**：`supportsAssetResourceTypes` 只验证资源类型组合，不验证文件内容。
5. **拍摄默认值**：系统拍摄默认约 3 秒、约 1080p；Live Photo 拍摄路径默认使用 H.264，设备支持时可用其他编码（通过 `availableLivePhotoVideoCodecTypes` 查询）。
6. **预览 API 边界**：`PHLivePhoto.request` 官方只承诺加载“从已拍摄 Live Photo 导出的同一组文件”，并会校验文件和 metadata。

### 5.2 官方没有明确的部分

【官方文档】没有找到一份公开文档，完整规定第三方导入 Live Photo 的以下矩阵：

- 视频最长多少秒；
- 视频最短多少秒；
- 是否必须为 QuickTime `.mov`；
- 必须使用哪些视频编码；
- 是否必须为 HEVC / H.264；
- 分辨率、宽高比、码率、帧率；
- 是否必须有音轨；
- 音轨编码；
- 静态图必须是 JPEG 还是 HEIC；
- 视频与静态图尺寸是否必须一致；
- 缺少 `still-image-time` 时系统如何回退。

因此，任何“系统只接受 3 秒以内 / 只接受 1080p / 只接受 H.264”的说法，如果没有标注 Apple 文档链接，都应视为社区经验或推断，而不是官方硬规范。

### 5.3 社区经验与实测线索

【实测/社区经验】目前较常见的兼容性做法：

| 项目 | 常见做法 | 说明 |
| --- | --- | --- |
| 容器 | QuickTime `.mov` | Live Photo 的 paired video 通常按 QuickTime movie 处理；MP4 是否稳定未官方保证。 |
| 静态图 | JPEG 或 HEIC | 系统相册两者都支持；HEIC 更接近新机型拍摄结果。 |
| 视频编码 | H.264 最稳；HEVC 用 `hvc1` | HEVC 的 `hev1` 标签在 Apple 生态中兼容性较差；ffmpeg 重封装常用 `-tag:v hvc1`。 |
| 分辨率 | 约 1080p，建议与静态图同宽高比 | WWDC 对拍摄描述为 “roughly 1080p”；4:3 是社区常见建议，不是公开导入硬限制。 |
| 时长 | 约 3 秒 | 与系统拍摄默认值一致，兼容性最好；但官方没有公开导入硬上限。 |
| 音轨 | 带 AAC 音轨更接近系统拍摄 | 官方拍摄路径要求音频输入；第三方导入是否强制音轨未文档化。 |
| 视频方向 | 设置正确的 track transform / 旋转 | 否则在相册中可能方向错误；属于工程实践。 |
| 配对 metadata | 静态图 `"17"` + 视频 `com.apple.quicktime.content.identifier` | 值必须一致；否则可能只被识别为普通照片 + 普通视频。 |
| 封面时间 | 写 `com.apple.quicktime.still-image-time` timed metadata | 否则关键照片时间可能不对。 |

【实测/社区经验】关于 HEVC：

- Apple 的播放栈通常更偏好 `hvc1` 采样描述；
- `hev1` 在部分 QuickTime / Photos 组合中可能无法播放或无法识别；
- 用 ffmpeg 从 HEVC 源重封装时，常见做法是 `-c copy -tag:v hvc1`，避免重新编码；
- 重新编码可能改变 timescale、timescale metadata 或时间戳，增加 Live Photo 识别失败风险。

【实测/社区经验】关于重新封装：

- 优先使用 `AVAssetWriter` / `AVAssetReader` 的 passthrough，或专门的 Live Photo 写入库；
- 不要为了“统一格式”随意用 ffmpeg 重编码；
- 如果必须用 ffmpeg，先 `-c copy` 重封装，再用工具检查 `moov/meta`、`mdta` keys、timed metadata track 和 `still-image-time`。

### 5.4 只能靠实测的部分

【推断】以下问题没有公开规范，必须在目标 iOS 版本和真机上验证：

1. 配对视频超过 3 秒时，Photos 是否接受；是否自动裁剪；编辑 / 分享是否正常。
2. 4:3 以外的比例（如 16:9、1:1）是否稳定；是否必须与静态图一致。
3. 1080p 以外的分辨率（720p、4K）是否稳定。
4. H.264 之外的编码（HEVC `hvc1`、`hev1`、ProRes）是否被接受。
5. 没有音轨、单声道、不同采样率是否影响导入或播放。
6. 缺少 `still-image-time` 时，系统是否仍识别为 Live Photo，封面时间如何回退。
7. `com.apple.quicktime.content.identifier` 写在 movie-level `mdta` 与写在其他位置是否有差异。
8. iOS 26 的 Photos 是否比旧版本更严格；旧版社区结论不能直接当作 iOS 26 结论。

### 5.5 “能播放”与“能设为动态壁纸”是两件事

Apple DTS 在开发者论坛回复中明确表示：

> “Yes, there are undocumented requirements.”

并建议不要通过逆向方式推断动态壁纸行为：

> “I recommend against attempting to reverse engineer this behavior...”

来源：

- https://developer.apple.com/forums/thread/798044

【官方论坛回复，非正式 API 文档】这说明：

- 一个第三方 Live Photo 能在系统相册中播放，不等于它能被设为动态壁纸；
- 动态壁纸有未公开的额外要求；
- 不应把“相册可播放”作为“壁纸可用”的充分条件；
- 如果产品需要壁纸能力，必须单独在目标 iOS 版本上做真机验收。

---

## 6. 推荐的兼容配方

【推断】以下是“优先保证系统相册兼容”的工程配方，不是 Apple 公开强制规范：

1. **静态图**
   - 使用 JPEG 或 HEIC；
   - 保持正确方向；
   - 在 MakerApple 字典写入 `"17": assetIdentifier`；
   - 确保 UUID 字符串与视频完全一致。

2. **视频**
   - 使用 QuickTime `.mov`；
   - 优先 H.264；若用 HEVC，使用 `hvc1`；
   - 约 1080p，宽高比与静态图一致（常见 4:3）；
   - 约 3 秒；
   - 带 AAC 音轨更接近系统拍摄；
   - 写入 `mdta/com.apple.quicktime.content.identifier`；
   - 写入 timed metadata `mdta/com.apple.quicktime.still-image-time`。

3. **导入**
   - 先调用 `supportsAssetResourceTypes` 做类型预检；
   - 在 `performChanges` 内用同一个 `PHAssetCreationRequest` 添加 `.photo` 和 `.pairedVideo`；
   - 视频使用文件 URL，并设置 `shouldMoveFile = true`；
   - 在 completion handler 中把错误完整记录，不要只打印 `success`。

4. **验证**
   - 用 `PHAsset.fetchAssets` 确认 `mediaSubtypes` 包含 `.photoLive`；
   - 用 `PHAssetResource.assetResources(for:)` 确认同时存在 `.photo` 与 `.pairedVideo`；
   - 用 `PHImageManager.requestLivePhoto` 或 `PHLivePhoto.request` 验证系统能加载；
   - 在 iOS 26 真机上验证播放、关键照片、编辑、分享和壁纸（壁纸单独验收）。

---

## 7. iOS 26 真机验证清单

【推断】建议至少覆盖以下用例，并记录机型、系统版本、文件参数和结果：

| 用例 | 观察点 |
| --- | --- |
| 3 秒 / H.264 / 1080p / 4:3 / 有 AAC | 基线，应成功导入并可播放 |
| 5 秒 / H.264 | 是否接受；是否裁剪；编辑 / 分享是否正常 |
| 10 秒 / H.264 | 是否接受；是否只显示静态图；错误码 |
| HEVC `hvc1` | 是否可播放；是否可编辑 / 分享 |
| HEVC `hev1` | 是否被拒绝或无法播放 |
| 无音轨 | 是否接受；播放是否正常 |
| 16:9 / 1:1 | 是否拉伸、裁切或拒绝 |
| 720p / 4K | 是否接受；是否转码；性能 |
| 缺少 `still-image-time` | 是否仍为 Live Photo；封面时间 |
| 错误 / 不一致的 asset identifier | 是否只识别为静态图；completion 错误内容 |
| 导入后重启 Photos | asset 是否仍为 Live Photo |
| iCloud 照片同步 | 是否保持 Live Photo 类型 |
| 设为动态壁纸 | 与相册播放分开记录；是否触发未公开要求 |

---

## 8. 来源 URL

访问日期均为 2026-12-13。

### Apple 官方

- Apple Support：Take and edit Live Photos（英文）  
  https://support.apple.com/en-us/104966
- Apple Support：拍摄和编辑实况照片（中文）  
  https://support.apple.com/zh-cn/104966
- `AVCapturePhotoOutput.isLivePhotoAutoTrimmingEnabled`  
  https://developer.apple.com/documentation/avfoundation/avcapturephotooutput/islivephotoautotrimmingenabled
- WWDC 2016 Session 501：Capturing Live Photos  
  https://developer.apple.com/videos/play/wwdc2016/501/
- Capturing and saving Live Photos  
  https://developer.apple.com/documentation/avfoundation/capturing-and-saving-live-photos
- `PHAssetCreationRequest`  
  https://developer.apple.com/documentation/photos/phassetcreationrequest
- `addResource(with:fileURL:options:)`  
  https://developer.apple.com/documentation/photos/phassetcreationrequest/addresource(with:fileurl:options:)
- `supportsAssetResourceTypes(_:)`  
  https://developer.apple.com/documentation/photos/phassetcreationrequest/supportsassetresourcetypes(_:)
- `PHAssetResourceType.pairedVideo`  
  https://developer.apple.com/documentation/photos/phassetresourcetype/pairedvideo
- `PHLivePhoto.request(withResourceFileURLs:...)`  
  https://developer.apple.com/documentation/photos/phlivephoto/request(withresourcefileurls:placeholderimage:targetsize:contentmode:resulthandler:)
- `kCGImagePropertyMakerAppleDictionary`  
  https://developer.apple.com/documentation/imageio/kcgimagepropertymakerappledictionary
- `AVMetadataIdentifier.quickTimeMetadataContentIdentifier`  
  https://developer.apple.com/documentation/avfoundation/avmetadataidentifier/quicktimemetadatacontentidentifier
- `AVCapturePhotoOutput.availableLivePhotoVideoCodecTypes`  
  https://developer.apple.com/documentation/avfoundation/avcapturephotooutput/availablelivephotovideocodectypes
- Apple Developer Forums thread 798044（动态壁纸的未公开要求）  
  https://developer.apple.com/forums/thread/798044

### 社区 / 开源实现 / 格式资料

- Limit Point：Live Photos（归档）  
  https://web.archive.org/web/20250522154105id_/https://www.limit-point.com/blog/2018/live-photos/
- LimitPoint/LivePhoto（GitHub）  
  https://github.com/LimitPoint/LivePhoto
- ExifTool Apple MakerNotes 标签定义（`0x0011` AssetIdentifier、`0x0017` LivePhotoVideoIndex）  
  https://raw.githubusercontent.com/exiftool/exiftool/master/lib/Image/ExifTool/Apple.pm
- ExifTool QuickTime 标签定义  
  https://raw.githubusercontent.com/exiftool/exiftool/master/lib/Image/ExifTool/QuickTime.pm
- Stack Overflow：HEVC `hvc1` 与 Apple 兼容性  
  https://stackoverflow.com/questions/61390646/how-to-make-ffmpeg-remux-an-iphone-mov-hevc-that-works-on-apple-products
- Stack Overflow：`PHAssetCreationRequest` / `supportsAssetResourceTypes` 讨论  
  https://stackoverflow.com/questions/44071687/phassetcreationrequest-supportsassetresourcetypes
- 中文社区：Live Photo 生成与 metadata 实践  
  https://zhuanlan.zhihu.com/p/19118402663

