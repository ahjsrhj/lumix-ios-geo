import SwiftUI
import UIKit

/// 记录相册网格各单元格的全局屏幕区域（普通引用类型，滚动更新时不触发 SwiftUI 视图树重绘）。
@MainActor
final class PhotoCellFrameStore {
    private var frames: [String: CGRect] = [:]
    var viewportFrame: CGRect = .zero

    func update(_ frame: CGRect, for key: String) {
        if frame.width > 0, frame.height > 0 {
            frames[key] = frame
        }
    }

    func frame(for key: String) -> CGRect? {
        frames[key]
    }

    /// 判断目标单元格中心是否已在当前列表可见视口内（用于避免在可见范围内无谓触发 `scrollTo`）。
    func isVisibleInViewport(_ key: String) -> Bool {
        guard let frame = frames[key], viewportFrame.width > 0, viewportFrame.height > 0 else {
            return false
        }
        let safeViewport = viewportFrame.insetBy(dx: 0, dy: 24)
        let target = safeViewport.height > 0 ? safeViewport : viewportFrame
        return target.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    func removeAll() {
        frames.removeAll()
    }
}

/// iOS 相册风格全屏预览：
/// - 承载于透明 `.fullScreenCover`（关闭系统默认滑入滑出），彻底隔离触摸事件，杜绝下滑手势透传到底层相册列表；
/// - 点击进入与关闭退场仅对照片本身执行从/回网格方格的弹簧缩放过渡，顶栏与底栏图标文字固定不动，仅做透明度淡入淡出；
/// - 未放大时由 `UIPanGestureRecognizer` 精确区分横向切图（交给 `TabView(.page)`）与向下拖拽关闭（仅拖动缩放当前照片、背景与顶底栏渐隐）。
struct PhotoPreviewView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    let items: [CameraGalleryItem]
    @Binding var currentKey: String
    let frameStore: PhotoCellFrameStore
    var preferredJPEGSize: CameraImageSize = .original
    var saveToPhotoLibrary: Bool = true
    var preferLightShare: Bool = true
    /// 是否为连拍组展开后的帧：决定高清缩略图请求是否携带 `BurstId`。
    var isBurstFrame: Bool = false
    /// 滑近当前列表末尾时的自动翻页回调。
    var onReachNearEnd: (() -> Void)? = nil
    /// 退场动画完全结束后的收尾回调（由宿主无动画关闭 `.fullScreenCover`）。
    let onDismissComplete: () -> Void

    private enum TransitionPhase {
        case opening
        case interactive
        case closing
    }

    @Namespace private var previewNamespace
    @State private var phase: TransitionPhase = .opening
    @State private var didStartOpening = false
    @State private var containerSize: CGSize = .zero
    @State private var containerOrigin: CGPoint = .zero
    @State private var heroRect: CGRect?
    @State private var heroImage: UIImage?
    @State private var heroOpacity: Double = 1
    @State private var backdropOpacity: Double = 0
    @State private var hudVisibleForTransition = false

    @State private var areControlsVisible = true
    @State private var isDraggingToDismiss = false
    @State private var dragOffset: CGSize = .zero
    @State private var dragScale: CGFloat = 1

    @State private var pageImages: [String: UIImage] = [:]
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

    /// 顶栏与底栏仅随显示开关、进退场与下拉状态做透明度动画，永不随照片位移或缩放。
    private var hudOpacity: Double {
        guard hudVisibleForTransition,
              phase != .closing,
              areControlsVisible,
              !isDraggingToDismiss else {
            return 0
        }
        return 1
    }

