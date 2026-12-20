import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

/// 视频转实况照片的纯时间模型。
///
/// 3 秒来自 Apple 对系统相机 Live Photo 拍摄行为的公开描述；PhotoKit 导入 API
/// 并没有声明这一硬限制，因此这里由 App 主动钳制，避免生成超出产品预期的片段。
struct LivePhotoSelection: Equatable {
    static let maximumDuration: TimeInterval = 3.0
    static let preferredMinimumDuration: TimeInterval = 0.5

    let sourceDuration: TimeInterval
    let start: TimeInterval
    let end: TimeInterval
    let cover: TimeInterval

    init(
        sourceDuration: TimeInterval,
        start: TimeInterval = 0,
        end: TimeInterval? = nil,
        cover: TimeInterval? = nil
    ) {
        let duration = Self.finite(sourceDuration, fallback: 0)
        let minimumSpan = Self.minimumSpan(for: duration)
        let safeStart = Self.clamp(
            Self.finite(start, fallback: 0),
            lower: 0,
            upper: max(0, duration - minimumSpan)
        )
        let requestedEnd = end.map { Self.finite($0, fallback: duration) }
            ?? min(duration, safeStart + Self.maximumDuration)
        let safeEnd = Self.clamp(
            requestedEnd,
            lower: safeStart + minimumSpan,
            upper: min(duration, safeStart + Self.maximumDuration)
        )
        let requestedCover = cover.map { Self.finite($0, fallback: (safeStart + safeEnd) / 2) }
            ?? ((safeStart + safeEnd) / 2)

        self.sourceDuration = duration
        self.start = safeStart
        self.end = safeEnd
        self.cover = Self.clamp(requestedCover, lower: safeStart, upper: safeEnd)
    }

    var duration: TimeInterval {
        max(0, end - start)
    }

    /// 封面在裁剪后视频中的相对位置。片段末尾留出极小安全区，
    /// 避免 AVAssetImageGenerator 在精确末尾采样失败。
    var coverOffset: TimeInterval {
        let safeUpper = max(0, duration - Self.frameDuration)
        return Self.clamp(cover - start, lower: 0, upper: safeUpper)
    }

    /// 起点移动时让终点跟随，保证用户能把窗口平移到视频任意位置，
    /// 同时终点永远不超出起点后 3 秒。
    func updatingStart(_ value: TimeInterval) -> LivePhotoSelection {
        let duration = sourceDuration
        let minimumSpan = Self.minimumSpan(for: duration)
        let safeStart = Self.clamp(
            Self.finite(value, fallback: start),
            lower: 0,
            upper: max(0, duration - minimumSpan)
        )
        let lowerEnd = safeStart + minimumSpan
        let upperEnd = min(duration, safeStart + Self.maximumDuration)
        let nextEnd = end >= lowerEnd && end <= upperEnd ? end : upperEnd
        return LivePhotoSelection(
            sourceDuration: sourceDuration,
            start: safeStart,
            end: nextEnd,
            cover: cover
        )
    }

    func updatingEnd(_ value: TimeInterval) -> LivePhotoSelection {
        LivePhotoSelection(
            sourceDuration: sourceDuration,
            start: start,
            end: value,
            cover: cover
        )
    }

    func updatingCover(_ value: TimeInterval) -> LivePhotoSelection {
        LivePhotoSelection(
            sourceDuration: sourceDuration,
            start: start,
            end: end,
            cover: value
        )
    }

    /// 拖动左裁切手柄：向右收缩时停在 `end - minimumSpan` 不误推终点；
    /// 向左拉出 3 秒窗口时让终点同步左移，保证窗口顺滑平移且始终不超过 3 秒。
    func trimmingStart(_ value: TimeInterval) -> LivePhotoSelection {
        guard isUsable else {
            return self
        }
        let minimumSpan = Self.minimumSpan(for: sourceDuration)
        let maxStart = max(0, end - minimumSpan)
        let safeStart = Self.clamp(
            Self.finite(value, fallback: start),
            lower: 0,
            upper: maxStart
        )
        let nextEnd = min(end, safeStart + Self.maximumDuration)
        return LivePhotoSelection(
            sourceDuration: sourceDuration,
            start: safeStart,
            end: nextEnd,
            cover: cover
        )
    }

