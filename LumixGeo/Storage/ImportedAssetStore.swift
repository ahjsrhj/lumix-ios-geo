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

    var cameraMediaType: CameraMediaType? {
        CameraMediaType(rawValue: mediaType)
    }
}

/// 已导入文件的本地清单与文件管理。
@MainActor
final class ImportedAssetStore: ObservableObject {
    @Published private(set) var assets: [ImportedAsset] = []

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
        captureDate: String? = nil
    ) -> ImportedAsset {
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
                captureDate: captureDate ?? updated.captureDate
            )
            assets[index] = updated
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
            captureDate: captureDate
        )
        assets.insert(asset, at: 0)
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
        assets.removeAll { $0.id == asset.id }
        persist()
    }

    func removeAll() {
        for asset in assets {
            try? fileManager.removeItem(at: fileURL(for: asset))
        }
        thumbnailCache.removeAllObjects()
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

    /// 异步生成并缓存网格缩略图（支持图片降采样与视频首帧截取）。
    func thumbnailImage(
        for asset: ImportedAsset,
        maxPixel: Int = 480
    ) async -> UIImage? {
        let cacheKey = thumbnailCacheKey(for: asset, maxPixel: maxPixel)
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return cached
        }

        let url = fileURL(for: asset)
        let isVideo = asset.cameraMediaType?.isVideo == true
        let result: UIImage?
        if isVideo {
            result = await Self.generateVideoThumbnail(url: url, maxPixel: maxPixel)
        } else {
            result = await Task.detached(priority: .userInitiated) {
                Self.downsample(url: url, maxPixel: maxPixel)
            }.value
        }

        guard !Task.isCancelled, let result else {
            return nil
        }
        thumbnailCache.setObject(result, forKey: cacheKey)
        return result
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

    /// 在任意线程对磁盘上的图片做降采样（ImageIO 内部已避免全量解码）。
    nonisolated static func downsample(url: URL, maxPixel: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            return nil
        }
        return UIImage(cgImage: image)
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

    var errorDescription: String? {
        switch self {
        case .fileMissing:
            return "本地文件不存在，可能已被清理。"
        case .photoLibraryDenied:
            return "尚未授予相册写入权限。"
        case .photoLibrarySaveFailed:
            return "写入系统相册失败。"
        }
    }
}
