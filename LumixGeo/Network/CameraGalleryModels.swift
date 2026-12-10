import CoreGraphics
import Foundation

/// 相机媒体类型（对齐 `h6/InterfaceC2329a.java` 与 `LlcService.java`）。
enum CameraMediaType: Int, Codable, Equatable, CaseIterable {
    case raw = 1
    case jpeg = 2
    case rawPlusJPEG = 3
    case mp4 = 4
    case mov = 5
    case heif = 6
    case rawPlusHEIF = 7

    var displayName: String {
        switch self {
        case .raw:
            return "RAW"
        case .jpeg:
            return "JPEG"
        case .rawPlusJPEG:
            return "RAW+JPEG"
        case .mp4:
            return "MP4"
        case .mov:
            return "MOV"
        case .heif:
            return "HEIF"
        case .rawPlusHEIF:
            return "RAW+HEIF"
        }
    }

    var isComposite: Bool {
        self == .rawPlusJPEG || self == .rawPlusHEIF
    }

    var isVideo: Bool {
        self == .mp4 || self == .mov
    }

    /// 复合格式拆分后的实际下载类型。
    var splitTypes: [CameraMediaType] {
        switch self {
        case .rawPlusJPEG:
            return [.raw, .jpeg]
        case .rawPlusHEIF:
            return [.raw, .heif]
        default:
            return [self]
        }
    }

    var fileExtension: String {
        switch self {
        case .raw, .rawPlusJPEG, .rawPlusHEIF:
            return "rw2"
        case .jpeg:
            return "jpg"
        case .mp4:
            return "mp4"
        case .mov:
            return "mov"
        case .heif:
            return "hif"
        }
    }
}

/// 下载画质：仅 JPEG 支持压缩小图。
enum CameraImageSize: Int, Codable, Equatable {
    case original = 1
    case compressed = 2
}

struct CameraGalleryItem: Codable, Equatable, Identifiable {
    let imageID: String
    let fileName: String?
    let type: Int?
    /// LUMIX Lab 协议对应 `Size`（成片 JPEG/HEIF 或视频体积；兼容旧测试 `FileSize`）。
    let fileSize: Int?
    /// LUMIX Lab 协议对应 `RawSize`（RAW 或复合格式内 RAW 分量体积）。
    let rawSize: Int?
    let rating: Int?
    let date: String?
    let burstCount: Int?
    let burstType: Int?
    let burstID: String?
    let thumbnailCategory: Int?
    let orientation: Int?
    /// LUMIX Lab 协议对应 `Resolution`（如 `"6000x4000"`），用于瀑布流预估正立宽高比。
    let resolution: String?

    var id: String { imageID }

    /// 连拍组内多帧可能复用同一 `ImageId`，界面与去重必须结合 `BurstId` 唯一区分。
    var selectionKey: String {
        guard let burstID, !burstID.isEmpty else {
            return imageID
        }
        return "\(imageID)#\(burstID)"
    }

    /// 结合 `Resolution` 与 `Orientation` 计算的正立宽高比（`width / height`）。
    var metadataAspectRatio: CGFloat? {
        Self.aspectRatio(fromResolution: resolution, orientation: orientation)
    }

    static func aspectRatio(
        fromResolution resolution: String?,
        orientation: Int?
    ) -> CGFloat? {
        guard let resolution else {
            return nil
        }
        let parts = resolution
            .lowercased()
            .split(separator: "x")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2, parts[0] > 0, parts[1] > 0 else {
            return nil
        }
        var width = parts[0]
        var height = parts[1]
        // EXIF Orientation 5~8 代表顺/逆时针旋转 90°，正立显示时宽高互换。
        if let orientation, (5...8).contains(orientation) {
            swap(&width, &height)
        }
        return CGFloat(width / height)
    }

    var mediaType: CameraMediaType? {
        guard let type else {
            return nil
        }
        return CameraMediaType(rawValue: type)
    }

    var isBurst: Bool {
        (burstCount ?? 0) > 0 || (burstType ?? 0) != 0
    }

