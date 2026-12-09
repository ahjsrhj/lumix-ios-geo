import Combine
import Foundation
import ImageIO
import UIKit

/// 预览图来源：用于区分普通网格缩略图、相机高清预览缩略图与原图回退。
enum PreviewImageSource: Equatable {
    case thumbnail
    case hdPreview
    case original

    var displayName: String {
        switch self {
        case .thumbnail:
            return "缩略图"
        case .hdPreview:
            return "高清预览"
        case .original:
            return "原图"
        }
    }
}

struct PreviewImageResult {
    let image: UIImage?
    let source: PreviewImageSource
}

/// 临时目录分享批次（不进入系统相册与本地已导入清单，分享完成后清理）。
struct PreparedShareBatch: Identifiable, Equatable {
    let id = UUID()
    let directory: URL
    let fileURLs: [URL]
}

/// 相册浏览与下载业务层：懒加载分页（首屏 20 张从新到旧）、缩略图离线程解码缓存、
/// 预览高清/原图回退、批量下载与临时目录 AirDrop 分享。
@MainActor
final class CameraAlbumService: ObservableObject {
    static let defaultPageSize = 20
    private static let shareDirectoryPrefix = "LumixShare-"
    private static let previewTempPrefix = "LumixPreview-"
    private static let maxClientFilterScanPages = 5

    let httpClient: CameraHTTPSClient
    let wifiManager: CameraWiFiManager
    let importedStore: ImportedAssetStore
    let eventLog: EventLogStore

    @Published private(set) var currentSD: String?
    @Published private(set) var availableSlots: [String] = ["SD1", "SD2", "SSD"]
    @Published private(set) var totalCount = 0
    @Published private(set) var items: [CameraGalleryItem] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var isLoadingMore = false
    /// 列表已返回但缩略图仍在拉取中。
    @Published private(set) var isLoadingThumbnails = false
    @Published private(set) var lastError: String?
    @Published private(set) var filter: CameraGalleryFilter = .all
    @Published private(set) var downloadProgress: [String: Double] = [:]
    @Published private(set) var activeDownloads: Set<String> = []
    /// 批量下载整体进度（0...1），`nil` 表示当前没有批量任务。
    @Published private(set) var batchProgress: Double?
    /// 批量下载结果摘要（供 UI 展示与通知使用）。
    @Published private(set) var batchSummary: BatchDownloadSummary?
    /// 临时分享下载进度（0...1），`nil` 表示当前没有分享下载任务。
    @Published private(set) var shareProgress: Double?
    /// 临时分享准备状态文案（例如“正在准备分享 2/5…”）。
    @Published private(set) var shareStatusText: String?
    /// 待展示的 App 内 toast（下载 / 分享 / 错误），由视图层消费后自动消失。
    @Published var toast: ToastMessage?

    private let pageSize: Int
    private var nextStartIndex: Int?
    private var loadGeneration: UInt64 = 0
    private let gridImageCache = NSCache<NSString, UIImage>()
    private let previewImageCache = NSCache<NSString, UIImage>()
    private let thumbnailSemaphore = AsyncSemaphore(value: 4)
    private let fileManager = FileManager.default
    /// 正在拉取中的缩略图数量。
    private var pendingThumbnailCount = 0

    init(
        httpClient: CameraHTTPSClient,
        wifiManager: CameraWiFiManager,
        importedStore: ImportedAssetStore,
        eventLog: EventLogStore,
        pageSize: Int = CameraAlbumService.defaultPageSize
    ) {
        self.httpClient = httpClient
        self.wifiManager = wifiManager
        self.importedStore = importedStore
        self.eventLog = eventLog
        self.pageSize = max(1, pageSize)
        gridImageCache.countLimit = 300
        previewImageCache.countLimit = 24
        cleanupOrphanedTempDirectories()
    }

    var canLoadMore: Bool {
        guard let nextStartIndex else {
            return false
        }
        return nextStartIndex > 0
    }

    // MARK: - 卡槽与分页（首屏 20 张从新到旧懒加载）

