import Sparkle
import SwiftUI

/// Run by Main, unless the app was started to extract.
struct ArchivesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var state = ArchivesState()
    /// Sparkle's updater, made and started once, as the app is.
    private let updaterController: SPUStandardUpdaterController
    private let updates: CheckForUpdatesViewModel

    init() {
        // Versions that ran command-line tools kept what they found here.
        UserDefaults.standard.removeObject(forKey: "detectedCLITools")
        UserDefaults.standard.removeObject(forKey: "hasScannedCLITools")

        updaterController = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        updates = CheckForUpdatesViewModel(updater: updaterController.updater)
    }

    var body: some Scene {
        Window("Archives", id: "main") {
            ArchiveView(state: state)
                .onAppear {
                    appDelegate.state = state
                }
                .onOpenURL { url in
                    state.enqueue(url)
                }
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesView(viewModel: updates)
            }
        }

        Settings {
            SettingsView(isOpen: $state.isSettingsOpen)
        }
    }
}
