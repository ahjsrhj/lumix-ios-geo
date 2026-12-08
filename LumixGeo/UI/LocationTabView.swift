import CoreLocation
import SwiftUI
import UIKit

/// 「定位」Tab：完整保留 v0.6.1 的定位同步能力，升级为全出血通透画布 + 液态玻璃卡片。
struct LocationTabView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    @Binding var showingPairing: Bool
    @Binding var showingDiagnostics: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    GlassTopBar(
                        showingPairing: $showingPairing,
                        showingDiagnostics: $showingDiagnostics
                    )

                    header

                    if coordinator.locationAuthorization != .authorizedAlways {
                        permissionBanner
                    }

                    if let lastError = coordinator.lastError {
                        errorBanner(lastError)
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
                .padding(.bottom, 24)
            }
            // 全出血画布：不使用实心背景遮挡，确保玻璃折射与 iOS 27 系统透明度滑块生效。
            .background(Color.clear.ignoresSafeArea())
            .navigationTitle("Lumix Geo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private var header: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 92, height: 92)

                Image(systemName: "location.viewfinder")
                    .font(.system(size: 44, weight: .medium))
                    .foregroundStyle(.tint)
            }

            Text("LUMIX S9 地理信息同步")
                .font(.title3.weight(.semibold))

            Text("相机未连接时保持定位完全关闭，连接后再按需同步坐标。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 330)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("当前状态", systemImage: "waveform.path.ecg") {
                connectionBadge
            }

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
                Text(model)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .liquidGlassCard()
    }

    private var connectionBadge: some View {
        let title: String
        let tint: Color
        switch coordinator.connectionState {
        case .ready:
            title = "在线"
            tint = .green
        case .paused:
            title = "已暂停"
            tint = .orange
        default:
            title = "待机"
            tint = .secondary
        }
        return Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .liquidGlassCapsule(tint: tint)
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
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding()
        .liquidGlassCard()
    }

    private var syncCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("定位同步", systemImage: "location.fill")
                    .font(.headline)

                Spacer()

                Toggle(
                    "自动同步",
                    isOn: Binding(
                        get: { coordinator.syncEnabled },
                        set: { coordinator.setSyncEnabled($0) }
                    )
                )
                .labelsHidden()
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

            Text(coordinator.lastCoordinateText)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button {
                    coordinator.resendLatestLocation()
                } label: {
                    Label("补发坐标", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(coordinator.connectionState != .ready)

                Button {
                    coordinator.reconnectNow()
                } label: {
                    Label(
                        coordinator.isYieldingConnection ? "立即恢复" : "重新连接",
                        systemImage: "bolt.horizontal"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            if coordinator.isYieldingConnection {
                Button {
                    coordinator.resumeFromYield()
                } label: {
                    Label(
                        "已让出连接（至 \(coordinator.yieldResumeTimeText)）· 点此恢复",
                        systemImage: "play.circle.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            } else if coordinator.syncEnabled {
                Button {
                    coordinator.pauseConnectionForTransfer(minutes: 15)
                } label: {
                    Label("让出连接 15 分钟（给 Wi-Fi 传图）", systemImage: "wifi")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
            }

            Text("仅当相机已连接、自动同步开启且相机请求 GPS 时，才会启动 CoreLocation。使用 Wi-Fi 同步照片前可一键让出蓝牙，避免相机提示被其他设备占用。")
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
                    Text("检测到相机启动 Wi-Fi 时自动断开蓝牙，避免其他传图工具提示被占用，15 分钟后后台自动恢复。App 内「相册」建链期间不会触发。")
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
                    Text("实验性功能，需在 S9 真机确认 TIME_INFORMATION 字节序。")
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

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("需要“始终允许”定位", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)

            Text("后台蓝牙唤醒 App 时，只有“始终允许”权限才能启动定位。当前权限：\(coordinator.locationPermissionText)。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            HStack {
                if coordinator.locationAuthorization == .notDetermined {
                    Button("授予始终定位") {
                        coordinator.requestAlwaysLocation()
                    }
                    .buttonStyle(.borderedProminent)

                    Button("查看步骤") {
                        showingPairing = true
                    }
                    .buttonStyle(.bordered)
                } else if coordinator.locationAuthorization == .authorizedWhenInUse {
                    Button("升级为始终允许") {
                        coordinator.requestAlwaysLocation()
                    }
                    .buttonStyle(.borderedProminent)

                    Button("打开系统设置") {
                        openSystemSettings()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("打开系统设置") {
                        openSystemSettings()
                    }
                    .buttonStyle(.borderedProminent)

                    Button("查看步骤") {
                        showingPairing = true
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding()
        .liquidGlassCard()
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
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding()
        .liquidGlassCard()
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
