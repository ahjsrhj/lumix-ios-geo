import SwiftUI

@main
struct LumixGeoApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appDelegate.coordinator)
                .environmentObject(appDelegate.coordinator.eventLog)
        }
    }
}
