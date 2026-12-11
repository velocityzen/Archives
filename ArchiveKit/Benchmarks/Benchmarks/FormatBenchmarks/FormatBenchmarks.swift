import ArchiveKit
import Benchmark
import BenchmarkSupport

// The same tree in every format libarchive writes, and one large file in each compressed-file
// format, extracted by ArchiveKit and by libarchive on its own. Text compresses, so these
// measure decompression as well as writing. RAR isn't here: libarchive can't write it.

let benchmarks: @Sendable () -> Void = {
    let tree = Shape.files(count: 200, size: 4_096)
    for format in [Format.tar, .tarGz, .tarBz2, .tarXz, .zip, .sevenZip] {
        registerExtractions("tree", of: tree, as: format, tags: ["format": format.rawValue], withoutChecks: false)
    }

    let file = Shape.file(bytes: 16 << 20, content: .text)
    for format in [Format.gzip, .bzip2] {
        registerExtractions("file", of: file, as: format, tags: ["format": format.rawValue], withoutChecks: false)
    }
}
