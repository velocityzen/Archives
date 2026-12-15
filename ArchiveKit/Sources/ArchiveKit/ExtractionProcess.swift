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
/// else: an app can be its own helper.
/// ``extract(_:as:into:helper:stalledAfter:onEntry:onProgress:)`` starts it, and it tells the
/// app what it extracts as it goes, on its standard output.
public enum ExtractionProcess {
    /// The argument a helper is started with, before the archive, its format and the folder.
    public static let argument = "--archivekit-extract"

    /// What the helper tells the process that started it: a byte for what it is, then what it
    /// carries, and a NUL. A path has no NUL in it, and JSON has none outside a string, where
    /// it's escaped.
    enum Message: Equatable {
        /// An entry, by its path, about to be written: "e" and the path's UTF-8.
        case entry(String)
        /// Still extracting, told at most every quarter second: "a", and while the archive's
        /// file is read, how many bytes of it have been, in decimal.
        case alive(read: Int64?)
        /// Done, with the failure, or `nil` when it succeeded: "f", or "x" and the failure as
        /// JSON.
        case finished(ArchiveError?)

        static let end: UInt8 = 0

        /// The message's bytes, its NUL too.
        var encoded: [UInt8] {
            switch self {
                case .entry(let path): [UInt8(ascii: "e")] + Array(path.utf8) + [Self.end]
                case .alive(let read):
                    [UInt8(ascii: "a")] + Array((read.map(String.init) ?? "").utf8) + [Self.end]
                case .finished(nil): [UInt8(ascii: "f"), Self.end]
                case .finished(let failure?):
                    [UInt8(ascii: "x")] + ((try? JSONEncoder().encode(failure)).map(Array.init) ?? []) + [Self.end]
            }
        }

        /// The message in `bytes`, without its NUL, or `nil` when it's none.
        static func decode(_ bytes: ArraySlice<UInt8>) -> Message? {
            guard let kind = bytes.first else {
                return nil
            }
            let carried = bytes.dropFirst()
            switch kind {
                case UInt8(ascii: "e"): return .entry(String(decoding: carried, as: UTF8.self))
                case UInt8(ascii: "a"):
                    guard !carried.isEmpty else {
                        return .alive(read: nil)
                    }
                    return Int64(String(decoding: carried, as: UTF8.self)).map { .alive(read: $0) }
                case UInt8(ascii: "f"): return carried.isEmpty ? .finished(nil) : nil
                case UInt8(ascii: "x"):
                    return (try? JSONDecoder().decode(ArchiveError.self, from: Data(carried))).map { .finished($0) }
                default: return nil
            }
        }
    }

    /// Messages as the app reads them from the helper, in pieces of any size, as reads of a
    /// pipe return them.
    struct Reader {
        /// What's been read and not yet decoded: the start of a message that ends in a read
        /// after.
        private(set) var pending: [UInt8] = []

        /// Takes `bytes`, as a read returned them, and calls `each` with every message they
        /// end, in order: `nil` for one that's none.
        mutating func read(_ bytes: ArraySlice<UInt8>, _ each: (Message?) -> Void) {
            pending.append(contentsOf: bytes)
            var start = pending.startIndex
            while let end = pending[start...].firstIndex(of: Message.end) {
                each(Message.decode(pending[start..<end]))
                start = end + 1
            }
            // Once a read, so what's left moves once, however many messages came.
            pending.removeFirst(start)
        }
    }

    // MARK: - The helper

    /// Extracts as `arguments` ask, when they ask: the helper's name, ``argument``, the archive,
    /// its format's identifier and the folder to extract into. Returns the status to exit with,
    /// or `nil` when they don't ask, and the process goes on as it would.
    ///
    /// The extraction starts once the process that started this one writes a byte to its
    /// standard input, and is cancelled when that closes: before the byte, nothing's extracted.
    /// It's cancelled too when what it tells can't be written, as no one reads it: that process
    /// has gone, as a quit or a crash takes it. Either way it's finished as a cancelled one is,
    /// rather than ended by SIGPIPE.
    public static func serve(_ arguments: [String]) -> Int32? {
        serve(arguments, input: STDIN_FILENO, output: STDOUT_FILENO, clock: ContinuousClock())
    }