    /// 拖动右裁切手柄：向左收缩时停在 `start + minimumSpan` 不误推起点；
    /// 向右拉出 3 秒窗口时让起点同步右移，便于在长视频中直接向后平移片段。
    func trimmingEnd(_ value: TimeInterval) -> LivePhotoSelection {
        guard isUsable else {
            return self
        }
        let minimumSpan = Self.minimumSpan(for: sourceDuration)
        let minEnd = min(sourceDuration, start + minimumSpan)
        let safeEnd = Self.clamp(
            Self.finite(value, fallback: end),
            lower: minEnd,
            upper: sourceDuration
        )
        let nextStart = max(start, safeEnd - Self.maximumDuration)
        return LivePhotoSelection(
            sourceDuration: sourceDuration,
            start: nextStart,
            end: safeEnd,
            cover: cover
        )
    }

    /// 将当前时长的裁切窗口整体平移到以 `center` 为中心，并把封面帧同步定位到点击处。
    func movingWindow(centeredAt center: TimeInterval) -> LivePhotoSelection {
        guard isUsable else {
            return self
        }
        let minimumSpan = Self.minimumSpan(for: sourceDuration)
        let span = Self.clamp(
            duration,
            lower: minimumSpan,
            upper: min(sourceDuration, Self.maximumDuration)
        )
        let safeCenter = Self.clamp(
            Self.finite(center, fallback: cover),
            lower: 0,
            upper: sourceDuration
        )
        let nextStart = Self.clamp(
            safeCenter - span / 2,
            lower: 0,
            upper: max(0, sourceDuration - span)
        )
        let nextEnd = min(sourceDuration, nextStart + span)
        let nextCover = Self.clamp(safeCenter, lower: nextStart, upper: nextEnd)
        return LivePhotoSelection(
            sourceDuration: sourceDuration,
            start: nextStart,
            end: nextEnd,
            cover: nextCover
        )
    }

    var isUsable: Bool {
        sourceDuration > 0 && duration > 0
    }

    static func minimumSpan(for sourceDuration: TimeInterval) -> TimeInterval {
        min(preferredMinimumDuration, max(0, sourceDuration))
    }

    private static let frameDuration: TimeInterval = 1.0 / 30.0

    private static func finite(_ value: TimeInterval, fallback: TimeInterval) -> TimeInterval {
        value.isFinite ? value : fallback
    }

    private static func clamp(
        _ value: TimeInterval,
        lower: TimeInterval,
        upper: TimeInterval
    ) -> TimeInterval {
        guard upper > lower else {
            return max(0, lower)
        }
        return min(max(value, lower), upper)
    }
}

struct LivePhotoVideoInfo {
    let duration: TimeInterval
    /// 已应用 preferredTransform 后的正立画面宽高比。
    let aspectRatio: CGFloat
}

struct PreparedLivePhoto {
    let imageURL: URL
    let videoURL: URL
    let assetIdentifier: String
    let duration: TimeInterval
    let coverOffset: TimeInterval
    let workingDirectory: URL
}

enum LivePhotoComposerError: LocalizedError {
    case invalidSource
    case noVideoTrack
    case segmentTooShort
    case exportFailed(String)
    case stillGenerationFailed
    case imageWriteFailed
    case videoWriteFailed(String)
    case livePhotoAssemblyFailed
    case validationFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidSource:
            return "视频文件无效或无法读取。"
        case .noVideoTrack:
            return "该文件不包含视频轨道。"
        case .segmentTooShort:
            return "所选片段太短，请重新选择起止位置。"
        case .exportFailed(let reason):
            return "视频片段导出失败：\(reason)"
        case .stillGenerationFailed:
            return "无法从所选位置截取封面帧。"
        case .imageWriteFailed:
            return "封面图片写入失败。"
        case .videoWriteFailed(let reason):
            return "实况视频封装失败：\(reason)"
        case .livePhotoAssemblyFailed:
            return "系统未能把封面与视频识别为实况照片。"
        case .validationFailed(let reason):
            return "实况照片校验失败：\(reason)"
        }
    }
}

/// 负责视频裁剪、封面抽取、Live Photo 元数据封装与结果校验。
///
/// 运行时零第三方依赖；元数据 key 集中在本文件，便于后续 iOS 版本升级时
/// 只改一处并做真机回归。
final class LivePhotoComposer {
    static let workingDirectoryPrefix = "LumixLivePhoto-"

    let workingDirectory: URL

    private let fileManager = FileManager.default

