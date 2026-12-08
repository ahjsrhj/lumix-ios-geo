import Combine
import Foundation

/// 相册浏览与下载业务层：分页、筛选、连拍展开、缩略图缓存与批量下载。
@MainActor
final class CameraAlbumService: ObservableObject {
    let httpClient: CameraHTTPSClient
    let wifiManager: CameraWiFiManager
    let importedStore: ImportedAssetStore
    let eventLog: EventLogStore

    @Published private(set) var currentSD: String?
    @Published private(set) var availableSlots: [String] = ["SD1", "SD2", "SSD"]
    @Published private(set) var totalCount = 0
    @Published private(set) var items: [CameraGalleryItem] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var lastError: String?
    @Published private(set) var filter: CameraGalleryFilter = .all
    @Published private(set) var downloadProgress: [String: Double] = [:]
    @Published private(set) var activeDownloads: Set<String> = []

    private let pageSize = 50
    private var nextStartIndex: Int?
    private var thumbnailCache = NSCache<NSString, NSData>()
    private let thumbnailSemaphore = AsyncSemaphore(value: 4)
    private let fileManager = FileManager.default

    init(
        httpClient: CameraHTTPSClient,
        wifiManager: CameraWiFiManager,
        importedStore: ImportedAssetStore,
        eventLog: EventLogStore
    ) {
        self.httpClient = httpClient
        self.wifiManager = wifiManager
        self.importedStore = importedStore
        self.eventLog = eventLog
        thumbnailCache.countLimit = 400
    }

    var canLoadMore: Bool {
        guard let nextStartIndex else {
            return false
        }
        return nextStartIndex > 0
    }

    // MARK: - 卡槽与分页

    /// 切卡：S9 刚切入 Wi-Fi 时卡目录初始化可能延迟，最多退避重试 5 次。
    func selectSD(_ slot: String) async {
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

    func reload() async {
        isLoading = true
        defer {
            isLoading = false
        }
        items = []
        nextStartIndex = nil

        // S9 刚切入 Wi-Fi 时卡目录可能仍在挂载，`current-sd` 需退避重试（最多 5 次 / 约 3 秒）。
        await waitForSDReady()

        do {
            let count = try await httpClient.fetchCount(rating: filter.ratingQuery)
            totalCount = count
            // 倒序优先展示最新照片：从尾部计算 StartIndex。
            let start = max(0, count - pageSize)
            let page = try await httpClient.fetchGalleryInfo(
                startIndex: start,
                limit: pageSize,
                rating: filter.ratingQuery
            )
            let sorted = Self.sortedNewestFirst(page)
            items = sorted.filter { filter.matches($0) }
            nextStartIndex = start
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            eventLog.log(
                "加载相册列表失败：\(error.localizedDescription)",
                level: .error,
                category: "相册"
            )
        }
    }

    /// 等待相机卡目录就绪。
    ///
    /// `media/gallery/current-sd` 只返回 `Result: int`（`1` 视为就绪）；
    /// S9 刚切入 Wi-Fi 时卡目录可能仍在挂载，这里按 1~3 秒退避重试，失败不阻断后续加载。
    private func waitForSDReady() async {
        for attempt in 0..<5 {
            do {
                if try await httpClient.fetchCurrentSDReady() {
                    if attempt > 0 {
                        eventLog.log(
                            "相机卡目录已就绪（重试 \(attempt) 次后恢复）。",
                            category: "相册"
                        )
                    }
                    return
                }
            } catch {
                eventLog.log(
                    "探测相机卡目录失败（第 \(attempt + 1) 次）：\(error.localizedDescription)",
                    level: .debug,
                    category: "相册"
                )
            }
            try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 600_000_000)
        }
        eventLog.log(
            "相机卡目录在退避重试后仍未就绪，继续尝试加载列表。",
            level: .warning,
            category: "相册"
        )
    }

    /// 鉴权成功后首次进入相册时自动加载列表。
    ///
    /// 幂等：已在加载、或已有数据且已选定卡槽时直接返回，避免视图重绘或 `.task` 重复触发。
    func loadInitialIfNeeded() async {
        guard !isLoading, items.isEmpty else {
            return
        }
        eventLog.log("相册鉴权已完成，开始加载相机卡列表。", category: "相册")
        await reload()
    }

    /// 向上滚动增量加载更早的照片。
    func loadMore() async {
        guard !isLoadingMore, let nextStartIndex, nextStartIndex > 0 else {
            return
        }
        isLoadingMore = true
        defer {
            isLoadingMore = false
        }

        let start = max(0, nextStartIndex - pageSize)
        do {
            let page = try await httpClient.fetchGalleryInfo(
                startIndex: start,
                limit: pageSize,
                rating: filter.ratingQuery
            )
            let sorted = Self.sortedNewestFirst(page)
            let appended = sorted.filter { filter.matches($0) }
            let existing = Set(items.map(\.imageID))
            items.append(contentsOf: appended.filter { !existing.contains($0.imageID) })
            self.nextStartIndex = start
            lastError = nil
        } catch {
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

    // MARK: - 缩略图

    func thumbnail(
        for item: CameraGalleryItem,
        category: Int = 1
    ) async -> Data? {
        let cacheKey = "\(item.imageID)#\(category)#\(item.burstID ?? "")" as NSString
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return cached as Data
        }

        await thumbnailSemaphore.acquire()
        do {
            let data = try await httpClient.fetchThumbnail(
                imageID: item.imageID,
                category: category,
                burstID: item.burstID
            )
            thumbnailCache.setObject(data as NSData, forKey: cacheKey)
            await thumbnailSemaphore.release()
            return data
        } catch {
            await thumbnailSemaphore.release()
            return nil
        }
    }

    func clearCaches() {
        thumbnailCache.removeAllObjects()
    }

    // MARK: - 下载

    func download(
        _ request: CameraDownloadRequest,
        item: CameraGalleryItem? = nil,
        saveToPhotoLibrary: Bool = false
    ) async {
        guard !activeDownloads.contains(request.id) else {
            return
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
            let expectedSize = item?.fileSize
            let written = try await httpClient.downloadImageToFile(
                request,
                destination: temporary,
                expectedSize: expectedSize
            ) { @Sendable [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.downloadProgress[requestID] = progress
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
                importedStore.saveToPhotoLibrary(asset) { [weak self] result in
                    if case .failure(let error) = result {
                        self?.lastError = error.localizedDescription
                    }
                }
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
            lastError = error.localizedDescription
            eventLog.log(
                "下载 \(request.imageID) 失败：\(error.localizedDescription)",
                level: .error,
                category: "相册"
            )
        }
    }

    func download(
        items: [CameraGalleryItem],
        preferredJPEGSize: CameraImageSize = .original,
        saveToPhotoLibrary: Bool = false
    ) async {
        for item in items {
            for request in item.downloadRequests(
                preferredJPEGSize: preferredJPEGSize
            ) {
                await download(
                    request,
                    item: item,
                    saveToPhotoLibrary: saveToPhotoLibrary
                )
            }
        }
    }

    func cancelDownload(_ requestID: String) {
        activeDownloads.remove(requestID)
        downloadProgress[requestID] = nil
    }

    // MARK: - 排序

    private static func sortedNewestFirst(
        _ page: [CameraGalleryItem]
    ) -> [CameraGalleryItem] {
        page.sorted { lhs, rhs in
            let lhsDate = lhs.date ?? ""
            let rhsDate = rhs.date ?? ""
            if lhsDate == rhsDate {
                return lhs.imageID > rhs.imageID
            }
            return lhsDate > rhsDate
        }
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