    /// Serves as ``serve(_:)`` does, reading `input` in place of standard input and writing
    /// `output` in place of standard output, and saying it's alive by `clock`: tests move it.
    static func serve<C: Clock<Duration>>(_ arguments: [String], input: Int32, output file: Int32, clock: C)
        -> Int32?
    {
        guard arguments.count > 1, arguments[1] == argument else {
            return nil
        }
        guard arguments.count == 5,
            let format = ArchiveFormat.all.first(where: { $0.identifier == arguments[3] })
        else {
            return EX_USAGE
        }
        _ = fcntl(file, F_SETNOSIGPIPE, 1)

        let cancellation = Cancellation()
        if readByte(input) == nil {
            cancellation.cancel()
        } else {
            Thread.detachNewThread {
                while readByte(input) != nil {}
                cancellation.cancel()
            }
        }

        let output = Output(file: file, clock: clock, cancellation: cancellation)
        let extraction = Extraction(
            source: arguments[2],
            format: format,
            destination: arguments[4],
            onEntry: { output.send(entry: $0) },
            cancellation: cancellation,
            onProgress: { output.alive(read: $0) },
            onFinishing: { output.alive(read: nil) }
        )
        switch extraction.run() {
            case .success: output.send(.finished(nil))
            case .failure(let failure): output.send(.finished(failure))
        }
        return EX_OK
    }