    init(
        imageID: String,
        fileName: String?,
        type: Int?,
        fileSize: Int?,
        rating: Int?,
        date: String?,
        burstCount: Int?,
        burstType: Int?,
        burstID: String?,
        thumbnailCategory: Int?,
        rawSize: Int? = nil,
        orientation: Int? = nil,
        resolution: String? = nil
    ) {
        self.imageID = imageID
        self.fileName = fileName
        self.type = type
        self.fileSize = fileSize
        self.rawSize = rawSize
        self.rating = rating
        self.date = date
        self.burstCount = burstCount
        self.burstType = burstType
        self.burstID = burstID
        self.thumbnailCategory = thumbnailCategory
        self.orientation = orientation
        self.resolution = resolution
    }

    enum CodingKeys: String, CodingKey {
        case imageID = "ImageId"
        case originalFileName = "OriginalFileName"
        case legacyFileName = "FileName"
        case type = "Type"
        case size = "Size"
        case legacyFileSize = "FileSize"
        case rawSize = "RawSize"
        case rating = "Rating"
        case date = "Date"
        case burstCount = "BurstCount"
        case burstType = "BurstType"
        case burstID = "BurstId"
        case thumbnailCategory = "ThumbnailCategory"
        case orientation = "Orientation"
        case resolution = "Resolution"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        imageID = try container.decode(String.self, forKey: .imageID)
        fileName =
            try container.decodeIfPresent(String.self, forKey: .originalFileName)
            ?? container.decodeIfPresent(String.self, forKey: .legacyFileName)
        type = try container.decodeIfPresent(Int.self, forKey: .type)
        fileSize =
            try container.decodeIfPresent(Int.self, forKey: .size)
            ?? container.decodeIfPresent(Int.self, forKey: .legacyFileSize)
        rawSize = try container.decodeIfPresent(Int.self, forKey: .rawSize)
        rating = try container.decodeIfPresent(Int.self, forKey: .rating)
        date = try container.decodeIfPresent(String.self, forKey: .date)
        burstCount = try container.decodeIfPresent(Int.self, forKey: .burstCount)
        burstType = try container.decodeIfPresent(Int.self, forKey: .burstType)
        burstID = try container.decodeIfPresent(String.self, forKey: .burstID)
        thumbnailCategory = try container.decodeIfPresent(Int.self, forKey: .thumbnailCategory)
        orientation = try container.decodeIfPresent(Int.self, forKey: .orientation)
        resolution = try container.decodeIfPresent(String.self, forKey: .resolution)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(imageID, forKey: .imageID)
        try container.encodeIfPresent(fileName, forKey: .originalFileName)
        try container.encodeIfPresent(type, forKey: .type)
        try container.encodeIfPresent(fileSize, forKey: .size)
        try container.encodeIfPresent(rawSize, forKey: .rawSize)
        try container.encodeIfPresent(rating, forKey: .rating)
        try container.encodeIfPresent(date, forKey: .date)
        try container.encodeIfPresent(burstCount, forKey: .burstCount)
        try container.encodeIfPresent(burstType, forKey: .burstType)
        try container.encodeIfPresent(burstID, forKey: .burstID)
        try container.encodeIfPresent(thumbnailCategory, forKey: .thumbnailCategory)
        try container.encodeIfPresent(orientation, forKey: .orientation)
        try container.encodeIfPresent(resolution, forKey: .resolution)
    }

    /// 按目标下载请求计算预期字节数（对齐 LUMIX Lab `ImageRequestBean.getUnNullSize`）：
    /// - 压缩小图（`ImageSize=2`）返回 `nil`，不走 `Range` 分块；
    /// - RAW 取 `RawSize`（仅单 RAW 格式允许回退 `Size`）；
    /// - 其余类型（JPEG / HEIF / 视频）取 `Size`。
    func expectedDownloadSize(for request: CameraDownloadRequest) -> Int? {
        guard request.imageSize == .original else {
            return nil
        }
        if request.type == .raw {
            return rawSize ?? (mediaType == .raw ? fileSize : nil)
        }
        return fileSize
    }
}

/// 真瀑布流列分配结果条目（纯逻辑位于 Models 层，方便 App 与单元测试共用）。
struct WaterfallColumnItem<Element, ID: Hashable>: Identifiable {
    let id: ID
    let index: Int
    let element: Element
    let aspectRatio: CGFloat
}

