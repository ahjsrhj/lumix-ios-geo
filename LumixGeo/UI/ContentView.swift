import CoreLocation
import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    @State private var showingPairing = false
    @State private var showingDiagnostics = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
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
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Lumix Geo")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingPairing = true
                    } label: {
                        Label("配件", systemImage: "camera")
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingDiagnostics = true
                    } label: {
                        Label("诊断", systemImage: "waveform.path.ecg")
                    }
                }
            }
            .sheet(isPresented: $showingPairing) {
                PairingView()
                    .environmentObject(coordinator)
            }
            .sheet(isPresented: $showingDiagnostics) {
                DiagnosticsView()
                    .environmentObject(coordinator)
                    .environmentObject(coordinator.eventLog)
            }
            .onAppear {
                coordinator.refreshLocationAuthorization()
            }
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
            HStack {
                Text("当前状态")
                    .font(.headline)
                Spacer()
                connectionBadge
            }

            StatusRow(
                title: "相机",
                value: coordinator.cameraStatusText,
                systemImage: "camera"
            )
            StatusRow(
                title: "蓝牙",
                value: coordinator.bluetoothStateText,
                systemImage: "antenna.radiowaves.left.and.right"
            )
            StatusRow(
                title: "连接",
                value: coordinator.connectionStateText,
                systemImage: "link"
            )
            StatusRow(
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
        .background(.background, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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
            .background(
                tint.opacity(0.12),
                in: Capsule()
            )
    }

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("添加相机", systemImage: "camera.badge.ellipsis")
                .font(.headline)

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
        .background(.background, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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

            StatusRow(
                title: "相机端 GPS",
                value: coordinator.cameraGPSEnabled ? "已请求开启" : "未开启",
                systemImage: "camera.metering.center.weighted"
            )
            StatusRow(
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
        .background(.background, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("同步选项", systemImage: "slider.horizontal.3")
                .font(.headline)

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
                    Text("检测到相机启动 Wi-Fi 时自动断开蓝牙，避免其他传图工具提示被占用，15 分钟后后台自动恢复。")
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
        .background(.background, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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
        .background(
            Color.orange.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
    }

    private var tipsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("使用提示", systemImage: "lightbulb")
                .font(.headline)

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
        .background(.background, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
            return
        }
        UIApplication.shared.open(url)
    }
}

private struct StatusRow: View {
    let title: String
    let value: String
    let systemImage: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Label(title, systemImage: systemImage)
                .foregroundStyle(.secondary)

            Spacer(minLength: 12)

            Text(value)
                .multilineTextAlignment(.trailing)
                .foregroundStyle(.primary)
        }
        .font(.subheadline)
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
