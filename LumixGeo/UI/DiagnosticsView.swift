import CoreBluetooth
import SwiftUI

struct DiagnosticsView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @EnvironmentObject private var logStore: EventLogStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedCategory: String?
    @State private var minimumLevel: EventLogEntry.Level?

    private var visibleEntries: [EventLogEntry] {
        logStore.filtered(category: selectedCategory, minimumLevel: minimumLevel)
            .reversed()
    }

    var body: some View {
        NavigationStack {
            List {
                statusSection
                sessionSection
                packetSection
                actionSection
                filterSection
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

    private var sessionSection: some View {
        Section("控制 / 相册会话") {
            LabeledContent(
                "Wi-Fi 工作流",
                value: coordinator.sessionManager.wifiWorkflowState.displayName
            )
            LabeledContent(
                "相册 Wi-Fi",
                value: coordinator.wifiManager.state.displayName
            )
            if let host = coordinator.wifiManager.gatewayHost {
                LabeledContent("相机地址", value: host)
            }
            LabeledContent(
                "遥控快门",
                value: coordinator.controlService.state.displayName
            )
            if let properties = coordinator.controlService.shutterCommandProperties {
                LabeledContent("快门特征属性", value: properties)
            }
            if let properties = coordinator.bleManager.describeProperties(
                for: LumixBLEUUIDs.actionMode
            ) {
                LabeledContent("ACTION_MODE 属性", value: properties)
            }
            LabeledContent(
                "已导入文件",
                value: "\(coordinator.importedStore.assets.count)"
            )
            if let lastError = coordinator.wifiManager.lastError {
                Label(lastError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if let lastError = coordinator.controlService.lastError {
                Label(lastError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private var filterSection: some View {
        Section("日志筛选") {
            Picker("分类", selection: $selectedCategory) {
                Text("全部").tag(String?.none)
                ForEach(logStore.categories, id: \.self) { category in
                    Text(category).tag(String?.some(category))
                }
            }

            Picker("最低级别", selection: $minimumLevel) {
                Text("全部").tag(EventLogEntry.Level?.none)
                ForEach(EventLogEntry.Level.allCases, id: \.self) { level in
                    Text(level.displayName).tag(EventLogEntry.Level?.some(level))
                }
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
        Section("最近日志（\(visibleEntries.count)/\(logStore.entries.count)/\(EventLogStore.maximumEntries)）") {
            if visibleEntries.isEmpty {
                Text("暂无匹配日志。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(visibleEntries) { entry in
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
