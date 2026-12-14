import Darwin
import Foundation
import HegelTesting
import Synchronization
import Testing

@testable import ArchiveKit

/// What happens to a watch on a helper: time passes, then the helper says something, the
/// extraction is cancelled, or neither.
enum WatchStep: Sendable, CustomStringConvertible {
    case heard
    case cancel
    case wait

    var description: String {
        switch self {
            case .heard: "heard"
            case .cancel: "cancel"
            case .wait: "wait"
        }
    }
}

@Suite(.hegel)
struct WatchProperties {
    /// How long a helper may be silent: none, around the grace a cancelled one has, the app's
    /// 30 seconds, or any time up to a minute.
    static let stalledAfter: Gen<Duration> = .oneOf(
        .element(of: [
            .zero, .nanoseconds(1), Watch.grace - .nanoseconds(1), Watch.grace, Watch.grace + .nanoseconds(1),
            .seconds(30),
        ]),
        Gen.int(in: 0...60_000_000_000).map { .nanoseconds($0) }
    )

    /// Time that passes before a step: none, a nanosecond, and a nanosecond either side of the
    /// grace and of `stalledAfter`, or any up to a minute.
    static func wait(_ stalledAfter: Duration) -> Gen<Duration> {
        .oneOf(
            .element(
                of: [
                    .zero, .nanoseconds(1), Watch.grace - .nanoseconds(1), Watch.grace, stalledAfter - .nanoseconds(1),
                    stalledAfter, stalledAfter + .nanoseconds(1),
                ]
                .filter { $0 >= .zero }),
            Gen.int(in: 0...60_000_000_000).map { .nanoseconds($0) }
        )
    }

    /// Whatever the helper says and whenever the extraction is cancelled, the watch ends the
    /// helper as its times say, at each moment: cancelled once half a second has passed since
    /// it was first cancelled, stalled before that once it has heard nothing for
    /// `stalledAfter` since the helper started or last said something, and not before either.
    @Test
    func endsTheHelperWhenItsTimesSay() throws {
        try property { tc in
            let stalledAfter = try #draw(Self.stalledAfter, from: tc)
            let steps = try #draw(
                .array(
                    of: zip(Self.wait(stalledAfter), Gen<WatchStep>.element(of: [.heard, .cancel, .wait])),
                    count: 1...12),
                from: tc)

            var watch = Watch(stalledAfter: stalledAfter, from: ManualClock.Instant(offset: .zero))
            var now = Duration.zero
            var lastHeard = Duration.zero
            var cancelled: Duration?
            for (wait, step) in steps {
                now += wait
                switch step {
                    case .heard:
                        watch.heard(at: ManualClock.Instant(offset: now))
                        lastHeard = now
                    case .cancel:
                        watch.cancel(at: ManualClock.Instant(offset: now))
                        cancelled = cancelled ?? now
                    case .wait:
                        break
                }

                let expected: ExtractionProcess.Ending? =
                    if let cancelled, now - cancelled >= Watch.grace {
                        .cancelled
                    } else if now - lastHeard >= stalledAfter {
                        .stalled
                    } else {
                        nil
                    }
                switch expected {
                    case .cancelled: try tc.event("cancelled")
                    case .stalled: try tc.event(cancelled == nil ? "stalled" : "stalled while it may still stop")
                    case nil: break
                }
                #expect(watch.ending(at: ManualClock.Instant(offset: now)) == expected, "at \(now)")
            }
        }
    }
}

@Suite(.hegel)
struct FractionProperties {
    /// A count of bytes: none, one, the most an Int64 holds, negative ones a file never has,
    /// or any.
    static let count: Gen<Int64> = .oneOf(
        .element(of: [0, 1, -1, .max, .max - 1, .min]),
        .integer(in: 0...(1 << 40)),
        .integer()
    )

    /// How much of a file of `size` bytes `read` of them are is their share of it, kept from 0
    /// to 1: all of it once as many as its size are read, none before any is, and none of a
    /// file with no size. Reading more never makes it less.
    @Test
    func tellsTheShareRead() throws {
        try property { tc in
            let size = try #draw(Self.count, from: tc)
            let read = try #draw(Self.count, from: tc)
            let more = try #draw(Self.count.map { $0.magnitude }, from: tc)

            let fraction = Extractor.fraction(read, of: size)

            #expect((0...1).contains(fraction))
            if size <= 0 {
                try tc.event("no size")
                #expect(fraction == 0)
            } else if read >= size {
                try tc.event("read all")
                #expect(fraction == 1)
            } else if read <= 0 {
                #expect(fraction == 0)
            } else {
                try tc.event("read some")
                #expect(fraction == Double(read) / Double(size))
            }
            let (later, overflow) = read.addingReportingOverflow(Int64(clamping: more))
            if !overflow {
                #expect(Extractor.fraction(later, of: size) >= fraction)
            }
        }
    }
}

