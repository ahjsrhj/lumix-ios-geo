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
        let restoringBluetooth = launchOptions?[.bluetoothCentrals] != nil
        coordinator.start(restoringBluetooth: restoringBluetooth)
        return true
    }
}