/// 真瀑布流分配器：按顺序逐项投入当前累计归一化高度最短的一列（等高时取最左列）。
enum WaterfallDistribution {
    static func distribute<Data: RandomAccessCollection, ID: Hashable>(
        _ items: Data,
        columnCount: Int,
        spacing: CGFloat,
        id: KeyPath<Data.Element, ID>,
        aspectRatio: (Data.Element) -> CGFloat
    ) -> [[WaterfallColumnItem<Data.Element, ID>]] {
        let count = max(1, columnCount)
        var columns = Array(repeating: [WaterfallColumnItem<Data.Element, ID>](), count: count)
        var heights = Array(repeating: CGFloat(0), count: count)
        let normalizedSpacing = spacing / 120

        for (index, element) in items.enumerated() {
            let clampedRatio = clampedAspectRatio(aspectRatio(element))
            let normalizedHeight = 1.0 / clampedRatio
            var shortestColumn = 0
            for candidate in 1..<count where heights[candidate] < heights[shortestColumn] {
                shortestColumn = candidate
            }
            columns[shortestColumn].append(
                WaterfallColumnItem(
                    id: element[keyPath: id],
                    index: index,
                    element: element,
                    aspectRatio: clampedRatio
                )
            )
            heights[shortestColumn] += normalizedHeight + normalizedSpacing
        }
        return columns
    }

    static func clampedAspectRatio(_ raw: CGFloat) -> CGFloat {
        guard raw.isFinite, raw > 0 else {
            return 1.0
        }
        return min(max(raw, 0.35), 2.8)
    }
}

/// 相机缩略图黑边裁切器：
/// 松下 `media/gallery/thumbnail` 常固定按 4:3 输出 JPEG，并在 3:2 / 16:9 画幅上下（或竖拍左右）烘焙纯黑填充条；
/// 仅当对向两侧同时出现均匀近黑条且内侧衔接真实画面时才裁去黑边，避免瀑布流出现上下/左右黑边。
enum CameraThumbnailCropper {
    static func trimLetterboxBars(from cgImage: CGImage) -> CGImage {
        let width = cgImage.width
        let height = cgImage.height
        guard width >= 24, height >= 24 else {
            return cgImage
        }
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: &pixels,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo
              ) else {
            return cgImage
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        func isDarkRow(_ y: Int) -> Bool {
            let rowStart = y * bytesPerRow
            var nonDark = 0
            let maxAllowed = max(1, width / 50)
            for x in 0..<width {
                let offset = rowStart + x * bytesPerPixel
                let peak = max(pixels[offset], pixels[offset + 1], pixels[offset + 2])
                if peak > 24 {
                    nonDark += 1
                    if nonDark > maxAllowed {
                        return false
                    }
                }
            }
            return true
        }

        func isDarkColumn(_ x: Int) -> Bool {
            var nonDark = 0
            let maxAllowed = max(1, height / 50)
            for y in 0..<height {
                let offset = y * bytesPerRow + x * bytesPerPixel
                let peak = max(pixels[offset], pixels[offset + 1], pixels[offset + 2])
                if peak > 24 {
                    nonDark += 1
                    if nonDark > maxAllowed {
                        return false
                    }
                }
            }
            return true
        }

        let minBar = max(2, min(width, height) / 60)
        let maxVerticalTrim = height * 25 / 100
        var top = 0
        while top < maxVerticalTrim && isDarkRow(top) {
            top += 1
        }
        var bottom = 0
        while bottom < maxVerticalTrim && isDarkRow(height - 1 - bottom) {
            bottom += 1
        }
        let cropTop: Int
        let cropBottom: Int
        if top >= minBar, bottom >= minBar,
           top < maxVerticalTrim, bottom < maxVerticalTrim,
           (height - top - bottom) >= height / 2 {
            cropTop = top
            cropBottom = bottom
        } else {
            cropTop = 0
            cropBottom = 0
        }

        let maxHorizontalTrim = width * 25 / 100
        var left = 0
        while left < maxHorizontalTrim && isDarkColumn(left) {
            left += 1
        }
        var right = 0
        while right < maxHorizontalTrim && isDarkColumn(width - 1 - right) {
            right += 1
        }
        let cropLeft: Int
        let cropRight: Int
        if left >= minBar, right >= minBar,
           left < maxHorizontalTrim, right < maxHorizontalTrim,
           (width - left - right) >= width / 2 {
            cropLeft = left
            cropRight = right
        } else {
            cropLeft = 0
            cropRight = 0
        }

        guard cropTop > 0 || cropBottom > 0 || cropLeft > 0 || cropRight > 0 else {
            return cgImage
        }
        let cropRect = CGRect(
            x: cropLeft,
            y: cropTop,
            width: width - cropLeft - cropRight,
            height: height - cropTop - cropBottom
        )
        return cgImage.cropping(to: cropRect) ?? cgImage
    }
}

