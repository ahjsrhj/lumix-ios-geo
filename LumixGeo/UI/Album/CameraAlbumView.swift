import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 「相册」Tab：首屏懒加载最新 20 张、从新到旧排列、下拉刷新与上拉分页、多选下载/临时目录 AirDrop 分享及本地管理。
struct CameraAlbumView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.scenePhase) private var scenePhase

    @Binding var showingPairing: Bool
    @Binding var showingDiagnostics: Bool

    @Namespace private var albumNamespace
    @State private var segment: AlbumSegment = .cameraCard
    /// 相机卡多选结果，按用户点选顺序保存，保证下载与分享顺序与选择顺序一致。
    @State private var selection: [String] = []
    @State private var isSelecting = false
    /// 已导入多选状态与分享项。
    @State private var importedSelection: Set<UUID> = []
    @State private var isSelectingImported = false
    @State private var importedShareBatch: ImportedShareBatch?
    @State private var pendingDeleteImportedBatch = false
    @State private var isSavingImportedBatch = false

    @State private var previewItem: CameraGalleryItem?
    @State private var burstItem: CameraGalleryItem?
    @State private var shareBatch: PreparedShareBatch?
    @State private var shareTask: Task<Void, Never>?

    @State private var preferredJPEGSize: CameraImageSize = .original
    @State private var saveToPhotoLibrary = true
    @State private var preferLightShare = true
    @State private var showingDisconnectConfirmation = false

    private var hasActiveBottomBar: Bool {
        (segment == .cameraCard && isSelecting)
            || (segment == .imported && isSelectingImported)
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                GlassAmbientCanvas()

                content

                if segment == .cameraCard && isSelecting {
                    floatingSelectionBar
                        .zIndex(10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if segment == .imported && isSelectingImported {
                    floatingImportedSelectionBar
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
            .animation(.snappy, value: segment)
            .animation(.snappy, value: isSelecting)
            .animation(.snappy, value: isSelectingImported)
            .animation(.snappy, value: coordinator.wifiManager.state)
            .sensoryFeedback(.selection, trigger: selection.count)
            .sensoryFeedback(.selection, trigger: importedSelection.count)
            .sensoryFeedback(.selection, trigger: segment)
            // 沉浸式全出血预览用 fullScreenCover，避免 sheet 圆角裁切与下滑误关。
            .fullScreenCover(item: $previewItem) { item in
                PhotoPreviewView(
                    item: item,
                    preferredJPEGSize: preferredJPEGSize,
                    saveToPhotoLibrary: saveToPhotoLibrary,
                    preferLightShare: preferLightShare
                )
                .environmentObject(coordinator)
            }
            .sheet(item: $burstItem) { item in
                BurstGroupView(
                    item: item,
                    preferredJPEGSize: preferredJPEGSize,
                    saveToPhotoLibrary: saveToPhotoLibrary,
                    preferLightShare: preferLightShare
                )
                .environmentObject(coordinator)
                .presentationDragIndicator(.visible)
            }
            .sheet(item: $importedShareBatch) { batch in
                ActivityShareSheet(urls: batch.urls)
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
                isActive: previewItem == nil && burstItem == nil && shareBatch == nil,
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

            segmentControl

            if segment == .cameraCard, coordinator.wifiManager.state == .ready {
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
        ScrollView {
            VStack(spacing: 14) {
                switch segment {
                case .cameraCard:
                    cameraCardSection
                case .imported:
                    ImportedAlbumView(
                        isSelecting: $isSelectingImported,
                        selection: $importedSelection,
                        shareBatch: $importedShareBatch,
                        pendingDeleteBatch: $pendingDeleteImportedBatch
                    )
                    .environmentObject(coordinator)
                }
            }
            .padding(.top, 6)
            .padding(.bottom, hasActiveBottomBar ? 104 : 28)
        }
        .refreshable {
            if segment == .cameraCard, coordinator.wifiManager.state == .ready {
                await coordinator.albumService.reload(preservingExisting: true)
            }
        }
    }

    private var segmentControl: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                ForEach(AlbumSegment.allCases) { item in
                    Button {
                        withAnimation(.snappy) {
                            segment = item
                            selection.removeAll()
                            isSelecting = false
                            importedSelection.removeAll()
                            isSelectingImported = false
                        }
                    } label: {
                        Text(item.displayName)
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 44)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .liquidGlassCapsule(
                        tint: segment == item ? .accentColor : nil,
                        interactive: true
                    )
                    .glassEffectID(item.rawValue, in: albumNamespace)
                    .accessibilityAddTraits(segment == item ? [.isSelected] : [])
                }
            }
        }
    }

    // MARK: - 相机卡

    @ViewBuilder
    private var cameraCardSection: some View {
        switch coordinator.wifiManager.state {
        case .ready:
            statusBanners
                .padding(.horizontal)
            grid
                .task(id: coordinator.wifiManager.state) {
                    // 鉴权成功后自动懒加载首屏最新 20 张。
                    await coordinator.albumService.loadInitialIfNeeded()
                }
        case .manualJoinRequired:
            manualJoinCard
                .padding(.horizontal)
        case .linkLost:
            linkLostCard
                .padding(.horizontal)
        case .idle, .failed:
            connectCard
                .padding(.horizontal)
        default:
            progressCard
                .padding(.horizontal)
        }
    }

    /// 相机链路已确认中断：明确告知「相机已断开」并给出重连入口，而不是让界面卡在「加载失败」。
    private var linkLostCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("相机已断开", systemImage: "wifi.slash")

            Text(
                coordinator.wifiManager.lastError
                    ?? "与相机的 Wi-Fi 通信已中断，相册内容已清空。请确认相机 Wi-Fi 热点仍处于开启状态后重新连接。"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Button {
                coordinator.connectCameraAlbum()
            } label: {
                Label("重新连接相机", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(coordinator.connectionState != .ready)

            Button {
                coordinator.disconnectCameraAlbum()
            } label: {
                Text("关闭相机 Wi-Fi 并恢复定位")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        }
        .padding()
        .liquidGlassCard()
    }

    private var connectCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("连接相机相册", systemImage: "wifi")

            Text("通过蓝牙读取相机 Wi-Fi 凭证并拉起相机热点，随后使用 HTTPS 懒加载浏览最新照片，支持直接下载或临时 AirDrop 分享（不进手机相册）。")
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
        VStack(spacing: 14) {
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text(coordinator.wifiManager.state.displayName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(coordinator.wifiManager.state.displayName)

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
                        Toggle("下载后写入系统相册", isOn: $saveToPhotoLibrary)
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
        if let lastError = coordinator.albumService.lastError {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(lastError)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("重试") {
                    Task {
                        if coordinator.albumService.currentSD == nil {
                            await coordinator.albumService.loadInitialIfNeeded()
                        } else {
                            await coordinator.albumService.reload(preservingExisting: true)
                        }
                    }
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
            }
            .padding()
            .liquidGlassCard()
        }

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
            return summary.savedToPhotoLibrary
                ? "已下载 \(summary.succeeded.count) 个文件到「松下相机」相册"
                : "已下载 \(summary.succeeded.count) 个文件到「已导入」"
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
            || (visibleItems.isEmpty && !items.isEmpty && coordinator.albumService.isPrefetchingThumbnails) {
            loadingPlaceholder
        } else if items.isEmpty {
            ContentUnavailableView(
                "相机卡内暂无匹配的照片",
                systemImage: "photo.on.rectangle.angled",
                description: Text("试试在筛选中切换为「全部」，或下拉刷新重试。")
            )
            .padding(.horizontal)
            .padding(.vertical, 24)
        } else if visibleItems.isEmpty {
            ContentUnavailableView {
                Label("未能加载缩略图", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("相机缩略图暂时不可用，请重试。")
            } actions: {
                Button("重新加载") {
                    Task {
                        await coordinator.albumService.reload(preservingExisting: false)
                    }
                }
                .buttonStyle(.glassProminent)
            }
            .padding(.horizontal)
            .padding(.vertical, 24)
        } else {
            let prefetchThresholdIndex = max(0, visibleItems.count - 4)
            let canTriggerMoreByCount = visibleItems.count >= max(1, items.count - 4)
            WaterfallGrid(
                visibleItems,
                columnCount: 3,
                spacing: 2,
                id: \.imageID,
                aspectRatio: { item in
                    coordinator.albumService.resolvedAspectRatio(for: item) ?? 1.0
                }
            ) { item, index, aspectRatio in
                AlbumGridCell(
                    item: item,
                    isSelected: selection.contains(item.imageID),
                    isSelecting: isSelecting,
                    aspectRatio: aspectRatio
                )
                .onTapGesture {
                    handleTap(item)
                }
                .onAppear {
                    if canTriggerMoreByCount && index >= prefetchThresholdIndex {
                        Task {
                            await coordinator.albumService.loadMore()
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
        let loadedCount = coordinator.albumService.items.count
        let visibleCount = coordinator.albumService.visibleItems.count
        if coordinator.albumService.isLoadingMore {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在加载更早照片…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .liquidGlassCapsule()
        } else if visibleCount < loadedCount && coordinator.albumService.isPrefetchingThumbnails {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在加载照片（\(visibleCount)/\(loadedCount)）…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .liquidGlassCapsule()
        } else if coordinator.albumService.canLoadMore {
            Button {
                Task {
                    await coordinator.albumService.loadMore()
                }
            } label: {
                Label("上拉或点击加载更多", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        } else if visibleCount > 0 {
            Text("已加载全部 \(visibleCount) 项")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
        }
    }

    /// 首屏加载提示：不渲染预设方块骨架，等真实缩略图就绪后按各自比例直接入列展示。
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

    // MARK: - 相机卡底部悬浮玻璃多选操作栏（全选 / AirDrop 分享 / 下载 / 取消）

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
                                saveToPhotoLibrary: saveToPhotoLibrary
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

    // MARK: - 已导入底部悬浮玻璃多选操作栏（全选 / AirDrop 分享 / 存相册 / 删除）

    private var floatingImportedSelectionBar: some View {
        let assets = coordinator.importedStore.assets
        let isAllSelected = !assets.isEmpty && importedSelection.count == assets.count

        return GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    if isAllSelected {
                        importedSelection.removeAll()
                    } else {
                        importedSelection = Set(assets.map(\.id))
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
                .liquidGlassCapsule(interactive: !isSavingImportedBatch && !assets.isEmpty)
                .glassEffectID("impSelectAll", in: albumNamespace)
                .disabled(isSavingImportedBatch || assets.isEmpty)

                Button {
                    let urls = assets
                        .filter { importedSelection.contains($0.id) }
                        .map { coordinator.importedStore.fileURL(for: $0) }
                    guard !urls.isEmpty else {
                        return
                    }
                    importedShareBatch = ImportedShareBatch(urls: urls)
                } label: {
                    Label("分享", systemImage: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .liquidGlassCapsule(
                    tint: importedSelection.isEmpty || isSavingImportedBatch ? nil : .blue,
                    interactive: !importedSelection.isEmpty && !isSavingImportedBatch
                )
                .glassEffectID("impShare", in: albumNamespace)
                .disabled(importedSelection.isEmpty || isSavingImportedBatch)

                Button {
                    saveSelectedImportedAssets()
                } label: {
                    if isSavingImportedBatch {
                        ProgressView()
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .contentShape(.capsule)
                    } else {
                        Label("存相册 \(importedSelection.count)", systemImage: "photo.badge.arrow.down")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .contentShape(.capsule)
                    }
                }
                .buttonStyle(.plain)
                .liquidGlassCapsule(
                    tint: importedSelection.isEmpty || isSavingImportedBatch ? nil : .accentColor,
                    interactive: !importedSelection.isEmpty && !isSavingImportedBatch
                )
                .glassEffectID("impSave", in: albumNamespace)
                .disabled(importedSelection.isEmpty || isSavingImportedBatch)

                Button(role: .destructive) {
                    pendingDeleteImportedBatch = true
                } label: {
                    Image(systemName: "trash")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.red)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .liquidGlassCircle(
                    tint: importedSelection.isEmpty ? nil : .red,
                    interactive: !importedSelection.isEmpty && !isSavingImportedBatch
                )
                .glassEffectID("impDelete", in: albumNamespace)
                .disabled(importedSelection.isEmpty || isSavingImportedBatch)
                .accessibilityLabel("删除所选本地文件")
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
            previewItem = item
        }
    }

    private func saveSelectedImportedAssets() {
        let targets = coordinator.importedStore.assets.filter {
            importedSelection.contains($0.id) && !$0.savedToPhotoLibrary
        }
        guard !targets.isEmpty else {
            coordinator.albumService.toast = ToastMessage(
                kind: .info,
                text: "所选文件均已保存到「松下相机」相册"
            )
            importedSelection.removeAll()
            isSelectingImported = false
            return
        }
        isSavingImportedBatch = true
        Task {
            var successCount = 0
            var failMessage: String?
            for asset in targets {
                do {
                    try await coordinator.importedStore.saveToPhotoLibrary(asset)
                    successCount += 1
                } catch {
                    failMessage = error.localizedDescription
                }
            }
            isSavingImportedBatch = false
            importedSelection.removeAll()
            isSelectingImported = false
            if let failMessage {
                coordinator.albumService.toast = ToastMessage(
                    kind: .failure,
                    text: "已保存 \(successCount) 个，部分失败：\(failMessage)"
                )
            } else {
                coordinator.albumService.toast = ToastMessage(
                    kind: .success,
                    text: "已将 \(successCount) 个文件保存到「松下相机」相册"
                )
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

enum AlbumSegment: String, CaseIterable, Identifiable {
    case cameraCard
    case imported

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cameraCard:
            return "相机卡"
        case .imported:
            return "已导入"
        }
    }
}

/// 真瀑布流布局容器：按顺序逐项填入当前累计高度最短的列，保持等宽、高度随各自图片比例自适应。
struct WaterfallGrid<Data: RandomAccessCollection, ID: Hashable, Content: View>: View {
    let items: Data
    let columnCount: Int
    let spacing: CGFloat
    let id: KeyPath<Data.Element, ID>
    let aspectRatio: (Data.Element) -> CGFloat
    let content: (Data.Element, Int, CGFloat) -> Content

    init(
        _ items: Data,
        columnCount: Int = 3,
        spacing: CGFloat = 2,
        id: KeyPath<Data.Element, ID>,
        aspectRatio: @escaping (Data.Element) -> CGFloat,
        @ViewBuilder content: @escaping (Data.Element, Int, CGFloat) -> Content
    ) {
        self.items = items
        self.columnCount = max(1, columnCount)
        self.spacing = spacing
        self.id = id
        self.aspectRatio = aspectRatio
        self.content = content
    }

    var body: some View {
        let distributed = WaterfallDistribution.distribute(
            items,
            columnCount: columnCount,
            spacing: spacing,
            id: id,
            aspectRatio: aspectRatio
        )
        HStack(alignment: .top, spacing: spacing) {
            ForEach(0..<columnCount, id: \.self) { columnIndex in
                LazyVStack(spacing: spacing) {
                    ForEach(distributed[columnIndex]) { entry in
                        content(entry.element, entry.index, entry.aspectRatio)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}

/// 网格单元：优先同步命中预解码缓存（零闪烁），未命中时再懒加载与离线程解码。
struct AlbumGridCell: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    let item: CameraGalleryItem
    let isSelected: Bool
    let isSelecting: Bool
    /// 是否为连拍组展开后的帧：只有连拍帧的缩略图请求才允许携带 `BurstId`。
    var isBurstFrame: Bool = false
    /// 瀑布流为当前格子分配的宽高比（`width / height`）。
    var aspectRatio: CGFloat = 1.0

    @State private var thumbnail: UIImage?

    var body: some View {
        let displayImage = thumbnail
            ?? coordinator.albumService.cachedThumbnailImage(for: item, category: 1)

        ZStack {
            // `scaledToFill` 的固有尺寸会大于父级提案，直接 `.frame` 无法真正夹紧，
            // 必须用「透明底 + overlay + clipped」把图片严格约束在方框内，否则图片会顶出格子。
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
                HStack(alignment: .top, spacing: 4) {
                    if let mediaType = item.mediaType {
                        Text(mediaType.displayName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.55), in: .capsule)
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 4) {
                        if item.isBurst {
                            Image(systemName: "square.stack.3d.up.fill")
                                .font(.caption2)
                                .foregroundStyle(.white)
                                .padding(4)
                                .background(.black.opacity(0.55), in: .circle)
                        }

                        if isSelecting {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(isSelected ? Color.accentColor : Color.white)
                                .shadow(color: .black.opacity(0.45), radius: 2)
                        }
                    }
                }
                Spacer()
            }
            .padding(5)
            .accessibilityHidden(true)
        }
        // 高度跟随图片宽高比自适应（宽度固定均分），图片与角标都被约束在格子内。
        .aspectRatio(aspectRatio, contentMode: .fit)
        .clipped()
        .overlay {
            if isSelecting && isSelected {
                Rectangle()
                    .strokeBorder(Color.accentColor, lineWidth: 3)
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
