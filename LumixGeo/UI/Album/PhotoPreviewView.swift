import AVFoundation
import AVKit
import CoreLocation
import MapKit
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

/// 预览页单指纵向拖拽意图：在手势开始瞬间锁定，避免中途反向拖动时在「下拉关闭照片」与「上滑打开信息」之间跳变。
enum PhotoVerticalPanMode {
    case dismissPhoto
    case openInfo
    case closeInfo
}

/// iOS 相册风格全屏预览：
/// - 承载于透明 `.fullScreenCover`（关闭系统默认滑入滑出），彻底隔离触摸事件，杜绝下滑手势透传到底层相册列表；
/// - 点击进入与关闭退场仅对照片本身执行从/回网格方格的弹簧缩放过渡，顶栏与底栏图标文字固定不动，仅做透明度淡入淡出；
/// - 未放大时支持：左右切换照片、向下拖拽关闭照片、向上拖拽或点底部 Info 图标滑出仿 iOS 相册照片信息与地图面板。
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
    /// 退场缩放落回目标方格后、卸载容器前的源单元格恢复可见回调。
    var onRevealSourceCell: (() -> Void)? = nil
    /// 退场动画完全结束后的收尾回调（由宿主无动画关闭 `.fullScreenCover`）。
    let onDismissComplete: () -> Void

    private enum TransitionPhase {
        case opening
        case interactive
        case closing
        case dismissed
    }

    @Namespace private var previewNamespace
    @State private var modalHostAnchor = ModalHostAnchor()
    @State private var scrolledKey: String?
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

    /// 照片信息面板状态：`infoProgress` 在 `0...1` 之间驱动照片上移、底部信息面板滑出与顶栏渐隐。
    @State private var isShowingInfo = false
    @State private var infoProgress: CGFloat = 0
    @State private var isLoadingMetadata = false
    @State private var metadataTask: Task<Void, Never>?

    @State private var pageImages: [String: UIImage] = [:]
    @State private var pageSources: [String: PreviewImageSource] = [:]
    @State private var upgradingKeys: Set<String> = []
    @State private var originalRequestToken: [String: Int] = [:]
    @State private var isDownloading = false
    @State private var isPreparingShare = false
    @State private var shareBatch: PreparedShareBatch?
    @State private var shareTask: Task<Void, Never>?
    @State private var livePhotoEditorItem: CameraGalleryItem?

    init(
        items: [CameraGalleryItem],
        currentKey: Binding<String>,
        frameStore: PhotoCellFrameStore,
        preferredJPEGSize: CameraImageSize = .original,
        saveToPhotoLibrary: Bool = true,
        preferLightShare: Bool = true,
        isBurstFrame: Bool = false,
        onReachNearEnd: (() -> Void)? = nil,
        onRevealSourceCell: (() -> Void)? = nil,
        onDismissComplete: @escaping () -> Void
    ) {
        self.items = items
        self._currentKey = currentKey
        self.frameStore = frameStore
        self.preferredJPEGSize = preferredJPEGSize
        self.saveToPhotoLibrary = saveToPhotoLibrary
        self.preferLightShare = preferLightShare
        self.isBurstFrame = isBurstFrame
        self.onReachNearEnd = onReachNearEnd
        self.onRevealSourceCell = onRevealSourceCell
        self.onDismissComplete = onDismissComplete
        self._scrolledKey = State(initialValue: currentKey.wrappedValue)
    }

    private var currentItem: CameraGalleryItem? {
        items.first(where: { $0.selectionKey == currentKey }) ?? items.first
    }

    private var currentIndex: Int? {
        items.firstIndex(where: { $0.selectionKey == currentKey })
    }

    private var isBusy: Bool {
        isDownloading || isPreparingShare
    }

    /// 底部栏仅随进退场、显示开关与「下拉关闭照片」做透明度动画，打开 Info 面板时保持常驻悬浮在底部。
    private var bottomBarOpacity: Double {
        guard hudVisibleForTransition,
              phase == .opening || phase == .interactive,
              !isDraggingToDismiss else {
            return 0
        }
        return (areControlsVisible || infoProgress > 0.05) ? 1 : 0
    }

    /// 顶栏在展开 Info 面板时平滑淡出，让上移后的照片画面保持与 iOS 相册一致的纯粹观感。
    private var topBarOpacity: Double {
        guard hudVisibleForTransition,
              phase == .opening || phase == .interactive,
              areControlsVisible,
              !isDraggingToDismiss else {
            return 0
        }
        return Double(max(0, 1 - infoProgress * 2.2))
    }

    private func infoDrawerHeight(for containerHeight: CGFloat) -> CGFloat {
        guard containerHeight > 0 else {
            return 440
        }
        return min(max(containerHeight * 0.54, 400), max(300, containerHeight - 240))
    }

    var body: some View {
        ZStack {
            GeometryReader { geo in
                let size = geo.size
                let origin = geo.frame(in: .global).origin
                let drawerHeight = infoDrawerHeight(for: size.height)
                let photoLiftY = -(drawerHeight * 0.5) * infoProgress

                ZStack(alignment: .topLeading) {
                    Color.black
                        .opacity(backdropOpacity)
                        .ignoresSafeArea()

                    // 使用原生水平分页 ScrollView + LazyHStack 替代 TabView(.page)：
                    // 末尾追加加载更多数据时不会重载当前页 UIViewRepresentable，彻底消除大图闪烁；
                    // 显式归零 scrollContent 边距并忽略安全区，确保与进场 Hero 动画像素级居中对齐、交接零跳动。
                    if !items.isEmpty, size.width > 0, size.height > 0 {
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: 0) {
                                ForEach(items, id: \.selectionKey) { item in
                                    let isActive = item.selectionKey == currentKey
                                    PreviewPhotoPageView(
                                        albumService: coordinator.albumService,
                                        item: item,
                                        isBurstFrame: isBurstFrame,
                                        isActive: isActive,
                                        isClosing: phase == .closing || phase == .dismissed,
                                        isLivePhotoEditorPresented: livePhotoEditorItem != nil,
                                        isControlsVisible: areControlsVisible,
                                        isInfoPresented: isShowingInfo || infoProgress > 0.05,
                                        isDraggingToDismiss: isDraggingToDismiss,
                                        originalRequestToken: originalRequestToken[item.selectionKey] ?? 0,
                                        dragOffset: isActive
                                            ? CGSize(
                                                width: dragOffset.width,
                                                height: dragOffset.height + photoLiftY
                                            )
                                            : CGSize(width: 0, height: photoLiftY),
                                        dragScale: isActive ? dragScale : 1,
                                        onSingleTap: {
                                            guard phase == .interactive, !isDraggingToDismiss else {
                                                return
                                            }
                                            if isShowingInfo || infoProgress > 0.05 {
                                                setInfoPresented(false)
                                            } else {
                                                withAnimation(.easeInOut(duration: 0.2)) {
                                                    areControlsVisible.toggle()
                                                }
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
                                        onVerticalPanChanged: { mode, translation in
                                            handleVerticalPanChanged(
                                                mode: mode,
                                                translation: translation,
                                                drawerHeight: drawerHeight
                                            )
                                        },
                                        onVerticalPanEnded: { mode, translation, velocity in
                                            handleVerticalPanEnded(
                                                mode: mode,
                                                translation: translation,
                                                velocity: velocity,
                                                drawerHeight: drawerHeight,
                                                containerSize: size,
                                                containerOrigin: origin
                                            )
                                        }
                                    )
                                    .frame(width: size.width, height: size.height)
                                    .id(item.selectionKey)
                                }
                            }
                            .scrollTargetLayout()
                        }
                        .frame(width: size.width, height: size.height)
                        .contentMargins(.all, 0, for: .scrollContent)
                        .ignoresSafeArea()
                        .scrollIndicators(.hidden)
                        .scrollTargetBehavior(.paging)
                        .scrollPosition(id: $scrolledKey)
                        .scrollDisabled(isDraggingToDismiss)
                        .opacity(phase == .interactive ? 1 : 0)
                        .allowsHitTesting(phase == .interactive)
                    }

                    // 照片信息抽屉：紧贴照片下方从屏幕底部滑出，照片随之平滑上移（参考 iOS 相册）。
                    if phase == .interactive, infoProgress > 0.001, let item = currentItem {
                        PhotoInfoPanelView(
                            item: item,
                            metadata: coordinator.albumService.resolvedPhotoMetadata(
                                for: item,
                                fallbackCameraModel: coordinator.pairedCamera?.model
                            ),
                            thumbnail: currentDisplayImage(),
                            isLoadingMetadata: isLoadingMetadata,
                            onGrabberDragChanged: { verticalTranslation in
                                let progress = 1 - min(max(0, verticalTranslation) / drawerHeight, 1)
                                infoProgress = progress
                            },
                            onGrabberDragEnded: { verticalTranslation, predictedEndY in
                                if verticalTranslation > 72 || predictedEndY > 180 {
                                    setInfoPresented(false)
                                } else {
                                    setInfoPresented(true)
                                }
                            }
                        )
                        .frame(width: size.width, height: drawerHeight)
                        .offset(y: (1 - infoProgress) * drawerHeight)
                        .frame(width: size.width, height: size.height, alignment: .bottom)
                        .opacity(min(1, Double(infoProgress) * 1.4))
                    }

                    // 进场与退场阶段仅对照片本体做网格方格 <-> 全屏的无缝裁剪与弹簧缩放；
                    // 一旦进入 .dismissed 立即移出视图树，杜绝容器卸载期间残留任何可见照片图层。
                    if phase == .opening || phase == .closing,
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
                        .opacity(topBarOpacity)
                        .animation(.easeOut(duration: 0.18), value: topBarOpacity)
                        .allowsHitTesting(topBarOpacity > 0.5)

                    Spacer()

                    controlBar(for: item)
                        .opacity(bottomBarOpacity)
                        .animation(.easeOut(duration: 0.18), value: bottomBarOpacity)
                        .allowsHitTesting(bottomBarOpacity > 0.5)
                }
            }
        }
        .background {
            ModalHostBridgeView(anchor: modalHostAnchor)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden(
            !areControlsVisible && !isShowingInfo && phase == .interactive && !isDraggingToDismiss
        )
        .onChange(of: scrolledKey) { _, newKey in
            if let newKey, newKey != currentKey {
                currentKey = newKey
            }
        }
        .onChange(of: currentKey) { _, newKey in
            if scrolledKey != newKey {
                scrolledKey = newKey
            }
            if let index = currentIndex, index >= max(0, items.count - 6) {
                onReachNearEnd?()
            }
            if isShowingInfo || infoProgress > 0.1 {
                triggerMetadataLoadForCurrentItem()
            }
        }
        .onChange(of: items.isEmpty) { _, isEmpty in
            // 实况编辑页打开期间不因相册列表重置而被迫关闭，交由用户手动退出后再收尾。
            if isEmpty && livePhotoEditorItem == nil {
                finishDismissImmediately()
            }
        }
        .fullScreenCover(
            item: $livePhotoEditorItem,
            onDismiss: {
                if items.isEmpty {
                    finishDismissImmediately()
                }
            }
        ) { target in
            LivePhotoEditorView(
                albumService: coordinator.albumService,
                item: target
            )
        }
        .onDisappear {
            shareTask?.cancel()
            metadataTask?.cancel()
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

    // MARK: - 照片信息面板控制与元数据按需加载

    private func setInfoPresented(_ presented: Bool) {
        if presented {
            areControlsVisible = true
            triggerMetadataLoadForCurrentItem()
        }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
            isShowingInfo = presented
            infoProgress = presented ? 1 : 0
        }
    }

    private func triggerMetadataLoadForCurrentItem() {
        guard let item = currentItem else {
            return
        }
        let existing = coordinator.albumService.photoMetadata[item.selectionKey]
        if let existing, existing.hasDetailedEXIF || existing.didProbeImageHeader {
            isLoadingMetadata = false
            return
        }
        metadataTask?.cancel()
        isLoadingMetadata = true
        let fallbackModel = coordinator.pairedCamera?.model
        let targetKey = item.selectionKey
        metadataTask = Task {
            _ = await coordinator.albumService.loadPhotoMetadata(
                for: item,
                fallbackCameraModel: fallbackModel
            )
            if currentKey == targetKey {
                isLoadingMetadata = false
            }
        }
    }

    // MARK: - 进场 / 双向手势 / 退场动效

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

    private func handleVerticalPanChanged(
        mode: PhotoVerticalPanMode,
        translation: CGSize,
        drawerHeight: CGFloat
    ) {
        guard phase == .interactive else {
            return
        }
        switch mode {
        case .dismissPhoto:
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

        case .openInfo:
            let progress = min(max(0, -translation.height) / drawerHeight, 1)
            if infoProgress <= 0.12 && progress > 0.12 {
                triggerMetadataLoadForCurrentItem()
            }
            infoProgress = progress

        case .closeInfo:
            let progress = 1 - min(max(0, translation.height) / drawerHeight, 1)
            infoProgress = progress
        }
    }

    private func handleVerticalPanEnded(
        mode: PhotoVerticalPanMode,
        translation: CGSize,
        velocity: CGPoint,
        drawerHeight: CGFloat,
        containerSize: CGSize,
        containerOrigin: CGPoint
    ) {
        guard phase == .interactive else {
            return
        }
        switch mode {
        case .dismissPhoto:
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

        case .openInfo:
            let shouldOpen = -translation.height > min(72, drawerHeight * 0.22)
                || (-translation.height > 24 && velocity.y < -520)
            setInfoPresented(shouldOpen)

        case .closeInfo:
            let shouldClose = translation.height > min(72, drawerHeight * 0.22)
                || (translation.height > 24 && velocity.y > 520)
            setInfoPresented(!shouldClose)
        }
    }

    private func startAnimatedDismiss(
        containerSize: CGSize,
        containerOrigin: CGPoint
    ) {
        guard phase != .closing, phase != .dismissed else {
            return
        }
        let drawerHeight = infoDrawerHeight(for: containerSize.height)
        let currentLiftY = -(drawerHeight * 0.5) * infoProgress

        guard let image = currentDisplayImage() else {
            phase = .closing
            withAnimation(.easeOut(duration: 0.2)) {
                backdropOpacity = 0
                hudVisibleForTransition = false
                infoProgress = 0
                isShowingInfo = false
            } completion: {
                finishDismissImmediately()
            }
            return
        }

        // 将当前拖拽中的图片位置与缩放折算为精确像素矩形，使交接给退场图层的瞬间零跳变。
        let baseRect = aspectFitRect(for: image.size, in: containerSize)
        let currentWidth = baseRect.width * dragScale
        let currentHeight = baseRect.height * dragScale
        let startRect = CGRect(
            x: baseRect.midX + dragOffset.width - currentWidth / 2,
            y: baseRect.midY + dragOffset.height + currentLiftY - currentHeight / 2,
            width: currentWidth,
            height: currentHeight
        )

        heroImage = image
        heroRect = startRect
        heroOpacity = 1
        phase = .closing
        hudVisibleForTransition = false
        isDraggingToDismiss = false
        isShowingInfo = false
        infoProgress = 0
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
            if destinationLocal != nil {
                completeDismissTransition()
            } else {
                finishDismissImmediately()
            }
        }
    }

    /// 退场缩放落回目标网格方格后的无缝交接：
    /// 1. 先恢复底层网格单元格可见（此时 hero 图层仍以相同像素矩形覆盖其上，无闪烁）；
    /// 2. 等下一帧底层单元格完成上屏后，立即移除 hero 并通过 UIKit `dismiss(animated: false)` 关闭模态容器，
    ///    防止 iOS 18/26 上 `.fullScreenCover` 回退到默认下滑动画，把刚落位的照片方格拖向屏幕底部。
    private func completeDismissTransition() {
        guard phase != .dismissed else {
            return
        }
        onRevealSourceCell?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            finishDismissImmediately()
        }
    }

    private func finishDismissImmediately() {
        guard phase != .dismissed else {
            return
        }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            phase = .dismissed
            heroOpacity = 0
            heroImage = nil
            backdropOpacity = 0
            hudVisibleForTransition = false
            onRevealSourceCell?()
            onDismissComplete()
        }
        // 在 SwiftUI 下一帧提交默认下滑退场前直接由 UIKit 无动画卸载当前 fullScreenCover。
        modalHostAnchor.dismissWithoutAnimation()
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
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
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

                Spacer(minLength: 0)

                Button {
                    setInfoPresented(!isShowingInfo)
                } label: {
                    Image(systemName: isShowingInfo ? "info.circle.fill" : "info.circle")
                        .font(.title3.weight(.medium))
                        .symbolRenderingMode(isShowingInfo ? .palette : .monochrome)
                        .foregroundStyle(isShowingInfo ? Color.black : Color.white, Color.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .liquidGlassCircle(clear: true, interactive: true)
                .glassEffectID("info", in: previewNamespace)
                .accessibilityLabel(isShowingInfo ? "收起照片信息" : "查看照片信息")

                if item.mediaType?.isVideo == true {
                    Spacer(minLength: 0)

                    Button {
                        livePhotoEditorItem = item
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "livephoto")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(red: 1.0, green: 0.84, blue: 0.04))
                            Text("转实况")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .fixedSize()
                        }
                        .padding(.horizontal, 13)
                        .frame(height: 44)
                        .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .liquidGlassClearCapsule(interactive: !isBusy)
                    .glassEffectID("livephoto", in: previewNamespace)
                    .disabled(isBusy)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                    .accessibilityLabel("将视频转为实况照片")
                    .accessibilityHint("选择片段起止位置和封面帧")
                }

                Spacer(minLength: 0)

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
        .animation(.spring(response: 0.3, dampingFraction: 0.86), value: item.mediaType?.isVideo == true)
        .padding(.horizontal, 20)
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

