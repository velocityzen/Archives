import SwiftUI

struct SettingsView: View {
    @AppStorage(Preferences.deleteAfterExtraction) private var deleteAfterExtraction: Bool
    @AppStorage(Preferences.quitAfterExtraction) private var quitAfterExtraction: Bool

    var body: some View {
        Form {
            Section("After successful extraction") {
                Toggle("Delete archive", isOn: $deleteAfterExtraction)
                Toggle("Quit app", isOn: $quitAfterExtraction)
            }
        }
        .formStyle(.grouped)
        .frame(width: 400)
    }
}

#Preview {
    SettingsView()
}
