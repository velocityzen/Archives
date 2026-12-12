import ArchiveKit
import Darwin
import SwiftUI

/// The app's entry point. Started by itself to extract, as ArchiveKit's ExtractionProcess
/// starts its helper, it extracts and exits before any of the app starts. Started by Xcode to
/// show previews, it runs PreviewsHost. Otherwise it runs the app.
@main
enum Main {
    static func main() {
        if let status = ExtractionProcess.serve(CommandLine.arguments) {
            exit(status)
        }
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
            PreviewsHost.main()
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
