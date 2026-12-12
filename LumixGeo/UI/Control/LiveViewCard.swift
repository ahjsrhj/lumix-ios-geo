import SwiftUI

/// 控制页实时监看卡片。
///
/// 设计约束：
/// - 只通过 `@ObservedObject` 观察 `CameraLiveViewService` 的低频状态与诊断摘要，
///   高频视频帧由 `CALayerLiveViewFrameSink` 直写图层，不进入 SwiftUI 重绘链路；
/// - 与 `waitingCard` 去重：BLE 与 Wi-Fi 都未就绪时只保留一行极简只读状态，不重复展示握手细节；
/// - 建链、手动入网续跑、断开 Wi-Fi 与失败重试都使用协调器 / 服务的显式入口，
///   避免视图层自行拼装半截状态机。
struct LiveViewCard: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @ObservedObject var service: CameraLiveViewService

    @State private var showsDiagnostics = false
    @State private var showingDisconnectConfirmation = false
    /// 最近一次触摸对焦的视图坐标与可见态（用于展示瞬时对焦框反馈）。
    @State private var focusIndicatorPoint: CGPoint?
    @State private var focusIndicatorSuccess: Bool?
    @State private var hasActiveTouchAF = false
    @State private var focusIndicatorHideTask: Task<Void, Never>?

    /// 固定 16:9 容器，避免不同帧尺寸或横竖拍切换时卡片高度跳动；
    /// 3:2 等其它比例由 `CALayer.contentsGravity == .resizeAspect` 在容器内居中留边。
    private let canvasAspectRatio: CGFloat = 16.0 / 9.0

    init(service: CameraLiveViewService) {
        self.service = service
    }

    var body: some View {
        Group {
            if !coordinator.wifiManager.isReady && !coordinator.sessionManager.isReady {
                collapsedUnavailableRow
            } else {
                card
            }
        }
        .animation(.snappy, value: coordinator.wifiManager.state)
        .animation(.snappy, value: service.state)
    }

    // MARK: - 卡片骨架

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("实时监看", systemImage: "video.fill") {
                HStack(spacing: 8) {
                    headerStatusBadge
                    if coordinator.wifiManager.isReady {
                        disconnectWiFiButton
                    }
                }
            }

            cardContent
        }
        .padding()
        .liquidGlassCard()
    }

    @ViewBuilder
    private var cardContent: some View {
        if !coordinator.wifiManager.isReady {
            wifiSetupContent
        } else {
            switch service.state {
            case .idle, .waitingWiFi:
                compactProgressRow(text: "正在准备实时监看…")
            case .blockedByAlbumTransfer:
                blockedByAlbumContent
            case .startingStream, .requestingPort, .stopping:
                compactProgressRow(text: progressText)
            case .receiving, .stalled:
                canvasContent
            case .failed(let reason):
                failedContent(reason)
            }
        }
    }

    // MARK: - 状态一：BLE 与 Wi-Fi 均未就绪

    /// 折叠为极简只读状态行，只提示监看暂不可用，不重复 `waitingCard` 的握手详情。
    private var collapsedUnavailableRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "video.slash")
                .font(.body.weight(.semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 2) {
                Text("实时监看")
                    .font(.subheadline.weight(.semibold))
                Text("蓝牙未就绪")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Text("等待连接")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.white.opacity(0.08), in: .capsule)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .liquidGlassCard()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("实时监看不可用，蓝牙未就绪，等待连接")
    }

    // MARK: - 状态二：Wi-Fi 未就绪

    @ViewBuilder
    private var wifiSetupContent: some View {
        if isWiFiConnectInFlight {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ProgressView()
                        .accessibilityHidden(true)
                    Text(coordinator.wifiManager.state.displayName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(coordinator.wifiManager.state.displayName)

                connectWiFiButton
                    .disabled(true)
            }
        } else if coordinator.wifiManager.state == .manualJoinRequired {
            VStack(alignment: .leading, spacing: 10) {
                Text("请先在系统设置中加入相机热点，然后回到这里继续。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    coordinator.wifiManager.resumeAfterManualJoin()
                } label: {
                    Label("我已加入热点，继续连接", systemImage: "checkmark.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .accessibilityHint("继续探测相机地址并完成鉴权")
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if let status = wifiUnavailableStatus {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(
                            coordinator.wifiManager.isFailedState ? Color.orange : Color.secondary
                        )
                        .fixedSize(horizontal: false, vertical: true)
                }

                connectWiFiButton
            }
        }
    }

    private var connectWiFiButton: some View {
        Button {
            coordinator.connectCameraWiFi()
        } label: {
            Label("连接相机 Wi-Fi", systemImage: "wifi")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.large)
        .disabled(isWiFiConnectInFlight)
        .accessibilityHint("通过蓝牙让相机开启 Wi-Fi 并自动加入热点")
    }

    private var isWiFiConnectInFlight: Bool {
        switch coordinator.wifiManager.state {
        case .readingCredentials, .requestingAP, .joiningHotspot, .probingGateway, .authenticating:
            return true
        case .idle, .manualJoinRequired, .ready, .linkLost, .failed:
            return false
        }
    }

    private var wifiUnavailableStatus: String? {
        switch coordinator.wifiManager.state {
        case .idle:
            return "连接相机 Wi-Fi 后可显示实时画面。"
        case .linkLost:
            return "相机连接已中断，请重新连接。"
        case .failed(let message):
            return message
        default:
            return nil
        }
    }

    // MARK: - 状态三：相册占用

    private var blockedByAlbumContent: some View {
        Label {
            Text("相册正在传输，完成后自动恢复监看")
        } icon: {
            Image(systemName: "arrow.triangle.2.circlepath")
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: - 状态四：启动 / 请求端口 / 停止

    private func compactProgressRow(text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
    }

    private var progressText: String {
        switch service.state {
        case .startingStream:
            return "正在切换相机到监看模式…"
        case .requestingPort:
            return "正在协商监看端口…"
        case .stopping:
            return "正在停止实时监看…"
        default:
            return "正在准备实时监看…"
        }
    }

    // MARK: - 状态五：接收中 / 画面暂停

    private var canvasContent: some View {
        ZStack {
            Color.black

            GeometryReader { proxy in
                LiveViewCanvasView(sink: service.frameSink)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture()
                            .onEnded { value in
                                handleCanvasTap(at: value.location, in: proxy.size)
                            }
                    )

                if let point = focusIndicatorPoint {
                    focusReticleView
                        .position(point)
                        .allowsHitTesting(false)
                        .transition(.opacity.combined(with: .scale(scale: 1.15)))
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    if showsDiagnostics {
                        diagnosticsOverlay
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    } else if hasActiveTouchAF {
                        resetTouchAFButton
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    }

                    Spacer(minLength: 0)

                    diagnosticsToggleButton
                }

                Spacer(minLength: 0)

                if service.state == .stalled {
                    HStack {
                        Spacer(minLength: 0)
                        pausedPill
                        Spacer(minLength: 0)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .padding(10)
        }
        .aspectRatio(canvasAspectRatio, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .clipShape(LiquidGlass.innerShape)
        .overlay {
            LiquidGlass.innerShape
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
        }
        .onChange(of: service.state) { _, newState in
            if newState != .receiving && newState != .stalled {
                focusIndicatorHideTask?.cancel()
                focusIndicatorPoint = nil
                focusIndicatorSuccess = nil
                hasActiveTouchAF = false
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("实时监看画面")
        .accessibilityHint("轻点画面任意位置触发触摸对焦")
        .accessibilityValue(service.state == .stalled ? "画面暂停" : "正在接收画面")
    }

    private var focusReticleView: some View {
        let tint: Color = switch focusIndicatorSuccess {
        case true:
            .green
        case false:
            .red
        case nil:
            .yellow
        }

        return RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(tint, lineWidth: 2)
            .frame(width: 54, height: 54)
            .shadow(color: .black.opacity(0.45), radius: 3)
    }

    private var resetTouchAFButton: some View {
        Button {
            Task { @MainActor in
                _ = await service.releaseTouchAF()
                focusIndicatorHideTask?.cancel()
                withAnimation(.snappy) {
                    focusIndicatorPoint = nil
                    focusIndicatorSuccess = nil
                    hasActiveTouchAF = false
                }
            }
        } label: {
            Label("复位对焦", systemImage: "viewfinder")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .liquidGlassClearCapsule(interactive: true)
        .accessibilityLabel("复位触摸对焦")
    }

    private func handleCanvasTap(at location: CGPoint, in containerSize: CGSize) {
        guard service.isActiveForRemoteCommands,
              let mapping = service.frameSink.touchAFMapping(for: location, in: containerSize) else {
            return
        }

        focusIndicatorHideTask?.cancel()
        withAnimation(.snappy(duration: 0.18)) {
            focusIndicatorPoint = mapping.clampedViewPoint
            focusIndicatorSuccess = nil
            hasActiveTouchAF = true
        }

        Task { @MainActor in
            let ok = await service.triggerTouchAF(
                normalizedX: mapping.normalized.x,
                normalizedY: mapping.normalized.y
            )
            guard !Task.isCancelled else {
                return
            }
            withAnimation(.snappy(duration: 0.18)) {
                focusIndicatorSuccess = ok
            }
            focusIndicatorHideTask?.cancel()
            focusIndicatorHideTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled else {
                    return
                }
                withAnimation(.easeOut(duration: 0.25)) {
                    focusIndicatorPoint = nil
                }
            }
        }
    }

    private var diagnosticsOverlay: some View {
        Text(service.diagnosticsSummary.isEmpty ? "暂无诊断信息" : service.diagnosticsSummary)
            .font(.caption2.monospaced())
            .foregroundStyle(.white.opacity(0.92))
            .lineLimit(8)
            .multilineTextAlignment(.leading)
            .padding(8)
            .frame(maxWidth: 280, alignment: .leading)
            .background(
                Color.black.opacity(0.58),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
            }
            .accessibilityLabel("监看诊断信息")
            .accessibilityValue(
                service.diagnosticsSummary.isEmpty ? "暂无诊断信息" : service.diagnosticsSummary
            )
    }

    private var diagnosticsToggleButton: some View {
        Button {
            withAnimation(.snappy) {
                showsDiagnostics.toggle()
            }
        } label: {
            Image(systemName: showsDiagnostics ? "info.circle.fill" : "info.circle")
                .font(.caption.weight(.semibold))
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .liquidGlassCircle(interactive: true)
        .accessibilityLabel(showsDiagnostics ? "隐藏监看诊断信息" : "显示监看诊断信息")
    }

    private var pausedPill: some View {
        Label("画面暂停", systemImage: "pause.fill")
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .liquidGlassClearCapsule(tint: .orange)
            .accessibilityLabel("画面暂停")
    }

    // MARK: - 状态六：失败

    private func failedContent(_ reason: LiveViewFailureReason) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(reason.displayMessage, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                service.retry()
            } label: {
                Label("重试", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .accessibilityHint("重新启动实时监看")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 卡片头部

    private var headerStatusBadge: some View {
        Text(headerStatusText)
            .font(.caption.weight(.semibold))
            .foregroundStyle(headerStatusTint)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(headerStatusTint.opacity(0.18), in: .capsule)
            .accessibilityLabel("实时监看状态：\(headerStatusText)")
    }

    private var disconnectWiFiButton: some View {
        Button {
            showingDisconnectConfirmation = true
        } label: {
            Label(
                coordinator.isDisconnectingCameraWiFi ? "断开中…" : "断开 Wi-Fi",
                systemImage: "wifi.slash"
            )
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
        }
        .buttonStyle(.glass)
        .controlSize(.small)
        .disabled(coordinator.isDisconnectingCameraWiFi)
        .accessibilityLabel("断开相机 Wi-Fi")
        .accessibilityHint("停止实时监看并断开相机 Wi-Fi")
        .confirmationDialog(
            "断开相机 Wi-Fi？",
            isPresented: $showingDisconnectConfirmation,
            titleVisibility: .visible
        ) {
            Button("断开 Wi-Fi", role: .destructive) {
                coordinator.disconnectCameraAlbum()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将停止实时监看并断开相机热点，随后自动恢复蓝牙定位同步。")
        }
    }

    private var headerStatusText: String {
        guard coordinator.wifiManager.isReady else {
            switch coordinator.wifiManager.state {
            case .readingCredentials, .requestingAP, .joiningHotspot, .probingGateway, .authenticating:
                return "正在连接 Wi-Fi"
            case .manualJoinRequired:
                return "等待手动入网"
            case .failed:
                return "Wi-Fi 连接失败"
            case .linkLost:
                return "Wi-Fi 已断开"
            case .idle, .ready:
                return "Wi-Fi 未连接"
            }
        }
        return liveViewStateLabel
    }

    private var headerStatusTint: Color {
        guard coordinator.wifiManager.isReady else {
            switch coordinator.wifiManager.state {
            case .manualJoinRequired:
                return .orange
            case .failed, .linkLost:
                return .red
            default:
                return .blue
            }
        }

        switch service.state {
        case .idle, .waitingWiFi:
            return .secondary
        case .blockedByAlbumTransfer, .stalled:
            return .orange
        case .startingStream, .requestingPort, .stopping:
            return .blue
        case .receiving:
            return .green
        case .failed:
            return .red
        }
    }

    private var liveViewStateLabel: String {
        switch service.state {
        case .idle:
            return "待启动"
        case .waitingWiFi:
            return "等待 Wi-Fi"
        case .blockedByAlbumTransfer:
            return "相册传输中"
        case .startingStream:
            return "正在启动"
        case .requestingPort:
            return "正在获取端口"
        case .receiving:
            return "监看中"
        case .stalled:
            return "画面暂停"
        case .stopping:
            return "正在停止"
        case .failed:
            return "异常"
        }
    }
}
