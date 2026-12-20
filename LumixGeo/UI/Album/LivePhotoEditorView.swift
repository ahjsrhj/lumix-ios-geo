import AVFoundation
import Combine
import LinkPresentation
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 视频转实况照片编辑页（参考 iOS 相册视频 / 实况编辑体验）：
/// - 全屏暗黑工作台，画面居中无遮挡展示，无需上下滚动；
/// - 底部缩略图时间轴支持拖动首尾黄色手柄裁剪（最长 3 秒），拖拽过程中画面实时定位；
/// - 点击或拖动选中片段中间即可直接定位实况照片封面帧（主要照片）；
/// - 超过 12 秒的长视频自动附带全片定位条，避免 3 秒窗口过窄难以操作；
/// - 可选择是否静音，静音时配对视频不写入音频轨；
/// - 生成后无缝切换为全尺寸系统 `PHLivePhotoView` 预览，支持保存与系统分享。
struct LivePhotoEditorView: View {
    @Environment(\.dismiss) private var dismiss

    let albumService: CameraAlbumService
    let item: CameraGalleryItem

    @StateObject private var playback = LivePhotoPlaybackController()

    @State private var sourceLoadAttempt = 0
    @State private var isLoadingSource = true
    @State private var sourceLoadProgress: Double = 0
    @State private var sourceError: String?
    @State private var sourceURL: URL?
    @State private var sourceInfo: LivePhotoVideoInfo?
    @State private var selection: LivePhotoSelection?
    @State private var isAudioMuted = false

    /// 长视频窗口视图起点与时间轴缩略图帧缓存。
    @State private var viewportStart: TimeInterval = 0
    @State private var filmstripFrames: [UIImage?] = Array(
        repeating: nil,
        count: LivePhotoEditorLayout.filmstripTileCount
    )
    @State private var filmstripReloadToken = 0
    @State private var filmstripTask: Task<Void, Never>?

    @State private var activeScrubMode: FilmstripScrubMode?
    @State private var activeScrubTime: TimeInterval?

    @State private var composer: LivePhotoComposer?
    @State private var generationTask: Task<Void, Never>?
    @State private var prepared: PreparedLivePhoto?
    @State private var livePhoto: PHLivePhoto?
    @State private var isPreviewingResult = false
    @State private var isGenerating = false
    @State private var isPreparingLivePhoto = false
    @State private var generationProgress: Double = 0
    @State private var generationStatus = ""
    @State private var generationError: String?

    @State private var isSaving = false
    @State private var didSave = false
    @State private var saveFeedbackMessage: String?
    @State private var saveFeedbackTask: Task<Void, Never>?
    @State private var sharePresenterAnchor = LivePhotoSharePresenterAnchor()

    private var isBusy: Bool {
        isGenerating || isPreparingLivePhoto || isSaving
    }

    private var canGenerate: Bool {
        sourceURL != nil
            && selection?.isUsable == true
            && !isBusy
    }

    private var needsOverviewLocator: Bool {
        (sourceInfo?.duration ?? 0) > LivePhotoEditorLayout.maxFullFitDuration
    }

    private var viewportDuration: TimeInterval {
        guard let duration = sourceInfo?.duration, duration > 0 else {
            return LivePhotoSelection.maximumDuration
        }
        return duration <= LivePhotoEditorLayout.maxFullFitDuration
            ? duration
            : LivePhotoEditorLayout.longVideoViewportSpan
    }

