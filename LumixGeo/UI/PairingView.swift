import SwiftUI
import UIKit

struct PairingView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var showingRemoveConfirmation = false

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
                Text("这会移除系统配件授权，并关闭自动重连。")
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
                Text("打开相机电源，并确认相机未连接官方 LUMIX Lab。随后从系统配件卡片中选择 LUMIX 相机。")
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
            }
        } header: {
            Text("第 2 步：系统配件配对")
        } footer: {
            Text("配对由 iOS 系统卡片完成。S9 同一时间只能维持一个 BLE 主控连接，请先断开 LUMIX Lab。")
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
