import Foundation
import Testing

@testable import ArchiveKit

/// An extraction in a helper that says what the test writes, when the test writes it, timed by
/// a clock that moves only when the test moves it.
///
/// The helper is `cat` of a FIFO the test holds open both to read and to write. So it says
/// nothing the test doesn't, ends once the test closes the FIFO, and doesn't stop when asked to,
/// as cat doesn't read its standard input. The test can write to the FIFO after the helper has
/// been ended: the test reads it too, so the write doesn't fail.
final class ScriptedExtraction: Sendable {
    /// What the helper told the app: an entry, or how much of the archive it has read.
    enum Told: Equatable, Sendable {
        case entry(String)
        case progress(Double)
    }

    let clock: ManualClock
    /// What the app is told, as it's told, until the extraction ends.
    let told: AsyncStream<Told>
    let result: Task<Result<Void, ArchiveError>, Never>
    private let script: FileHandle

    init(of archive: URL, in sandbox: Sandbox) throws {
        let fifo = sandbox.file("script-\(UUID().uuidString)")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        let descriptor = open(fifo.path, O_RDWR | O_CLOEXEC)
        try #require(descriptor >= 0)
        script = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)

        let helper = sandbox.file("helper-\(UUID().uuidString)")
        try "#!/bin/sh\nexec /bin/cat '\(fifo.path)'\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)

        let clock = ManualClock()
        let (told, telling) = AsyncStream<Told>.makeStream()
        let destination = sandbox.destination
        self.clock = clock
        self.told = told
        result = Task {
            let result = await ExtractionProcess.extract(
                archive, as: .zip, into: destination, helper: helper, clock: clock,
                onEntry: { telling.yield(.entry($0)) }, onProgress: { telling.yield(.progress($0)) })
            clock.finish()
            telling.finish()
            return result
        }
    }

    /// The extraction's result, once it has ended. Cancelled, as a test past its time limit is,
    /// it ends the helper rather than wait for good.
    var ended: Result<Void, ArchiveError> {
        get async {
            await withTaskCancellationHandler {
                await result.value
            } onCancel: {
                try? script.close()
            }
        }
    }

    /// Has the helper say `messages`.
    func say(_ messages: ExtractionProcess.Message...) throws {
        try script.write(contentsOf: Data(messages.flatMap(\.encoded)))
    }

    /// Ends the helper, as cat ends once no one writes the FIFO.
    func end() throws {
        try script.close()
    }

    /// Returns once the extraction has gone round the loop that watches its helper once more,
    /// deciding at the clock's time whether to end it, or once it has ended. The extraction has
    /// to be in that loop, which it is once the app has been told something.
    func decided() async {
        await clock.reads(2)
    }

    /// Moves the clock on by `duration`, and returns once the extraction has decided at the new
    /// time.
    func advance(by duration: Duration) async {
        clock.advance(by: duration)
        await decided()
    }

    /// Cancels the extraction, and returns once it has seen it's cancelled.
    func cancel() async {
        result.cancel()
        await decided()
    }
}
