import SparkleUI
import SwiftUI

/// Settings, which sets `isOpen` while it's open.
struct SettingsView: View {
    @Binding var isOpen: Bool
    let updates: Updates
    @AppStorage(Preferences.deleteAfterExtraction) private var deleteAfterExtraction: Bool
    @AppStorage(Preferences.quitAfterExtraction) private var quitAfterExtraction: Bool
    @AppStorage(Preferences.folderForSingleFile) private var folderForSingleFile: Bool

    var body: some View {
        Form {
            Section {
                Toggle("New folder for a single file", isOn: $folderForSingleFile)
            } header: {
                Text("Extraction")
            } footer: {
                Text(
                    "An archive with several items extracts into a new folder beside it. A single folder goes beside it as it is."
                )
                .foregroundStyle(.secondary)
            }
            Section("After successful extraction") {
                Toggle("Move archive to Trash", isOn: $deleteAfterExtraction)
                Toggle("Quit app", isOn: $quitAfterExtraction)
            }
            Section {
                Toggle(
                    "Check for updates automatically",
                    isOn: Binding(get: { updates.automaticallyChecks }, set: updates.setAutomaticallyChecks))
                Toggle(
                    "Download updates automatically",
                    isOn: Binding(get: { updates.automaticallyDownloads }, set: updates.setAutomaticallyDownloads)
                )
                .disabled(!updates.allowsAutomaticDownloads)
                LabeledContent("Version \(Self.version)") {
                    Button("Check Now", action: updates.checkForUpdates)
                        .disabled(!updates.canCheckForUpdates)
                }
                Link("Changelog", destination: Self.changelog)
            } header: {
                Text("Updates")
            }
            Section {
                Link("Support", destination: Links.support)
                Link("Privacy Policy", destination: Links.privacyPolicy)
            } header: {
                Text("Help")
            } footer: {
                Text(Self.copyright)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        // As tall as what it holds, which the window fits, rather than scrolling.
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 400)
        .onAppear { isOpen = true }
        .onDisappear { isOpen = false }
    }

    /// Each release's notes, on its GitHub release.
    static let changelog = URL(string: "https://github.com/velocityzen/Archives/releases")!

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    static var copyright: String {
        Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String ?? ""
    }
}

#Preview {
    SettingsView(isOpen: .constant(true), updates: .preview(.idle, appName: "Archives", currentVersion: "0.1.0"))
}
