import SwiftUI

/// Run by Main, unless the app was started to extract.
struct ArchivesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var state = ArchivesState()

    init() {
        // Versions that ran command-line tools kept what they found here.
        UserDefaults.standard.removeObject(forKey: "detectedCLITools")
        UserDefaults.standard.removeObject(forKey: "hasScannedCLITools")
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
            CheckForUpdatesView()
          }
        }

        Settings {
            SettingsView()
        }
    }
}