    /// 切卡：S9 刚切入 Wi-Fi 时卡目录初始化可能延迟，最多退避重试 5 次（与 LUMIX Lab 一致）。
    func selectSD(_ slot: String) async {
        loadGeneration &+= 1
        isLoading = true
        defer {
            isLoading = false
        }

        var attempt = 0
        var lastFailure: Error?
        while attempt < 5 {
            do {
                try await httpClient.setCurrentSD(slot)
                currentSD = slot
                lastError = nil
                eventLog.log("已切换相机存储卡为 \(slot)。", category: "相册")
                await reload()
                return
            } catch {
                lastFailure = error
                attempt += 1
                if attempt < 5 {
                    try? await Task.sleep(
                        nanoseconds: UInt64(attempt) * 400_000_000
                    )
                }
            }
        }
        lastError = "切换存储卡失败：\(lastFailure?.localizedDescription ?? "未知错误")"
    }

    /// 刷新最新列表。
    ///
    /// - Parameter preservingExisting: 下拉刷新时设为 `true`，保留现有缩略图网格直到新数据返回，避免闪烁空屏。
    func reload(preservingExisting: Bool = false) async {
        loadGeneration &+= 1
        let generation = loadGeneration

        if preservingExisting && !items.isEmpty {
            isRefreshing = true
        } else {
            isLoading = true
            items = []
            nextStartIndex = nil
        }
        defer {
            if generation == loadGeneration {
                isLoading = false
                isRefreshing = false
            }
        }

        do {
            let count = try await httpClient.fetchCount(rating: filter.ratingQuery)
            guard generation == loadGeneration else {
                return
            }
            totalCount = count
            guard count > 0 else {
                items = []
                nextStartIndex = 0
                lastError = nil
                return
            }

            let collected = try await fetchFilteredPages(
                startingCursor: count,
                existingIDs: [],
                generation: generation
            )
            guard generation == loadGeneration else {
                return
            }
            items = collected.items
            nextStartIndex = collected.nextCursor
            lastError = nil
        } catch {
            guard generation == loadGeneration else {
                return
            }
            lastError = error.localizedDescription
            eventLog.log(
                "加载相册列表失败：\(error.localizedDescription)",
                level: .error,
                category: "相册"
            )
        }
    }

    /// 鉴权成功后首次进入相册时自动加载首屏 20 张最新照片。
    func loadInitialIfNeeded() async {
        guard !isLoading, !isRefreshing, items.isEmpty else {
            return
        }
        eventLog.log("相册鉴权已完成，开始加载相机卡最新 \(pageSize) 项。", category: "相册")
        if currentSD == nil {
            let insertedSlot = wifiManager.sessionManager.sdCardSlots
                .first(where: { $0.isInserted && availableSlots.contains($0.name) })?.name
            await selectSD(insertedSlot ?? availableSlots.first ?? "SD1")
            return
        }
        await reload()
    }

    /// 上拉增量加载更早的照片（每次按 `pageSize` 精确边界拉取，无重复切片）。
    func loadMore() async {
        guard !isLoading, !isRefreshing, !isLoadingMore,
              let cursor = nextStartIndex, cursor > 0 else {
            return
        }
        let generation = loadGeneration
        isLoadingMore = true
        defer {
            if generation == loadGeneration {
                isLoadingMore = false
            }
        }

        do {
            let existingIDs = Set(items.map(\.imageID))
            let collected = try await fetchFilteredPages(
                startingCursor: cursor,
                existingIDs: existingIDs,
                generation: generation
            )
            guard generation == loadGeneration else {
                return
            }
            items.append(contentsOf: collected.items)
            nextStartIndex = collected.nextCursor
            lastError = nil
        } catch {
            guard generation == loadGeneration else {
                return
            }
            lastError = error.localizedDescription
        }
    }

    func setFilter(_ filter: CameraGalleryFilter) async {
        guard self.filter != filter else {
            return
        }
        self.filter = filter
        await reload()
    }

