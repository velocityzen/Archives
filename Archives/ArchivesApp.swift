import Sparkle
import SwiftUI

/// Run by Main, unless the app was started to extract.
struct ArchivesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var state = ArchivesState()
    @State private var mainWindow = MainWindow()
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
                .background(WindowReader { mainWindow.attach($0, isEmpty: state.items.isEmpty) })
                .onChange(of: state.items.map(\.id)) { old, new in
                    // An archive queued, by a drop or from Finder.
                    if new.contains(where: { !old.contains($0) }) {
                        mainWindow.showQueue()
                    }
                }
                .onAppear {
                    appDelegate.state = state
                }
                .onOpenURL { url in
                    state.enqueue(url)
                }
        }
        // The content's minimum, and no maximum: MainWindow sizes it, not SwiftUI, as its content
        // changes.
        .windowResizability(.contentMinSize)
        // Centered the first time. MainWindow places it after that, so SwiftUI doesn't restore it.
        .defaultWindowPlacement { _, _ in
            WindowPlacement(.center, size: MainWindow.emptySize)
        }
        .restorationBehavior(.disabled)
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
