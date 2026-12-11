import ArchiveKit
import Benchmark
import BenchmarkSupport
import Foundation

// Extracting trees of each shape from a tar, in this process: many small files, one large file,
// deep folders, paths past PATH_MAX, hard links, empty folders, and a quarantined archive. Each
// runs next to libarchive extracting on its own, with ArchiveKit's checks and without: the gap to
// the first is what ArchiveKit adds, and between the two baselines what libarchive's checks cost.

let benchmarks: @Sendable () -> Void = {
    // Two sizes, so the cost of an entry shows: it should stay flat as the count grows.
    for count in [100, 1_000] {
        registerExtractions("files", of: .files(count: count, size: 1_024), tags: ["n": "\(count)"])
    }
    registerExtractions("large file", of: .file(bytes: 64 << 20, content: .random), tags: ["MiB": "64"])
    registerExtractions("deep folders", of: .deep(depth: 64), tags: ["depth": "64"])
    registerExtractions("long paths", of: .longPaths(count: 200), tags: ["n": "200"])
    registerExtractions("hard links", of: .hardLinks(count: 500), tags: ["n": "500"])
    registerExtractions("empty folders", of: .folders(count: 1_000), tags: ["n": "1000"])

    // A quarantined archive: ArchiveKit gives everything it extracted the archive's quarantine,
    // from the destination with openat; the baseline sets it on each path libarchive wrote.
    let quarantined = Shape.files(count: 1_000, size: 1_024)
    let tags = ["n": "1000"]
    let setup: Benchmark.BenchmarkSetupHook = { _ = try Corpus.archive(quarantined, as: .tar, quarantined: true) }

    Benchmark("quarantined files", configuration: .extraction(tags)) { benchmark in
        let archive = try? Corpus.archive(quarantined, as: .tar, quarantined: true)
        await measure(benchmark) { destination in
            guard let archive else { return "No archive" }
            return await Extractor.extract(archive, as: .tar, into: destination).failureDescription
        }
    } setup: {
        try await setup()
    }

    Benchmark("quarantined files, libarchive and setxattr (baseline)", configuration: .extraction(tags)) { benchmark in
        let archive = try? Corpus.archive(quarantined, as: .tar, quarantined: true)
        await measure(benchmark) { destination in
            guard let archive else { return "No archive" }
            return Libarchive.extractQuarantining(archive, as: .tar, into: destination)
        }
    } setup: {
        try await setup()
    }
}