    private var viewportRange: ClosedRange<TimeInterval> {
        let total = max(sourceInfo?.duration ?? 0, 0.001)
        let span = min(total, max(0.001, viewportDuration))
        let clampedStart = min(max(0, viewportStart), max(0, total - span))
        return clampedStart...(clampedStart + span)
    }

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            VStack(spacing: 0) {
                header

                stage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomDock
            }
        }
        .preferredColorScheme(.dark)
        .task {
            LivePhotoComposer.cleanupOrphanedDirectories()
        }
        .task(id: sourceLoadAttempt) {
            await loadSourceVideo()
        }
        .onChange(of: filmstripReloadToken) { _, _ in
            reloadFilmstripThumbnails()
        }
        // 使用 UIKit 原生直出 UIActivityViewController，避免 SwiftUI .sheet 嵌套在
        // .fullScreenCover 之上时，分享/保存完成后的双重 dismiss 误关整个实况编辑页。
        .background {
            LivePhotoSharePresenterBridge(anchor: sharePresenterAnchor)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        .interactiveDismissDisabled(isGenerating || isSaving)
        .onDisappear {
            saveFeedbackTask?.cancel()
            saveFeedbackTask = nil
            filmstripTask?.cancel()
            filmstripTask = nil

            let task = generationTask
            task?.cancel()
            generationTask = nil

            let composerToCleanup = composer
            composer = nil
            playback.teardown()

            // 导出 / PHLivePhoto 读取可能仍在后台持有这些临时文件。
            // 先等生成任务真正退出，再删目录，避免 AVFoundation 读到
            // 半删除文件时抛出底层异常。
            Task {
                _ = await task?.result
                composerToCleanup?.cleanup()
            }
        }
    }

    // MARK: - Top Header

    private var header: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .liquidGlassCircle(clear: true, interactive: !isGenerating && !isSaving)
            .disabled(isGenerating || isSaving)
            .accessibilityLabel("关闭视频转实况")

            Spacer(minLength: 8)

            headerCenterBadge

            Spacer(minLength: 8)

            headerTrailingControl
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var headerCenterBadge: some View {
        if let prepared, isPreviewingResult {
            HStack(spacing: 6) {
                Image(systemName: "livephoto")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(LivePhotoEditorLayout.trimYellow)
                Text("实况照片")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                Text("·")
                    .foregroundStyle(.white.opacity(0.42))
                Text(formatDuration(prepared.duration))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.84))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .liquidGlassClearCapsule()
            .allowsHitTesting(false)
        } else if let selection {
            HStack(spacing: 6) {
                Image(systemName: "livephoto")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(LivePhotoEditorLayout.trimYellow)
                Text("实况")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                Text("·")
                    .foregroundStyle(.white.opacity(0.42))
                Text("\(formatDuration(selection.duration))")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(
                        selection.duration >= LivePhotoSelection.maximumDuration - 0.02
                            ? LivePhotoEditorLayout.trimYellow
                            : .white.opacity(0.88)
                    )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .liquidGlassClearCapsule()
            .allowsHitTesting(false)
        } else {
            Text("视频转实况")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
        }
    }

    @ViewBuilder
    private var headerTrailingControl: some View {
        if prepared != nil {
            Button {
                withAnimation(.easeInOut(duration: 0.22)) {
                    isPreviewingResult.toggle()
                }
                if !isPreviewingResult, let selection {
                    playback.scrub(to: selection.cover, exact: true)
                }
            } label: {
                Text(isPreviewingResult ? "调整" : "预览")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 38)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .liquidGlassClearCapsule(interactive: !isBusy)
            .disabled(isBusy)
            .accessibilityLabel(isPreviewingResult ? "返回调整实况片段" : "查看已生成实况预览")
        } else {
            // 保持顶栏左右对称，避免标题胶囊偏移
            Color.clear
                .frame(width: 40, height: 40)
                .accessibilityHidden(true)
        }
    }

    // MARK: - Main Preview Stage

    @ViewBuilder
    private var stage: some View {
        ZStack {
            if isLoadingSource {
                loadingStage
            } else if let sourceError {
                sourceErrorStage(sourceError)
            } else if let prepared, isPreviewingResult {
                resultStage(prepared)
            } else if let sourceInfo,
                      let selection,
                      sourceURL != nil {
                editorPreviewStage(info: sourceInfo, selection: selection)
            }
        }
        .overlay(alignment: .bottom) {
            if let generationError {
                floatingErrorBanner(generationError)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let saveFeedbackMessage {
                floatingSuccessBanner(saveFeedbackMessage)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: generationError)
        .animation(.easeInOut(duration: 0.2), value: saveFeedbackMessage)
    }

    private var loadingStage: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
                .tint(.white)

            Text("正在准备视频")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.white)

            Text("优先复用预览缓存；没有缓存时会从相机缓冲完整视频。")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.58))
                .multilineTextAlignment(.center)

            if sourceLoadProgress > 0 {
                ProgressView(value: min(max(sourceLoadProgress, 0), 1))
                    .tint(LivePhotoEditorLayout.trimYellow)
                Text("\(Int(sourceLoadProgress * 100))%")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.72))
            }
        }
        .frame(maxWidth: 320)
        .padding(.horizontal, 24)
        .padding(.vertical, 28)
        .liquidGlassCard()
        .padding(.horizontal, 24)
    }

    private func sourceErrorStage(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "video.slash.fill")
                .font(.largeTitle)
                .foregroundStyle(.orange)

            Text("视频准备失败")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.white)

            Text(message)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.64))
                .multilineTextAlignment(.center)

            Button {
                sourceLoadAttempt &+= 1
            } label: {
                Label("重试", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .frame(minHeight: 44)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .liquidGlassCapsule(tint: .accentColor, interactive: true)
        }
        .frame(maxWidth: 320)
        .padding(.horizontal, 24)
        .padding(.vertical, 28)
        .liquidGlassCard()
        .padding(.horizontal, 24)
    }

    private func editorPreviewStage(
        info: LivePhotoVideoInfo,
        selection: LivePhotoSelection
    ) -> some View {
        let isShowingCoverFrame = !playback.isPlaying
            && activeScrubMode != .leftHandle
            && activeScrubMode != .rightHandle
            && abs(playback.currentTime - selection.cover) <= 0.04

        return ZStack {
            LivePhotoPlayerLayerView(player: playback.player)
                .aspectRatio(max(0.4, info.aspectRatio), contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture {
                    guard !isBusy else {
                        return
                    }
                    playback.toggle()
                }
                .overlay(alignment: .topLeading) {
                    if isShowingCoverFrame && !isGenerating {
                        HStack(spacing: 5) {
                            Image(systemName: "photo.fill")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(LivePhotoEditorLayout.trimYellow)
                            Text("封面帧")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.58), in: Capsule())
                        .overlay {
                            Capsule()
                                .stroke(.white.opacity(0.18), lineWidth: 0.5)
                        }
                        .padding(10)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.16), value: isShowingCoverFrame)

            if isGenerating {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()

                VStack(spacing: 12) {
                    ProgressView(value: min(max(generationProgress, 0), 1))
                        .tint(LivePhotoEditorLayout.trimYellow)
                        .frame(width: 190)

                    HStack(spacing: 8) {
                        Text(generationStatus)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("\(Int(generationProgress * 100))%")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .liquidGlassClearCard()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func resultStage(_ prepared: PreparedLivePhoto) -> some View {
        VStack(spacing: 10) {
            ZStack {
                if let livePhoto {
                    LivePhotoPreviewView(livePhoto: livePhoto)
                } else if let image = UIImage(contentsOfFile: prepared.imageURL.path) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()

                    VStack(spacing: 8) {
                        ProgressView()
                            .tint(.white)
                        Text(isPreparingLivePhoto ? "正在准备实况预览…" : "实况预览暂不可用")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.84))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .liquidGlassClearCard()
                }
            }
            .aspectRatio(max(0.4, sourceInfo?.aspectRatio ?? 1), contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(alignment: .topLeading) {
                HStack(spacing: 5) {
                    Image(systemName: "livephoto")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(LivePhotoEditorLayout.trimYellow)
                    Text("LIVE")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(.black.opacity(0.55), in: Capsule())
                .overlay {
                    Capsule()
                        .stroke(.white.opacity(0.18), lineWidth: 0.5)
                }
                .padding(10)
                .allowsHitTesting(false)
            }

            HStack(spacing: 6) {
                Image(systemName: "hand.tap")
                Text("轻点或长按画面播放实况效果")
            }
            .font(.caption)
            .foregroundStyle(.white.opacity(0.52))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func floatingErrorBanner(_ message: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                generationError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white.opacity(0.65))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭错误提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            Color(red: 0.16, green: 0.10, blue: 0.04).opacity(0.94),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.orange.opacity(0.38), lineWidth: 0.75)
        }
    }

    private func floatingSuccessBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(message)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            Color(red: 0.05, green: 0.16, blue: 0.09).opacity(0.94),
            in: Capsule()
        )
        .overlay {
            Capsule()
                .stroke(.green.opacity(0.38), lineWidth: 0.75)
        }
        .allowsHitTesting(false)
    }

    // MARK: - Bottom Editor Dock

    private var bottomDock: some View {
        VStack(spacing: 12) {
            if !isLoadingSource,
               sourceError == nil,
               let sourceInfo,
               let selection,
               sourceURL != nil,
               !isPreviewingResult {
                editorTimelineDock(info: sourceInfo, selection: selection)
                    .disabled(isBusy)
                    .opacity(isBusy ? 0.52 : 1)
            }

            if !isLoadingSource,
               sourceError == nil,
               sourceInfo != nil,
               selection != nil,
               sourceURL != nil {
                audioOptionBar
                    .disabled(isBusy)
                    .opacity(isBusy ? 0.52 : 1)
            }

            primaryActionBar
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(
            Color(white: 0.06).opacity(0.94)
                .ignoresSafeArea(edges: .bottom)
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(.white.opacity(0.08))
                .frame(height: 0.5)
        }
    }

    private func editorTimelineDock(
        info: LivePhotoVideoInfo,
        selection: LivePhotoSelection
    ) -> some View {
        let isPausedOffCover = !playback.isPlaying
            && activeScrubMode == nil
            && playback.currentTime >= selection.start - 0.02
            && playback.currentTime <= selection.end + 0.02
            && abs(playback.currentTime - selection.cover) > 0.05

        return VStack(spacing: 10) {
            // 播放控制与状态栏（对齐 iOS 相册视频编辑工具行）
            HStack(spacing: 10) {
                Button {
                    playback.toggle()
                } label: {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .offset(x: playback.isPlaying ? 0 : 1)
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .liquidGlassCircle(clear: true, interactive: !isBusy)
                .accessibilityLabel(playback.isPlaying ? "暂停片段预览" : "播放片段预览")

                VStack(alignment: .leading, spacing: 2) {
                    Text(timecode(activeScrubTime ?? playback.currentTime))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                    Text("\(timecode(selection.start)) – \(timecode(selection.end))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.48))
                }

                Spacer(minLength: 6)

                if isPausedOffCover {
                    Button {
                        setCurrentFrameAsCover()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "photo.badge.checkmark")
                                .font(.caption.weight(.semibold))
                            Text("设为封面")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.black)
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .background(LivePhotoEditorLayout.trimYellow, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    .accessibilityLabel("将当前暂停画面设为实况封面帧")
                } else {
                    Button {
                        jumpToCoverFrame()
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(LivePhotoEditorLayout.trimYellow)
                                .frame(width: 6, height: 6)
                            Text("封面 \(timecode(selection.cover))")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(.white.opacity(0.86))
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(.white.opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("定位到当前封面帧")
                }
            }
            .opacity(activeScrubMode == nil ? 1 : 0)
            .allowsHitTesting(activeScrubMode == nil)
            .animation(.easeOut(duration: 0.14), value: activeScrubMode != nil)
            .animation(.easeOut(duration: 0.16), value: isPausedOffCover)

            // 核心缩略图时间轴裁切与选帧条
            LivePhotoFilmstripTrimmer(
                selection: selection,
                viewportRange: viewportRange,
                frames: filmstripFrames,
                currentTime: playback.currentTime,
                isPlaying: playback.isPlaying,
                onScrubBegin: { mode in
                    playback.pause()
                    activeScrubMode = mode
                    switch mode {
                    case .leftHandle, .rightHandle:
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    case .coverFrame, .moveWindow, .overview:
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                },
                onScrubChange: { updated, scrubTime, mode in
                    activeScrubMode = mode
                    activeScrubTime = scrubTime
                    applySelectionFromScrub(updated, scrubTime: scrubTime, exact: false)
                },
                onScrubEnd: { finalTime in
                    activeScrubMode = nil
                    activeScrubTime = nil
                    playback.scrub(to: finalTime, exact: true)
                }
            )
            // 横向抵消底部容器 16pt 边距，让左右手柄外侧黑边也纳入命中区，
            // 避免屏幕边缘单手拖尾柄时落点偏外 2~3pt 就失手。
            .padding(.horizontal, -16)
            .zIndex(2)

            // 超过 12 秒的长视频：附带全片定位概览条，便于快速切到任意时段
            if needsOverviewLocator {
                LivePhotoOverviewLocator(
                    sourceDuration: info.duration,
                    viewportRange: viewportRange,
                    selection: selection,
                    onScrubBegin: {
                        playback.pause()
                        activeScrubMode = .overview
                        UISelectionFeedbackGenerator().selectionChanged()
                    },
                    onScrubChange: { targetCenter in
                        panLongVideo(toCenter: targetCenter, exact: false)
                    },
                    onScrubEnd: { finalCenter in
                        panLongVideo(toCenter: finalCenter, exact: true)
                        activeScrubMode = nil
                        activeScrubTime = nil
                        filmstripReloadToken &+= 1
                    }
                )
            }

            Text("拖动首尾裁剪（最长 3 秒）· 点击或拖动中间选择封面帧")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.42))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
    }

    private var audioOptionBar: some View {
        HStack(spacing: 12) {
            Image(systemName: isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isAudioMuted ? LivePhotoEditorLayout.trimYellow : .white)
                .frame(width: 34, height: 34)
                .background(
                    isAudioMuted
                        ? LivePhotoEditorLayout.trimYellow.opacity(0.16)
                        : Color.white.opacity(0.08),
                    in: Circle()
                )

            VStack(alignment: .leading, spacing: 2) {
                Text("静音")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(isAudioMuted ? "导出时不包含音频" : "导出时保留源视频音频")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.52))
            }

            Spacer(minLength: 8)

            Toggle(
                "静音",
                isOn: Binding(
                    get: { isAudioMuted },
                    set: { setAudioMuted($0) }
                )
            )
            .labelsHidden()
            .tint(LivePhotoEditorLayout.trimYellow)
            .accessibilityLabel("导出静音")
            .accessibilityHint("开启后导出的实况照片不包含音频轨")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            .white.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.white.opacity(0.08), lineWidth: 0.5)
        }
    }

    @ViewBuilder
    private var primaryActionBar: some View {
        if isGenerating {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text(generationStatus)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.86))
                Spacer(minLength: 8)
                Text("\(Int(generationProgress * 100))%")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(LivePhotoEditorLayout.trimYellow)
            }
            .frame(maxWidth: .infinity, minHeight: 50)
            .padding(.horizontal, 18)
            .background(.white.opacity(0.08), in: Capsule())
        } else if let prepared {
            HStack(spacing: 12) {
                Button {
                    saveToPhotoLibrary(prepared)
                } label: {
                    HStack(spacing: 7) {
                        if isSaving {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(
                                systemName: didSave
                                    ? "checkmark.circle.fill"
                                    : "square.and.arrow.down"
                            )
                        }
                        Text(didSave ? "已保存" : "保存到相册")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .liquidGlassCapsule(
                    tint: didSave ? .green : .blue,
                    interactive: !isSaving && !didSave
                )
                .disabled(isSaving || didSave)
                .accessibilityLabel(didSave ? "已保存到系统相册" : "保存实况照片到系统相册")

                Button {
                    guard let livePhoto else {
                        return
                    }
                    presentShareSheet(for: prepared, livePhoto: livePhoto)
                } label: {
                    HStack(spacing: 7) {
                        if isPreparingLivePhoto {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                        }
                        Text("分享")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .liquidGlassCapsule(
                    tint: .accentColor,
                    interactive: livePhoto != nil && !isPreparingLivePhoto
                )
                .disabled(livePhoto == nil || isPreparingLivePhoto)
                .accessibilityLabel("分享实况照片")
            }
        } else {
            Button {
                generateLivePhoto()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "livephoto")
                    Text("生成实况照片")
                }
                .font(.headline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 50)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .liquidGlassCapsule(
                tint: canGenerate ? .accentColor : nil,
                interactive: canGenerate
            )
            .disabled(!canGenerate)
            .accessibilityHint("使用当前起止位置与封面帧生成实况照片")
        }
    }

    // MARK: - Source Loading & Filmstrip

    private func loadSourceVideo() async {
        isLoadingSource = true
        sourceLoadProgress = 0
        sourceError = nil
        generationError = nil
        filmstripTask?.cancel()
        filmstripFrames = Array(repeating: nil, count: LivePhotoEditorLayout.filmstripTileCount)

        do {
            let url: URL
            if let cached = albumService.cachedVideoPreviewURL(for: item) {
                url = cached
                sourceLoadProgress = 1
            } else {
                url = try await albumService.prepareVideoPreviewURL(for: item) { progress in
                    sourceLoadProgress = progress
                }
            }
            guard !Task.isCancelled else {
                return
            }

            let info = try await LivePhotoComposer.videoInfo(for: url)
            guard !Task.isCancelled else {
                return
            }

            sourceURL = url
            sourceInfo = info
            viewportStart = 0
            let initialSelection = LivePhotoSelection(sourceDuration: info.duration)
            selection = initialSelection

            try? AVAudioSession.sharedInstance().setCategory(
                .playback,
                mode: .moviePlayback
            )
            try? AVAudioSession.sharedInstance().setActive(true)
            playback.configure(
                url: url,
                start: initialSelection.start,
                end: initialSelection.end
            )
            playback.setMuted(isAudioMuted)
            playback.playRange()
            isLoadingSource = false
            filmstripReloadToken &+= 1
        } catch {
            if CameraHTTPSClient.isCancellation(error) || Task.isCancelled {
                return
            }
            sourceError = error.localizedDescription
            isLoadingSource = false
        }
    }

    private func reloadFilmstripThumbnails() {
        guard let sourceURL, sourceInfo != nil else {
            return
        }
        filmstripTask?.cancel()
        let expectedToken = filmstripReloadToken
        let range = viewportRange
        let count = LivePhotoEditorLayout.filmstripTileCount
        filmstripFrames = Array(repeating: nil, count: count)

        filmstripTask = Task {
            await LivePhotoComposer.filmstripThumbnails(
                for: sourceURL,
                in: range,
                count: count,
                maxPixel: 180
            ) { index, image in
                guard expectedToken == filmstripReloadToken,
                      index < filmstripFrames.count else {
                    return
                }
                filmstripFrames[index] = image
            }
        }
    }

    // MARK: - Interactive Scrubbing & Selection

    private func applySelectionFromScrub(
        _ updated: LivePhotoSelection,
        scrubTime: TimeInterval,
        exact: Bool
    ) {
        guard !isBusy else {
            return
        }
        if selection != updated {
            selection = updated
            playback.updateRange(start: updated.start, end: updated.end, seekIfOutOfRange: false)
            discardGeneratedResultIfNeeded()
        }
        playback.scrub(to: scrubTime, exact: exact)
    }

    private func panLongVideo(toCenter targetCenter: TimeInterval, exact: Bool) {
        guard let info = sourceInfo,
              let current = selection,
              !isBusy else {
            return
        }
        let span = viewportDuration
        let maxViewportStart = max(0, info.duration - span)
        let clampedCenter = min(max(0, targetCenter), info.duration)
        viewportStart = min(max(0, clampedCenter - span / 2), maxViewportStart)

        let updated = current.movingWindow(centeredAt: clampedCenter)
        activeScrubTime = updated.cover
        applySelectionFromScrub(updated, scrubTime: updated.cover, exact: exact)
    }

    private func setCurrentFrameAsCover() {
        guard let current = selection, !isBusy else {
            return
        }
        let updated = current.updatingCover(playback.currentTime)
        UISelectionFeedbackGenerator().selectionChanged()
        applySelectionFromScrub(updated, scrubTime: updated.cover, exact: true)
    }

    private func jumpToCoverFrame() {
        guard let current = selection, !isBusy else {
            return
        }
        playback.pause()
        playback.scrub(to: current.cover, exact: true)
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func discardGeneratedResultIfNeeded() {
        guard prepared != nil || livePhoto != nil else {
            return
        }
        livePhoto = nil
        prepared = nil
        isPreviewingResult = false
        composer?.cleanup()
        composer = nil
        didSave = false
        saveFeedbackTask?.cancel()
        saveFeedbackTask = nil
        saveFeedbackMessage = nil
        generationError = nil
        generationProgress = 0
        generationStatus = ""
    }

    private func setAudioMuted(_ muted: Bool) {
        guard !isBusy, isAudioMuted != muted else {
            return
        }
        isAudioMuted = muted
        playback.setMuted(muted)
        discardGeneratedResultIfNeeded()
    }

    // MARK: - Generation & Save

    @MainActor
    private func generateLivePhoto() {
        guard let sourceURL, let selection else {
            return
        }
        let includeAudio = !isAudioMuted
        albumService.eventLog.log(
            "点击生成实况照片：片段 \(timecode(selection.start))–\(timecode(selection.end))，封面 \(timecode(selection.cover))，\(includeAudio ? "保留音频" : "静音")。",
            category: "实况"
        )

        generationTask?.cancel()
        composer?.cleanup()

        let newComposer = LivePhotoComposer()
        composer = newComposer
        prepared = nil
        livePhoto = nil
        isPreviewingResult = false
        generationError = nil
        didSave = false
        isGenerating = true
        isPreparingLivePhoto = false
        generationProgress = 0.01
        generationStatus = "正在裁剪视频片段…"
        playback.pause()

        let snapshot = selection
        generationTask = Task { @MainActor in
            do {
                let result = try await newComposer.prepare(
                    sourceURL: sourceURL,
                    selection: snapshot,
                    includeAudio: includeAudio
                ) { progress in
                    Task { @MainActor in
                        guard isGenerating else {
                            return
                        }
                        generationProgress = progress
                        let nextStatus = statusText(for: progress)
                        if nextStatus != generationStatus {
                            generationStatus = nextStatus
                            albumService.eventLog.log(
                                "实况生成阶段：\(nextStatus)",
                                level: .debug,
                                category: "实况"
                            )
                        }
                    }
                }
                guard !Task.isCancelled else {
                    throw CancellationError()
                }

                albumService.eventLog.log(
                    "实况素材封装与校验完成：\(formatDuration(result.duration))，封面偏移 \(String(format: "%.2f", result.coverOffset)) 秒。",
                    level: .debug,
                    category: "实况"
                )
                prepared = result
                isGenerating = false
                isPreparingLivePhoto = true
                generationProgress = 1
                generationStatus = "正在组装系统实况照片…"
                withAnimation(.easeInOut(duration: 0.24)) {
                    isPreviewingResult = true
                }
                albumService.eventLog.log(
                    "开始调用 PHLivePhoto.request 组装预览。",
                    level: .debug,
                    category: "实况"
                )

                do {
                    let assembled = try await newComposer.makeLivePhoto(from: result)
                    guard !Task.isCancelled else {
                        return
                    }
                    livePhoto = assembled
                    albumService.eventLog.log(
                        "PHLivePhoto 组装完成。",
                        level: .debug,
                        category: "实况"
                    )
                } catch {
                    if !Task.isCancelled {
                        generationError = error.localizedDescription
                        albumService.eventLog.log(
                            "PHLivePhoto 组装失败：\(error.localizedDescription)",
                            level: .warning,
                            category: "实况"
                        )
                    }
                }
                isPreparingLivePhoto = false
            } catch is CancellationError {
                isGenerating = false
                isPreparingLivePhoto = false
            } catch {
                guard !Task.isCancelled else {
                    return
                }
                isGenerating = false
                isPreparingLivePhoto = false
                generationError = error.localizedDescription
                albumService.eventLog.log(
                    "实况生成失败：\(error.localizedDescription)",
                    level: .error,
                    category: "实况"
                )
                newComposer.cleanup()
                if composer === newComposer {
                    composer = nil
                }
            }
        }
    }

    @MainActor
    private func saveToPhotoLibrary(_ prepared: PreparedLivePhoto) {
        guard !isSaving, !didSave else {
            return
        }
        isSaving = true
        generationError = nil

        Task { @MainActor in
            do {
                albumService.eventLog.log(
                    "开始把实况照片写入系统相册。",
                    category: "实况"
                )
                try await albumService.importedStore.saveLivePhotoToPhotoLibrary(
                    imageURL: prepared.imageURL,
                    videoURL: prepared.videoURL
                )
                guard !Task.isCancelled else {
                    return
                }
                didSave = true
                showSaveFeedback("已保存到系统相册")
                albumService.eventLog.log(
                    "实况照片已写入系统相册。",
                    level: .debug,
                    category: "实况"
                )
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch {
                if !Task.isCancelled {
                    generationError = error.localizedDescription
                    albumService.eventLog.log(
                        "写入系统相册失败：\(error.localizedDescription)",
                        level: .error,
                        category: "实况"
                    )
                }
            }
            isSaving = false
        }
    }

    @MainActor
    private func presentShareSheet(
        for prepared: PreparedLivePhoto,
        livePhoto: PHLivePhoto
    ) {
        let previewImage = LivePhotoComposer.makeCoverPreviewImage(
            from: prepared.imageURL,
            maxPixel: 512
        )
        let bundleURL = composer?.makeLivePhotoBundle(from: prepared)
        let shareTitle: String = {
            if let fileName = item.fileName, !fileName.isEmpty {
                let stem = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
                if !stem.isEmpty {
                    return "\(stem) · 实况照片"
                }
            }
            return "实况照片"
        }()

        let itemSource = LivePhotoShareActivitySource(
            livePhoto: livePhoto,
            imageURL: prepared.imageURL,
            bundleURL: bundleURL,
            previewImage: previewImage,
            title: shareTitle
        )
        sharePresenterAnchor.present(activityItems: [itemSource]) { activityType, completed in
            guard completed else {
                return
            }
            if activityType == .saveToCameraRoll {
                didSave = true
                showSaveFeedback("已保存到系统相册")
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
    }

    @MainActor
    private func showSaveFeedback(_ message: String) {
        saveFeedbackTask?.cancel()
        saveFeedbackMessage = message
        saveFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else {
                return
            }
            if saveFeedbackMessage == message {
                saveFeedbackMessage = nil
            }
        }
    }

    // MARK: - Formatting

    private func statusText(for progress: Double) -> String {
        switch progress {
        case ..<0.56:
            return "正在裁剪视频片段…"
        case ..<0.70:
            return "正在截取封面帧…"
        case ..<0.92:
            return "正在写入实况照片元数据…"
        case ..<1:
            return "正在校验生成结果…"
        default:
            return "生成完成"
        }
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        String(format: "%.1f 秒", max(0, seconds))
    }

    private func timecode(_ seconds: TimeInterval) -> String {
        LivePhotoEditorLayout.timecode(seconds)
    }
}

// MARK: - Layout Tokens

private enum LivePhotoEditorLayout {
    static let trimYellow = Color(red: 1.0, green: 0.84, blue: 0.04)
    static let handleWidth: CGFloat = 18
    static let filmstripHeight: CGFloat = 54
    static let filmstripTileCount: Int = 12
    static let maxFullFitDuration: TimeInterval = 12.0
    static let longVideoViewportSpan: TimeInterval = 10.0

    static func timecode(_ seconds: TimeInterval) -> String {
        let safe = max(0, seconds.isFinite ? seconds : 0)
        let minutes = Int(safe) / 60
        let remainder = safe - Double(minutes * 60)
        return String(format: "%d:%05.2f", minutes, remainder)
    }
}

private enum FilmstripScrubMode: Equatable {
    case leftHandle
    case rightHandle
    case coverFrame
    case moveWindow
    case overview
}

// MARK: - Filmstrip Trimmer (iOS Photos Style)

/// iOS 相册风格的底部缩略图时间轴裁切条：
/// - 两侧黄色手柄分别负责裁剪起点与终点（句柄位于选中画面外缘，不遮挡缩略图）；
/// - 选中区域内部点击或左右拖动即可直接选取实况封面帧；
/// - 选中区域外点击或拖动会把当前裁切窗口快速平移到目标位置；
/// - 全部手势由单一 `DragGesture(minimumDistance: 0)` 统一派发，杜绝手势冲突。
private struct LivePhotoFilmstripTrimmer: View {
    let selection: LivePhotoSelection
    let viewportRange: ClosedRange<TimeInterval>
    let frames: [UIImage?]
    let currentTime: TimeInterval
    let isPlaying: Bool

    let onScrubBegin: (FilmstripScrubMode) -> Void
    let onScrubChange: (LivePhotoSelection, TimeInterval, FilmstripScrubMode) -> Void
    let onScrubEnd: (TimeInterval) -> Void

    @State private var activeMode: FilmstripScrubMode?
    @State private var dragOriginSelection: LivePhotoSelection?
    @State private var lastScrubTime: TimeInterval?
    @State private var didTriggerLimitHaptic = false

    private let horizontalInset: CGFloat = 16
    private let handleWidth = LivePhotoEditorLayout.handleWidth
    private let filmstripHeight = LivePhotoEditorLayout.filmstripHeight
    private let trimYellow = LivePhotoEditorLayout.trimYellow

    private var sideMargin: CGFloat {
        horizontalInset + handleWidth
    }

    private var viewportSpan: TimeInterval {
        max(0.001, viewportRange.upperBound - viewportRange.lowerBound)
    }

    var body: some View {
        GeometryReader { geo in
            let totalWidth = max(sideMargin * 2 + 1, geo.size.width)
            let innerWidth = max(1, totalWidth - sideMargin * 2)
            let startX = xForTime(selection.start, innerWidth: innerWidth)
            let endX = xForTime(selection.end, innerWidth: innerWidth)
            let coverX = xForTime(selection.cover, innerWidth: innerWidth)
            let clampedPlayheadTime = min(max(currentTime, selection.start), selection.end)
            let playheadX = xForTime(clampedPlayheadTime, innerWidth: innerWidth)
            let isCoverAlignedWithPlayhead = !isPlaying
                && activeMode != .leftHandle
                && activeMode != .rightHandle
                && abs(clampedPlayheadTime - selection.cover) <= 0.04

            ZStack(alignment: .topLeading) {
                // 1. 底层缩略图胶片条（左右各留出 sideMargin，保证首尾手柄永不被裁切）
                thumbnailStrip(innerWidth: innerWidth)
                    .frame(width: innerWidth, height: filmstripHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .offset(x: sideMargin, y: 5)

                // 2. 选中范围之外的暗色遮罩
                if startX > sideMargin {
                    Rectangle()
                        .fill(Color.black.opacity(0.64))
                        .frame(width: max(0, startX - sideMargin), height: filmstripHeight)
                        .clipShape(
                            UnevenRoundedRectangle(
                                topLeadingRadius: 6,
                                bottomLeadingRadius: 6,
                                bottomTrailingRadius: 0,
                                topTrailingRadius: 0,
                                style: .continuous
                            )
                        )
                        .offset(x: sideMargin, y: 5)
                        .allowsHitTesting(false)
                }

                if endX < sideMargin + innerWidth {
                    Rectangle()
                        .fill(Color.black.opacity(0.64))
                        .frame(
                            width: max(0, sideMargin + innerWidth - endX),
                            height: filmstripHeight
                        )
                        .clipShape(
                            UnevenRoundedRectangle(
                                topLeadingRadius: 0,
                                bottomLeadingRadius: 0,
                                bottomTrailingRadius: 6,
                                topTrailingRadius: 6,
                                style: .continuous
                            )
                        )
                        .offset(x: endX, y: 5)
                        .allowsHitTesting(false)
                }

                // 3. 黄色上下边框与左右裁切手柄（经典 iOS 相册样式）
                let borderWidth = max(0, endX - startX)
                Rectangle()
                    .fill(trimYellow)
                    .frame(width: borderWidth, height: 3)
                    .offset(x: startX, y: 5)
                    .allowsHitTesting(false)

                Rectangle()
                    .fill(trimYellow)
                    .frame(width: borderWidth, height: 3)
                    .offset(x: startX, y: 5 + filmstripHeight - 3)
                    .allowsHitTesting(false)

                trimHandle(isLeading: true, isHighlighted: activeMode == .leftHandle)
                    .frame(width: handleWidth, height: filmstripHeight)
                    .offset(x: startX - handleWidth, y: 5)
                    .allowsHitTesting(false)

                trimHandle(isLeading: false, isHighlighted: activeMode == .rightHandle)
                    .frame(width: handleWidth, height: filmstripHeight)
                    .offset(x: endX, y: 5)
                    .allowsHitTesting(false)

                // 4. 封面帧标记：底部圆点常驻；播放或拖动首尾时内部保留轻柔竖线
                if !isCoverAlignedWithPlayhead {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(trimYellow.opacity(0.85))
                        .frame(width: 2, height: filmstripHeight - 8)
                        .offset(x: coverX - 1, y: 9)
                        .allowsHitTesting(false)
                }

                Circle()
                    .fill(isCoverAlignedWithPlayhead ? Color.white : trimYellow)
                    .frame(width: 6, height: 6)
                    .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                    .offset(x: coverX - 3, y: filmstripHeight + 10)
                    .allowsHitTesting(false)

                // 5. 当前画面指示线（播放头 / 封面选帧白条）
                if activeMode != .leftHandle && activeMode != .rightHandle {
                    let indicatorX = isCoverAlignedWithPlayhead ? coverX : playheadX
                    let indicatorWidth: CGFloat = isCoverAlignedWithPlayhead ? 4 : 3
                    RoundedRectangle(cornerRadius: indicatorWidth / 2, style: .continuous)
                        .fill(Color.white)
                        .frame(width: indicatorWidth, height: filmstripHeight + 10)
                        .overlay {
                            RoundedRectangle(cornerRadius: indicatorWidth / 2, style: .continuous)
                                .stroke(Color.black.opacity(0.45), lineWidth: 0.75)
                        }
                        .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                        .offset(x: indicatorX - indicatorWidth / 2, y: 0)
                        .allowsHitTesting(false)
                }

                // 6. 拖拽时的悬浮时间提示气泡（自动避让左右屏边）
                if let activeMode, let calloutText = calloutLabel(for: activeMode) {
                    let anchorX: CGFloat = {
                        switch activeMode {
                        case .leftHandle:
                            return startX - handleWidth / 2
                        case .rightHandle:
                            return endX + handleWidth / 2
                        case .coverFrame, .moveWindow, .overview:
                            return coverX
                        }
                    }()
                    let clampedCenterX = min(
                        max(anchorX, horizontalInset + 64),
                        totalWidth - horizontalInset - 64
                    )

                    scrubCallout(text: calloutText, mode: activeMode)
                        .position(x: clampedCenterX, y: -22)
                        .allowsHitTesting(false)
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
            }
            // 显式铺满 GeometryReader 的完整宽高度：内部子视图均为 .offset 定位，
            // 若不显式设置 frame，ZStack 布局尺寸会收缩为 innerWidth，导致右侧尾柄
            // 整体落在 contentShape 之外而完全无法响应触摸。
            .frame(width: totalWidth, height: filmstripHeight + 18, alignment: .topLeading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        handleDragChanged(
                            value,
                            innerWidth: innerWidth,
                            startX: startX,
                            endX: endX
                        )
                    }
                    .onEnded { _ in
                        let finalTime = lastScrubTime ?? selection.cover
                        activeMode = nil
                        dragOriginSelection = nil
                        lastScrubTime = nil
                        didTriggerLimitHaptic = false
                        onScrubEnd(finalTime)
                    }
            )
            .animation(.easeOut(duration: 0.12), value: activeMode)
        }
        .frame(height: filmstripHeight + 18)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("实况片段裁剪与封面帧时间轴")
        .accessibilityValue(
            "起点 \(LivePhotoEditorLayout.timecode(selection.start))，终点 \(LivePhotoEditorLayout.timecode(selection.end))，封面 \(LivePhotoEditorLayout.timecode(selection.cover))"
        )
    }

    private func thumbnailStrip(innerWidth: CGFloat) -> some View {
        let count = max(1, frames.count)
        let tileWidth = innerWidth / CGFloat(count)
        return HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                ZStack {
                    Color.white.opacity(0.07)
                    if let image = frames[index] {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .frame(width: tileWidth, height: filmstripHeight)
                .clipped()
            }
        }
        .background(Color(white: 0.12))
    }

    private func trimHandle(isLeading: Bool, isHighlighted: Bool) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: isLeading ? 7 : 0,
            bottomLeadingRadius: isLeading ? 7 : 0,
            bottomTrailingRadius: isLeading ? 0 : 7,
            topTrailingRadius: isLeading ? 0 : 7,
            style: .continuous
        )
        return ZStack {
            shape
                .fill(isHighlighted ? Color(red: 1.0, green: 0.90, blue: 0.25) : trimYellow)

            Image(systemName: isLeading ? "chevron.compact.left" : "chevron.compact.right")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.black.opacity(0.86))
        }
    }

    private func scrubCallout(text: String, mode: FilmstripScrubMode) -> some View {
        HStack(spacing: 5) {
            switch mode {
            case .coverFrame:
                Image(systemName: "photo.fill")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(trimYellow)
            case .leftHandle, .rightHandle:
                Circle()
                    .fill(trimYellow)
                    .frame(width: 6, height: 6)
            case .moveWindow, .overview:
                Image(systemName: "film")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(trimYellow)
            }
            Text(text)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white)
                .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(white: 0.14).opacity(0.95), in: Capsule())
        .overlay {
            Capsule()
                .stroke(.white.opacity(0.18), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.55), radius: 6, y: 2)
    }

    private func calloutLabel(for mode: FilmstripScrubMode) -> String? {
        switch mode {
        case .leftHandle:
            return "起点 \(LivePhotoEditorLayout.timecode(selection.start))"
        case .rightHandle:
            return "终点 \(LivePhotoEditorLayout.timecode(selection.end))"
        case .coverFrame:
            return "封面 \(LivePhotoEditorLayout.timecode(selection.cover))"
        case .moveWindow, .overview:
            return "\(LivePhotoEditorLayout.timecode(selection.start)) – \(LivePhotoEditorLayout.timecode(selection.end))"
        }
    }

    private func xForTime(_ time: TimeInterval, innerWidth: CGFloat) -> CGFloat {
        let fraction = (time - viewportRange.lowerBound) / viewportSpan
        let clamped = min(max(fraction, 0), 1)
        return sideMargin + CGFloat(clamped) * innerWidth
    }

    private func timeForX(_ x: CGFloat, innerWidth: CGFloat) -> TimeInterval {
        let fraction = Double(min(max((x - sideMargin) / innerWidth, 0), 1))
        return viewportRange.lowerBound + fraction * viewportSpan
    }

    private func resolveMode(
        at x: CGFloat,
        startX: CGFloat,
        endX: CGFloat
    ) -> FilmstripScrubMode {
        let innerSpan = max(0, endX - startX)
        let inwardSlack = min(10, innerSpan * 0.22)
        let leftRange = (startX - handleWidth - 20)...(startX + inwardSlack)
        let rightRange = (endX - inwardSlack)...(endX + handleWidth + 20)

        let inLeft = leftRange.contains(x)
        let inRight = rightRange.contains(x)
        if inLeft && inRight {
            let leftCenter = startX - handleWidth / 2
            let rightCenter = endX + handleWidth / 2
            return abs(x - leftCenter) <= abs(x - rightCenter) ? .leftHandle : .rightHandle
        }
        if inLeft {
            return .leftHandle
        }
        if inRight {
            return .rightHandle
        }
        if x > startX && x < endX {
            return .coverFrame
        }
        return .moveWindow
    }

    private func handleDragChanged(
        _ value: DragGesture.Value,
        innerWidth: CGFloat,
        startX: CGFloat,
        endX: CGFloat
    ) {
        let mode: FilmstripScrubMode
        let originSelection: LivePhotoSelection
        if let existingMode = activeMode, let existingOrigin = dragOriginSelection {
            mode = existingMode
            originSelection = existingOrigin
        } else {
            mode = resolveMode(at: value.startLocation.x, startX: startX, endX: endX)
            originSelection = selection
            activeMode = mode
            dragOriginSelection = originSelection
            didTriggerLimitHaptic = false
            onScrubBegin(mode)
        }

        switch mode {
        case .leftHandle:
            let deltaTime = Double((value.location.x - value.startLocation.x) / innerWidth)
                * viewportSpan
            let targetStart = min(
                max(originSelection.start + deltaTime, viewportRange.lowerBound),
                viewportRange.upperBound
            )
            let updated = originSelection.trimmingStart(targetStart)
            triggerBoundaryHapticIfNeeded(for: updated)
            lastScrubTime = updated.start
            onScrubChange(updated, updated.start, .leftHandle)

        case .rightHandle:
            let deltaTime = Double((value.location.x - value.startLocation.x) / innerWidth)
                * viewportSpan
            let targetEnd = min(
                max(originSelection.end + deltaTime, viewportRange.lowerBound),
                viewportRange.upperBound
            )
            let updated = originSelection.trimmingEnd(targetEnd)
            triggerBoundaryHapticIfNeeded(for: updated)
            lastScrubTime = updated.end
            onScrubChange(updated, updated.end, .rightHandle)

        case .coverFrame:
            let tappedTime = timeForX(value.location.x, innerWidth: innerWidth)
            let clamped = min(max(tappedTime, selection.start), selection.end)
            let updated = selection.updatingCover(clamped)
            lastScrubTime = updated.cover
            onScrubChange(updated, updated.cover, .coverFrame)

        case .moveWindow, .overview:
            let rawTime = timeForX(value.location.x, innerWidth: innerWidth)
            let span = min(originSelection.duration, viewportSpan)
            let halfSpan = span / 2
            let centerLower = min(viewportRange.upperBound, viewportRange.lowerBound + halfSpan)
            let centerUpper = max(centerLower, viewportRange.upperBound - halfSpan)
            let clampedCenter = min(max(rawTime, centerLower), centerUpper)
            let shifted = originSelection.movingWindow(centeredAt: clampedCenter)
            let updated = shifted.updatingCover(
                min(max(rawTime, shifted.start), shifted.end)
            )
            lastScrubTime = updated.cover
            onScrubChange(updated, updated.cover, .moveWindow)
        }
    }

    private func triggerBoundaryHapticIfNeeded(for updated: LivePhotoSelection) {
        let minSpan = LivePhotoSelection.minimumSpan(for: updated.sourceDuration)
        let maxSpan = min(updated.sourceDuration, LivePhotoSelection.maximumDuration)
        let atBoundary = updated.duration <= minSpan + 0.005
            || (maxSpan > minSpan + 0.1 && updated.duration >= maxSpan - 0.005)
        if atBoundary && !didTriggerLimitHaptic {
            UISelectionFeedbackGenerator().selectionChanged()
            didTriggerLimitHaptic = true
        } else if !atBoundary {
            didTriggerLimitHaptic = false
        }
    }
}

// MARK: - Long-Video Full Timeline Overview Locator

/// 超过 12 秒的长视频专用全片定位条：
/// 底部胶片条保持 10 秒放大视口（确保 3 秒实况框始终宽裕易操作），
/// 通过此概览条可一键点击或拖动切换到全片任意位置。
private struct LivePhotoOverviewLocator: View {
    let sourceDuration: TimeInterval
    let viewportRange: ClosedRange<TimeInterval>
    let selection: LivePhotoSelection

    let onScrubBegin: () -> Void
    let onScrubChange: (TimeInterval) -> Void
    let onScrubEnd: (TimeInterval) -> Void

    @State private var isDragging = false
    @State private var lastTargetCenter: TimeInterval?

    private var safeDuration: TimeInterval {
        max(0.001, sourceDuration)
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(LivePhotoEditorLayout.timecode(0))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.42))

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let rawViewX = CGFloat(viewportRange.lowerBound / safeDuration) * width
                let viewWidth = min(
                    width,
                    max(
                        18,
                        CGFloat((viewportRange.upperBound - viewportRange.lowerBound) / safeDuration) * width
                    )
                )
                let viewX = min(max(0, rawViewX), max(0, width - viewWidth))

                let rawSegX = CGFloat(selection.start / safeDuration) * width
                let segWidth = min(
                    width,
                    max(8, CGFloat(selection.duration / safeDuration) * width)
                )
                let segX = min(max(0, rawSegX), max(0, width - segWidth))

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.14))
                        .frame(height: 6)

                    Capsule()
                        .fill(Color.white.opacity(0.28))
                        .frame(width: viewWidth, height: 10)
                        .offset(x: viewX)

                    Capsule()
                        .fill(LivePhotoEditorLayout.trimYellow)
                        .frame(width: segWidth, height: 6)
                        .offset(x: segX)
                }
                .frame(width: width, height: geo.size.height, alignment: .leading)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { value in
                            if !isDragging {
                                isDragging = true
                                onScrubBegin()
                            }
                            let fraction = Double(min(max(value.location.x / width, 0), 1))
                            let center = fraction * safeDuration
                            lastTargetCenter = center
                            onScrubChange(center)
                        }
                        .onEnded { _ in
                            let finalCenter = lastTargetCenter ?? selection.cover
                            isDragging = false
                            lastTargetCenter = nil
                            onScrubEnd(finalCenter)
                        }
                )
            }
            .frame(height: 22)

            Text(LivePhotoEditorLayout.timecode(sourceDuration))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.42))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("全片定位条")
        .accessibilityValue(
            "当前位于 \(LivePhotoEditorLayout.timecode(selection.cover))，全片共 \(LivePhotoEditorLayout.timecode(sourceDuration))"
        )
    }
}

