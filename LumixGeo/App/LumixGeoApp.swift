import SwiftUI

@main
struct LumixGeoApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environmentObject(appDelegate.coordinator)
                .environmentObject(appDelegate.coordinator.eventLog)
        }
    }
}
