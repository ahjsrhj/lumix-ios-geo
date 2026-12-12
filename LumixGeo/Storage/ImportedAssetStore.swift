import AVFoundation
import Combine
import Foundation
import ImageIO
import Photos
import UIKit

/// App 内「已导入」清单条目。
struct ImportedAsset: Codable, Equatable, Identifiable {
    let id: UUID
    let imageID: String
    let fileName: String
    let mediaType: Int
    let fileSize: Int
    let importedAt: Date
    /// 已写入 iOS 系统相册（避免重复写入）。
    var savedToPhotoLibrary: Bool
    /// 拍摄参数 / 评分等可选展示信息。
    var rating: Int?
    var captureDate: String?
    /// 来自相机列表元数据的 EXIF Orientation（当原文件或缩略图缺少旋转标签时兜底）。
    var orientation: Int?
    /// 正立显示宽高比（`width / height`），供瀑布流直接排版，避免滚动重排抖动。
    var aspectRatio: Double?

    var cameraMediaType: CameraMediaType? {
        CameraMediaType(rawValue: mediaType)
    }
}

/// 已导入文件的本地清单与文件管理。
@MainActor
final class ImportedAssetStore: ObservableObject {
    @Published private(set) var assets: [ImportedAsset] = []
    /// 本地旧条目缺少 `aspectRatio` 字段时，解码缩略图后回填运行时比例。
    @Published private(set) var measuredAspectRatios: [UUID: CGFloat] = [:]
    /// 已尝试生成过缩略图的条目 ID（避免未解码前在网格先画占位方块）。
    @Published private(set) var attemptedThumbnailIDs: Set<UUID> = []
    @Published private(set) var isPreloadingThumbnails = false

