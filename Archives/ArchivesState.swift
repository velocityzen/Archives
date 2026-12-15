import SwiftUI

struct ArchiveItem: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    var status: ItemStatus
    /// How much of the archive has been read while it extracts, from 0 to 1, once its helper
    /// has said.
    var progress: Double?
    /// Where the archive was queued from, which tells where the main window goes.
    var source = Source.elsewhere

    var filename: String { url.lastPathComponent }

    /// Where an archive was queued from.
    enum Source: Equatable {
        /// Opened with the app from outside its window, such as from Finder or on its Dock icon.
        case elsewhere
        /// Dropped on the main window, or chosen in its open panel.
        case window
    }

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
    /// folder, telling how far it has got, from 0 to 1, as it goes.
    typealias Extract =
        @Sendable (URL, Bool, Bool, @escaping @Sendable (Double) -> Void) async -> Result<
            URL, ExtractionError
        >

    /// How many archives extract at once: one fewer than the Mac's active cores, which leaves
    /// one for the app and the rest of the Mac, and at least one. Each extracts in a process
    /// of its own.
    static let extractionLimit = max(1, ProcessInfo.processInfo.activeProcessorCount - 1)

    @ObservationIgnored private let limit: Int
    @ObservationIgnored private let extract: Extract
    @ObservationIgnored private let doneDelay: Duration
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let terminate: @MainActor () -> Void
    private var extracting = 0
    /// Each extraction's task, by its item, so stopping can cancel it.
    @ObservationIgnored private var tasks: [ArchiveItem.ID: Task<Void, Never>] = [:]
    /// The wait once every archive is extracted, before the app quits or the queue empties,
    /// which an archive queued meanwhile cancels.
    @ObservationIgnored private var waiting: Task<Void, Never>?
    /// Called once every extraction has stopped, when the queue was stopped: nothing more starts.
    @ObservationIgnored private var stopped: (@MainActor () -> Void)?
    @ObservationIgnored private var isStopping = false
    /// Whether Settings is open, where "Quit app" may be turned off: the app doesn't quit after
    /// its extractions while it is, and the queue empties instead. Settings tells it as it opens
    /// and closes.
    @ObservationIgnored var isSettingsOpen = false
    /// Whether an update shows at the bottom of the main window, such as one found or ready to
    /// install: the app doesn't quit after its extractions while one does, so it stays, and the
    /// queue empties instead.
    @ObservationIgnored var isUpdateShown = false

    /// A queue that reads its settings from `store`, the app's by default, extracts up to
    /// `limit` archives at once, and extracts each with `extract`. `doneDelay` after its archives
    /// are all extracted, by `clock`, which tests move, it calls `terminate` with "Quit app" on,
    /// and otherwise empties.
    init(
        store: UserDefaults? = nil,
        limit: Int = ArchivesState.extractionLimit,
        doneDelay: Duration = .seconds(3),
        clock: any Clock<Duration> = ContinuousClock(),
        terminate: @escaping @MainActor () -> Void = { NSApplication.shared.terminate(nil) },
        extract: @escaping Extract = {
            url, deleteAfterExtraction, folderForSingleFile, onProgress in
            await extractArchive(
                at: url, deleteAfterExtraction: deleteAfterExtraction,
                folderForSingleFile: folderForSingleFile,
                onProgress: onProgress)
        }
    ) {
        _deleteAfterExtraction = AppStorage(Preferences.deleteAfterExtraction, store: store)
        _quitAfterExtraction = AppStorage(Preferences.quitAfterExtraction, store: store)
        _folderForSingleFile = AppStorage(Preferences.folderForSingleFile, store: store)
        self.limit = max(1, limit)
        self.doneDelay = doneDelay
        self.clock = clock
        self.terminate = terminate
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

    /// Whether an archive is extracting or waiting to.
    var isExtracting: Bool {
        extracting > 0 || items.contains { $0.status == .pending }
    }

    var hasMultiple: Bool {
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

    /// Whether the queue waits once every archive is extracted: when the wait is over, the app
    /// quits, or the queue empties, unless an archive is queued meanwhile.
    var isWaiting: Bool {
        waiting != nil
    }

    var hasErrors: Bool {
        items.contains {
            if case .error = $0.status { return true }
            return false
        }
    }

    /// Queues the archive at `url`, from `source`, unless the queue is stopping, as the app quits.
    /// One waiting or extracting isn't queued twice; one that's done or failed is queued again,
    /// in place of what it was, as it may have been downloaded again, or what it extracted
    /// removed. The app doesn't quit, nor the queue empty, while it extracts: a wait once every
    /// archive is extracted is cancelled.
    func enqueue(_ url: URL, from source: ArchiveItem.Source = .elsewhere) {
        guard !isStopping else { return }
        guard ArchiveRegistry.isSupported(url: url) else { return }
        let isQueued = items.contains {
            $0.url == url && ($0.status == .pending || $0.status == .extracting)
        }
        guard !isQueued else { return }

        waiting?.cancel()
        waiting = nil
        items.removeAll { $0.url == url }
        items.append(ArchiveItem(url: url, status: .pending, source: source))
        processQueue()
    }

    func enqueue(_ urls: [URL], from source: ArchiveItem.Source = .elsewhere) {
        for url in urls {
            enqueue(url, from: source)
        }
    }

    /// Stops the queue, as the app quits: what's waiting isn't extracted, and what's extracting
    /// is cancelled, which keeps what it extracted so far and the archive. `done` is called once
    /// every extraction has ended, and its helper with it, having quarantined what it wrote.
    func stop(then done: @escaping @MainActor () -> Void) {
        isStopping = true
        waiting?.cancel()
        waiting = nil
        for index in items.indices where items[index].status == .pending {
            items[index].status = .error("Not extracted, as the app quit.")
        }
        guard extracting > 0 else {
            done()
            return
        }
        stopped = done
        for task in tasks.values {
            task.cancel()
        }
    }

    /// Starts the archives waiting, as many as the limit leaves room for, and once none is
    /// waiting or extracting, is done.
    private func processQueue() {
        while !isStopping, extracting < limit,
            let index = items.firstIndex(where: { $0.status == .pending })
        {
            start(at: index)
        }
        guard extracting == 0 else {
            return
        }
        if isStopping {
            stopped?()
            stopped = nil
        } else {
            didProcessQueue()
        }
    }

    private func start(at index: Int) {
        items[index].status = .extracting
        extracting += 1

        let id = items[index].id
        let url = items[index].url
        let deleteAfterExtraction = deleteAfterExtraction
        let folderForSingleFile = folderForSingleFile
        let onProgress: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in
                self?.setProgress(fraction, of: id)
            }
        }
        tasks[id] = Task {
            let result = await extract(url, deleteAfterExtraction, folderForSingleFile, onProgress)
            tasks[id] = nil

            if let currentIndex = items.firstIndex(where: { $0.id == id }) {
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

    /// Sets how far the item `id` has got, while it extracts, and only forward: what it tells
    /// arrives in tasks of its own.
    func setProgress(_ fraction: Double, of id: ArchiveItem.ID) {
        guard let index = items.firstIndex(where: { $0.id == id }),
            items[index].status == .extracting
        else {
            return
        }
        items[index].progress = max(items[index].progress ?? 0, fraction)
    }

    /// Whether every archive is extracted: none extracts or waits, and none failed. A failure
    /// stays, for its error to be read.
    private var isDone: Bool {
        extracting == 0 && hasCompleted && !hasErrors
    }

    /// Whether the app quits once the wait after its extractions is over: "Quit app" is on,
    /// Settings, where it may be turned off, isn't open, and no update shows.
    private var shouldQuit: Bool {
        quitAfterExtraction && !isSettingsOpen && !isUpdateShown
    }

    /// Once every archive is extracted, quits the app after a wait, or empties the queue, as the
    /// window then shows what it shows empty. An archive queued meanwhile cancels the wait.
    private func didProcessQueue() {
        guard isDone else {
            return
        }

        waiting?.cancel()
        waiting = Task {
            try? await clock.sleep(for: doneDelay)
            // Cancelled, it's no longer the wait: one queued since has taken its place, or none.
            guard !Task.isCancelled else {
                return
            }
            waiting = nil
            guard isDone else {
                return
            }
            if shouldQuit {
                terminate()
            } else {
                items.removeAll()
            }
        }
    }
}
