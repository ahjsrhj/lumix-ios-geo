import SwiftUI
import UIKit

/// iOS 相册风格全屏预览：
/// - 配合调用方的 `.matchedTransitionSource` + `.navigationTransition(.zoom)` 实现从点击方格原位放大与下拉缩放归位；
/// - 使用分页 `TabView` 支持左右平滑切图，并在未放大时关闭 `UIScrollView` 滚动，让左右切图与系统下拉退场手势零冲突；
/// - 仅对当前激活页异步升级高清预览或原图，其余页秒出已缓存缩略图。
struct PhotoPreviewView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.dismiss) private var dismiss

    let items: [CameraGalleryItem]
    @Binding var currentKey: String
    var preferredJPEGSize: CameraImageSize = .original
    var saveToPhotoLibrary: Bool = true
    var preferLightShare: Bool = true
    /// 是否为连拍组展开后的帧：决定高清缩略图请求是否携带 `BurstId`。
    var isBurstFrame: Bool = false
    /// 滑近当前列表末尾时的自动翻页回调。
    var onReachNearEnd: (() -> Void)? = nil

    @Namespace private var previewNamespace
    @State private var areControlsVisible = true
    @State private var pageSources: [String: PreviewImageSource] = [:]
    @State private var upgradingKeys: Set<String> = []
    @State private var originalRequestToken: [String: Int] = [:]
    @State private var isDownloading = false
    @State private var isPreparingShare = false
    @State private var shareBatch: PreparedShareBatch?
    @State private var shareTask: Task<Void, Never>?

    private var currentItem: CameraGalleryItem? {
        items.first(where: { $0.selectionKey == currentKey }) ?? items.first
    }

    private var currentIndex: Int? {
        items.firstIndex(where: { $0.selectionKey == currentKey })
    }

    private var isBusy: Bool {
        isDownloading || isPreparingShare
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !items.isEmpty {
                TabView(selection: $currentKey) {
                    ForEach(items, id: \.selectionKey) { item in
                        PreviewPhotoPageView(
                            item: item,
                            isBurstFrame: isBurstFrame,
                            isActive: item.selectionKey == currentKey,
                            originalRequestToken: originalRequestToken[item.selectionKey] ?? 0,
                            onSingleTap: {
                                withAnimation(.snappy) {
                                    areControlsVisible.toggle()
                                }
                            },
                            onSourceChanged: { source in
                                pageSources[item.selectionKey] = source
                            },
                            onUpgradingChanged: { isUpgrading in
                                if isUpgrading {
                                    upgradingKeys.insert(item.selectionKey)
                                } else {
                                    upgradingKeys.remove(item.selectionKey)
                                }
                            }
                        )
                        .tag(item.selectionKey)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
            }

            if areControlsVisible, let item = currentItem {
                VStack {
                    topBar(for: item)
                    Spacer()
                    controlBar(for: item)
                }
                .transition(.opacity)
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden(!areControlsVisible)
        .onChange(of: currentKey) { _, _ in
            if let index = currentIndex, index >= max(0, items.count - 6) {
                onReachNearEnd?()
            }
        }
        .onChange(of: items.isEmpty) { _, isEmpty in
            if isEmpty {
                dismiss()
            }
        }
        .onDisappear {
            shareTask?.cancel()
        }
        .accessibilityAction(
            named: Text(areControlsVisible ? "隐藏控件栏" : "显示控件栏")
        ) {
            withAnimation(.snappy) {
                areControlsVisible.toggle()
            }
        }
        .cameraShareSheet($shareBatch, albumService: coordinator.albumService)
        .albumToast(coordinator.albumService, topPadding: 64)
    }

    // MARK: - 顶栏与底栏

    private func topBar(for item: CameraGalleryItem) -> some View {
        let isUpgrading = upgradingKeys.contains(item.selectionKey)
        let source = pageSources[item.selectionKey] ?? .thumbnail

        return GlassEffectContainer(spacing: LiquidGlass.capsuleSpacing) {
            HStack(spacing: 8) {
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

                if let index = currentIndex, items.count > 1 {
                    Text("\(index + 1) / \(items.count)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .liquidGlassClearCapsule()
                        .glassEffectID("index", in: previewNamespace)
                }

                Spacer()

                if isUpgrading {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                        Text("加载清晰版")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .liquidGlassClearCapsule()
                    .glassEffectID("quality", in: previewNamespace)
                } else {
                    qualityCapsule(for: item, source: source)
                }

                if let fileSize = item.fileSize, fileSize > 0 {
                    Text(
                        ByteCountFormatter.string(
                            fromByteCount: Int64(fileSize),
                            countStyle: .file
                        )
                    )
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .liquidGlassClearCapsule()
                    .glassEffectID("size", in: previewNamespace)
                }
            }
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    @ViewBuilder
    private func qualityCapsule(
        for item: CameraGalleryItem,
        source: PreviewImageSource
    ) -> some View {
        if source == .hdPreview && item.previewDownloadRequest != nil {
            Button {
                originalRequestToken[item.selectionKey, default: 0] += 1
            } label: {
                Label("高清预览 · 看原图", systemImage: "sparkles")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .liquidGlassClearCapsule(interactive: true)
            .glassEffectID("quality", in: previewNamespace)
        } else {
            Text(source.displayName)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .liquidGlassClearCapsule()
                .glassEffectID("quality", in: previewNamespace)
        }
    }

    private func controlBar(for item: CameraGalleryItem) -> some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    if let fileName = item.fileName {
                        Text(fileName)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let mediaType = item.mediaType {
                        Text(mediaType.displayName)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .liquidGlassClearCapsule()
                .glassEffectID("meta", in: previewNamespace)

                Spacer(minLength: 0)

                Button {
                    shareItem(item)
                } label: {
                    Group {
                        if isPreparingShare {
                            ProgressView(value: coordinator.albumService.shareProgress ?? 0)
                                .progressViewStyle(.circular)
                                .tint(.white)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                                .font(.body.weight(.semibold))
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .liquidGlassCircle(clear: true, interactive: !isBusy)
                .glassEffectID("share", in: previewNamespace)
                .disabled(isBusy)
                .accessibilityLabel(isPreparingShare ? "正在准备分享" : "通过 AirDrop 分享")

                Button {
                    downloadAll(item)
                } label: {
                    HStack(spacing: 6) {
                        if isDownloading {
                            let progress = coordinator.albumService.batchProgress ?? 0
                            ProgressView(value: progress)
                                .progressViewStyle(.circular)
                                .tint(.white)
                            Text("\(Int(progress * 100))%")
                                .font(.caption.monospacedDigit().weight(.semibold))
                        } else {
                            Label("下载", systemImage: "arrow.down.circle.fill")
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .liquidGlassClearCapsule(
                    tint: isBusy ? nil : .accentColor,
                    interactive: !isBusy
                )
                .glassEffectID("download", in: previewNamespace)
                .disabled(isBusy)
                .accessibilityLabel(isDownloading ? "正在下载原图" : "下载原图")
                .accessibilityValue(
                    isDownloading
                        ? "\(Int((coordinator.albumService.batchProgress ?? 0) * 100))%"
                        : ""
                )
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 16)
    }

    // MARK: - 分享 / 下载

    private func shareItem(_ item: CameraGalleryItem) {
        isPreparingShare = true
        shareTask?.cancel()
        shareTask = Task {
            let batch = await coordinator.albumService.prepareShareBatch(
                for: [item],
                preferDisplayableMedia: preferLightShare
            )
            isPreparingShare = false
            if let batch {
                shareBatch = batch
            }
        }
    }

    private func downloadAll(_ item: CameraGalleryItem) {
        guard !item.downloadRequests(preferredJPEGSize: preferredJPEGSize).isEmpty else {
            coordinator.albumService.toast = ToastMessage(
                kind: .failure,
                text: "该文件类型暂不支持下载"
            )
            return
        }
        isDownloading = true
        Task {
            await coordinator.albumService.download(
                items: [item],
                preferredJPEGSize: preferredJPEGSize,
                saveToPhotoLibrary: saveToPhotoLibrary
            )
            isDownloading = false
        }
    }
}

/// 单页全屏图片容器：首帧直接展示已缓存缩略图以保证 zoom 动效无缝衔接，仅在成为当前页时拉取高清版本。
private struct PreviewPhotoPageView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    let item: CameraGalleryItem
    let isBurstFrame: Bool
    let isActive: Bool
    let originalRequestToken: Int
    let onSingleTap: () -> Void
    let onSourceChanged: (PreviewImageSource) -> Void
    let onUpgradingChanged: (Bool) -> Void

    @State private var image: UIImage?
    @State private var imageSource: PreviewImageSource = .thumbnail
    @State private var didAttemptUpgrade = false
    @State private var isLoadingPreview = true

    var body: some View {
        let displayImage = image
            ?? coordinator.albumService.cachedThumbnailImage(for: item, category: 0)
            ?? coordinator.albumService.cachedThumbnailImage(for: item, category: 1)

        ZStack {
            Color.clear

            if let displayImage {
                ZoomablePhotoView(image: displayImage, onSingleTap: onSingleTap)
                    .ignoresSafeArea()
                    .accessibilityLabel(item.fileName ?? "照片预览")
                    .accessibilityAddTraits(.isImage)
            } else if isLoadingPreview {
                ProgressView()
                    .tint(.white)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.7))
                    Text("无法加载预览图，可直接下载或分享原图。")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                }
                .onTapGesture(perform: onSingleTap)
            }
        }
        .task(id: isActive) {
            guard isActive else {
                return
            }
            await loadBestPreviewIfNeeded()
        }
        .task(id: originalRequestToken) {
            guard originalRequestToken > 0, isActive else {
                return
            }
            await upgradeToOriginal()
        }
    }

    private func loadBestPreviewIfNeeded() async {
        if let hdCached = coordinator.albumService.cachedThumbnailImage(for: item, category: 0) {
            image = hdCached
            imageSource = .hdPreview
            isLoadingPreview = false
            onSourceChanged(.hdPreview)
            didAttemptUpgrade = true
            return
        }
        if let thumb = coordinator.albumService.cachedThumbnailImage(for: item, category: 1) {
            if image == nil {
                image = thumb
                imageSource = .thumbnail
                onSourceChanged(.thumbnail)
            }
            isLoadingPreview = false
        }
        guard !didAttemptUpgrade else {
            onSourceChanged(imageSource)
            return
        }
        onUpgradingChanged(true)
        defer {
            onUpgradingChanged(false)
            isLoadingPreview = false
        }

        let result = await coordinator.albumService.loadPreviewImage(
            for: item,
            isBurstFrame: isBurstFrame
        )
        guard !Task.isCancelled else {
            return
        }
        didAttemptUpgrade = true
        if let loaded = result.image {
            withAnimation(.easeOut(duration: 0.2)) {
                image = loaded
                imageSource = result.source
            }
            onSourceChanged(result.source)
        }
    }

    private func upgradeToOriginal() async {
        onUpgradingChanged(true)
        defer {
            onUpgradingChanged(false)
        }
        if let original = await coordinator.albumService.loadOriginalPreviewImage(for: item) {
            withAnimation(.easeOut(duration: 0.2)) {
                image = original
                imageSource = .original
            }
            onSourceChanged(.original)
        } else {
            coordinator.albumService.toast = ToastMessage(
                kind: .failure,
                text: "加载原图预览失败"
            )
        }
    }
}

/// 统一临时目录分享弹窗：打开 `UIActivityViewController`，并在发送/取消后立即删除临时文件。
private struct CameraShareSheetModifier: ViewModifier {
    @Binding var shareBatch: PreparedShareBatch?
    let albumService: CameraAlbumService

    @State private var cleanedBatchIDs: Set<UUID> = []

    func body(content: Content) -> some View {
        content
            .sheet(item: $shareBatch) { batch in
                ActivityShareSheet(urls: batch.fileURLs) {
                    cleanupOnce(batch)
                }
                .onDisappear {
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1))
                        cleanupOnce(batch)
                    }
                }
            }
    }

    private func cleanupOnce(_ batch: PreparedShareBatch) {
        guard cleanedBatchIDs.insert(batch.id).inserted else {
            return
        }
        albumService.cleanupShareBatch(batch)
        if shareBatch?.id == batch.id {
            shareBatch = nil
        }
    }
}

extension View {
    func cameraShareSheet(
        _ batch: Binding<PreparedShareBatch?>,
        albumService: CameraAlbumService
    ) -> some View {
        modifier(CameraShareSheetModifier(shareBatch: batch, albumService: albumService))
    }
}

/// 通用系统分享面板（支持单/多文件 AirDrop 导出，不写入系统相册）。
struct ActivityShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    var onComplete: (() -> Void)?

    init(url: URL, onComplete: (() -> Void)? = nil) {
        self.urls = [url]
        self.onComplete = onComplete
    }

    init(urls: [URL], onComplete: (() -> Void)? = nil) {
        self.urls = urls
        self.onComplete = onComplete
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: urls,
            applicationActivities: nil
        )
        controller.completionWithItemsHandler = { _, _, _, _ in
            onComplete?()
        }
        return controller
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController,
        context: Context
    ) {}
}

/// 通用双指缩放与双击放大图片容器：
/// 未放大时关闭 `UIScrollView` 拖拽滚动，确保左右分页切换与系统从上往下滑动退场手势丝滑无冲突。
struct ZoomablePhotoView: UIViewRepresentable {
    let image: UIImage
    var onSingleTap: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(onSingleTap: onSingleTap)
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.backgroundColor = .clear
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 6
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.isScrollEnabled = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delegate = context.coordinator

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
        ])

        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scrollView

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2

        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap)
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)

        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        context.coordinator.onSingleTap = onSingleTap
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            scrollView.setZoomScale(1, animated: false)
            scrollView.isScrollEnabled = false
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?
        var onSingleTap: (() -> Void)?

        init(onSingleTap: (() -> Void)?) {
            self.onSingleTap = onSingleTap
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            scrollView.isScrollEnabled = scrollView.zoomScale > 1.01
        }

        @objc func handleSingleTap() {
            onSingleTap?()
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView, let imageView else {
                return
            }
            if scrollView.zoomScale > 1.05 {
                scrollView.setZoomScale(1, animated: true)
                scrollView.isScrollEnabled = false
                return
            }
            let point = gesture.location(in: imageView)
            let zoomScale: CGFloat = 2.6
            let width = scrollView.bounds.width / zoomScale
            let height = scrollView.bounds.height / zoomScale
            let zoomRect = CGRect(
                x: point.x - width / 2,
                y: point.y - height / 2,
                width: width,
                height: height
            )
            scrollView.isScrollEnabled = true
            scrollView.zoom(to: zoomRect, animated: true)
        }
    }
}