    /// 从 `startingCursor` 向前按页抓取并过滤；若客户端类型筛选导致当页全为空，最多连续扫描 5 页。
    private func fetchFilteredPages(
        startingCursor: Int,
        existingIDs: Set<String>,
        generation: UInt64
    ) async throws -> (items: [CameraGalleryItem], nextCursor: Int) {
        var cursor = startingCursor
        var collected: [CameraGalleryItem] = []
        var seenIDs = existingIDs
        var scannedPages = 0

        while cursor > 0 && scannedPages < Self.maxClientFilterScanPages {
            let start = max(0, cursor - pageSize)
            let limit = cursor - start
            guard limit > 0 else {
                break
            }
            let page = try await httpClient.fetchGalleryInfo(
                startIndex: start,
                limit: limit,
                rating: filter.ratingQuery
            )
            guard generation == loadGeneration else {
                return (collected, cursor)
            }
            cursor = start
            scannedPages += 1

            let sorted = Self.sortedNewestFirst(page)
            let matched = sorted.filter { item in
                filter.matches(item) && seenIDs.insert(item.imageID).inserted
            }
            collected.append(contentsOf: matched)

            if !collected.isEmpty || filter == .all || Self.isServerOnlyFilter(filter) {
                break
            }
        }
        return (collected, cursor)
    }

    private static func isServerOnlyFilter(_ filter: CameraGalleryFilter) -> Bool {
        if case .rating = filter {
            return true
        }
        return false
    }

    // MARK: - 连拍

    func fetchBurstFrames(
        for item: CameraGalleryItem,
        startIndex: Int = 0,
        limit: Int = 50
    ) async -> [CameraGalleryItem] {
        do {
            return try await httpClient.fetchBurstInfo(
                imageID: item.imageID,
                startIndex: startIndex,
                limit: limit
            )
        } catch {
            lastError = error.localizedDescription
            return []
        }
    }

    // MARK: - 缩略图与高清 / 原图预览（离线程预解码缓存）

    /// 同步读取内存缓存中已解码的缩略图，避免列表回滚时重复闪烁骨架屏。
    func cachedThumbnailImage(
        for item: CameraGalleryItem,
        category: Int = 1
    ) -> UIImage? {
        cache(for: category).object(forKey: thumbnailCacheKey(for: item, category: category))
    }

    /// 异步拉取、离线程预解码并缓存缩略图（`category == 1` 为列表缩略图，`category == 0` 为高清预览缩略图）。
    func thumbnailImage(
        for item: CameraGalleryItem,
        category: Int = 1
    ) async -> UIImage? {
        let key = thumbnailCacheKey(for: item, category: category)
        let targetCache = cache(for: category)
        if let cached = targetCache.object(forKey: key) {
            return cached
        }
        guard !Task.isCancelled else {
            return nil
        }

        pendingThumbnailCount += 1
        isLoadingThumbnails = true
        defer {
            pendingThumbnailCount = max(0, pendingThumbnailCount - 1)
            isLoadingThumbnails = pendingThumbnailCount > 0
        }

        await thumbnailSemaphore.acquire()
        guard !Task.isCancelled else {
            await thumbnailSemaphore.release()
            return nil
        }

        let data: Data
        do {
            data = try await httpClient.fetchThumbnail(
                imageID: item.imageID,
                category: category,
                burstID: item.burstID
            )
            await thumbnailSemaphore.release()
        } catch {
            await thumbnailSemaphore.release()
            return nil
        }

        guard !Task.isCancelled else {
            return nil
        }

        let maxPixel = category == 1 ? 480 : 2048
        let decoded = await Task.detached(priority: .userInitiated) {
            Self.decodeImage(data: data, maxPixel: maxPixel)
        }.value

        guard !Task.isCancelled, let decoded else {
            return nil
        }
        targetCache.setObject(decoded, forKey: key)
        return decoded
    }

    /// 加载预览图：优先获取更清晰版本（`ThumbnailCategory=0`）；若无则回退下载原图到临时文件解码并立即清理。
    func loadPreviewImage(for item: CameraGalleryItem) async -> PreviewImageResult {
        if let cachedOriginal = previewImageCache.object(forKey: originalPreviewCacheKey(for: item)) {
            return PreviewImageResult(image: cachedOriginal, source: .original)
        }
        if let hdImage = await thumbnailImage(for: item, category: 0) {
            return PreviewImageResult(image: hdImage, source: .hdPreview)
        }
        if let original = await loadOriginalPreviewImage(for: item) {
            return PreviewImageResult(image: original, source: .original)
        }
        if let fallbackThumb = cachedThumbnailImage(for: item, category: 1) {
            return PreviewImageResult(image: fallbackThumb, source: .thumbnail)
        }
        return PreviewImageResult(image: nil, source: .thumbnail)
    }

