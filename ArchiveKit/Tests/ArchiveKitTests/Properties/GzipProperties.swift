import ArchiveKit
import Foundation
import HegelTesting
import Testing

/// gzip members written a byte at a time, in deflate's stored blocks, so a test knows where each
/// byte of the data and of the trailer is: a stored block holds its data as it is.
enum Gzip {
    /// A member, and where in its bytes each byte of its data, its CRC and its size are.
    struct Member: Sendable {
        var bytes: [UInt8]
        /// The offset of each byte of the data, in order.
        let data: [Int]
        let crc: Range<Int>
        let size: Range<Int>

        /// The data as the member holds it now.
        var contents: [UInt8] {
            data.map { bytes[$0] }
        }
    }

    private static let table: [UInt32] = (0..<256).map { byte in
        (0..<8).reduce(UInt32(byte)) { crc, _ in crc & 1 != 0 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1 }
    }

    /// The CRC-32 gzip's trailer holds, of `bytes`.
    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        ~bytes.reduce(~UInt32(0)) { crc, byte in table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
    }

    /// A member of `data`, in stored blocks of at most 65,535 bytes, with its CRC and size.
    static func stored(_ data: [UInt8]) -> Member {
        var bytes: [UInt8] = [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3]
        var offsets: [Int] = []
        var start = 0
        repeat {
            let count = min(65_535, data.count - start)
            let final: UInt8 = start + count == data.count ? 1 : 0
            bytes += [final, UInt8(count & 0xFF), UInt8(count >> 8), UInt8(~count & 0xFF), UInt8((~count >> 8) & 0xFF)]
            offsets += bytes.count..<(bytes.count + count)
            bytes += data[start..<(start + count)]
            start += count
        } while start < data.count
        let trailer = bytes.count
        bytes += withUnsafeBytes(of: crc32(data).littleEndian, Array.init)
        bytes += withUnsafeBytes(of: UInt32(truncatingIfNeeded: data.count).littleEndian, Array.init)
        return Member(bytes: bytes, data: offsets, crc: trailer..<(trailer + 4), size: (trailer + 4)..<(trailer + 8))
    }
}

/// Damage to a stored member: a bit of its data, of its CRC or of its size flipped. Positions
/// are taken modulo what's there, so they shrink toward the first byte.
enum GzipDamage: Sendable, CustomStringConvertible {
    case data(Int, bit: Int)
    case crc(Int, bit: Int)
    case size(Int, bit: Int)

    static let any: Gen<GzipDamage> = .oneOf(
        zip(Gen.int(in: 0...(1 << 20)), Gen.int(in: 0...7)).map { .data($0, bit: $1) },
        zip(Gen.int(in: 0...3), Gen.int(in: 0...7)).map { .crc($0, bit: $1) },
        zip(Gen.int(in: 0...3), Gen.int(in: 0...7)).map { .size($0, bit: $1) }
    )

    var description: String {
        switch self {
            case .data(let at, let bit): "flip bit \(bit) of data byte \(at)"
            case .crc(let at, let bit): "flip bit \(bit) of CRC byte \(at)"
            case .size(let at, let bit): "flip bit \(bit) of size byte \(at)"
        }
    }

    func apply(to member: inout Gzip.Member) {
        switch self {
            case .data(let at, let bit) where !member.data.isEmpty:
                member.bytes[member.data[at % member.data.count]] ^= 1 << bit
            case .crc(let at, let bit):
                member.bytes[member.crc.lowerBound + at] ^= 1 << bit
            case .size(let at, let bit):
                member.bytes[member.size.lowerBound + at] ^= 1 << bit
            default:
                break
        }
    }
}

