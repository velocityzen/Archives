import SparkleUI
import SwiftUI

/// Run by Main, unless the app was started to extract.
struct ArchivesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var state = ArchivesState()
    @State private var mainWindow = MainWindow()
    /// Sparkle's updater, made and started once, as the app is. An update shows in a pill at the
    /// bottom of the main window, which opens its release notes.
    private let updates: Updates

    init() {
        // Versions that ran command-line tools kept what they found here.
        UserDefaults.standard.removeObject(forKey: "detectedCLITools")
        UserDefaults.standard.removeObject(forKey: "hasScannedCLITools")

        updates = Updates(presentation: .window)
    }

    var body: some Scene {
        Window("Archives", id: "main") {
            ArchiveView(
                state: state, updates: updates,
                onQueueHeight: { height in Task { await mainWindow.setQueue(height: height) } },
                onUpdateBar: { await mainWindow.setUpdateBar(height: $0) }
            )
            .background(WindowReader { mainWindow.attach($0, isEmpty: state.items.isEmpty) })
            .onChange(of: state.items.map(\.id)) { old, new in
                // Emptied once every archive is extracted, as the app stays open.
                guard !new.isEmpty else {
                    Task { await mainWindow.showEmpty() }
                    return
                }
                // Archives queued: from Finder, the window goes out of the way of what's on the
                // screen; dropped on it or chosen in its panel, it stays where it is.
                let queued = state.items.filter { !old.contains($0.id) }
                guard !queued.isEmpty else { return }
                let source: ArchiveItem.Source = queued.contains { $0.source == .elsewhere } ? .elsewhere : .window
                Task { await mainWindow.showQueue(from: source) }
            }
            .onChange(of: updates.state != .idle, initial: true) { _, isShown in
                // The app stays open while an update shows.
                state.isUpdateShown = isShown
            }
            .onAppear {
                appDelegate.state = state
            }
            .onOpenURL { url in
                state.enqueue(url, from: .elsewhere)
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
            CommandGroup(replacing: .appInfo) {
                Button("About Archives", action: AboutPanel.show)
            }
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton(updates: updates)
            }
            // In place of "Archives Help", which has no help book to show.
            CommandGroup(replacing: .help) {
                Link("Archives Support", destination: Links.support)
                Link("Privacy Policy", destination: Links.privacyPolicy)
            }
        }

        Settings {
            SettingsView(isOpen: $state.isSettingsOpen, updates: updates)
        }
    }
}
