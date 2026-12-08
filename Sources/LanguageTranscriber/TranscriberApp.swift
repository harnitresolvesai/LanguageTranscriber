import SwiftUI

@main
struct TranscriberApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var viewModel = TranscriberViewModel()

    var body: some Scene {
        WindowGroup("Language Transcriber") {
            ContentView()
                .environmentObject(viewModel)
                .onAppear { appDelegate.viewModel = viewModel }
                .frame(minWidth: 760, minHeight: 480)
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        // Standard macOS Settings scene — opens with Cmd+, from the menu bar.
        Settings {
            SettingsView()
                .environmentObject(viewModel)
        }
    }
}

/// Saves the row in progress and the last autosave when the app quits (Cmd-Q).
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var viewModel: TranscriberViewModel?

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { viewModel?.prepareForQuit() }
    }
}