struct CameraGalleryCountRequest: Codable {
    let rating: String?
    let date: String?

    enum CodingKeys: String, CodingKey {
        case rating = "Rating"
        case date = "Date"
    }
}

struct CameraGalleryInfoRequest: Codable {
    let startIndex: Int
    let limit: Int
    let rating: String?
    let date: String?

    enum CodingKeys: String, CodingKey {
        case startIndex = "StartIndex"
        case limit = "Limit"
        case rating = "Rating"
        case date = "Date"
    }
}

struct CameraCurrentSDRequest: Codable {
    let currentSD: String

    enum CodingKeys: String, CodingKey {
        case currentSD = "CurrentSd"
    }
}

struct CameraThumbnailRequest: Codable {
    let imageID: String
    let thumbnailCategory: Int
    /// 仅连拍组内的帧才携带 `BurstId`。
    ///
    /// LUMIX Lab 3.1.0 反编译证据：
    /// - 相册网格（`f5/X.java` case 0）只发 `ImageId` + `ThumbnailCategory` 两个字段；
    /// - 连拍组（`Y5/C1002d.java` case 2）才追加 `BurstId`；
    /// - 大图预览（`widget/L0.java`）仅在 `BurstId != "-1"` 时才带上该字段。
    ///
    /// 相机对带 `BurstId` 但该条目并非连拍帧的请求会卡住直到超时，
    /// 因此必须按条目来源区分，不能无条件透传 `item.burstID`。
    let burstID: String?

    enum CodingKeys: String, CodingKey {
        case imageID = "ImageId"
        case thumbnailCategory = "ThumbnailCategory"
        case burstID = "BurstId"
    }
}

struct CameraBurstInfoRequest: Codable {
    let imageID: String
    let startIndex: Int
    let limit: Int

    enum CodingKeys: String, CodingKey {
        case imageID = "ImageId"
        case startIndex = "StartIndex"
        case limit = "Limit"
    }
}

struct CameraImageRequest: Codable {
    let imageID: String
    let type: Int
    let imageSize: Int
    let burstID: String?

    enum CodingKeys: String, CodingKey {
        case imageID = "ImageId"
        case type = "Type"
        case imageSize = "ImageSize"
        case burstID = "BurstId"
    }
}

struct CameraCommandRequest: Codable {
    let command: String

    enum CodingKeys: String, CodingKey {
        case command = "Command"
    }
}

struct CameraAuthRequest: Codable {
    let appInfo: String
    let uuid: String
    let friendlyName: String

    enum CodingKeys: String, CodingKey {
        case appInfo = "AppInfo"
        case uuid = "Uuid"
        case friendlyName = "FriendlyName"
    }
}

struct CameraResponseHeader: Codable, Equatable {
    let responseCode: Int?
    /// LUMIX Lab 3.1.0 `AuthResponseBean$HeaderBean` 等全部 bean 实测为 `String`（非数组）。
    /// 曾误声明为 `[String]`，导致 `/auth` 解码抛错并被包装成「相机响应格式无法解析」。
    let messages: String?

    enum CodingKeys: String, CodingKey {
        case responseCode = "ResponseCode"
        case messages = "Messages"
    }
}

struct CameraAuthData: Codable, Equatable {
    let authToken: String?

    enum CodingKeys: String, CodingKey {
        case authToken = "AuthToken"
    }
}

struct CameraAuthResponse: Codable, Equatable {
    let header: CameraResponseHeader?
    let data: CameraAuthData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }
}

struct CameraCountData: Codable, Equatable {
    let count: Int?

    enum CodingKeys: String, CodingKey {
        case count = "Count"
    }
}

struct CameraCountResponse: Codable, Equatable {
    let header: CameraResponseHeader?
    let data: CameraCountData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }
}

