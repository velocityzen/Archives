import ArchiveKit
import Foundation
import Testing

/// Each format Archives extracts, made by the tool macOS has for it, extracts to what it was made
/// from. RAR has no such tool; FixtureTests covers it with libarchive's own archives.
@Suite
struct FormatTests {
    enum Maker: String, CaseIterable, Sendable {
        case zip, sevenZip, tar, tarGz, tarBz2, tarXz

        var format: ArchiveFormat {
            switch self {
                case .zip: .zip
                case .sevenZip: .sevenZip
                case .tar: .tar
                case .tarGz: .tarGz
                case .tarBz2: .tarBz2
                case .tarXz: .tarXz
            }
        }

        /// Archives the contents of `folder`, without macOS metadata, which would come back as
        /// extended attributes the comparison doesn't see.
        func make(_ archive: URL, of folder: URL) throws {
            let noMetadata = ["COPYFILE_DISABLE": "1"]
            switch self {
                case .zip:
                    try ArchiveKitTests.make("/usr/bin/ditto", ["-ck", "--norsrc", folder.path, archive.path])
                case .sevenZip:
                    try ArchiveKitTests.make(
                        "/usr/bin/tar", ["--format", "7zip", "-cf", archive.path, "-C", folder.path, "."],
                        environment: noMetadata)
                case .tar, .tarGz, .tarBz2, .tarXz:
                    let flags = ["tar": "-cf", "tarGz": "-czf", "tarBz2": "-cjf", "tarXz": "-cJf"][rawValue]!
                    try ArchiveKitTests.make(
                        "/usr/bin/tar", [flags, archive.path, "-C", folder.path, "."],
                        environment: noMetadata)
            }
        }
    }

