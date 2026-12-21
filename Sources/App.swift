import SwiftUI

@main
struct PhotoCleanerApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup("PhotoCleaner") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 1000, minHeight: 680)
        }
        Settings {
            SettingsView()
                .environmentObject(model)
        }
    }
}
