import Combine
import CryptoKit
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

/// 相册后台预取的暂停原因：预览与监看可同时占用相机，必须用集合记录而不是单个 Bool，
/// 否则任一方结束时都会误恢复预取，和另一方争抢相机连接。
enum PrefetchPauseReason: Hashable, Sendable {
    case preview
    case liveView
}

/// 临时目录分享批次（不进入系统相册与本地已导入清单，分享完成后清理）。
struct PreparedShareBatch: Identifiable, Equatable {
    let id = UUID()
    let directory: URL
    let fileURLs: [URL]
}

/// 相册浏览与下载业务层：懒加载分页（默认每页 50 张从新到旧，对齐 LUMIX Lab）、缩略图离线程解码缓存、
/// 预览高清/原图回退、批量下载与临时目录 AirDrop 分享。
@MainActor
final class CameraAlbumService: ObservableObject {
    static let defaultPageSize = 50
    static let thumbnailDiskCacheLimitBytes: UInt64 = ThumbnailDiskCache.maxBytes
    private static let shareDirectoryPrefix = "LumixShare-"
    private static let previewTempPrefix = "LumixPreview-"
    private static let videoPreviewDirectoryName = "LumixVideoPreview"
    private static let maxCachedPreviewVideos = 3
    private static let maxClientFilterScanPages = 5

    let httpClient: CameraHTTPSClient
    let wifiManager: CameraWiFiManager
    let importedStore: ImportedAssetStore
    let eventLog: EventLogStore

    @Published private(set) var currentSD: String?
    @Published private(set) var totalCount = 0
    @Published private(set) var items: [CameraGalleryItem] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var isLoadingMore = false
    /// 是否有相册发起的相机传输 / 交互式网络请求正在进行（供监看服务单向退让）。
    /// 注意：**不含**后台缩略图预取（`isPrefetchingThumbnails` / `pendingThumbnailCount`）。
    /// 监看启动前必须先调用 `beginPrefetchPause(.liveView)` 显式暂停缩略图预取，
    /// 否则会与限流后的缩略图请求争抢脆弱的嵌入式 HTTPS 连接。
    @Published private(set) var isCameraTransferBusy = false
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
    /// 实测缩略图正立宽高比（`width / height`，按 `selectionKey` 索引），用于瀑布流自适应高度。
    @Published private(set) var thumbnailAspectRatios: [String: CGFloat] = [:]
    /// 已就绪可展示缩略图的条目 `selectionKey` 集合（避免先画占位方块再替换图片）。
    @Published private(set) var readyThumbnailKeys: Set<String> = []
    /// 已完成缩略图拉取与尺寸解析尝试的条目集合（成功或失败跳过均记入，用于严格界定「当前页加载完毕」）。
    @Published private(set) var attemptedThumbnailKeys: Set<String> = []
    /// 后台是否仍在按序预取缩略图。
    @Published private(set) var isPrefetchingThumbnails = false
    /// 已解析的照片 EXIF / GPS 元数据缓存（按 `selectionKey` 索引）。
    @Published private(set) var photoMetadata: [String: CameraPhotoMetadata] = [:]

    private let pageSize: Int
    private var nextStartIndex: Int?
    private var loadGeneration: UInt64 = 0
    /// 相机卡槽固定为 SD1：真机验证 SD2 / SSD 切换后列表内容不随切换变化，暴露切换入口只会误导用户。
    static let fixedSlot = "SD1"
    private let gridImageCache = NSCache<NSString, UIImage>()
    private let previewImageCache = NSCache<NSString, UIImage>()
    /// 列表缩略图磁盘 LRU 缓存（最大 300 MB，跨重连持久保存，仅由 LRU 淘汰或诊断页手动清空）。
    private let thumbnailDiskCache = ThumbnailDiskCache()
    /// 缩略图请求闸门：严格 1 路串行（对齐 LUMIX Lab `what=25`），并在列表翻页/下载时暂停派发。
    private let thumbnailGate = ThumbnailRequestGate(maxConcurrent: 1)
    private let fileManager = FileManager.default
    /// 正在拉取中的缩略图数量。
    private var pendingThumbnailCount = 0
    private var mainPrefetchTask: Task<Void, Never>?
    private var burstPrefetchTask: Task<Void, Never>?
    private var isBurstPrefetchActive = false
    /// 后台缩略图预取的暂停原因集合：非空时主相册与连拍预取循环都必须让路。
    private var prefetchPauseReasons: Set<PrefetchPauseReason> = []
    /// 正在进行的交互式网络请求令牌（原图 / EXIF 文件头 / 视频缓冲 / 连拍帧）。
    /// 用集合而非计数：`resetSession()` 后旧任务迟到的 `defer` 只能移除自己的 UUID，
    /// 不会误减 reset 之后新传输的繁忙标记（旧计数方案会把新计数减到 0）。
    private var activeInteractiveTransferIDs: Set<UUID> = []
    private var cancellables: Set<AnyCancellable> = []
    /// 已上报过的通信中断时间戳：避免同一轮断链被缩略图并发失败重复触发几十次探测。
    private var lastLinkFailureReport: Date?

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
        // 缩略图按 480px 解码，单张约 0.4~1 MB；预览图可达 2048~2560px，单张数 MB。
        // 只靠 countLimit 无法防止相册长时间浏览后内存暴涨导致 App 被系统强杀（表现为「相册加载失败」）。
        gridImageCache.totalCostLimit = 96 * 1024 * 1024
        previewImageCache.countLimit = 24
        previewImageCache.totalCostLimit = 72 * 1024 * 1024
        cleanupOrphanedTempDirectories()