    /// 显式从相机拉取原图到临时文件解码用于大图预览（不进入本地已导入清单，也不写入系统相册）。
    func loadOriginalPreviewImage(for item: CameraGalleryItem) async -> UIImage? {
        let key = originalPreviewCacheKey(for: item)
        if let cached = previewImageCache.object(forKey: key) {
            return cached
        }
        guard let request = item.previewDownloadRequest else {
            return nil
        }

        let tempURL = fileManager.temporaryDirectory.appendingPathComponent(
            "\(Self.previewTempPrefix)\(UUID().uuidString).\(request.type.fileExtension)"
        )
        defer {
            try? fileManager.removeItem(at: tempURL)
        }

        do {
            let expectedSize = (item.mediaType == request.type) ? item.fileSize : nil
            _ = try await httpClient.downloadImageToFile(
                request,
                destination: tempURL,
                expectedSize: expectedSize
            ) { _ in }

            guard !Task.isCancelled else {
                return nil
            }

            let decoded = await Task.detached(priority: .userInitiated) {
                ImportedAssetStore.downsample(url: tempURL, maxPixel: 2560)
                    ?? UIImage(contentsOfFile: tempURL.path)?.preparingForDisplay()
            }.value

            guard !Task.isCancelled, let decoded else {
                return nil
            }
            previewImageCache.setObject(decoded, forKey: key)
            return decoded
        } catch {
            if !(error is CancellationError) {
                eventLog.log(
                    "加载原图预览失败（\(item.fileName ?? item.imageID)）：\(error.localizedDescription)",
                    level: .warning,
                    category: "相册"
                )
            }
            return nil
        }
    }

    func clearCaches() {
        gridImageCache.removeAllObjects()
        previewImageCache.removeAllObjects()
    }

    func clearBatchSummary() {
        batchSummary = nil
    }

    func resetSession() {
        loadGeneration &+= 1
        clearCaches()
        cleanupOrphanedTempDirectories()
        items = []
        totalCount = 0
        currentSD = nil
        nextStartIndex = nil
        lastError = nil
        isLoading = false
        isRefreshing = false
        isLoadingMore = false
        batchProgress = nil
        batchSummary = nil
        shareProgress = nil
        shareStatusText = nil
        pendingThumbnailCount = 0
        isLoadingThumbnails = false
    }

    // MARK: - 临时目录 AirDrop 分享（不写入已导入清单，不进系统相册，用完即删）