    init() {
        workingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                Self.workingDirectoryPrefix + UUID().uuidString,
                isDirectory: true
            )
    }

    /// 删除超过指定时间的异常退出遗留目录，避免长期占用临时空间。
    static func cleanupOrphanedDirectories(olderThan age: TimeInterval = 24 * 60 * 60) {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
        guard let urls = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-age)
        for url in urls where url.lastPathComponent.hasPrefix(workingDirectoryPrefix) {
            guard let values = try? url.resourceValues(
                forKeys: [.contentModificationDateKey, .isDirectoryKey]
            ),
            values.isDirectory == true,
            let modified = values.contentModificationDate,
            modified < cutoff else {
                continue
            }
            try? fileManager.removeItem(at: url)
        }
    }

    func cleanup() {
        try? fileManager.removeItem(at: workingDirectory)
    }

    /// 为 AirDrop 等基于文件的分享通道组装 `.pvt` 实况包目录（`com.apple.live-photo-bundle`）。
    /// 优先硬链接已生成的封面图与配对 MOV（零额外拷贝），随 `workingDirectory` 一并清理。
    func makeLivePhotoBundle(from prepared: PreparedLivePhoto) -> URL? {
        let bundleURL = workingDirectory
            .appendingPathComponent("IMG_\(prepared.assetIdentifier).pvt", isDirectory: true)
        if fileManager.fileExists(atPath: bundleURL.path) {
            return bundleURL
        }
        do {
            try fileManager.createDirectory(at: bundleURL, withIntermediateDirectories: true)
            let destImageURL = bundleURL.appendingPathComponent(prepared.imageURL.lastPathComponent)
            let destVideoURL = bundleURL.appendingPathComponent(prepared.videoURL.lastPathComponent)
            try linkOrCopyItem(from: prepared.imageURL, to: destImageURL)
            try linkOrCopyItem(from: prepared.videoURL, to: destVideoURL)

            let metadata: [String: Any] = [
                "PFVideoComplementMetadataVersionKey": "1"
            ]
            let plistData = try PropertyListSerialization.data(
                fromPropertyList: metadata,
                format: .xml,
                options: 0
            )
            try plistData.write(
                to: bundleURL.appendingPathComponent("metadata.plist"),
                options: .atomic
            )
            return bundleURL
        } catch {
            try? fileManager.removeItem(at: bundleURL)
            return nil
        }
    }

    /// 从封面文件生成轻量缩略图，供系统分享弹窗顶部 `LPLinkMetadata` 立即展示真实画面，
    /// 避免把 4K HEIC 全尺寸解码进内存或显示空白占位图。
    static func makeCoverPreviewImage(
        from imageURL: URL,
        maxPixel: CGFloat = 512
    ) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            return UIImage(contentsOfFile: imageURL.path)
        }
        return UIImage(cgImage: cgImage)
    }

    private func linkOrCopyItem(from source: URL, to destination: URL) throws {
        try? fileManager.removeItem(at: destination)
        do {
            try fileManager.linkItem(at: source, to: destination)
        } catch {
            try fileManager.copyItem(at: source, to: destination)
        }
    }

    static func videoInfo(for url: URL) async throws -> LivePhotoVideoInfo {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        guard duration.seconds.isFinite, duration.seconds > 0 else {
            throw LivePhotoComposerError.invalidSource
        }
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw LivePhotoComposerError.noVideoTrack
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let transform = try await videoTrack.load(.preferredTransform)
        let transformed = naturalSize.applying(transform)
        let width = abs(transformed.width)
        let height = abs(transformed.height)
        let aspectRatio = width > 0 && height > 0 ? width / height : 16.0 / 9.0
        return LivePhotoVideoInfo(
            duration: duration.seconds,
            aspectRatio: aspectRatio
        )
    }

    static func thumbnail(
        for url: URL,
        at seconds: TimeInterval,
        maxPixel: CGFloat = 320
    ) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let duration = try? await asset.load(.duration)
        let safeSeconds = min(
            max(0, seconds),
            max(0, (duration?.seconds ?? seconds) - (1.0 / 30.0))
        )
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = CMTime(seconds: safeSeconds, preferredTimescale: 600)
        guard let cgImage = try? await generator.image(at: time).image else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// 批量生成时间轴缩略图条：复用同一个 `AVAssetImageGenerator` 并放宽关键帧容差，
    /// 避免为底部小图解码完整 4K/6K HEVC GOP 导致卡顿或内存飙升。
    static func filmstripThumbnails(
        for url: URL,
        in range: ClosedRange<TimeInterval>,
        count: Int,
        maxPixel: CGFloat = 180,
        onFrame: @escaping @MainActor (Int, UIImage) -> Void
    ) async {
        let span = range.upperBound - range.lowerBound
        guard count > 0, span.isFinite, span > 0 else {
            return
        }
        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration))?.seconds
        guard !Task.isCancelled else {
            return
        }
        let safeMaxTime = max(
            0,
            (duration.flatMap { $0.isFinite ? $0 : nil } ?? range.upperBound) - (1.0 / 30.0)
        )

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        let step = span / Double(count)
        let toleranceSeconds = min(0.25, max(0.05, step * 0.4))
        let tolerance = CMTime(seconds: toleranceSeconds, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        for index in 0..<count {
            guard !Task.isCancelled else {
                return
            }
            let fraction = (Double(index) + 0.5) / Double(count)
            let target = min(
                max(0, range.lowerBound + fraction * span),
                safeMaxTime
            )
            let time = CMTime(seconds: target, preferredTimescale: 600)
            guard let cgImage = try? await generator.image(at: time).image else {
                continue
            }
            guard !Task.isCancelled else {
                return
            }
            await onFrame(index, UIImage(cgImage: cgImage))
        }
    }

    func prepare(
        sourceURL: URL,
        selection: LivePhotoSelection,
        includeAudio: Bool = true,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> PreparedLivePhoto {
        try Task.checkCancellation()
        try fileManager.createDirectory(
            at: workingDirectory,
            withIntermediateDirectories: true
        )

        let info = try await Self.videoInfo(for: sourceURL)
        let normalized = LivePhotoSelection(
            sourceDuration: info.duration,
            start: selection.start,
            end: selection.end,
            cover: selection.cover
        )
        guard normalized.isUsable, normalized.duration >= min(0.1, info.duration) else {
            throw LivePhotoComposerError.segmentTooShort
        }

        let identifier = UUID().uuidString
        let latestSafeCover = max(
            normalized.start,
            min(normalized.end, info.duration - (1.0 / 30.0))
        )
        let actualCover = min(max(normalized.cover, normalized.start), latestSafeCover)
        let actualCoverOffset = min(
            max(actualCover - normalized.start, 0),
            max(0, normalized.duration - (1.0 / 30.0))
        )

        progress(0.03)
        let trimmedURL = try await exportSegment(
            sourceURL: sourceURL,
            selection: normalized,
            to: workingDirectory
        )
        try Task.checkCancellation()

        progress(0.58)
        let imageURL = try await writeCoverImage(
            sourceURL: sourceURL,
            at: actualCover,
            identifier: identifier
        )
        try Task.checkCancellation()

        progress(0.72)
        let videoURL = workingDirectory
            .appendingPathComponent("IMG_\(identifier).mov")
        let markerOffset = try await remuxVideo(
            sourceURL: trimmedURL,
            identifier: identifier,
            coverOffset: actualCoverOffset,
            maximumDuration: normalized.duration,
            includeAudio: includeAudio,
            to: videoURL
        )
        try Task.checkCancellation()

        progress(0.94)
        try await validatePair(
            imageURL: imageURL,
            videoURL: videoURL,
            identifier: identifier,
            expectedMaximumDuration: normalized.duration,
            expectedCoverOffset: markerOffset,
            includeAudio: includeAudio
        )
        progress(1)

        return PreparedLivePhoto(
            imageURL: imageURL,
            videoURL: videoURL,
            assetIdentifier: identifier,
            duration: normalized.duration,
            coverOffset: markerOffset,
            workingDirectory: workingDirectory
        )
    }

    func makeLivePhoto(from prepared: PreparedLivePhoto) async throws -> PHLivePhoto {
        try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var hasResumed = false
            @discardableResult
            func finish(_ result: Result<PHLivePhoto, Error>) -> Bool {
                lock.lock()
                guard !hasResumed else {
                    lock.unlock()
                    return false
                }
                hasResumed = true
                lock.unlock()

                switch result {
                case .success(let livePhoto):
                    continuation.resume(returning: livePhoto)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
                return true
            }

            let requestID = PHLivePhoto.request(
                withResourceFileURLs: [prepared.imageURL, prepared.videoURL],
                placeholderImage: nil,
                targetSize: .zero,
                contentMode: .aspectFit
            ) { livePhoto, info in
                let isDegraded = (info[PHLivePhotoInfoIsDegradedKey] as? Bool)
                    ?? (info[PHLivePhotoInfoIsDegradedKey] as? NSNumber)?.boolValue
                    ?? false
                let requestError = info[PHLivePhotoInfoErrorKey] as? Error

                // 错误回调可能和 degraded / final 回调交错到达；先处理错误，
                // 再过滤 degraded，避免任务永远不返回。
                if let requestError {
                    finish(.failure(requestError))
                    return
                }
                guard !isDegraded else {
                    return
                }

                // PHLivePhoto.request 的 final 回调在部分系统版本会重复投递；
                // CheckedContinuation 二次 resume 会直接触发运行时崩溃。
                if let livePhoto {
                    finish(.success(livePhoto))
                } else {
                    finish(
                        .failure(LivePhotoComposerError.livePhotoAssemblyFailed)
                    )
                }
            }

            // PHLivePhoto 在损坏容器上可能既不回调 final，也不回调 error。
            // 超时后主动取消请求，避免生成任务和临时目录永久悬挂。
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) {
                let didTimeout = finish(
                    .failure(LivePhotoComposerError.livePhotoAssemblyFailed)
                )
                if didTimeout {
                    PHLivePhoto.cancelRequest(withRequestID: requestID)
                }
            }
        }
    }

    // MARK: - 片段裁剪

    private func exportSegment(
        sourceURL: URL,
        selection: LivePhotoSelection,
        to directory: URL
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        let start = CMTime(seconds: selection.start, preferredTimescale: 600)
        let duration = CMTime(seconds: selection.duration, preferredTimescale: 600)
        let range = CMTimeRange(start: start, duration: duration)
        let presets = [
            AVAssetExportPresetPassthrough,
            AVAssetExportPresetHEVCHighestQuality,
            AVAssetExportPresetHighestQuality
        ]
        var lastError: Error?

        for (index, preset) in presets.enumerated() {
            try Task.checkCancellation()
            let outputURL = directory.appendingPathComponent(
                "clip-\(index)-\(UUID().uuidString).mov"
            )
            do {
                try await runExport(
                    asset: asset,
                    preset: preset,
                    range: range,
                    to: outputURL
                )
                let exportedDuration = try await AVURLAsset(url: outputURL).load(.duration)
                guard exportedDuration.seconds.isFinite,
                      exportedDuration.seconds > 0.05 else {
                    throw LivePhotoComposerError.exportFailed("导出的片段为空。")
                }
                return outputURL
            } catch {
                try? fileManager.removeItem(at: outputURL)
                lastError = error
            }
        }

        throw LivePhotoComposerError.exportFailed(
            lastError?.localizedDescription ?? "没有可用的导出预设。"
        )
    }

    private func runExport(
        asset: AVAsset,
        preset: String,
        range: CMTimeRange,
        to outputURL: URL
    ) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw LivePhotoComposerError.exportFailed("无法创建导出会话。")
        }
        guard session.supportedFileTypes.contains(.mov) else {
            throw LivePhotoComposerError.exportFailed("导出会话不支持 MOV 容器。")
        }
        try? fileManager.removeItem(at: outputURL)
        session.outputURL = outputURL
        session.outputFileType = .mov
        session.timeRange = range
        session.shouldOptimizeForNetworkUse = false

        try Task.checkCancellation()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                session.exportAsynchronously {
                    continuation.resume()
                }
            }
        } onCancel: {
            session.cancelExport()
        }

        if Task.isCancelled {
            throw CancellationError()
        }
        switch session.status {
        case .completed:
            return
        case .cancelled:
            throw CancellationError()
        default:
            throw LivePhotoComposerError.exportFailed(
                session.error?.localizedDescription ?? "未知导出错误。"
            )
        }
    }

    // MARK: - 封面帧

    private func writeCoverImage(
        sourceURL: URL,
        at seconds: TimeInterval,
        identifier: String
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.dynamicRangePolicy = .matchSource
        // 相机 6K / Open Gate 视频直接解出全尺寸帧时，CGImage + HEIC
        // 编码会瞬时占用数百 MB；Live Photo 静态图本身通常约 12MP，
        // 因此限制长边并保持视频轨原始分辨率，优先避免 jetsam 闪退。
        generator.maximumSize = CGSize(width: 4096, height: 4096)

        let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        let cgImage: CGImage
        do {
            cgImage = try await generator.image(at: time).image
        } catch {
            throw LivePhotoComposerError.stillGenerationFailed
        }

        let heicURL = workingDirectory
            .appendingPathComponent("IMG_\(identifier).heic")
        if writeImage(
            cgImage,
            to: heicURL,
            type: UTType.heic.identifier as CFString,
            identifier: identifier
        ), imageHasIdentifier(heicURL, identifier: identifier) {
            return heicURL
        }
        try? fileManager.removeItem(at: heicURL)

        let jpegURL = workingDirectory
            .appendingPathComponent("IMG_\(identifier).jpg")
        guard writeImage(
            cgImage,
            to: jpegURL,
            type: UTType.jpeg.identifier as CFString,
            identifier: identifier
        ), imageHasIdentifier(jpegURL, identifier: identifier) else {
            throw LivePhotoComposerError.imageWriteFailed
        }
        return jpegURL
    }

    private func writeImage(
        _ image: CGImage,
        to url: URL,
        type: CFString,
        identifier: String
    ) -> Bool {
        try? fileManager.removeItem(at: url)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            type,
            1,
            nil
        ) else {
            return false
        }

        let makerApple: [String: Any] = ["17": identifier]

        let properties: [CFString: Any] = [
            kCGImagePropertyMakerAppleDictionary: makerApple,
            kCGImageDestinationLossyCompressionQuality: 0.92,
            kCGImageDestinationOptimizeColorForSharing: false
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }

    private func imageHasIdentifier(_ url: URL, identifier: String) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let makerApple = properties[kCGImagePropertyMakerAppleDictionary] as? [String: Any] else {
            return false
        }
        return (makerApple["17"] as? String) == identifier
    }

    // MARK: - 配对 MOV

    private func remuxVideo(
        sourceURL: URL,
        identifier: String,
        coverOffset: TimeInterval,
        maximumDuration: TimeInterval,
        includeAudio: Bool,
        to outputURL: URL
    ) async throws -> TimeInterval {
        let asset = AVURLAsset(url: sourceURL)
        let sourceDuration = try await asset.load(.duration)
        let targetDuration = CMTimeMinimum(
            sourceDuration,
            CMTime(seconds: maximumDuration, preferredTimescale: 600)
        )
        guard targetDuration.seconds.isFinite, targetDuration.seconds > 0.05 else {
            throw LivePhotoComposerError.videoWriteFailed("裁剪后的视频为空。")
        }

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw LivePhotoComposerError.noVideoTrack
        }
        let audioTracks: [AVAssetTrack]
        if includeAudio {
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
        } else {
            audioTracks = []
        }

        try? fileManager.removeItem(at: outputURL)
        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: asset)
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        } catch {
            throw LivePhotoComposerError.videoWriteFailed(error.localizedDescription)
        }
        reader.timeRange = CMTimeRange(start: .zero, duration: targetDuration)
        writer.metadata = [Self.contentIdentifierItem(identifier)]

        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            throw LivePhotoComposerError.videoWriteFailed("视频轨道无法读取。")
        }
        reader.add(videoOutput)

        let videoHint = (try? await videoTrack.load(.formatDescriptions))?.first
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: videoHint
        )
        videoInput.expectsMediaDataInRealTime = false
        if let transform = try? await videoTrack.load(.preferredTransform) {
            videoInput.transform = transform
        }
        guard writer.canAdd(videoInput) else {
            throw LivePhotoComposerError.videoWriteFailed("视频轨道无法写入。")
        }
        writer.add(videoInput)

        // 静音需要从配对 MOV 中彻底省略音频轨，而不是把音量写成 0。
        var audioPair: (output: AVAssetReaderTrackOutput, input: AVAssetWriterInput)?
        if let audioTrack = audioTracks.first {
            let audioOutput = AVAssetReaderTrackOutput(
                track: audioTrack,
                outputSettings: nil
            )
            audioOutput.alwaysCopiesSampleData = false
            let audioHint = (try? await audioTrack.load(.formatDescriptions))?.first
            let audioInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: nil,
                sourceFormatHint: audioHint
            )
            audioInput.expectsMediaDataInRealTime = false
            if reader.canAdd(audioOutput), writer.canAdd(audioInput) {
                reader.add(audioOutput)
                writer.add(audioInput)
                audioPair = (audioOutput, audioInput)
            }
        }

        let metadataInput = try Self.makeStillImageTimeInput()
        guard writer.canAdd(metadataInput) else {
            throw LivePhotoComposerError.videoWriteFailed("实况元数据轨道无法写入。")
        }
        writer.add(metadataInput)
        // 部分 iOS 版本要求 adaptor 的 input 已经挂到 writer，再创建 adaptor。
        let metadataAdaptor = AVAssetWriterInputMetadataAdaptor(
            assetWriterInput: metadataInput
        )

        guard writer.startWriting() else {
            throw LivePhotoComposerError.videoWriteFailed(
                writer.error?.localizedDescription ?? "写入无法开始。"
            )
        }
        guard reader.startReading() else {
            writer.cancelWriting()
            throw LivePhotoComposerError.videoWriteFailed(
                reader.error?.localizedDescription ?? "读取无法开始。"
            )
        }
        var didCompleteWriting = false
        defer {
            if !didCompleteWriting {
                if reader.status == .reading {
                    reader.cancelReading()
                }
                if writer.status == .writing {
                    writer.cancelWriting()
                }
            }
        }
        writer.startSession(atSourceTime: .zero)

        let safeCoverOffset = min(
            max(0, coverOffset),
            max(0, targetDuration.seconds - (1.0 / 30.0))
        )
        let markerTime = CMTime(seconds: safeCoverOffset, preferredTimescale: 600)
        let markerGroup = AVTimedMetadataGroup(
            items: [Self.stillImageTimeItem()],
            timeRange: CMTimeRange(
                start: markerTime,
                duration: CMTime(value: 1, timescale: 30)
            )
        )
        try await waitUntilReady(
            metadataAdaptor.assetWriterInput,
            writer: writer,
            label: "实况元数据轨"
        )
        guard metadataAdaptor.append(markerGroup) else {
            reader.cancelReading()
            writer.cancelWriting()
            throw LivePhotoComposerError.videoWriteFailed(
                writer.error?.localizedDescription ?? "封面时间标记写入失败。"
            )
        }
        metadataAdaptor.assetWriterInput.markAsFinished()

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.copySamples(
                    from: videoOutput,
                    to: videoInput,
                    writer: writer,
                    queueLabel: "com.lumixgeo.livephoto.video"
                )
            }
            if let audioPair {
                group.addTask {
                    await self.copySamples(
                        from: audioPair.output,
                        to: audioPair.input,
                        writer: writer,
                        queueLabel: "com.lumixgeo.livephoto.audio"
                    )
                }
            }
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw LivePhotoComposerError.videoWriteFailed(
                reader.error?.localizedDescription ?? "读取视频失败。"
            )
        }
        guard writer.status == .writing else {
            throw LivePhotoComposerError.videoWriteFailed(
                writer.error?.localizedDescription ?? "写入视频失败。"
            )
        }

        writer.endSession(atSourceTime: targetDuration)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw LivePhotoComposerError.videoWriteFailed(
                writer.error?.localizedDescription ?? "完成写入失败。"
            )
        }
        didCompleteWriting = true
        return safeCoverOffset
    }

    private func copySamples(
        from output: AVAssetReaderOutput,
        to input: AVAssetWriterInput,
        writer: AVAssetWriter,
        queueLabel: String
    ) async {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: queueLabel)
            var finished = false
            input.requestMediaDataWhenReady(on: queue) {
                guard !finished else {
                    return
                }
                while input.isReadyForMoreMediaData {
                    guard writer.status == .writing else {
                        finished = true
                        continuation.resume()
                        return
                    }
                    guard let sample = output.copyNextSampleBuffer() else {
                        finished = true
                        if writer.status == .writing {
                            input.markAsFinished()
                        }
                        continuation.resume()
                        return
                    }
                    guard input.append(sample) else {
                        finished = true
                        if writer.status == .writing {
                            input.markAsFinished()
                        }
                        continuation.resume()
                        return
                    }
                }
            }
        }
    }

    /// 元数据 adaptor 在 writer 刚启动时可能尚未 ready；直接 append 在部分
    /// iOS 版本会触发 AVFoundation 内部断言。这里等待 ready，并保留超时，
    /// 避免异常输入把生成流程永久挂住。
    private func waitUntilReady(
        _ input: AVAssetWriterInput,
        writer: AVAssetWriter,
        label: String
    ) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else {
                throw LivePhotoComposerError.videoWriteFailed(
                    "\(label)写入前视频封装已失败：\(writer.error?.localizedDescription ?? "未知错误")"
                )
            }
            guard Date() < deadline else {
                throw LivePhotoComposerError.videoWriteFailed("\(label)等待写入超时。")
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private static func contentIdentifierItem(_ identifier: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        // AVAssetWriter 的不同写入路径可能分别读取 key/keySpace 与
        // identifier。只设置其中一套在部分 iOS 版本会触发 Objective-C
        // 异常；这里与已验证的 Lively 实现保持一致，三套字段都指向同一个
        // mdta key。
        item.keySpace = .quickTimeMetadata
        item.key = "com.apple.quicktime.content.identifier" as NSString
        item.identifier = .quickTimeMetadataContentIdentifier
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        item.value = identifier as NSString
        return item
    }

    private static func stillImageTimeItem() -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        // still-image-time 没有公开具名常量。元数据轨的 format hint 是按
        // mdta/<key> 注册的，item 必须同时带 key/keySpace 与 identifier，
        // 否则 AVAssetWriterInputMetadataAdaptor 可能因格式不匹配抛异常。
        item.keySpace = .quickTimeMetadata
        item.key = "com.apple.quicktime.still-image-time" as NSString
        item.identifier = AVMetadataIdentifier(
            rawValue: "mdta/com.apple.quicktime.still-image-time"
        )
        item.dataType = "com.apple.metadata.datatype.int8"
        item.value = NSNumber(value: Int8(0))
        return item
    }

    private static func makeStillImageTimeInput() throws -> AVAssetWriterInput {
        let specification: [CFString: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier:
                "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType:
                "com.apple.metadata.datatype.int8"
        ]
        var formatDescription: CMMetadataFormatDescription?
        let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [specification] as CFArray,
            formatDescriptionOut: &formatDescription
        )
        guard status == noErr, let formatDescription else {
            throw LivePhotoComposerError.videoWriteFailed("无法创建实况元数据格式。")
        }
        let input = AVAssetWriterInput(
            mediaType: .metadata,
            outputSettings: nil,
            sourceFormatHint: formatDescription
        )
        input.expectsMediaDataInRealTime = false
        return input
    }

    // MARK: - 结果校验

    private func validatePair(
        imageURL: URL,
        videoURL: URL,
        identifier: String,
        expectedMaximumDuration: TimeInterval,
        expectedCoverOffset: TimeInterval,
        includeAudio: Bool
    ) async throws {
        guard imageHasIdentifier(imageURL, identifier: identifier) else {
            throw LivePhotoComposerError.validationFailed("封面缺少配对标识。")
        }

        let asset = AVURLAsset(url: videoURL)
        let metadata = try await asset.load(.metadata)
        let contentIdentifier = metadata.first { item in
            item.identifier == .quickTimeMetadataContentIdentifier
                || (item.key as? String) == "com.apple.quicktime.content.identifier"
        }
        let loadedIdentifier = try? await contentIdentifier?.load(.stringValue)
        let videoIdentifier = loadedIdentifier
            ?? ((contentIdentifier?.value as? NSString) as String?)
        guard videoIdentifier == identifier else {
            throw LivePhotoComposerError.validationFailed("视频配对标识缺失或不一致。")
        }

        let metadataTracks = try await asset.loadTracks(withMediaType: .metadata)
        guard let metadataTrack = metadataTracks.first else {
            throw LivePhotoComposerError.validationFailed("视频缺少封面时间元数据轨。")
        }
        let marker = try readStillImageTimeMarker(from: asset, track: metadataTrack)
        guard marker.isPresent else {
            throw LivePhotoComposerError.validationFailed(
                "视频缺少 still-image-time 封面时间标记。"
            )
        }
        guard abs(marker.seconds - expectedCoverOffset) <= 0.05 else {
            throw LivePhotoComposerError.validationFailed("封面时间标记与所选帧不一致。")
        }

        if !includeAudio {
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            guard audioTracks.isEmpty else {
                throw LivePhotoComposerError.validationFailed("静音实况仍包含音频轨。")
            }
        }

        let duration = try await asset.load(.duration)
        guard duration.seconds.isFinite,
              duration.seconds > 0,
              duration.seconds <= expectedMaximumDuration + 0.05,
              duration.seconds <= LivePhotoSelection.maximumDuration + 0.05 else {
            throw LivePhotoComposerError.validationFailed("视频时长超出 3 秒上限。")
        }
    }

    private func readStillImageTimeMarker(
        from asset: AVAsset,
        track: AVAssetTrack
    ) throws -> (isPresent: Bool, seconds: TimeInterval) {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw LivePhotoComposerError.validationFailed(
                "无法读取封面时间元数据：\(error.localizedDescription)"
            )
        }

        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else {
            throw LivePhotoComposerError.validationFailed("无法读取封面时间元数据轨。")
        }
        reader.add(output)
        // AVAssetReaderOutputMetadataAdaptor 必须在 reader.startReading() 之前创建；
        // 否则 AVFoundation 会直接抛出未捕获的 NSInvalidArgumentException 导致闪退。
        let adaptor = AVAssetReaderOutputMetadataAdaptor(
            assetReaderTrackOutput: output
        )
        guard reader.startReading() else {
            throw LivePhotoComposerError.validationFailed(
                reader.error?.localizedDescription ?? "封面时间元数据读取失败。"
            )
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }
        let expectedIdentifier = AVMetadataIdentifier(
            rawValue: "mdta/com.apple.quicktime.still-image-time"
        )
        while let group = adaptor.nextTimedMetadataGroup() {
            let hasMarker = group.items.contains { item in
                item.identifier == expectedIdentifier
                    || (item.key as? String) == "com.apple.quicktime.still-image-time"
            }
            guard hasMarker else {
                continue
            }
            let seconds = group.timeRange.start.seconds
            guard seconds.isFinite else {
                throw LivePhotoComposerError.validationFailed(
                    "封面时间标记的时间戳无效。"
                )
            }
            return (true, seconds)
        }

        if reader.status == .failed {
            throw LivePhotoComposerError.validationFailed(
                reader.error?.localizedDescription ?? "封面时间元数据读取失败。"
            )
        }
        return (false, 0)
    }
}
