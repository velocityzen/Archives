import Darwin
import Foundation
import Synchronization

/// Extracting in a process of its own, which can be ended whatever libarchive is doing.
///
/// libarchive can loop inside one call, where cancelling between entries and blocks can't reach
/// it: the libarchive in macOS 27.2 never finishes reading one of its own test archives. And it
/// reads the umask by setting it to 0 and back, which leaves it at 0 for anything else in the
/// process at that moment. In a process of its own, an extraction is ended by ending the
/// process, and its umask is no one else's.
///
/// The helper is an executable that calls ``serve(_:)`` with its arguments before anything
/// else: an app can be its own helper. ``extract(_:as:into:helper:stalledAfter:onEntry:)``
/// starts it, and it tells the app what it extracts as it goes, on its standard output.
public enum ExtractionProcess {
    /// The argument a helper is started with, before the archive, its format and the folder.
    public static let argument = "--archivekit-extract"

    /// What the helper tells the process that started it, a line of JSON each.
    enum Message: Codable {
        /// An entry, by its path, about to be written.
        case entry(String)
        /// Still extracting, told at most every quarter second.
        case alive
        /// Done, with the failure, or `nil` when it succeeded.
        case finished(ArchiveError?)
    }

    // MARK: - The helper

    /// Extracts as `arguments` ask, when they ask: the helper's name, ``argument``, the archive,
    /// its format's identifier and the folder to extract into. Returns the status to exit with,
    /// or `nil` when they don't ask, and the process goes on as it would.
    ///
    /// The extraction starts once the process that started this one writes a byte to its
    /// standard input, and is cancelled when that closes: before the byte, nothing's extracted.
    public static func serve(_ arguments: [String]) -> Int32? {
        guard arguments.count > 1, arguments[1] == argument else {
            return nil
        }
        guard arguments.count == 5,
            let format = ArchiveFormat.all.first(where: { $0.identifier == arguments[3] })
        else {
            return EX_USAGE
        }

        let cancellation = Cancellation()
        if readByte(STDIN_FILENO) == nil {
            cancellation.cancel()
        } else {
            Thread.detachNewThread {
                while readByte(STDIN_FILENO) != nil {}
                cancellation.cancel()
            }
        }

        let output = Output()
        let extraction = Extraction(
            source: arguments[2],
            format: format,
            destination: arguments[4],
            onEntry: { output.send(.entry($0)) },
            cancellation: cancellation,
            onProgress: { output.alive() }
        )
        switch extraction.run() {
            case .success: output.send(.finished(nil))
            case .failure(let failure): output.send(.finished(failure))
        }
        return EX_OK
    }

    private static func readByte(_ file: Int32) -> UInt8? {
        var byte: UInt8 = 0
        while true {
            let read = Darwin.read(file, &byte, 1)
            if read == 1 {
                return byte
            }
            if read < 0, errno == EINTR {
                continue
            }
            return nil
        }
    }

    /// Writes messages to standard output, `alive` no more than every quarter second.
    private final class Output: Sendable {
        private let lastAlive = Mutex(ContinuousClock.now)

