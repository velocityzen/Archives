import ArchiveKit
import Benchmark
import Foundation

/// Metrics recorded by every ArchiveKit benchmark, per extraction: time, split between this
/// process's own code and the kernel's, instructions, system calls, and heap and ARC traffic.
/// Not peak memory: it's the process's, and takes in writing the archive the first time.
///
/// An extraction is mostly system calls, so `syscalls` and `cpuSystem` say where its time goes
/// as much as `cpuUser` does. Every count is this process's: an extraction in a helper is counted
/// only for what the app does to run it, and its time is its whole wall clock.
public let extractionMetrics: [BenchmarkMetric] = [
    .wallClock,
    .cpuUser,
    .cpuSystem,
    .instructions,
    .syscalls,
    .mallocCountTotal,
    .mallocBytesCount,
    .memoryLeakedBytes,
    .objectAllocCount,
    .retainCount,
    .releaseCount,
]

/// The metrics `baseline check` fails on. Allocation, ARC and system call counts barely move
/// between runs of the same extraction, while times swing with the machine's load and its disk,
/// so times are reported but never fail a check.
public let checkedMetrics: [BenchmarkMetric] = [
    .mallocCountTotal,
    .objectAllocCount,
    .retainCount,
    .releaseCount,
    .syscalls,
]

/// How far, in percent, a checked count's median may move before `baseline check` reports it.
///
/// Two runs of the same extraction allocate, retain and release exactly as often. An extraction
/// pays these for each entry it writes, so a cost added to every entry moves its counts by more
/// than this: one allocation more an entry is more than 2% of the 30 or so an entry costs today.
let checkedTolerance = 2.0

/// How many system calls an extraction's median may move by before `baseline check` reports it.
///
/// The count is the whole process's, and the benchmark's own threads make some while it runs:
/// two runs of an extraction that takes 200 ms of CPU, bzip2's, differ by about 35, and of any
/// other by 2 or less. So system calls get an allowance rather than a percentage. One system
/// call more an entry, on any shape with 100 entries or more, or a block of data, is past it.
let syscallAllowance = 50

/// Thresholds for an extraction whose checked counts are the same on every run, or none for one
/// whose counts move with timing: one in a helper, whose messages come in as many reads as the
/// pipe happens to take, or in tar, whose process this one only waits for.
func extractionThresholds(checked: Bool) -> [BenchmarkMetric: BenchmarkThresholds] {
    Dictionary(
        uniqueKeysWithValues: extractionMetrics.map { metric in
            let thresholds =
                switch metric {
                    case _ where !checked || !checkedMetrics.contains(metric):
                        BenchmarkThresholds()
                    case .syscalls:
                        BenchmarkThresholds(absolute: [.p50: syscallAllowance])
                    default:
                        BenchmarkThresholds(relative: [.p50: checkedTolerance])
                }
            return (metric, thresholds)
        }
    )
}

public extension Benchmark.Configuration {
    /// The configuration every ArchiveKit benchmark uses: each sample is one extraction, into a
    /// new folder that's made before the measurement starts and removed after it stops.
    ///
    /// Pass `checked: false` for an extraction whose checked counts move with timing, which
    /// `baseline check` then reports without failing on.
    static func extraction(_ tags: [String: String] = [:], checked: Bool = true) -> Self {
        .init(
            metrics: extractionMetrics,
            tags: tags,
            warmupIterations: 2,
            scalingFactor: .one,
            maxDuration: .seconds(2),
            maxIterations: 1_000,
            thresholds: extractionThresholds(checked: checked)
        )
    }
}

/// Measures one extraction into a new, empty folder: `extract` returns why it failed, or `nil`.
/// Making the folder and removing what was extracted aren't measured.
public func measure(
    _ benchmark: Benchmark,
    _ extract: (URL) async -> String?
) async {
    let destination: URL
    do {
        destination = try Destination.make()
    } catch {
        benchmark.error("Couldn't make a folder to extract into: \(error)")
        return
    }
    defer { Destination.remove(destination) }

    benchmark.startMeasurement()
    let failure = await extract(destination)
    benchmark.stopMeasurement()

    if let failure {
        benchmark.error(failure)
    }
}

/// Registers the benchmarks of extracting the archive `shape` is written to as `format`, with
/// ArchiveKit and with libarchive alone, with ArchiveKit's checks and without, under `name`.
/// The archive is written before the first one runs.
public func registerExtractions(
    _ name: String,
    of shape: Shape,
    as format: Format = .tar,
    tags: [String: String] = [:],
    withoutChecks: Bool = true
) {
    let setup: Benchmark.BenchmarkSetupHook = { _ = try Corpus.archive(shape, as: format) }

    Benchmark(name, configuration: .extraction(tags)) { benchmark in
        let archive = try? Corpus.archive(shape, as: format)
        await measure(benchmark) { destination in
            guard let archive else { return "No archive" }
            return await Extractor.extract(archive, as: format.archiveFormat, into: destination).failureDescription
        }
    } setup: {
        try await setup()
    }

    Benchmark("\(name), libarchive (baseline)", configuration: .extraction(tags)) { benchmark in
        let archive = try? Corpus.archive(shape, as: format)
        await measure(benchmark) { destination in
            guard let archive else { return "No archive" }
            return Libarchive.extract(archive, as: format.archiveFormat, into: destination, checks: .archiveKit)
        }
    } setup: {
        try await setup()
    }

    guard withoutChecks else { return }
    Benchmark("\(name), libarchive without checks (baseline)", configuration: .extraction(tags)) { benchmark in
        let archive = try? Corpus.archive(shape, as: format)
        await measure(benchmark) { destination in
            guard let archive else { return "No archive" }
            return Libarchive.extract(archive, as: format.archiveFormat, into: destination, checks: .none)
        }
    } setup: {
        try await setup()
    }
}

public extension Result where Failure == ArchiveError {
    /// Why it failed, or `nil` when it succeeded.
    var failureDescription: String? {
        guard case .failure(let failure) = self else { return nil }
        return "\(failure)"
    }
}

/// The folders benchmarks extract into, each new and empty, under one folder in the temporary
/// folder.
public enum Destination {
    static let parent = FileManager.default.temporaryDirectory
        .appendingPathComponent("ArchiveKitBenchmarks-out")

    /// A new, empty folder.
    public static func make() throws -> URL {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var template = Array(parent.appendingPathComponent("XXXXXXXX").path.utf8CString)
        guard let made = mkdtemp(&template) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return URL(fileURLWithPath: String(cString: made), isDirectory: true)
    }

    /// Removes `folder` and what's in it, reaching each item from the folder it's in, so paths
    /// past PATH_MAX are removed too: removefile leaves them.
    public static func remove(_ folder: URL) {
        let parent = open(folder.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { return }
        defer { close(parent) }
        remove(folder.lastPathComponent, in: parent)
    }

    private static func remove(_ name: String, in parent: Int32) {
        if unlinkat(parent, name, 0) == 0 {
            return
        }
        // A folder: what's in it first.
        let folder = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return }
        guard let listing = fdopendir(folder) else {
            close(folder)
            return
        }
        var names: [String] = []
        while let entry = readdir(listing) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != "." && name != ".." {
                names.append(name)
            }
        }
        for name in names {
            remove(name, in: dirfd(listing))
        }
        closedir(listing)
        unlinkat(parent, name, AT_REMOVEDIR)
    }
}