@Suite(.hegel)
struct ServeProperties {
    static let identifiers = ArchiveFormat.all.map(\.identifier)

    /// An argument a helper may be started with: the request's, near misses of it, formats'
    /// identifiers and near misses of them, names, and the sandbox's archive, destination and a
    /// path with nothing at it, which `{ARCHIVE}`, `{DEST}` and `{MISSING}` stand for.
    static let token: Gen<String> = .oneOf(
        .element(of: ["helper", ExtractionProcess.argument, "{ARCHIVE}", "{DEST}", "{MISSING}"]),
        .element(of: identifiers),
        .element(of: [
            "", "TAR", "tar.gz ", "gzip", "-", "--archivekit-extract=", ExtractionProcess.argument.uppercased(),
            ExtractionProcess.argument + " ",
        ]),
        Names.any
    )

    /// Any arguments, or a request's five, each likely as a request has them, and sometimes one
    /// dropped or put in.
    static func arguments(_ tc: TestCase) throws -> [String] {
        guard try tc.draw(.bool(probability: 0.8), named: "shaped") else {
            return try tc.draw(.array(of: token, count: 0...7), named: "arguments")
        }
        var arguments = [
            try tc.draw(token, named: "helper"),
            try tc.draw(.bool(probability: 0.8), named: "asks")
                ? ExtractionProcess.argument : try tc.draw(token, named: "request"),
            try tc.draw(.bool(probability: 0.8), named: "the archive")
                ? "{ARCHIVE}" : try tc.draw(token, named: "archive"),
            try tc.draw(.bool(probability: 0.8), named: "known")
                ? try tc.draw(.element(of: identifiers), named: "format") : try tc.draw(token, named: "format"),
            try tc.draw(.bool(probability: 0.8), named: "the destination")
                ? "{DEST}" : try tc.draw(token, named: "destination"),
        ]
        if try tc.draw(.bool(probability: 0.4), named: "changed") {
            if try tc.draw(.bool(), named: "drop") {
                arguments.remove(at: try tc.draw(.int(in: 0...4), named: "dropped"))
            } else {
                arguments.insert(try tc.draw(token, named: "inserted"), at: try tc.draw(.int(in: 0...5), named: "at"))
            }
        }
        return arguments
    }

    /// A helper serves only arguments whose second is ``ExtractionProcess/argument``: it
    /// returns `nil` for others, and EX_USAGE for a request that isn't followed by exactly an
    /// archive, a format's identifier and a folder. A request it serves whose input closes
    /// before its first byte extracts nothing: it tells no entry, and says it finished with the
    /// first failure on its way, the cancel when there's no other.
    @Test
    func servesOnlyWhatItsArgumentsAsk() throws {
        try property { tc in
            let drawn = try Self.arguments(tc)
            let sandbox = Sandbox()
            let archive = sandbox.file("archive.tar")
            try ArchiveWriter.write([Entry(path: "a", kind: .file(Array("a".utf8)))], format: .pax, to: archive)
            let arguments = drawn.map {
                $0.replacingOccurrences(of: "{ARCHIVE}", with: archive.path)
                    .replacingOccurrences(of: "{DEST}", with: sandbox.destination.path)
                    .replacingOccurrences(of: "{MISSING}", with: sandbox.file("missing").path)
            }

            let asks = arguments.count > 1 && arguments[1] == ExtractionProcess.argument
            let wellFormed = asks && arguments.count == 5 && Self.identifiers.contains(arguments[3])
            guard wellFormed else {
                try tc.event(asks ? "a request it refuses" : "no request")
                // It returns before it reads its input or writes its output.
                let status = ExtractionProcess.serve(arguments, input: -1, output: -1, clock: ContinuousClock())
                #expect(status == (asks ? EX_USAGE : nil))
                return
            }
            try tc.event("a request it serves")

            var output: [Int32] = [-1, -1]
            try #require(ExtractionProcess.makePipe(&output) == 0)
            let reading = FileHandle(fileDescriptor: output[0], closeOnDealloc: true)
            // An input that's closed: its read fails, as one that's closed does.
            let status = ExtractionProcess.serve(arguments, input: -1, output: output[1], clock: ContinuousClock())
            close(output[1])
            var messages: [ExtractionProcess.Message?] = []
            var reader = ExtractionProcess.Reader()
            reader.read(Array(reading.readDataToEndOfFile())[...]) { messages.append($0) }

            // What it fails with, in the order it checks: the folder, then the archive, which
            // is the tar or nothing it can read, then that it's compressed, as a .gz or .bz2 has
            // to be, and then the cancel, before its first entry.
            var isFolder: ObjCBool = false
            let expected =
                if !FileManager.default.fileExists(atPath: arguments[4], isDirectory: &isFolder) || !isFolder.boolValue
                {
                    "noDestination"
                } else if arguments[2] != archive.path {
                    "unreadable"
                } else if ArchiveFormat.all.first(where: { $0.identifier == arguments[3] })?.layout == .compressedFile {
                    "notCompressed"
                } else {
                    "cancelled"
                }
            try tc.event("it fails as \(expected)")
            #expect(status == EX_OK)
            #expect(messages.count == 1, "\(messages)")
            if case .finished(let failure)? = messages.last {
                #expect(failure?.kind == expected, "\(failure.map { "\($0)" } ?? "succeeded")")
            } else {
                Issue.record("It didn't say it finished: \(messages)")
            }
            #expect(Disk.items(under: sandbox.destination).isEmpty)
        }
    }
}