    private let fileManager = FileManager.default
    private let storageKey = "lumixgeo.importedAssets"
    private let directory: URL
    private let defaults: UserDefaults
    private let thumbnailCache = NSCache<NSString, UIImage>()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        thumbnailCache.countLimit = 200
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? fileManager.temporaryDirectory
        directory = base.appendingPathComponent("ImportedAssets", isDirectory: true)
        try? fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        load()
    }

    var totalBytes: Int {
        assets.reduce(0) { $0 + $1.fileSize }
    }

    func fileURL(for asset: ImportedAsset) -> URL {
        directory.appendingPathComponent(asset.fileName)
    }

    func fileExists(_ asset: ImportedAsset) -> Bool {
        fileManager.fileExists(atPath: fileURL(for: asset).path)
    }

    func register(
        imageID: String,
        mediaType: CameraMediaType,
        fileName: String,
        fileSize: Int,
        rating: Int? = nil,
        captureDate: String? = nil,
        orientation: Int? = nil,
        aspectRatio: Double? = nil
    ) -> ImportedAsset {
        let localURL = directory.appendingPathComponent(fileName)
        let resolvedAspectRatio =
            aspectRatio
            ?? Self.measureImageAspectRatio(
                url: localURL,
                fallbackEXIFOrientation: orientation
            )

        if let index = assets.firstIndex(where: {
            $0.imageID == imageID && $0.mediaType == mediaType.rawValue
        }) {
            var updated = assets[index]
            updated = ImportedAsset(
                id: updated.id,
                imageID: updated.imageID,
                fileName: fileName,
                mediaType: updated.mediaType,
                fileSize: fileSize,
                importedAt: updated.importedAt,
                savedToPhotoLibrary: updated.savedToPhotoLibrary,
                rating: rating ?? updated.rating,
                captureDate: captureDate ?? updated.captureDate,
                orientation: orientation ?? updated.orientation,
                aspectRatio: resolvedAspectRatio ?? updated.aspectRatio
            )
            assets[index] = updated
            if let resolvedAspectRatio {
                measuredAspectRatios[updated.id] = CGFloat(resolvedAspectRatio)
            }
            persist()
            return updated
        }

        let asset = ImportedAsset(
            id: UUID(),
            imageID: imageID,
            fileName: fileName,
            mediaType: mediaType.rawValue,
            fileSize: fileSize,
            importedAt: Date(),
            savedToPhotoLibrary: false,
            rating: rating,
            captureDate: captureDate,
            orientation: orientation,
            aspectRatio: resolvedAspectRatio
        )
        assets.insert(asset, at: 0)
        if let resolvedAspectRatio {
            measuredAspectRatios[asset.id] = CGFloat(resolvedAspectRatio)
        }
        persist()
        return asset
    }

    func markSavedToPhotoLibrary(_ asset: ImportedAsset) {
        guard let index = assets.firstIndex(where: { $0.id == asset.id }) else {
            return
        }
        assets[index].savedToPhotoLibrary = true
        persist()
    }

    func remove(_ asset: ImportedAsset) {
        let url = fileURL(for: asset)
        try? fileManager.removeItem(at: url)
        thumbnailCache.removeObject(forKey: thumbnailCacheKey(for: asset, maxPixel: 480))
        measuredAspectRatios.removeValue(forKey: asset.id)
        attemptedThumbnailIDs.remove(asset.id)
        assets.removeAll { $0.id == asset.id }
        persist()
    }

    func removeAll() {
        for asset in assets {
            try? fileManager.removeItem(at: fileURL(for: asset))
        }
        thumbnailCache.removeAllObjects()
        measuredAspectRatios.removeAll()
        attemptedThumbnailIDs.removeAll()
        assets.removeAll()
        persist()
    }

    /// 相机照片统一写入的系统相册名称。
    static let photoLibraryAlbumName = "松下相机"

    /// 保存到 iOS 系统相册的「松下相机」相簿（完整权限时自动归入相簿，受限权限时直接写入系统相册）。
    func saveToPhotoLibrary(_ asset: ImportedAsset) async throws {
        let url = fileURL(for: asset)
        guard fileManager.fileExists(atPath: url.path) else {
            throw ImportedAssetError.fileMissing
        }

        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw ImportedAssetError.photoLibraryDenied
        }

        let resourceType: PHAssetResourceType =
            asset.cameraMediaType?.isVideo == true ? .video : .photo
        let album: PHAssetCollection?
        if status == .authorized {
            album = try? await fetchOrCreateAlbum(named: Self.photoLibraryAlbumName)
        } else {
            album = nil
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: resourceType, fileURL: url, options: nil)
                if let album,
                   let placeholder = request.placeholderForCreatedAsset,
                   let albumChangeRequest = PHAssetCollectionChangeRequest(for: album) {
                    albumChangeRequest.addAssets([placeholder] as NSArray)
                }
            }
        } catch {
            throw error
        }
        markSavedToPhotoLibrary(asset)
    }

    /// 把第三方生成的静态图 + 配对 MOV 作为一个 Live Photo 写入系统相册。
    ///
    /// 必须在同一个 `PHAssetCreationRequest` 中同时添加 `.photo` 与 `.pairedVideo`，
    /// 否则 Photos 会把它们当成两个独立资源。图片和视频仍需共享 asset identifier。
    func saveLivePhotoToPhotoLibrary(
        imageURL: URL,
        videoURL: URL
    ) async throws {
        guard fileManager.fileExists(atPath: imageURL.path),
              fileManager.fileExists(atPath: videoURL.path) else {
            throw ImportedAssetError.fileMissing
        }

        let resourceTypes: [NSNumber] = [
            NSNumber(value: PHAssetResourceType.photo.rawValue),
            NSNumber(value: PHAssetResourceType.pairedVideo.rawValue)
        ]
        guard PHAssetCreationRequest.supportsAssetResourceTypes(resourceTypes) else {
            throw ImportedAssetError.unsupportedLivePhoto
        }

        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw ImportedAssetError.photoLibraryDenied
        }

        let album: PHAssetCollection?
        if status == .authorized {
            album = try? await fetchOrCreateAlbum(named: Self.photoLibraryAlbumName)
        } else {
            album = nil
        }

        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            // 编辑器退出时才统一清理临时文件，因此这里保留源文件供再次分享。
            options.shouldMoveFile = false
            request.addResource(with: .photo, fileURL: imageURL, options: options)
            request.addResource(with: .pairedVideo, fileURL: videoURL, options: options)

            if let album,
               let placeholder = request.placeholderForCreatedAsset,
               let albumChangeRequest = PHAssetCollectionChangeRequest(for: album) {
                albumChangeRequest.addAssets([placeholder] as NSArray)
            }
        }
    }

    /// 查找或创建指定名称的相簿。
    private func fetchOrCreateAlbum(named name: String) async throws -> PHAssetCollection {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title = %@", name)
        if let existing = PHAssetCollection.fetchAssetCollections(
            with: .album,
            subtype: .albumRegular,
            options: options
        ).firstObject {
            return existing
        }

        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
        }

        guard let album = PHAssetCollection.fetchAssetCollections(
            with: .album,
            subtype: .albumRegular,
            options: options
        ).firstObject else {
            throw ImportedAssetError.photoLibrarySaveFailed
        }
        return album
    }

    /// 生成唯一文件名，避免重复导入覆盖。
    func makeFileName(
        imageID: String,
        mediaType: CameraMediaType,
        originalName: String?
    ) -> String {
        let sanitized = (originalName ?? "")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        let base: String
        if sanitized.isEmpty {
            base = imageID.replacingOccurrences(of: "/", with: "_")
        } else {
            let withoutExtension = (sanitized as NSString).deletingPathExtension
            base = withoutExtension.isEmpty ? sanitized : withoutExtension
        }
        var candidate = "\(base).\(mediaType.fileExtension)"
        var suffix = 1
        while fileManager.fileExists(
            atPath: directory.appendingPathComponent(candidate).path
        ) {
            candidate = "\(base)-\(suffix).\(mediaType.fileExtension)"
            suffix += 1
        }
        return candidate
    }

    func temporaryURL(fileName: String) -> URL {
        fileManager.temporaryDirectory.appendingPathComponent(fileName)
    }

    func moveIntoStore(from source: URL, fileName: String) throws -> URL {
        let destination = directory.appendingPathComponent(fileName)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: source, to: destination)
        return destination
    }

    func image(for asset: ImportedAsset) -> UIImage? {
        UIImage(contentsOfFile: fileURL(for: asset).path)
    }

    /// 同步读取已缓存的网格缩略图（避免回滚时闪现占位）。
    func cachedThumbnail(for asset: ImportedAsset, maxPixel: Int = 480) -> UIImage? {
        thumbnailCache.object(forKey: thumbnailCacheKey(for: asset, maxPixel: maxPixel))
    }

    /// 获取已知或实测的正立宽高比（供瀑布流按顺序分栏）。
    func resolvedAspectRatio(for asset: ImportedAsset) -> CGFloat? {
        if let stored = asset.aspectRatio, stored > 0 {
            return CGFloat(stored)
        }
        if let measured = measuredAspectRatios[asset.id], measured > 0 {
            return measured
        }
        if let cached = cachedThumbnail(for: asset, maxPixel: 480),
           cached.size.height > 0 {
            return cached.size.width / cached.size.height
        }
        return nil
    }

    /// 预热当前已导入文件缩略图，使瀑布流直接渲染真图而不显示占位方块。
    func preloadGridThumbnails() async {
        let targets = assets
        guard !targets.isEmpty else {
            return
        }
        isPreloadingThumbnails = true
        defer {
            isPreloadingThumbnails = false
        }
        for asset in targets {
            if Task.isCancelled {
                break
            }
            if cachedThumbnail(for: asset, maxPixel: 480) != nil {
                attemptedThumbnailIDs.insert(asset.id)
                continue
            }
            _ = await thumbnailImage(for: asset, maxPixel: 480)
        }
    }

    /// 异步生成并缓存网格缩略图（支持图片降采样与视频首帧截取）。
    func thumbnailImage(
        for asset: ImportedAsset,
        maxPixel: Int = 480
    ) async -> UIImage? {
        let cacheKey = thumbnailCacheKey(for: asset, maxPixel: maxPixel)
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            recordMeasuredRatio(cached, for: asset)
            attemptedThumbnailIDs.insert(asset.id)
            return cached
        }

        let url = fileURL(for: asset)
        let isVideo = asset.cameraMediaType?.isVideo == true
        let fallbackOrientation = asset.orientation
        let result: UIImage?
        if isVideo {
            result = await Self.generateVideoThumbnail(url: url, maxPixel: maxPixel)
        } else {
            result = await Task.detached(priority: .userInitiated) {
                Self.downsample(
                    url: url,
                    maxPixel: maxPixel,
                    fallbackEXIFOrientation: fallbackOrientation
                )
            }.value
        }

        guard !Task.isCancelled else {
            return nil
        }
        attemptedThumbnailIDs.insert(asset.id)
        guard let result else {
            return nil
        }
        thumbnailCache.setObject(result, forKey: cacheKey)
        recordMeasuredRatio(result, for: asset)
        return result
    }

    private func recordMeasuredRatio(_ image: UIImage, for asset: ImportedAsset) {
        guard image.size.width > 0, image.size.height > 0 else {
            return
        }
        let ratio = image.size.width / image.size.height
        if measuredAspectRatios[asset.id] != ratio {
            measuredAspectRatios[asset.id] = ratio
        }
    }

    private func thumbnailCacheKey(
        for asset: ImportedAsset,
        maxPixel: Int
    ) -> NSString {
        "\(asset.fileName)#\(maxPixel)" as NSString
    }

    /// 截取本地视频首帧作为缩略图。
    nonisolated static func generateVideoThumbnail(
        url: URL,
        maxPixel: Int
    ) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        guard let (cgImage, _) = try? await generator.image(at: .zero) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// 在任意线程对磁盘上的图片做降采样（ImageIO 内部已避免全量解码），并在缺省 EXIF 时按元数据方向摆正。
    nonisolated static func downsample(
        url: URL,
        maxPixel: Int,
        fallbackEXIFOrientation: Int? = nil
    ) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        return downsample(
            source: source,
            maxPixel: maxPixel,
            fallbackEXIFOrientation: fallbackEXIFOrientation
        )
    }

    /// 对任意 `CGImageSource`（内存缩略图流或本地文件）统一做降采样与旋转纠正：
    /// 相机 `media/gallery/thumbnail` JPEG 流通常不带 EXIF Orientation（或固定为 1），
    /// 必须回退应用列表元数据 `Orientation`（与 LUMIX Lab `L5/j.java`、`C1559v.s1` 一致），否则竖拍会显示为横图。
    nonisolated static func downsample(
        source: CGImageSource,
        maxPixel: Int,
        fallbackEXIFOrientation: Int? = nil,
        trimLetterboxBars: Bool = false
    ) -> UIImage? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let embeddedOrientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard var cgImage = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            return nil
        }
        if trimLetterboxBars {
            cgImage = CameraThumbnailCropper.trimLetterboxBars(from: cgImage)
        }
        // ImageIO 已按内嵌 Orientation（2~8）自动转正时不再重复旋转；仅在内嵌缺失或为 1 时使用兜底方向。
        if (embeddedOrientation == nil || embeddedOrientation == 1),
           let fallbackEXIFOrientation,
           let uiOrientation = uiImageOrientation(fromEXIF: fallbackEXIFOrientation) {
            return UIImage(cgImage: cgImage, scale: 1, orientation: uiOrientation)
        }
        return UIImage(cgImage: cgImage)
    }

    nonisolated static func uiImageOrientation(fromEXIF exif: Int) -> UIImage.Orientation? {
        switch exif {
        case 2:
            return .upMirrored
        case 3:
            return .down
        case 4:
            return .downMirrored
        case 5:
            return .leftMirrored
        case 6:
            return .right
        case 7:
            return .rightMirrored
        case 8:
            return .left
        default:
            return nil
        }
    }

    /// 从图片文件头快速读取正立宽高比（不解码像素）。
    nonisolated static func measureImageAspectRatio(
        url: URL,
        fallbackEXIFOrientation: Int?
    ) -> Double? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              var height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0,
              height > 0 else {
            return nil
        }
        let embeddedOrientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue
        let effectiveOrientation = (embeddedOrientation != nil && embeddedOrientation != 1)
            ? embeddedOrientation
            : fallbackEXIFOrientation
        if let effectiveOrientation, (5...8).contains(effectiveOrientation) {
            swap(&width, &height)
        }
        return width / height
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              let stored = try? JSONDecoder().decode([ImportedAsset].self, from: data) else {
            return
        }
        assets = stored.filter { fileExists($0) }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(assets) else {
            return
        }
        defaults.set(data, forKey: storageKey)
    }
}

enum ImportedAssetError: LocalizedError {
    case fileMissing
    case photoLibraryDenied
    case photoLibrarySaveFailed
    case unsupportedLivePhoto

    var errorDescription: String? {
        switch self {
        case .fileMissing:
            return "本地文件不存在，可能已被清理。"
        case .photoLibraryDenied:
            return "尚未授予相册写入权限。"
        case .photoLibrarySaveFailed:
            return "写入系统相册失败。"
        case .unsupportedLivePhoto:
            return "当前系统不支持把这两个文件组合为实况照片。"
        }
    }
}
