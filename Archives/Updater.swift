import Sparkle
import SwiftUI

/// The "Check for Updates…" menu item, enabled while the updater can check.
struct CheckForUpdatesView: View {
    let updates: Updates

    var body: some View {
        Button("Check for Updates…", action: updates.checkForUpdates)
            .disabled(!updates.canCheckForUpdates)
    }
}

/// An update offered at the bottom of the main window.
enum UpdateOffer: Equatable {
    /// Downloaded: it installs as the app quits, or now, as the app restarts into it.
    case ready(version: String)
    /// Found, and not downloaded, as automatic downloads are off or Sparkle needs the user to
    /// download it: Sparkle's window downloads and installs it.
    case available(version: String)
}

/// Sparkle's updater, which the app makes once, as Sparkle's SwiftUI guide has it, and the update
/// it offers. Sparkle checks without asking first, as `SUEnableAutomaticChecks` is in Info.plist,
/// and downloads what it finds in the background, as `SUAutomaticallyUpdate` is, until Settings
/// turns either off. An update a scheduled check finds is offered in the main window, not in
/// Sparkle's windows; one the user checks for shows in Sparkle's.
@Observable
@MainActor
final class Updates: NSObject {
    private(set) var offer: UpdateOffer?
    private(set) var canCheckForUpdates = false
    private(set) var automaticallyChecks = false
    private(set) var automaticallyDownloads = false
    /// Whether automatic downloads can be turned on: only while automatic checks are.
    private(set) var allowsAutomaticDownloads = false

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    /// Installs the ready update and relaunches the app.
    @ObservationIgnored private var installNow: (() -> Void)?

    /// Makes Sparkle's updater and, if `starting`, starts it. Tests don't.
    init(starting: Bool = true) {
        super.init()
        guard starting else { return }
        let controller = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        observe(controller.updater)
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    func setAutomaticallyChecks(_ isOn: Bool) {
        controller?.updater.automaticallyChecksForUpdates = isOn
    }

    func setAutomaticallyDownloads(_ isOn: Bool) {
        controller?.updater.automaticallyDownloadsUpdates = isOn
    }

    /// Restarts into the ready update, or shows the found one in Sparkle's window.
    func update() {
        switch offer {
            case .ready:
                installNow?()
            case .available:
                // Brings the update Sparkle found to the front, in its window.
                checkForUpdates()
            case nil:
                break
        }
    }

    /// Stops offering the update. A ready one still installs as the app quits; a found one is
    /// offered again after Sparkle's next scheduled check.
    func later() {
        offer = nil
    }

    /// Offers an update that's downloaded, which `install` installs, relaunching the app.
    func offerReady(version: String, install: @escaping () -> Void) {
        installNow = install
        offer = .ready(version: version)
    }

    /// Offers an update that's found and not downloaded.
    func offerAvailable(version: String) {
        offer = .available(version: version)
    }

    /// Stops offering a found update, once Sparkle's window shows it or its session ends.
    func withdrawAvailable() {
        if case .available = offer {
            offer = nil
        }
    }

    /// Keeps what Settings and the menu show as the updater has it.
    private func observe(_ updater: SPUUpdater) {
        func mirror(
            _ keyPath: KeyPath<SPUUpdater, Bool>, into set: @escaping @MainActor @Sendable (Updates, Bool) -> Void
        ) -> NSKeyValueObservation {
            updater.observe(keyPath, options: [.initial, .new]) { [weak self] _, change in
                let value = change.newValue ?? false
                Task { @MainActor in
                    if let self {
                        set(self, value)
                    }
                }
            }
        }
        observations = [
            mirror(\.canCheckForUpdates) { $0.canCheckForUpdates = $1 },
            mirror(\.automaticallyChecksForUpdates) { $0.automaticallyChecks = $1 },
            mirror(\.automaticallyDownloadsUpdates) { $0.automaticallyDownloads = $1 },
            mirror(\.allowsAutomaticUpdates) { $0.allowsAutomaticDownloads = $1 },
        ]
    }
}

extension Updates: SPUUpdaterDelegate {
    /// An update downloaded in the background is offered, and installed when the app restarts
    /// for it, or quits: Sparkle shows nothing.
    func updater(
        _ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        offerReady(version: item.displayVersionString, install: immediateInstallHandler)
        return true
    }
}

extension Updates: SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool {
        true
    }

    /// A scheduled check's update is offered in the main window, not in Sparkle's.
    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        if !handleShowingUpdate {
            offerAvailable(version: update.displayVersionString)
        }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        withdrawAvailable()
    }

    func standardUserDriverWillFinishUpdateSession() {
        withdrawAvailable()
    }
}

/// The update offered, at the bottom of the main window: Later, and Restart for one that's ready
/// or Update for one that's found.
struct UpdateBar: View {
    /// Its height, which the main window makes room for.
    static let height: CGFloat = 40

    let offer: UpdateOffer
    let update: () -> Void
    let later: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Later", action: later)
                Button(action: update) {
                    Text(action)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .frame(maxHeight: .infinity)
        }
        .frame(height: Self.height)
    }

    private var message: String {
        switch offer {
            case .ready(let version): "Archives \(version) is ready"
            case .available(let version): "Archives \(version) is available"
        }
    }

    private var action: String {
        switch offer {
            case .ready: "Restart"
            case .available: "Update…"
        }
    }
}