struct CameraGalleryData: Codable, Equatable {
    let dataList: [CameraGalleryItem]?
    let totalCount: Int?

    enum CodingKeys: String, CodingKey {
        case dataList = "DataList"
        case totalCount = "TotalCount"
    }
}

struct CameraGalleryResponse: Codable, Equatable {
    let header: CameraResponseHeader?
    let data: CameraGalleryData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }
}

/// `media/burst/info` 帧条目（对齐 `BurstInfoResponseBean$DataBean$DataChild`）：
/// 协议中单帧省略 `ImageId`，且 `Type` 常放在上层 `Data` 节点；帧间靠 `BurstId` 区分。
struct CameraBurstFrame: Codable, Equatable {
    let imageID: String?
    let type: Int?
    let fileName: String?
    let fileSize: Int?
    let rawSize: Int?
    let rating: Int?
    let date: String?
    let burstID: String?
    let orientation: Int?

    enum CodingKeys: String, CodingKey {
        case imageID = "ImageId"
        case type = "Type"
        case originalFileName = "OriginalFileName"
        case legacyFileName = "FileName"
        case size = "Size"
        case legacyFileSize = "FileSize"
        case rawSize = "RawSize"
        case rating = "Rating"
        case date = "Date"
        case burstID = "BurstId"
        case orientation = "Orientation"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        imageID = try container.decodeIfPresent(String.self, forKey: .imageID)
        type = try container.decodeIfPresent(Int.self, forKey: .type)
        fileName =
            try container.decodeIfPresent(String.self, forKey: .originalFileName)
            ?? container.decodeIfPresent(String.self, forKey: .legacyFileName)
        fileSize =
            try container.decodeIfPresent(Int.self, forKey: .size)
            ?? container.decodeIfPresent(Int.self, forKey: .legacyFileSize)
        rawSize = try container.decodeIfPresent(Int.self, forKey: .rawSize)
        rating = try container.decodeIfPresent(Int.self, forKey: .rating)
        date = try container.decodeIfPresent(String.self, forKey: .date)
        burstID = try container.decodeIfPresent(String.self, forKey: .burstID)
        orientation = try container.decodeIfPresent(Int.self, forKey: .orientation)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(imageID, forKey: .imageID)
        try container.encodeIfPresent(type, forKey: .type)
        try container.encodeIfPresent(fileName, forKey: .originalFileName)
        try container.encodeIfPresent(fileSize, forKey: .size)
        try container.encodeIfPresent(rawSize, forKey: .rawSize)
        try container.encodeIfPresent(rating, forKey: .rating)
        try container.encodeIfPresent(date, forKey: .date)
        try container.encodeIfPresent(burstID, forKey: .burstID)
        try container.encodeIfPresent(orientation, forKey: .orientation)
    }
}

struct CameraBurstData: Codable, Equatable {
    let type: Int?
    let startIndex: Int?
    let limit: Int?
    let dataList: [CameraBurstFrame]?

    enum CodingKeys: String, CodingKey {
        case type = "Type"
        case startIndex = "StartIndex"
        case limit = "Limit"
        case dataList = "DataList"
    }
}

struct CameraBurstInfoResponse: Codable, Equatable {
    let header: CameraResponseHeader?
    let data: CameraBurstData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }

    func resolvedItems(
        parentImageID: String,
        parentMediaType: Int?
    ) -> [CameraGalleryItem] {
        let groupType = data?.type ?? parentMediaType
        return (data?.dataList ?? []).map { frame in
            CameraGalleryItem(
                imageID: frame.imageID ?? parentImageID,
                fileName: frame.fileName,
                type: frame.type ?? groupType,
                fileSize: frame.fileSize,
                rating: frame.rating,
                date: frame.date,
                burstCount: nil,
                burstType: nil,
                burstID: frame.burstID,
                thumbnailCategory: nil,
                rawSize: frame.rawSize,
                orientation: frame.orientation
            )
        }
    }
}

/// `media/gallery/current-sd` 响应体。
///
/// LUMIX Lab 3.1.0 `GalleryCurrentSdResponseBean$DataBean` 实测只有 `Result: int`（默认 -1），
/// 并不回传当前卡槽名；因此卡槽名由客户端在 `setCurrentSD` 成功后自行记录。
struct CameraCurrentSDData: Codable, Equatable {
    let result: Int?

