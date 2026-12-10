import CoreLocation
import SwiftUI
import UIKit

/// 「定位」Tab：完整保留 v0.6.1 的定位同步能力，升级为环境光影画布 + 悬浮玻璃顶栏 + 材质卡片。
struct LocationTabView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    @Binding var showingPairing: Bool
    @Binding var showingDiagnostics: Bool

    @State private var showingYieldConfirmation = false
    @ScaledMetric(relativeTo: .title3) private var badgeSize: CGFloat = 88

    var body: some View {
        NavigationStack {
            ZStack {
                GlassAmbientCanvas()

                ScrollView {
                    VStack(spacing: 16) {
                        header

                        if coordinator.locationAuthorization != .authorizedAlways {
                            permissionBanner
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        if let lastError = coordinator.lastError {
                            errorBanner(lastError)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        statusCard

                        if coordinator.isPaired {
                            syncCard
                            settingsCard
                        } else {
                            setupCard
                        }

                        tipsCard
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .safeAreaInset(edge: .top) {
                GlassTopBar(
                    showingPairing: $showingPairing,
                    showingDiagnostics: $showingDiagnostics
                )
                .padding(.horizontal)
                .padding(.top, 6)
                .padding(.bottom, 4)
            }
            .navigationTitle("Lumix Geo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .animation(.snappy, value: coordinator.locationAuthorization)
            .animation(.snappy, value: coordinator.lastError)
            .animation(.snappy, value: coordinator.isPaired)
            .animation(.snappy, value: coordinator.isYieldingConnection)
            .announceOnChange(of: coordinator.lastError) { "错误：\($0)" }
            .confirmationDialog(
                "让出蓝牙连接？",
                isPresented: $showingYieldConfirmation,
                titleVisibility: .visible
            ) {
                Button("让出 15 分钟", role: .destructive) {
                    coordinator.pauseConnectionForTransfer(minutes: 15)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("蓝牙将断开，GPS 同步暂停 15 分钟，到期后后台自动恢复。")
            }
            .sensoryFeedback(.selection, trigger: coordinator.syncEnabled)
            .sensoryFeedback(.selection, trigger: coordinator.powerMode)
        }
    }

    private var header: some View {
        let isSyncing = coordinator.gpsState == .syncing

        return VStack(spacing: 12) {
            ZStack {
                Image(systemName: "location.viewfinder")
                    .font(.system(size: badgeSize * 0.46, weight: .medium))
                    .foregroundStyle(isSyncing ? Color.accentColor : Color.primary)
                    .symbolEffect(.pulse, isActive: isSyncing)
                    .frame(width: badgeSize, height: badgeSize)
                    // 保持玻璃底圆通透，仅用图标主色与外圈微弱描边体现同步中状态，避免整块实心绿盖住图标。
                    .liquidGlassCircle()
                    .overlay {
                        if isSyncing {
                            Circle()
                                .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1.5)
                        }
                    }
            }

            Text("LUMIX 地理信息同步")
                .font(.title3.weight(.semibold))

            Text("相机未连接时保持定位完全关闭，连接后再按需同步坐标。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("当前状态", systemImage: "waveform.path.ecg")

            GlassStatusRow(
                title: "相机",
                value: coordinator.cameraStatusText,
                systemImage: "camera"
            )
            GlassStatusRow(
                title: "蓝牙",
                value: coordinator.bluetoothStateText,
                systemImage: "antenna.radiowaves.left.and.right"
            )
            GlassStatusRow(
                title: "连接",
                value: coordinator.connectionStateText,
                systemImage: "link"
            )
            GlassStatusRow(
                title: "GPS",
                value: coordinator.gpsStateText,
                systemImage: coordinator.gpsState == .syncing
                    ? "location.fill"
                    : "location.slash"
            )

            if let model = coordinator.cameraModelText {
                Divider()
                GlassStatusRow(
                    title: "机型 / 固件",
                    value: model,
                    systemImage: "info.circle"
                )
            }
        }
        .padding()
        .liquidGlassCard()
    }

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("添加相机", systemImage: "camera.badge.ellipsis")

            Text("通过蓝牙扫描绑定 LUMIX 相机。绑定后无需常驻定位，即使 App 在后台，相机开机也会由系统蓝牙守护进程自动唤醒连接。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Button {
                showingPairing = true
            } label: {
                Label("添加 LUMIX 相机", systemImage: "plus.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
        }
        .padding()
        .liquidGlassCard()
    }

    private var syncCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle(
                isOn: Binding(
                    get: { coordinator.syncEnabled },
                    set: { coordinator.setSyncEnabled($0) }
                )
            ) {
                Label("定位自动同步", systemImage: "location.fill")
                    .font(.headline)
            }

            GlassStatusRow(
                title: "相机端 GPS",
                value: coordinator.cameraGPSEnabled ? "已请求开启" : "未开启",
                systemImage: "camera.metering.center.weighted"
            )
            GlassStatusRow(
                title: "最近写入",
                value: coordinator.lastWriteText,
                systemImage: "clock"
            )

            VStack(alignment: .leading, spacing: 4) {
                Text("最近坐标")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(coordinator.lastCoordinateText)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("最近坐标 \(coordinator.lastCoordinateText)")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    resendButton
                    reconnectButton
                }
                // 大字号 / 窄屏下改为上下布局，避免按钮文案被截断。
                VStack(spacing: 12) {
                    resendButton
                    reconnectButton
                }
            }
            .controlSize(.large)

            if coordinator.isYieldingConnection {
                Button {
                    coordinator.resumeFromYield()
                } label: {
                    Label(
                        "已让出连接（至 \(coordinator.yieldResumeTimeText)）· 点此恢复",
                        systemImage: "play.circle.fill"
                    )
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            } else if coordinator.syncEnabled {
                Button {
                    showingYieldConfirmation = true
                } label: {
                    Label("让出连接 15 分钟（给 Wi-Fi 传图）", systemImage: "wifi")
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.glass)
                .tint(.orange)
                .controlSize(.large)
            }

            Text("仅当相机已连接、自动同步开启且相机请求 GPS 时，才会启动 CoreLocation。使用外部 Wi-Fi 传图前可一键让出蓝牙，避免相机提示被占用。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .liquidGlassCard()
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            GlassCardHeader("同步选项", systemImage: "slider.horizontal.3")

            Picker(
                "定位精度",
                selection: Binding(
                    get: { coordinator.powerMode },
                    set: { coordinator.setPowerMode($0) }
                )
            ) {
                ForEach(LocationPowerMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Text(coordinator.powerMode.detail)
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            Toggle(
                isOn: Binding(
                    get: { coordinator.autoYieldOnWiFiEnabled },
                    set: { coordinator.setAutoYieldOnWiFiEnabled($0) }
                )
            ) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("相机开 Wi-Fi 时自动让出 15 分钟")
                    Text("检测到相机在机身开启 Wi-Fi 时自动断开蓝牙，15 分钟后后台恢复；App 内「相册」连接期间不会触发。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(
                isOn: Binding(
                    get: { coordinator.autoTimeSyncEnabled },
                    set: { coordinator.setAutoTimeSyncEnabled($0) }
                )
            ) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("连接后自动校准相机时间")
                    Text("蓝牙握手完成后自动将当前时间与时区写入相机。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(
                isOn: Binding(
                    get: { coordinator.notificationsEnabled },
                    set: { coordinator.setNotificationsEnabled($0) }
                )
            ) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("首次同步成功时通知")
                    Text("每次重新连接后仅提示一次。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .liquidGlassCard()
    }

    private var resendButton: some View {
        Button {
            coordinator.resendLatestLocation()
        } label: {
            Label("补发坐标", systemImage: "arrow.clockwise")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .disabled(coordinator.connectionState != .ready)
    }

    private var reconnectButton: some View {
        Button {
            coordinator.reconnectNow()
        } label: {
            Label(
                coordinator.isYieldingConnection ? "立即恢复" : "重新连接",
                systemImage: "bolt.horizontal"
            )
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        // 已连接时重新连接只会打断现有会话，因此禁用。
        .disabled(coordinator.connectionState == .ready && !coordinator.isYieldingConnection)
    }

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("需要“始终允许”定位", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)

            Text("后台蓝牙唤醒 App 时，只有“始终允许”权限才能启动定位。当前权限：\(coordinator.locationPermissionText)。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    permissionPrimaryButton
                    permissionSecondaryButton
                }
                VStack(spacing: 12) {
                    permissionPrimaryButton
                    permissionSecondaryButton
                }
            }
            .controlSize(.large)
        }
        .padding()
        .liquidGlassCard()
    }

    @ViewBuilder
    private var permissionPrimaryButton: some View {
        switch coordinator.locationAuthorization {
        case .notDetermined:
            Button("授予始终定位") {
                coordinator.requestAlwaysLocation()
            }
            .buttonStyle(.glassProminent)
        case .authorizedWhenInUse:
            Button("升级为始终允许") {
                coordinator.requestAlwaysLocation()
            }
            .buttonStyle(.glassProminent)
        default:
            Button("打开系统设置") {
                openSystemSettings()
            }
            .buttonStyle(.glassProminent)
        }
    }

    @ViewBuilder
    private var permissionSecondaryButton: some View {
        if coordinator.locationAuthorization == .authorizedWhenInUse {
            Button("打开系统设置") {
                openSystemSettings()
            }
            .buttonStyle(.glass)
        } else {
            Button("查看步骤") {
                showingPairing = true
            }
            .buttonStyle(.glass)
        }
    }

    private var tipsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("使用提示", systemImage: "lightbulb")

            TipRow(
                systemImage: "checkmark.shield",
                text: "待机时定位完全关闭，不会出现定位蓝标或持续定位耗电。"
            )
            TipRow(
                systemImage: "exclamationmark.octagon",
                text: "日常请直接切回桌面，不要在多任务界面手动上滑强杀 App。"
            )
            TipRow(
                systemImage: "camera.fill",
                text: "使用前关闭官方 LUMIX Lab 的后台自动连接，避免抢占相机蓝牙。"
            )
        }
        .padding()
        .liquidGlassCard()
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .padding(.top, 2)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                withAnimation(.snappy) {
                    coordinator.clearLastError()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("关闭错误提示")
        }
        .padding()
        .liquidGlassCard()
        .accessibilityElement(children: .contain)
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
            return
        }
        UIApplication.shared.open(url)
    }
}

private struct TipRow: View {
    let systemImage: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(.tint)
                .frame(width: 20)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