        func send(_ message: Message) {
            guard var line = try? JSONEncoder().encode(message) else {
                return
            }
            line.append(UInt8(ascii: "\n"))
            line.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let wrote = write(STDOUT_FILENO, bytes.baseAddress! + offset, bytes.count - offset)
                    if wrote < 0 {
                        guard errno == EINTR else { return }
                        continue
                    }
                    offset += wrote
                }
            }
        }

        func alive() {
            let now = ContinuousClock.now
            let due = lastAlive.withLock { last in
                guard now - last >= .milliseconds(250) else { return false }
                last = now
                return true
            }
            if due {
                send(.alive)
            }
        }
    }

    // MARK: - The app

    /// Extracts `source`, a file of `format`, into `destination`, a folder that exists, in a new
    /// process running `helper`, as ``Extractor/extract(_:as:into:onEntry:)`` extracts it.
    ///
    /// `onEntry` is called with each entry's path as the helper tells it, before or while the
    /// entry is written. Cancelling the calling task asks the helper to stop, and ends it if it
    /// hasn't within half a second; so does hearing nothing from it for `stalledAfter`, with
    /// ``ArchiveError/stalled``. An extraction that's ended keeps what it wrote, and when
    /// `source` is quarantined, what it was told of gets the quarantine, but folders don't get
    /// their entries' modes and times.
    public static func extract(
        _ source: URL,
        as format: ArchiveFormat,
        into destination: URL,
        helper: URL,
        stalledAfter: Duration = .seconds(30),
        onEntry: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> Result<Void, ArchiveError> {
        let cancellation = Cancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    let run = Run(
                        source: source.path,
                        format: format,
                        destination: destination.path,
                        helper: helper.path,
                        stalledAfter: stalledAfter,
                        onEntry: onEntry,
                        cancellation: cancellation
                    )
                    continuation.resume(returning: run.run())
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// One extraction in a helper, run on one thread: it starts the helper, reads what it tells,
    /// and ends it when it's cancelled or stalls.
    private struct Run {
        let source: String
        let format: ArchiveFormat
        let destination: String
        let helper: String
        let stalledAfter: Duration
        let onEntry: @Sendable (String) -> Void
        let cancellation: Cancellation

        /// Why the helper was ended.
        private enum Ending {
            case cancelled
            case stalled
        }

        func run() -> Result<Void, ArchiveError> {
            var input: [Int32] = [-1, -1]
            var output: [Int32] = [-1, -1]
            guard pipe(&input) == 0 else {
                return .failure(.processEnded("Couldn't make a pipe: \(String(cString: strerror(errno)))"))
            }
            guard pipe(&output) == 0 else {
                let code = errno
                close(input[0])
                close(input[1])
                return .failure(.processEnded("Couldn't make a pipe: \(String(cString: strerror(code)))"))
            }

            let started = spawn(input: input[0], output: output[1])
            close(input[0])
            close(output[1])
            guard case .success(let process) = started else {
                close(input[1])
                close(output[0])
                if case .failure(let failure) = started {
                    return .failure(failure)
                }
                return .failure(.processEnded("The helper didn't start."))
            }

            var request = input[1]
            if cancellation.isCancelled {
                close(request)
                request = -1
            } else {
                var go: UInt8 = 1
                _ = write(request, &go, 1)
            }

            var entries = Set<String>()
            var finished: ArchiveError??
            var ending: Ending?
            var lastHeard = ContinuousClock.now
            var cancelledAt: ContinuousClock.Instant?
            var pending: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)

            while true {
                var readable = pollfd(fd: output[0], events: Int16(POLLIN), revents: 0)
                let ready = poll(&readable, 1, 100)
                let now = ContinuousClock.now
                if ready > 0 {
                    let count = read(output[0], &buffer, buffer.count)
                    if count == 0 || (count < 0 && errno != EINTR && errno != EAGAIN) {
                        break
                    }
                    if count > 0 {
                        lastHeard = now
                        pending += buffer.prefix(count)
                        while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                            let line = Data(pending[..<newline])
                            pending.removeSubrange(...newline)
                            switch try? JSONDecoder().decode(Message.self, from: line) {
                                case .entry(let path):
                                    entries.insert(path)
                                    onEntry(path)
                                case .finished(let failure):
                                    finished = .some(failure)
                                case .alive, nil:
                                    break
                            }
                        }
                    }
                }

                if cancellation.isCancelled, cancelledAt == nil {
                    cancelledAt = now
                    if request >= 0 {
                        close(request)
                        request = -1
                    }
                }
                if ending == nil, finished == nil {
                    if let cancelledAt, now - cancelledAt >= .milliseconds(500) {
                        ending = .cancelled
                        kill(process, SIGKILL)
                    } else if now - lastHeard >= stalledAfter {
                        ending = .stalled
                        kill(process, SIGKILL)
                    }
                }
            }
            if request >= 0 {
                close(request)
            }
            close(output[0])
            let status = wait(for: process)

            if let finished {
                // Cancelled before it said it was done: cancelled, as the task asked.
                if cancelledAt != nil {
                    return .failure(.cancelled)
                }
                if let failure = finished {
                    return .failure(failure)
                }
                return .success(())
            }

            let failure: ArchiveError =
                switch ending {
                    case .stalled: .stalled
                    case .cancelled: .cancelled
                    case nil:
                        cancellation.isCancelled ? .cancelled : .processEnded(Self.describe(status))
                }
            // Ended before it finished, it didn't quarantine what it wrote.
            if let quarantine = Quarantine.read(source), let root = Self.realPath(destination),
                case .failure(let unquarantined) = Finish.apply(
                    quarantine: quarantine, folders: [:], to: entries, under: root)
            {
                return .failure(unquarantined)
            }
            return .failure(failure)
        }

        /// Starts the helper with `input` as its standard input and `output` as its standard
        /// output, nothing else open, and an empty environment: the app's may load what it
        /// shouldn't, as a test runner's does.
        private func spawn(input: Int32, output: Int32) -> Result<pid_t, ArchiveError> {
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO)
            posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO)
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            posix_spawnattr_setflags(
                &attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
            var defaults = sigset_t()
            sigfillset(&defaults)
            posix_spawnattr_setsigdefault(&attributes, &defaults)
            var mask = sigset_t()
            sigemptyset(&mask)
            posix_spawnattr_setsigmask(&attributes, &mask)

            let arguments = [helper, ExtractionProcess.argument, source, format.identifier, destination]
            var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }
            var environment: [UnsafeMutablePointer<CChar>?] = [nil]

            var process: pid_t = 0
            let code = posix_spawn(&process, helper, &actions, &attributes, &argv, &environment)
            guard code == 0 else {
                return .failure(.processEnded("Couldn't start \(helper): \(String(cString: strerror(code)))"))
            }
            return .success(process)
        }

        private func wait(for process: pid_t) -> Int32 {
            var status: Int32 = 0
            while waitpid(process, &status, 0) < 0, errno == EINTR {}
            return status
        }

        private static func describe(_ status: Int32) -> String {
            let signal = status & 0x7f
            if signal != 0 {
                return "it was ended by signal \(signal)."
            }
            return "it exited with status \((status >> 8) & 0xff)."
        }

        private static func realPath(_ path: String) -> String? {
            guard let resolved = realpath(path, nil) else {
                return nil
            }
            defer { free(resolved) }
            return String(cString: resolved)
        }
    }
}