    var body: some View {
        ZStack {
            GeometryReader { geo in
                let size = geo.size
                let origin = geo.frame(in: .global).origin

                ZStack {
                    Color.black
                        .opacity(backdropOpacity)

                    if !items.isEmpty {
                        TabView(selection: $currentKey) {
                            ForEach(items, id: \.selectionKey) { item in
                                let isActive = item.selectionKey == currentKey
                                PreviewPhotoPageView(
                                    item: item,
                                    isBurstFrame: isBurstFrame,
                                    isActive: isActive,
                                    originalRequestToken: originalRequestToken[item.selectionKey] ?? 0,
                                    dragOffset: isActive ? dragOffset : .zero,
                                    dragScale: isActive ? dragScale : 1,
                                    onSingleTap: {
                                        guard phase == .interactive, !isDraggingToDismiss else {
                                            return
                                        }
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            areControlsVisible.toggle()
                                        }
                                    },
                                    onImageChanged: { image in
                                        pageImages[item.selectionKey] = image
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
                                    },
                                    onDismissPanChanged: { translation in
                                        handleDismissPanChanged(translation)
                                    },
                                    onDismissPanEnded: { translation, velocity in
                                        handleDismissPanEnded(
                                            translation: translation,
                                            velocity: velocity,
                                            containerSize: size,
                                            containerOrigin: origin
                                        )
                                    }
                                )
                                .tag(item.selectionKey)
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
                        .opacity(phase == .interactive ? 1 : 0)
                        .allowsHitTesting(phase == .interactive)
                    }

                    // 进场与退场阶段仅对照片本体做网格方格 <-> 全屏的无缝裁剪与弹簧缩放。
                    if phase != .interactive,
                       let activeHeroImage = heroImage ?? currentDisplayImage() {
                        let displayRect = heroRect
                            ?? initialOpeningRect(
                                for: activeHeroImage.size,
                                containerSize: size,
                                containerOrigin: origin
                            )
                        Color.clear
                            .overlay {
                                Image(uiImage: activeHeroImage)
                                    .resizable()
                                    .scaledToFill()
                            }
                            .frame(width: max(1, displayRect.width), height: max(1, displayRect.height))
                            .clipped()
                            .position(x: displayRect.midX, y: displayRect.midY)
                            .opacity(heroOpacity)
                            .allowsHitTesting(false)
                    }
                }
                .onAppear {
                    containerSize = size
                    containerOrigin = origin
                    startOpeningAnimationIfNeeded(
                        containerSize: size,
                        containerOrigin: origin
                    )
                }
                .onChange(of: size) { _, newSize in
                    containerSize = newSize
                }
                .onChange(of: origin) { _, newOrigin in
                    containerOrigin = newOrigin
                }
            }
            .ignoresSafeArea()

            // 顶栏与底栏放在安全区容器内，自动避让灵动岛与底部指示条，且永不随照片拖动或缩放，仅做透明度过渡。
            if let item = currentItem {
                VStack {
                    topBar(for: item)
                    Spacer()
                    controlBar(for: item)
                }
                .opacity(hudOpacity)
                .animation(.easeOut(duration: 0.18), value: hudOpacity)
                .allowsHitTesting(hudOpacity > 0.5)
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden(!areControlsVisible && phase == .interactive && !isDraggingToDismiss)
        .onChange(of: currentKey) { _, _ in
            if let index = currentIndex, index >= max(0, items.count - 6) {
                onReachNearEnd?()
            }
        }
        .onChange(of: items.isEmpty) { _, isEmpty in
            if isEmpty {
                onDismissComplete()
            }
        }
        .onDisappear {
            shareTask?.cancel()
        }
        .accessibilityAction(
            named: Text(areControlsVisible ? "隐藏控件栏" : "显示控件栏")
        ) {
            withAnimation(.easeInOut(duration: 0.2)) {
                areControlsVisible.toggle()
            }
        }
        .cameraShareSheet($shareBatch, albumService: coordinator.albumService)
        .albumToast(coordinator.albumService, topPadding: 64)
    }

    // MARK: - 进场 / 下拉交互 / 退场动效

    private func currentDisplayImage() -> UIImage? {
        guard let item = currentItem else {
            return nil
        }
        return pageImages[item.selectionKey]
            ?? coordinator.albumService.cachedThumbnailImage(for: item, category: 0)
            ?? coordinator.albumService.cachedThumbnailImage(for: item, category: 1)
    }

    private func aspectFitRect(for imageSize: CGSize, in containerSize: CGSize) -> CGRect {
        guard imageSize.width > 0,
              imageSize.height > 0,
              containerSize.width > 0,
              containerSize.height > 0 else {
            let side = min(containerSize.width, containerSize.height)
            return CGRect(
                x: (containerSize.width - side) / 2,
                y: (containerSize.height - side) / 2,
                width: side,
                height: side
            )
        }
        let scale = min(containerSize.width / imageSize.width, containerSize.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        return CGRect(
            x: (containerSize.width - width) / 2,
            y: (containerSize.height - height) / 2,
            width: width,
            height: height
        )
    }

    private func localRect(from globalRect: CGRect, containerOrigin: CGPoint) -> CGRect {
        CGRect(
            x: globalRect.minX - containerOrigin.x,
            y: globalRect.minY - containerOrigin.y,
            width: globalRect.width,
            height: globalRect.height
        )
    }

    private func visibleSourceLocalRect(
        for key: String,
        containerSize: CGSize,
        containerOrigin: CGPoint
    ) -> CGRect? {
        guard let globalRect = frameStore.frame(for: key),
              globalRect.width > 1,
              globalRect.height > 1 else {
            return nil
        }
        let rect = localRect(from: globalRect, containerOrigin: containerOrigin)
        let screenBounds = CGRect(origin: .zero, size: containerSize).insetBy(dx: -40, dy: -40)
        guard rect.intersects(screenBounds) else {
            return nil
        }
        return rect
    }

    private func initialOpeningRect(
        for imageSize: CGSize,
        containerSize: CGSize,
        containerOrigin: CGPoint
    ) -> CGRect {
        if let source = visibleSourceLocalRect(
            for: currentKey,
            containerSize: containerSize,
            containerOrigin: containerOrigin
        ) {
            return source
        }
        let target = aspectFitRect(for: imageSize, in: containerSize)
        return CGRect(
            x: target.midX - (target.width * 0.88) / 2,
            y: target.midY - (target.height * 0.88) / 2,
            width: target.width * 0.88,
            height: target.height * 0.88
        )
    }

    private func startOpeningAnimationIfNeeded(
        containerSize: CGSize,
        containerOrigin: CGPoint
    ) {
        guard !didStartOpening else {
            return
        }
        didStartOpening = true

        guard let image = currentDisplayImage() else {
            phase = .interactive
            withAnimation(.easeOut(duration: 0.22)) {
                backdropOpacity = 1
                hudVisibleForTransition = true
            }
            return
        }

        let sourceLocal = visibleSourceLocalRect(
            for: currentKey,
            containerSize: containerSize,
            containerOrigin: containerOrigin
        )
        let targetLocal = aspectFitRect(for: image.size, in: containerSize)

        heroImage = image
        heroRect = sourceLocal ?? initialOpeningRect(
            for: image.size,
            containerSize: containerSize,
            containerOrigin: containerOrigin
        )
        heroOpacity = sourceLocal == nil ? 0 : 1
        backdropOpacity = 0
        hudVisibleForTransition = false

        // 延迟到下一主线程循环，确保透明 fullScreenCover 已按起始网格方格完成首帧布局后再启动弹簧展开。
        DispatchQueue.main.async {
            guard phase == .opening else {
                return
            }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                heroRect = targetLocal
                heroOpacity = 1
                backdropOpacity = 1
                hudVisibleForTransition = true
            } completion: {
                guard phase == .opening else {
                    return
                }
                phase = .interactive
            }
        }
    }

    private func handleDismissPanChanged(_ translation: CGSize) {
        guard phase == .interactive else {
            return
        }
        if !isDraggingToDismiss {
            isDraggingToDismiss = true
        }
        let vertical = translation.height >= 0
            ? translation.height
            : translation.height * 0.25
        let progress = min(max(0, translation.height) / 300, 1)

        dragOffset = CGSize(width: translation.width, height: vertical)
        dragScale = max(0.55, 1 - 0.42 * progress)
        backdropOpacity = Double(max(0, 1 - progress * 0.92))
    }

    private func handleDismissPanEnded(
        translation: CGSize,
        velocity: CGPoint,
        containerSize: CGSize,
        containerOrigin: CGPoint
    ) {
        guard phase == .interactive else {
            return
        }
        let shouldDismiss = translation.height > 90
            || (translation.height > 28 && velocity.y > 650)

        if shouldDismiss {
            startAnimatedDismiss(
                containerSize: containerSize,
                containerOrigin: containerOrigin
            )
        } else {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                dragOffset = .zero
                dragScale = 1
                backdropOpacity = 1
                isDraggingToDismiss = false
            }
        }
    }

    private func startAnimatedDismiss(
        containerSize: CGSize,
        containerOrigin: CGPoint
    ) {
        guard phase != .closing else {
            return
        }
        guard let image = currentDisplayImage() else {
            phase = .closing
            withAnimation(.easeOut(duration: 0.2)) {
                backdropOpacity = 0
                hudVisibleForTransition = false
            } completion: {
                onDismissComplete()
            }
            return
        }

        // 将当前拖拽中的图片位置与缩放折算为精确像素矩形，使交接给退场图层的瞬间零跳变。
        let baseRect = aspectFitRect(for: image.size, in: containerSize)
        let currentWidth = baseRect.width * dragScale
        let currentHeight = baseRect.height * dragScale
        let startRect = CGRect(
            x: baseRect.midX + dragOffset.width - currentWidth / 2,
            y: baseRect.midY + dragOffset.height - currentHeight / 2,
            width: currentWidth,
            height: currentHeight
        )

        heroImage = image
        heroRect = startRect
        heroOpacity = 1
        phase = .closing
        hudVisibleForTransition = false
        isDraggingToDismiss = false
        dragOffset = .zero
        dragScale = 1

        let destinationLocal = visibleSourceLocalRect(
            for: currentKey,
            containerSize: containerSize,
            containerOrigin: containerOrigin
        )

        withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
            backdropOpacity = 0
            if let destinationLocal {
                heroRect = destinationLocal
                heroOpacity = 1
            } else {
                let fallbackScale: CGFloat = 0.72
                heroRect = CGRect(
                    x: startRect.midX - (startRect.width * fallbackScale) / 2,
                    y: startRect.midY + 80 - (startRect.height * fallbackScale) / 2,
                    width: startRect.width * fallbackScale,
                    height: startRect.height * fallbackScale
                )
                heroOpacity = 0
            }
        } completion: {
            onDismissComplete()
        }
    }

    // MARK: - 顶栏与底栏

    private func topBar(for item: CameraGalleryItem) -> some View {
        let isUpgrading = upgradingKeys.contains(item.selectionKey)
        let source = pageSources[item.selectionKey] ?? .thumbnail

        return GlassEffectContainer(spacing: LiquidGlass.capsuleSpacing) {
            HStack(spacing: 8) {
                Button {
                    startAnimatedDismiss(
                        containerSize: containerSize,
                        containerOrigin: containerOrigin
                    )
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
                        .allowsHitTesting(false)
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
                    .allowsHitTesting(false)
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
                    .allowsHitTesting(false)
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
                .allowsHitTesting(false)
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
                .allowsHitTesting(false)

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

/// 单页全屏图片容器：首帧直接展示已缓存缩略图以保证过渡无缝衔接，仅在成为当前页时拉取高清版本。
private struct PreviewPhotoPageView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    let item: CameraGalleryItem
    let isBurstFrame: Bool
    let isActive: Bool
    let originalRequestToken: Int
    let dragOffset: CGSize
    let dragScale: CGFloat
    let onSingleTap: () -> Void
    let onImageChanged: (UIImage) -> Void
    let onSourceChanged: (PreviewImageSource) -> Void
    let onUpgradingChanged: (Bool) -> Void
    let onDismissPanChanged: (CGSize) -> Void
    let onDismissPanEnded: (CGSize, CGPoint) -> Void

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
                ZoomablePhotoView(
                    image: displayImage,
                    onSingleTap: onSingleTap,
                    onDismissPanChanged: onDismissPanChanged,
                    onDismissPanEnded: onDismissPanEnded
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scaleEffect(dragScale, anchor: .center)
                .offset(dragOffset)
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
            onImageChanged(hdCached)
            onSourceChanged(.hdPreview)
            didAttemptUpgrade = true
            return
        }
        if let thumb = coordinator.albumService.cachedThumbnailImage(for: item, category: 1) {
            if image == nil {
                image = thumb
                imageSource = .thumbnail
                onImageChanged(thumb)
                onSourceChanged(.thumbnail)
            }
            isLoadingPreview = false
        }
        guard !didAttemptUpgrade else {
            if let image {
                onImageChanged(image)
            }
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
            onImageChanged(loaded)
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
            onImageChanged(original)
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

/// 通用双指缩放、双击放大与未放大状态下拉退场容器：
/// - 未放大时关闭 `UIScrollView` 单指滚动，横向滑动直接交给外层 `TabView(.page)`；
/// - 内置 `UIPanGestureRecognizer` 仅在未放大且明显向下滑动时接管手势，并在屏幕坐标系读取位移与速度，避免自身缩放平移引发抖动。
struct ZoomablePhotoView: UIViewRepresentable {
    let image: UIImage
    var onSingleTap: (() -> Void)?
    var onDismissPanChanged: ((CGSize) -> Void)?
    var onDismissPanEnded: ((CGSize, CGPoint) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onSingleTap: onSingleTap,
            onDismissPanChanged: onDismissPanChanged,
            onDismissPanEnded: onDismissPanEnded
        )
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

        let dismissPan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDismissPan(_:))
        )
        dismissPan.maximumNumberOfTouches = 1
        dismissPan.delegate = context.coordinator
        context.coordinator.dismissPanGesture = dismissPan

        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(singleTap)
        scrollView.addGestureRecognizer(dismissPan)

        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        context.coordinator.onSingleTap = onSingleTap
        context.coordinator.onDismissPanChanged = onDismissPanChanged
        context.coordinator.onDismissPanEnded = onDismissPanEnded
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            scrollView.setZoomScale(1, animated: false)
            scrollView.isScrollEnabled = false
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?
        weak var dismissPanGesture: UIPanGestureRecognizer?
        var onSingleTap: (() -> Void)?
        var onDismissPanChanged: ((CGSize) -> Void)?
        var onDismissPanEnded: ((CGSize, CGPoint) -> Void)?

        init(
            onSingleTap: (() -> Void)?,
            onDismissPanChanged: ((CGSize) -> Void)?,
            onDismissPanEnded: ((CGSize, CGPoint) -> Void)?
        ) {
            self.onSingleTap = onSingleTap
            self.onDismissPanChanged = onDismissPanChanged
            self.onDismissPanEnded = onDismissPanEnded
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            scrollView.isScrollEnabled = scrollView.zoomScale > 1.01
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === dismissPanGesture,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let scrollView else {
                return true
            }
            // 放大查看细节时不拦截下拉，交回 UIScrollView 平移。
            guard scrollView.zoomScale <= 1.01 else {
                return false
            }
            let referenceView = scrollView.window ?? scrollView
            let velocity = pan.velocity(in: referenceView)
            // 仅接管明显向下的单指拖拽，横向滑动直接放行给 TabView(.page) 切图。
            return velocity.y > 0 && abs(velocity.y) > abs(velocity.x) * 1.15
        }

        @objc func handleDismissPan(_ gesture: UIPanGestureRecognizer) {
            guard let scrollView else {
                return
            }
            let referenceView = scrollView.window ?? scrollView
            let rawTranslation = gesture.translation(in: referenceView)
            let translation = CGSize(width: rawTranslation.x, height: rawTranslation.y)

            switch gesture.state {
            case .began, .changed:
                onDismissPanChanged?(translation)
            case .ended:
                let velocity = gesture.velocity(in: referenceView)
                onDismissPanEnded?(translation, velocity)
            case .cancelled, .failed:
                onDismissPanEnded?(.zero, .zero)
            default:
                break
            }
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