// MARK: - Playback Controller (Chase-Seek Real-Time Scrubbing)

/// 只循环播放所选片段且支持 4K/6K HEVC 流畅实时拖拽定位的播放器控制器。
///
/// 采用 Apple 推荐的 Chase-Seek 模式：拖拽时只记录最新目标时间，等当前帧解码落屏后
/// 立刻追赶最新位置，避免高频 `seek` 反复打断上一帧解码导致画面卡死；松手时再用
/// `.zero` 容差精确对齐到目标帧。
@MainActor
private final class LivePhotoPlaybackController: ObservableObject {
    let player = AVPlayer()

    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0

    private var timeObserver: Any?
    private var rangeStart: TimeInterval = 0
    private var rangeEnd: TimeInterval = 3
    private var isLoopingSeek = false

    private var isScrubbing = false
    private var isSeekInProgress = false
    private var chaseTime: CMTime = .invalid
    private var chaseRequiresExact = false
    private var seekGeneration: UInt64 = 0

    init() {
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.03, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                self?.handleTimeUpdate(time)
            }
        }
    }

    func configure(url: URL, start: TimeInterval, end: TimeInterval) {
        resetScrubState()
        rangeStart = max(0, start)
        rangeEnd = max(rangeStart + 0.01, end)
        currentTime = rangeStart
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        scrub(to: rangeStart, exact: true)
    }

    func setMuted(_ muted: Bool) {
        player.isMuted = muted
    }

    func updateRange(
        start: TimeInterval,
        end: TimeInterval,
        seekIfOutOfRange: Bool = true
    ) {
        rangeStart = max(0, start)
        rangeEnd = max(rangeStart + 0.01, end)
        if seekIfOutOfRange, currentTime < rangeStart || currentTime > rangeEnd {
            scrub(to: rangeStart, exact: true)
        }
    }

    func playRange() {
        guard player.currentItem != nil else {
            return
        }
        resetScrubState()
        isPlaying = true
        if currentTime < rangeStart || currentTime >= rangeEnd - 0.02 {
            currentTime = rangeStart
            loopToRangeStart()
        } else {
            player.play()
        }
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func toggle() {
        if isPlaying {
            pause()
        } else {
            playRange()
        }
    }

    /// 实时定位到指定秒数：`exact == false` 用于拖拽中流畅追帧，`exact == true` 用于松手精准定帧。
    func scrub(to seconds: TimeInterval, exact: Bool) {
        let safe = max(0, seconds.isFinite ? seconds : 0)
        currentTime = safe
        isScrubbing = !exact
        guard player.currentItem != nil else {
            return
        }

        let target = CMTime(seconds: safe, preferredTimescale: 600)
        if !exact,
           chaseTime.isValid,
           CMTimeCompare(target, chaseTime) == 0 {
            return
        }
        chaseTime = target
        if exact {
            chaseRequiresExact = true
        }
        if !isSeekInProgress {
            trySeekToChaseTime()
        }
    }

    func teardown() {
        resetScrubState()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        pause()
        player.replaceCurrentItem(with: nil)
    }

    private func resetScrubState() {
        seekGeneration &+= 1
        isScrubbing = false
        isSeekInProgress = false
        chaseTime = .invalid
        chaseRequiresExact = false
        isLoopingSeek = false
    }

    private func trySeekToChaseTime() {
        guard chaseTime.isValid, player.currentItem != nil else {
            isSeekInProgress = false
            return
        }
        let target = chaseTime
        let useExact = chaseRequiresExact
        chaseRequiresExact = false
        isSeekInProgress = true
        let generation = seekGeneration
        // 拖拽中允许 30ms 容差，显著提升 4K/6K HEVC 解码跟手度；松手定帧采用 .zero 精确容差
        let tolerance = useExact ? CMTime.zero : CMTime(seconds: 0.03, preferredTimescale: 600)

        player.seek(
            to: target,
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.seekGeneration == generation else {
                    return
                }
                self.isSeekInProgress = false
                if self.chaseTime.isValid &&
                    (CMTimeCompare(self.chaseTime, target) != 0 || self.chaseRequiresExact) {
                    self.trySeekToChaseTime()
                }
            }
        }
    }

    private func handleTimeUpdate(_ time: CMTime) {
        guard !isScrubbing, !isSeekInProgress else {
            return
        }
        let seconds = time.seconds
        guard seconds.isFinite else {
            return
        }
        currentTime = seconds
        guard isPlaying,
              rangeEnd > rangeStart,
              seconds >= rangeEnd - 0.02 || seconds < rangeStart - 0.12 else {
            return
        }
        loopToRangeStart()
    }

    private func loopToRangeStart() {
        guard !isLoopingSeek else {
            return
        }
        isLoopingSeek = true
        let generation = seekGeneration
        player.seek(
            to: CMTime(seconds: rangeStart, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekGeneration == generation else {
                    return
                }
                self.isLoopingSeek = false
                self.currentTime = self.rangeStart
                if finished, self.isPlaying {
                    self.player.play()
                }
            }
        }
    }
}