    enum CodingKeys: String, CodingKey {
        case result = "Result"
    }
}

struct CameraCurrentSDResponse: Codable, Equatable {
    let header: CameraResponseHeader?
    let data: CameraCurrentSDData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }
}

struct CameraEmptyResponse: Codable, Equatable {
    let header: CameraResponseHeader?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
    }
}

/// 单次原图/视频下载请求（复合格式已按 `splitTypes` 拆分）。
struct CameraDownloadRequest: Equatable, Identifiable {
    let imageID: String
    let type: CameraMediaType
    let imageSize: CameraImageSize
    let burstID: String?
    let fileName: String?

    var id: String {
        "\(imageID)#\(type.rawValue)#\(imageSize.rawValue)#\(burstID ?? "-")"
    }
}

extension CameraGalleryItem {
    /// 按用户下载偏好把条目拆成实际下载请求。
    ///
    /// - 复合格式（RAW+JPEG / RAW+HEIF）拆为独立请求；
    /// - 画质规则：仅 `Type=2`（JPEG）支持选择原图或压缩小图，RAW / HEIF / 视频固定原图。
    func downloadRequests(
        preferredJPEGSize: CameraImageSize = .original
    ) -> [CameraDownloadRequest] {
        guard let mediaType else {
            return []
        }
        return mediaType.splitTypes.map { type in
            CameraDownloadRequest(
                imageID: imageID,
                type: type,
                imageSize: (type == .jpeg) ? preferredJPEGSize : .original,
                burstID: burstID,
                fileName: fileName
            )
        }
    }

    /// 生成适合 AirDrop / 系统分享的临时下载请求。
    ///
    /// - Parameter preferDisplayableMedia: 为 `true` 时，复合格式（RAW+JPEG / RAW+HEIF）
    ///   优先只下载 JPEG / HEIF 成片，方便接收方直接预览且传输更快。
    func shareRequests(preferDisplayableMedia: Bool = true) -> [CameraDownloadRequest] {
        guard let mediaType else {
            return []
        }
        let targetTypes: [CameraMediaType]
        if preferDisplayableMedia {
            switch mediaType {
            case .rawPlusJPEG:
                targetTypes = [.jpeg]
            case .rawPlusHEIF:
                targetTypes = [.heif]
            default:
                targetTypes = mediaType.splitTypes
            }
        } else {
            targetTypes = mediaType.splitTypes
        }
        return targetTypes.map { type in
            CameraDownloadRequest(
                imageID: imageID,
                type: type,
                imageSize: .original,
                burstID: burstID,
                fileName: fileName
            )
        }
    }

    /// 预览页当高清缩略图缺失时，用于回退拉取原图的单文件请求（视频不做静图回退）。
    var previewDownloadRequest: CameraDownloadRequest? {
        guard let mediaType, !mediaType.isVideo else {
            return nil
        }
        let targetType: CameraMediaType
        switch mediaType {
        case .rawPlusJPEG:
            targetType = .jpeg
        case .rawPlusHEIF:
            targetType = .heif
        default:
            targetType = mediaType
        }
        return CameraDownloadRequest(
            imageID: imageID,
            type: targetType,
            imageSize: .original,
            burstID: burstID,
            fileName: fileName
        )
    }
}

enum CameraGalleryFilter: Equatable {
    case all
    case photos
    case raw
    case videos
    case rating(Set<Int>)

    var ratingQuery: String? {
        guard case .rating(let values) = self else {
            return nil
        }
        let sorted = values.sorted()
        return sorted.isEmpty ? nil : sorted.map(String.init).joined(separator: ",")
    }

    /// 客户端二次类型过滤（相机端仅支持评分 / 日期过滤）。
    func matches(_ item: CameraGalleryItem) -> Bool {
        switch self {
        case .all:
            return true
        case .photos:
            guard let type = item.mediaType else {
                return true
            }
            return !type.isVideo
        case .raw:
            guard let type = item.mediaType else {
                return false
            }
            return type == .raw || type == .rawPlusJPEG || type == .rawPlusHEIF
        case .videos:
            return item.mediaType?.isVideo == true
        case .rating:
            return true
        }
    }
}