/// 持有当前 `.fullScreenCover` 宿主 `UIViewController` 的弱引用，
/// 用于在自定义缩放退场完成后以 `animated: false` 直接卸载模态容器，避免系统回退到默认下拉退场动效。
@MainActor
private final class ModalHostAnchor {
    weak var childViewController: UIViewController?

    private var modalContainerViewController: UIViewController? {
        guard var controller = childViewController else {
            return nil
        }
        while let parent = controller.parent {
            controller = parent
        }
        return controller
    }

    /// 仅当 `presenter.presentedViewController === modalVC` 时才执行关闭，
    /// 确保在连拍组 `.sheet` 内叠加 `.fullScreenCover` 时绝不会误关外层连拍 Sheet。
    func dismissWithoutAnimation() {
        guard let modalVC = modalContainerViewController,
              let presenter = modalVC.presentingViewController,
              presenter.presentedViewController === modalVC,
              !modalVC.isBeingDismissed else {
            return
        }
        presenter.dismiss(animated: false, completion: nil)
    }
}

private struct ModalHostBridgeView: UIViewControllerRepresentable {
    let anchor: ModalHostAnchor

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        anchor.childViewController = controller
        return controller
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        anchor.childViewController = uiViewController
    }
}

/// 仿 iOS 相册底部照片信息面板：展示拍摄日期、文件名、相机型号与格式、镜头与像素体积、五格曝光参数及带缩略图大头针的地图卡片。
private struct PhotoInfoPanelView: View {
    let item: CameraGalleryItem
    let metadata: CameraPhotoMetadata
    let thumbnail: UIImage?
    let isLoadingMetadata: Bool
    let onGrabberDragChanged: (CGFloat) -> Void
    let onGrabberDragEnded: (CGFloat, CGFloat) -> Void

