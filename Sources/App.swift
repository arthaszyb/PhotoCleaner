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
        .commands {
            // the main actions are also in the menu bar, with shortcuts
            CommandMenu("Library") {
                Button("Start") { model.start() }
                    .keyboardShortcut("r", modifiers: .command)
                Button("Next batch") { model.nextBatch() }
                    .keyboardShortcut("]", modifiers: .command)
                Button("Stop") { model.stop() }
                    .keyboardShortcut(".", modifiers: .command)
                Divider()
                Button("Analyse whole library") { model.runWholeLibrary() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Divider()
                Button("Open Photos") { PhotoLibrary.openPhotosApp() }
            }
        }
        Settings {
            SettingsView()
                .environmentObject(model)
        }
    }
}
