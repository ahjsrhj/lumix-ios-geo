import SwiftUI
import UIKit

/// 大图预览：优先秒出缩略图并升级高清预览；若无清晰缩略图则回退加载原图，支持双指缩放、分享与下载。
struct PhotoPreviewView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.dismiss) private var dismiss

    let item: CameraGalleryItem
    var preferredJPEGSize: CameraImageSize = .original
    var saveToPhotoLibrary: Bool = true
    var preferLightShare: Bool = true
    /// 是否为连拍组展开后的帧：决定高清缩略图请求是否携带 `BurstId`。
    var isBurstFrame: Bool = false

    @Namespace private var previewNamespace
    @State private var image: UIImage?
    @State private var imageSource: PreviewImageSource = .thumbnail
    @State private var isPreviewLoading = true
    @State private var isUpgradingPreview = false
    @State private var areControlsVisible = true
    @State private var isDownloading = false
    @State private var isPreparingShare = false
    @State private var shareBatch: PreparedShareBatch?
    @State private var shareTask: Task<Void, Never>?

    private var isBusy: Bool {
        isDownloading || isPreparingShare
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let image {
                ZoomablePhotoView(image: image) {
                    withAnimation(.snappy) {
                        areControlsVisible.toggle()
                    }
                }
                .ignoresSafeArea()
                .accessibilityLabel(item.fileName ?? "照片预览")
                .accessibilityAddTraits(.isImage)
            } else if isPreviewLoading {
                VStack(spacing: 12) {
                    SkeletonBlock(cornerRadius: 12)
                        .frame(maxWidth: .infinity)
                        .aspectRatio(3 / 4, contentMode: .fit)
                        .padding(.horizontal, 24)
                    Text("正在获取高清预览…")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("正在获取高清预览")
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.7))
                    Text("无法加载预览图，可直接下载或分享原图。")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                }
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
                    controlBar
                }
                .transition(.opacity)
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden(!areControlsVisible)
        .task(id: item.imageID) {
            await loadBestPreview()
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

    private var topBar: some View {
        GlassEffectContainer(spacing: LiquidGlass.capsuleSpacing) {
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

                Spacer()

                if isUpgradingPreview {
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
                } else if image != nil {
                    qualityCapsule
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
    private var qualityCapsule: some View {
        if imageSource == .hdPreview && item.previewDownloadRequest != nil {
            Button {
                Task { await upgradeToOriginal() }
            } label: {
                Label("高清预览 · 看原图", systemImage: "sparkles")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
            .liquidGlassClearCapsule(interactive: true)
            .glassEffectID("quality", in: previewNamespace)
        } else {
            Text(imageSource.displayName)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .liquidGlassClearCapsule()
                .glassEffectID("quality", in: previewNamespace)
        }
    }

    private var controlBar: some View {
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
                    shareItem()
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
                    downloadAll()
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

    // MARK: - 加载 / 分享 / 下载

    private func loadBestPreview() async {
        if let thumb = coordinator.albumService.cachedThumbnailImage(for: item, category: 1) {
            image = thumb
            imageSource = .thumbnail
            isPreviewLoading = false
        }
        isUpgradingPreview = true
        let result = await coordinator.albumService.loadPreviewImage(
            for: item,
            isBurstFrame: isBurstFrame
        )
        guard !Task.isCancelled else {
            return
        }
        if let loaded = result.image {
            withAnimation(.easeOut(duration: 0.2)) {
                image = loaded
                imageSource = result.source
            }
        }
        isPreviewLoading = false
        isUpgradingPreview = false
    }

    private func upgradeToOriginal() async {
        guard !isUpgradingPreview else {
            return
        }
        isUpgradingPreview = true
        if let original = await coordinator.albumService.loadOriginalPreviewImage(for: item) {
            withAnimation(.easeOut(duration: 0.2)) {
                image = original
                imageSource = .original
            }
        } else {
            coordinator.albumService.toast = ToastMessage(
                kind: .failure,
                text: "加载原图预览失败"
            )
        }
        isUpgradingPreview = false
    }

    private func shareItem() {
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

    private func downloadAll() {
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

/// 通用双指缩放与双击放大图片容器：复用于相机卡预览与本地已导入预览。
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

        @objc func handleSingleTap() {
            onSingleTap?()
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView, let imageView else {
                return
            }
            if scrollView.zoomScale > 1.05 {
                scrollView.setZoomScale(1, animated: true)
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
            scrollView.zoom(to: zoomRect, animated: true)
        }
    }
}