@Suite(.hegel, .propertyTimeLimit)
struct GzipProperties {
    /// A .gz of one member whose data, CRC or size is damaged, in stored blocks, where inflating
    /// finds nothing wrong, fails as unreadable when gzip -t fails it, because its data doesn't
    /// match its CRC. One gzip -t passes extracts to the data it holds. A trailer that doesn't
    /// give the data's size isn't checked, as GzipCheck says, so a .gz whose size is damaged
    /// extracts to the data it holds, which gzip -t fails.
    @Test
    func failsAsGzipFailsIt() async throws {
        try await property { tc in
            let contents = try #draw(Contents.any, from: tc)
            let damage = try #draw(.array(of: GzipDamage.any, count: 0...3), from: tc)

            var member = Gzip.stored(contents)
            for change in damage {
                change.apply(to: &member)
            }
            let sandbox = Sandbox()
            let archive = sandbox.file("data.gz")
            FileManager.default.createFile(atPath: archive.path, contents: Data(member.bytes))
            let gzipPasses = try shell("/usr/bin/gzip", ["-t", archive.path]) == 0
            let size = member.bytes[member.size].reversed().reduce(0) { $0 << 8 | Int($1) }
            let sizeMatches = size == member.data.count & 0xFFFF_FFFF

            let result = await TestExtractor.extract(archive, as: .gzip, into: sandbox.destination)

            if !sizeMatches {
                try tc.event("a damaged size")
                #expect(!gzipPasses)
                #expect(result.failure == nil)
                #expect(
                    Disk.items(under: sandbox.destination)
                        == [Item(path: "data", kind: .file(contents: member.contents, executable: false))])
            } else if gzipPasses {
                try tc.event(member.contents == contents ? "whole" : "damaged, and gzip passes it")
                #expect(result.failure == nil)
                #expect(
                    Disk.items(under: sandbox.destination)
                        == [Item(path: "data", kind: .file(contents: member.contents, executable: false))])
            } else {
                try tc.event(member.contents == contents ? "a damaged CRC" : "damaged data")
                #expect(result.failure == .unreadable("The data doesn't match its gzip CRC: the file is damaged."))
            }
        }
    }

    /// How a member is compressed: in gzip's stored blocks, by libarchive with gzip's deflate,
    /// or by libarchive with bzip2.
    enum Method: Sendable, CaseIterable {
        case stored, deflated, bzip2
    }

    /// A .gz of several members, or a .bz2 of several streams, as cat makes by joining such
    /// files, empty ones too, extracts to their data joined, as gunzip and bunzip2 extract it.
    /// A member's data may itself be a compressed file, of gzip, bzip2 or xz, which is extracted
    /// as it is: gunzip and bunzip2 decompress once.
    @Test
    func extractsEveryMember() async throws {
        try await property { tc in
            let bzip2 = try #draw(.bool(), from: tc)
            let method: Gen<Method> = bzip2 ? .just(.bzip2) : .element(of: [.stored, .deflated])
            let held: Gen<WriteFilter> = .element(of: WriteFilter.allCases)
            let members = try #draw(.array(of: zip(zip(Contents.any, held), method), count: 1...4), from: tc)
            if members.count > 1 { try tc.event(bzip2 ? "several bzip2 streams" : "several gzip members") }
            if members.dropLast().contains(where: { $0.0.0.isEmpty }) {
                try tc.event("an empty member before the last")
            }
            if members.contains(where: { $0.0.1 != .none }) { try tc.event("a member that holds a compressed file") }

            let sandbox = Sandbox()
            var bytes: [UInt8] = []
            var joined: [UInt8] = []
            for ((contents, held), method) in members {
                let file = [Entry(path: "data", kind: .file(contents))]
                let data =
                    held == .none ? contents : try ArchiveWriter.bytes(file, format: .raw, filter: held, in: sandbox)
                let entries = [Entry(path: "data", kind: .file(data))]
                switch method {
                    case .stored: bytes += Gzip.stored(data).bytes
                    case .deflated: bytes += try ArchiveWriter.bytes(entries, format: .raw, filter: .gzip, in: sandbox)
                    case .bzip2: bytes += try ArchiveWriter.bytes(entries, format: .raw, filter: .bzip2, in: sandbox)
                }
                joined += data
            }
            let format = bzip2 ? ArchiveFormat.bzip2 : .gzip
            let archive = sandbox.file("joined." + format.fileExtensions[0])
            FileManager.default.createFile(atPath: archive.path, contents: Data(bytes))

            let result = await TestExtractor.extract(archive, as: format, into: sandbox.destination)

            #expect(result.failure == nil)
            #expect(
                Disk.items(under: sandbox.destination)
                    == [Item(path: "joined", kind: .file(contents: joined, executable: false))])
        }
    }

    /// What may follow a .gz's member: zeros, as a tape pads a file; the member's trailer
    /// again, its last 8 bytes; four bytes and the data's length, a trailer for the data with
    /// any CRC; or any bytes.
    enum Tail: Sendable, CustomStringConvertible {
        case zeros(Int)
        case trailer
        case lengthAfter(UInt32)
        case bytes([UInt8])

        static let any: Gen<Tail> = .oneOf(
            Gen.int(in: 1...1_024).map { .zeros($0) },
            .just(.trailer),
            Gen<UInt32>.integer().map { .lengthAfter($0) },
            Gen.bytes(count: 1...64).map { .bytes($0) }
        )

        var description: String {
            switch self {
                case .zeros(let count): "\(count) zeros"
                case .trailer: "the trailer again"
                case .lengthAfter(let crc): "CRC \(crc) and the data's length"
                case .bytes(let bytes): "\(bytes)"
            }
        }

        func bytes(after member: [UInt8]) -> [UInt8] {
            switch self {
                case .zeros(let count): [UInt8](repeating: 0, count: count)
                case .trailer: Array(member.suffix(8))
                case .lengthAfter(let crc): withUnsafeBytes(of: crc.littleEndian, Array.init) + Array(member.suffix(4))
                case .bytes(let bytes): bytes
            }
        }
    }

    /// A .gz with anything after its member's trailer isn't checked against the CRC, as
    /// GzipCheck says: whatever follows a whole member, in stored blocks or deflated, the
    /// extraction doesn't fail it as damaged, and one that succeeds extracts the member's data.
    @Test
    func leavesWhatFollowsTheTrailerUnchecked() async throws {
        try await property { tc in
            let contents = try #draw(Contents.any, from: tc)
            let method = try #draw(.element(of: [Method.stored, .deflated]), from: tc)
            let tail = try #draw(Tail.any, from: tc)

            let sandbox = Sandbox()
            let member =
                method == .stored
                ? Gzip.stored(contents).bytes
                : try ArchiveWriter.bytes(
                    [Entry(path: "data", kind: .file(contents))], format: .raw, filter: .gzip, in: sandbox)
            let archive = sandbox.file("data.gz")
            FileManager.default.createFile(atPath: archive.path, contents: Data(member + tail.bytes(after: member)))

            let result = await TestExtractor.extract(archive, as: .gzip, into: sandbox.destination)

            try tc.event(result.isSuccess ? "extracted" : "failed: \(result.failure!.kind)")
            #expect(result.failure != .unreadable("The data doesn't match its gzip CRC: the file is damaged."))
            if result.isSuccess {
                #expect(
                    Disk.items(under: sandbox.destination)
                        == [Item(path: "data", kind: .file(contents: contents, executable: false))])
            }
        }
    }
}