    /// A tree of what archives hold: nested folders, an empty folder, an empty file, an
    /// executable, a symlink, a file larger than libarchive's blocks, and names that aren't ASCII.
    static func makeTree(at root: URL) throws {
        let files: [(String, [UInt8])] = [
            ("readme.txt", Array("read me\n".utf8)),
            ("empty", []),
            ("Café 日本 🙂.txt", Array("non-ASCII\n".utf8)),
            ("nested/deeper/data.bin", (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }),
            ("nested/run.sh", Array("#!/bin/sh\necho hi\n".utf8)),
        ]
        for (path, bytes) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: Data(bytes))
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("nested/run.sh").path)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("empty folder"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("nested/link").path, withDestinationPath: "../readme.txt")
    }

    /// An archive of each format extracts to the same items, contents, executable bits and
    /// symlinks as the folder it was made of.
    @Test(arguments: Maker.allCases)
    func extractsWhatItWasMadeOf(_ maker: Maker) async throws {
        let sandbox = Sandbox()
        let source = sandbox.file("source")
        try Self.makeTree(at: source)
        let archive = sandbox.file("archive.\(maker.format.fileExtensions[0])")
        try maker.make(archive, of: source)

        let result = await TestExtractor.extract(archive, as: maker.format, into: sandbox.destination)

        try result.get()
        #expect(Disk.items(under: sandbox.destination) == Disk.items(under: source))
    }

    /// A .gz and a .bz2 made by gzip and bzip2 extract as their name without the extension, with
    /// the contents they were made of.
    @Test(arguments: [("gzip", ArchiveFormat.gzip), ("bzip2", ArchiveFormat.bzip2)])
    func extractsACompressedFile(_ tool: String, _ format: ArchiveFormat) async throws {
        let sandbox = Sandbox()
        let contents = (0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        let file = sandbox.file("Café notes.txt")
        FileManager.default.createFile(atPath: file.path, contents: Data(contents))
        try make("/usr/bin/\(tool)", ["-k", file.path])
        let archive = sandbox.file("Café notes.txt.\(format.fileExtensions[0])")

        try await TestExtractor.extract(archive, as: format, into: sandbox.destination).get()

        #expect(
            Disk.items(under: sandbox.destination)
                == [Item(path: "Café notes.txt", kind: .file(contents: contents, executable: false))]
        )
    }

    /// A file named as compressed that isn't fails, and leaves nothing.
    @Test(arguments: [ArchiveFormat.gzip, .bzip2])
    func refusesAFileThatIsNotCompressed(_ format: ArchiveFormat) async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("plain.txt.\(format.fileExtensions[0])")
        FileManager.default.createFile(atPath: archive.path, contents: Data("plain text".utf8))

        let result = await TestExtractor.extract(archive, as: format, into: sandbox.destination)

        #expect(result.failure == .notCompressed)
        #expect(Disk.items(under: sandbox.destination).isEmpty)
    }

    /// The compressed file each tool makes.
    static let compressing = ["gzip": ArchiveFormat.gzip, "bzip2": .bzip2]

    /// Compresses the file at `path` with `tool`, keeping it, and returns the compressed file.
    /// Read from standard input, as bzip2 refuses a file whose name says it's compressed.
    func compress(_ path: URL, with tool: String) throws -> URL {
        let format = try #require(Self.compressing[tool])
        let compressed = path.deletingLastPathComponent().appendingPathComponent(
            path.lastPathComponent + "." + format.fileExtensions[0])
        try make("/bin/sh", ["-c", #""$0" -c < "$1" > "$2""#, "/usr/bin/\(tool)", path.path, compressed.path])
        return compressed
    }

    /// A file compressed in the other format than its name gives fails as not compressed, as
    /// gunzip and bunzip2 fail it, and leaves nothing.
    @Test(arguments: [("bzip2", ArchiveFormat.gzip), ("gzip", ArchiveFormat.bzip2)])
    func refusesAFileCompressedInAnotherFormat(_ tool: String, _ format: ArchiveFormat) async throws {
        let sandbox = Sandbox()
        let file = sandbox.file("notes.txt")
        FileManager.default.createFile(atPath: file.path, contents: Data("notes\n".utf8))
        let archive = sandbox.file("notes.txt.\(format.fileExtensions[0])")
        try FileManager.default.moveItem(at: try compress(file, with: tool), to: archive)

        let result = await TestExtractor.extract(archive, as: format, into: sandbox.destination)

        #expect(result.failure == .notCompressed)
        #expect(Disk.items(under: sandbox.destination).isEmpty)
    }

    /// A compressed file that holds a compressed file is decompressed once, as gunzip and
    /// bunzip2 decompress it: it extracts as the file it holds, still compressed. libarchive
    /// bids its filters again on what one decompresses, which decompressed it twice.
    @Test(arguments: [("gzip", "gzip"), ("bzip2", "bzip2"), ("gzip", "bzip2"), ("bzip2", "gzip")])
    func decompressesOnce(_ outer: String, _ inner: String) async throws {
        let sandbox = Sandbox()
        let file = sandbox.file("notes.txt")
        FileManager.default.createFile(atPath: file.path, contents: Data("notes\n".utf8))
        let held = try compress(file, with: inner)
        let archive = try compress(held, with: outer)
        let format = try #require(Self.compressing[outer])

        try await TestExtractor.extract(archive, as: format, into: sandbox.destination).get()

        let contents = try [UInt8](Data(contentsOf: held))
        #expect(
            Disk.items(under: sandbox.destination) == [
                Item(path: held.lastPathComponent, kind: .file(contents: contents, executable: false))
            ])
    }

    /// Data that libarchive takes for an lzma stream once it's decompressed, three 0 bytes then
    /// 0, 1, 2 and on, extracts as it is, as gunzip and bunzip2 extract it: libarchive's bids
    /// took it for lzma, and failed it as damaged lzma.
    @Test(arguments: ["gzip", "bzip2"])
    func extractsDataThatLooksCompressed(_ tool: String) async throws {
        let sandbox = Sandbox()
        let contents: [UInt8] = [0, 0, 0] + (0..<240).map { UInt8($0) }
        let file = sandbox.file("counted")
        FileManager.default.createFile(atPath: file.path, contents: Data(contents))
        let archive = try compress(file, with: tool)
        let format = try #require(Self.compressing[tool])

        try await TestExtractor.extract(archive, as: format, into: sandbox.destination).get()

        #expect(
            Disk.items(under: sandbox.destination) == [
                Item(path: "counted", kind: .file(contents: contents, executable: false))
            ])
    }

    /// A compressed file cut off fails as unreadable, as gunzip and bunzip2 fail it, whether
    /// it's cut after its header but before its filter gives a byte, a failure libarchive
    /// drops as it picks the format, or cut before its end. The .gz's header, with the name
    /// "notes.txt", is 20 bytes.
    @Test(arguments: [("gzip", 30), ("gzip", -9), ("bzip2", 20), ("bzip2", -5)])
    func failsOnAFileCutOff(_ tool: String, _ length: Int) async throws {
        let sandbox = Sandbox()
        let file = sandbox.file("notes.txt")
        let contents = (0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        FileManager.default.createFile(atPath: file.path, contents: Data(contents))
        let archive = try compress(file, with: tool)
        let whole = try [UInt8](Data(contentsOf: archive))
        let cut = length > 0 ? Array(whole.prefix(length)) : Array(whole.dropLast(-length))
        try Data(cut).write(to: archive)
        let format = try #require(Self.compressing[tool])

        let result = await TestExtractor.extract(archive, as: format, into: sandbox.destination)

        #expect(result.failure?.kind == "unreadable", "\(result)")
    }

    /// A zip or a 7z whose data fails its CRC fails as unreadable, with libarchive's message, as
    /// tar fails it, though 7-Zip's reader only warns of it. Each is stored, so its file's data
    /// is in it as it is, and only the CRC can catch a byte changed in it.
    @Test(arguments: [(WriteFormat.zip, "zip:compression=store"), (.sevenZip, "7zip:compression=store")])
    func refusesDataThatFailsItsCRC(_ format: WriteFormat, _ stored: String) async throws {
        let sandbox = Sandbox()
        let contents = Array(String(repeating: "The quick brown fox jumps over the lazy dog.\n", count: 200).utf8)
        let archive = sandbox.file("corrupt")
        try ArchiveWriter.write(
            [Entry(path: "file.txt", kind: .file(contents))], format: format, options: stored, to: archive)
        var bytes = try #require(FileManager.default.contents(atPath: archive.path).map(Array.init))
        let dog = try #require(bytes.firstRange(of: Array("lazy dog".utf8)))
        bytes[dog.lowerBound + 5] = UInt8(ascii: "c")
        try Data(bytes).write(to: archive)

        let result = await TestExtractor.extract(archive, as: format.archiveFormat(), into: sandbox.destination)

        guard case .unreadable(let message) = result.failure else {
            Issue.record("Expected .unreadable, got \(result)")
            return
        }
        #expect(message.contains("CRC"), "\(message)")
    }

    /// A name's extension is found by its bytes: a character that makes one Character with the
    /// dot after it, as U+0600 does, still leaves the dot and the extension after it.
    @Test
    func findsAnExtensionAfterACharacterThatJoinsItsDot() {
        #expect(ArchiveFormat.format(forFilename: "\u{600}.7z") == .sevenZip)
        #expect(ArchiveFormat.format(forFilename: "\u{600}.TAR.GZ") == .tarGz)
        #expect(ArchiveFormat.gzip.outputName(forFilename: "\u{600}.gz") == "\u{600}")
        #expect(ArchiveFormat.gzip.outputName(forFilename: "a\u{301}.Gz") == "a\u{301}")
    }

    /// A .gz whose data doesn't match the CRC in its trailer fails as unreadable, as gunzip
    /// fails it, though libarchive doesn't check it: one with a byte of its data changed, stored
    /// so that inflating doesn't find it, and one with a byte of its CRC changed.
    @Test(arguments: [false, true])
    func refusesAGzipThatFailsItsCRC(changingTheCRC: Bool) async throws {
        let sandbox = Sandbox()
        let contents = Array(String(repeating: "The quick brown fox jumps over the lazy dog.\n", count: 200).utf8)
        let archive = sandbox.file("file.txt.gz")
        try ArchiveWriter.write(
            [Entry(path: "file.txt", kind: .file(contents))], format: .raw, filter: .gzip,
            options: "gzip:compression-level=0", to: archive)
        var bytes = try #require(FileManager.default.contents(atPath: archive.path).map(Array.init))
        if changingTheCRC {
            bytes[bytes.count - 8] ^= 0xff
        } else {
            let dog = try #require(bytes.firstRange(of: Array("lazy dog".utf8)))
            bytes[dog.lowerBound + 5] = UInt8(ascii: "c")
        }
        try Data(bytes).write(to: archive)

        let result = await TestExtractor.extract(archive, as: .gzip, into: sandbox.destination)

        guard case .unreadable(let message) = result.failure else {
            Issue.record("Expected .unreadable, got \(result)")
            return
        }
        #expect(message.contains("CRC"), "\(message)")
    }

    /// A .gz followed by 8 bytes that would be a trailer for its data, with another CRC, isn't
    /// checked against them: they come after its trailer, which libarchive read, and nothing
    /// after a trailer is checked. Here an empty .gz, then a CRC of 1 and a length of 0.
    @Test
    func leavesATrailerAfterItsTrailerUnchecked() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("empty.gz")
        var bytes = Gzip.stored([]).bytes
        bytes += [1, 0, 0, 0, 0, 0, 0, 0]
        try Data(bytes).write(to: archive)

        let result = await TestExtractor.extract(archive, as: .gzip, into: sandbox.destination)

        #expect(result.failure == nil)
        #expect(
            Disk.items(under: sandbox.destination)
                == [Item(path: "empty", kind: .file(contents: [], executable: false))])
    }

    /// A .gz of several members, as cat joins them, extracts whole: the CRC at its end is its
    /// last member's, which the data of all of them doesn't match.
    @Test
    func extractsAGzipOfSeveralMembers() async throws {
        let sandbox = Sandbox()
        var joined: [UInt8] = []
        for (index, part) in ["first\n", "second\n"].enumerated() {
            let member = sandbox.file("member-\(index).gz")
            try ArchiveWriter.write(
                [Entry(path: "part", kind: .file(Array(part.utf8)))], format: .raw, filter: .gzip, to: member)
            joined += try #require(FileManager.default.contents(atPath: member.path))
        }
        let archive = sandbox.file("joined.txt.gz")
        try Data(joined).write(to: archive)

        let result = await TestExtractor.extract(archive, as: .gzip, into: sandbox.destination)

        #expect(result.failure == nil)
        let extracted = FileManager.default.contents(atPath: sandbox.destination.appending(path: "joined.txt").path)
        #expect(extracted == Data("first\nsecond\n".utf8))
    }

    /// A Finder zip's __MACOSX folder isn't extracted: what's in it goes back on the files as
    /// extended attributes, as ditto puts it back.
    @Test
    func restoresMacMetadataFromFinderZips() async throws {
        let sandbox = Sandbox()
        let source = sandbox.file("source")
        let file = source.appendingPathComponent("pkg/tagged.txt")
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file.path, contents: Data("tagged".utf8))
        try make("/usr/bin/xattr", ["-w", "com.example.tag", "kept", file.path])
        let archive = sandbox.file("finder.zip")
        try make(
            "/usr/bin/ditto",
            [
                "-ck", "--sequesterRsrc", "--keepParent",
                source.appendingPathComponent("pkg").path, archive.path,
            ])

        try await TestExtractor.extract(archive, as: .zip, into: sandbox.destination).get()

        let extracted = sandbox.destination.appendingPathComponent("pkg/tagged.txt")
        #expect(
            Disk.items(under: sandbox.destination).map(\.path).sorted() == ["pkg", "pkg/tagged.txt"]
        )
        #expect(try shell("/usr/bin/xattr", ["-p", "com.example.tag", extracted.path]) == 0)
    }

    /// Names that aren't ASCII extract as they're named, though the test process, like an app,
    /// runs in the C locale, where libarchive converts only ASCII.
    @Test(arguments: [WriteFormat.pax, .ustar, .zip, .sevenZip])
    func extractsNamesThatAreNotASCII(_ format: WriteFormat) async throws {
        try #require(String(cString: setlocale(LC_CTYPE, nil)) == "C")
        let sandbox = Sandbox()
        let names = ["Café", "日本語", "🙂 emoji", "e\u{301}cole", "Ωmega"]
        let archive = sandbox.file("names")
        try ArchiveWriter.write(
            names.map { Entry(path: "\($0)/\($0).txt", kind: .file(Array($0.utf8))) },
            format: format, to: archive)

        try await TestExtractor.extract(archive, as: format.archiveFormat(), into: sandbox.destination)
            .get()

        let expected = Set(
            names.flatMap { name in
                [
                    Item(path: name, kind: .directory),
                    Item(path: "\(name)/\(name).txt", kind: .file(contents: Array(name.utf8), executable: false)),
                ]
            })
        #expect(Disk.items(under: sandbox.destination) == expected)
    }
}

