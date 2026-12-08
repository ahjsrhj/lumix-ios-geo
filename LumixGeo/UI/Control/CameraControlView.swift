import SwiftUI
import UIKit

/// 「控制」Tab：纯 BLE 即连即控（快门 / Bulb 锁定 / 录像 / 机身遥测 / Wi-Fi 频段 / 对时）。
struct CameraControlView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.scenePhase) private var scenePhase

    @Binding var showingPairing: Bool
    @Binding var showingDiagnostics: Bool

    @Namespace private var shutterNamespace
    @State private var shutterDragOffset: CGFloat = 0
    @State private var bulbElapsed: TimeInterval = 0
    @State private var timerTask: Task<Void, Never>?
    @State private var isVideoPressed = false

    private let lockSlotThreshold: CGFloat = 56

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    GlassTopBar(
                        showingPairing: $showingPairing,
                        showingDiagnostics: $showingDiagnostics
                    )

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
                .padding(.bottom, 24)
            }
            .background(Color.clear.ignoresSafeArea())
            .navigationTitle("相机控制")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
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

    private var shutterCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            GlassCardHeader("遥控快门", systemImage: "camera.shutter.button") {
                Text(coordinator.controlService.state.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(shutterStateTint)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .liquidGlassCapsule(tint: shutterStateTint)
            }

            GlassEffectContainer(spacing: 18) {
                HStack(spacing: 18) {
                    videoButton
                    shutterButton
                    lockSlot
                }
                .frame(maxWidth: .infinity)
            }

            if coordinator.controlService.isBulbLocked {
                Label(
                    "Bulb 已锁定 \(formattedElapsed)",
                    systemImage: "timer"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .center)
            }

            if let lastError = coordinator.controlService.lastError {
                Label(lastError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            Text("点按拍照；按住并下滑到右侧锁槽可锁定 Bulb 长曝光 / 持续连拍。离开本页或退到后台时自动释放快门。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .liquidGlassCard()
    }

    private var shutterButton: some View {
        let service = coordinator.controlService
        return ZStack {
            Circle()
                .fill(Color.white.opacity(0.12))
                .frame(width: 120, height: 120)

            Circle()
                .strokeBorder(Color.white.opacity(0.85), lineWidth: 4)
                .frame(width: 104, height: 104)

            Circle()
                .fill(service.isBulbLocked ? Color.orange : Color.white)
                .frame(
                    width: 88 + min(abs(shutterDragOffset), 10),
                    height: 88 + min(abs(shutterDragOffset), 10)
                )
        }
        .glassEffect(.clear.interactive(), in: .circle)
        .glassEffectID("shutter", in: shutterNamespace)
        .offset(x: min(0, shutterDragOffset))
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let horizontal = value.translation.width
                    if abs(horizontal) > 4 {
                        shutterDragOffset = min(max(horizontal, 0), lockSlotThreshold + 12)
                    }
                    if !service.isShutterHeld {
                        service.pressShutter()
                    }
                    if shutterDragOffset >= lockSlotThreshold {
                        service.lockBulb()
                    }
                }
                .onEnded { _ in
                    let locked = service.isBulbLocked
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        shutterDragOffset = 0
                    }
                    if locked {
                        // Bulb 已锁定：保持 [0x04]，等待用户上滑解锁。
                        return
                    }
                    service.releaseShutter()
                }
        )
        .accessibilityLabel("快门")
        .accessibilityHint("点按拍照，按住并向右下滑动可锁定 Bulb 长曝光")
    }

    private var lockSlot: some View {
        VStack(spacing: 6) {
            Image(systemName: coordinator.controlService.isBulbLocked ? "lock.fill" : "lock.open")
                .font(.title3.weight(.semibold))
            Text(coordinator.controlService.isBulbLocked ? "已锁定" : "锁槽")
                .font(.caption2)
        }
        .foregroundStyle(coordinator.controlService.isBulbLocked ? .orange : .secondary)
        .frame(width: 62, height: 62)
        .liquidGlassCapsule(
            tint: coordinator.controlService.isBulbLocked ? .orange : nil
        )
        .glassEffectID("bulbLock", in: shutterNamespace)
        .onTapGesture {
            coordinator.controlService.unlockBulb()
        }
        .accessibilityLabel("Bulb 锁定槽")
    }

    private var videoButton: some View {
        Button {
            isVideoPressed.toggle()
            if isVideoPressed {
                coordinator.controlService.pressVideo()
            } else {
                coordinator.controlService.releaseVideo()
            }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: isVideoPressed ? "stop.circle.fill" : "record.circle")
                    .font(.title2.weight(.semibold))
                Text(isVideoPressed ? "停止" : "录像")
                    .font(.caption2)
            }
            .foregroundStyle(isVideoPressed ? .red : .primary)
            .frame(width: 62, height: 62)
        }
        .buttonStyle(.plain)
        .liquidGlassCapsule(tint: isVideoPressed ? .red : nil)
        .glassEffectID("video", in: shutterNamespace)
        .accessibilityLabel(isVideoPressed ? "停止录像" : "开始录像")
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
                            Text(slot.name)
                                .font(.caption.weight(.semibold))
                            Text(slot.isInserted ? "已插入" : "空")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .foregroundStyle(slot.isInserted ? .primary : .secondary)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                        .liquidGlassCapsule(
                            tint: slot.isInserted ? .green : nil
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
            .buttonStyle(.bordered)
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
            .buttonStyle(.bordered)
            .disabled(coordinator.connectionState != .ready)

            if let properties = coordinator.controlService.shutterCommandProperties {
                Text("快门特征属性：\(properties)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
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
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding()
        .liquidGlassCard()
    }

    private var waitingCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("等待相机连接", systemImage: "antenna.radiowaves.left.and.right")
            Text("当前状态：\(coordinator.connectionStateText)。遥控能力需要蓝牙握手完成后才可用。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button {
                coordinator.reconnectNow()
            } label: {
                Label("重新连接", systemImage: "bolt.horizontal")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .liquidGlassCard()
    }

    // MARK: - 辅助

    private var shutterStateTint: Color {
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
                try? await Task.sleep(nanoseconds: 500_000_000)
                bulbElapsed = coordinator.controlService.bulbElapsed
            }
        }
    }

    private func stopTimer() {
        timerTask?.cancel()
        timerTask = nil
    }
}
