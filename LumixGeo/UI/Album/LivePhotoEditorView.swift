import AVFoundation
import Combine
import Photos
import PhotosUI
import SwiftUI
import UIKit

/// 视频转实况照片编辑页：
/// - 复用相册已缓冲的本地视频，避免再次访问相机；
/// - 起止位置与封面帧都限制在真实视频时长内，片段严格不超过 3 秒；
/// - 生成后提供系统 Live Photo 预览、相册保存与系统分享。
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
    @State private var coverImage: UIImage?

    @State private var composer: LivePhotoComposer?
    @State private var generationTask: Task<Void, Never>?
    @State private var prepared: PreparedLivePhoto?
    @State private var livePhoto: PHLivePhoto?
    @State private var isGenerating = false
    @State private var isPreparingLivePhoto = false
    @State private var generationProgress: Double = 0
    @State private var generationStatus = ""
    @State private var generationError: String?

    @State private var isSaving = false
    @State private var didSave = false
    @State private var shareItem: LivePhotoShareItem?

    private var canGenerate: Bool {
        sourceURL != nil
            && selection?.isUsable == true
            && !isGenerating
            && !isPreparingLivePhoto
            && !isSaving
    }

    private var coverPreviewKey: String {
        guard let sourceURL, let selection else {
            return ""
        }
        return "\(sourceURL.path)#\(Int((selection.cover * 100).rounded()))"
    }

    var body: some View {
        ZStack {
            GlassAmbientCanvas()

            VStack(spacing: 0) {
                header

                ScrollView(.vertical, showsIndicators: false) {
                    content
                }

                footer
            }
        }
        .preferredColorScheme(.dark)
        .task {
            LivePhotoComposer.cleanupOrphanedDirectories()
        }
        .task(id: sourceLoadAttempt) {
            await loadSourceVideo()
        }
        .task(id: coverPreviewKey) {
            await refreshCoverPreview()
        }
        .sheet(item: $shareItem) { item in
            LivePhotoShareSheet(livePhoto: item.livePhoto) {
                shareItem = nil
            }
        }
        .interactiveDismissDisabled(isGenerating || isSaving)
        .onDisappear {
            generationTask?.cancel()
            composer?.cleanup()
            playback.teardown()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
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
            .liquidGlassCircle(clear: true, interactive: !isGenerating && !isSaving)
            .disabled(isGenerating || isSaving)
            .accessibilityLabel("关闭视频转实况")

            VStack(alignment: .leading, spacing: 2) {
                Text("视频转实况")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(item.fileName ?? "相机视频")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.56))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            Text("最长 3 秒")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .liquidGlassClearCapsule()
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        VStack(spacing: 16) {
            if isLoadingSource {
                loadingCard
            } else if let sourceError {
                sourceErrorCard(sourceError)
            } else if let sourceInfo,
                      let selection,
                      sourceURL != nil {
                videoPreview(info: sourceInfo, selection: selection)
                segmentCard(selection)
                    .disabled(isGenerating || isPreparingLivePhoto || isSaving)
                coverCard(selection)
                    .disabled(isGenerating || isPreparingLivePhoto || isSaving)

                if let prepared {
                    resultCard(prepared)
                }

                if let generationError {
                    inlineErrorCard(generationError)
                }
            }

            Color.clear
                .frame(height: 6)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 16)
    }

    private var loadingCard: some View {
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
                    .tint(.accentColor)
                Text("\(Int(sourceLoadProgress * 100))%")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.72))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 30)
        .liquidGlassCard()
    }

    private func sourceErrorCard(_ message: String) -> some View {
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
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .liquidGlassCapsule(tint: .accentColor, interactive: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 30)
        .liquidGlassCard()
    }

    private func inlineErrorCard(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.76))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(
            Color.orange.opacity(0.12),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.orange.opacity(0.24), lineWidth: 0.75)
        }
    }

    // MARK: - Video Preview

    private func videoPreview(
        info: LivePhotoVideoInfo,
        selection: LivePhotoSelection
    ) -> some View {
        VStack(spacing: 10) {
            ZStack {
                Color.black

                LivePhotoPlayerLayerView(player: playback.player)

                if !playback.isPlaying {
                    Button {
                        playback.playRange()
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                            .offset(x: 2)
                            .frame(width: 62, height: 62)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .liquidGlassCircle(clear: true, interactive: true)
                    .accessibilityLabel("播放所选片段")
                }

                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        Button {
                            playback.toggle()
                        } label: {
                            Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .liquidGlassCircle(clear: true, interactive: true)
                        .accessibilityLabel(playback.isPlaying ? "暂停片段预览" : "播放片段预览")

                        Text(timecode(playback.currentTime))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)

                        Spacer(minLength: 0)

                        Text("\(formatDuration(selection.duration)) / 3.0 秒")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white.opacity(0.82))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.36), in: Capsule())
                    .padding(12)
                }
            }
            .aspectRatio(max(0.4, info.aspectRatio), contentMode: .fit)
            .frame(maxHeight: 360)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(.white.opacity(0.12), lineWidth: 0.75)
            }

            HStack(spacing: 8) {
                Label("片段预览", systemImage: "play.rectangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.74))
                Spacer(minLength: 0)
                Text("\(timecode(selection.start)) – \(timecode(selection.end))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.52))
            }
        }
    }

    // MARK: - Segment

    private func segmentCard(_ selection: LivePhotoSelection) -> some View {
        let minimumSpan = LivePhotoSelection.minimumSpan(for: selection.sourceDuration)
        let startUpper = max(
            0.001,
            selection.sourceDuration - minimumSpan
        )
        let endLower = min(
            selection.sourceDuration,
            selection.start + minimumSpan
        )
        let endUpper = max(
            endLower + 0.001,
            min(
                selection.sourceDuration,
                selection.start + LivePhotoSelection.maximumDuration
            )
        )

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("片段范围", systemImage: "film")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
                Text("\(formatDuration(selection.duration)) / 3.0 秒")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.68))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.10), in: Capsule())
            }

            sliderRow(
                title: "起点",
                value: selection.start,
                binding: startBinding(fallback: selection),
                range: 0...startUpper,
                accessibilityLabel: "片段起点",
                onEditingChanged: { editing in
                    if editing {
                        playback.pause()
                    } else {
                        playback.seek(to: self.selection?.start ?? selection.start)
                    }
                }
            )

            sliderRow(
                title: "终点",
                value: selection.end,
                binding: endBinding(fallback: selection),
                range: endLower...endUpper,
                accessibilityLabel: "片段终点",
                onEditingChanged: { editing in
                    if editing {
                        playback.pause()
                    } else {
                        playback.seek(to: self.selection?.start ?? selection.start)
                    }
                }
            )

            HStack {
                Text(timecode(selection.start))
                Spacer()
                Text(timecode(selection.end))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.white.opacity(0.48))

            Text("拖动起点会把终点自动收进起点后的 3 秒范围；拖动终点不会超过 3 秒。")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.48))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .liquidGlassCard()
    }

    private func sliderRow(
        title: String,
        value: Double,
        binding: Binding<Double>,
        range: ClosedRange<Double>,
        accessibilityLabel: String,
        onEditingChanged: @escaping (Bool) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.72))
                Spacer()
                Text(timecode(value))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
            }

            Slider(
                value: binding,
                in: range,
                onEditingChanged: onEditingChanged
            )
            .tint(.accentColor)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(timecode(value))
        }
    }

    private func startBinding(fallback: LivePhotoSelection) -> Binding<Double> {
        Binding(
            get: { selection?.start ?? fallback.start },
            set: { newValue in
                updateSelection { $0.updatingStart(newValue) }
            }
        )
    }

    private func endBinding(fallback: LivePhotoSelection) -> Binding<Double> {
        Binding(
            get: { selection?.end ?? fallback.end },
            set: { newValue in
                updateSelection { $0.updatingEnd(newValue) }
            }
        )
    }

    // MARK: - Cover Frame

    private func coverCard(_ selection: LivePhotoSelection) -> some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.black.opacity(0.55))

                if let coverImage {
                    Image(uiImage: coverImage)
                        .resizable()
                        .scaledToFill()
                } else {
                    ProgressView()
                        .tint(.white)
                }
            }
            .frame(width: 84, height: 84)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(.white.opacity(0.14), lineWidth: 0.75)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Label("封面帧", systemImage: "photo")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer(minLength: 0)
                    Text("片段内 +\(String(format: "%.2f", max(0, selection.cover - selection.start))) 秒")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.52))
                }

                Slider(
                    value: coverBinding(fallback: selection),
                    in: selection.start...max(selection.start + 0.001, selection.end),
                    onEditingChanged: { editing in
                        if editing {
                            playback.pause()
                        } else {
                            playback.seek(to: self.selection?.cover ?? selection.cover)
                        }
                    }
                )
                .tint(.accentColor)
                .accessibilityLabel("封面帧位置")
                .accessibilityValue(timecode(selection.cover))

                HStack {
                    Text(timecode(selection.start))
                    Spacer()
                    Text(timecode(selection.cover))
                        .foregroundStyle(.white.opacity(0.84))
                    Spacer()
                    Text(timecode(selection.end))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.44))
            }
        }
        .padding(16)
        .liquidGlassCard()
    }

    private func coverBinding(fallback: LivePhotoSelection) -> Binding<Double> {
        Binding(
            get: { selection?.cover ?? fallback.cover },
            set: { newValue in
                updateSelection { $0.updatingCover(newValue) }
            }
        )
    }

    // MARK: - Result

    private func resultCard(_ prepared: PreparedLivePhoto) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("实况照片已生成", systemImage: "livephoto")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
                Text(formatDuration(prepared.duration))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.62))
            }

            ZStack {
                Color.black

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
                            .foregroundStyle(.white.opacity(0.74))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .liquidGlassClearCard()
                }
            }
            .aspectRatio(max(0.4, sourceInfo?.aspectRatio ?? 1), contentMode: .fit)
            .frame(maxHeight: 300)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            HStack(spacing: 6) {
                Image(systemName: "hand.tap")
                Text("轻点画面播放实况效果；保存后可继续在系统相册中分享。")
            }
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.48))
        }
        .padding(16)
        .liquidGlassCard()
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(spacing: 10) {
            if isGenerating {
                ProgressView(value: min(max(generationProgress, 0), 1))
                    .tint(.accentColor)

                HStack(spacing: 8) {
                    Text(generationStatus)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.72))
                    Spacer(minLength: 0)
                    Text("\(Int(generationProgress * 100))%")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white.opacity(0.58))
                }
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
                        .frame(maxWidth: .infinity, minHeight: 48)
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
                        shareItem = LivePhotoShareItem(livePhoto: livePhoto)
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
                        .frame(maxWidth: .infinity, minHeight: 48)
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
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(.white.opacity(0.08))
                .frame(height: 0.5)
        }
    }

    // MARK: - Source Loading

    private func loadSourceVideo() async {
        isLoadingSource = true
        sourceLoadProgress = 0
        sourceError = nil
        generationError = nil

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
            let initialSelection = LivePhotoSelection(sourceDuration: info.duration)
            selection = initialSelection
            coverImage = nil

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
            playback.playRange()
            isLoadingSource = false
        } catch {
            if CameraHTTPSClient.isCancellation(error) || Task.isCancelled {
                return
            }
            sourceError = error.localizedDescription
            isLoadingSource = false
        }
    }

    private func refreshCoverPreview() async {
        guard let sourceURL, let selection else {
            coverImage = nil
            return
        }
        try? await Task.sleep(for: .milliseconds(80))
        guard !Task.isCancelled else {
            return
        }
        let image = await LivePhotoComposer.thumbnail(
            for: sourceURL,
            at: selection.cover,
            maxPixel: 360
        )
        guard !Task.isCancelled else {
            return
        }
        coverImage = image
    }

    // MARK: - Selection / Generation

    private func updateSelection(
        _ transform: (LivePhotoSelection) -> LivePhotoSelection
    ) {
        guard !isGenerating, !isPreparingLivePhoto, !isSaving,
              let current = selection else {
            return
        }
        let updated = transform(current)
        guard updated != current else {
            return
        }
        selection = updated
        playback.updateRange(start: updated.start, end: updated.end)
        discardGeneratedResultIfNeeded()
    }

    private func discardGeneratedResultIfNeeded() {
        guard prepared != nil || livePhoto != nil else {
            return
        }
        composer?.cleanup()
        composer = nil
        prepared = nil
        livePhoto = nil
        didSave = false
        generationError = nil
        generationProgress = 0
        generationStatus = ""
    }

    private func generateLivePhoto() {
        guard let sourceURL, let selection else {
            return
        }
        generationTask?.cancel()
        composer?.cleanup()

        let newComposer = LivePhotoComposer()
        composer = newComposer
        prepared = nil
        livePhoto = nil
        generationError = nil
        didSave = false
        isGenerating = true
        isPreparingLivePhoto = false
        generationProgress = 0.01
        generationStatus = "正在裁剪视频片段…"
        playback.pause()

        let snapshot = selection
        generationTask = Task {
            do {
                let result = try await newComposer.prepare(
                    sourceURL: sourceURL,
                    selection: snapshot
                ) { progress in
                    Task { @MainActor in
                        guard isGenerating else {
                            return
                        }
                        generationProgress = progress
                        generationStatus = statusText(for: progress)
                    }
                }
                guard !Task.isCancelled else {
                    throw CancellationError()
                }

                prepared = result
                isGenerating = false
                isPreparingLivePhoto = true
                generationProgress = 1
                generationStatus = "正在组装系统实况照片…"

                do {
                    let assembled = try await newComposer.makeLivePhoto(from: result)
                    guard !Task.isCancelled else {
                        return
                    }
                    livePhoto = assembled
                } catch {
                    if !Task.isCancelled {
                        generationError = error.localizedDescription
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
                newComposer.cleanup()
                if composer === newComposer {
                    composer = nil
                }
            }
        }
    }

    private func saveToPhotoLibrary(_ prepared: PreparedLivePhoto) {
        guard !isSaving, !didSave else {
            return
        }
        isSaving = true
        generationError = nil

        Task {
            do {
                try await albumService.importedStore.saveLivePhotoToPhotoLibrary(
                    imageURL: prepared.imageURL,
                    videoURL: prepared.videoURL
                )
                guard !Task.isCancelled else {
                    return
                }
                didSave = true
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch {
                if !Task.isCancelled {
                    generationError = error.localizedDescription
                }
            }
            isSaving = false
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
        let safe = max(0, seconds.isFinite ? seconds : 0)
        let minutes = Int(safe) / 60
        let remainder = safe - Double(minutes * 60)
        return String(format: "%d:%05.2f", minutes, remainder)
    }
}

// MARK: - Playback

/// 只循环播放所选片段的自定义播放器状态。
/// 使用 `AVPlayerLayer` 而非系统 `VideoPlayer`，避免系统控件允许用户拖到片段之外。
@MainActor
private final class LivePhotoPlaybackController: ObservableObject {
    let player = AVPlayer()

    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0

    private var timeObserver: Any?
    private var rangeStart: TimeInterval = 0
    private var rangeEnd: TimeInterval = 3
    private var isLoopingSeek = false

    init() {
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.05, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                self?.handleTimeUpdate(time)
            }
        }
    }

    func configure(url: URL, start: TimeInterval, end: TimeInterval) {
        rangeStart = max(0, start)
        rangeEnd = max(rangeStart + 0.01, end)
        currentTime = rangeStart
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        seek(to: rangeStart)
    }

    func updateRange(start: TimeInterval, end: TimeInterval) {
        rangeStart = max(0, start)
        rangeEnd = max(rangeStart + 0.01, end)
        if currentTime < rangeStart || currentTime > rangeEnd {
            seek(to: rangeStart)
        }
    }

    func playRange() {
        guard player.currentItem != nil else {
            return
        }
        if currentTime < rangeStart || currentTime >= rangeEnd - 0.02 {
            seek(to: rangeStart)
        }
        player.play()
        isPlaying = true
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

    func seek(to seconds: TimeInterval) {
        guard player.currentItem != nil else {
            currentTime = max(0, seconds)
            return
        }
        let safe = max(0, seconds.isFinite ? seconds : 0)
        currentTime = safe
        player.seek(
            to: CMTime(seconds: safe, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    func teardown() {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        pause()
        player.replaceCurrentItem(with: nil)
    }

    private func handleTimeUpdate(_ time: CMTime) {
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
        player.seek(
            to: CMTime(seconds: rangeStart, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] finished in
            Task { @MainActor in
                guard let self else {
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
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: PHLivePhotoView, context: Context) {
        uiView.livePhoto = livePhoto
        context.coordinator.view = uiView
    }
}

private struct LivePhotoShareItem: Identifiable {
    let id = UUID()
    let livePhoto: PHLivePhoto
}

private struct LivePhotoShareSheet: UIViewControllerRepresentable {
    let livePhoto: PHLivePhoto
    let onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: [livePhoto],
            applicationActivities: nil
        )
        controller.completionWithItemsHandler = { _, _, _, _ in
            DispatchQueue.main.async {
                onComplete()
            }
        }
        return controller
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController,
        context: Context
    ) {}
}