    /// Makes a pipe, as `pipe` does, whose ends are closed in any process the app starts: one
    /// holding the write end of the helper's output would keep the app from hearing it end, and
    /// one holding the write end of its input, from telling it to stop. The helper still gets the
    /// two it's given, as the spawn's dup2 makes them anew, without the flag. Darwin has no
    /// `pipe2`, so a process started by another thread between the two calls can still get them.
    static func makePipe(_ ends: inout [Int32]) -> Int32 {
        guard pipe(&ends) == 0 else {
            return -1
        }
        for end in ends {
            _ = fcntl(end, F_SETFD, FD_CLOEXEC)
        }
        return 0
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

    /// Writes messages to `file`, `alive` no more than every quarter second by `clock`.
    ///
    /// Each entry is written as it comes, before the entry is: when the helper is ended, the app
    /// quarantines what it was told of, which has to be everything written. A message that
    /// can't be written cancels the extraction: no one's left to read it.
    private final class Output<C: Clock<Duration>>: Sendable {
        private let file: Int32
        private let clock: C
        private let lastAlive: Mutex<C.Instant>
        private let cancellation: Cancellation

        init(file: Int32, clock: C, cancellation: Cancellation) {
            self.file = file
            self.clock = clock
            self.lastAlive = Mutex(clock.now)
            self.cancellation = cancellation
        }

        func send(_ message: Message) {
            write(message.encoded[...])
        }

        /// Writes an entry's message from the path's own bytes, without making an array of them.
        func send(entry path: String) {
            var path = path
            path.withUTF8 { bytes in
                withUnsafeTemporaryAllocation(of: UInt8.self, capacity: bytes.count + 2) { message in
                    message[0] = UInt8(ascii: "e")
                    _ = UnsafeMutableBufferPointer(rebasing: message[1...]).initialize(from: bytes)
                    message[bytes.count + 1] = Message.end
                    write(UnsafeRawBufferPointer(message))
                }
            }
        }

        private func write(_ bytes: ArraySlice<UInt8>) {
            bytes.withUnsafeBytes { write($0) }
        }

        private func write(_ bytes: UnsafeRawBufferPointer) {
            var offset = 0
            while offset < bytes.count {
                let wrote = Darwin.write(file, bytes.baseAddress! + offset, bytes.count - offset)
                if wrote < 0 {
                    guard errno == EINTR else {
                        cancellation.cancel()
                        return
                    }
                    continue
                }
                offset += wrote
            }
        }

        /// Says it's alive, and how much of the archive has been `read`, if it's due.
        func alive(read: Int64?) {
            let now = clock.now
            let due = lastAlive.withLock { last in
                guard last.duration(to: now) >= .milliseconds(250) else { return false }
                last = now
                return true
            }
            if due {
                send(.alive(read: read))
            }
        }
    }

    // MARK: - The app

    /// Why the app ended its helper.
    enum Ending: Equatable {
        case cancelled
        case stalled
    }

    /// When the app ends its helper, from what it has heard and when: half a second after the
    /// extraction is cancelled, as a helper that's asked to stop may not, or once it has heard
    /// nothing from the helper for `stalledAfter`. It reads no clock: the loop that watches the
    /// helper reads one once each time round, and tells it the time it read.
    struct Watch<Instant: InstantProtocol> where Instant.Duration == Duration {
        /// How long a helper that's been asked to stop has to stop, before it's ended.
        static var grace: Duration { .milliseconds(500) }

        let stalledAfter: Duration
        private var lastHeard: Instant
        private(set) var cancelled: Instant?

        /// A watch on a helper started at `start`, which hasn't said anything yet.
        init(stalledAfter: Duration, from start: Instant) {
            self.stalledAfter = stalledAfter
            self.lastHeard = start
        }

        /// The helper told something at `now`.
        mutating func heard(at now: Instant) {
            lastHeard = now
        }

        /// The extraction was cancelled at `now`, or before, if it was already.
        mutating func cancel(at now: Instant) {
            if cancelled == nil {
                cancelled = now
            }
        }

        /// Why the helper is ended at `now`, or `nil` while it isn't: cancelled, once that's
        /// due, whether or not it has stalled too.
        func ending(at now: Instant) -> Ending? {
            if let cancelled, cancelled.duration(to: now) >= Self.grace {
                return .cancelled
            }
            if lastHeard.duration(to: now) >= stalledAfter {
                return .stalled
            }
            return nil
        }
    }

    /// Extracts `source`, a file of `format`, into `destination`, a folder that exists, in a new
    /// process running `helper`, as ``Extractor/extract(_:as:into:onEntry:onProgress:)``
    /// extracts it.
    ///
    /// `onEntry` is called with each entry's path as the helper tells it, before or while the
    /// entry is written, and `onProgress` with how much of `source` it has read, from 0 to 1, as
    /// it says it's alive, at most every quarter second. Cancelling the calling task asks the
    /// helper to stop, and ends it if it hasn't within half a second; so does hearing nothing
    /// from it for `stalledAfter`, with ``ArchiveError/stalled``. A helper that has said it's
    /// finished and doesn't end is ended the same way, and the extraction is what it said, or
    /// cancelled. So is one that closes its output and goes on running. An extraction that's
    /// ended keeps what it wrote, and when `source` is quarantined, what it was told of gets the
    /// quarantine, but folders don't get their entries' modes and times. Only a path EntryPath
    /// makes is told and quarantined: a helper gone wrong can tell any, such as "..", which would
    /// name a folder outside the destination.
    public static func extract(
        _ source: URL,
        as format: ArchiveFormat,
        into destination: URL,
        helper: URL,
        stalledAfter: Duration = .seconds(30),
        onEntry: @escaping @Sendable (String) -> Void = { _ in },
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> Result<Void, ArchiveError> {
        await extract(
            source, as: format, into: destination, helper: helper, stalledAfter: stalledAfter,
            clock: ContinuousClock(), onEntry: onEntry, onProgress: onProgress)
    }

    /// Extracts as ``extract(_:as:into:helper:stalledAfter:onEntry:onProgress:)`` does, timing
    /// the helper by `clock`: tests move it.
    static func extract<C: Clock<Duration>>(
        _ source: URL,
        as format: ArchiveFormat,
        into destination: URL,
        helper: URL,
        stalledAfter: Duration = .seconds(30),
        clock: C,
        onEntry: @escaping @Sendable (String) -> Void = { _ in },
        onProgress: (@Sendable (Double) -> Void)? = nil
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
                        clock: clock,
                        onEntry: onEntry,
                        onProgress: onProgress,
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
    private struct Run<C: Clock<Duration>> {
        let source: String
        let format: ArchiveFormat
        let destination: String
        let helper: String
        let stalledAfter: Duration
        let clock: C
        let onEntry: @Sendable (String) -> Void
        let onProgress: (@Sendable (Double) -> Void)?
        let cancellation: Cancellation

        func run() -> Result<Void, ArchiveError> {
            var input: [Int32] = [-1, -1]
            var output: [Int32] = [-1, -1]
            guard ExtractionProcess.makePipe(&input) == 0 else {
                return .failure(.processEnded("Couldn't make a pipe: \(String(cString: strerror(errno)))"))
            }
            guard ExtractionProcess.makePipe(&output) == 0 else {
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
            // A helper that has already ended fails the write, rather than ending the app by
            // SIGPIPE.
            _ = fcntl(request, F_SETNOSIGPIPE, 1)
            if cancellation.isCancelled {
                close(request)
                request = -1
            } else {
                var go: UInt8 = 1
                _ = write(request, &go, 1)
            }

            let size = Extractor.size(of: source)
            var entries = Set<String>()
            var finished: ArchiveError??
            var ending: Ending?
            var watch = Watch(stalledAfter: stalledAfter, from: clock.now)
            // How the helper ended, once it has, which the pipe ending may not tell: a process it
            // started can hold it open.
            var exited: Int32?
            var reader = Reader()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            // Whether its output is still open: a helper can close it and go on running, and
            // then only the watch ends it.
            var reading = true
            // How long to wait for it to end once its output is closed, in milliseconds: none at
            // first, as one that closes it as it exits is about to end, then longer.
            var pause: Int32 = 0

            while true {
                let ready: Int32
                if reading {
                    var readable = pollfd(fd: output[0], events: Int16(POLLIN), revents: 0)
                    // Once it has ended, only what it wrote before is left to read.
                    ready = poll(&readable, 1, exited == nil ? 100 : 0)
                } else if exited != nil {
                    break
                } else {
                    ready = poll(nil, 0, pause)
                    pause = pause == 0 ? 1 : min(2 * pause, 100)
                }
                // Once each time round, before it's decided whether to end the helper.
                let now = clock.now
                if ready > 0 {
                    let count = read(output[0], &buffer, buffer.count)
                    if count == 0 || (count < 0 && errno != EINTR && errno != EAGAIN) {
                        // All it wrote is read. One still running is watched until it ends.
                        guard exited == nil else {
                            break
                        }
                        reading = false
                    }
                    if count > 0 {
                        watch.heard(at: now)
                        reader.read(buffer[..<count]) { message in
                            switch message {
                                case .entry(let path):
                                    // Only a helper gone wrong tells a path EntryPath doesn't
                                    // make, such as "..": Finish would quarantine what it names
                                    // outside the destination. It's left out.
                                    guard EntryPath.isRelative(path) else {
                                        break
                                    }
                                    entries.insert(path)
                                    onEntry(path)
                                case .alive(let read?):
                                    onProgress?(Extractor.fraction(read, of: size))
                                case .finished(let failure):
                                    finished = .some(failure)
                                case .alive(nil), nil:
                                    break
                            }
                        }
                    }
                }

                if ready == 0 {
                    if exited != nil {
                        break
                    }
                    var status: Int32 = 0
                    if waitpid(process, &status, WNOHANG) == process {
                        // What it wrote after the poll is read before the loop ends.
                        exited = status
                        continue
                    }
                }

                if cancellation.isCancelled, watch.cancelled == nil {
                    watch.cancel(at: now)
                    if request >= 0 {
                        close(request)
                        request = -1
                    }
                }
                // Even once it has said it's finished, as it may not end then; never once it has
                // ended, as its pid may be another process's by then.
                if ending == nil, exited == nil, let end = watch.ending(at: now) {
                    ending = end
                    kill(process, SIGKILL)
                }
            }
            if request >= 0 {
                close(request)
            }
            close(output[0])
            let status = exited ?? wait(for: process)

            if let finished {
                // Cancelled before it said it was done: cancelled, as the task asked.
                if watch.cancelled != nil {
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
        /// shouldn't, as a test runner's does. It's started under the umask lock, so it gets
        /// the process's umask, not the 0 that an extraction in this process sets for a moment.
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
            let code = LibArchive.holdingTheUmask {
                posix_spawn(&process, helper, &actions, &attributes, &argv, &environment)
            }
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
