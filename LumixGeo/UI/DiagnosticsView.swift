import CoreBluetooth
import SwiftUI

/// 诊断与实时日志页：统一升级为环境光影画布 + 玻璃胶囊筛选条 + 可选择报文日志面板。
struct DiagnosticsView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @EnvironmentObject private var logStore: EventLogStore
    @Environment(\.dismiss) private var dismiss

    @Namespace private var filterNamespace
    @State private var selectedCategory: String?
    @State private var minimumLevel: EventLogEntry.Level?
    @State private var showingClearConfirmation = false
    @State private var showingClearCacheConfirmation = false
    @State private var thumbnailCacheBytes: UInt64 = 0
    @State private var isClearingCache = false
    @State private var liveViewFeatureEnabled = LiveViewFeature.isEnabled
    #if DEBUG || LIVEVIEW_PROBE
    @State private var showingLiveViewProbe = false
    #endif
    @State private var showingLiveViewWiFiWarning = false
    /// 缓存筛选结果：避免 header / isEmpty / ForEach 各求值一次造成重复过滤。
    @State private var visibleEntries: [EventLogEntry] = []

    var body: some View {
        NavigationStack {
            ZStack {
                GlassAmbientCanvas()

                ScrollView {
                    LazyVStack(spacing: 16) {
                        statusCard
                        sessionCard
                        packetCard
                        actionCard
                        liveViewDebugCard
                        filterCard
                        logCard
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: logStore.exportText) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("导出诊断日志")
                }

                // 拆为独立 ToolbarItem 并把 confirmationDialog 直接挂在删除按钮上，
                // 让系统弹窗气泡箭头精准指向右上角垃圾桶按钮。
                ToolbarItem(placement: .primaryAction) {
                    Button(role: .destructive) {
                        showingClearConfirmation = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("清空日志")
                    .confirmationDialog(
                        "清空全部诊断日志？",
                        isPresented: $showingClearConfirmation,
                        titleVisibility: .visible
                    ) {
                        Button("清空日志", role: .destructive) {
                            logStore.clear()
                            refreshEntries()
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("将删除全部 \(logStore.entries.count) 条本地日志，无法恢复。")
                    }
                }
            }
            .animation(.snappy, value: selectedCategory)
            .animation(.snappy, value: minimumLevel)
            .onAppear {
                liveViewFeatureEnabled = LiveViewFeature.isEnabled
                refreshEntries()
            }
            .onChange(of: liveViewFeatureEnabled) { _, newValue in
                LiveViewFeature.isEnabled = newValue
            }
            .task {
                await refreshThumbnailCacheSize()
            }
            // 监听末尾条目 ID 与总数：避免日志达 200 条上限滚动淘汰后 count 不变导致界面停止刷新。
            .onChange(of: logStore.entries.last?.id) { _, _ in
                refreshEntries()
            }
            .onChange(of: logStore.entries.count) { _, _ in
                refreshEntries()
            }
            .onChange(of: selectedCategory) { _, _ in
                refreshEntries()
            }
            .onChange(of: minimumLevel) { _, _ in
                refreshEntries()
            }
            #if DEBUG || LIVEVIEW_PROBE
            // 探针页面整份文件都受 LIVEVIEW_PROBE 条件编译保护，Release 包不能引用它，
            // 因此连 sheet 与状态一起包进来，否则正式 IPA 会因找不到 LiveViewProbeView 而编译失败。
            .sheet(isPresented: $showingLiveViewProbe) {
                LiveViewProbeView()
                    .environmentObject(coordinator)
            }
            #endif
            .alert("相机 Wi-Fi 未就绪", isPresented: $showingLiveViewWiFiWarning) {
                Button("好", role: .cancel) {}
            } message: {
                Text("请先回到控制页连接相机热点并完成鉴权，再运行 Live View 协议探针。")
            }
        }
    }

    private func refreshEntries() {
        visibleEntries = logStore
            .filtered(category: selectedCategory, minimumLevel: minimumLevel)
            .reversed()
    }

    private func refreshThumbnailCacheSize() async {
        thumbnailCacheBytes = await coordinator.albumService.thumbnailDiskCacheSizeBytes()
    }

    private var formattedThumbnailCacheUsage: String {
        let used = ByteCountFormatter.string(
            fromByteCount: Int64(thumbnailCacheBytes),
            countStyle: .file
        )
        return "\(used) / 300 MB"
    }

    // MARK: - 实时状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("实时状态", systemImage: "waveform.path.ecg")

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
                systemImage: "location"
            )
            GlassStatusRow(
                title: "定位权限",
                value: coordinator.locationPermissionText,
                systemImage: "lock.shield"
            )
            GlassStatusRow(
                title: "最近写入",
                value: coordinator.lastWriteText,
                systemImage: "clock"
            )
            GlassStatusRow(
                title: "坐标",
                value: coordinator.lastCoordinateText,
                systemImage: "mappin.and.ellipse"
            )

            if let error = coordinator.lastError {
                Divider()
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .padding()
        .liquidGlassCard()
    }

    // MARK: - 控制 / 相册会话

    private var sessionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("控制 / 相册会话", systemImage: "slider.horizontal.3")

            GlassStatusRow(
                title: "Wi-Fi 工作流",
                value: coordinator.sessionManager.wifiWorkflowState.displayName,
                systemImage: "arrow.triangle.branch"
            )
            GlassStatusRow(
                title: "相册 Wi-Fi",
                value: coordinator.wifiManager.state.displayName,
                systemImage: "wifi"
            )
            if let host = coordinator.wifiManager.gatewayHost {
                GlassStatusRow(
                    title: "相机地址",
                    value: host,
                    systemImage: "network"
                )
            }
            GlassStatusRow(
                title: "遥控快门",
                value: coordinator.controlService.state.displayName,
                systemImage: "camera.shutter.button"
            )
            if let properties = coordinator.controlService.shutterCommandProperties {
                GlassStatusRow(
                    title: "快门特征属性",
                    value: properties,
                    systemImage: "tag"
                )
            }
            if let properties = coordinator.bleManager.describeProperties(
                for: LumixBLEUUIDs.actionMode
            ) {
                GlassStatusRow(
                    title: "ACTION_MODE 属性",
                    value: properties,
                    systemImage: "tag"
                )
            }
            GlassStatusRow(
                title: "缩略图缓存",
                value: formattedThumbnailCacheUsage,
                systemImage: "photo.stack"
            )
            GlassStatusRow(
                title: "已导入文件",
                value: "\(coordinator.importedStore.assets.count)",
                systemImage: "tray.full"
            )

            if let lastError = coordinator.wifiManager.lastError {
                Divider()
                Label(lastError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if let lastError = coordinator.controlService.lastError {
                Divider()
                Label(lastError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .padding()
        .liquidGlassCard()
    }

    // MARK: - 最近 GPS 报文

    private var packetCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("最近 GPS 报文", systemImage: "dot.radiowaves.left.and.right")

            if coordinator.lastPacketHex.isEmpty {
                ContentUnavailableView(
                    "尚未写入 GPS 报文",
                    systemImage: "antenna.radiowaves.left.and.right.slash",
                    description: Text("相机握手完成并请求定位后会出现在这里。")
                )
                .padding(.vertical, 8)
            } else {
                Text(coordinator.lastPacketSummary)
                    .font(.footnote)
                    .textSelection(.enabled)

                Text(coordinator.lastPacketHex)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.45), in: LiquidGlass.innerShape)
            }
        }
        .padding()
        .liquidGlassCard()
    }

    // MARK: - 快捷操作

    private var actionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("调试操作", systemImage: "wrench.and.screwdriver")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    resendLocationButton
                    syncTimeButton
                }
                VStack(spacing: 10) {
                    resendLocationButton
                    syncTimeButton
                }
            }
            .controlSize(.large)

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

            Button(role: .destructive) {
                showingClearCacheConfirmation = true
            } label: {
                HStack(spacing: 8) {
                    if isClearingCache {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "trash")
                    }
                    Text(
                        thumbnailCacheBytes > 0
                            ? "清空图片缓存（\(ByteCountFormatter.string(fromByteCount: Int64(thumbnailCacheBytes), countStyle: .file))）"
                            : "清空图片缓存"
                    )
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .disabled(isClearingCache)
            .confirmationDialog(
                "清空本地图片缓存？",
                isPresented: $showingClearCacheConfirmation,
                titleVisibility: .visible
            ) {
                Button("清空缓存", role: .destructive) {
                    isClearingCache = true
                    Task {
                        _ = await coordinator.albumService.clearAllImageCaches()
                        await refreshThumbnailCacheSize()
                        isClearingCache = false
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清空列表缩略图磁盘缓存（当前 \(formattedThumbnailCacheUsage)）与临时视频预览缓存，不会影响已保存到系统相册的照片。")
            }
        }
        .padding()
        .liquidGlassCard()
    }

    private var resendLocationButton: some View {
        Button {
            coordinator.resendLatestLocation()
        } label: {
            Label("立即补发坐标", systemImage: "location.fill")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .disabled(coordinator.connectionState != .ready)
    }

    private var syncTimeButton: some View {
        Button {
            coordinator.sendCameraTimeNow()
        } label: {
            Label("写入相机时间", systemImage: "clock.arrow.circlepath")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .disabled(coordinator.connectionState != .ready)
    }

    // MARK: - 实时监看实验开关 / 协议探针

    private var liveViewDebugCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("实时监看实验", systemImage: "video.badge.waveform")

            Toggle(isOn: $liveViewFeatureEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("启用实验性实时监看")
                    Text("Release 默认关闭；Phase 0/5 DC-S9 真机验收通过后再切换默认值。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            #if DEBUG || LIVEVIEW_PROBE
            Divider()

            Button {
                if coordinator.wifiManager.state == .ready {
                    showingLiveViewProbe = true
                } else {
                    showingLiveViewWiFiWarning = true
                }
            } label: {
                Label("打开 Live View 协议探针", systemImage: "antenna.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)

            if coordinator.wifiManager.state != .ready {
                Label(
                    "相机 Wi-Fi 未就绪（\(coordinator.wifiManager.state.displayName)），运行前需先连接相机热点。",
                    systemImage: "wifi.exclamationmark"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }
            #endif
        }
        .padding()
        .liquidGlassCard()
    }

    // MARK: - 玻璃胶囊日志筛选

    private var filterCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("日志筛选", systemImage: "line.3.horizontal.decrease.circle")

            VStack(alignment: .leading, spacing: 8) {
                Text("分类")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ScrollView(.horizontal, showsIndicators: false) {
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            GlassFilterChip(
                                title: "全部",
                                isSelected: selectedCategory == nil
                            ) {
                                selectedCategory = nil
                            }
                            .glassEffectID("cat_all", in: filterNamespace)

                            ForEach(logStore.categories, id: \.self) { category in
                                GlassFilterChip(
                                    title: category,
                                    isSelected: selectedCategory == category
                                ) {
                                    selectedCategory = category
                                }
                                .glassEffectID("cat_\(category)", in: filterNamespace)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("最低级别")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ScrollView(.horizontal, showsIndicators: false) {
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            GlassFilterChip(
                                title: "全部",
                                isSelected: minimumLevel == nil
                            ) {
                                minimumLevel = nil
                            }
                            .glassEffectID("lvl_all", in: filterNamespace)

                            ForEach(EventLogEntry.Level.allCases, id: \.self) { level in
                                GlassFilterChip(
                                    title: level.displayName,
                                    isSelected: minimumLevel == level,
                                    tint: color(for: level)
                                ) {
                                    minimumLevel = level
                                }
                                .glassEffectID("lvl_\(level.rawValue)", in: filterNamespace)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .padding()
        .liquidGlassCard()
    }

    // MARK: - 最近日志

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader(
                "最近日志（\(visibleEntries.count)/\(logStore.entries.count)/\(EventLogStore.maximumEntries)）",
                systemImage: "doc.text.magnifyingglass"
            )

            if visibleEntries.isEmpty {
                ContentUnavailableView(
                    "暂无匹配日志",
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text(
                        selectedCategory == nil && minimumLevel == nil
                            ? "还没有产生任何日志。"
                            : "当前筛选条件下没有日志。"
                    )
                )
                .padding(.vertical, 8)
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(visibleEntries) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text(entry.level.displayName)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(color(for: entry.level))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(
                                        color(for: entry.level).opacity(0.14),
                                        in: .capsule
                                    )

                                Text(entry.category)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)

                                Spacer()

                                Text(entry.date, format: .dateTime.hour().minute().second())
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel(
                                        entry.date.formatted(date: .abbreviated, time: .standard)
                                    )
                            }

                            Text(entry.message)
                                .font(.footnote)
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.42), in: LiquidGlass.innerShape)
                    }
                }
            }
        }
        .padding()
        .liquidGlassCard()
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