    @State private var resolvedPlaceName: String?

    private var displayFileName: String {
        guard let fileName = item.fileName, !fileName.isEmpty else {
            return item.imageID
        }
        if let dotIndex = fileName.lastIndex(of: "."), dotIndex > fileName.startIndex {
            return String(fileName[..<dotIndex])
        }
        return fileName
    }

    private var summaryLineText: String? {
        var parts: [String] = []
        if let mp = metadata.megapixelsText {
            parts.append(mp)
        }
        if let dims = metadata.dimensionsText {
            parts.append(dims)
        }
        if let fileSize = item.fileSize, fileSize > 0 {
            parts.append(
                ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
            )
        }
        if let rawSize = item.rawSize, rawSize > 0, item.mediaType?.isComposite == true {
            parts.append(
                "RAW \(ByteCountFormatter.string(fromByteCount: Int64(rawSize), countStyle: .file))"
            )
        }
        if let duration = item.durationText, !duration.isEmpty, item.mediaType?.isVideo == true {
            parts.append(duration)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var styleSummaryText: String? {
        let parts = [item.photoStyle, item.realTimeLutName, item.realTimeLutName2]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var coordinateTaskKey: String {
        guard let lat = metadata.latitude, let lon = metadata.longitude else {
            return ""
        }
        return String(format: "%.5f,%.5f", lat, lon)
    }

    var body: some View {
        VStack(spacing: 0) {
            // 顶部拖拽手柄：支持直接下拉收起信息面板，且不与下方 ScrollView 纵向滚动冲突。
            Capsule()
                .fill(Color.white.opacity(0.28))
                .frame(width: 36, height: 4)
                .padding(.top, 10)
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            if value.translation.height > 0 {
                                onGrabberDragChanged(value.translation.height)
                            }
                        }
                        .onEnded { value in
                            onGrabberDragEnded(
                                value.translation.height,
                                value.predictedEndTranslation.height
                            )
                        }
                )

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 14) {
                    exifCard

                    if metadata.hasCoordinates,
                       let latitude = metadata.latitude,
                       let longitude = metadata.longitude {
                        locationMapCard(latitude: latitude, longitude: longitude)
                    } else if !isLoadingMetadata {
                        noLocationCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                // 底部留出悬浮玻璃操作栏高度，确保滚到底部时完整露出地图卡片与地址信息。
                .padding(.bottom, 96)
            }
        }
        .background(Color.black)
        .task(id: coordinateTaskKey) {
            await reverseGeocodeIfNeeded()
        }
    }

    // MARK: - 主 EXIF 信息卡片

    private var exifCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 日期与文件名
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(metadata.formattedDateText ?? item.date ?? "拍摄日期未知")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Spacer(minLength: 0)

                    if isLoadingMetadata {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white.opacity(0.7))
                            .accessibilityLabel("正在读取 EXIF 信息")
                    }
                }

                Text(displayFileName)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)

            cardDivider

            // 相机型号 + 文件格式角标
            HStack(spacing: 10) {
                Text(metadata.cameraDisplayName ?? "LUMIX 相机")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer(minLength: 0)

                if let format = item.mediaType?.displayName {
                    Text(format)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.86))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(Color.white.opacity(0.14), in: Capsule())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if metadata.lensModel != nil || summaryLineText != nil || styleSummaryText != nil {
                cardDivider

                VStack(alignment: .leading, spacing: 4) {
                    if let lens = metadata.lensModel {
                        Text(lens)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.76))
                            .lineLimit(2)
                    }
                    if let summary = summaryLineText {
                        Text(summary)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(2)
                    }
                    if let style = styleSummaryText {
                        Text(style)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }

            if !metadata.exposureBadges.isEmpty {
                cardDivider

                HStack(spacing: 0) {
                    ForEach(Array(metadata.exposureBadges.enumerated()), id: \.offset) { index, badge in
                        if index > 0 {
                            Rectangle()
                                .fill(Color.white.opacity(0.08))
                                .frame(width: 0.5, height: 14)
                        }
                        Text(badge)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.76))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 12)
            }
        }
        .background(
            Color(white: 0.11),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    private var cardDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.09))
            .frame(height: 0.5)
    }

    // MARK: - 地图与位置卡片

    private func locationMapCard(latitude: Double, longitude: Double) -> some View {
        let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        let region = MKCoordinateRegion(
            center: coordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.012, longitudeDelta: 0.012)
        )

        return VStack(spacing: 0) {
            Map(position: .constant(.region(region)), interactionModes: []) {
                Annotation("", coordinate: coordinate) {
                    if let thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 48, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(.white, lineWidth: 2.5)
                            }
                            .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                    } else {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 16, height: 16)
                            .overlay {
                                Circle().stroke(.white, lineWidth: 2.5)
                            }
                    }
                }
            }
            .mapStyle(.standard(elevation: .flat, emphasis: .muted))
            .id(coordinateTaskKey)
            .frame(height: 186)
            .allowsHitTesting(false)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    if let resolvedPlaceName, !resolvedPlaceName.isEmpty {
                        Text(resolvedPlaceName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    if let coords = metadata.formattedCoordinatesText {
                        let detail = [coords, metadata.formattedAltitudeText]
                            .compactMap { $0 }
                            .joined(separator: " · ")
                        Text(detail)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)

                Image(systemName: "arrow.up.right.square")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color(white: 0.11))
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture {
            openInAppleMaps(latitude: latitude, longitude: longitude)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(resolvedPlaceName ?? metadata.formattedCoordinatesText ?? "拍摄位置")
        .accessibilityHint("轻点在 Apple 地图中查看")
    }

    private var noLocationCard: some View {
        HStack(spacing: 8) {
            Image(systemName: "location.slash")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.45))
            Text("该照片未包含位置信息")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.52))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            Color(white: 0.11),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }

    private func reverseGeocodeIfNeeded() async {
        resolvedPlaceName = nil
        guard metadata.hasCoordinates,
              let latitude = metadata.latitude,
              let longitude = metadata.longitude else {
            return
        }
        let location = CLLocation(latitude: latitude, longitude: longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else {
            return
        }
        do {
            let mapItems = try await request.mapItems
            guard !Task.isCancelled, let first = mapItems.first else {
                return
            }
            resolvedPlaceName =
                first.address?.shortAddress
                ?? first.addressRepresentations?.cityWithContext
                ?? first.address?.fullAddress
                ?? first.name
        } catch {
            // 相机 Wi-Fi 无外网时静默回退为纯经纬度展示，不打扰用户。
        }
    }

    private func openInAppleMaps(latitude: Double, longitude: Double) {
        let location = CLLocation(latitude: latitude, longitude: longitude)
        let mapItem = MKMapItem(location: location, address: nil)
        mapItem.name = resolvedPlaceName ?? displayFileName
        mapItem.openInMaps()
    }
}

