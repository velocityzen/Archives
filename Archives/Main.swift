import ArchiveKit
import Darwin
import SwiftUI

/// The app's entry point. Started by itself to extract, as ArchiveKit's ExtractionProcess
/// starts its helper, it extracts and exits before any of the app starts. Started by Xcode to
/// show previews, it runs PreviewsHost, and to run the app's tests, TestsHost. Otherwise it
/// runs the app.
@main
enum Main {
    static func main() {
        if let status = ExtractionProcess.serve(CommandLine.arguments) {
            exit(status)
        }
        let environment = ProcessInfo.processInfo.environment
        if environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
            PreviewsHost.main()
        } else if environment["XCTestBundlePath"] != nil {
            TestsHost.main()
        } else {
            ArchivesApp.main()
        }
    }
}

/// What Xcode runs to show previews in, in place of the app: no window of its own, and no
/// updater. The app's window traps there: its scene's defaultWindowPlacement gives it a window
/// layout, which SwiftUI applies to a root view that Xcode's preview host doesn't give it.
struct PreviewsHost: App {
    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

/// What the app's tests run in, in place of the app, which has the app's bundle ID and so the
/// user's settings. It has no window of its own, no updater and no app delegate, and it stays
/// out of the Dock and the menu bar. The app's window showed empty while the tests ran, saving
/// where it was, and the app came to the front, where it was quit, and the tests with it.
struct TestsHost: App {
    @NSApplicationDelegateAdaptor private var delegate: Delegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }

    final class Delegate: NSObject, NSApplicationDelegate {
        func applicationWillFinishLaunching(_ notification: Notification) {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}
