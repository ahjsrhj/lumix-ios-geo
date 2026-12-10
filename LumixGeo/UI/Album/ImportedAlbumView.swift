import AVKit
import SwiftUI
import UIKit

/// 「已导入」多选或单图分享批次。
struct ImportedShareBatch: Identifiable, Equatable {
    let id = UUID()
    let urls: [URL]
}

/// 「已导入」视图：本地文件全出血网格、批量管理（分享/存相册/删除）、全屏预览与导出。
struct ImportedAlbumView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    @Binding var isSelecting: Bool
    @Binding var selection: Set<UUID>
    @Binding var shareBatch: ImportedShareBatch?
    @Binding var pendingDeleteBatch: Bool

    @State private var previewItem: ImportedAsset?
    @State private var pendingDelete: ImportedAsset?
    @State private var showingClearConfirmation = false
    @State private var errorMessage: String?

    private var visibleAssets: [ImportedAsset] {
        coordinator.importedStore.assets.filter {
            coordinator.importedStore.attemptedThumbnailIDs.contains($0.id)
                || coordinator.importedStore.cachedThumbnail(for: $0, maxPixel: 480) != nil
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            summaryCard
                .padding(.horizontal)

            if coordinator.importedStore.assets.isEmpty {
                ContentUnavailableView(
                    "尚未导入任何照片",
                    systemImage: "tray",
                    description: Text("在「相机卡」中选中照片并下载，文件会出现在这里；若仅想发给别人可直接在相机卡点「分享」，不会进入本地与相册。")
                )
                .padding(.horizontal)
                .padding(.vertical, 24)
            } else if visibleAssets.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在准备缩略图…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .liquidGlassCapsule()
                .padding(.vertical, 36)
            } else {
                WaterfallGrid(
                    visibleAssets,
                    columnCount: 3,
                    spacing: 2,
                    id: \.id,
                    aspectRatio: { asset in
                        coordinator.importedStore.resolvedAspectRatio(for: asset) ?? 1.0
                    }
                ) { asset, _, aspectRatio in
                    importedCell(asset, aspectRatio: aspectRatio)
                }
            }
        }
        .task(id: coordinator.importedStore.assets.map(\.id)) {
            await coordinator.importedStore.preloadGridThumbnails()
        }
        .fullScreenCover(item: $previewItem) { asset in
            ImportedPreviewView(
                asset: asset,
                onDeleted: {
                    selection.remove(asset.id)
                }
            )
            .environmentObject(coordinator)
        }
        .alert("操作失败", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .confirmationDialog(
            "清空本地缓存？",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button(
                "清空 \(coordinator.importedStore.assets.count) 个文件",
                role: .destructive
            ) {
                coordinator.importedStore.removeAll()
                selection.removeAll()
                isSelecting = false
                coordinator.albumService.toast = ToastMessage(
                    kind: .info,
                    text: "已清空本地缓存"
                )
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本地缓存的文件将被删除。已保存到「松下相机」相册的照片不受影响。")
        }
        .confirmationDialog(
            "删除 \(pendingDelete?.fileName ?? "")？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let asset = pendingDelete {
                    coordinator.importedStore.remove(asset)
                    selection.remove(asset.id)
                    coordinator.albumService.toast = ToastMessage(
                        kind: .info,
                        text: "已删除 \(asset.fileName)"
                    )
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("已保存到「松下相机」相册的照片不受影响。")
        }
        .confirmationDialog(
            "删除选中的 \(selection.count) 个本地文件？",
            isPresented: $pendingDeleteBatch,
            titleVisibility: .visible
        ) {
            Button("删除 \(selection.count) 个文件", role: .destructive) {
                let targets = coordinator.importedStore.assets.filter { selection.contains($0.id) }
                for asset in targets {
                    coordinator.importedStore.remove(asset)
                }
                selection.removeAll()
                isSelecting = false
                coordinator.albumService.toast = ToastMessage(
                    kind: .info,
                    text: "已删除 \(targets.count) 个本地文件"
                )
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("已保存到「松下相机」相册的照片不受影响。")
        }
        .sensoryFeedback(.selection, trigger: selection.count)
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("本地已导入", systemImage: "tray.full") {
                if !coordinator.importedStore.assets.isEmpty {
                    Button {
                        withAnimation(.snappy) {
                            isSelecting.toggle()
                            if !isSelecting {
                                selection.removeAll()
                            }
                        }
                    } label: {
                        Text(isSelecting ? "完成" : "管理")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            }

            GlassStatusRow(
                title: "文件数",
                value: "\(coordinator.importedStore.assets.count)",
                systemImage: "photo.stack"
            )
            GlassStatusRow(
                title: "占用空间",
                value: ByteCountFormatter.string(
                    fromByteCount: Int64(coordinator.importedStore.totalBytes),
                    countStyle: .file
                ),
                systemImage: "internaldrive"
            )

            if !coordinator.importedStore.assets.isEmpty {
                Button(role: .destructive) {
                    showingClearConfirmation = true
                } label: {
                    Label("清空本地缓存", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .controlSize(.large)
            }
        }
        .padding()
        .liquidGlassCard()
    }

    @ViewBuilder
    private func importedCell(_ asset: ImportedAsset, aspectRatio: CGFloat) -> some View {
        let isSelected = selection.contains(asset.id)
        ImportedGridCell(
            asset: asset,
            store: coordinator.importedStore,
            isSelected: isSelected,
            isSelecting: isSelecting,
            aspectRatio: aspectRatio
        )
        .onTapGesture {
            if isSelecting {
                if isSelected {
                    selection.remove(asset.id)
                } else {
                    selection.insert(asset.id)
                }
            } else {
                previewItem = asset
            }
        }
        .contextMenu {
            Button {
                previewItem = asset
            } label: {
                Label("查看大图", systemImage: "arrow.up.left.and.arrow.down.right")
            }

            Button {
                shareSingle(asset)
            } label: {
                Label("分享 / AirDrop", systemImage: "square.and.arrow.up")
            }

            if !asset.savedToPhotoLibrary {
                Button {
                    save(asset)
                } label: {
                    Label("保存到「松下相机」相册", systemImage: "photo.badge.arrow.down")
                }
            }

            Button(role: .destructive) {
                pendingDelete = asset
            } label: {
                Label("删除本地文件", systemImage: "trash")
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(asset.fileName)，\(asset.cameraMediaType?.displayName ?? "文件")"
        )
        .accessibilityValue(
            isSelecting
                ? (isSelected ? "已选中" : "未选中")
                : (asset.savedToPhotoLibrary ? "已保存到系统相册" : "仅在本地")
        )
        .accessibilityAddTraits(
            isSelecting && isSelected ? [.isButton, .isSelected] : [.isButton]
        )
        .accessibilityHint(isSelecting ? "双击切换选中" : "双击查看大图或管理")
        .accessibilityAction(named: "分享或 AirDrop") {
            shareSingle(asset)
        }
        .accessibilityAction(named: "保存到松下相机相册") {
            guard !asset.savedToPhotoLibrary else {
                return
            }
            save(asset)
        }
        .accessibilityAction(named: "删除本地文件") {
            pendingDelete = asset
        }
    }

    private func shareSingle(_ asset: ImportedAsset) {
        shareBatch = ImportedShareBatch(urls: [coordinator.importedStore.fileURL(for: asset)])
    }

    private func save(_ asset: ImportedAsset) {
        Task {
            do {
                try await coordinator.importedStore.saveToPhotoLibrary(asset)
                coordinator.albumService.toast = ToastMessage(
                    kind: .success,
                    text: "\(asset.fileName) 已保存到「松下相机」相册"
                )
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// 「已导入」网格单元：优先同步命中缓存，异步降采样（含视频首帧）并使用轻量化角标避免滚动掉帧。
private struct ImportedGridCell: View {
    let asset: ImportedAsset
    let store: ImportedAssetStore
    let isSelected: Bool
    let isSelecting: Bool
    let aspectRatio: CGFloat

    @State private var thumbnail: UIImage?
    @State private var didAttemptLoad = false

    var body: some View {
        let displayImage = thumbnail ?? store.cachedThumbnail(for: asset, maxPixel: 480)

        ZStack {
            // 与相机卡网格一致：透明底 + overlay + clipped，避免 `scaledToFill` 把图片顶出方框。
            Color.clear
                .overlay {
                    if let displayImage {
                        Image(uiImage: displayImage)
                            .resizable()
                            .scaledToFill()
                    } else if didAttemptLoad {
                        VStack(spacing: 6) {
                            Image(systemName: asset.cameraMediaType?.isVideo == true
                                  ? "film"
                                  : "doc")
                                .font(.title3)
                            Text(asset.cameraMediaType?.displayName ?? "文件")
                                .font(.caption2)
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.quaternary)
                    }
                }
                .clipped()

            VStack {
                HStack(alignment: .top) {
                    if let mediaType = asset.cameraMediaType {
                        Text(mediaType.displayName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.55), in: .capsule)
                    }

                    Spacer(minLength: 4)

                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? Color.accentColor : Color.white)
                            .shadow(color: .black.opacity(0.45), radius: 2)
                    } else if asset.savedToPhotoLibrary {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                            .padding(3)
                            .background(.black.opacity(0.55), in: .circle)
                    }
                }
                Spacer()
                HStack {
                    Text(asset.fileName)
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .truncationMode(.middle)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: .capsule)
                    Spacer()
                }
            }
            .padding(5)
            .accessibilityHidden(true)
        }
        .aspectRatio(aspectRatio, contentMode: .fit)
        .clipped()
        .overlay {
            if isSelecting && isSelected {
                Rectangle()
                    .strokeBorder(Color.accentColor, lineWidth: 3)
            }
        }
        .contentShape(Rectangle())
        .task(id: asset.id) {
            if let cached = store.cachedThumbnail(for: asset, maxPixel: 480) {
                thumbnail = cached
                didAttemptLoad = true
                return
            }
            let loaded = await store.thumbnailImage(for: asset, maxPixel: 480)
            guard !Task.isCancelled else {
                return
            }
            withAnimation(.easeOut(duration: 0.2)) {
                thumbnail = loaded
                didAttemptLoad = true
            }
        }
    }
}

/// 本地已导入照片/视频全屏玻璃预览与管理页。
struct ImportedPreviewView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.dismiss) private var dismiss

    let asset: ImportedAsset
    var onDeleted: () -> Void

    @Namespace private var previewNamespace
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var isLoading = true
    @State private var areControlsVisible = true
    @State private var isSaving = false
    @State private var shareBatch: ImportedShareBatch?
    @State private var showingDeleteConfirm = false
    @State private var errorMessage: String?

    private var currentAsset: ImportedAsset {
        coordinator.importedStore.assets.first(where: { $0.id == asset.id }) ?? asset
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if currentAsset.cameraMediaType?.isVideo == true {
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea()
                } else {
                    ProgressView()
                        .tint(.white)
                }
            } else if let image {
                ZoomablePhotoView(image: image) {
                    withAnimation(.snappy) {
                        areControlsVisible.toggle()
                    }
                }
                .ignoresSafeArea()
            } else if isLoading {
                VStack(spacing: 12) {
                    SkeletonBlock(cornerRadius: 12)
                        .frame(maxWidth: .infinity)
                        .aspectRatio(3 / 4, contentMode: .fit)
                        .padding(.horizontal, 24)
                    Text("正在解码本地原片…")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "doc.richtext")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.75))
                    Text("当前格式暂不支持直接预览，可通过下方「分享」导出。")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                }
                .padding()
                .onTapGesture {
                    withAnimation(.snappy) {
                        areControlsVisible.toggle()
                    }
                }
            }

            if areControlsVisible {
                VStack {
                    topBar
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden(!areControlsVisible)
        .sheet(item: $shareBatch) { batch in
            ActivityShareSheet(urls: batch.urls)
        }
        .confirmationDialog(
            "删除 \(currentAsset.fileName)？",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("删除本地文件", role: .destructive) {
                coordinator.importedStore.remove(currentAsset)
                onDeleted()
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("已保存到「松下相机」相册的照片不受影响。")
        }
        .alert("操作失败", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .task {
            let url = coordinator.importedStore.fileURL(for: asset)
            if asset.cameraMediaType?.isVideo == true {
                player = AVPlayer(url: url)
                isLoading = false
                return
            }
            let orientation = asset.orientation
            let decoded = await Task.detached(priority: .userInitiated) {
                ImportedAssetStore.downsample(
                    url: url,
                    maxPixel: 2400,
                    fallbackEXIFOrientation: orientation
                )
                    ?? UIImage(contentsOfFile: url.path)
            }.value
            image = decoded
            isLoading = false
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
        .albumToast(coordinator.albumService, topPadding: 64)
    }

    private var topBar: some View {
        GlassEffectContainer(spacing: LiquidGlass.capsuleSpacing) {
            HStack(spacing: 10) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .liquidGlassCircle(clear: true, interactive: true)
                .glassEffectID("close", in: previewNamespace)
                .accessibilityLabel("关闭预览")

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(currentAsset.fileName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(
                        ByteCountFormatter.string(
                            fromByteCount: Int64(currentAsset.fileSize),
                            countStyle: .file
                        )
                    )
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .liquidGlassClearCapsule()
                .glassEffectID("meta", in: previewNamespace)
            }
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private var bottomBar: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    let url = coordinator.importedStore.fileURL(for: currentAsset)
                    shareBatch = ImportedShareBatch(urls: [url])
                } label: {
                    Label("分享", systemImage: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .liquidGlassClearCapsule(interactive: true)
                .glassEffectID("share", in: previewNamespace)

                Button {
                    saveToLibrary()
                } label: {
                    if isSaving {
                        ProgressView()
                            .tint(.white)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                    } else {
                        Label(
                            currentAsset.savedToPhotoLibrary ? "已存相册" : "存到相册",
                            systemImage: currentAsset.savedToPhotoLibrary
                                ? "checkmark.circle.fill"
                                : "photo.badge.arrow.down"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(currentAsset.savedToPhotoLibrary ? Color.green : Color.white)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                    }
                }
                .buttonStyle(.plain)
                .liquidGlassClearCapsule(
                    tint: currentAsset.savedToPhotoLibrary ? .green : .accentColor,
                    interactive: !currentAsset.savedToPhotoLibrary && !isSaving
                )
                .glassEffectID("save", in: previewNamespace)
                .disabled(currentAsset.savedToPhotoLibrary || isSaving)

                Button(role: .destructive) {
                    showingDeleteConfirm = true
                } label: {
                    Image(systemName: "trash")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.red)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .liquidGlassCircle(tint: .red, clear: true, interactive: true)
                .glassEffectID("delete", in: previewNamespace)
                .accessibilityLabel("删除本地文件")
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 16)
    }

    private func saveToLibrary() {
        isSaving = true
        Task {
            do {
                try await coordinator.importedStore.saveToPhotoLibrary(currentAsset)
                coordinator.albumService.toast = ToastMessage(
                    kind: .success,
                    text: "\(currentAsset.fileName) 已保存到「松下相机」相册"
                )
            } catch {
                errorMessage = error.localizedDescription
            }
            isSaving = false
        }
    }
}