/// 单页全屏媒体容器：
/// - 不直接订阅 `GeoSyncCoordinator`，避免定位/蓝牙/列表后台更新触发预览页无效重绘与闪烁；
/// - 静态照片支持首帧秒出缩略图并按需升级高清预览/原图；
/// - MP4 / MOV 视频支持封面居中播放按钮、带进度与取消的本地缓冲及 `AVKit` 原生全屏播放；
/// - 视频页提供「转实况」入口，进入片段与封面帧编辑页。
private struct PreviewPhotoPageView: View {
    let albumService: CameraAlbumService
    let item: CameraGalleryItem
    let isBurstFrame: Bool
    let isActive: Bool
    let isClosing: Bool
    let isLivePhotoEditorPresented: Bool
    let isControlsVisible: Bool
    let isInfoPresented: Bool
    let isDraggingToDismiss: Bool
    let originalRequestToken: Int
    let dragOffset: CGSize
    let dragScale: CGFloat
    let onSingleTap: () -> Void
    let onImageChanged: (UIImage) -> Void
    let onSourceChanged: (PreviewImageSource) -> Void
    let onUpgradingChanged: (Bool) -> Void
    let onVerticalPanChanged: (PhotoVerticalPanMode, CGSize) -> Void
    let onVerticalPanEnded: (PhotoVerticalPanMode, CGSize, CGPoint) -> Void