    /// 将所选照片下载到独立临时目录用于 AirDrop / 系统分享。
    ///
    /// 调用方在分享面板完成或取消后应立即调用 `cleanupShareBatch(_:)` 删除临时目录。
    func prepareShareBatch(
        for orderedItems: [CameraGalleryItem],
        preferDisplayableMedia: Bool = true
    ) async -> PreparedShareBatch? {
        let jobs = orderedItems.flatMap { item in
            item.shareRequests(preferDisplayableMedia: preferDisplayableMedia).map { request in
                (item: item, request: request)
            }
        }
        guard !jobs.isEmpty else {
            postToast(kind: .failure, text: "所选项目暂不支持导出分享")
            return nil
        }

        let shareDir = fileManager.temporaryDirectory.appendingPathComponent(
            "\(Self.shareDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        do {
            try fileManager.createDirectory(at: shareDir, withIntermediateDirectories: true)
        } catch {
            postToast(kind: .failure, text: "创建分享临时目录失败：\(error.localizedDescription)")
            return nil
        }

        shareProgress = 0
        shareStatusText = "正在准备分享 1/\(jobs.count)…"
        eventLog.log("开始下载 \(jobs.count) 个文件到临时目录用于分享（不写入相册）。", category: "相册")

        defer {
            shareProgress = nil
            shareStatusText = nil
        }

        var downloadedURLs: [URL] = []
        var failedCount = 0
        var usedNames: Set<String> = []
        let totalJobs = Double(jobs.count)

        for (index, job) in jobs.enumerated() {
            if Task.isCancelled {
                try? fileManager.removeItem(at: shareDir)
                return nil
            }

            shareStatusText = "正在准备分享 \(index + 1)/\(jobs.count)…"
            let fileName = makeUniqueTempFileName(
                for: job.request,
                usedNames: &usedNames
            )
            let destination = shareDir.appendingPathComponent(fileName)
            let expectedSize: Int? = {
                if job.item.mediaType == job.request.type
                    || job.request.type == .raw
                    || job.request.type.isVideo {
                    return job.item.fileSize
                }
                return nil
            }()

            do {
                _ = try await httpClient.downloadImageToFile(
                    job.request,
                    destination: destination,
                    expectedSize: expectedSize
                ) { @Sendable [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.shareProgress = min(1, (Double(index) + progress) / totalJobs)
                    }
                }
                downloadedURLs.append(destination)
            } catch is CancellationError {
                try? fileManager.removeItem(at: shareDir)
                return nil
            } catch {
                try? fileManager.removeItem(at: destination)
                failedCount += 1
                eventLog.log(
                    "准备分享文件失败（\(fileName)）：\(error.localizedDescription)",
                    level: .warning,
                    category: "相册"
                )
            }
            shareProgress = Double(index + 1) / totalJobs
        }

        guard !Task.isCancelled, !downloadedURLs.isEmpty else {
            try? fileManager.removeItem(at: shareDir)
            if !Task.isCancelled {
                postToast(kind: .failure, text: "下载失败，无法准备分享文件")
            }
            return nil
        }

        if failedCount > 0 {
            postToast(
                kind: .info,
                text: "已就绪 \(downloadedURLs.count) 个文件（\(failedCount) 个下载失败）"
            )
        }
        return PreparedShareBatch(directory: shareDir, fileURLs: downloadedURLs)
    }

    /// 分享完成或取消后立即删除临时目录，避免占用手机存储空间。
    func cleanupShareBatch(_ batch: PreparedShareBatch) {
        try? fileManager.removeItem(at: batch.directory)
        eventLog.log(
            "已清理分享临时目录（\(batch.fileURLs.count) 个文件，未进入系统相册）。",
            level: .debug,
            category: "相册"
        )
    }

