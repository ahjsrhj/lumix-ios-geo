import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import SwiftUI
import UIKit
import os

/// 相机实时监看视频帧接收端协议（高频帧直写画布，不经由 SwiftUI `@Published` 扩散）。
@MainActor
protocol LiveViewFrameSink: AnyObject {
    func enqueue(_ frame: LiveViewFrame)
    func reset(for streamID: UUID)
}

/// 基于 `CALayer.contents` 的高频帧渲染接收端。
///
/// 关键设计：
/// 1. 后台串行 `.userInteractive` 队列使用 `ImageIO` 急切解码 JPEG，避免主线程惰性解码卡顿；
/// 2. 后台解码与主线程投递均采用单槽合并（最新帧直接覆盖旧槽），杜绝内存积压与延迟雪崩；
/// 3. 解码前后及主线程落盘前严格校验 `streamID`，切换或停流后晚到的旧帧直接丢弃；
/// 4. 写 `CALayer.contents` 与旋转变换全量包在禁用隐式动画的 `CATransaction` 中，不触碰 SwiftUI 状态。
@MainActor
final class CALayerLiveViewFrameSink: LiveViewFrameSink {
    private struct DecodedFrame: @unchecked Sendable {
        let streamID: UUID
        let image: CGImage
        let orientation: LiveViewFrameOrientation
    }

    private struct PipelineState: Sendable {
        var activeStreamID: UUID?
        var pendingDecodeFrame: LiveViewFrame?
        var isDecoding = false
        var pendingRenderFrame: DecodedFrame?
        var isMainDrainScheduled = false
    }

    /// 供 `LiveViewCanvasHostView` 挂载的长寿命渲染图层。
    let displayLayer: CALayer

    private let decodeQueue = DispatchQueue(
        label: "com.lumixgeo.liveview.frame-decode",
        qos: .userInteractive
    )
    private let pipelineLock = OSAllocatedUnfairLock(initialState: PipelineState())

    private var containerBounds: CGRect = .zero
    private var currentOrientation: LiveViewFrameOrientation = .up
    /// 最近一帧原始像素尺寸（仅主线程随渲染更新，供点击画面触摸对焦换算 `.resizeAspect` 实际成像区域）。
    private var currentImagePixelSize: CGSize = .zero

    init() {
        let layer = CALayer()
        layer.contentsGravity = .resizeAspect
        layer.masksToBounds = true
        self.displayLayer = layer
    }

    // MARK: - LiveViewFrameSink

    func enqueue(_ frame: LiveViewFrame) {
        let shouldStartDecode = pipelineLock.withLock { state -> Bool in
            if let activeStreamID = state.activeStreamID {
                guard frame.streamID == activeStreamID else {
                    return false
                }
            } else {
                state.activeStreamID = frame.streamID
            }

            // 后台解码器正忙时直接覆盖待解码单槽，避免积压过期帧。
            state.pendingDecodeFrame = frame
            if state.isDecoding {
                return false
            }
            state.isDecoding = true
            return true
        }

        if shouldStartDecode {
            decodeQueue.async { [weak self] in
                self?.drainDecodeLoop()
            }
        }
    }

    func reset(for streamID: UUID) {
        pipelineLock.withLock { state in
            state.activeStreamID = streamID
            state.pendingDecodeFrame = nil
            state.pendingRenderFrame = nil
        }
        clearRenderedFrame()
    }

    /// 宿主画布卸载或切换接收端时清空 `displayLayer.contents` 与待渲染单槽，
    /// 避免长寿命图层在无宿主展示期间长期持有最后一帧 `CGImage` 位图内存。
    func clearDisplayedContents() {
        pipelineLock.withLock { state in
            state.pendingDecodeFrame = nil
            state.pendingRenderFrame = nil
        }
        clearRenderedFrame()
    }

    // MARK: - 宿主视图布局同步

    func updateContainerBounds(_ bounds: CGRect, displayScale: CGFloat) {
        containerBounds = bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.contentsScale = max(displayScale, 1.0)
        displayLayer.contentsGravity = .resizeAspect
        applyDisplayLayerGeometry(for: currentOrientation)
        CATransaction.commit()
    }

    // MARK: - 后台串行急切解码（decodeQueue）