/// Paths an extraction tells, in the order it tells them.
final class Told: Sendable {
    private let paths = Mutex<[String]>([])

    func append(_ path: String) {
        paths.withLock { $0.append(path) }
    }

    var all: [String] {
        paths.withLock { $0 }
    }
}

extension ArchiveError {
    /// The failure with `path` in its text written as `placeholder`: libarchive's messages name
    /// the full paths it writes, and two extractions into two folders name each its own.
    func replacing(_ path: String, with placeholder: String) -> ArchiveError {
        func replaced(_ text: String) -> String {
            text.replacingOccurrences(of: path, with: placeholder)
        }
        return switch self {
            case .unsupportedLibrary(let version): .unsupportedLibrary(version: replaced(version))
            case .noDestination(let folder): .noDestination(replaced(folder))
            case .unreadable(let message): .unreadable(replaced(message))
            case .unsafePath(let unsafe): .unsafePath(replaced(unsafe))
            case .unwritable(let item, let message): .unwritable(path: replaced(item), message: replaced(message))
            case .unquarantined(let item, let code): .unquarantined(path: replaced(item), errno: code)
            case .processEnded(let reason): .processEnded(replaced(reason))
            case .notCompressed, .encrypted, .cancelled, .stalled: self
        }
    }
}

@Suite(.hegel, .propertyTimeLimit)
struct HelperProperties {
    /// An archive of any format, whole or damaged, quarantined or not, extracts in a helper as
    /// it does in this process: the same result, the same entries told in the same order, and
    /// the same items, with the same modes, link counts and quarantine. What the helper tells
    /// the app is what extracting did. Each extracts into a folder of its own, whose paths are
    /// as long, so a path past PATH_MAX in one is past it in the other.
    @Test
    func extractsInAHelperAsInThisProcess() async throws {
        try await property { tc in
            let seed = try #draw(Seed.any, from: tc)
            let mutations = try #draw(.array(of: Mutation.any, count: 0...4), from: tc)
            let quarantined = try #draw(.bool(), from: tc)

            let sandbox = Sandbox()
            var (bytes, format) = try seed.make(in: sandbox)
            for mutation in mutations {
                mutation.apply(to: &bytes)
            }
            let archive = sandbox.file("archive.\(format.fileExtensions[0])")
            FileManager.default.createFile(atPath: archive.path, contents: Data(bytes))
            if quarantined {
                Disk.setQuarantine(QuarantineTests.value, on: archive)
            }
            let here = sandbox.destination.deletingLastPathComponent().appendingPathComponent("destinatio2")
            try FileManager.default.createDirectory(at: here, withIntermediateDirectories: false)
            let there = sandbox.destination
            #expect(here.path.utf8.count == there.path.utf8.count)

            let toldThere = Told()
            // Quiet for 5 seconds, a helper libarchive loops in has stalled: the extraction in
            // this process would loop as long, and isn't run.
            let inHelper = await ExtractionProcess.extract(
                archive, as: format, into: there, helper: TestExtractor.helper, stalledAfter: .seconds(5),
                onEntry: { toldThere.append($0) })
            if inHelper.failure == .stalled {
                try tc.event("stalled")
                return
            }
            let toldHere = Told()
            let inProcess = await Extractor.extract(archive, as: format, into: here, onEntry: { toldHere.append($0) })

            switch inProcess {
                case .success: try tc.event("extracted")
                case .failure(let failure): try tc.event("failed: \(failure.kind)")
            }
            #expect(
                inHelper.failure?.replacing(there.path, with: "{DEST}")
                    == inProcess.failure?.replacing(here.path, with: "{DEST}"))
            #expect(toldThere.all == toldHere.all)
            #expect(Disk.items(under: there) == Disk.items(under: here))
            let attributes = Disk.attributes(under: there)
            let attributesHere = Disk.attributes(under: here)
            for path in Set(attributes.keys).union(attributesHere.keys) {
                #expect(
                    attributes[path].map { [$0.mode, $0.links] } == attributesHere[path].map { [$0.mode, $0.links] },
                    "\(path.debugDescription)")
                #expect(attributes[path]?.quarantine == attributesHere[path]?.quarantine, "\(path.debugDescription)")
            }
            #expect(Disk.quarantine(there) == Disk.quarantine(here))
        }
    }
}

