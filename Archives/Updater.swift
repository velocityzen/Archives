import Sparkle
import SwiftUI

/// The "Check for Updates…" menu item, enabled while the updater can check.
struct CheckForUpdatesView: View {
    let viewModel: CheckForUpdatesViewModel

    var body: some View {
        Button("Check for Updates…", action: viewModel.checkForUpdates)
            .disabled(!viewModel.canCheckForUpdates)
    }
}

/// Whether `updater` can check for updates, as it says, and its check. The updater is the one
/// the app makes once, as Sparkle's SwiftUI guide has it: a view's `@State` default is made
/// again each time the view is, which would make and start another updater each time.
@Observable
@MainActor
final class CheckForUpdatesViewModel {
    private(set) var canCheckForUpdates = false

    @ObservationIgnored private let updater: SPUUpdater
    @ObservationIgnored private var observation: NSKeyValueObservation?

    init(updater: SPUUpdater) {
        self.updater = updater
        observation = updater.observe(\.canCheckForUpdates, options: [.new, .initial]) {
            [weak self] _, change in
            let canCheck = change.newValue ?? false
            Task { @MainActor in
                self?.canCheckForUpdates = canCheck
            }
        }
    }

    func checkForUpdates() {
        updater.checkForUpdates()
    }
}