        // Wi-Fi 会话一旦离开 `.ready`（相机断连 / 热点消失 / 鉴权失效），相册必须立刻回到空态，
        // 否则界面会继续展示上一轮的照片并让用户以为「还在连接中」。
        wifiManager.$state
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, state != .ready, self.hasSessionState else {
                        return
                    }
                    self.resetSession()
                }
            }
            .store(in: &cancellables)
    }

    /// 是否持有需要清理的会话状态（避免每次状态机跳变都做一次临时目录磁盘扫描）。
    private var hasSessionState: Bool {
        !items.isEmpty
            || currentSD != nil
            || totalCount > 0
            || lastError != nil
            || isLoading
            || isRefreshing
            || isLoadingMore
            || pendingThumbnailCount > 0
            || batchProgress != nil
            || shareProgress != nil
            || batchSummary != nil
    }

    /// 仅有已就绪缩略图的条目才参与瀑布流渲染，避免先显示灰方块占位。
    var visibleItems: [CameraGalleryItem] {
        items.filter { readyThumbnailKeys.contains($0.selectionKey) }
    }

    /// 当前已拉取到的元数据页是否仍在等待缩略图与尺寸解析完毕（失败的条目会跳过并同样记为已解析）。
    var isResolvingCurrentPageThumbnails: Bool {
        items.contains { !attemptedThumbnailKeys.contains($0.selectionKey) }
    }

    var canLoadMore: Bool {
        guard let nextStartIndex else {
            return false
        }
        return nextStartIndex > 0
    }

    // MARK: - 卡槽与分页（首屏 20 张从新到旧懒加载）

    /// 确保已选中固定卡槽 SD1（不再暴露切换能力）。
    func ensureSD1Selected() async {
        guard currentSD != Self.fixedSlot else {
            return
        }
        await selectSD(Self.fixedSlot)
    }

    /// 切卡：S9 刚切入 Wi-Fi 时卡目录初始化可能延迟，最多退避重试 5 次（与 LUMIX Lab 一致）。
    private func selectSD(_ slot: String) async {
        loadGeneration &+= 1
        isLoading = true
        refreshCameraTransferBusy()
        defer {
            isLoading = false
            refreshCameraTransferBusy()
        }

        var attempt = 0
        var lastFailure: Error?
        while attempt < 5 {
            do {
                try await withThumbnailsPaused {
                    try await httpClient.setCurrentSD(slot)
                }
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
        let failureReason = "切换存储卡失败：\(lastFailure?.localizedDescription ?? "未知错误")"
        lastError = failureReason
        if let lastFailure, !CameraHTTPSClient.isCancellation(lastFailure) {
            wifiManager.handleAlbumLoadFailure(reason: failureReason)
        }
    }

    /// 刷新最新列表。
    ///
    /// - Parameter preservingExisting: 下拉刷新时设为 `true`，保留现有缩略图网格直到新数据返回，避免闪烁空屏。
    func reload(preservingExisting: Bool = false) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        mainPrefetchTask?.cancel()
        mainPrefetchTask = nil

        if preservingExisting && !items.isEmpty {
            isRefreshing = true
        } else {
            isLoading = true
            items = []
            readyThumbnailKeys.removeAll()
            attemptedThumbnailKeys.removeAll()
            nextStartIndex = nil
        }
        refreshCameraTransferBusy()
        defer {
            if generation == loadGeneration {
                isLoading = false
                isRefreshing = false
                refreshCameraTransferBusy()
            }
        }

        do {
            let collected: (count: Int, items: [CameraGalleryItem], nextCursor: Int)? = try await withThumbnailsPaused {
                let count = try await fetchCountWithRetry(rating: filter.ratingQuery)
                guard generation == loadGeneration else {
                    return nil
                }
                guard count > 0 else {
                    return (0, [], 0)
                }
                let result = try await fetchFilteredPages(
                    startingCursor: count,
                    existingIDs: [],
                    generation: generation
                )
                return (count, result.items, result.nextCursor)
            }
            guard generation == loadGeneration, let collected else {
                return
            }
            totalCount = collected.count
            items = collected.items
            syncCachedThumbnailReadiness(for: collected.items)
            nextStartIndex = collected.nextCursor
            lastError = nil
            if collected.count == 0 {
                wifiManager.markAlbumSessionHealthy()
            } else {
                startMainThumbnailPrefetch()
            }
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
            if !CameraHTTPSClient.isCancellation(error) {
                wifiManager.handleAlbumLoadFailure(
                    reason: "加载相册列表失败：\(error.localizedDescription)"
                )
            }
        }
    }

    /// 鉴权成功后首次进入相册时自动加载首屏 20 张最新照片。
    func loadInitialIfNeeded() async {
        guard !isLoading, !isRefreshing, items.isEmpty else {
            return
        }
        eventLog.log("相册鉴权已完成，开始加载相机卡最新 \(pageSize) 项。", category: "相册")
        if currentSD == nil {
            await ensureSD1Selected()
            return
        }
        await reload()
    }

    /// 上拉增量加载更早的照片（列表滚动默认需当前页全部缩略图解析完毕才触发；全屏预览滑近末尾时允许跳过该门禁）。
    func loadMore(ignoringThumbnailResolutionGate: Bool = false) async {
        guard !isLoading,
              !isRefreshing,
              !isLoadingMore,
              (ignoringThumbnailResolutionGate || !isResolvingCurrentPageThumbnails),
              let cursor = nextStartIndex,
              cursor > 0 else {
            return
        }
        let generation = loadGeneration
        isLoadingMore = true
        refreshCameraTransferBusy()
        defer {
            if generation == loadGeneration {
                isLoadingMore = false
                refreshCameraTransferBusy()
            }
        }

        do {
            let existingIDs = Set(items.map(\.imageID))
            let collected = try await withThumbnailsPaused {
                try await fetchFilteredPages(
                    startingCursor: cursor,
                    existingIDs: existingIDs,
                    generation: generation
                )
            }
            guard generation == loadGeneration else {
                return
            }
            items.append(contentsOf: collected.items)
            syncCachedThumbnailReadiness(for: collected.items)
            nextStartIndex = collected.nextCursor
            lastError = nil
            wifiManager.markAlbumSessionHealthy()
            startMainThumbnailPrefetch()
        } catch {
            guard generation == loadGeneration else {
                return
            }
            lastError = error.localizedDescription
            if !CameraHTTPSClient.isCancellation(error) {
                wifiManager.handleAlbumLoadFailure(
                    reason: "加载更早照片失败：\(error.localizedDescription)"
                )
            }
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
        limit: Int = 50,
        existingKeys: Set<String> = []
    ) async -> [CameraGalleryItem] {
        do {
            let targetCount = max(limit, 1)
            let pageLimit = 50
            var cursor = startIndex
            var seen = existingKeys
            var result: [CameraGalleryItem] = []

            try await withThumbnailsPaused {
                try await withInteractiveTransfer {
                    while cursor < startIndex + targetCount {
                        try Task.checkCancellation()
                        let batchLimit = min(pageLimit, startIndex + targetCount - cursor)
                        let frames = try await httpClient.fetchBurstInfo(
                            imageID: item.imageID,
                            parentMediaType: item.type,
                            startIndex: cursor,
                            limit: batchLimit
                        )
                        if frames.isEmpty {
                            break
                        }
                        // 连拍帧通常共享同一 `ImageId`，必须按 `selectionKey`（含 `BurstId`）去重，
                        // 防止整组连拍被误折叠为第 1 帧，同时保证 LazyVGrid ID 唯一。
                        for frame in frames where seen.insert(frame.selectionKey).inserted {
                            result.append(frame)
                        }
                        cursor += frames.count
                        if frames.count < batchLimit {
                            break
                        }
                    }
                }
            }
            return result
        } catch {
            if CameraHTTPSClient.isCancellation(error) {
                return []
            }
            lastError = error.localizedDescription
            reportLinkFailureIfNeeded(error, context: "读取连拍帧")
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

    /// 返回条目最准确的已知正立宽高比：
    /// 优先采用列表元数据 `Resolution + Orientation`（相机真实画幅，如 3:2 / 16:9 / 2:3），
    /// 其次回退到裁去黑边并摆正后的缩略图实测比例（如连拍帧无 `Resolution` 时）。
    func resolvedAspectRatio(for item: CameraGalleryItem) -> CGFloat? {
        if let metaRatio = item.metadataAspectRatio, metaRatio > 0 {
            return metaRatio
        }
        if let measured = thumbnailAspectRatios[item.selectionKey], measured > 0 {
            return measured
        }
        if let cached = cachedThumbnailImage(for: item, category: 1),
           let ratio = Self.aspectRatio(for: cached) {
            return ratio
        }
        return nil
    }

    /// 优先为主相册按序串行预取缩略图；当连拍组或全屏预览打开时让路。
    func startMainThumbnailPrefetch() {
        guard mainPrefetchTask == nil,
              !isBurstPrefetchActive,
              prefetchPauseReasons.isEmpty,
              !items.isEmpty else {
            return
        }
        let generation = loadGeneration
        isPrefetchingThumbnails = true
        mainPrefetchTask = Task { [weak self] in
            guard let self else {
                return
            }
            defer {
                if !Task.isCancelled {
                    self.mainPrefetchTask = nil
                    self.isPrefetchingThumbnails = false
                }
            }
            var index = 0
            while !Task.isCancelled,
                  self.loadGeneration == generation,
                  !self.isBurstPrefetchActive,
                  self.prefetchPauseReasons.isEmpty {
                guard index < self.items.count else {
                    break
                }
                let item = self.items[index]
                index += 1
                if self.readyThumbnailKeys.contains(item.selectionKey),
                   self.cachedThumbnailImage(for: item, category: 1) != nil {
                    self.attemptedThumbnailKeys.insert(item.selectionKey)
                    continue
                }
                let decoded = await self.thumbnailImage(for: item, category: 1, isBurstFrame: false)
                guard !Task.isCancelled,
                      self.loadGeneration == generation,
                      !self.isBurstPrefetchActive,
                      self.prefetchPauseReasons.isEmpty else {
                    break
                }
                // 无论成功还是失败跳过，都标记该条目已完成本轮解析尝试。
                self.attemptedThumbnailKeys.insert(item.selectionKey)
                if decoded != nil {
                    self.readyThumbnailKeys.insert(item.selectionKey)
                    self.wifiManager.markAlbumSessionHealthy()
                }
            }
            if !Task.isCancelled,
               self.loadGeneration == generation,
               !self.isBurstPrefetchActive,
               self.prefetchPauseReasons.isEmpty,
               !self.items.isEmpty,
               self.visibleItems.isEmpty {
                self.wifiManager.handleAlbumLoadFailure(reason: "未能加载任何缩略图")
            }
        }
    }

    /// 暂停后台缩略图预取：预览 / 监看都可能独占相机，集合中任一原因存在都必须让路。
    func beginPrefetchPause(_ reason: PrefetchPauseReason) {
        prefetchPauseReasons.insert(reason)
        mainPrefetchTask?.cancel()
        mainPrefetchTask = nil
        if !isBurstPrefetchActive {
            isPrefetchingThumbnails = false
        }
    }

    /// 解除某个暂停原因；只有全部原因都解除后才恢复主相册预取，避免预览与监看互相误恢复。
    func endPrefetchPause(_ reason: PrefetchPauseReason) {
        guard prefetchPauseReasons.remove(reason) != nil else {
            return
        }
        guard prefetchPauseReasons.isEmpty else {
            return
        }
        syncCachedThumbnailReadiness(for: items)
        startMainThumbnailPrefetch()
    }

    /// 连拍页打开时暂停主相册预取并串行预取连拍帧缩略图。
    func startBurstThumbnailPrefetch(for frames: [CameraGalleryItem]) {
        isBurstPrefetchActive = true
        mainPrefetchTask?.cancel()
        mainPrefetchTask = nil
        burstPrefetchTask?.cancel()
        guard !frames.isEmpty else {
            isPrefetchingThumbnails = false
            return
        }
        syncCachedThumbnailReadiness(for: frames)
        isPrefetchingThumbnails = true
        burstPrefetchTask = Task { [weak self] in
            guard let self else {
                return
            }
            defer {
                if !Task.isCancelled {
                    self.burstPrefetchTask = nil
                    self.isPrefetchingThumbnails = false
                }
            }
            for frame in frames {
                if Task.isCancelled || !self.prefetchPauseReasons.isEmpty {
                    break
                }
                if self.readyThumbnailKeys.contains(frame.selectionKey),
                   self.cachedThumbnailImage(for: frame, category: 1) != nil {
                    continue
                }
                if await self.thumbnailImage(for: frame, category: 1, isBurstFrame: true) != nil {
                    self.readyThumbnailKeys.insert(frame.selectionKey)
                }
                if !self.prefetchPauseReasons.isEmpty {
                    break
                }
            }
        }
    }

    /// 连拍页关闭后停止连拍预取并恢复主相册剩余缩略图预取。
    func stopBurstThumbnailPrefetch() {
        burstPrefetchTask?.cancel()
        burstPrefetchTask = nil
        isBurstPrefetchActive = false
        isPrefetchingThumbnails = mainPrefetchTask != nil
        startMainThumbnailPrefetch()
    }

    private func syncCachedThumbnailReadiness(for list: [CameraGalleryItem]) {
        for item in list {
            if let cached = cachedThumbnailImage(for: item, category: 1) {
                readyThumbnailKeys.insert(item.selectionKey)
                attemptedThumbnailKeys.insert(item.selectionKey)
                recordThumbnailAspectRatio(cached, for: item)
            }
        }
    }

    /// 异步拉取、离线程预解码并缓存缩略图（`category == 1` 为列表缩略图，`category == 0` 为高清预览缩略图）。
    ///
    /// - Parameter isBurstFrame: 该条目是否来自连拍组展开后的帧。
    ///   只有连拍帧才允许携带 `BurstId`；相册网格条目即使自身有 `burstID` 也不能带，
    ///   否则相机会一直卡到请求超时（详见 `CameraThumbnailRequest` 注释中的反编译证据）。
    func thumbnailImage(
        for item: CameraGalleryItem,
        category: Int = 1,
        isBurstFrame: Bool = false
    ) async -> UIImage? {
        let key = thumbnailCacheKey(for: item, category: category)
        let targetCache = cache(for: category)
        if let cached = targetCache.object(forKey: key) {
            recordThumbnailAspectRatio(cached, for: item)
            return cached
        }
        guard !Task.isCancelled else {
            return nil
        }

        // 列表小图（category == 1）优先命中本地磁盘 LRU 缓存（最大 300 MB），免去重复向相机拉取。
        let diskKey = category == 1 ? thumbnailDiskCacheKey(for: item) : nil
        if let diskKey,
           let cachedDiskData = await thumbnailDiskCache.loadData(forKey: diskKey) {
            guard !Task.isCancelled else {
                return nil
            }
            let decodedFromDisk = await Task.detached(priority: .userInitiated) {
                UIImage(data: cachedDiskData)?.preparingForDisplay()
            }.value
            if !Task.isCancelled, let decodedFromDisk {
                targetCache.setObject(
                    decodedFromDisk,
                    forKey: key,
                    cost: Self.cacheCost(for: decodedFromDisk)
                )
                readyThumbnailKeys.insert(item.selectionKey)
                recordThumbnailAspectRatio(decodedFromDisk, for: item)
                return decodedFromDisk
            }
        }

        pendingThumbnailCount += 1
        isLoadingThumbnails = true
        defer {
            pendingThumbnailCount = max(0, pendingThumbnailCount - 1)
            isLoadingThumbnails = pendingThumbnailCount > 0
        }

        guard let token = await thumbnailGate.acquire() else {
            return nil
        }

        let data: Data
        do {
            data = try await Self.fetchThumbnailWithRetry(
                httpClient: httpClient,
                imageID: item.imageID,
                category: category,
                burstID: isBurstFrame ? item.burstID : nil
            )
            await thumbnailGate.release(token)
        } catch {
            await thumbnailGate.release(token)
            reportLinkFailureIfNeeded(error, context: "加载缩略图")
            return nil
        }

        guard !Task.isCancelled else {
            return nil
        }

        let maxPixel = category == 1 ? 480 : 2048
        let fallbackOrientation = item.orientation
        let shouldExtractMetadata = category == 0
        let shouldEncodeForDisk = category == 1
        let (decoded, parsedMetadata, encodedDiskData): (UIImage?, CameraPhotoMetadata?, Data?) = await Task.detached(priority: .userInitiated) {
            let image = Self.decodeImage(
                data: data,
                maxPixel: maxPixel,
                fallbackEXIFOrientation: fallbackOrientation
            )
            let metadata = shouldExtractMetadata
                ? CameraPhotoMetadata.parse(
                    fromImageData: data,
                    fallbackOrientation: fallbackOrientation,
                    includeImagePixelDimensions: false
                )
                : nil
            // 落盘保存已摆正且裁去黑边的 JPEG，下次冷启动命中磁盘缓存时无需重复旋转与裁边。
            let diskBytes: Data? = shouldEncodeForDisk
                ? (image?.jpegData(compressionQuality: 0.88) ?? data)
                : nil
            return (image, metadata, diskBytes)
        }.value

        if let parsedMetadata, parsedMetadata.hasDetailedEXIF {
            storePhotoMetadata(parsedMetadata, for: item)
        }

        guard !Task.isCancelled, let decoded else {
            return nil
        }
        targetCache.setObject(decoded, forKey: key, cost: Self.cacheCost(for: decoded))
        if category == 1 {
            readyThumbnailKeys.insert(item.selectionKey)
            if let diskKey, let encodedDiskData {
                let cacheActor = thumbnailDiskCache
                Task.detached(priority: .utility) {
                    await cacheActor.store(encodedDiskData, forKey: diskKey)
                }
            }
        }
        recordThumbnailAspectRatio(decoded, for: item)
        return decoded
    }

    /// 加载预览图：优先获取更清晰版本（`ThumbnailCategory=0`）；若无则回退下载原图到临时文件解码并立即清理。
    ///
    /// - Parameter isBurstFrame: 该条目是否来自连拍组展开后的帧，决定高清缩略图请求是否携带 `BurstId`。
    func loadPreviewImage(
        for item: CameraGalleryItem,
        isBurstFrame: Bool = false
    ) async -> PreviewImageResult {
        if let cachedOriginal = previewImageCache.object(forKey: originalPreviewCacheKey(for: item)) {
            return PreviewImageResult(image: cachedOriginal, source: .original)
        }
        if let hdImage = await thumbnailImage(
            for: item,
            category: 0,
            isBurstFrame: isBurstFrame
        ) {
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
            let expectedSize = item.expectedDownloadSize(for: request)
            _ = try await withInteractiveTransfer {
                try await withThumbnailsPaused {
                    try await httpClient.downloadImageToFile(
                        request,
                        destination: tempURL,
                        expectedSize: expectedSize
                    ) { _ in }
                }
            }

            guard !Task.isCancelled else {
                return nil
            }

            let itemOrientation = item.orientation
            let (decoded, parsedMetadata): (UIImage?, CameraPhotoMetadata?) = await Task.detached(priority: .userInitiated) {
                let metadata = CameraPhotoMetadata.parse(
                    fromFileURL: tempURL,
                    fallbackOrientation: itemOrientation
                )
                let image = ImportedAssetStore.downsample(
                    url: tempURL,
                    maxPixel: 2560,
                    fallbackEXIFOrientation: itemOrientation
                )
                    ?? UIImage(contentsOfFile: tempURL.path)?.preparingForDisplay()
                return (image, metadata)
            }.value

            if var parsedMetadata {
                parsedMetadata.didProbeImageHeader = true
                storePhotoMetadata(parsedMetadata, for: item)
            }

            guard !Task.isCancelled, let decoded else {
                return nil
            }
            previewImageCache.setObject(
                decoded,
                forKey: key,
                cost: Self.cacheCost(for: decoded)
            )
            return decoded
        } catch {
            if !CameraHTTPSClient.isCancellation(error) {
                eventLog.log(
                    "加载原图预览失败（\(item.fileName ?? item.imageID)）：\(error.localizedDescription)",
                    level: .warning,
                    category: "相册"
                )
                reportLinkFailureIfNeeded(error, context: "加载原图预览")
            }
            return nil
        }
    }

    /// 返回立即可用的合并元数据（优先命中 EXIF 缓存，并叠加列表元数据与 BLE 相机型号兜底）。
    func resolvedPhotoMetadata(
        for item: CameraGalleryItem,
        fallbackCameraModel: String?
    ) -> CameraPhotoMetadata {
        let base = photoMetadata[item.selectionKey] ?? CameraPhotoMetadata()
        return base.merged(with: item, fallbackCameraModel: fallbackCameraModel)
    }

    /// 按需读取照片完整 EXIF / GPS 元数据（仅拉取文件头 128 KiB / RAW 256 KiB，避免下载整张原图）。
    func loadPhotoMetadata(
        for item: CameraGalleryItem,
        fallbackCameraModel: String?
    ) async -> CameraPhotoMetadata {
        let existing = photoMetadata[item.selectionKey]
        if let existing, existing.hasDetailedEXIF || existing.didProbeImageHeader {
            return existing.merged(with: item, fallbackCameraModel: fallbackCameraModel)
        }
        guard let request = item.previewDownloadRequest else {
            var empty = existing ?? CameraPhotoMetadata()
            empty.didProbeImageHeader = true
            storePhotoMetadata(empty, for: item)
            return empty.merged(with: item, fallbackCameraModel: fallbackCameraModel)
        }

        let probeBytes = request.type == .raw ? 262_144 : 131_072
        let orientation = item.orientation
        var probed = existing ?? CameraPhotoMetadata()
        var rangeRejected = false

        do {
            let headerData = try await withInteractiveTransfer {
                try await withThumbnailsPaused {
                    try await httpClient.fetchImageHeader(request, maxBytes: probeBytes)
                }
            }
            guard !Task.isCancelled else {
                return resolvedPhotoMetadata(for: item, fallbackCameraModel: fallbackCameraModel)
            }
            let parsed = await Task.detached(priority: .userInitiated) {
                CameraPhotoMetadata.parse(
                    fromImageData: headerData,
                    fallbackOrientation: orientation
                )
            }.value
            if let parsed {
                probed = probed.merging(parsed)
            }
        } catch CameraHTTPError.httpStatus(let code) where code == 400 || code == 416 {
            // 部分固件可能仅对超大文件放行 Range，对普通 JPEG/HEIF 回退到整图预览以解析 EXIF。
            rangeRejected = true
        } catch {
            if !CameraHTTPSClient.isCancellation(error) {
                eventLog.log(
                    "读取照片 EXIF 文件头失败（\(item.fileName ?? item.imageID)）：\(error.localizedDescription)",
                    level: .debug,
                    category: "相册"
                )
            }
        }

        if rangeRejected,
           !probed.hasDetailedEXIF,
           (request.type == .jpeg || request.type == .heif),
           !Task.isCancelled {
            _ = await loadOriginalPreviewImage(for: item)
            if let refreshed = photoMetadata[item.selectionKey] {
                probed = probed.merging(refreshed)
            }
        }

        probed.didProbeImageHeader = true
        storePhotoMetadata(probed, for: item)
        return probed.merged(with: item, fallbackCameraModel: fallbackCameraModel)
    }

    private func storePhotoMetadata(_ metadata: CameraPhotoMetadata, for item: CameraGalleryItem) {
        if let current = photoMetadata[item.selectionKey] {
            photoMetadata[item.selectionKey] = current.merging(metadata)
        } else {
            photoMetadata[item.selectionKey] = metadata
        }
    }

    // MARK: - MP4 / MOV 视频预览缓冲

    /// 检查本地是否已有该视频的临时预览文件（本次会话内重复播放零等待）。
    func cachedVideoPreviewURL(for item: CameraGalleryItem) -> URL? {
        guard let targetURL = videoPreviewFileURL(for: item),
              fileManager.fileExists(atPath: targetURL.path),
              let attributes = try? fileManager.attributesOfItem(atPath: targetURL.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              size > 0 else {
            return nil
        }
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: targetURL.path)
        return targetURL
    }

    /// 缓冲相机视频到临时目录用于全屏 `AVPlayer` 播放（支持 Range 分块、进度回调与中途取消清理）。
    func prepareVideoPreviewURL(
        for item: CameraGalleryItem,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        guard let mediaType = item.mediaType, mediaType.isVideo else {
            throw CameraHTTPError.malformedResponse
        }
        if let existing = cachedVideoPreviewURL(for: item) {
            onProgress(1)
            return existing
        }

        let directory = videoPreviewDirectoryURL()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let destination = videoPreviewFileURL(for: item) else {
            throw CameraHTTPError.malformedResponse
        }
        let partURL = destination.appendingPathExtension("part-\(UUID().uuidString)")
        let request = CameraDownloadRequest(
            imageID: item.imageID,
            type: mediaType,
            imageSize: .original,
            burstID: item.burstID,
            fileName: item.fileName
        )

        eventLog.log(
            "开始缓冲视频预览（\(item.fileName ?? item.imageID)）。",
            category: "相册"
        )
        onProgress(0)

        do {
            let expectedSize = item.expectedDownloadSize(for: request)
            _ = try await withInteractiveTransfer {
                try await withThumbnailsPaused {
                    try await httpClient.downloadImageToFile(
                        request,
                        destination: partURL,
                        expectedSize: expectedSize
                    ) { @Sendable progress in
                        Task { @MainActor in
                            onProgress(progress)
                        }
                    }
                }
            }
            guard !Task.isCancelled else {
                try? fileManager.removeItem(at: partURL)
                throw CancellationError()
            }
            if fileManager.fileExists(atPath: destination.path) {
                try? fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: partURL, to: destination)
            trimCachedPreviewVideos(keepingAtMost: Self.maxCachedPreviewVideos)
            onProgress(1)
            return destination
        } catch {
            try? fileManager.removeItem(at: partURL)
            if !CameraHTTPSClient.isCancellation(error) {
                eventLog.log(
                    "视频缓冲失败（\(item.fileName ?? item.imageID)）：\(error.localizedDescription)",
                    level: .warning,
                    category: "相册"
                )
                reportLinkFailureIfNeeded(error, context: "缓冲视频预览")
            }
            throw error
        }
    }

    private func videoPreviewDirectoryURL() -> URL {
        fileManager.temporaryDirectory.appendingPathComponent(
            Self.videoPreviewDirectoryName,
            isDirectory: true
        )
    }

    private func videoPreviewFileURL(for item: CameraGalleryItem) -> URL? {
        guard let mediaType = item.mediaType, mediaType.isVideo else {
            return nil
        }
        let seed = "\(item.imageID)|\(item.burstID ?? "")|\(item.fileName ?? "")|\(item.fileSize ?? 0)"
        let digest = SHA256.hash(data: Data(seed.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return videoPreviewDirectoryURL()
            .appendingPathComponent("\(digest).\(mediaType.fileExtension)")
    }

    private func trimCachedPreviewVideos(keepingAtMost limit: Int) {
        let directory = videoPreviewDirectoryURL()
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), urls.count > limit else {
            return
        }
        let sorted = urls.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate > rDate
        }
        for obsolete in sorted.dropFirst(limit) {
            try? fileManager.removeItem(at: obsolete)
        }
    }

    // MARK: - 缓存管理（内存 + 300MB 磁盘 LRU）

    func clearCaches() {
        gridImageCache.removeAllObjects()
        previewImageCache.removeAllObjects()
    }

    /// 统计当前列表缩略图磁盘缓存占用字节数（供诊断页展示）。
    func thumbnailDiskCacheSizeBytes() async -> UInt64 {
        await thumbnailDiskCache.totalBytes()
    }

    /// 清空全部缩略图磁盘缓存、内存图片缓存与临时视频预览缓存（供诊断页按钮调用）。
    @discardableResult
    func clearAllImageCaches() async -> UInt64 {
        clearCaches()
        let freedThumbnailBytes = await thumbnailDiskCache.clearAll()
        try? fileManager.removeItem(at: videoPreviewDirectoryURL())
        let formatted = ByteCountFormatter.string(
            fromByteCount: Int64(freedThumbnailBytes),
            countStyle: .file
        )
        eventLog.log("已清空图片缓存（释放 \(formatted)）。", category: "相册")
        return freedThumbnailBytes
    }

    func clearBatchSummary() {
        batchSummary = nil
    }

    func resetSession() {
        loadGeneration &+= 1
        mainPrefetchTask?.cancel()
        mainPrefetchTask = nil
        burstPrefetchTask?.cancel()
        burstPrefetchTask = nil
        isBurstPrefetchActive = false
        // 会话重置只解除预览暂停；监看仍占用相机时必须保留 `.liveView`，否则相册会立刻抢连接。
        prefetchPauseReasons.remove(.preview)
        isPrefetchingThumbnails = false
        activeInteractiveTransferIDs.removeAll()
        lastLinkFailureReport = nil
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
        thumbnailAspectRatios.removeAll()
        readyThumbnailKeys.removeAll()
        attemptedThumbnailKeys.removeAll()
        photoMetadata.removeAll()
        refreshCameraTransferBusy()
        Task { [thumbnailGate] in
            await thumbnailGate.reset()
        }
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
        refreshCameraTransferBusy()
        eventLog.log("开始下载 \(jobs.count) 个文件到临时目录用于分享（不写入相册）。", category: "相册")

        defer {
            shareProgress = nil
            shareStatusText = nil
            refreshCameraTransferBusy()
        }

        return await withThumbnailsPaused {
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
                let expectedSize = job.item.expectedDownloadSize(for: job.request)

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
                } catch {
                    if CameraHTTPSClient.isCancellation(error) {
                        try? fileManager.removeItem(at: shareDir)
                        return nil
                    }
                    try? fileManager.removeItem(at: destination)
                    failedCount += 1
                    eventLog.log(
                        "准备分享文件失败（\(fileName)）：\(error.localizedDescription)",
                        level: .warning,
                        category: "相册"
                    )
                    reportLinkFailureIfNeeded(error, context: "准备分享文件")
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
                || name.hasPrefix(Self.previewTempPrefix)
                || name == Self.videoPreviewDirectoryName {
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
        refreshCameraTransferBusy()
        defer {
            activeDownloads.remove(requestID)
            downloadProgress[requestID] = nil
            refreshCameraTransferBusy()
        }

        let fileName = importedStore.makeFileName(
            imageID: request.imageID,
            mediaType: request.type,
            originalName: request.fileName
        )
        let temporary = importedStore.temporaryURL(fileName: fileName)

        do {
            let expectedSize = item?.expectedDownloadSize(for: request)
            let written = try await withThumbnailsPaused {
                try await httpClient.downloadImageToFile(
                    request,
                    destination: temporary,
                    expectedSize: expectedSize
                ) { @Sendable [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.downloadProgress[requestID] = progress
                        onProgress?(progress)
                    }
                }
            }

            _ = try importedStore.moveIntoStore(from: temporary, fileName: fileName)
            let asset = importedStore.register(
                imageID: request.imageID,
                mediaType: request.type,
                fileName: fileName,
                fileSize: written,
                rating: item?.rating,
                captureDate: item?.date,
                orientation: item?.orientation,
                aspectRatio: item?.metadataAspectRatio.map { Double($0) }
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
            if CameraHTTPSClient.isCancellation(error) {
                return false
            }
            lastError = error.localizedDescription
            eventLog.log(
                "下载 \(request.imageID) 失败：\(error.localizedDescription)",
                level: .error,
                category: "相册"
            )
            reportLinkFailureIfNeeded(error, context: "下载文件")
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
        refreshCameraTransferBusy()
        eventLog.log(
            "开始批量下载 \(orderedItems.count) 项（共 \(jobs.count) 个文件），按选择顺序串行执行。",
            category: "相册"
        )
        defer {
            batchProgress = nil
            refreshCameraTransferBusy()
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
        refreshCameraTransferBusy()
    }

    // MARK: - 内部辅助

    /// 包裹一次交互式相机网络请求：仅在真正发起请求期间把相册标记为繁忙，缓存命中不会走到这里。
    private func withInteractiveTransfer<T>(
        _ operation: () async throws -> T
    ) async rethrows -> T {
        let transferID = UUID()
        activeInteractiveTransferIDs.insert(transferID)
        refreshCameraTransferBusy()
        defer {
            activeInteractiveTransferIDs.remove(transferID)
            refreshCameraTransferBusy()
        }
        return try await operation()
    }

    /// 由所有传输来源派生轻量繁忙标记，供监看服务决定是否让出相机会话。
    private func refreshCameraTransferBusy() {
        let busy = !activeDownloads.isEmpty
            || batchProgress != nil
            || shareProgress != nil
            || isLoading
            || isRefreshing
            || isLoadingMore
            || !activeInteractiveTransferIDs.isEmpty
        if isCameraTransferBusy != busy {
            isCameraTransferBusy = busy
        }
    }

    private func withThumbnailsPaused<T>(
        _ operation: () async throws -> T
    ) async rethrows -> T {
        await thumbnailGate.beginPause()
        do {
            let result = try await operation()
            await thumbnailGate.endPause()
            return result
        } catch {
            await thumbnailGate.endPause()
            throw error
        }
    }

    /// 相机在刚切换完卡槽时 `count` 偶发返回瞬时忙/超时，对齐 LUMIX Lab `L0` 退避重试策略（最多 5 次）。
    private func fetchCountWithRetry(rating: String?) async throws -> Int {
        var attempt = 0
        while true {
            do {
                return try await httpClient.fetchCount(rating: rating)
            } catch {
                attempt += 1
                guard attempt < 5,
                      !CameraHTTPSClient.isCancellation(error),
                      !CameraHTTPSClient.isLinkFailure(error),
                      !Task.isCancelled else {
                    throw error
                }
                try await Task.sleep(nanoseconds: 800_000_000)
            }
        }
    }

    /// 缩略图拉取带一次重试。
    ///
    /// 相机嵌入式 HTTPS 服务在并发缩略图请求下偶尔会卡到超时（真机日志 2026-12-09 22:39
    /// 「加载缩略图：The request timed out」）。这类失败链路与鉴权均正常，
    /// 直接放弃会让网格永久停在骨架屏，因此退避后重试一次。
    private static func fetchThumbnailWithRetry(
        httpClient: CameraHTTPSClient,
        imageID: String,
        category: Int,
        burstID: String?
    ) async throws -> Data {
        do {
            return try await httpClient.fetchThumbnail(
                imageID: imageID,
                category: category,
                burstID: burstID
            )
        } catch {
            guard !CameraHTTPSClient.isCancellation(error),
                  !CameraHTTPSClient.isLinkFailure(error),
                  !Task.isCancelled else {
                throw error
            }
            try? await Task.sleep(nanoseconds: 600_000_000)
            return try await httpClient.fetchThumbnail(
                imageID: imageID,
                category: category,
                burstID: burstID
            )
        }
    }

    /// 通信类错误统一上报：Wi-Fi 管理器会探测相机是否仍在网，不可达时回落到「相机已断开」并给出重连入口。
    private func reportLinkFailureIfNeeded(_ error: Error?, context: String) {
        guard let error, CameraHTTPSClient.isLinkFailure(error) else {
            return
        }
        let now = Date()
        if let lastLinkFailureReport, now.timeIntervalSince(lastLinkFailureReport) < 5 {
            return
        }
        lastLinkFailureReport = now
        eventLog.log(
            "检测到相机通信异常（\(context)）：\(error.localizedDescription)，开始校验链路。",
            level: .warning,
            category: "相册"
        )
        wifiManager.reportCommunicationFailure(reason: context)
    }

    private func cache(for category: Int) -> NSCache<NSString, UIImage> {
        category == 1 ? gridImageCache : previewImageCache
    }

    /// 按像素估算缓存成本（字节），供 `NSCache.totalCostLimit` 精确淘汰。
    private static func cacheCost(for image: UIImage) -> Int {
        let scale = image.scale
        let pixels = image.size.width * scale * image.size.height * scale
        return Int(max(pixels * 4, 1))
    }

    private func thumbnailCacheKey(
        for item: CameraGalleryItem,
        category: Int
    ) -> NSString {
        "\(item.imageID)#\(category)#\(item.burstID ?? "")" as NSString
    }

    private func thumbnailDiskCacheKey(for item: CameraGalleryItem) -> String {
        let components = [
            item.imageID,
            item.burstID ?? "",
            item.fileName ?? "",
            item.dateWithMs ?? item.date ?? "",
            item.fileSize.map(String.init) ?? ""
        ]
        return components.joined(separator: "|")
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

    private func recordThumbnailAspectRatio(_ image: UIImage, for item: CameraGalleryItem) {
        guard let ratio = Self.aspectRatio(for: image) else {
            return
        }
        if thumbnailAspectRatios[item.selectionKey] != ratio {
            thumbnailAspectRatios[item.selectionKey] = ratio
        }
    }

    private nonisolated static func aspectRatio(for image: UIImage) -> CGFloat? {
        guard image.size.width > 0, image.size.height > 0 else {
            return nil
        }
        return image.size.width / image.size.height
    }

    private nonisolated static func decodeImage(
        data: Data,
        maxPixel: Int,
        fallbackEXIFOrientation: Int? = nil
    ) -> UIImage? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let image = ImportedAssetStore.downsample(
               source: source,
               maxPixel: maxPixel,
               fallbackEXIFOrientation: fallbackEXIFOrientation,
               trimLetterboxBars: true
           ) {
            return image
        }
        guard let base = UIImage(data: data) else {
            return nil
        }
        if base.imageOrientation == .up,
           let fallbackEXIFOrientation,
           let cgImage = base.cgImage,
           let uiOrientation = ImportedAssetStore.uiImageOrientation(fromEXIF: fallbackEXIFOrientation) {
            let trimmed = CameraThumbnailCropper.trimLetterboxBars(from: cgImage)
            return UIImage(cgImage: trimmed, scale: base.scale, orientation: uiOrientation)
        }
        return base.preparingForDisplay()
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

/// 缩略图串行与让步闸门：限制并发数并支持在列表翻页、原图下载期间暂停新请求，且等待中的取消会立刻释放。
actor ThumbnailRequestGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<UInt64?, Never>
    }

    private let maxConcurrent: Int
    private var activeCount = 0
    private var pauseCount = 0
    private var epoch: UInt64 = 0
    private var waiters: [Waiter] = []

    init(maxConcurrent: Int = 1) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func acquire() async -> UInt64? {
        if Task.isCancelled {
            return nil
        }
        if pauseCount == 0 && activeCount < maxConcurrent {
            activeCount += 1
            return epoch
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else if pauseCount == 0 && activeCount < maxConcurrent {
                    activeCount += 1
                    continuation.resume(returning: epoch)
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    func release(_ token: UInt64) {
        guard token == epoch else {
            return
        }
        activeCount = max(0, activeCount - 1)
        drainIfReady()
    }

    func beginPause() {
        pauseCount += 1
    }

    func endPause() {
        pauseCount = max(0, pauseCount - 1)
        drainIfReady()
    }

    func reset() {
        epoch &+= 1
        activeCount = 0
        pauseCount = 0
        let cancelled = waiters
        waiters.removeAll()
        for waiter in cancelled {
            waiter.continuation.resume(returning: nil)
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: nil)
    }

    private func drainIfReady() {
        while pauseCount == 0 && activeCount < maxConcurrent && !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            activeCount += 1
            waiter.continuation.resume(returning: epoch)
        }
    }
}

/// 列表缩略图磁盘 LRU 缓存：存放在 `Library/Caches/LumixThumbnailCache`，上限 300 MiB，超限时按最近访问时间淘汰最旧文件。
actor ThumbnailDiskCache {
    static let maxBytes: UInt64 = 300 * 1024 * 1024
    private static let trimTargetBytes: UInt64 = 270 * 1024 * 1024
    private static let directoryName = "LumixThumbnailCache"

    private let fileManager = FileManager.default
    private let cacheDirectory: URL
    private var estimatedBytes: UInt64?
    private var writesSinceAudit = 0

    init(directory: URL? = nil) {
        if let directory {
            self.cacheDirectory = directory
        } else {
            let cachesRoot = FileManager.default.urls(
                for: .cachesDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            self.cacheDirectory = cachesRoot.appendingPathComponent(
                Self.directoryName,
                isDirectory: true
            )
        }
    }

    func loadData(forKey key: String) -> Data? {
        let url = fileURL(forKey: key)
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return nil
        }
        // 更新修改时间，维护 LRU 访问热度。
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    func store(_ data: Data, forKey key: String) {
        guard !data.isEmpty else {
            return
        }
        ensureDirectoryExists()
        let url = fileURL(forKey: key)
        let previousSize = fileSize(at: url)
        do {
            try data.write(to: url, options: .atomic)
            let newSize = UInt64(data.count)
            if let current = estimatedBytes {
                estimatedBytes = current >= previousSize
                    ? (current - previousSize + newSize)
                    : newSize
            }
            writesSinceAudit += 1
            if (estimatedBytes ?? 0) > Self.maxBytes || writesSinceAudit >= 40 {
                trimIfNeeded()
            }
        } catch {
            // 磁盘写入失败不影响内存态展示。
        }
    }

    func totalBytes() -> UInt64 {
        let entries = listEntries()
        let total = entries.reduce(UInt64(0)) { $0 + $1.size }
        estimatedBytes = total
        return total
    }

    func clearAll() -> UInt64 {
        let freed = totalBytes()
        try? fileManager.removeItem(at: cacheDirectory)
        estimatedBytes = 0
        writesSinceAudit = 0
        return freed
    }

    private func trimIfNeeded() {
        writesSinceAudit = 0
        var entries = listEntries()
        var total = entries.reduce(UInt64(0)) { $0 + $1.size }
        guard total > Self.maxBytes else {
            estimatedBytes = total
            return
        }
        // 按最近访问/修改时间从旧到新排序，淘汰最久未使用的缩略图直到回落至 270 MiB。
        entries.sort { $0.modified < $1.modified }
        for entry in entries {
            guard total > Self.trimTargetBytes else {
                break
            }
            try? fileManager.removeItem(at: entry.url)
            total = total >= entry.size ? (total - entry.size) : 0
        }
        estimatedBytes = total
    }

    private func ensureDirectoryExists() {
        if !fileManager.fileExists(atPath: cacheDirectory.path) {
            try? fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        }
    }

    private func fileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return cacheDirectory.appendingPathComponent("\(digest).jpg")
    }

    private func fileSize(at url: URL) -> UInt64 {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize,
              size > 0 else {
            return 0
        }
        return UInt64(size)
    }

    private func listEntries() -> [(url: URL, size: UInt64, modified: Date)] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey]
            ) else {
                return nil
            }
            let size = UInt64(max(0, values.fileSize ?? 0))
            let modified = values.contentModificationDate ?? .distantPast
            return (url, size, modified)
        }
    }
}