    private nonisolated func drainDecodeLoop() {
        while true {
            let nextFrame: LiveViewFrame? = pipelineLock.withLock { state in
                guard let frame = state.pendingDecodeFrame else {
                    state.isDecoding = false
                    return nil
                }
                state.pendingDecodeFrame = nil

                if let activeStreamID = state.activeStreamID, frame.streamID != activeStreamID {
                    state.isDecoding = false
                    return nil
                }
                return frame
            }

            guard let frame = nextFrame else {
                return
            }

            // 使用 autoreleasepool 及时回收高频帧解码产生的临时 ImageIO 对象。
            let decodedImage: CGImage? = autoreleasepool {
                Self.decodeEagerJPEG(frame.jpegData)
            }

            guard let image = decodedImage else {
                continue
            }

            let decoded = DecodedFrame(
                streamID: frame.streamID,
                image: image,
                orientation: frame.orientation
            )

            let shouldScheduleMainDrain = pipelineLock.withLock { state -> Bool in
                // 解码耗时期间若已 reset 切换流，立即丢弃过期解码帧。
                if let activeStreamID = state.activeStreamID, decoded.streamID != activeStreamID {
                    return false
                }

                // 主线程渲染单槽合并：至多保留一个待排队的 drain。
                state.pendingRenderFrame = decoded
                if state.isMainDrainScheduled {
                    return false
                }
                state.isMainDrainScheduled = true
                return true
            }

            if shouldScheduleMainDrain {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.drainMainRenderSlot()
                    }
                }
            }
        }
    }

    private nonisolated static func decodeEagerJPEG(_ data: Data) -> CGImage? {
        guard !data.isEmpty else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: true
        ]
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }

    // MARK: - 主线程无隐式动画写入 CALayer

    private func drainMainRenderSlot() {
        let decoded: DecodedFrame? = pipelineLock.withLock { state in
            state.isMainDrainScheduled = false
            guard let frame = state.pendingRenderFrame else {
                return nil
            }
            state.pendingRenderFrame = nil

            if let activeStreamID = state.activeStreamID, frame.streamID != activeStreamID {
                return nil
            }
            return frame
        }

        guard let decoded else { return }
        applyDecodedFrame(decoded)
    }

    /// 将容器内点击坐标映射为实际画面（扣除 `.resizeAspect` 黑边）内的归一化坐标（`0...1`）及落点视图坐标。
    func touchAFMapping(
        for viewPoint: CGPoint,
        in containerSize: CGSize
    ) -> (normalized: CGPoint, clampedViewPoint: CGPoint)? {
        guard containerSize.width > 1, containerSize.height > 1 else {
            return nil
        }

        let imageRect: CGRect
        if currentImagePixelSize.width > 0, currentImagePixelSize.height > 0 {
            let displayedSize: CGSize
            switch currentOrientation {
            case .up, .down:
                displayedSize = currentImagePixelSize
            case .right, .left:
                displayedSize = CGSize(
                    width: currentImagePixelSize.height,
                    height: currentImagePixelSize.width
                )
            }
            let imageAspect = displayedSize.width / displayedSize.height
            let containerAspect = containerSize.width / containerSize.height
            if imageAspect > containerAspect {
                let fittedHeight = containerSize.width / imageAspect
                let y = (containerSize.height - fittedHeight) / 2
                imageRect = CGRect(x: 0, y: y, width: containerSize.width, height: fittedHeight)
            } else {
                let fittedWidth = containerSize.height * imageAspect
                let x = (containerSize.width - fittedWidth) / 2
                imageRect = CGRect(x: x, y: 0, width: fittedWidth, height: containerSize.height)
            }
        } else {
            imageRect = CGRect(origin: .zero, size: containerSize)
        }

        guard imageRect.width > 1, imageRect.height > 1 else {
            return nil
        }

        let clampedX = min(max(viewPoint.x, imageRect.minX), imageRect.maxX)
        let clampedY = min(max(viewPoint.y, imageRect.minY), imageRect.maxY)
        let normalizedX = (clampedX - imageRect.minX) / imageRect.width
        let normalizedY = (clampedY - imageRect.minY) / imageRect.height
        return (
            normalized: CGPoint(x: normalizedX, y: normalizedY),
            clampedViewPoint: CGPoint(x: clampedX, y: clampedY)
        )
    }

    private func applyDecodedFrame(_ frame: DecodedFrame) {
        currentOrientation = frame.orientation
        currentImagePixelSize = CGSize(width: frame.image.width, height: frame.image.height)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.contentsGravity = .resizeAspect
        displayLayer.contents = frame.image
        applyDisplayLayerGeometry(for: frame.orientation)
        CATransaction.commit()
    }

    private func clearRenderedFrame() {
        currentOrientation = .up
        currentImagePixelSize = .zero

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.contents = nil
        displayLayer.contentsGravity = .resizeAspect
        applyDisplayLayerGeometry(for: .up)
        CATransaction.commit()
    }

    /// 按旋转角同步 `bounds`、`position` 与 `affineTransform`。
    ///
    /// 当 `CALayer` 存在非单位变换时不能直接写 `frame`（CoreAnimation 未定义行为），
    /// 且 90° / 270° 旋转需交换局部宽高才能在宿主容器内正确 `.resizeAspect` 不裁边。
    private func applyDisplayLayerGeometry(for orientation: LiveViewFrameOrientation) {
        let targetSize: CGSize
        switch orientation {
        case .up, .down:
            targetSize = containerBounds.size
        case .right, .left:
            targetSize = CGSize(width: containerBounds.height, height: containerBounds.width)
        }

        displayLayer.bounds = CGRect(origin: .zero, size: targetSize)
        displayLayer.position = CGPoint(x: containerBounds.midX, y: containerBounds.midY)
        displayLayer.setAffineTransform(Self.affineTransform(for: orientation))
    }

    private static func affineTransform(for orientation: LiveViewFrameOrientation) -> CGAffineTransform {
        switch orientation {
        case .up:
            return .identity
        case .right:
            return CGAffineTransform(rotationAngle: .pi / 2)
        case .down:
            return CGAffineTransform(rotationAngle: .pi)
        case .left:
            return CGAffineTransform(rotationAngle: -.pi / 2)
        }
    }
}

