import SwiftUI

struct DiagnosticsView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @EnvironmentObject private var logStore: EventLogStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                statusSection
                packetSection
                actionSection
                logSection
            }
            .navigationTitle("诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    ShareLink(item: logStore.exportText) {
                        Image(systemName: "square.and.arrow.up")
                    }

                    Button(role: .destructive) {
                        logStore.clear()
                    } label: {
                        Image(systemName: "trash")
                    }
                }
            }
        }
    }

    private var statusSection: some View {
        Section("实时状态") {
            LabeledContent("相机", value: coordinator.cameraStatusText)
            LabeledContent("蓝牙", value: coordinator.bluetoothStateText)
            LabeledContent("连接", value: coordinator.connectionStateText)
            LabeledContent("GPS", value: coordinator.gpsStateText)
            LabeledContent("定位权限", value: coordinator.locationPermissionText)
            LabeledContent("最近写入", value: coordinator.lastWriteText)
            LabeledContent("坐标", value: coordinator.lastCoordinateText)

            if let error = coordinator.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private var packetSection: some View {
        Section("最近 GPS 报文") {
            if coordinator.lastPacketHex.isEmpty {
                Text("尚未写入 GPS_INFORMATION。")
                    .foregroundStyle(.secondary)
            } else {
                Text(coordinator.lastPacketSummary)
                    .font(.footnote)

                Text(coordinator.lastPacketHex)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
    }

    private var actionSection: some View {
        Section("操作") {
            Button {
                coordinator.resendLatestLocation()
            } label: {
                Label("立即补发坐标", systemImage: "location.fill")
            }
            .disabled(coordinator.connectionState != .ready)

            Button {
                coordinator.sendCameraTimeNow()
            } label: {
                Label("写入相机时间", systemImage: "clock.arrow.circlepath")
            }
            .disabled(coordinator.connectionState != .ready)

            Button {
                coordinator.reconnectNow()
            } label: {
                Label("重新挂起连接", systemImage: "bolt.horizontal")
            }
        }
    }

    private var logSection: some View {
        Section("最近日志（\(logStore.entries.count)/\(EventLogStore.maximumEntries)）") {
            if logStore.entries.isEmpty {
                Text("暂无日志。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(logStore.entries.reversed())) { entry in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(entry.level.displayName)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(color(for: entry.level))

                            Text(entry.category)
                                .font(.caption2)
                                .foregroundStyle(.secondary)

                            Spacer()

                            Text(entry.date.formatted(date: .omitted, time: .standard))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        Text(entry.message)
                            .font(.footnote)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func color(for level: EventLogEntry.Level) -> Color {
        switch level {
        case .debug:
            return .secondary
        case .info:
            return .blue
        case .warning:
            return .orange
        case .error:
            return .red
        }
    }
}
