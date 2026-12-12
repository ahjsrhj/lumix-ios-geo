import SwiftUI
import UIKit

/// 连拍组展开：5 列正方形缩略图挑选、iOS 相册原位放大全屏预览与悬浮玻璃下载/临时分享栏。
struct BurstGroupView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.dismiss) private var dismiss

    let item: CameraGalleryItem
    var preferredJPEGSize: CameraImageSize = .original
    var saveToPhotoLibrary: Bool = true
    var preferLightShare: Bool = true

    @Namespace private var burstNamespace
    @State private var cellFrameStore = PhotoCellFrameStore()
    @State private var frames: [CameraGalleryItem] = []
    /// 多选结果，按用户点选顺序保存，保证下载与分享顺序与选择顺序一致。
    @State private var selection: [String] = []
    @State private var isShowingPreview = false
    /// 单独控制连拍网格源单元格的隐身状态：退场落位后先恢复源单元格再卸载全屏容器，避免闪屏或残留动画。
    @State private var isHidingPreviewSourceCell = false
    @State private var currentPreviewKey = ""
    @State private var isLoading = true
    @State private var loadFailed = false
    @State private var isDownloading = false
    @State private var shareBatch: PreparedShareBatch?
    @State private var shareTask: Task<Void, Never>?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 5)

    private var isSharing: Bool {
        coordinator.albumService.shareProgress != nil
    }

    private var isBusy: Bool {
        isDownloading || isSharing
    }

    private var visibleFrames: [CameraGalleryItem] {
        frames.filter { coordinator.albumService.readyThumbnailKeys.contains($0.selectionKey) }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                GlassAmbientCanvas()

                ScrollViewReader { scrollProxy in
                    ScrollView {
                        VStack(spacing: 14) {
                            if isLoading || (visibleFrames.isEmpty && !frames.isEmpty && coordinator.albumService.isPrefetchingThumbnails) {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("正在读取连拍帧…")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .liquidGlassCapsule()
                                .padding(.vertical, 48)
                            } else if visibleFrames.isEmpty {
                                ContentUnavailableView {
                                    Label("未能读取连拍帧", systemImage: "exclamationmark.triangle")
                                } description: {
                                    Text(
                                        loadFailed
                                            ? "相机可能已断开 Wi-Fi 连接。"
                                            : "该连拍组没有可展开的帧。"
                                    )
                                } actions: {
                                    if loadFailed {
                                        Button("重试") {
                                            Task { await load() }
                                        }
                                        .buttonStyle(.glassProminent)
                                    }
                                }
                                .padding(.horizontal)
                                .padding(.vertical, 24)
                            } else {
                                LazyVGrid(columns: columns, spacing: 2) {
                                    ForEach(visibleFrames, id: \.selectionKey) { frame in
                                        AlbumGridCell(
                                            item: frame,
                                            isSelected: selection.contains(frame.selectionKey),
                                            isSelecting: true,
                                            // 连拍组内的帧必须携带 BurstId，否则相机会卡到超时。
                                            isBurstFrame: true
                                        )
                                        .id(frame.selectionKey)
                                        .opacity(isHidingPreviewSourceCell && currentPreviewKey == frame.selectionKey ? 0 : 1)
                                        .onGeometryChange(for: CGRect.self) { proxy in
                                            proxy.frame(in: .global)
                                        } action: { newFrame in
                                            cellFrameStore.update(newFrame, for: frame.selectionKey)
                                        }
                                        .onTapGesture {
                                            toggleSelection(frame)
                                        }
                                        .contextMenu {
                                            Button {
                                                // 连拍组看大图同样独占相机：登记 .preview 暂停原因，
                                                // 与 CameraAlbumView 的预览路径保持一致。
                                                coordinator.albumService.beginPrefetchPause(.preview)
                                                currentPreviewKey = frame.selectionKey
                                                var transaction = Transaction(animation: nil)
                                                transaction.disablesAnimations = true
                                                withTransaction(transaction) {
                                                    isHidingPreviewSourceCell = true
                                                    isShowingPreview = true
                                                }
                                            } label: {
                                                Label("查看大图", systemImage: "arrow.up.left.and.arrow.down.right")
                                            }

                                            Button {
                                                toggleSelection(frame)
                                            } label: {
                                                Label(
                                                    selection.contains(frame.selectionKey) ? "取消选中" : "选中此帧",
                                                    systemImage: selection.contains(frame.selectionKey)
                                                        ? "xmark.circle"
                                                        : "checkmark.circle"
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.bottom, visibleFrames.isEmpty ? 24 : 104)
                    }
                    .allowsHitTesting(!isShowingPreview)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .global)
                    } action: { newFrame in
                        cellFrameStore.viewportFrame = newFrame
                    }
                    .onChange(of: currentPreviewKey) { _, newKey in
                        guard isShowingPreview,
                              !newKey.isEmpty,
                              !cellFrameStore.isVisibleInViewport(newKey) else {
                            return
                        }
                        scrollProxy.scrollTo(newKey, anchor: .center)
                    }
                }

                if !visibleFrames.isEmpty {
                    floatingActionBar
                        .zIndex(10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            // 加载中不显示「0 帧」，避免给出不准确的状态文案。
            .navigationTitle(isLoading ? "连拍组" : "连拍组（\(visibleFrames.count) 帧）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        dismiss()
                    }
                    .disabled(isBusy)
                }

                ToolbarItem(placement: .primaryAction) {
                    Button {
                        withAnimation(.snappy) {
                            if !visibleFrames.isEmpty && selection.count == visibleFrames.count {
                                selection.removeAll()
                            } else {
                                selection = visibleFrames.map(\.selectionKey)
                            }
                        }
                    } label: {
                        Text(!visibleFrames.isEmpty && selection.count == visibleFrames.count ? "取消全选" : "全选")
                    }
                    .disabled(visibleFrames.isEmpty || isBusy)
                }
            }
            .fullScreenCover(isPresented: $isShowingPreview) {
                PhotoPreviewView(
                    items: frames,
                    currentKey: $currentPreviewKey,
                    frameStore: cellFrameStore,
                    preferredJPEGSize: preferredJPEGSize,
                    saveToPhotoLibrary: saveToPhotoLibrary,
                    preferLightShare: preferLightShare,
                    isBurstFrame: true,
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
            .cameraShareSheet($shareBatch, albumService: coordinator.albumService)
            .task {
                await load()
            }
            .onChange(of: isShowingPreview) { _, showing in
                if !showing {
                    isHidingPreviewSourceCell = false
                    coordinator.albumService.endPrefetchPause(.preview)
                }
            }
            .onDisappear {
                shareTask?.cancel()
                coordinator.albumService.endPrefetchPause(.preview)
                coordinator.albumService.stopBurstThumbnailPrefetch()
            }
            .sensoryFeedback(.selection, trigger: selection.count)
            .albumToast(
                coordinator.albumService,
                isActive: !isShowingPreview && shareBatch == nil,
                topPadding: 8
            )
        }
    }

    private var floatingActionBar: some View {
        VStack(spacing: 8) {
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
            } else if isDownloading {
                let progress = coordinator.albumService.batchProgress ?? 0
                HStack(spacing: 10) {
                    ProgressView(value: progress)
                    Text("下载中 \(Int(progress * 100))%")
                        .font(.caption.monospacedDigit().weight(.semibold))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .liquidGlassCapsule()
                .padding(.horizontal)
                .transition(.opacity)
            }

            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Text(selection.isEmpty ? "轻点选帧 · 长按预览" : "已选 \(selection.count) 帧")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .liquidGlassCapsule()
                        .glassEffectID("status", in: burstNamespace)

                    Spacer(minLength: 0)

                    Button {
                        shareSelection()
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
                    .glassEffectID("share", in: burstNamespace)
                    .disabled(selection.isEmpty || isBusy)

                    Button {
                        downloadSelection()
                    } label: {
                        Label("下载 \(selection.count)", systemImage: "arrow.down.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .liquidGlassCapsule(
                        tint: selection.isEmpty || isBusy ? nil : .accentColor,
                        interactive: !selection.isEmpty && !isBusy
                    )
                    .glassEffectID("download", in: burstNamespace)
                    .disabled(selection.isEmpty || isBusy)
                    .accessibilityLabel(
                        isDownloading
                            ? "正在下载 \(selection.count) 个文件"
                            : "下载 \(selection.count) 个文件"
                    )
                }
                .padding(.horizontal)
                .padding(.bottom, 10)
            }
        }
        .blocksBackgroundTaps()
    }

    private func toggleSelection(_ frame: CameraGalleryItem) {
        if let index = selection.firstIndex(of: frame.selectionKey) {
            selection.remove(at: index)
        } else {
            selection.append(frame.selectionKey)
        }
    }

    private func orderedSelectedFrames() -> [CameraGalleryItem] {
        let byKey = Dictionary(
            frames.map { ($0.selectionKey, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return selection.compactMap { byKey[$0] }
    }

    private func load() async {
        isLoading = true
        loadFailed = false
        let loaded = await coordinator.albumService.fetchBurstFrames(
            for: item,
            startIndex: 0,
            limit: max(item.burstCount ?? 50, 50),
            // 连拍组展开帧可能复用父条目 `ImageId`，按 `selectionKey`（含 `BurstId`）去重。
            existingKeys: []
        )
        frames = loaded
        loadFailed = loaded.isEmpty && coordinator.albumService.lastError != nil
        coordinator.albumService.startBurstThumbnailPrefetch(for: loaded)
        isLoading = false
    }

    private func shareSelection() {
        let selected = orderedSelectedFrames()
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
            }
        }
    }

    private func downloadSelection() {
        let selected = orderedSelectedFrames()
        guard !selected.isEmpty else {
            return
        }
        isDownloading = true
        Task {
            await coordinator.albumService.download(
                items: selected,
                preferredJPEGSize: preferredJPEGSize,
                saveToPhotoLibrary: saveToPhotoLibrary
            )
            isDownloading = false
            selection.removeAll()
        }
    }
}