/// Reading a .gz from a FIFO, which Extractor reads as a file with no size.
@Suite(.timeLimit(.minutes(1)))
struct GzipSourceTests {
    /// A .gz read from a FIFO extracts to its data, as one read from a file does: its trailer,
    /// which can't be read again once the FIFO is read, isn't checked. Opening the FIFO again
    /// would wait for a writer that has gone. Past the time limit, the test opens it to write,
    /// which ends that wait.
    @Test
    func extractsAGzipReadFromAFifo() async throws {
        let sandbox = Sandbox()
        let fifo = sandbox.file("data.gz")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        let contents = Array("hello".utf8)
        let bytes = Gzip.stored(contents).bytes
        let writer = Task.detached {
            let file = open(fifo.path, O_WRONLY | O_CLOEXEC)
            guard file >= 0 else {
                return
            }
            _ = bytes.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }
            close(file)
        }
        let destination = sandbox.destination
        let extraction = Task.detached {
            await TestExtractor.extract(fifo, as: .gzip, into: destination)
        }

        let result = await withTaskCancellationHandler {
            await extraction.value
        } onCancel: {
            let file = open(fifo.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            if file >= 0 {
                close(file)
            }
        }
        await writer.value

        #expect(result.failure == nil)
        #expect(
            Disk.items(under: destination) == [Item(path: "data", kind: .file(contents: contents, executable: false))])
    }
}