extension ArchiveError {
    /// The failure's case, without what it carries, for the events a property records.
    var kind: String {
        switch self {
            case .unsupportedLibrary: "unsupportedLibrary"
            case .noDestination: "noDestination"
            case .unreadable: "unreadable"
            case .notCompressed: "notCompressed"
            case .encrypted: "encrypted"
            case .unsafePath: "unsafePath"
            case .unwritable: "unwritable"
            case .unquarantined: "unquarantined"
            case .cancelled: "cancelled"
            case .stalled: "stalled"
            case .processEnded: "processEnded"
        }
    }
}

@Suite(.hegel, .propertyTimeLimit)
struct EndedHelperProperties {
    /// A path a helper tells, of an entry it's about to write: one under the destination, or,
    /// as a helper that has gone wrong could tell, one that climbs out of it by `..`, as far as
    /// the sandbox.
    static let told: Gen<String> = .oneOf(
        .element(of: [
            "a", "a/b", ".", "/a", "..", "../x", "a/../..", "../../level4", "../../../../..",
            "../../../../../outside", "../../../../../outside/canary",
        ]),
        Names.any
    )

    /// Once a helper ends before it finishes, the app quarantines what it told of under the
    /// destination, as it would have been written there, with the folders it's in and the
    /// destination, and nothing outside it, whatever the helper told.
    @Test
    func quarantinesOnlyUnderTheDestination() async throws {
        try await property { tc in
            let paths = try #draw(.array(of: Self.told, count: 1...5), from: tc)

            let sandbox = Sandbox()
            let archive = sandbox.file("a.zip")
            try ArchiveWriter.write([Entry(path: "a", kind: .file(Array("a".utf8)))], format: .zip, to: archive)
            Disk.setQuarantine(QuarantineTests.value, on: archive)

            let run = try ScriptedExtraction(of: archive, in: sandbox)
            var told = run.told.makeAsyncIterator()
            for path in paths {
                try run.say(.entry(path))
            }
            // Then a message the app always hears: once it has, it has read the paths, and the
            // helper has opened the FIFO. Closed before, the FIFO would leave cat waiting for a
            // writer.
            try run.say(.alive(read: 0))
            var heard: [String] = []
            while let message = await told.next(), message != .progress(0) {
                if case .entry(let path) = message {
                    heard.append(path)
                }
            }
            #expect(heard == paths.filter(MutationProperties.staysUnder))
            // What it told of under the destination, made as libarchive would have made it: each
            // path that stays under it, with the folders it's in. One that can't be made, as
            // where a file is in the way of a folder, isn't.
            let under = paths.filter(MutationProperties.staysUnder)
            for path in under {
                let url = sandbox.destination.appendingPathComponent(path)
                try? FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            try run.end()
            let result = await run.ended

            try tc.event("failed: \(result.failure?.kind ?? "no")")
            if !under.isEmpty { try tc.event("told of a path under the destination") }
            let unquarantined = Disk.attributes(under: sandbox.destination).filter { $0.value.quarantine == nil }
            #expect(unquarantined.keys.sorted().isEmpty)
            if !under.isEmpty {
                #expect(Disk.quarantine(sandbox.destination) != nil)
            }
            let destination = Array(sandbox.destination.path.utf8.dropFirst(sandbox.root.path.utf8.count + 1))
            let outside = Disk.attributes(under: sandbox.root).filter { path, attributes in
                let bytes = Array(path.utf8)
                return attributes.quarantine != nil && path != "a.zip" && bytes != destination
                    && !bytes.starts(with: destination + [UInt8(ascii: "/")])
            }
            #expect(outside.keys.sorted().isEmpty)
            #expect(Disk.quarantine(sandbox.root) == nil)
        }
    }
}
