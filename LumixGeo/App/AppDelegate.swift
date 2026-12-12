import UIKit

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    let coordinator = GeoSyncCoordinator()

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [
            UIApplication.LaunchOptionsKey: Any
        ]? = nil
    ) -> Bool {
        // Hosted 单测也会完整走 App 启动流程；若此时启动 coordinator，
        // Simulator 中会拉起 BLE / 定位 / 网络等真实服务，产生权限弹窗与后台噪声，
        // 甚至让测试进程无法稳定退出，因此单测环境直接短路。
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return true
        }

        let restoringBluetooth = launchOptions?[.bluetoothCentrals] != nil
        coordinator.start(restoringBluetooth: restoringBluetooth)
        return true
    }
}