// MARK: - UIKit Bridges

private struct LivePhotoPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class PlayerView: UIView {
        override class var layerClass: AnyClass {
            AVPlayerLayer.self
        }

        var playerLayer: AVPlayerLayer {
            layer as! AVPlayerLayer
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            playerLayer.videoGravity = .resizeAspect
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {
        uiView.playerLayer.player = player
    }
}

private struct LivePhotoPreviewView: UIViewRepresentable {
    let livePhoto: PHLivePhoto

    final class Coordinator: NSObject {
        weak var view: PHLivePhotoView?
        var didPlayInitialHint = false

        @objc func play() {
            view?.startPlayback(with: .full)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.livePhoto = livePhoto
        view.contentMode = .scaleAspectFit
        view.backgroundColor = .black
        context.coordinator.view = view
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.play)
        )
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: PHLivePhotoView, context: Context) {
        let isNewLivePhoto = uiView.livePhoto !== livePhoto
        uiView.livePhoto = livePhoto
        context.coordinator.view = uiView
        if isNewLivePhoto || !context.coordinator.didPlayInitialHint {
            context.coordinator.didPlayInitialHint = true
            DispatchQueue.main.async {
                uiView.startPlayback(with: .hint)
            }
        }
    }
}

/// 实况照片分享数据源：
/// - `placeholderItem` 提供本地图片文件 URL，使系统分享面板展示「隔空投送（AirDrop）」及全部常规分享目标；
/// - `activityViewControllerLinkMetadata` 显式提供封面缩略图与标题，避免顶部出现空白占位图标；
/// - 隔空投送时交付 `.pvt` 实况包（`com.apple.live-photo-bundle`），其余通道交付 `PHLivePhoto` 本体。
private final class LivePhotoShareActivitySource: NSObject, UIActivityItemSource {
    let livePhoto: PHLivePhoto
    let imageURL: URL
    let bundleURL: URL?
    let previewImage: UIImage?
    let title: String

