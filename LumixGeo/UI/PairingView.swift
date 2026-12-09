import CoreBluetooth
import SwiftUI
import UIKit

/// 相机配对与权限引导页：采用统一环境光影画布 + 通透材质面板 + 玻璃动效按钮。
struct PairingView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var showingRemoveConfirmation = false

    var body: some View {
        NavigationStack {
            ZStack {
                GlassAmbientCanvas()

                ScrollView {
                    VStack(spacing: 16) {
                        permissionCard
                        cameraCard

                        if let pairingError = coordinator.pairingError {
                            errorCard(pairingError)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        backgroundCard
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("相机与权限")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .animation(.snappy, value: coordinator.locationAuthorization)
            .animation(.snappy, value: coordinator.pairedCamera?.id)
            .animation(.snappy, value: coordinator.isScanning)
            .animation(.snappy, value: coordinator.discoveredCameras.count)
            .animation(.snappy, value: coordinator.pairingError)
            .confirmationDialog(
                "解除相机绑定？",
                isPresented: $showingRemoveConfirmation,
                titleVisibility: .visible
            ) {
                Button("解除绑定", role: .destructive) {
                    coordinator.removeCamera()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("这会清除本机绑定记录，并关闭自动重连。")
            }
            .onDisappear {
                coordinator.stopBluetoothScan()
            }
        }
    }

    // MARK: - 第 1 步：定位权限

    private var permissionCard: some View {
        let isAuthorizedAlways = coordinator.locationAuthorization == .authorizedAlways

        return VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("第 1 步：定位权限", systemImage: "location.fill") {
                Text(coordinator.locationPermissionText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isAuthorizedAlways ? Color.green : Color.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        (isAuthorizedAlways ? Color.green : Color.orange).opacity(0.15),
                        in: .capsule
                    )
            }

            Text("相机在后台开机唤醒 App 时，iOS 只允许已获得“始终允许”权限的 App 启动定位。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if coordinator.locationAuthorization == .notDetermined {
                Button {
                    coordinator.requestAlwaysLocation()
                } label: {
                    Label("授予“始终允许”定位", systemImage: "location.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            } else if coordinator.locationAuthorization == .authorizedWhenInUse {
                VStack(spacing: 10) {
                    Button {
                        coordinator.requestAlwaysLocation()
                    } label: {
                        Label("升级为“始终允许”", systemImage: "arrow.up.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)

                    Button {
                        openSystemSettings()
                    } label: {
                        Label("打开设置并改为“始终允许”", systemImage: "gear")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                }
                .controlSize(.large)
            } else if coordinator.locationAuthorization == .denied {
                Button {
                    openSystemSettings()
                } label: {
                    Label("打开设置并改为“始终允许”", systemImage: "gear")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            } else if coordinator.locationAuthorization == .restricted {
                Label(
                    "定位权限受系统限制，无法修改。请在「设置 › 屏幕使用时间」或联系管理员解除。",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
            }
        }
        .padding()
        .liquidGlassCard()
    }

    // MARK: - 第 2 步：蓝牙连接相机

    private var cameraCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("第 2 步：蓝牙连接相机", systemImage: "camera.badge.ellipsis") {
                if coordinator.pairedCamera != nil {
                    Text("已绑定")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.green.opacity(0.15), in: .capsule)
                }
            }

            if let camera = coordinator.pairedCamera {
                GlassStatusRow(
                    title: "相机名称",
                    value: camera.name,
                    systemImage: "camera.fill"
                )
                GlassStatusRow(
                    title: "配对方式",
                    value: camera.pairingMethod.displayName,
                    systemImage: "link"
                )
                if let model = coordinator.cameraModelText {
                    GlassStatusRow(
                        title: "机型 / 固件",
                        value: model,
                        systemImage: "info.circle"
                    )
                }
                if let serial = camera.serialNumber {
                    GlassStatusRow(
                        title: "序列号",
                        value: serial,
                        systemImage: "number"
                    )
                }

                Divider()

                VStack(spacing: 10) {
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

                    Button(role: .destructive) {
                        showingRemoveConfirmation = true
                    } label: {
                        Label("解除绑定", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .tint(.red)
                }
                .controlSize(.large)
            } else {
                Text("打开相机电源（进入蓝牙配对界面或开启蓝牙），确认已断开官方 LUMIX Lab，然后点击下方扫描并选择相机。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                if coordinator.bluetoothState == .unauthorized {
                    Label("尚未授予蓝牙权限，无法扫描相机。", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)

                    Button {
                        openSystemSettings()
                    } label: {
                        Label("打开系统设置授予蓝牙权限", systemImage: "gear")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                } else if coordinator.bluetoothState == .poweredOff {
                    Label("请先打开 iPhone 蓝牙。", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }

                scanButton

                if !coordinator.discoveredCameras.isEmpty {
                    VStack(spacing: 10) {
                        ForEach(coordinator.discoveredCameras) { discovered in
                            Button {
                                coordinator.bindDiscoveredCamera(discovered)
                            } label: {
                                discoveredCameraRow(discovered)
                            }
                            .buttonStyle(.plain)
                            .transition(.move(edge: .top).combined(with: .opacity))
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(
                                "\(discovered.name)，信号强度 \(discovered.rssi) dBm"
                            )
                            .accessibilityHint("轻点以绑定此相机")
                        }
                    }
                } else if coordinator.isScanning {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityHidden(true)
                        Text("等待发现相机… 首次点击会弹出系统蓝牙权限请求，请点击“允许”。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }

            Divider()

            Text("仅在添加相机时主动扫描；绑定后立即停止主动扫描，待机仅由系统蓝牙底层低功耗监听并自动重连。LUMIX 相机同一时间仅维持一个 BLE 主控连接，请先断开官方 LUMIX Lab。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .liquidGlassCard()
    }

    @ViewBuilder
    private var scanButton: some View {
        let disabled = !coordinator.isScanning && coordinator.bluetoothState != .poweredOn

        if coordinator.isScanning {
            Button {
                coordinator.stopBluetoothScan()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .symbolEffect(.variableColor.iterative)
                    Text("正在扫描（点击停止）")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        } else {
            Button {
                coordinator.startBluetoothScan()
            } label: {
                Label("扫描并添加 LUMIX 相机", systemImage: "dot.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(disabled)
        }
    }

    // MARK: - 后台与报错卡片

    private func errorCard(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .padding(.top, 2)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding()
        .liquidGlassCard()
    }

    private var backgroundCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("后台行为", systemImage: "bolt.horizontal.circle")

            Label(
                "绑定后无需手动打开 App。相机开机时，系统蓝牙会恢复连接并后台唤醒同步。",
                systemImage: "checkmark.circle"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)

            Label(
                "不要在多任务界面手动上滑强杀 App，否则 iOS 会禁用蓝牙状态恢复，直到下次手动打开。",
                systemImage: "exclamationmark.octagon"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .padding()
        .liquidGlassCard()
    }

    // MARK: - 发现相机行

    private func discoveredCameraRow(_ camera: LumixDiscoveredCamera) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "camera.circle.fill")
                .font(.title2)
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(camera.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)

                    if camera.isPairingMode {
                        Text("待配对")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.blue)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.blue.opacity(0.14), in: .capsule)
                    }
                }

                Text(cameraMetaText(camera))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Image(systemName: signalSymbol(rssi: camera.rssi))
                    .font(.caption)
                    .foregroundStyle(signalColor(rssi: camera.rssi))
                Text("\(camera.rssi) dBm")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.45), in: LiquidGlass.innerShape)
        .overlay {
            LiquidGlass.innerShape
                .strokeBorder(Color.white.opacity(0.25), lineWidth: 0.5)
        }
        .contentShape(LiquidGlass.innerShape)
    }

    private func signalSymbol(rssi: Int) -> String {
        rssi >= -78 ? "wifi" : "wifi.exclamationmark"
    }

    private func signalColor(rssi: Int) -> Color {
        if rssi >= -65 {
            return .green
        }
        if rssi >= -80 {
            return .secondary
        }
        return .orange
    }

    private func cameraMetaText(_ camera: LumixDiscoveredCamera) -> String {
        var tags: [String] = []
        if camera.hasLumixService {
            tags.append("LUMIX 服务")
        }
        if camera.hasPanasonicManufacturerData {
            tags.append("松下 0x003A")
        }
        if tags.isEmpty {
            tags.append("名称匹配")
        }
        return tags.joined(separator: " · ")
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
            return
        }
        UIApplication.shared.open(url)
    }
}
