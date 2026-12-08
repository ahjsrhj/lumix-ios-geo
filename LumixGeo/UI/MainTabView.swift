import SwiftUI

/// 底部 Dock（定位 / 控制 / 相册）根导航。
///
/// iOS 26/27 下原生 `TabView` 渲染为悬浮液态毛玻璃胶囊底栏；
/// 切换 Tab 不会中断「定位」页触发的后台坐标同步，也不会误断开蓝牙。
struct MainTabView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: MainTab = .location
    @State private var showingPairing = false
    @State private var showingDiagnostics = false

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
                    showingDiagnostics: $showingDiagnostics
                )
            }
        }
        .tint(.accentColor)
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
            // 全局状态刷新提升到根视图：用户首次停留在「控制」/「相册」Tab 时也不遗漏权限初始化。
            coordinator.refreshLocationAuthorization()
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

/// 各 Tab 共用的顶部状态胶囊栏 + 配件 / 诊断入口。
struct GlassTopBar: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    @Binding var showingPairing: Bool
    @Binding var showingDiagnostics: Bool

    @Namespace private var capsuleNamespace

    var body: some View {
        GlassEffectContainer(spacing: LiquidGlass.capsuleSpacing) {
            HStack(spacing: 10) {
                connectionCapsule

                if coordinator.wifiManager.isReady {
                    GlassStatusCapsule(
                        title: "Wi-Fi 已就绪",
                        systemImage: "wifi",
                        tint: .green
                    )
                    .glassEffectID("wifi", in: capsuleNamespace)
                }

                Spacer(minLength: 0)

                Button {
                    showingPairing = true
                } label: {
                    Image(systemName: "camera")
                        .font(.body.weight(.semibold))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .liquidGlassCapsule()
                .glassEffectID("pairing", in: capsuleNamespace)
                .accessibilityLabel("配件")

                Button {
                    showingDiagnostics = true
                } label: {
                    Image(systemName: "waveform.path.ecg")
                        .font(.body.weight(.semibold))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .liquidGlassCapsule()
                .glassEffectID("diagnostics", in: capsuleNamespace)
                .accessibilityLabel("诊断")
            }
        }
    }

    private var connectionCapsule: some View {
        let title: String
        let systemImage: String
        let tint: Color

        switch coordinator.connectionState {
        case .ready:
            title = "已连接 BLE"
            systemImage = "antenna.radiowaves.left.and.right"
            tint = .blue
        case .paused:
            title = coordinator.isYieldingConnection ? "已让出" : "已暂停"
            systemImage = "pause.circle"
            tint = .orange
        case .waitingForCamera, .connecting:
            title = "等待相机"
            systemImage = "camera.badge.ellipsis"
            tint = .secondary
        default:
            title = "待机"
            systemImage = "moon.zzz"
            tint = .secondary
        }

        return GlassStatusCapsule(
            title: title,
            systemImage: systemImage,
            tint: tint
        )
        .glassEffectID("connection", in: capsuleNamespace)
    }
}
