import ArchiveKit
import Benchmark
import BenchmarkSupport

// What extracting in a helper costs, as the app does: ExtractionProcess starts the helper, tells
// it to go, reads each entry it reports and waits for it to end. Each runs next to the same
// extraction in this process, and to macOS's tar, a process too.
//
// Counts here are this process's alone: the helper's and tar's work isn't in them, and their
// time is in the wall clock. The app's counts move with how many reads the helper's messages
// arrive in, so they're reported but not checked.

let benchmarks: @Sendable () -> Void = {
    let shapes: [(String, Shape, [String: String])] = [
        ("one file", .files(count: 1, size: 1_024), [:]),
        ("files", .files(count: 1_000, size: 1_024), ["n": "1000"]),
        ("large file", .file(bytes: 64 << 20, content: .random), ["MiB": "64"]),
    ]

    for (name, shape, tags) in shapes {
        let setup: Benchmark.BenchmarkSetupHook = { _ = try Corpus.archive(shape, as: .tar) }

        Benchmark("\(name), in process (baseline)", configuration: .extraction(tags)) { benchmark in
            let archive = try? Corpus.archive(shape, as: .tar)
            await measure(benchmark) { destination in
                guard let archive else { return "No archive" }
                return await Extractor.extract(archive, as: .tar, into: destination).failureDescription
            }
        } setup: {
            try await setup()
        }

        Benchmark("\(name), helper", configuration: .extraction(tags, checked: false)) { benchmark in
            let archive = try? Corpus.archive(shape, as: .tar)
            let helper = extractionHelper
            await measure(benchmark) { destination in
                guard let archive else { return "No archive" }
                return await ExtractionProcess.extract(archive, as: .tar, into: destination, helper: helper)
                    .failureDescription
            }
        } setup: {
            try await setup()
        }

        Benchmark("\(name), tar (baseline)", configuration: .extraction(tags, checked: false)) { benchmark in
            let archive = try? Corpus.archive(shape, as: .tar)
            await measure(benchmark) { destination in
                guard let archive else { return "No archive" }
                return Tar.extract(archive, into: destination)
            }
        } setup: {
            try await setup()
        }
    }
}
