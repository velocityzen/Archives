import ArchiveKit
import Foundation
import HegelTesting
import Testing

/// A change to an archive's bytes. Positions are taken modulo the archive's size, so they
/// shrink toward its start.
enum Mutation: Sendable, CustomStringConvertible {
    case flip(Int, bit: Int)
    case set(Int, UInt8)
    case integer(Int, UInt32)
    case insert(Int, [UInt8])
    case delete(Int, length: Int)
    case duplicate(Int, length: Int)
    case truncate(Int)

    static let position = Gen.int(in: 0...(1 << 20))

    /// Byte and 32-bit values that sit on limits: sizes, counts and offsets read from an
    /// archive drive what a reader allocates and where it seeks.
    static let byte: Gen<UInt8> = .oneOf(.element(of: [0, 0x7F, 0x80, 0xFF]), .integer())
    static let word: Gen<UInt32> = .oneOf(
        .element(of: [0, 1, 0xFFFF, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF]), .integer())

    static let any: Gen<Mutation> = .oneOf(
        zip(position, Gen.int(in: 0...7)).map { Mutation.flip($0, bit: $1) },
        zip(position, byte).map { Mutation.set($0, $1) },
        zip(position, word).map { Mutation.integer($0, $1) },
        zip(position, Gen.bytes(count: 1...64)).map { Mutation.insert($0, $1) },
        zip(position, Gen.int(in: 1...4_096)).map { Mutation.delete($0, length: $1) },
        zip(position, Gen.int(in: 1...4_096)).map { Mutation.duplicate($0, length: $1) },
        position.map { Mutation.truncate($0) }
    )

    var description: String {
        switch self {
            case .flip(let at, let bit): "flip bit \(bit) at \(at)"
            case .set(let at, let value): "set \(at) to \(value)"
            case .integer(let at, let value): "write UInt32 \(value) at \(at)"
            case .insert(let at, let bytes): "insert \(bytes) at \(at)"
            case .delete(let at, let length): "delete \(length) at \(at)"
            case .duplicate(let at, let length): "repeat \(length) at \(at)"
            case .truncate(let at): "truncate at \(at)"
        }
    }

    func apply(to bytes: inout [UInt8]) {
        let count = bytes.count
        switch self {
            case .flip(let at, let bit) where count > 0:
                bytes[at % count] ^= 1 << bit
            case .set(let at, let value) where count > 0:
                bytes[at % count] = value
            case .integer(let at, let value) where count >= 4:
                let start = at % (count - 3)
                for index in 0..<4 {
                    bytes[start + index] = UInt8(truncatingIfNeeded: value >> (8 * index))
                }
            case .insert(let at, let new):
                bytes.insert(contentsOf: new, at: at % (count + 1))
            case .delete(let at, let length) where count > 0:
                let start = at % count
                bytes.removeSubrange(start..<min(count, start + length))
            case .duplicate(let at, let length) where count > 0:
                let start = at % count
                let end = min(count, start + length)
                bytes.insert(contentsOf: bytes[start..<end], at: end)
            case .truncate(let at):
                bytes.removeSubrange((at % (count + 1))...)
            default:
                break
        }
    }
}

/// The archive a mutation starts from: one of libarchive's fixtures, which hold RAR and every
/// 7-Zip codec, or one written from drawn entries.
enum Seed: Sendable, CustomStringConvertible {
    case fixture(String)
    case written([DrawnEntry], WriteFormat, WriteFilter)
    case compressed([UInt8], WriteFilter)

    static let any: Gen<Seed> = .oneOf(
        Gen.element(of: Fixtures.names).map { Seed.fixture($0) },
        zip(Gen.array(of: DrawnEntry.any, count: 0...4), Policies.archive)
            .map { Seed.written($0, $1.0, $1.1) },
        zip(Contents.any, Gen.element(of: [WriteFilter.gzip, .bzip2])).map { Seed.compressed($0, $1) }
    )

    var description: String {
        switch self {
            case .fixture(let name): "fixture \(name)"
            case .written(let entries, let format, let filter): "\(format) \(filter) of \(entries)"
            case .compressed(let bytes, let filter): "\(filter) of \(bytes.count) bytes"
        }
    }

    /// The seed's bytes, and the format it's extracted as.
    func make(in sandbox: Sandbox) throws -> ([UInt8], ArchiveFormat) {
        switch self {
            case .fixture(let name):
                let bytes = FileManager.default.contents(atPath: Fixtures.url(name).path).map(Array.init)
                return (bytes ?? [], ArchiveFormat.format(forFilename: name)!)
            case .written(let drawn, let format, let filter):
                let tree = Tree(drawn, for: format)
                let bytes = try ArchiveWriter.bytes(tree.entries, format: format, filter: filter, in: sandbox)
                return (bytes, format.archiveFormat(filter))
            case .compressed(let contents, let filter):
                let bytes = try ArchiveWriter.bytes(
                    [Entry(path: "data", kind: .file(contents))], format: .raw, filter: filter, in: sandbox)
                return (bytes, WriteFormat.raw.archiveFormat(filter))
        }
    }
}

