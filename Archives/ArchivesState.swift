import SwiftUI

struct ArchiveItem: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    var status: ItemStatus

    var filename: String { url.lastPathComponent }

    enum ItemStatus: Equatable {
        case pending
        case extracting
        case success(destination: String)
        case error(String)
    }
}

@Observable
@MainActor
class ArchivesState {
    var items: [ArchiveItem] = []
    @ObservationIgnored @AppStorage(Preferences.deleteAfterExtraction) var deleteAfterExtraction: Bool
    @ObservationIgnored @AppStorage(Preferences.quitAfterExtraction) var quitAfterExtraction: Bool
    @ObservationIgnored @AppStorage(Preferences.folderForSingleFile) var folderForSingleFile: Bool

    /// Extracts an archive, given whether to delete it after and to put a single file in a
    /// folder.
    typealias Extract = @Sendable (URL, Bool, Bool) async -> Result<URL, ExtractionError>

    /// How many archives extract at once: one fewer than the Mac's active cores, which leaves
    /// one for the app and the rest of the Mac, and at least one. Each extracts in a process
    /// of its own.
    static let extractionLimit = max(1, ProcessInfo.processInfo.activeProcessorCount - 1)

    @ObservationIgnored private let limit: Int
    @ObservationIgnored private let extract: Extract
    private var extracting = 0

    /// A queue that reads its settings from `store`, the app's by default, extracts up to
    /// `limit` archives at once, and extracts each with `extract`.
    init(
        store: UserDefaults? = nil,
        limit: Int = ArchivesState.extractionLimit,
        extract: @escaping Extract = { url, deleteAfterExtraction, folderForSingleFile in
            await extractArchive(
                at: url, deleteAfterExtraction: deleteAfterExtraction, folderForSingleFile: folderForSingleFile)
        }
    ) {
        _deleteAfterExtraction = AppStorage(Preferences.deleteAfterExtraction, store: store)
        _quitAfterExtraction = AppStorage(Preferences.quitAfterExtraction, store: store)
        _folderForSingleFile = AppStorage(Preferences.folderForSingleFile, store: store)
        self.limit = max(1, limit)
        self.extract = extract
    }

    /// The first archive extracting.
    var currentItem: ArchiveItem? {
        items.first { $0.status == .extracting }
    }

    var extractingCount: Int {
        items.filter { $0.status == .extracting }.count
    }

    var pendingCount: Int {
        items.filter { $0.status == .pending }.count
    }

    var hasMutliple: Bool {
        items.count > 1
    }

    var hasCompleted: Bool {
        !items.isEmpty
            && items.allSatisfy {
                if case .success = $0.status { return true }
                if case .error = $0.status { return true }
                return false
            }
    }

    var hasErrors: Bool {
        items.contains {
            if case .error = $0.status { return true }
            return false
        }
    }

    func enqueue(_ url: URL) {
        guard ArchiveRegistry.isSupported(url: url) else { return }
        guard !items.contains(where: { $0.url == url }) else { return }

        items.append(ArchiveItem(url: url, status: .pending))
        processQueue()
    }

    func enqueue(_ urls: [URL]) {
        for url in urls {
            enqueue(url)
        }
    }

    /// Starts the archives waiting, as many as the limit leaves room for, and once none is
    /// waiting or extracting, is done.
    private func processQueue() {
        while extracting < limit, let index = items.firstIndex(where: { $0.status == .pending }) {
            start(at: index)
        }
        if extracting == 0 {
            didProcessQueue()
        }
    }

    private func start(at index: Int) {
        items[index].status = .extracting
        extracting += 1

        let url = items[index].url
        let deleteAfterExtraction = deleteAfterExtraction
        let folderForSingleFile = folderForSingleFile
        Task {
            let result = await extract(url, deleteAfterExtraction, folderForSingleFile)

            if let currentIndex = items.firstIndex(where: { $0.url == url }) {
                switch result {
                    case .success(let destination):
                        items[currentIndex].status = .success(destination: destination.path)
                    case .failure(let error):
                        items[currentIndex].status = .error(error.localizedDescription)
                }
            }

            extracting -= 1
            processQueue()
        }
    }

    private var isSettingsWindowOpen: Bool {
        NSApplication.shared.windows.contains {
            $0.identifier?.rawValue == "com_apple_SwiftUI_Settings_window"
        }
    }

    private func didProcessQueue() {
        guard quitAfterExtraction && hasCompleted && !hasErrors && !isSettingsWindowOpen else {
            return
        }

        Task {
            try? await Task.sleep(for: .seconds(3))
            NSApplication.shared.terminate(nil)
        }
    }
}