    init(
        livePhoto: PHLivePhoto,
        imageURL: URL,
        bundleURL: URL?,
        previewImage: UIImage?,
        title: String
    ) {
        self.livePhoto = livePhoto
        self.imageURL = imageURL
        self.bundleURL = bundleURL
        self.previewImage = previewImage
        self.title = title
        super.init()
    }

    func activityViewControllerPlaceholderItem(
        _ activityViewController: UIActivityViewController
    ) -> Any {
        imageURL
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? {
        if activityType == .airDrop {
            return bundleURL ?? imageURL
        }
        return livePhoto
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        dataTypeIdentifierForActivityType activityType: UIActivity.ActivityType?
    ) -> String {
        if activityType == .airDrop, bundleURL != nil {
            return "com.apple.live-photo-bundle"
        }
        if activityType == nil {
            return UTType(filenameExtension: imageURL.pathExtension)?.identifier
                ?? UTType.image.identifier
        }
        return UTType.livePhoto.identifier
    }

    func activityViewControllerLinkMetadata(
        _ activityViewController: UIActivityViewController
    ) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.title = title
        if let previewImage {
            let provider = NSItemProvider(object: previewImage)
            metadata.imageProvider = provider
            metadata.iconProvider = provider
        }
        return metadata
    }
}

/// 持有当前实况编辑页宿主 `UIViewController` 引用，直接由 UIKit 弹出 `UIActivityViewController`，
/// 避免 SwiftUI `.sheet` 与 `.fullScreenCover` 嵌套时分享/保存完成把实况展示页一并关闭。
@MainActor
private final class LivePhotoSharePresenterAnchor {
    weak var childViewController: UIViewController?

    private var hostViewController: UIViewController? {
        guard var controller = childViewController else {
            return nil
        }
        while let parent = controller.parent {
            controller = parent
        }
        return controller
    }

    func present(
        activityItems: [Any],
        onComplete: @escaping @MainActor (UIActivity.ActivityType?, Bool) -> Void
    ) {
        guard let host = hostViewController,
              host.presentedViewController == nil else {
            return
        }
        let controller = UIActivityViewController(
            activityItems: activityItems,
            applicationActivities: nil
        )
        if let popover = controller.popoverPresentationController {
            popover.sourceView = host.view
            popover.sourceRect = CGRect(
                x: host.view.bounds.midX,
                y: host.view.bounds.maxY - 60,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
        controller.completionWithItemsHandler = { activityType, completed, _, _ in
            Task { @MainActor in
                onComplete(activityType, completed)
            }
        }
        host.present(controller, animated: true)
    }
}

private struct LivePhotoSharePresenterBridge: UIViewControllerRepresentable {
    let anchor: LivePhotoSharePresenterAnchor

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
