import SwiftUI

@main
struct PhotoCleanerApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup("照片清理") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 1000, minHeight: 680)
        }
    }
}
