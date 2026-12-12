import SwiftUI

/// 底部 Dock（定位 / 控制 / 相册）根导航。
///
/// iOS 26/27 下原生 `TabView` 渲染为悬浮液态毛玻璃胶囊底栏；
/// 切换 Tab 不会中断「定位」页触发的后台坐标同步，也不会误断开蓝牙。
struct MainTabView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage(LiveViewFeature.defaultsKey) private var isLiveViewFeatureEnabled = false
    @State private var selectedTab: MainTab = .location
    @State private var showingPairing = false
    @State private var showingDiagnostics = false

    /// 实时监看生命周期唯一真相来源：仅在灰度开启、已绑定相机、停留在「控制」Tab、
    /// 未弹出配对/诊断 Sheet 且 App 未进入后台时允许运行。
    private var desiredLiveViewRunning: Bool {
        isLiveViewFeatureEnabled
            && coordinator.isPaired
            && selectedTab == .control
            && !showingPairing
            && !showingDiagnostics
            && scenePhase != .background
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("定位", systemImage: "location.viewfinder", value: MainTab.location) {
                LocationTabView(
                    showingPairing: $showingPairing,
                    showingDiagnostics: $showingDiagnostics
                )
            }

            Tab("控制", systemImage: "camera.shutter.button", value: MainTab.control) {
                CameraControlView(
                    showingPairing: $showingPairing,
                    showingDiagnostics: $showingDiagnostics
                )
            }

            Tab("相册", systemImage: "photo.on.rectangle.angled", value: MainTab.album) {
                CameraAlbumView(
                    showingPairing: $showingPairing,
                    showingDiagnostics: $showingDiagnostics,
                    isActive: selectedTab == .album,
                    isLiveViewOwning: coordinator.isLiveViewOwningSession,
                    onWaitLiveViewStopped: {
                        await coordinator.liveViewService.waitUntilStoppedIfNeeded()
                    }
                )
            }
        }
        .tint(.accentColor)
        // Dock 必须常驻：相册长列表上下滑动时也不允许自动收起，保证「定位 / 控制 / 相册」随时可点。
        .tabBarMinimizeBehavior(.never)
        .sheet(isPresented: $showingPairing) {
            PairingView()
                .environmentObject(coordinator)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingDiagnostics) {
            DiagnosticsView()
                .environmentObject(coordinator)
                .environmentObject(coordinator.eventLog)
                .presentationDragIndicator(.visible)
        }
        .onAppear {
            // 全局状态刷新提升到根视图：用户首次停留在「控制」/「相册」Tab 时也不遗漏权限初始化。
            coordinator.refreshLocationAuthorization()
        }
        .onChange(of: selectedTab) { oldTab, newTab in
            if oldTab == .control && newTab != .control {
                coordinator.controlService.disarmIfNeeded()
            }
        }
        .onChange(of: desiredLiveViewRunning, initial: true) { _, running in
            coordinator.liveViewService.setDesiredRunning(running)
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else {
                return
            }
            coordinator.refreshLocationAuthorization()
            coordinator.wifiManager.resumeAfterManualJoin()
        }
    }
}

enum MainTab: Hashable {
    case location
    case control
    case album
}

/// 各 Tab 共用的顶部悬浮玻璃状态胶囊栏 + 配件 / 诊断入口。
struct GlassTopBar: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    @Binding var showingPairing: Bool
    @Binding var showingDiagnostics: Bool

    @Namespace private var capsuleNamespace

    var body: some View {
        GlassEffectContainer(spacing: LiquidGlass.capsuleSpacing) {
            // 大字号 / 窄屏下优先保证连接状态可读，Wi-Fi 状态让位。
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    connectionCapsule
                    wifiCapsule
                    Spacer(minLength: 0)
                    actionButtons
                }

                HStack(spacing: 10) {
                    connectionCapsule
                    Spacer(minLength: 0)
                    actionButtons
                }
            }
        }
        .animation(.snappy, value: coordinator.connectionState)
        .animation(.snappy, value: coordinator.wifiManager.isReady)
        .animation(.snappy, value: coordinator.isYieldingConnection)
    }

    @ViewBuilder
    private var wifiCapsule: some View {
        if coordinator.wifiManager.isReady {
            GlassStatusCapsule(
                title: "Wi-Fi 已就绪",
                systemImage: "wifi",
                tint: .green
            )
            .glassEffectID("wifi", in: capsuleNamespace)
            .glassEffectTransition(.materialize)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 10) {
            Button {
                showingPairing = true
            } label: {
                Image(systemName: "camera")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .liquidGlassCircle(interactive: true)
            .glassEffectID("pairing", in: capsuleNamespace)
            .accessibilityLabel("配件与权限")
            .accessibilityHint("绑定或解除 LUMIX 相机")

            Button {
                showingDiagnostics = true
            } label: {
                Image(systemName: "waveform.path.ecg")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .liquidGlassCircle(interactive: true)
            .glassEffectID("diagnostics", in: capsuleNamespace)
            .accessibilityLabel("诊断日志")
            .accessibilityHint("查看蓝牙、GPS 与 Wi-Fi 诊断信息")
        }
    }

    private var connectionCapsule: some View {
        let stateInfo = connectionCapsuleInfo

        return GlassStatusCapsule(
            title: stateInfo.title,
            systemImage: stateInfo.systemImage,
            tint: stateInfo.tint
        )
        .glassEffectID("connection", in: capsuleNamespace)
        .accessibilityLabel("蓝牙连接状态：\(stateInfo.title)")
    }

    private var connectionCapsuleInfo: (title: String, systemImage: String, tint: Color) {
        switch coordinator.connectionState {
        case .ready:
            return ("已连接 BLE", "antenna.radiowaves.left.and.right", .blue)
        case .connecting, .discoveringServices, .discoveringCharacteristics, .handshaking:
            return ("连接中", "dot.radiowaves.left.and.right", .blue)
        case .paused:
            return (
                coordinator.isYieldingConnection ? "已让出" : "已暂停",
                "pause.circle",
                .orange
            )
        case .waitingForCamera:
            return ("等待相机", "camera.badge.ellipsis", .secondary)
        case .bluetoothUnavailable:
            return ("蓝牙不可用", "antenna.radiowaves.left.and.right.slash", .orange)
        case .idle:
            return ("未配对", "moon.zzz", .secondary)
        }
    }
}
