import SwiftUI

/// Run by Main, unless the app was started to extract.
struct ArchivesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var state = ArchivesState()
    @State private var mainWindow = MainWindow()
    /// Sparkle's updater, made and started once, as the app is.
    private let updates: Updates

    init() {
        // Versions that ran command-line tools kept what they found here.
        UserDefaults.standard.removeObject(forKey: "detectedCLITools")
        UserDefaults.standard.removeObject(forKey: "hasScannedCLITools")

        updates = Updates()
    }

    var body: some Scene {
        Window("Archives", id: "main") {
            ArchiveView(state: state, updates: updates, onQueueHeight: { mainWindow.setQueue(height: $0) })
                .background(WindowReader { mainWindow.attach($0, isEmpty: state.items.isEmpty) })
                .onChange(of: state.items.map(\.id)) { old, new in
                    // An archive queued, by a drop or from Finder.
                    if new.contains(where: { !old.contains($0) }) {
                        mainWindow.showQueue()
                    }
                }
                .onChange(of: updates.offer != nil, initial: true) { _, isOffered in
                    // The app stays open while an update is offered, and the window makes room for it.
                    state.isUpdateOffered = isOffered
                    mainWindow.setUpdateBar(height: isOffered ? UpdateBar.height : 0)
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
                CheckForUpdatesView(updates: updates)
            }
        }

        Settings {
            SettingsView(isOpen: $state.isSettingsOpen, updates: updates)
        }
    }
}