    @State private var image: UIImage?
    @State private var imageSource: PreviewImageSource = .thumbnail
    @State private var didAttemptUpgrade = false
    @State private var isLoadingPreview = true

    @State private var videoPlayer: AVPlayer?
    @State private var isBufferingVideo = false
    @State private var videoBufferProgress: Double = 0
    @State private var videoLoadTask: Task<Void, Never>?

    private var isVideo: Bool {
        item.mediaType?.isVideo == true
    }

    var body: some View {
        let displayImage = image
            ?? albumService.cachedThumbnailImage(for: item, category: 0)
            ?? albumService.cachedThumbnailImage(for: item, category: 1)

        ZStack {
            Color.clear

            if let videoPlayer {
                VideoPlayer(player: videoPlayer)
                    .padding(.top, 64)
                    .padding(.bottom, 92)
                    .scaleEffect(dragScale, anchor: .center)
                    .offset(dragOffset)
                    .accessibilityLabel(item.fileName ?? "视频播放")
            } else if let displayImage {
                ZoomablePhotoView(
                    image: displayImage,
                    isInfoPresented: isInfoPresented,
                    onSingleTap: onSingleTap,
                    onVerticalPanChanged: onVerticalPanChanged,
                    onVerticalPanEnded: onVerticalPanEnded
                )
                .ignoresSafeArea()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scaleEffect(dragScale, anchor: .center)
                .offset(dragOffset)
                .accessibilityLabel(item.fileName ?? (isVideo ? "视频封面" : "照片预览"))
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

            if isVideo,
               videoPlayer == nil,
               !isInfoPresented,
               !isDraggingToDismiss,
               !isClosing {
                videoPlayOverlay
                    .offset(dragOffset)
            }
        }
        .task(id: isActive) {
            if !isActive {
                stopVideoPlayback(cancelBuffering: true)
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
        .onChange(of: isClosing) { _, closing in
            if closing {
                stopVideoPlayback(cancelBuffering: true)
            }
        }
        .onChange(of: isLivePhotoEditorPresented) { _, presented in
            if presented {
                stopVideoPlayback(cancelBuffering: true)
            }
        }
        .onDisappear {
            stopVideoPlayback(cancelBuffering: true)
        }
    }

    @ViewBuilder
    private var videoPlayOverlay: some View {
        if isBufferingVideo {
            VStack(spacing: 12) {
                ProgressView(value: videoBufferProgress)
                    .progressViewStyle(.circular)
                    .tint(.white)
                    .scaleEffect(1.2)

                Text("正在缓冲视频 \(Int(videoBufferProgress * 100))%")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)

                Button("取消") {
                    stopVideoPlayback(cancelBuffering: true)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.white.opacity(0.18), in: Capsule())
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
            .liquidGlassClearCard()
        } else {
            VStack(spacing: 10) {
                Button {
                    startVideoPlayback()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.title.weight(.semibold))
                        .foregroundStyle(.white)
                        .offset(x: 2)
                        .frame(width: 68, height: 68)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .liquidGlassCircle(clear: true, interactive: true)
                .accessibilityLabel("播放视频")

                if let duration = item.durationText, !duration.isEmpty {
                    Text(duration)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .liquidGlassClearCapsule()
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func startVideoPlayback() {
        guard isVideo, !isBufferingVideo else {
            return
        }
        videoLoadTask?.cancel()

        if let cachedURL = albumService.cachedVideoPreviewURL(for: item) {
            presentVideoPlayer(url: cachedURL)
            return
        }

        isBufferingVideo = true
        videoBufferProgress = 0
        videoLoadTask = Task {
            do {
                let fileURL = try await albumService.prepareVideoPreviewURL(for: item) { progress in
                    videoBufferProgress = progress
                }
                guard !Task.isCancelled, isActive, !isClosing else {
                    isBufferingVideo = false
                    return
                }
                isBufferingVideo = false
                presentVideoPlayer(url: fileURL)
            } catch {
                isBufferingVideo = false
                if !CameraHTTPSClient.isCancellation(error) {
                    albumService.toast = ToastMessage(
                        kind: .failure,
                        text: "视频缓冲失败：\(error.localizedDescription)"
                    )
                }
            }
        }
    }

    private func presentVideoPlayer(url: URL) {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            // 音频会话配置失败不阻塞视频画面播放。
        }
        let player = AVPlayer(url: url)
        videoPlayer = player
        player.play()
    }

    private func stopVideoPlayback(cancelBuffering: Bool) {
        if cancelBuffering {
            videoLoadTask?.cancel()
            videoLoadTask = nil
            isBufferingVideo = false
        }
        if let player = videoPlayer {
            player.pause()
            player.replaceCurrentItem(with: nil)
            videoPlayer = nil
        }
    }

    private func loadBestPreviewIfNeeded() async {
        if let hdCached = albumService.cachedThumbnailImage(for: item, category: 0) {
            image = hdCached
            imageSource = .hdPreview
            isLoadingPreview = false
            onImageChanged(hdCached)
            onSourceChanged(.hdPreview)
            didAttemptUpgrade = true
            return
        }
        if let thumb = albumService.cachedThumbnailImage(for: item, category: 1) {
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

        let result = await albumService.loadPreviewImage(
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
        if let original = await albumService.loadOriginalPreviewImage(for: item) {
            withAnimation(.easeOut(duration: 0.2)) {
                image = original
                imageSource = .original
            }
            onImageChanged(original)
            onSourceChanged(.original)
        } else {
            albumService.toast = ToastMessage(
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

/// 通用双指缩放、双击放大与未放大状态双向纵向拖拽容器：
/// - 未放大时关闭 `UIScrollView` 单指滚动，横向滑动直接交给外层 `TabView(.page)`；
/// - 内置 `UIPanGestureRecognizer` 仅在未放大且明显纵向滑动时接管手势，并在手势开始时锁定意图
///   （向下关闭照片 / 向上呼出信息面板 / 展开状态下向下收起信息面板），全程在屏幕坐标系读取位移与速度。
struct ZoomablePhotoView: UIViewRepresentable {
    let image: UIImage
    var isInfoPresented: Bool = false
    var onSingleTap: (() -> Void)?
    var onVerticalPanChanged: ((PhotoVerticalPanMode, CGSize) -> Void)?
    var onVerticalPanEnded: ((PhotoVerticalPanMode, CGSize, CGPoint) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            isInfoPresented: isInfoPresented,
            onSingleTap: onSingleTap,
            onVerticalPanChanged: onVerticalPanChanged,
            onVerticalPanEnded: onVerticalPanEnded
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
        scrollView.automaticallyAdjustsScrollIndicatorInsets = false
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

        let verticalPan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleVerticalPan(_:))
        )
        verticalPan.maximumNumberOfTouches = 1
        verticalPan.delegate = context.coordinator
        context.coordinator.verticalPanGesture = verticalPan

        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(singleTap)
        scrollView.addGestureRecognizer(verticalPan)

        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        context.coordinator.isInfoPresented = isInfoPresented
        context.coordinator.onSingleTap = onSingleTap
        context.coordinator.onVerticalPanChanged = onVerticalPanChanged
        context.coordinator.onVerticalPanEnded = onVerticalPanEnded
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            scrollView.setZoomScale(1, animated: false)
            scrollView.isScrollEnabled = false
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?
        weak var verticalPanGesture: UIPanGestureRecognizer?
        var isInfoPresented: Bool
        var activePanMode: PhotoVerticalPanMode?
        var onSingleTap: (() -> Void)?
        var onVerticalPanChanged: ((PhotoVerticalPanMode, CGSize) -> Void)?
        var onVerticalPanEnded: ((PhotoVerticalPanMode, CGSize, CGPoint) -> Void)?

        init(
            isInfoPresented: Bool,
            onSingleTap: (() -> Void)?,
            onVerticalPanChanged: ((PhotoVerticalPanMode, CGSize) -> Void)?,
            onVerticalPanEnded: ((PhotoVerticalPanMode, CGSize, CGPoint) -> Void)?
        ) {
            self.isInfoPresented = isInfoPresented
            self.onSingleTap = onSingleTap
            self.onVerticalPanChanged = onVerticalPanChanged
            self.onVerticalPanEnded = onVerticalPanEnded
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            scrollView.isScrollEnabled = scrollView.zoomScale > 1.01
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === verticalPanGesture,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let scrollView else {
                return true
            }
            // 放大查看细节时不拦截纵向拖拽，交回 UIScrollView 平移。
            guard scrollView.zoomScale <= 1.01 else {
                return false
            }
            let referenceView = scrollView.window ?? scrollView
            let velocity = pan.velocity(in: referenceView)
            // 横向滑动直接放行给 TabView(.page) 切图。
            guard abs(velocity.y) > abs(velocity.x) * 1.15 else {
                return false
            }
            if isInfoPresented {
                // 信息面板展开时，仅接管向下拖拽以收起信息面板。
                return velocity.y > 0
            }
            return velocity.y != 0
        }

        @objc func handleVerticalPan(_ gesture: UIPanGestureRecognizer) {
            guard let scrollView else {
                return
            }
            let referenceView = scrollView.window ?? scrollView
            let rawTranslation = gesture.translation(in: referenceView)
            let translation = CGSize(width: rawTranslation.x, height: rawTranslation.y)

            switch gesture.state {
            case .began:
                let velocity = gesture.velocity(in: referenceView)
                let mode: PhotoVerticalPanMode
                if isInfoPresented {
                    mode = .closeInfo
                } else if velocity.y < 0 {
                    mode = .openInfo
                } else {
                    mode = .dismissPhoto
                }
                activePanMode = mode
                onVerticalPanChanged?(mode, translation)
            case .changed:
                guard let mode = activePanMode else {
                    return
                }
                onVerticalPanChanged?(mode, translation)
            case .ended:
                guard let mode = activePanMode else {
                    return
                }
                activePanMode = nil
                let velocity = gesture.velocity(in: referenceView)
                onVerticalPanEnded?(mode, translation, velocity)
            case .cancelled, .failed:
                guard let mode = activePanMode else {
                    return
                }
                activePanMode = nil
                onVerticalPanEnded?(mode, .zero, .zero)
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
            if isInfoPresented {
                onSingleTap?()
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