@Suite(.hegel, .propertyTimeLimit)
struct MutationProperties {
    /// A damaged archive, of any format, ends: it extracts or fails with an error, and writes
    /// nothing outside the destination. One that doesn't end fails the property at its time
    /// limit, in this process, or in a helper as stalled, once it has said nothing for 30
    /// seconds.
    @Test
    func endsSafelyOnDamagedArchives() async throws {
        try await property { tc in
            let seed = try #draw(Seed.any, from: tc)
            let mutations = try #draw(.array(of: Mutation.any, count: 1...8), from: tc)

            let sandbox = Sandbox()
            var (bytes, format) = try seed.make(in: sandbox)
            for mutation in mutations {
                mutation.apply(to: &bytes)
            }
            let archive = sandbox.file("damaged.\(format.fileExtensions[0])")
            FileManager.default.createFile(atPath: archive.path, contents: Data(bytes))
            let before = sandbox.outside()

            // Past its time limit, which fails it.
            guard let result = await extract(archive, as: format, into: sandbox.destination) else {
                return
            }

            #expect(sandbox.outside() == before)
            switch result {
                case .success: try tc.event("extracted")
                case .failure(.unreadable): try tc.event("unreadable")
                case .failure(.notCompressed): try tc.event("not compressed")
                case .failure(.encrypted): try tc.event("encrypted")
                case .failure(.unsafePath): try tc.event("unsafe path")
                case .failure(.unwritable): try tc.event("unwritable")
                case .failure(let failure): Issue.record("failed otherwise: \(failure)")
            }
        }
    }

    /// A seed, damaged by `mutations`, written into `sandbox`, with the format it's extracted as.
    static func archive(_ seed: Seed, _ mutations: [Mutation], in sandbox: Sandbox) throws -> (URL, ArchiveFormat) {
        var (bytes, format) = try seed.make(in: sandbox)
        for mutation in mutations {
            mutation.apply(to: &bytes)
        }
        let archive = sandbox.file("archive.\(format.fileExtensions[0])")
        FileManager.default.createFile(atPath: archive.path, contents: Data(bytes))
        return (archive, format)
    }

    /// Whether `path`, split at each "/" byte, is relative and stays in the folder it's under:
    /// not empty, not absolute, with no empty name, `.` or `..` in it.
    static func staysUnder(_ path: String) -> Bool {
        Array(path.utf8).split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
        }
    }

    /// Each path an extraction tells is relative to the destination, as Extractor says: not
    /// empty, not absolute, with no empty name, `.` or `..` in it. It's also one EntryPath
    /// leaves as it is. So what the app is told of, and quarantines when a helper ends, is
    /// under the destination.
    @Test
    func tellsPathsUnderTheDestination() async throws {
        try await property { tc in
            let seed = try #draw(Seed.any, from: tc)
            let mutations = try #draw(.array(of: Mutation.any, count: 0...4), from: tc)

            let sandbox = Sandbox()
            let (archive, format) = try Self.archive(seed, mutations, in: sandbox)
            let told = Told()

            // Past its time limit, which fails it.
            guard await extract(archive, as: format, into: sandbox.destination, onEntry: { told.append($0) }) != nil
            else {
                return
            }

            if !told.all.isEmpty { try tc.event("told of an entry") }
            for path in told.all {
                #expect(Self.staysUnder(path), "\(path.debugDescription)")
                #expect(EntryPath.relative(path) == .success(path), "\(path.debugDescription)")
            }
        }
    }

    /// The folders `path` is in, by their paths, split at each "/" byte.
    static func folders(of path: String) -> [String] {
        let bytes = Array(path.utf8)
        return bytes.indices.filter { bytes[$0] == UInt8(ascii: "/") }
            .map { String(decoding: bytes[..<$0], as: UTF8.self) }
    }

    /// Everything an extraction writes is an entry it told of, before writing it, or a folder
    /// one is in: the app hears of all of it, and quarantines all of it when a helper ends. An
    /// item is matched by its identity on disk, as the file system names it, in any case.
    @Test
    func writesOnlyWhatItTells() async throws {
        try await property { tc in
            let seed = try #draw(Seed.any, from: tc)
            let mutations = try #draw(.array(of: Mutation.any, count: 0...4), from: tc)

            let sandbox = Sandbox()
            let (archive, format) = try Self.archive(seed, mutations, in: sandbox)
            let told = Told()

            // Past its time limit, which fails it.
            guard await extract(archive, as: format, into: sandbox.destination, onEntry: { told.append($0) }) != nil
            else {
                return
            }

            let destination = sandbox.destination
            let named = Set(told.all + told.all.flatMap(Self.folders))
            let identities = Set(named.compactMap { Disk.identity(of: $0, under: destination) })
            let items = Disk.items(under: destination)
            if !items.isEmpty { try tc.event("wrote something") }
            let untold = items.map(\.path).filter { path in
                Disk.identity(of: path, under: destination).map { !identities.contains($0) } ?? true
            }
            #expect(untold.sorted().isEmpty)
        }
    }
}