/// libarchive reads a zip entry's name that has backslashes and no slash as Windows writes
/// paths, each backslash a separator. A `..` that makes is refused like any other.
@Suite
struct ZipBackslashTests {
    @Test
    func readsBackslashesAsSeparatorsInANameWithoutSlashes() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("windows.zip")
        let x = Array("x".utf8)
        try ArchiveWriter.write(
            [
                Entry(path: "folder\\file.txt", kind: .file(x)),
                Entry(path: "kept/back\\slash", kind: .file(x)),
            ],
            format: .zip, to: archive)

        try await TestExtractor.extract(archive, as: .zip, into: sandbox.destination).get()

        #expect(
            Disk.items(under: sandbox.destination) == [
                Item(path: "folder", kind: .directory),
                Item(path: "folder/file.txt", kind: .file(contents: x, executable: false)),
                Item(path: "kept", kind: .directory),
                Item(path: "kept/back\\slash", kind: .file(contents: x, executable: false)),
            ])
    }

    @Test
    func refusesDotDotMadeOfBackslashes() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("windows.zip")
        try ArchiveWriter.write(
            [Entry(path: "..\\..\\escaped", kind: .file(Array("x".utf8)))], format: .zip, to: archive)
        let before = sandbox.outside()

        let result = await TestExtractor.extract(archive, as: .zip, into: sandbox.destination)

        #expect(result.failure == .unsafePath("../../escaped"))
        #expect(sandbox.outside() == before)
    }
}

/// On a Mac, libarchive reads a tar entry named "._" and more as the AppleDouble metadata of
/// the entry after it, as macOS's tar reads it: the entry isn't extracted as a file of its own.
@Suite
struct TarAppleDoubleTests {
    @Test
    func givesTheMetadataToTheNextEntry() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("mac.tar")
        try ArchiveWriter.write(
            [
                Entry(path: "._notes", kind: .file([0])),
                Entry(path: "notes", kind: .file(Array("notes".utf8))),
            ],
            format: .pax, to: archive)

        try await TestExtractor.extract(archive, as: .tar, into: sandbox.destination).get()

        #expect(
            Disk.items(under: sandbox.destination) == [
                Item(path: "notes", kind: .file(contents: Array("notes".utf8), executable: false))
            ])
    }

    /// With no entry after it, the archive reads as truncated, and fails as macOS's tar fails.
    @Test
    func failsWithNoEntryAfterIt() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("mac.tar")
        try ArchiveWriter.write([Entry(path: "._notes", kind: .file([0]))], format: .pax, to: archive)

        let result = await TestExtractor.extract(archive, as: .tar, into: sandbox.destination)

        #expect(result.failure == .unreadable("Truncated tar archive"))
    }
}
