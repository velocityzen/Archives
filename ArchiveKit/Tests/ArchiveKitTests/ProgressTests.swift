@testable import ArchiveKit
import Foundation
import Synchronization
import Testing

/// How far an extraction has got is how much of the archive's file libarchive has read.
@Suite
struct ProgressTests {
    /// Every format libarchive writes, each filter, and a compressed file.
    static let formats: [(WriteFormat, WriteFilter)] = [
        (.pax, .none), (.pax, .gzip), (.pax, .bzip2), (.pax, .xz), (.zip, .none),
        (.sevenZip, .none),
        (.raw, .gzip), (.raw, .bzip2),
    ]

    /// Bytes that don't compress, the same on every run: an archive worth a bar is mostly its
    /// entries' data.
    static func noise(_ count: Int, seed: UInt64) -> [UInt8] {
        var state = seed | 1
        return (0..<count).map { _ in
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return UInt8(truncatingIfNeeded: state)
        }
    }

    /// What's read only grows, from the start of the file to near its end, and never past it,
    /// though 7-Zip reads its index at the end of the file first.
    @Test(arguments: formats)
    func readsTheArchiveFromStartToEnd(_ format: WriteFormat, _ filter: WriteFilter) throws {
        let sandbox = Sandbox()
        let entries =
            format == .raw
            ? [Entry(path: "data", kind: .file(Self.noise(1 << 20, seed: 1)))]
            // A folder first: an entry with no data before any that has some.
            : [Entry(path: "folder", kind: .directory)]
                + (0..<4).map {
                    Entry(
                        path: "folder/file \($0)",
                        kind: .file(Self.noise(1 << 18, seed: UInt64($0) + 1)))
                }
        let archive = sandbox.file(
            format == .raw ? "data.\(filter == .bzip2 ? "bz2" : "gz")" : "archive")
        try ArchiveWriter.write(entries, format: format, filter: filter, to: archive)
        let size = try #require(
            try FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? Int64)

        var reads: [Int64] = []
        var finishing = 0
        let extraction = Extraction(
            source: archive.path,
            format: format.archiveFormat(filter),
            destination: sandbox.destination.path,
            onEntry: { _ in },
            cancellation: Cancellation(),
            onProgress: { read in
                #expect(finishing == 0, "Read once Finish had started")
                reads.append(read)
            },
            onFinishing: { finishing += 1 }
        )
        let result = extraction.run()

        #expect(result.failure == nil)
        #expect(reads.count > 4)
        #expect(zip(reads, reads.dropFirst()).allSatisfy { $0 <= $1 }, "\(reads)")
        #expect(reads.allSatisfy { 0...size ~= $0 }, "\(reads), of \(size)")
        #expect(try #require(reads.last) >= size * 9 / 10, "\(reads), of \(size)")
    }

    /// libarchive's own archives, RAR 4 and 5 among them, which nothing here writes: each that
    /// extracts is read only forward, and never past its end.
    @Test(arguments: Fixtures.names)
    func readsEachFixtureOnlyForward(_ name: String) throws {
        let sandbox = Sandbox()
        let source = Fixtures.url(name)
        let format = try #require(ArchiveFormat.format(forFilename: name))
        let size = try #require(
            try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int64)

        var reads: [Int64] = []
        let extraction = Extraction(
            source: source.path,
            format: format,
            destination: sandbox.destination.path,
            onEntry: { _ in },
            cancellation: Cancellation(),
            onProgress: { reads.append($0) }
        )
        guard extraction.run().failure == nil else {
            return
        }

        #expect(zip(reads, reads.dropFirst()).allSatisfy { $0 <= $1 }, "\(reads)")
        #expect(reads.allSatisfy { 0...size ~= $0 }, "\(reads), of \(size)")
    }

    /// An extraction tells how far it has got only forward, from 0 to 1: in this process at its
    /// start too, and in a helper as often as it says it's alive.
    @Test
    func tellsHowFarItHasGotInOrder() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("archive.tar.gz")
        try ArchiveWriter.write(
            (0..<8).map {
                Entry(path: "file \($0)", kind: .file(Self.noise(1 << 20, seed: UInt64($0) + 1)))
            },
            format: .pax, filter: .gzip, to: archive)
        let told = Mutex<[Double]>([])

        let result = await TestExtractor.extract(
            archive, as: .tarGz, into: sandbox.destination,
            onProgress: { fraction in told.withLock { $0.append(fraction) } })

        let fractions = told.withLock { $0 }
        #expect(result.failure == nil)
        #expect(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 }, "\(fractions)")
        #expect(fractions.allSatisfy { 0...1 ~= $0 }, "\(fractions)")
        if !TestExtractor.inHelper {
            #expect(fractions.first == 0)
        }
    }
}
