import SwiftUI

class AppDelegate: NSObject, NSApplicationDelegate {
    var state: ArchivesState?

    func application(_ application: NSApplication, open urls: [URL]) {
        state?.enqueue(urls, from: .elsewhere)
    }

    /// Quitting while archives extract asks first. Stopping cancels them, which keeps what they
    /// extracted so far and the archives, and the app quits once their helpers have ended, each
    /// having quarantined what it wrote.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state, state.isExtracting else {
            return .terminateNow
        }

        let alert = NSAlert()
        alert.messageText = "Stop extracting and quit?"
        alert.informativeText =
            "Archives still extracting stop where they are: what they've extracted so far stays beside them, "
            + "and the archives are kept."
        alert.addButton(withTitle: "Stop and Quit")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else {
            return .terminateCancel
        }

        state.stop {
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