    /// 清理残留的临时分享/预览目录（例如进程被强杀遗留）。
    func cleanupOrphanedTempDirectories() {
        let tempRoot = fileManager.temporaryDirectory
        guard let entries = try? fileManager.contentsOfDirectory(
            at: tempRoot,
            includingPropertiesForKeys: nil
        ) else {
            return
        }
        for url in entries {
            let name = url.lastPathComponent
            if name.hasPrefix(Self.shareDirectoryPrefix)
                || name.hasPrefix(Self.previewTempPrefix) {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    // MARK: - 下载（存入 App 与可选写入系统相册）

    /// 下载单个请求，返回是否成功（失败原因写入 `lastError` 与诊断日志）。
    @discardableResult
    func download(
        _ request: CameraDownloadRequest,
        item: CameraGalleryItem? = nil,
        saveToPhotoLibrary: Bool = false,
        notify: Bool = true,
        onProgress: ((Double) -> Void)? = nil
    ) async -> Bool {
        guard !activeDownloads.contains(request.id) else {
            return false
        }
        let requestID = request.id
        activeDownloads.insert(requestID)
        downloadProgress[requestID] = 0
        defer {
            activeDownloads.remove(requestID)
            downloadProgress[requestID] = nil
        }

        let fileName = importedStore.makeFileName(
            imageID: request.imageID,
            mediaType: request.type,
            originalName: request.fileName
        )
        let temporary = importedStore.temporaryURL(fileName: fileName)

        do {
            let expectedSize: Int? = {
                if item?.mediaType == request.type
                    || request.type == .raw
                    || request.type.isVideo {
                    return item?.fileSize
                }
                return nil
            }()
            let written = try await httpClient.downloadImageToFile(
                request,
                destination: temporary,
                expectedSize: expectedSize
            ) { @Sendable [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.downloadProgress[requestID] = progress
                    onProgress?(progress)
                }
            }

            _ = try importedStore.moveIntoStore(from: temporary, fileName: fileName)
            let asset = importedStore.register(
                imageID: request.imageID,
                mediaType: request.type,
                fileName: fileName,
                fileSize: written,
                rating: item?.rating,
                captureDate: item?.date
            )
            eventLog.log(
                "已下载 \(request.type.displayName) \(fileName)（\(written) 字节）。",
                category: "相册"
            )

            if saveToPhotoLibrary {
                do {
                    try await importedStore.saveToPhotoLibrary(asset)
                } catch {
                    lastError = error.localizedDescription
                    eventLog.log(
                        "写入系统相册失败（\(fileName)）：\(error.localizedDescription)",
                        level: .error,
                        category: "相册"
                    )
                    if notify {
                        postToast(
                            kind: .failure,
                            text: "\(fileName) 已下载，但写入相册失败：\(error.localizedDescription)"
                        )
                    }
                    return false
                }
            }
            if notify {
                postToast(
                    kind: .success,
                    text: saveToPhotoLibrary
                        ? "\(fileName) 已保存到「松下相机」相册"
                        : "\(fileName) 已下载到「已导入」"
                )
            }
            return true
        } catch {
            try? fileManager.removeItem(at: temporary)
            lastError = error.localizedDescription
            eventLog.log(
                "下载 \(request.imageID) 失败：\(error.localizedDescription)",
                level: .error,
                category: "相册"
            )
            if notify {
                postToast(
                    kind: .failure,
                    text: "\(request.fileName ?? request.imageID) 下载失败：\(error.localizedDescription)"
                )
            }
            return false
        }
    }

    /// 按给定顺序逐个下载（严格串行，避免并发打崩相机嵌入式 HTTPS 服务）。
    @discardableResult
    func download(
        items orderedItems: [CameraGalleryItem],
        preferredJPEGSize: CameraImageSize = .original,
        saveToPhotoLibrary: Bool = false
    ) async -> BatchDownloadSummary {
        var succeeded: [String] = []
        var failed: [(name: String, reason: String)] = []

        let jobs = orderedItems.flatMap { item in
            item.downloadRequests(preferredJPEGSize: preferredJPEGSize).map { request in
                (item: item, request: request)
            }
        }
        guard !jobs.isEmpty else {
            return BatchDownloadSummary(
                succeeded: [],
                failed: [],
                savedToPhotoLibrary: saveToPhotoLibrary
            )
        }

        batchProgress = 0
        batchSummary = nil
        eventLog.log(
            "开始批量下载 \(orderedItems.count) 项（共 \(jobs.count) 个文件），按选择顺序串行执行。",
            category: "相册"
        )
        defer {
            batchProgress = nil
        }

        let totalJobs = Double(jobs.count)
        for (index, job) in jobs.enumerated() {
            let displayName = job.request.fileName ?? job.request.imageID
            let isSucceeded = await download(
                job.request,
                item: job.item,
                saveToPhotoLibrary: saveToPhotoLibrary,
                notify: false
            ) { [weak self] fileProgress in
                self?.batchProgress = min(
                    1,
                    (Double(index) + fileProgress) / totalJobs
                )
            }
            if isSucceeded {
                succeeded.append(displayName)
            } else {
                failed.append((displayName, lastError ?? "未知错误"))
            }
            batchProgress = Double(index + 1) / totalJobs
        }

        let summary = BatchDownloadSummary(
            succeeded: succeeded,
            failed: failed,
            savedToPhotoLibrary: saveToPhotoLibrary
        )
        batchSummary = summary
        eventLog.log(
            "批量下载完成：成功 \(succeeded.count) 个，失败 \(failed.count) 个。",
            level: failed.isEmpty ? .info : .warning,
            category: "相册"
        )
        postBatchToast(summary: summary)
        return summary
    }

    // MARK: - Toast

    private func postToast(kind: ToastKind, text: String) {
        toast = ToastMessage(kind: kind, text: text)
    }

    private func postBatchToast(summary: BatchDownloadSummary) {
        if summary.failed.isEmpty {
            postToast(
                kind: .success,
                text: summary.savedToPhotoLibrary
                    ? "已下载 \(summary.succeeded.count) 个文件到「松下相机」相册"
                    : "已下载 \(summary.succeeded.count) 个文件到「已导入」"
            )
            return
        }
        let detail = summary.failed
            .prefix(2)
            .map { "\($0.name)（\($0.reason)）" }
            .joined(separator: "；")
        postToast(
            kind: .failure,
            text: "成功 \(summary.succeeded.count) 个，失败 \(summary.failed.count) 个：\(detail)"
        )
    }

    func cancelDownload(_ requestID: String) {
        activeDownloads.remove(requestID)
        downloadProgress[requestID] = nil
    }

    // MARK: - 内部辅助

    private func cache(for category: Int) -> NSCache<NSString, UIImage> {
        category == 1 ? gridImageCache : previewImageCache
    }

    private func thumbnailCacheKey(
        for item: CameraGalleryItem,
        category: Int
    ) -> NSString {
        "\(item.imageID)#\(category)#\(item.burstID ?? "")" as NSString
    }

    private func originalPreviewCacheKey(for item: CameraGalleryItem) -> NSString {
        "orig#\(item.imageID)#\(item.burstID ?? "")" as NSString
    }

    private func makeUniqueTempFileName(
        for request: CameraDownloadRequest,
        usedNames: inout Set<String>
    ) -> String {
        let rawName = (request.fileName ?? "")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        let base: String
        if rawName.isEmpty {
            base = request.imageID.replacingOccurrences(of: "/", with: "_")
        } else {
            let stem = (rawName as NSString).deletingPathExtension
            base = stem.isEmpty ? rawName : stem
        }
        var candidate = "\(base).\(request.type.fileExtension)"
        var suffix = 1
        while usedNames.contains(candidate) {
            candidate = "\(base)-\(suffix).\(request.type.fileExtension)"
            suffix += 1
        }
        usedNames.insert(candidate)
        return candidate
    }

    private nonisolated static func decodeImage(
        data: Data,
        maxPixel: Int
    ) -> UIImage? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                options as CFDictionary
            ) {
                return UIImage(cgImage: cgImage)
            }
        }
        return UIImage(data: data)?.preparingForDisplay()
    }

