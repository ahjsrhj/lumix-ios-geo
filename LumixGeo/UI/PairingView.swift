import CoreBluetooth
import SwiftUI
import UIKit

struct PairingView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var showingRemoveConfirmation = false
    @State private var showingFallbackScan = false

    var body: some View {
        NavigationStack {
            Form {
                permissionSection
                cameraSection

                if let pairingError = coordinator.pairingError {
                    Section {
                        Label(pairingError, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                backgroundSection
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
            .onChange(of: showingFallbackScan) { _, expanded in
                if !expanded {
                    coordinator.stopBluetoothScan()
                }
            }
        }
    }

    private var permissionSection: some View {
        Section {
            HStack {
                Label("位置权限", systemImage: "location.fill")
                Spacer()
                Text(coordinator.locationPermissionText)
                    .foregroundStyle(
                        coordinator.locationAuthorization == .authorizedAlways
                            ? Color.green
                            : Color.orange
                    )
            }

            if coordinator.locationAuthorization == .notDetermined {
                Button("授予“始终允许”定位") {
                    coordinator.requestAlwaysLocation()
                }
            } else if coordinator.locationAuthorization == .authorizedWhenInUse {
                Button("升级为“始终允许”") {
                    coordinator.requestAlwaysLocation()
                }
                Button("打开设置并改为“始终允许”") {
                    openSystemSettings()
                }
            } else if coordinator.locationAuthorization != .authorizedAlways {
                Button("打开设置并改为“始终允许”") {
                    openSystemSettings()
                }
            }
        } header: {
            Text("第 1 步：定位权限")
        } footer: {
            Text("相机在后台开机唤醒 App 时，iOS 只允许已获得“始终允许”权限的 App 启动定位。")
        }
    }

    private var cameraSection: some View {
        Section {
            if let camera = coordinator.pairedCamera {
                HStack {
                    Label(camera.name, systemImage: "camera.fill")
                    Spacer()
                    Text("已绑定")
                        .foregroundStyle(.green)
                }

                detailRow(
                    title: "配对方式",
                    value: camera.pairingMethod.displayName
                )
                if let model = coordinator.cameraModelText {
                    detailRow(title: "机型 / 固件", value: model)
                }
                if let serial = camera.serialNumber {
                    detailRow(title: "序列号", value: serial)
                }

                Button {
                    coordinator.reconnectNow()
                } label: {
                    Label("重新挂起连接", systemImage: "bolt.horizontal")
                }

                Button(role: .destructive) {
                    showingRemoveConfirmation = true
                } label: {
                    Label("解除绑定", systemImage: "trash")
                }
            } else {
                Text("打开相机电源（进入蓝牙配对界面或开启蓝牙），确认已断开官方 LUMIX Lab，随后从系统配件卡片中选择 LUMIX 相机。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Button {
                    coordinator.showPairingPicker()
                } label: {
                    if coordinator.isPickerVisible {
                        HStack {
                            ProgressView()
                            Text("正在等待选择相机…")
                        }
                    } else {
                        Label("添加 LUMIX 相机", systemImage: "plus.circle.fill")
                    }
                }
                .disabled(coordinator.isPickerVisible)

                DisclosureGroup(isExpanded: $showingFallbackScan) {
                    if coordinator.bluetoothState == .unauthorized {
                        Label("尚未授予蓝牙权限，无法扫描相机。", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)

                        Button("打开系统设置授予蓝牙权限") {
                            openSystemSettings()
                        }
                        .font(.footnote)
                    } else if coordinator.bluetoothState == .poweredOff {
                        Label("请先打开 iPhone 蓝牙。", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }

                    Button {
                        if coordinator.isScanning {
                            coordinator.stopBluetoothScan()
                        } else {
                            coordinator.startBluetoothScan()
                        }
                    } label: {
                        if coordinator.isScanning {
                            HStack {
                                ProgressView()
                                Text("正在扫描附近相机（点击停止）")
                            }
                        } else {
                            Label("扫描附近 LUMIX 相机", systemImage: "dot.radiowaves.left.and.right")
                        }
                    }
                    .font(.subheadline)

                    if !coordinator.discoveredCameras.isEmpty {
                        ForEach(coordinator.discoveredCameras) { discovered in
                            Button {
                                coordinator.bindDiscoveredCamera(discovered)
                            } label: {
                                discoveredCameraRow(discovered)
                            }
                        }
                    } else if coordinator.isScanning {
                        Text("等待发现相机…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } label: {
                    Text("备用方式：直接蓝牙扫描")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("第 2 步：系统配件配对")
        } footer: {
            Text("默认通过 iOS 系统配件卡片完成绑定；若系统卡片无法发现相机，可展开下方备用方式直接扫描。S9 同一时间仅维持一个 BLE 主控连接，请先断开 LUMIX Lab。")
        }
    }

    private var backgroundSection: some View {
        Section {
            Label(
                "绑定后无需手动打开 App。相机开机时，系统蓝牙会恢复连接并后台唤醒同步。",
                systemImage: "bolt.horizontal.circle"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)

            Label(
                "不要在多任务界面手动上滑强杀 App，否则 iOS 会禁用蓝牙状态恢复，直到下次手动打开。",
                systemImage: "exclamationmark.octagon"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
        } header: {
            Text("后台行为")
        }
    }

    private func discoveredCameraRow(_ camera: LumixDiscoveredCamera) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(camera.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)

                    if camera.isPairingMode {
                        Text("待配对")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.blue)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.blue.opacity(0.12), in: Capsule())
                    }
                }

                Text(cameraMetaText(camera))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text("\(camera.rssi) dBm")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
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
        return tags.joined(separator: " · ") + " · 点击连接绑定"
    }

    private func detailRow(title: String, value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
            return
        }
        UIApplication.shared.open(url)
    }
}
