import SwiftUI

/// A setting the app keeps in UserDefaults: its key, and the value it has until it's first
/// changed.
nonisolated struct Preference<Value: Sendable>: Sendable {
    let key: String
    let defaultValue: Value
}

/// The app's settings, each with its one key and default. The app and Settings both read them
/// with @AppStorage, whose default is used until the setting is first changed, so both take it
/// from here: two defaults would let Settings show one value while the app acts on the other.
nonisolated enum Preferences {
    /// An archive that's extracted is moved to the Trash. The key is as it was when the archive
    /// was deleted, so the setting carries over.
    static let deleteAfterExtraction = Preference(key: "deleteAfterExtraction", defaultValue: false)
    static let quitAfterExtraction = Preference(key: "quitAfterExtraction", defaultValue: true)
    /// An archive holding a single file extracts it into a new folder, as one holding several
    /// items does, rather than beside the archive.
    static let folderForSingleFile = Preference(key: "folderForSingleFile", defaultValue: false)
}

extension AppStorage where Value == Bool {
    init(_ preference: Preference<Bool>, store: UserDefaults? = nil) {
        self.init(wrappedValue: preference.defaultValue, preference.key, store: store)
    }
}
