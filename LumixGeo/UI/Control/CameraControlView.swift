import SwiftUI
import UIKit

/// 「控制」Tab：纯 BLE 即连即控（快门 / Bulb 锁定 / 录像 / 机身遥测 / Wi-Fi 频段 / 对时）。
struct CameraControlView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(LiveViewFeature.defaultsKey) private var isLiveViewFeatureEnabled = false

    @Binding var showingPairing: Bool
    @Binding var showingDiagnostics: Bool

    @Namespace private var shutterNamespace
    @State private var shutterDragOffset: CGFloat = 0
    /// 本次拖动是否已判定为纵向滚动或横向回退（避免误触发快门）。
    @State private var shutterGestureYielded = false
    @State private var shutterDragEngaged = false
    @State private var bulbElapsed: TimeInterval = 0
    @State private var timerTask: Task<Void, Never>?

    private let lockSlotThreshold: CGFloat = 56
    private let dragEngageThreshold: CGFloat = 12

    @ScaledMetric(relativeTo: .body) private var shutterOuterSize: CGFloat = 108
    @ScaledMetric(relativeTo: .body) private var shutterRingSize: CGFloat = 94
    @ScaledMetric(relativeTo: .body) private var shutterCoreSize: CGFloat = 78
    @ScaledMetric(relativeTo: .body) private var sideButtonSize: CGFloat = 60

    var body: some View {
        NavigationStack {
            ZStack {
                NightShootingCanvas()

                ScrollView {
                    VStack(spacing: 16) {
                        // 方案 A：独立挂载在顶层 VStack，保证 BLE 短暂抖动切到 waitingCard 时不销毁 LiveViewCard 与画布。
                        if coordinator.isPaired && isLiveViewFeatureEnabled {
                            LiveViewCard(service: coordinator.liveViewService)
                        }

                        if !coordinator.isPaired {
                            notPairedCard
                        } else if coordinator.connectionState != .ready {
                            waitingCard
                        } else {
                            shutterCard
                            telemetryCard
                            configurationCard
                        }
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .environment(\.colorScheme, .dark)
            .safeAreaInset(edge: .top) {
                GlassTopBar(
                    showingPairing: $showingPairing,
                    showingDiagnostics: $showingDiagnostics
                )
                .padding(.horizontal)
                .padding(.top, 6)
                .padding(.bottom, 4)
            }
            .navigationTitle("相机控制")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .animation(.snappy, value: coordinator.connectionState)
            .animation(.snappy, value: coordinator.controlService.state)
            .animation(.snappy, value: coordinator.controlService.isBulbLocked)
            .animation(.snappy, value: coordinator.controlService.isRecording)
            .announceOnChange(of: coordinator.controlService.lastError) {
                "遥控错误：\($0)"
            }
            .onAppear {
                coordinator.controlService.arm()
            }
            .onDisappear {
                // 离开页面必须兜底释放快门状态。
                coordinator.controlService.disarmIfNeeded()
                stopTimer()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    coordinator.controlService.disarmIfNeeded()
                    stopTimer()
                }
            }
            .onChange(of: coordinator.controlService.isBulbLocked) { _, locked in
                if locked {
                    startTimer()
                } else {
                    stopTimer()
                }
            }
        }
    }

    // MARK: - 快门主控区

    private var canOperateShutter: Bool {
        coordinator.controlService.state.isArmed || coordinator.isWiFiRemoteControlReady
    }

    private var shutterStatusTitle: String {
        let service = coordinator.controlService
        if coordinator.isWiFiRemoteControlReady && !service.isBulbLocked && !service.isShutterHeld {
            return "Wi-Fi 遥控就绪"
        }
        return service.state.displayName
    }

    private var shutterCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            GlassCardHeader("遥控快门", systemImage: "camera.shutter.button") {
                Text(shutterStatusTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(shutterStateTint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(shutterStateTint.opacity(0.18), in: .capsule)
                    .accessibilityLabel("遥控状态：\(shutterStatusTitle)")
            }

            // 保持录像 - 快门 - 锁槽水平排列，确保向右拖入锁槽方向始终与布局一致。
            GlassEffectContainer(spacing: 16) {
                HStack(spacing: 16) {
                    videoButton
                    shutterButton
                    lockSlot
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.vertical, 4)

            if coordinator.controlService.isBulbLocked {
                Label(
                    "Bulb 长曝光锁定中 · \(formattedElapsed)",
                    systemImage: "timer"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .center)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .accessibilityLabel("Bulb 已锁定")
                .accessibilityValue(formattedElapsed)
            }

            if let lastError = coordinator.controlService.lastError {
                Label(lastError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("轻点快门拍照；向右拖入锁槽或直接点击右侧锁槽开启 Bulb 长曝光。离开页面或切到后台时自动释放。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .liquidGlassCard()
    }

    private var shutterButton: some View {
        let service = coordinator.controlService
        let boundedOuter = min(shutterOuterSize, 128)
        let boundedRing = min(shutterRingSize, 112)
        let boundedCore = min(shutterCoreSize, 94)

        return ZStack {
            Circle()
                .fill(.white.opacity(0.06))
                .frame(width: boundedOuter, height: boundedOuter)

            Circle()
                .strokeBorder(
                    service.isBulbLocked
                        ? Color.orange.opacity(0.9)
                        : Color.white.opacity(0.8),
                    lineWidth: 3.5
                )
                .frame(width: boundedRing, height: boundedRing)

            Circle()
                .fill(
                    service.isBulbLocked
                        ? Color.orange
                        : (service.isShutterHeld ? Color.white.opacity(0.65) : Color.white.opacity(0.92))
                )
                .frame(
                    width: boundedCore + min(abs(shutterDragOffset) * 0.14, 8),
                    height: boundedCore + min(abs(shutterDragOffset) * 0.14, 8)
                )
                .shadow(
                    color: (service.isBulbLocked ? Color.orange : Color.white).opacity(0.25),
                    radius: 10
                )
        }
        .liquidGlassCircle(
            tint: service.isBulbLocked ? .orange : nil,
            clear: true,
            interactive: canOperateShutter
        )
        .glassEffectID("shutter", in: shutterNamespace)
        .offset(x: shutterDragOffset)
        .opacity(canOperateShutter ? 1 : 0.52)
        .contentShape(Circle())
        .onTapGesture {
            triggerSingleShot()
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: dragEngageThreshold)
                .onChanged { value in
                    guard canOperateShutter else {
                        shutterGestureYielded = true
                        return
                    }
                    if !shutterDragEngaged {
                        // 纵向位移占优时让位给 ScrollView，绝不触发 [0x04]。
                        if abs(value.translation.height) >= abs(value.translation.width) {
                            shutterGestureYielded = true
                            return
                        }
                        guard value.translation.width > 0 else {
                            shutterGestureYielded = true
                            return
                        }
                        shutterDragEngaged = true
                        if !service.isShutterHeld {
                            service.pressShutter()
                        }
                    }

                    guard shutterDragEngaged, !shutterGestureYielded else {
                        return
                    }
                    let horizontal = max(0, value.translation.width)
                    shutterDragOffset = min(horizontal, lockSlotThreshold + 12)
                    if shutterDragOffset >= lockSlotThreshold {
                        service.lockBulb()
                    }
                }
                .onEnded { _ in
                    let engaged = shutterDragEngaged
                    let yielded = shutterGestureYielded
                    let locked = service.isBulbLocked
                    shutterDragEngaged = false
                    shutterGestureYielded = false
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        shutterDragOffset = 0
                    }
                    guard engaged, !yielded, !locked else {
                        return
                    }
                    service.releaseShutter()
                }
        )
        .accessibilityLabel("快门")
        .accessibilityValue(service.state.displayName)
        .accessibilityHint("轻点拍照；向右拖动或使用转子操作锁定 Bulb 长曝光")
        .accessibilityAddTraits(.isButton)
        // 手势必须有非手势等价操作，否则 VoiceOver 用户无法锁定 Bulb。
        .accessibilityAction(named: Text("拍一张")) {
            triggerSingleShot()
        }
        .accessibilityAction(named: Text("锁定 Bulb 长曝光")) {
            service.pressShutter()
            service.lockBulb()
        }
        .accessibilityAction(named: Text("解除 Bulb 锁定")) {
            service.unlockBulb()
        }
    }

    private var lockSlot: some View {
        let service = coordinator.controlService
        let boundedSize = min(sideButtonSize, 72)

        return Button {
            if service.isBulbLocked {
                service.unlockBulb()
            } else {
                service.pressShutter()
                service.lockBulb()
            }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: service.isBulbLocked ? "lock.fill" : "lock.open")
                    .font(.title3.weight(.semibold))
                Text(service.isBulbLocked ? "已锁定" : "Bulb")
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(service.isBulbLocked ? Color.orange : Color.secondary)
            .frame(width: boundedSize, height: boundedSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canOperateShutter)
        .liquidGlassCircle(
            tint: service.isBulbLocked ? .orange : nil,
            interactive: canOperateShutter
        )
        .glassEffectID("bulbLock", in: shutterNamespace)
        .opacity(canOperateShutter ? 1 : 0.5)
        .accessibilityLabel("Bulb 锁定槽")
        .accessibilityValue(service.isBulbLocked ? "已锁定" : "未锁定")
        .accessibilityHint(service.isBulbLocked ? "点此解除长曝光" : "点此锁定 Bulb 长曝光")
    }

    private var videoButton: some View {
        let service = coordinator.controlService
        let boundedSize = min(sideButtonSize, 72)

        return Button {
            service.toggleVideo()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: service.isRecording ? "stop.circle.fill" : "record.circle")
                    .font(.title2.weight(.semibold))
                Text(service.isRecording ? "停止" : "录像")
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(service.isRecording ? Color.red : Color.primary)
            .frame(width: boundedSize, height: boundedSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canOperateShutter)
        .liquidGlassCircle(
            tint: service.isRecording ? .red : nil,
            interactive: canOperateShutter
        )
        .glassEffectID("video", in: shutterNamespace)
        .opacity(canOperateShutter ? 1 : 0.5)
        .accessibilityLabel(service.isRecording ? "停止录像" : "开始录像")
        .accessibilityValue(service.isRecording ? "录制中" : "未录制")
    }

    // MARK: - 机身与镜头遥测

    private var telemetryCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("机身与镜头", systemImage: "camera.fill")

            GlassStatusRow(
                title: "机身",
                value: coordinator.cameraModelText ?? "未读取",
                systemImage: "camera"
            )
            if let serial = coordinator.pairedCamera?.serialNumber {
                GlassStatusRow(
                    title: "序列号",
                    value: serial,
                    systemImage: "number"
                )
            }
            GlassStatusRow(
                title: "镜头",
                value: coordinator.sessionManager.lensIdentity.name ?? "未安装或未识别镜头",
                systemImage: "camera.macro"
            )
            if let lensFirmware = coordinator.sessionManager.lensIdentity.firmwareVersion {
                GlassStatusRow(
                    title: "镜头固件",
                    value: lensFirmware,
                    systemImage: "gearshape"
                )
            }
            if let lensSerial = coordinator.sessionManager.lensIdentity.serialNumber {
                GlassStatusRow(
                    title: "镜头序列号",
                    value: lensSerial,
                    systemImage: "number"
                )
            }

            Divider()

            Text("存储卡槽")
                .font(.subheadline.weight(.semibold))

            if coordinator.sessionManager.sdCardSlots.isEmpty {
                Text("尚未读取到卡槽状态。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 10) {
                    ForEach(coordinator.sessionManager.sdCardSlots) { slot in
                        VStack(spacing: 4) {
                            Image(systemName: slot.isInserted ? "memorychip.fill" : "memorychip")
                                .font(.title3)
                                .foregroundStyle(slot.isInserted ? Color.green : Color.secondary)
                            Text(slot.name)
                                .font(.caption.weight(.semibold))
                            Text(slot.isInserted ? "已插入" : "空")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .foregroundStyle(slot.isInserted ? Color.primary : Color.secondary)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                        .background(
                            slot.isInserted
                                ? Color.green.opacity(0.14)
                                : Color.white.opacity(0.06),
                            in: LiquidGlass.innerShape
                        )
                        .overlay {
                            LiquidGlass.innerShape
                                .strokeBorder(
                                    slot.isInserted
                                        ? Color.green.opacity(0.35)
                                        : Color.white.opacity(0.12),
                                    lineWidth: 0.75
                                )
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(
                            "\(slot.name) 卡槽，\(slot.isInserted ? "已插入" : "空")"
                        )
                    }
                }
            }

            Button {
                coordinator.sessionManager.refreshControlTelemetry()
            } label: {
                Label("刷新遥测", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        }
        .padding()
        .liquidGlassCard()
    }

    // MARK: - 快捷蓝牙配置

    private var configurationCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            GlassCardHeader("快捷配置", systemImage: "slider.horizontal.3")

            VStack(alignment: .leading, spacing: 8) {
                Text("Wi-Fi 频段")
                    .font(.subheadline.weight(.semibold))

                Picker(
                    "Wi-Fi 频段",
                    selection: Binding(
                        get: {
                            coordinator.sessionManager.wifiFrequencyBand
                                ?? .band24GHz
                        },
                        set: { band in
                            coordinator.sessionManager.setWiFiFrequencyBand(band)
                        }
                    )
                ) {
                    ForEach(LumixWiFiFrequencyBand.allCases) { band in
                        Text(band.displayName).tag(band)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(coordinator.wifiManager.isReady)
                .accessibilityHint(
                    coordinator.wifiManager.isReady ? "相机 Wi-Fi 已连接，频段不可更改" : ""
                )

                if coordinator.wifiManager.isReady {
                    Text("相机 Wi-Fi 已连接，频段不可更改。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if let destination = coordinator.sessionManager.cameraDestination {
                    Text("相机地区码：\(destination)（部分频段受地区限制）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            Button {
                coordinator.sendCameraTimeNow()
            } label: {
                Label("一键校准相机时间", systemImage: "clock.arrow.circlepath")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .disabled(coordinator.connectionState != .ready)

#if DEBUG
            if let properties = coordinator.controlService.shutterCommandProperties {
                Text("快门特征属性：\(properties)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
#endif
        }
        .padding()
        .liquidGlassCard()
    }

    // MARK: - 占位

    private var notPairedCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("尚未绑定相机", systemImage: "camera.badge.ellipsis")
            Text("请先在「配件」中绑定 LUMIX 相机，再使用遥控与遥测能力。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button {
                showingPairing = true
            } label: {
                Label("打开配件", systemImage: "plus.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
        }
        .padding()
        .liquidGlassCard()
    }

    private var waitingCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("等待相机连接", systemImage: "antenna.radiowaves.left.and.right")

            HStack(spacing: 10) {
                if coordinator.connectionState.isHandshaking {
                    ProgressView()
                        .accessibilityHidden(true)
                }
                Text("当前状态：\(coordinator.connectionStateText)。遥控能力需要蓝牙握手完成后才可用。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("当前状态：\(coordinator.connectionStateText)")

            Button {
                coordinator.reconnectNow()
            } label: {
                Label(
                    coordinator.isYieldingConnection ? "立即恢复连接" : "重新连接相机",
                    systemImage: "bolt.horizontal"
                )
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .disabled(coordinator.connectionState.isHandshaking)
        }
        .padding()
        .liquidGlassCard()
    }

    // MARK: - 辅助

    private func triggerSingleShot() {
        coordinator.controlService.triggerSingleShot()
    }

    private var shutterStateTint: Color {
        if coordinator.isWiFiRemoteControlReady && !coordinator.controlService.isBulbLocked {
            return .green
        }
        switch coordinator.controlService.state {
        case .armed, .pressingShutter:
            return .green
        case .bulbLocked:
            return .orange
        case .error:
            return .red
        case .armingStep1, .armingStep2, .disarming:
            return .blue
        case .idle:
            return .secondary
        }
    }

    private var formattedElapsed: String {
        let total = Int(bulbElapsed)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private func startTimer() {
        stopTimer()
        bulbElapsed = 0
        timerTask = Task { @MainActor in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    break
                }
                bulbElapsed = coordinator.controlService.bulbElapsed
            }
        }
    }

    private func stopTimer() {
        timerTask?.cancel()
        timerTask = nil
    }
}
