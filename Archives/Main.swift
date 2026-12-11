import ArchiveKit
import Darwin
import SwiftUI

/// The app's entry point. Started by itself to extract, as ArchiveKit's ExtractionProcess
/// starts its helper, it extracts and exits before any of the app starts; otherwise it runs
/// the app.
@main
enum Main {
    static func main() {
        if let status = ExtractionProcess.serve(CommandLine.arguments) {
            exit(status)
        }
        ArchivesApp.main()
    }
}
