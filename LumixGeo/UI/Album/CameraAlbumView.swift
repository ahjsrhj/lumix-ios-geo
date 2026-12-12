import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 首屏加载键：只有相册活跃、Wi-Fi 就绪且监看未占用相机时才允许触发加载。
private struct AlbumLoadKey: Equatable {
    let isActive: Bool
    let isLiveViewOwning: Bool
    let isReady: Bool
}

/// 「相册」Tab：iOS 相册风格 5 列等宽正方形网格、点击原位放大全屏预览（支持左右切换与下拉退场）、
/// 下拉刷新与按需上拉分页、多选下载写入系统相册及临时目录 AirDrop 分享。
struct CameraAlbumView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.scenePhase) private var scenePhase

    @Binding var showingPairing: Bool
    @Binding var showingDiagnostics: Bool

    /// 相册 Tab 是否处于前台活跃态；Wave 2 由 MainTabView 传入，默认 true 保持既有调用兼容。
    var isActive: Bool = true
    /// 监看是否正占用相机会话；为 true 时相册不主动拉取首屏。
    var isLiveViewOwning: Bool = false
    /// 等待监看完全停流；避免 playmode/stop-stream 与相册首屏请求竞态。
    var onWaitLiveViewStopped: (() async -> Void)? = nil

    @Namespace private var albumNamespace
    @State private var cellFrameStore = PhotoCellFrameStore()

    /// 多选结果，按用户点选顺序保存，保证下载与分享顺序与选择顺序一致。
    @State private var selection: [String] = []
    @State private var isSelecting = false

    @State private var isShowingPreview = false
    /// 单独控制网格源单元格的隐身状态：退场缩放落位后先恢复源单元格可见，再卸载全屏容器，实现零闪烁无缝交接。
    @State private var isHidingPreviewSourceCell = false
    @State private var currentPreviewKey = ""
    @State private var burstItem: CameraGalleryItem?
    @State private var shareBatch: PreparedShareBatch?
    @State private var shareTask: Task<Void, Never>?

    @State private var preferredJPEGSize: CameraImageSize = .original
    @State private var preferLightShare = true
    @State private var showingDisconnectConfirmation = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 5)

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                GlassAmbientCanvas()

                content

                if isSelecting {
                    floatingSelectionBar
                        .zIndex(10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .safeAreaInset(edge: .top) {
                floatingHeader
            }
            .navigationTitle("相册")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .animation(.snappy, value: isSelecting)
            .animation(.snappy, value: coordinator.wifiManager.state)
            .sensoryFeedback(.selection, trigger: selection.count)
            // 使用透明全屏容器 + 关闭系统默认滑入滑出，由 PhotoPreviewView 接管原位弹簧放大与下拉仅缩放照片的动效；
            // 传入稳定列表 `items`（而非每解完一张缩略图就变动的 `visibleItems`），并在预览期间暂停后台缩略图预取，
            // 彻底杜绝列表加载更多或后台缩略图就绪时引起的大图闪烁。
            .fullScreenCover(isPresented: $isShowingPreview) {
                PhotoPreviewView(
                    items: coordinator.albumService.items,
                    currentKey: $currentPreviewKey,
                    frameStore: cellFrameStore,
                    preferredJPEGSize: preferredJPEGSize,
                    saveToPhotoLibrary: true,
                    preferLightShare: preferLightShare,
                    onReachNearEnd: {
                        guard coordinator.albumService.canLoadMore else {
                            return
                        }
                        Task {
                            await coordinator.albumService.loadMore(
                                ignoringThumbnailResolutionGate: true
                            )
                        }
                    },
                    onRevealSourceCell: {
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            isHidingPreviewSourceCell = false
                        }
                    },
                    onDismissComplete: {
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            isHidingPreviewSourceCell = false
                            isShowingPreview = false
                        }
                    }
                )
                .environmentObject(coordinator)
                .presentationBackground(.clear)
            }
            .onChange(of: isShowingPreview) { _, showing in
                if !showing {
                    isHidingPreviewSourceCell = false
                    coordinator.albumService.endPrefetchPause(.preview)
                }
            }
            .sheet(item: $burstItem) { item in
                BurstGroupView(
                    item: item,
                    preferredJPEGSize: preferredJPEGSize,
                    saveToPhotoLibrary: true,
                    preferLightShare: preferLightShare
                )
                .environmentObject(coordinator)
                .presentationDragIndicator(.visible)
            }
            .cameraShareSheet($shareBatch, albumService: coordinator.albumService)
            .confirmationDialog(
                "断开相机 Wi-Fi？",
                isPresented: $showingDisconnectConfirmation,
                titleVisibility: .visible
            ) {
                Button("断开并恢复定位", role: .destructive) {
                    shareTask?.cancel()
                    selection.removeAll()
                    isSelecting = false
                    coordinator.disconnectCameraAlbum()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(
                    coordinator.albumService.batchProgress != nil
                        || coordinator.albumService.shareProgress != nil
                        ? "当前仍有传输任务进行中，断开后会立即中止并关闭相机 Wi-Fi。"
                        : "将通知相机关闭 Wi-Fi 热点，并恢复蓝牙 GPS 同步。"
                )
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    coordinator.wifiManager.resumeAfterManualJoin()
                }
            }
            .onDisappear {
                shareTask?.cancel()
            }
            .albumToast(
                coordinator.albumService,
                isActive: !isShowingPreview && burstItem == nil && shareBatch == nil,
                topPadding: 8
            )
        }
    }

    // MARK: - 顶部悬浮玻璃控制区

    private var floatingHeader: some View {
        VStack(spacing: 10) {
            GlassTopBar(
                showingPairing: $showingPairing,
                showingDiagnostics: $showingDiagnostics
            )

            if coordinator.wifiManager.state == .ready {
                filterBar
            }
        }
        .padding(.horizontal)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(spacing: 14) {
                    cameraCardSection
                }
                .padding(.top, 6)
                .padding(.bottom, isSelecting ? 104 : 28)
            }
            .refreshable {
                if coordinator.wifiManager.state == .ready {
                    await coordinator.albumService.reload(preservingExisting: true)
                }
            }
            .allowsHitTesting(!isShowingPreview)
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { newFrame in
                cellFrameStore.viewportFrame = newFrame
            }
            .onChange(of: currentPreviewKey) { _, newKey in
                // 仅当左右切图滑出当前屏幕可见范围时才同步滚动底层网格，确保退场精准落回目标方格且不干扰首屏位置。
                guard isShowingPreview,
                      !newKey.isEmpty,
                      !cellFrameStore.isVisibleInViewport(newKey) else {
                    return
                }
                scrollProxy.scrollTo(newKey, anchor: .center)
            }
        }
    }

    // MARK: - 相机相册状态机

    @ViewBuilder
    private var cameraCardSection: some View {
        switch coordinator.wifiManager.state {
        case .ready:
            statusBanners
                .padding(.horizontal)
            grid
                .task(id: AlbumLoadKey(
                    isActive: isActive,
                    isLiveViewOwning: isLiveViewOwning,
                    isReady: coordinator.wifiManager.state == .ready
                )) {
                    // 监看占用相机时绝不能让后台相册抢首屏；等其完全停流后再发 media/gallery 请求。
                    guard isActive,
                          coordinator.wifiManager.state == .ready,
                          !isLiveViewOwning else {
                        return
                    }
                    if let onWaitLiveViewStopped {
                        await onWaitLiveViewStopped()
                    }
                    // await 期间用户可能切回控制页重启监看：此处必须复查全部进入条件，
                    // 否则会在监看仍占用相机时发出 media/gallery 请求（.task(id:) 不会因 isLiveViewOwning 变化重跑）。
                    guard !Task.isCancelled,
                          isActive,
                          !isLiveViewOwning,
                          coordinator.wifiManager.state == .ready else {
                        return
                    }
                    await coordinator.albumService.loadInitialIfNeeded()
                }
        case .manualJoinRequired:
            manualJoinCard
                .padding(.horizontal)
        case .idle, .failed, .linkLost:
            connectCard
                .padding(.horizontal)
        default:
            progressCard
                .padding(.horizontal)
        }
    }

    private var connectCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("连接相机相册", systemImage: "wifi")

            Text("通过蓝牙读取相机 Wi-Fi 凭证并拉起相机热点，随后使用 HTTPS 懒加载浏览最新照片，支持直接下载到系统相册或临时 AirDrop 分享。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if let lastError = coordinator.wifiManager.lastError {
                Label(lastError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                coordinator.connectCameraAlbum()
            } label: {
                Label("连接相机相册", systemImage: "wifi.router")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(coordinator.connectionState != .ready)
        }
        .padding()
        .liquidGlassCard()
    }

    private var progressCard: some View {
        let statusText =
            (coordinator.wifiManager.isAutoReconnecting && coordinator.wifiManager.state == .readingCredentials)
            ? "正在自动重连相机 Wi-Fi…"
            : coordinator.wifiManager.state.displayName

        return VStack(spacing: 14) {
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text(statusText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(statusText)

            Button("取消") {
                coordinator.disconnectCameraAlbum()
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal)
        .liquidGlassCard()
    }

    private var manualJoinCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("请手动连接相机 Wi-Fi", systemImage: "wifi.exclamationmark")

            Text("当前构建未获得 HotspotConfiguration 权限，无法自动加入热点。请按下方信息在「系统设置 > Wi-Fi」中连接，然后切回本 App。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if let credentials = coordinator.wifiManager.credentials {
                GlassStatusRow(
                    title: "SSID",
                    value: credentials.ssid,
                    systemImage: "network"
                )
                GlassStatusRow(
                    title: "密码",
                    value: credentials.password,
                    systemImage: "key"
                )
                .privacySensitive()

                Button {
                    // 剪贴板仅本机可见且 2 分钟后自动失效，避免密码长期留在剪贴板。
                    UIPasteboard.general.setItems(
                        [[UTType.utf8PlainText.identifier: credentials.password]],
                        options: [
                            .localOnly: true,
                            .expirationDate: Date().addingTimeInterval(120)
                        ]
                    )
                    coordinator.albumService.toast = ToastMessage(
                        kind: .info,
                        text: "密码已复制，2 分钟后自动失效"
                    )
                } label: {
                    Label("复制密码", systemImage: "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .controlSize(.large)

                Button {
                    openSystemSettings()
                } label: {
                    Label("打开系统设置", systemImage: "gear")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            }

            HStack(spacing: 12) {
                Button {
                    coordinator.disconnectCameraAlbum()
                } label: {
                    Text("取消")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)

                Button {
                    coordinator.wifiManager.resumeAfterManualJoin()
                } label: {
                    Label("已连接，继续", systemImage: "arrow.right.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            }
            .controlSize(.large)
        }
        .padding()
        .liquidGlassCard()
    }

    private var filterBar: some View {
        VStack(spacing: 8) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Menu {
                        Button("全部") {
                            Task { await coordinator.albumService.setFilter(.all) }
                        }
                        Button("照片") {
                            Task { await coordinator.albumService.setFilter(.photos) }
                        }
                        Button("RAW") {
                            Task { await coordinator.albumService.setFilter(.raw) }
                        }
                        Button("视频") {
                            Task { await coordinator.albumService.setFilter(.videos) }
                        }
                        Menu("评分") {
                            ForEach(1...5, id: \.self) { star in
                                Button("\(star) 星") {
                                    Task {
                                        await coordinator.albumService.setFilter(
                                            .rating([star])
                                        )
                                    }
                                }
                            }
                        }
                    } label: {
                        Label(filterTitle, systemImage: "line.3.horizontal.decrease.circle")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .liquidGlassCapsule(interactive: true)
                    .glassEffectID("filter", in: albumNamespace)

                    Spacer(minLength: 0)

                    Menu {
                        Toggle("JPEG 下载保存压缩小图", isOn: Binding(
                            get: { preferredJPEGSize == .compressed },
                            set: { preferredJPEGSize = $0 ? .compressed : .original }
                        ))
                        Toggle("分享复合格式时仅发成片 (JPEG/HEIF)", isOn: $preferLightShare)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .liquidGlassCircle(interactive: true)
                    .glassEffectID("options", in: albumNamespace)
                    .accessibilityLabel("下载与分享选项")

                    Button {
                        withAnimation(.snappy) {
                            isSelecting.toggle()
                            if !isSelecting {
                                selection.removeAll()
                            }
                        }
                    } label: {
                        Image(systemName: isSelecting ? "xmark" : "checklist")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isSelecting ? Color.white : Color.primary)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .liquidGlassCircle(
                        tint: isSelecting ? .accentColor : nil,
                        interactive: true
                    )
                    .glassEffectID("select", in: albumNamespace)
                    .accessibilityLabel(isSelecting ? "取消多选" : "多选照片")

                    Button {
                        showingDisconnectConfirmation = true
                    } label: {
                        Image(systemName: "wifi.slash")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.orange)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .liquidGlassCircle(tint: .orange, interactive: true)
                    .glassEffectID("disconnect", in: albumNamespace)
                    .accessibilityLabel("断开相机 Wi-Fi")
                }
            }

            HStack(spacing: 8) {
                Text("已加载 \(coordinator.albumService.visibleItems.count) / 共 \(coordinator.albumService.totalCount) 项 · 最新优先")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if coordinator.albumService.isLoadingThumbnails || coordinator.albumService.isPrefetchingThumbnails {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("正在加载缩略图")
                }

                Spacer()
            }
        }
    }

    @ViewBuilder
    private var statusBanners: some View {
        if let summary = coordinator.albumService.batchSummary {
            HStack(spacing: 10) {
                Image(systemName: summary.failed.isEmpty
                      ? "checkmark.circle.fill"
                      : "exclamationmark.triangle.fill")
                    .foregroundStyle(summary.failed.isEmpty ? Color.green : Color.orange)
                Text(summaryDescription(summary))
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    withAnimation(.snappy) {
                        coordinator.albumService.clearBatchSummary()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("关闭下载摘要")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .liquidGlassCard()
        }
    }

    private func summaryDescription(_ summary: BatchDownloadSummary) -> String {
        if summary.failed.isEmpty {
            return "已下载 \(summary.succeeded.count) 个文件到「松下相机」相册"
        }
        return "成功 \(summary.succeeded.count) 个，失败 \(summary.failed.count) 个"
    }

    private var filterTitle: String {
        switch coordinator.albumService.filter {
        case .all:
            return "全部"
        case .photos:
            return "照片"
        case .raw:
            return "RAW"
        case .videos:
            return "视频"
        case .rating(let values):
            return values.sorted().map { "\($0)★" }.joined(separator: " ")
        }
    }

    @ViewBuilder
    private var grid: some View {
        let items = coordinator.albumService.items
        let visibleItems = coordinator.albumService.visibleItems
        if coordinator.albumService.isLoading
            || (visibleItems.isEmpty && !items.isEmpty) {
            loadingPlaceholder
        } else if items.isEmpty {
            ContentUnavailableView(
                "相机卡内暂无匹配的照片",
                systemImage: "photo.on.rectangle.angled",
                description: Text("试试在筛选中切换为「全部」，或下拉刷新重试。")
            )
            .padding(.horizontal)
            .padding(.vertical, 24)
        } else {
            // 5 列等宽正方形网格：距离末尾 20 张（4 行）时静默触发下一页，
            // 且仅在上一页每张照片都完成缩略图解析后才允许触发，不在顶部空转连载。
            let prefetchThresholdIndex = max(0, visibleItems.count - 20)
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(Array(visibleItems.enumerated()), id: \.element.selectionKey) { index, item in
                    AlbumGridCell(
                        item: item,
                        isSelected: selection.contains(item.imageID),
                        isSelecting: isSelecting
                    )
                    .id(item.selectionKey)
                    .opacity(isHidingPreviewSourceCell && currentPreviewKey == item.selectionKey ? 0 : 1)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .global)
                    } action: { newFrame in
                        cellFrameStore.update(newFrame, for: item.selectionKey)
                    }
                    .onTapGesture {
                        handleTap(item)
                    }
                    .onAppear {
                        if coordinator.albumService.canLoadMore,
                           !coordinator.albumService.isResolvingCurrentPageThumbnails,
                           index >= prefetchThresholdIndex {
                            Task {
                                await coordinator.albumService.loadMore()
                            }
                        }
                    }
                }
            }

            paginationFooter
                .padding(.horizontal)
                .padding(.top, 10)
        }
    }

    @ViewBuilder
    private var paginationFooter: some View {
        let visibleCount = coordinator.albumService.visibleItems.count
        if !coordinator.albumService.canLoadMore,
           !coordinator.albumService.isLoadingMore,
           !coordinator.albumService.isResolvingCurrentPageThumbnails,
           visibleCount > 0 {
            Text("已加载全部 \(visibleCount) 项")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
        }
    }

    /// 首屏加载提示：不渲染预设方块骨架，等真实缩略图就绪后直接展示。
    private var loadingPlaceholder: some View {
        HStack(spacing: 8) {
            ProgressView()
            Text("正在加载最新照片…")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .liquidGlassCapsule()
        .padding(.vertical, 48)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("正在加载最新照片")
    }

    // MARK: - 底部悬浮玻璃多选操作栏（全选 / AirDrop 分享 / 下载 / 取消）

    private var floatingSelectionBar: some View {
        let items = coordinator.albumService.visibleItems
        let isAllSelected = !items.isEmpty && selection.count == items.count
        let isDownloading = coordinator.albumService.batchProgress != nil
        let isSharing = coordinator.albumService.shareProgress != nil
        let isBusy = isDownloading || isSharing

        return VStack(spacing: 8) {
            if isSharing, let progress = coordinator.albumService.shareProgress {
                HStack(spacing: 10) {
                    ProgressView(value: progress)
                    Text("\(coordinator.albumService.shareStatusText ?? "准备分享…") \(Int(progress * 100))%")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .lineLimit(1)
                    Button("取消") {
                        shareTask?.cancel()
                    }
                    .font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .liquidGlassCapsule(tint: .blue)
                .padding(.horizontal)
                .transition(.opacity)
            } else if isDownloading, let progress = coordinator.albumService.batchProgress {
                HStack(spacing: 10) {
                    ProgressView(value: progress)
                    Text("正在下载… \(Int(progress * 100))%")
                        .font(.caption.monospacedDigit().weight(.semibold))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .liquidGlassCapsule()
                .padding(.horizontal)
                .transition(.opacity)
            }

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        if isAllSelected {
                            selection.removeAll()
                        } else {
                            selection = items.map(\.imageID)
                        }
                    } label: {
                        Label(
                            isAllSelected ? "反选" : "全选",
                            systemImage: isAllSelected ? "xmark.circle" : "checkmark.circle"
                        )
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .liquidGlassCapsule(interactive: !isBusy && !items.isEmpty)
                    .glassEffectID("selectAll", in: albumNamespace)
                    .disabled(isBusy || items.isEmpty)

                    Button {
                        shareSelectedCameraItems()
                    } label: {
                        Label("分享", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .liquidGlassCapsule(
                        tint: selection.isEmpty || isBusy ? nil : .blue,
                        interactive: !selection.isEmpty && !isBusy
                    )
                    .glassEffectID("share", in: albumNamespace)
                    .disabled(selection.isEmpty || isBusy)
                    .accessibilityLabel("下载到临时目录并通过 AirDrop 分享所选 \(selection.count) 项")

                    Button {
                        let selected = orderedSelectedItems()
                        Task {
                            await coordinator.albumService.download(
                                items: selected,
                                preferredJPEGSize: preferredJPEGSize,
                                saveToPhotoLibrary: true
                            )
                            selection.removeAll()
                            isSelecting = false
                        }
                    } label: {
                        Label("下载 \(selection.count)", systemImage: "arrow.down.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .liquidGlassCapsule(
                        tint: selection.isEmpty || isBusy ? nil : .accentColor,
                        interactive: !selection.isEmpty && !isBusy
                    )
                    .glassEffectID("download", in: albumNamespace)
                    .disabled(selection.isEmpty || isBusy)

                    Button {
                        selection.removeAll()
                        isSelecting = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .liquidGlassCircle(interactive: !isBusy)
                    .glassEffectID("cancel", in: albumNamespace)
                    .disabled(isBusy)
                    .accessibilityLabel("退出多选")
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 10)
        }
        .blocksBackgroundTaps()
    }

    // MARK: - 辅助

    private func orderedSelectedItems() -> [CameraGalleryItem] {
        let byID = Dictionary(
            coordinator.albumService.items.map { ($0.imageID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return selection.compactMap { byID[$0] }
    }

    private func shareSelectedCameraItems() {
        let selected = orderedSelectedItems()
        guard !selected.isEmpty else {
            return
        }
        shareTask?.cancel()
        shareTask = Task {
            let batch = await coordinator.albumService.prepareShareBatch(
                for: selected,
                preferDisplayableMedia: preferLightShare
            )
            if let batch {
                shareBatch = batch
                selection.removeAll()
                isSelecting = false
            }
        }
    }

    private func handleTap(_ item: CameraGalleryItem) {
        if isSelecting {
            if let index = selection.firstIndex(of: item.imageID) {
                selection.remove(at: index)
            } else {
                selection.append(item.imageID)
            }
            return
        }

        if item.isBurst {
            burstItem = item
        } else {
            coordinator.albumService.beginPrefetchPause(.preview)
            currentPreviewKey = item.selectionKey
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                isHidingPreviewSourceCell = true
                isShowingPreview = true
            }
        }
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
            return
        }
        UIApplication.shared.open(url)
    }
}

/// iOS 相册风格正方形网格单元：居中按比例充满方框（不拉伸、无黑边），同步命中预解码缓存。
struct AlbumGridCell: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    let item: CameraGalleryItem
    let isSelected: Bool
    let isSelecting: Bool
    /// 是否为连拍组展开后的帧：只有连拍帧的缩略图请求才允许携带 `BurstId`。
    var isBurstFrame: Bool = false

    @State private var thumbnail: UIImage?

    private var compactBadgeText: String? {
        switch item.mediaType {
        case .raw:
            return "RAW"
        case .rawPlusJPEG:
            return "R+J"
        case .rawPlusHEIF:
            return "R+H"
        case .heif:
            return "HEIF"
        case .mp4:
            return "MP4"
        case .mov:
            return "MOV"
        case .jpeg, .none:
            return nil
        }
    }

    var body: some View {
        let displayImage = thumbnail
            ?? coordinator.albumService.cachedThumbnailImage(for: item, category: 1)

        ZStack {
            // 透明底 + overlay(.scaledToFill) + clipped：严格保持 1:1 正方形并居中无拉伸填满方框。
            Color.clear
                .overlay {
                    if let displayImage {
                        Image(uiImage: displayImage)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .clipped()

            VStack {
                HStack(alignment: .top, spacing: 2) {
                    if let badge = compactBadgeText {
                        Text(badge)
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(.black.opacity(0.55), in: .capsule)
                    }

                    Spacer(minLength: 0)

                    if item.isBurst {
                        Image(systemName: "square.stack.3d.up.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.white)
                            .padding(3)
                            .background(.black.opacity(0.55), in: .circle)
                    }
                }

                Spacer()

                if isSelecting {
                    HStack {
                        Spacer()
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(isSelected ? Color.accentColor : Color.white)
                            .background(
                                Circle()
                                    .fill(isSelected ? Color.white : Color.black.opacity(0.25))
                                    .padding(1.5)
                            )
                            .shadow(color: .black.opacity(0.35), radius: 2)
                    }
                }
            }
            .padding(4)
            .accessibilityHidden(true)
        }
        .aspectRatio(1, contentMode: .fit)
        .clipped()
        .overlay {
            if isSelecting && isSelected {
                Rectangle()
                    .strokeBorder(Color.accentColor, lineWidth: 2.5)
            }
        }
        .contentShape(Rectangle())
        .task(id: item.selectionKey) {
            if let cached = coordinator.albumService.cachedThumbnailImage(for: item, category: 1) {
                thumbnail = cached
                return
            }
            guard let loaded = await coordinator.albumService.thumbnailImage(
                for: item,
                category: 1,
                isBurstFrame: isBurstFrame
            ) else {
                return
            }
            withAnimation(.easeOut(duration: 0.2)) {
                thumbnail = loaded
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
        .accessibilityValue(isSelecting ? (isSelected ? "已选中" : "未选中") : "")
        .accessibilityAddTraits(
            isSelected && isSelecting
                ? [.isButton, .isSelected]
                : [.isButton]
        )
        .accessibilityHint(
            isSelecting
                ? "双击切换选中"
                : (item.isBurst ? "双击展开连拍组" : "双击查看大图")
        )
    }

    private var accessibilityDescription: String {
        var parts: [String] = []
        if let fileName = item.fileName {
            parts.append(fileName)
        }
        if let mediaType = item.mediaType {
            parts.append(mediaType.displayName)
        }
        if item.isBurst {
            parts.append("连拍组")
        }
        return parts.isEmpty ? "照片" : parts.joined(separator: "，")
    }
}