    /// 新→旧稳定排序：优先按拍摄时间降序；时间相同或缺失时反转相机分页下标顺序（索引越大越新）。
    static func sortedNewestFirst(
        _ page: [CameraGalleryItem]
    ) -> [CameraGalleryItem] {
        let reversedWithOrder = Array(page.reversed().enumerated())
        return reversedWithOrder.sorted { lhs, rhs in
            let lhsDate = lhs.element.date ?? ""
            let rhsDate = rhs.element.date ?? ""
            if !lhsDate.isEmpty, !rhsDate.isEmpty, lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }
}

/// 批量下载结果摘要。
struct BatchDownloadSummary: Equatable {
    let succeeded: [String]
    let failed: [(name: String, reason: String)]
    var savedToPhotoLibrary: Bool = true

    static func == (lhs: BatchDownloadSummary, rhs: BatchDownloadSummary) -> Bool {
        lhs.succeeded == rhs.succeeded
            && lhs.failed.map(\.name) == rhs.failed.map(\.name)
            && lhs.failed.map(\.reason) == rhs.failed.map(\.reason)
            && lhs.savedToPhotoLibrary == rhs.savedToPhotoLibrary
    }
}

/// 轻量异步信号量：限制并发缩略图请求（3~4 个）避免打崩相机嵌入式 HTTPS 服务。
actor AsyncSemaphore {
    private var value: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(value: Int) {
        self.value = value
    }

    func acquire() async {
        if value > 0 {
            value -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            value += 1
        } else {
            let continuation = waiters.removeFirst()
            continuation.resume()
        }
    }
}
