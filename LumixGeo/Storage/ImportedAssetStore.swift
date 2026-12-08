import Combine
import Foundation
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

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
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
        assets.removeAll { $0.id == asset.id }
        persist()
    }

    func removeAll() {
        for asset in assets {
            try? fileManager.removeItem(at: fileURL(for: asset))
        }
        assets.removeAll()
        persist()
    }

    /// 保存到 iOS 系统相册（需要 `NSPhotoLibraryAddUsageDescription`）。
    func saveToPhotoLibrary(
        _ asset: ImportedAsset,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let url = fileURL(for: asset)
        guard fileManager.fileExists(atPath: url.path) else {
            completion(.failure(ImportedAssetError.fileMissing))
            return
        }

        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in
                    completion(.failure(ImportedAssetError.photoLibraryDenied))
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: url, options: nil)
            }) { success, error in
                Task { @MainActor in
                    if success {
                        self?.markSavedToPhotoLibrary(asset)
                        completion(.success(()))
                    } else {
                        completion(.failure(
                            error ?? ImportedAssetError.photoLibrarySaveFailed
                        ))
                    }
                }
            }
        }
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