/// 承载长寿命实时监看 `CALayer` 的自定义 UIKit 宿主视图。
final class LiveViewCanvasHostView: UIView {
    private(set) var sink: CALayerLiveViewFrameSink

    init(sink: CALayerLiveViewFrameSink) {
        self.sink = sink
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true
        isUserInteractionEnabled = false

        mountDisplayLayer()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if sink.displayLayer.superlayer === layer {
            sink.updateContainerBounds(bounds, displayScale: traitCollection.displayScale)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil && sink.displayLayer.superlayer === layer {
            sink.updateContainerBounds(bounds, displayScale: traitCollection.displayScale)
        }
    }

    func replaceSink(_ newSink: CALayerLiveViewFrameSink) {
        guard sink !== newSink else { return }
        detachLayerIfOwned()
        sink = newSink
        mountDisplayLayer()
    }

    func detachLayerIfOwned() {
        if sink.displayLayer.superlayer === layer {
            // 仅在仍归属当前宿主图层时清空位图并卸载，防止误清已迁移到新宿主视图的帧画面。
            sink.clearDisplayedContents()
            sink.displayLayer.removeFromSuperlayer()
        }
    }

    private func mountDisplayLayer() {
        layer.addSublayer(sink.displayLayer)
        sink.updateContainerBounds(bounds, displayScale: traitCollection.displayScale)
    }
}

/// 实时监看画布 SwiftUI 桥接视图：挂载长寿命 `CALayer`，仅在 `sink` 实例变更时重新挂载。
struct LiveViewCanvasView: UIViewRepresentable {
    let sink: CALayerLiveViewFrameSink

    func makeUIView(context: Context) -> LiveViewCanvasHostView {
        LiveViewCanvasHostView(sink: sink)
    }

    func updateUIView(_ uiView: LiveViewCanvasHostView, context: Context) {
        // 相同 sink 实例保持零开销空操作；视频帧由 CALayerLiveViewFrameSink 直写 CALayer.contents。
        guard !(uiView.sink === sink) else { return }
        uiView.replaceSink(sink)
    }

    static func dismantleUIView(_ uiView: LiveViewCanvasHostView, coordinator: ()) {
        uiView.detachLayerIfOwned()
    }
}
