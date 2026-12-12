import SwiftUI

/// Settings, which sets `isOpen` while it's open.
struct SettingsView: View {
    @Binding var isOpen: Bool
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
        }
        .formStyle(.grouped)
        .frame(width: 400)
        .onAppear { isOpen = true }
        .onDisappear { isOpen = false }
    }
}

#Preview {
    SettingsView(isOpen: .constant(true))
}
