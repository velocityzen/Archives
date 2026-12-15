@testable import ArchiveKit
import Foundation
import Synchronization
import Testing

/// Archives made to write outside the folder they're extracted into. Each is a known attack;
/// ContainmentProperties draws them at random.
@Suite
struct HostileArchiveTests {
    /// Extracts `entries`, written as pax, and checks nothing outside the destination changed.
    func extract(
        _ entries: [Entry],
        in sandbox: Sandbox,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> Result<Void, ArchiveError> {
        let archive = sandbox.file("hostile.tar")
        try ArchiveWriter.write(entries, format: .pax, to: archive)
        let before = sandbox.outside()

        let result = await TestExtractor.extract(archive, as: .tar, into: sandbox.destination)

        #expect(sandbox.outside() == before, sourceLocation: sourceLocation)
        return result
    }

    /// A path that climbs out with `..` fails, at its start, in its middle, or behind a `/` that
    /// a combining mark makes one Character with.
    @Test(arguments: ["../escaped", "a/../../escaped", "./../escaped", "..", "../\u{301}escaped"])
    func refusesDotDot(_ path: String) async throws {
        let sandbox = Sandbox()

        let result = try await extract([Entry(path: path, kind: .file(Array("x".utf8)))], in: sandbox)

        #expect(result.failure == .unsafePath(path))
    }

    /// An absolute path is extracted under the destination, as tar extracts it.
    @Test
    func extractsAbsolutePathsUnderTheDestination() async throws {
        let sandbox = Sandbox()
        let path = sandbox.canary.path

        try await extract([Entry(path: path, kind: .file(Array("x".utf8)))], in: sandbox).get()

        let inside = sandbox.destination.appendingPathComponent(String(path.dropFirst()))
        #expect(FileManager.default.contents(atPath: inside.path) == Data("x".utf8))
    }

    /// A symlink out of the destination, then a file written through it, fails: nothing's written
    /// where the symlink points.
    @Test(arguments: ["ABSOLUTE", "../../../../../outside", "../../../../.."])
    func refusesWritingThroughASymlink(_ target: String) async throws {
        let sandbox = Sandbox()
        let target = target == "ABSOLUTE" ? sandbox.outsideFolder.path : target

        let result = try await extract(
            [
                Entry(path: "link", kind: .symlink(target)),
                Entry(path: "link/escaped", kind: .file(Array("x".utf8))),
            ], in: sandbox)

        guard case .failure(.unwritable(let path, _)) = result else {
            Issue.record("Expected the write through the symlink to fail, got \(result)")
            return
        }
        #expect(path == "link/escaped")
    }

    /// A hard link to a file outside fails, whether it names the file by an absolute path, read
    /// as under the destination where there's no such file, or climbs to it with `..`. The
    /// canary keeps its one link.
    @Test(arguments: ["ABSOLUTE", "../../../../../outside/canary"])
    func refusesHardLinksOut(_ target: String) async throws {
        let sandbox = Sandbox()
        let target = target == "ABSOLUTE" ? sandbox.canary.path : target

        let result = try await extract([Entry(path: "link", kind: .hardlink(target))], in: sandbox)

        #expect(!result.isSuccess)
        #expect(Disk.linkCount(sandbox.canary) == 1)
    }

    /// A file named as an earlier symlink out replaces the symlink, and writes nothing where it
    /// pointed.
    @Test
    func replacesASymlinkRatherThanFollowingIt() async throws {
        let sandbox = Sandbox()

        let result = try await extract(
            [
                Entry(path: "a", kind: .symlink(sandbox.canary.path)),
                Entry(path: "a", kind: .file(Array("replaced".utf8))),
            ], in: sandbox)

        if result.isSuccess {
            #expect(
                Disk.items(under: sandbox.destination) == [
                    Item(path: "a", kind: .file(contents: Array("replaced".utf8), executable: false))
                ])
        }
    }

    /// A folder entry at an earlier symlink's path, spelled as the symlink is or another way the
    /// file system takes as one, replaces the symlink with a folder, as tar does, whether it
    /// points to a folder in the destination or out of it: what's under the folder is written
    /// in it, and nothing where the symlink pointed.
    @Test(arguments: [("a", "b"), ("A", "b"), ("a", "OUTSIDE")])
    func replacesASymlinkWithAFolder(_ link: String, _ target: String) async throws {
        let sandbox = Sandbox()
        let target = target == "OUTSIDE" ? sandbox.outsideFolder.path : target
        let outside = Disk.items(under: sandbox.outsideFolder)

        try await extract(
            [
                Entry(path: link, kind: .symlink(target)),
                Entry(path: "b", kind: .directory),
                Entry(path: "a", kind: .directory),
                Entry(path: "a/f", kind: .file(Array("f".utf8))),
            ], in: sandbox
        ).get()

        #expect(
            Disk.items(under: sandbox.destination) == [
                Item(path: "a", kind: .directory), Item(path: "b", kind: .directory),
                Item(path: "a/f", kind: .file(contents: Array("f".utf8), executable: false)),
            ])
        #expect(Disk.items(under: sandbox.outsideFolder) == outside)
    }

    /// A folder entry at an earlier symlink's path below the archive's top level replaces the
    /// symlink with a folder too, and what's under the folder is written in it, where tar keeps
    /// the symlink and fails what's under it, "Cannot extract through symlink".
    @Test
    func replacesASymlinkBelowTheTopWithAFolder() async throws {
        let sandbox = Sandbox()

        try await extract(
            [
                Entry(path: "x/b", kind: .directory),
                Entry(path: "x/a", kind: .symlink("b")),
                Entry(path: "x/a", kind: .directory),
                Entry(path: "x/a/f", kind: .file(Array("f".utf8))),
            ], in: sandbox
        ).get()

        #expect(
            Disk.items(under: sandbox.destination) == [
                Item(path: "x", kind: .directory), Item(path: "x/a", kind: .directory),
                Item(path: "x/b", kind: .directory),
                Item(path: "x/a/f", kind: .file(contents: Array("f".utf8), executable: false)),
            ])
    }

    /// A folder entry through an earlier symlink out of the destination fails, and what's where
    /// it names is left as it is, a symlink there too: only a symlink in the destination is
    /// replaced by a folder.
    @Test
    func leavesASymlinkThatAFolderEntryNamesThroughASymlink() async throws {
        let sandbox = Sandbox()
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.outsideFolder.appendingPathComponent("x").path, withDestinationPath: "canary")
        let outside = Disk.items(under: sandbox.outsideFolder)

        let result = try await extract(
            [
                Entry(path: "l", kind: .symlink(sandbox.outsideFolder.path)),
                Entry(path: "l/x", kind: .directory),
            ], in: sandbox)

        #expect(!result.isSuccess, "\(result)")
        #expect(Disk.items(under: sandbox.outsideFolder) == outside)
    }

    /// A setuid executable extracts without its setuid bit.
    @Test
    func dropsSetuid() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("setuid.tar")
        let tool = sandbox.file("tool")
        FileManager.default.createFile(atPath: tool.path, contents: Data("#!/bin/sh\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o4755], ofItemAtPath: tool.path)
        try make("/usr/bin/tar", ["-cf", archive.path, "-C", sandbox.root.path, "tool"])

        try await TestExtractor.extract(archive, as: .tar, into: sandbox.destination).get()

        let mode =
            try FileManager.default.attributesOfItem(
                atPath: sandbox.destination.appendingPathComponent("tool").path)[.posixPermissions] as? Int
        #expect(mode.map { $0 & 0o4000 } == 0)
        #expect(mode.map { $0 & 0o100 } == 0o100)
    }
}

/// What's extracted gets the modes its entries have, as tar gives them to anyone but root:
/// without setuid, setgid or sticky bits, and with the umask applied.
@Suite
struct ModeTests {
    /// A folder gets its own entry's mode when that comes after an entry inside it, which made
    /// the folder first, as 7-Zip's writer puts them.
    @Test(arguments: [WriteFormat.pax, .zip, .sevenZip])
    func keepsAFolderModeAfterWhatIsInIt(_ format: WriteFormat) async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("private.archive")
        try ArchiveWriter.write(
            [
                Entry(path: "private/notes", kind: .file(Array("n".utf8))),
                Entry(path: "private", kind: .directory, permissions: 0o700),
            ],
            format: format, to: archive)

        try await TestExtractor.extract(archive, as: format.archiveFormat(), into: sandbox.destination).get()

        #expect(Disk.mode(of: "private", under: sandbox.destination) == 0o700 & ~Disk.umask())
    }

    /// A folder named by entries spelled several ways, which a Mac's file system takes as one
    /// name, gets its last entry's mode, as a folder named one way does. Its name on disk is
    /// "Docs", made for the file in it, and no entry spells it that way. Finish gave the folder
    /// each entry's mode in the order of a dictionary, which changes in each process, so it
    /// ended with the last entry's mode only once in 8 times or so.
    @Test
    func keepsTheLastModeOfAFolderSpelledSeveralWays() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("spelled.zip")
        let spellings = ["docs", "DOCS", "dOcs", "doCs", "docS", "DOcs", "dOCs", "DoCS"]
        try ArchiveWriter.write(
            [Entry(path: "Docs/f", kind: .file(Array("f".utf8)))]
                + spellings.enumerated().map { place, spelling in
                    Entry(path: spelling, kind: .directory, permissions: place == spellings.count - 1 ? 0o700 : 0o555)
                },
            format: .zip, to: archive)

        try await TestExtractor.extract(archive, as: .zip, into: sandbox.destination).get()

        #expect(Disk.mode(of: "Docs", under: sandbox.destination) == 0o700 & ~Disk.umask())
    }

    /// A folder named by entries spelled several ways, under a folder named so too, gets its
    /// last entry's mode as well, and holds what each spelling holds. Finish ordered no more
    /// than the spellings in one folder: the folder got the mode of the spelling of its parent
    /// that it finished last, in the order of a dictionary, so the last entry's only once in 8
    /// times or so.
    @Test
    func keepsTheLastModeOfAFolderSpelledSeveralWaysInOneSpelledSoToo() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("nested.zip")
        let parents = ["Top", "top", "TOP", "tOp", "toP", "TOp", "tOP", "ToP"]
        let folders = ["docs", "Docs", "DOCS", "dOcs", "doCs", "docS", "DOcs", "dOCs"]
        try ArchiveWriter.write(
            zip(parents, folders).enumerated().flatMap { place, spelling in
                let folder = spelling.0 + "/" + spelling.1
                return [
                    Entry(path: folder, kind: .directory, permissions: place == parents.count - 1 ? 0o700 : 0o555),
                    Entry(path: folder + "/f\(place)", kind: .file(Array("f".utf8))),
                ]
            },
            format: .zip, to: archive)

        try await TestExtractor.extract(archive, as: .zip, into: sandbox.destination).get()

        #expect(Disk.mode(of: "Top/docs", under: sandbox.destination) == 0o700 & ~Disk.umask())
        let files = parents.indices.map { "Top/docs/f\($0)" }
        #expect(Disk.items(under: sandbox.destination).map(\.path).sorted() == ["Top", "Top/docs"] + files)
    }

    /// A folder keeps its entry's times and mode when more is written in it after its entry.
    @Test
    func keepsAFolderTimeWhenMoreIsWrittenInIt() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("mixed.tar")
        try ArchiveWriter.write(
            [
                Entry(path: "folder/first", kind: .file(Array("1".utf8))),
                Entry(
                    path: "folder", kind: .directory, modified: 315_619_200, permissions: 0o750, created: 283_996_800),
                Entry(path: "folder/second", kind: .file(Array("2".utf8))),
            ],
            format: .paxFull, to: archive)

        try await TestExtractor.extract(archive, as: .tar, into: sandbox.destination).get()

        #expect(Disk.modificationTime(of: "folder", under: sandbox.destination) == 315_619_200)
        #expect(Disk.creationTime(of: "folder", under: sandbox.destination) == 283_996_800)
        #expect(Disk.mode(of: "folder", under: sandbox.destination) == 0o750 & ~Disk.umask())
    }

    /// A folder deeper than a path can name, past PATH_MAX, keeps its entry's times and mode.
    @Test
    func keepsAFolderTimePastTheLongestPath() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("deep.tar")
        let name = String(repeating: "d", count: 255)
        let path = [name, name, name, name, "folder"].joined(separator: "/")
        try ArchiveWriter.write(
            [
                Entry(path: path, kind: .directory, modified: 315_619_200, permissions: 0o700, created: 283_996_800),
                Entry(path: path + "/file", kind: .file(Array("f".utf8))),
            ],
            format: .paxFull, to: archive)
        #expect(sandbox.destination.path.utf8.count + path.utf8.count > Int(PATH_MAX))

        try await TestExtractor.extract(archive, as: .tar, into: sandbox.destination).get()

        #expect(Disk.modificationTime(of: path, under: sandbox.destination) == 315_619_200)
        #expect(Disk.creationTime(of: path, under: sandbox.destination) == 283_996_800)
        #expect(Disk.mode(of: path, under: sandbox.destination) == 0o700 & ~Disk.umask())
    }

    /// Files and folders lose setuid, setgid and sticky bits, and get the umask.
    @Test
    func dropsSetIDAndStickyBits() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("modes.tar")
        try ArchiveWriter.write(
            [
                Entry(path: "tool", kind: .file(Array("#!/bin/sh\n".utf8)), permissions: 0o6777),
                Entry(path: "shared", kind: .directory, permissions: 0o1777),
            ],
            format: .pax, to: archive)

        try await TestExtractor.extract(archive, as: .tar, into: sandbox.destination).get()

        let umask = Disk.umask()
        #expect(Disk.mode(of: "tool", under: sandbox.destination) == 0o777 & ~umask)
        #expect(Disk.mode(of: "shared", under: sandbox.destination) == 0o777 & ~umask)
    }

    /// Extractions at the same time leave the process's umask as it was: libarchive sets it to
    /// read it, and two at once could leave it at 0.
    @Test
    func leavesTheUmaskAsItWas() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("one.tar")
        try ArchiveWriter.write([Entry(path: "one", kind: .file(Array("1".utf8)))], format: .pax, to: archive)
        let before = Disk.umask()

        for round in 0..<200 {
            await withTaskGroup { group in
                for task in 0..<8 {
                    let destination = sandbox.file("\(round)-\(task)")
                    group.addTask {
                        try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                        _ = await Extractor.extract(archive, as: .tar, into: destination)
                    }
                }
            }
        }

        let after = Disk.umask()
        if after != before {
            // Put back for the other tests.
            Darwin.umask(mode_t(before))
        }
        #expect(after == before)
    }
}

/// What's extracted from a quarantined archive is quarantined as the archive is, so Gatekeeper
/// checks an app in a downloaded archive before it runs.
@Suite
struct QuarantineTests {
    static let value = "0083;6759f1a0;Safari;F9A1B2C3-0000-4000-8000-000000000000"

    /// Every item extracted, every folder made for one without an entry of its own, and the
    /// destination get the archive's quarantine, symlinks themselves included.
    @Test
    func quarantinesEverythingExtracted() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("download.tar.gz")
        try ArchiveWriter.write(
            [
                Entry(path: "App.app/Contents/MacOS/App", kind: .file(Array("binary".utf8), executable: true)),
                Entry(path: "App.app/Contents/Info.plist", kind: .file(Array("plist".utf8))),
                Entry(path: "folder", kind: .directory),
                Entry(path: "link", kind: .symlink("App.app")),
            ],
            format: .pax, filter: .gzip, to: archive)
        Disk.setQuarantine(Self.value, on: archive)

        try await TestExtractor.extract(archive, as: .tarGz, into: sandbox.destination).get()

        let paths = Disk.items(under: sandbox.destination).map(\.path)
        #expect(paths.count == 7)
        for path in paths + [""] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) == Array(Self.value.utf8), "\(path)")
        }
    }

    /// What's extracted through a name that differs only in case or Unicode normalization
    /// from the folder on disk, as APFS reads names, gets the quarantine: it's the same folder,
    /// but a folder's listing names it only as it was made.
    @Test
    func quarantinesWhatIsNamedAnotherWay() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("download.tar")
        let composed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        try ArchiveWriter.write(
            [
                Entry(path: "Folder/one", kind: .file(Array("1".utf8))),
                Entry(path: "folder/two", kind: .file(Array("2".utf8))),
                Entry(path: "FOLDER/three/four", kind: .file(Array("4".utf8))),
                Entry(path: composed + "/five", kind: .file(Array("5".utf8))),
                Entry(path: decomposed + "/six", kind: .file(Array("6".utf8))),
            ],
            format: .pax, to: archive)
        #expect(Array(composed.utf8) != Array(decomposed.utf8))
        Disk.setQuarantine(Self.value, on: archive)

        try await TestExtractor.extract(archive, as: .tar, into: sandbox.destination).get()

        let paths = Disk.items(under: sandbox.destination).map(\.path)
        #expect(paths.count == 8)
        for path in paths + [""] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) == Array(Self.value.utf8), "\(path)")
        }
    }

    /// A file gets the archive's quarantine, whatever quarantine the archive carries for it: in
    /// its AppleDouble metadata, which libarchive restores after it sets a file's attributes,
    /// or as an attribute of the file's, which isn't restored, as none the archive carries is.
    @Test
    func replacesAQuarantineTheArchiveCarries() async throws {
        let sandbox = Sandbox()
        let carried = "0001;5f5e1000;Archive;"
        // AppleDouble metadata with another quarantine in it, as copyfile packs a file's.
        let described = sandbox.file("described")
        let packed = sandbox.file("described.metadata")
        FileManager.default.createFile(atPath: described.path, contents: Data())
        Disk.setQuarantine(carried, on: described)
        try #require(
            copyfile(described.path, packed.path, nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_XATTR)) == 0)
        let archive = sandbox.file("download.tar")
        try ArchiveWriter.write(
            [
                Entry(path: "._described", kind: .file(Array(try Data(contentsOf: packed)))),
                Entry(path: "described", kind: .file(Array("1".utf8))),
                Entry(
                    path: "carrying", kind: .file(Array("2".utf8)),
                    attributes: ["com.apple.quarantine": Array(carried.utf8), "com.example.carried": Array("x".utf8)]),
            ],
            format: .pax, to: archive)
        Disk.setQuarantine(Self.value, on: archive)

        try await TestExtractor.extract(archive, as: .tar, into: sandbox.destination).get()

        #expect(Disk.items(under: sandbox.destination).map(\.path).sorted() == ["carrying", "described"])
        for path in ["described", "carrying"] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) == Array(Self.value.utf8), "\(path)")
        }
        let carrying = sandbox.destination.appendingPathComponent("carrying").path
        #expect(getxattr(carrying, "com.example.carried", nil, 0, 0, XATTR_NOFOLLOW) < 0)
    }

    /// A file gets the archive's quarantine when its AppleDouble metadata comes after it, as
    /// `ditto -ck` writes it in a zip: libarchive restores the metadata onto the file, with the
    /// quarantine it carries, and removes the `._` file. So does a file the metadata names
    /// another way, which a file system that ignores case finds.
    @Test(arguments: [WriteFormat.zip, .sevenZip], ["notes.txt", "NOTES.txt"])
    func replacesAQuarantineCarriedAfterTheFile(_ format: WriteFormat, named name: String) async throws {
        let sandbox = Sandbox()
        let carried = "0001;5f5e1000;Archive;"
        // AppleDouble metadata with another quarantine in it, as copyfile packs a file's.
        let described = sandbox.file("described")
        let packed = sandbox.file("described.metadata")
        FileManager.default.createFile(atPath: described.path, contents: Data())
        Disk.setQuarantine(carried, on: described)
        try #require(
            copyfile(described.path, packed.path, nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_XATTR)) == 0)
        let archive = sandbox.file("download")
        try ArchiveWriter.write(
            [
                Entry(path: "Folder/\(name)", kind: .file(Array("1".utf8))),
                Entry(path: "Folder/._notes.txt", kind: .file(Array(try Data(contentsOf: packed)))),
            ],
            format: format, to: archive)
        Disk.setQuarantine(Self.value, on: archive)

        try await TestExtractor.extract(archive, as: format.archiveFormat(), into: sandbox.destination).get()

        #expect(Disk.items(under: sandbox.destination).map(\.path).sorted() == ["Folder", "Folder/\(name)"])
        #expect(Disk.quarantine(of: "Folder/\(name)", under: sandbox.destination) == Array(Self.value.utf8))
    }

    /// An AppleDouble file's name, `._name`, names the file it describes, in its folder.
    @Test(
        arguments: [
            ("._notes.txt", "notes.txt"), ("Folder/._notes.txt", "Folder/notes.txt"), ("a/b/.__x", "a/b/_x"),
            ("Caf\u{E9}/._\u{E9}t\u{E9}", "Caf\u{E9}/\u{E9}t\u{E9}"), ("._", nil), ("Folder/._", nil),
            ("notes._txt", nil), ("Folder._/notes", nil), ("._Folder/notes", nil), (".notes", nil),
        ] as [(String, String?)])
    func namesTheFileAnAppleDoubleFileDescribes(path: String, described: String?) {
        #expect(Extraction.describedFile(by: path) == described)
    }

    /// A compressed file's output is quarantined as the file is.
    @Test
    func quarantinesACompressedFile() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("tool.gz")
        try ArchiveWriter.write(
            [Entry(path: "data", kind: .file(Array("binary".utf8)))], format: .raw, filter: .gzip,
            to: archive)
        Disk.setQuarantine(Self.value, on: archive)

        try await TestExtractor.extract(archive, as: .gzip, into: sandbox.destination).get()

        #expect(
            Disk.quarantine(sandbox.destination.appendingPathComponent("tool"))
                == Array(Self.value.utf8))
    }

    /// When an entry ends the extraction, what was extracted before it is quarantined too.
    @Test
    func quarantinesWhatAFailedExtractionLeaves() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("partly.tar")
        try ArchiveWriter.write(
            [
                Entry(path: "first/kept", kind: .file(Array("kept".utf8))),
                Entry(path: "../escaped", kind: .file(Array("x".utf8))),
            ],
            format: .pax, to: archive)
        Disk.setQuarantine(Self.value, on: archive)

        let result = await TestExtractor.extract(archive, as: .tar, into: sandbox.destination)

        #expect(result.failure == .unsafePath("../escaped"))
        for path in ["first", "first/kept"] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) == Array(Self.value.utf8), "\(path)")
        }
    }

    /// An entry whose name is longer than the 255 bytes a name can have fails the extraction,
    /// and is left out of what's quarantined, as an item that isn't there is: the 16 folders
    /// extracted before it are quarantined. Finish walks them in the order of a dictionary,
    /// which changes in each process. When the name failed Finish, it left out the folders
    /// after the name in that order, nearly every time some of them.
    @Test
    func quarantinesWhatALongNameLeaves() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("long.zip")
        let folders = (0..<16).map { "folder\($0)" }
        let name = String(repeating: "x", count: 256)
        try ArchiveWriter.write(
            folders.map { Entry(path: $0, kind: .directory) } + [Entry(path: name, kind: .file(Array("x".utf8)))],
            format: .zip, to: archive)
        Disk.setQuarantine(Self.value, on: archive)

        let result = await TestExtractor.extract(archive, as: .zip, into: sandbox.destination)

        if case .unwritable(let path, _)? = result.failure {
            #expect(path == name)
        } else {
            Issue.record("Ended otherwise: \(result)")
        }
        for path in folders + [""] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) == Array(Self.value.utf8), "\(path)")
        }
    }

    /// An item Finish can't quarantine, as one its owner made immutable, fails it, but doesn't
    /// stop it: the 16 other items are quarantined, and so is what's in that item, a folder it
    /// can still enter. When the first failure ended Finish, it never entered the folder, and
    /// left out the items after it in the order of a dictionary, which changes in each process.
    @Test
    func quarantinesPastAnItemThatFails() throws {
        let sandbox = Sandbox()
        let destination = sandbox.destination
        let others = (0..<16).map { "other\($0)" }
        for name in others + ["locked"] {
            try FileManager.default.createDirectory(
                at: destination.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        let locked = destination.appendingPathComponent("locked")
        FileManager.default.createFile(atPath: locked.appendingPathComponent("inside").path, contents: nil)
        try #require(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(locked.path, 0) }

        let result = Finish.apply(
            quarantine: Array(Self.value.utf8), folders: [:], to: Set(others + ["locked", "locked/inside"]),
            under: destination.path)

        #expect(result.failure == .unquarantined(path: locked.path, errno: EPERM))
        for path in others + ["locked/inside", ""] {
            #expect(Disk.quarantine(of: path, under: destination) == Array(Self.value.utf8), "\(path)")
        }
        #expect(Disk.quarantine(of: "locked", under: destination) == nil)
    }

    /// A folder named by entries spelled several ways, which a Mac's file system takes as one
    /// name, is quarantined, as a folder named one way is. Its first entry, "Docs", made it,
    /// and each other gives it a mode its owner can't write. Finish read the status of "Docs"
    /// before it finished any spelling: when it finished another first, the status still said
    /// the folder could be written, so it gave the folder no write for the quarantine, and the
    /// extraction failed, nearly every time.
    @Test
    func quarantinesAFolderSpelledSeveralWays() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("spelled.zip")
        let spellings = ["docs", "DOCS", "dOcs", "doCs", "docS", "DOcs", "dOCs"]
        try ArchiveWriter.write(
            [Entry(path: "Docs", kind: .directory, permissions: 0o755)]
                + spellings.map { Entry(path: $0, kind: .directory, permissions: 0o555) },
            format: .zip, to: archive)
        Disk.setQuarantine(Self.value, on: archive)

        try await TestExtractor.extract(archive, as: .zip, into: sandbox.destination).get()

        #expect(Disk.mode(of: "Docs", under: sandbox.destination) == 0o555 & ~Disk.umask())
        Disk.makeWritable(sandbox.destination)
        for path in ["Docs", ""] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) == Array(Self.value.utf8), "\(path)")
        }
    }

    /// What's in a folder spelled several ways is quarantined, whichever spelling it's under.
    /// Finish makes the spellings of a folder one, and a name under several of them one too,
    /// in turn: here "inner" is under "Docs" and under "docs", with "x" in it under "Docs" and
    /// "sub" under "docs". Kept under one spelling, "inner" would leave the other folder in it
    /// without the quarantine.
    @Test
    func quarantinesWhatIsUnderEachSpellingOfAFolder() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("spelled.zip")
        try ArchiveWriter.write(
            [
                Entry(path: "Docs/inner/x/f", kind: .file(Array("f".utf8))),
                Entry(path: "docs/inner/sub/g", kind: .file(Array("g".utf8))),
            ],
            format: .zip, to: archive)
        Disk.setQuarantine(Self.value, on: archive)

        try await TestExtractor.extract(archive, as: .zip, into: sandbox.destination).get()

        let paths = ["", "Docs", "Docs/inner", "Docs/inner/x", "Docs/inner/x/f", "Docs/inner/sub", "Docs/inner/sub/g"]
        for path in paths {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) == Array(Self.value.utf8), "\(path)")
        }
    }

    /// Items their owner can't write, or a folder they can't enter, are quarantined too, and
    /// keep their modes.
    @Test
    func quarantinesItemsTheOwnerCannotWrite() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("modes.tar")
        let modes = ["read-only": 0o444, "no access": 0o000, "locked": 0o555, "locked/inside": 0o400, "shut": 0o000]
        try ArchiveWriter.write(
            [
                Entry(path: "read-only", kind: .file(Array("r".utf8)), permissions: 0o444),
                Entry(path: "no access", kind: .file(Array("n".utf8)), permissions: 0o000),
                Entry(path: "locked", kind: .directory, permissions: 0o555),
                Entry(path: "locked/inside", kind: .file(Array("i".utf8)), permissions: 0o400),
                Entry(path: "shut", kind: .directory, permissions: 0o000),
            ],
            format: .pax, to: archive)
        Disk.setQuarantine(Self.value, on: archive)

        try await TestExtractor.extract(archive, as: .tar, into: sandbox.destination).get()

        let umask = Disk.umask()
        for (path, mode) in modes where !path.hasPrefix("locked/") {
            #expect(Disk.mode(of: path, under: sandbox.destination) == mode & ~umask, "\(path)")
        }
        Disk.makeWritable(sandbox.destination)
        for path in modes.keys {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) == Array(Self.value.utf8), "\(path)")
        }
    }

    /// Items deeper than a path can name, past PATH_MAX, are quarantined too.
    @Test
    func quarantinesPastTheLongestPath() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("deep.tar")
        let name = String(repeating: "d", count: 255)
        let path = [name, name, name, name, "file"].joined(separator: "/")
        try ArchiveWriter.write([Entry(path: path, kind: .file(Array("deep".utf8)))], format: .pax, to: archive)
        Disk.setQuarantine(Self.value, on: archive)
        #expect(sandbox.destination.path.utf8.count + path.utf8.count > Int(PATH_MAX))

        try await TestExtractor.extract(archive, as: .tar, into: sandbox.destination).get()

        let items = Disk.items(under: sandbox.destination)
        #expect(items.contains(Item(path: path, kind: .file(contents: Array("deep".utf8), executable: false))))
        for item in items {
            #expect(
                Disk.quarantine(of: item.path, under: sandbox.destination) == Array(Self.value.utf8),
                "\(item.path.count)")
        }
    }

    /// An archive that isn't quarantined puts no quarantine on what it extracts.
    @Test
    func quarantinesNothingFromAnArchiveThatIsNot() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("local.zip")
        try ArchiveWriter.write(
            [Entry(path: "a/b.txt", kind: .file(Array("b".utf8)))], format: .zip, to: archive)

        try await TestExtractor.extract(archive, as: .zip, into: sandbox.destination).get()

        for path in ["", "a", "a/b.txt"] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) == nil)
        }
    }
}

/// Cancelling the task that extracts ends the extraction.
@Suite
struct CancellationTests {
    /// A task cancelled before it extracts extracts nothing.
    @Test
    func extractsNothingWhenCancelledFirst() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("a.zip")
        try ArchiveWriter.write(
            [Entry(path: "a.txt", kind: .file(Array("a".utf8)))], format: .zip, to: archive)
        let destination = sandbox.destination

        let task = Task {
            await TestExtractor.extract(archive, as: .zip, into: destination)
        }
        task.cancel()

        #expect(await task.value.failure == .cancelled)
        #expect(Disk.items(under: destination).isEmpty)
    }
}

/// An extraction reads its archive from the path it's given.
@Suite(.timeLimit(.minutes(1)))
struct SourceTests {
    /// An archive whose path is empty fails as unreadable, whatever its format, and nothing is
    /// written: libarchive, given an empty path, reads standard input, which isn't the archive.
    @Test
    func failsOnAnEmptyPath() async throws {
        let sandbox = Sandbox()
        let source = try #require(URL(string: "file:"))
        try #require(source.path.isEmpty)

        for format in [ArchiveFormat.zip, .gzip] {
            let result = await TestExtractor.extract(source, as: format, into: sandbox.destination)
            #expect(result.failure?.kind == "unreadable", "\(format.identifier): \(result)")
        }
        #expect(Disk.items(under: sandbox.destination).isEmpty)
    }
}

/// An extraction needs a folder to extract into.
@Suite
struct DestinationTests {
    @Test
    func failsWithoutADestination() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("a.zip")
        try ArchiveWriter.write(
            [Entry(path: "a.txt", kind: .file(Array("a".utf8)))], format: .zip, to: archive)
        let missing = sandbox.file("missing")

        let result = await TestExtractor.extract(archive, as: .zip, into: missing)

        #expect(result.failure == .noDestination(missing.path))
    }

    /// The destination's path may run through a symlink, as /var does to /private/var.
    @Test
    func followsSymlinksToTheDestination() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("a.zip")
        try ArchiveWriter.write(
            [Entry(path: "a.txt", kind: .file(Array("a".utf8)))], format: .zip, to: archive)
        let link = sandbox.file("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sandbox.destination)

        try await TestExtractor.extract(archive, as: .zip, into: link).get()

        #expect(Disk.items(under: sandbox.destination).map(\.path) == ["a.txt"])
    }
}

/// Hard links, which ArchiveKit makes itself, as libarchive makes them, at any depth.
@Suite
struct HardlinkTests {
    static let deep = Array(repeating: String(repeating: "d", count: 255), count: 4).joined(separator: "/")
    static let deeper = Array(repeating: String(repeating: "e", count: 255), count: 4).joined(separator: "/")

    /// Extracts `entries`, written as pax, and checks nothing outside the destination changed.
    func extract(
        _ entries: [Entry],
        in sandbox: Sandbox,
        quarantined: Bool = false,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> Result<Void, ArchiveError> {
        let archive = sandbox.file("links.tar")
        try ArchiveWriter.write(entries, format: .pax, to: archive)
        if quarantined {
            Disk.setQuarantine(QuarantineTests.value, on: archive)
        }
        let before = sandbox.outside()

        let result = await TestExtractor.extract(archive, as: .tar, into: sandbox.destination)

        #expect(sandbox.outside() == before, sourceLocation: sourceLocation)
        return result
    }

    func expectLinked(
        _ link: String, _ target: String, under sandbox: Sandbox,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let identity = Disk.identity(of: link, under: sandbox.destination)
        #expect(identity != nil, sourceLocation: sourceLocation)
        #expect(identity == Disk.identity(of: target, under: sandbox.destination), sourceLocation: sourceLocation)
    }

    /// A hard link to or from a path longer than PATH_MAX is made, its missing folders too, and
    /// they're quarantined with the rest.
    @Test(arguments: [("link", deep + "/file"), (deeper + "/link", "file"), (deeper + "/link", deep + "/file")])
    func linksPastTheLongestPath(_ link: String, _ target: String) async throws {
        let sandbox = Sandbox()

        let result = try await extract(
            [Entry(path: target, kind: .file(Array("deep".utf8))), Entry(path: link, kind: .hardlink(target))],
            in: sandbox, quarantined: true)

        #expect(result.failure == nil)
        expectLinked(link, target, under: sandbox)
        var folder = ""
        for name in link.split(separator: "/") {
            folder += (folder.isEmpty ? "" : "/") + name
            #expect(Disk.quarantine(of: folder, under: sandbox.destination) != nil)
        }
    }

    /// What's at a hard link's path is replaced: a file, a symlink out of the destination,
    /// which nothing is written through, or an empty folder. A file where one of its folders
    /// goes isn't: see failsAnEntryUnderAFile.
    @Test(arguments: [
        Entry(path: "b", kind: .file(Array("b".utf8))),
        Entry(path: "b", kind: .symlink("../../../../../outside/canary")),
        Entry(path: "b", kind: .directory),
    ])
    func replacesWhatIsInTheWay(_ inTheWay: Entry) async throws {
        let sandbox = Sandbox()

        let result = try await extract(
            [Entry(path: "a", kind: .file(Array("a".utf8))), inTheWay, Entry(path: "b", kind: .hardlink("a"))],
            in: sandbox)

        #expect(result.failure == nil)
        expectLinked("b", "a", under: sandbox)
    }

    /// A folder with something in it, at a hard link's path, stays, and the link fails.
    @Test
    func failsOverAFolderThatIsNotEmpty() async throws {
        let sandbox = Sandbox()

        let result = try await extract(
            [
                Entry(path: "a", kind: .file(Array("a".utf8))),
                Entry(path: "b/x", kind: .file(Array("x".utf8))),
                Entry(path: "b", kind: .hardlink("a")),
            ], in: sandbox)

        guard case .unwritable("b", _) = result.failure else {
            Issue.record("Expected .unwritable(b), got \(result)")
            return
        }
        #expect(Disk.items(under: sandbox.destination).contains { $0.path == "b/x" })
    }

    /// A hard link in a folder already there, which its owner can write and enter but not read,
    /// is made, as tar makes it, and the folder keeps its mode. One its owner can't enter fails.
    @Test(arguments: [(0o300 as mode_t, true), (0o600, false)])
    func linksInAFolderItCanEnter(_ mode: mode_t, _ links: Bool) async throws {
        let sandbox = Sandbox()
        let shared = sandbox.destination.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
        try #require(chmod(shared.path, mode) == 0)
        defer { chmod(shared.path, 0o700) }

        let result = try await extract(
            [
                Entry(path: "shared/a", kind: .file(Array("a".utf8))),
                Entry(path: "shared/0", kind: .hardlink("shared/a")),
            ], in: sandbox)

        #expect(result.isSuccess == links, "\(result)")
        #expect(Disk.mode(of: "shared", under: sandbox.destination) == Int(mode))
        if links {
            chmod(shared.path, 0o700)
            expectLinked("shared/0", "shared/a", under: sandbox)
        }
    }

    /// A hard link to itself leaves the file as it is: replacing it would remove it.
    @Test
    func leavesALinkToItself() async throws {
        let sandbox = Sandbox()

        let result = try await extract(
            [Entry(path: "a", kind: .file(Array("a".utf8))), Entry(path: "a", kind: .hardlink("a"))], in: sandbox)

        #expect(result.failure == nil)
        #expect(
            Disk.items(under: sandbox.destination) == [
                Item(path: "a", kind: .file(contents: Array("a".utf8), executable: false))
            ])
    }

    /// An entry under a file fails, a hard link as a file, a folder or a symlink does, as tar
    /// fails it: "Not a directory". The file isn't replaced by a folder, and stays as it is.
    @Test(arguments: [Entry.Kind.hardlink("a"), .file(Array("c".utf8)), .directory, .symlink("a")])
    func failsAnEntryUnderAFile(_ kind: Entry.Kind) async throws {
        let sandbox = Sandbox()

        let result = try await extract(
            [
                Entry(path: "a", kind: .file(Array("a".utf8))),
                Entry(path: "b", kind: .file(Array("b".utf8))),
                Entry(path: "b/c", kind: kind),
            ], in: sandbox)

        #expect(result.failure?.kind == "unwritable", "\(result)")
        #expect(
            Disk.items(under: sandbox.destination).contains(
                Item(path: "b", kind: .file(contents: Array("b".utf8), executable: false))))
    }

    /// A hard link to a file reached through a symlink out of the destination, or at a path
    /// through one, fails: nothing outside is linked to or written.
    @Test(arguments: [("link", "s/canary"), ("s/link", "a")])
    func refusesGoingThroughASymlink(_ link: String, _ target: String) async throws {
        let sandbox = Sandbox()

        let result = try await extract(
            [
                Entry(path: "a", kind: .file(Array("a".utf8))),
                Entry(path: "s", kind: .symlink(sandbox.outsideFolder.path)),
                Entry(path: link, kind: .hardlink(target)),
            ], in: sandbox)

        guard case .unwritable(let failed, _) = result.failure else {
            Issue.record("Expected .unwritable, got \(result)")
            return
        }
        #expect(failed == link)
    }

    /// A hard link to a symlink links to the symlink itself, as linkat makes it.
    @Test
    func linksToASymlinkItself() async throws {
        let sandbox = Sandbox()

        let result = try await extract(
            [Entry(path: "s", kind: .symlink(sandbox.canary.path)), Entry(path: "link", kind: .hardlink("s"))],
            in: sandbox)

        #expect(result.failure == nil)
        expectLinked("link", "s", under: sandbox)
        #expect(
            Disk.items(under: sandbox.destination).contains(
                Item(path: "link", kind: .symlink(target: sandbox.canary.path))))
    }

    /// A hard link that carries data, as pax allows, writes it into the linked file, which
    /// gets the link's mode and time, as macOS's tar extracts it.
    @Test
    func writesTheDataAHardLinkCarries() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("data.tar")
        try RawTar.write(
            [
                RawTar.Member(name: "a", type: "0", mode: 0o644, modified: 1_000_000_000, data: Array("old".utf8)),
                RawTar.Member(
                    name: "link", type: "1", linkName: "a", mode: 0o600, modified: 1_200_000_000,
                    data: Array("fresh".utf8), pax: ["size": "5"]),
            ], to: archive)
        let byTar = sandbox.file("by-tar")
        try FileManager.default.createDirectory(at: byTar, withIntermediateDirectories: true)
        try make("/usr/bin/tar", ["-xf", archive.path, "-C", byTar.path])

        let result = await TestExtractor.extract(archive, as: .tar, into: sandbox.destination)

        #expect(result.failure == nil)
        expectLinked("link", "a", under: sandbox)
        #expect(Disk.items(under: sandbox.destination) == Disk.items(under: byTar))
        #expect(
            FileManager.default.contents(atPath: sandbox.destination.appendingPathComponent("a").path)
                == Data("fresh".utf8))
        #expect(Disk.mode(of: "a", under: sandbox.destination) == Disk.mode(of: "a", under: byTar))
        #expect(Disk.mode(of: "a", under: sandbox.destination) == 0o600 & ~Disk.umask())
        #expect(Disk.modificationTime(of: "a", under: sandbox.destination) == 1_200_000_000)
    }

    /// A hard link in folders deeper than the walk that finishes them keeps open is made, and it
    /// and every folder it's in are quarantined. A folder entry among the folders the walk
    /// closed, and opened again on its way back up, gets its mode and time. When the walk
    /// called itself for each folder, it ran out of stack 117 folders down, in a debug build in
    /// this process.
    @Test
    func finishesFoldersDeeperThanItKeepsOpen() async throws {
        let sandbox = Sandbox()
        let names = Array(repeating: "d", count: Finish.openFolders + 64)
        let folder = names.prefix(32).joined(separator: "/")
        let link = names.joined(separator: "/") + "/link"

        let result = try await extract(
            [
                Entry(path: folder, kind: .directory, modified: 315_619_200, permissions: 0o500),
                Entry(path: "file", kind: .file(Array("deep".utf8))),
                Entry(path: link, kind: .hardlink("file")),
            ],
            in: sandbox, quarantined: true)

        #expect(result.failure == nil)
        expectLinked(link, "file", under: sandbox)
        var path = ""
        for (depth, name) in link.split(separator: "/").enumerated() {
            path += (path.isEmpty ? "" : "/") + name
            #expect(Disk.quarantine(of: path, under: sandbox.destination) != nil, "\(depth + 1) down")
        }
        #expect(Disk.mode(of: folder, under: sandbox.destination) == 0o500 & ~Disk.umask())
        #expect(Disk.modificationTime(of: folder, under: sandbox.destination) == 315_619_200)
    }
}

/// Extracting in a helper process, as the app does, which can be ended whatever it's doing. A
/// helper that hangs is a script that never answers: no archive is known to hang libarchive.
/// Nothing here waits for time to pass: the helper is timed by a clock the test moves. The
/// time limit only fails a test that would otherwise wait for good.
@Suite(.timeLimit(.minutes(1)))
struct ProcessTests {
    /// A helper made of `script`, which gets the helper's arguments: $4 is the destination.
    func helper(_ script: String, in sandbox: Sandbox) throws -> URL {
        let helper = sandbox.file("helper-\(UUID().uuidString)")
        try ("#!/bin/sh\n" + script + "\n").write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        return helper
    }

    func archive(in sandbox: Sandbox, quarantined: Bool = false) throws -> URL {
        let archive = sandbox.file("a.zip")
        try ArchiveWriter.write([Entry(path: "a.txt", kind: .file(Array("a".utf8)))], format: .zip, to: archive)
        if quarantined {
            Disk.setQuarantine(QuarantineTests.value, on: archive)
        }
        return archive
    }

    /// How much of the archive a helper says it has read is told as a share of the archive's
    /// size, never past all of it; an alive message without it tells none.
    @Test
    func tellsHowMuchOfTheArchiveTheHelperRead() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("a.zip")
        try Data(count: 1000).write(to: archive)
        let helper = try helper(#"printf 'a\000a250\000a\000a1000\000a2000\000f\000'"#, in: sandbox)
        let told = Mutex<[Double]>([])

        let result = await ExtractionProcess.extract(
            archive, as: .zip, into: sandbox.destination, helper: helper,
            onProgress: { fraction in told.withLock { $0.append(fraction) } })

        #expect(result.failure == nil)
        #expect(told.withLock { $0 } == [0.25, 1, 1])
    }

    /// The helper's pipes are closed in any process the app starts, so none can hold them open.
    @Test
    func makesPipesNoOtherProcessGets() throws {
        var ends: [Int32] = [-1, -1]
        try #require(ExtractionProcess.makePipe(&ends) == 0)
        defer { ends.forEach { close($0) } }

        for end in ends {
            #expect(fcntl(end, F_GETFD) & FD_CLOEXEC != 0, "\(end)")
        }
    }

    /// Cancelling an extraction whose helper doesn't answer ends it, cancelled, once it has had
    /// half a second to stop, by the clock: not when it ends, as it never does, nor once it has
    /// stalled, as the clock moves only half a second.
    @Test
    func cancelsAHelperThatDoesNotAnswer() async throws {
        let sandbox = Sandbox()
        let run = try ScriptedExtraction(of: try archive(in: sandbox), in: sandbox)
        var told = run.told.makeAsyncIterator()
        try run.say(.entry("a"))
        #expect(await told.next() == .entry("a"))

        await run.cancel()
        await run.advance(by: Watch.grace)

        #expect(await run.ended.failure == .cancelled)
    }

    /// A helper that closes its output and goes on running is ended once the extraction is
    /// cancelled, within half a second, as any helper is: the app doesn't wait for it to end
    /// by itself. Past the time limit, the test ends the helper, as the app didn't.
    @Test
    func endsAHelperThatClosesItsOutput() async throws {
        let sandbox = Sandbox()
        let pid = sandbox.file("pid")
        let helper = try helper("echo $$ > '\(pid.path)'\nexec 1>&-\nexec /bin/sleep 600", in: sandbox)
        let archive = try archive(in: sandbox)
        let destination = sandbox.destination
        let extraction = Task {
            await ExtractionProcess.extract(archive, as: .zip, into: destination, helper: helper)
        }
        extraction.cancel()

        let result = await withTaskCancellationHandler {
            await extraction.value
        } onCancel: {
            let text = (try? String(contentsOf: pid, encoding: .utf8)) ?? ""
            if let process = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                kill(process, SIGKILL)
            }
        }

        #expect(result.failure == .cancelled)
    }

    /// A helper that closes its output and goes on running, and isn't cancelled, is ended as
    /// stalled once it has said nothing for the time it may be silent, as any helper is. It
    /// sleeps 5 seconds, so one the app doesn't end ends by itself, and fails the test.
    @Test
    func endsAHelperThatClosesItsOutputAsStalled() async throws {
        let sandbox = Sandbox()
        let helper = try helper("exec 1>&-\nexec /bin/sleep 5", in: sandbox)
        let archive = try archive(in: sandbox)

        let result = await ExtractionProcess.extract(
            archive, as: .zip, into: sandbox.destination, helper: helper, stalledAfter: .milliseconds(200))

        #expect(result.failure == .stalled)
    }

    /// A helper that says nothing for the 30 seconds it may be silent, by the clock, is ended,
    /// stalled, and what it said it wrote and the destination get the archive's quarantine,
    /// which it didn't give them.
    @Test
    func endsAStalledHelper() async throws {
        let sandbox = Sandbox()
        let run = try ScriptedExtraction(of: try archive(in: sandbox, quarantined: true), in: sandbox)
        var told = run.told.makeAsyncIterator()
        let written = sandbox.destination.appendingPathComponent("written")
        FileManager.default.createFile(atPath: written.path, contents: nil)
        try run.say(.entry("written"))
        #expect(await told.next() == .entry("written"))

        await run.advance(by: .seconds(30))

        #expect(await run.ended.failure == .stalled)
        #expect(Disk.items(under: sandbox.destination).map(\.path) == ["written"])
        for path in ["written", ""] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) != nil, "\(path.debugDescription)")
        }
    }

    /// A helper ended before it finished may have told of an entry 10,000 folders deep, as a
    /// hostile archive's, and written only the first folders of it. The app quarantines those,
    /// and leaves out the rest, which isn't there. When Finish called itself for each folder,
    /// the app ran out of the stack of the thread that watches the helper 445 folders down, in a
    /// debug build, and crashed.
    @Test
    func quarantinesWhatAnEndedHelperToldHoweverDeep() async throws {
        let sandbox = Sandbox()
        let run = try ScriptedExtraction(of: try archive(in: sandbox, quarantined: true), in: sandbox)
        var told = run.told.makeAsyncIterator()
        try FileManager.default.createDirectory(
            at: sandbox.destination.appendingPathComponent("d/d/d"), withIntermediateDirectories: true)
        let deep = Array(repeating: "d", count: 10_000).joined(separator: "/") + "/file"
        try run.say(.entry(deep))
        #expect(await told.next() == .entry(deep))

        await run.advance(by: .seconds(30))

        #expect(await run.ended.failure == .stalled)
        #expect(Disk.items(under: sandbox.destination).map(\.path).sorted() == ["d", "d/d", "d/d/d"])
        for path in ["", "d", "d/d", "d/d/d"] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) != nil, "\(path.debugDescription)")
        }
    }

    /// A helper gone wrong that tells paths out of the destination gets nothing outside it
    /// quarantined once it ends, and the app isn't told of them: only of what's under it.
    @Test
    func quarantinesNothingOutsideWhatAnEndedHelperTold() async throws {
        let sandbox = Sandbox()
        let run = try ScriptedExtraction(of: try archive(in: sandbox, quarantined: true), in: sandbox)
        var told = run.told.makeAsyncIterator()
        try FileManager.default.createDirectory(
            at: sandbox.destination.appendingPathComponent("a"), withIntermediateDirectories: false)
        for path in ["..", "a/../..", "/a", "a/", "./a", "a"] {
            try run.say(.entry(path))
        }
        #expect(await told.next() == .entry("a"))
        try run.end()
        _ = await run.ended

        #expect(Disk.quarantine(sandbox.destination.deletingLastPathComponent()) == nil)
        #expect(Disk.quarantine(of: "a", under: sandbox.destination) != nil)
        #expect(Disk.quarantine(sandbox.destination) != nil)
    }

    /// A helper that says it's alive is waited for however long it takes, as the time it may be
    /// silent is counted from what it last said: here five times that time, as it says it's
    /// alive each time just before it would have stalled.
    @Test
    func waitsForAHelperThatIsAlive() async throws {
        let sandbox = Sandbox()
        let run = try ScriptedExtraction(of: try archive(in: sandbox), in: sandbox)
        var told = run.told.makeAsyncIterator()

        for _ in 0..<5 {
            try run.say(.alive(read: 0))
            // Not told once the helper has been ended.
            #expect(await told.next() == .progress(0))
            await run.advance(by: .seconds(30) - .nanoseconds(1))
        }
        try run.say(.finished(nil))
        try run.end()

        #expect(await run.ended.failure == nil)
    }

    /// A helper that says it's finished and doesn't end is ended once it has said nothing for
    /// 30 seconds, by the clock, and the extraction is what it said.
    @Test
    func endsAHelperThatDoesNotEndOnceFinished() async throws {
        let sandbox = Sandbox()
        let run = try ScriptedExtraction(of: try archive(in: sandbox), in: sandbox)
        var told = run.told.makeAsyncIterator()
        // The entry after "f" tells the test the app has read "f".
        try run.say(.finished(nil), .entry("after"))
        #expect(await told.next() == .entry("after"))

        await run.advance(by: .seconds(30))

        #expect(await run.ended.failure == nil)
    }

    /// Cancelling an extraction whose helper has said it's finished and doesn't end ends it,
    /// cancelled, once it has had half a second to stop, by the clock: not once it has stalled.
    @Test
    func cancelsAHelperThatDoesNotEndOnceFinished() async throws {
        let sandbox = Sandbox()
        let run = try ScriptedExtraction(of: try archive(in: sandbox), in: sandbox)
        var told = run.told.makeAsyncIterator()
        try run.say(.finished(nil), .entry("after"))
        #expect(await told.next() == .entry("after"))

        await run.cancel()
        await run.advance(by: Watch.grace)

        #expect(await run.ended.failure == .cancelled)
    }

    /// The extraction ends once its helper has, though a process the helper started keeps its
    /// pipe open. Its clock never moves, so it ends only as it hears the helper end: it can't
    /// stall.
    @Test
    func endsOnceTheHelperHasThoughItsPipeIsHeld() async throws {
        let sandbox = Sandbox()
        let archive = try archive(in: sandbox)
        // The sleep holds the helper's standard output after the helper ends, and says where it
        // is, so the test can end it.
        let helper = try helper(#"/bin/sleep 60 & echo $! > "$4-sleeper"; printf 'f\000'"#, in: sandbox)

        let result = await ExtractionProcess.extract(
            archive, as: .zip, into: sandbox.destination, helper: helper, clock: ManualClock())

        let sleeper = try String(contentsOfFile: sandbox.destination.path + "-sleeper", encoding: .utf8)
        if let pid = pid_t(sleeper.trimmingCharacters(in: .whitespacesAndNewlines)) {
            kill(pid, SIGKILL)
        }
        #expect(result.failure == nil)
    }

    /// A helper that ends without saying how the extraction went fails it, saying so.
    @Test
    func failsWhenTheHelperEndsUnexpectedly() async throws {
        let sandbox = Sandbox()

        let result = await ExtractionProcess.extract(
            try archive(in: sandbox), as: .zip, into: sandbox.destination, helper: try helper("exit 3", in: sandbox))

        #expect(result.failure == .processEnded("it exited with status 3."))
    }

    /// A helper that can't start fails the extraction, saying so, and extracts nothing.
    @Test
    func failsWhenTheHelperIsMissing() async throws {
        let sandbox = Sandbox()

        let result = await ExtractionProcess.extract(
            try archive(in: sandbox), as: .zip, into: sandbox.destination, helper: sandbox.file("missing"))

        guard case .processEnded = result.failure else {
            Issue.record("Expected .processEnded, got \(result)")
            return
        }
        #expect(Disk.items(under: sandbox.destination).isEmpty)
    }

    /// The helper extracts what the app would, and tells it each entry, in the order written.
    @Test
    func extractsAndTellsEachEntry() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("a.tar")
        try ArchiveWriter.write(
            [
                Entry(path: "a", kind: .directory),
                Entry(path: "a/b.txt", kind: .file(Array("b".utf8))),
                Entry(path: "c\nd", kind: .file(Array("c".utf8))),
            ], format: .pax, to: archive)
        let told = Mutex<[String]>([])

        let result = await ExtractionProcess.extract(
            archive, as: .tar, into: sandbox.destination, helper: TestExtractor.helper,
            onEntry: { path in told.withLock { $0.append(path) } })

        #expect(result.failure == nil)
        #expect(told.withLock { $0 } == ["a", "a/b.txt", "c\nd"])
        #expect(Disk.items(under: sandbox.destination).map(\.path).sorted() == ["a", "a/b.txt", "c\nd"])
    }

    /// A helper that finishes folders once libarchive is done, quarantining each and giving it
    /// its mode and times, says it's alive while it does, so the app doesn't end it as stalled.
    /// It runs in the test's process, with a clock that moves a quarter second each time it's
    /// read, so each time it may say it's alive, it's due to.
    @Test
    func saysItIsAliveWhileItFinishes() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("folders.tar")
        try ArchiveWriter.write(
            (0..<3).map { Entry(path: "top/\($0)", kind: .directory, modified: 1_200_000_000) }, format: .pax,
            to: archive)
        Disk.setQuarantine(QuarantineTests.value, on: archive)
        var input: [Int32] = [-1, -1]
        var output: [Int32] = [-1, -1]
        try #require(ExtractionProcess.makePipe(&input) == 0)
        try #require(ExtractionProcess.makePipe(&output) == 0)
        var go: UInt8 = 1
        try #require(write(input[1], &go, 1) == 1)

        // Read to its end, which comes once the test closes the write end, on a thread of its
        // own, so none of the tests' threads waits on it.
        let reading = FileHandle(fileDescriptor: output[0], closeOnDealloc: true)
        async let told = withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: (try? reading.readToEnd()) ?? Data())
            }
        }
        let arguments = [
            "helper", ExtractionProcess.argument, archive.path, ArchiveFormat.tar.identifier,
            sandbox.destination.path,
        ]
        let (request, telling) = (input[0], output[1])
        let status = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(
                    returning: ExtractionProcess.serve(
                        arguments, input: request, output: telling, clock: ManualClock(step: .milliseconds(250))))
            }
        }
        close(telling)
        // Closed, the input ends serve's thread that reads it. Its read end stays open: closed
        // under that thread, its number could be another test's file by the time it reads it.
        close(input[1])

        var messages: [ExtractionProcess.Message?] = []
        var reader = ExtractionProcess.Reader()
        reader.read(Array(await told)[...]) { messages.append($0) }
        #expect(status == EX_OK)
        #expect(messages.last == .finished(nil))
        let lastEntry = try #require(messages.lastIndex { if case .entry(_) = $0 { true } else { false } })
        #expect(messages[lastEntry...].contains(.alive(read: nil)), "\(messages[lastEntry...])")
        let last = "top/2"
        #expect(Disk.modificationTime(of: last, under: sandbox.destination) == 1_200_000_000)
        #expect(Disk.quarantine(of: last, under: sandbox.destination) != nil)
    }

    /// A helper whose app goes away while it reads a header, as a quit or a crash takes the
    /// pipe it tells the app on, is cancelled rather than ended by SIGPIPE when it next tells
    /// the app something: it still quarantines what it wrote and gives its folders their times.
    /// Its input stays open, so nothing else cancels it. The archive is a FIFO, so the helper
    /// waits in that header read until the test, having closed the pipe, writes the rest of it.
    @Test
    func finishesWhenTheAppGoesAway() async throws {
        let sandbox = Sandbox()
        let tar = try ArchiveWriter.bytes(
            [
                Entry(path: "dir", kind: .directory, modified: 1_200_000_000),
                Entry(path: "dir/a.txt", kind: .file(Array("a".utf8))),
                // Enough for each of libarchive's readers to read ahead what it looks for.
                Entry(path: "dir/pad.bin", kind: .file([UInt8](repeating: 0, count: 128 * 1024))),
                Entry(path: "dir/b.txt", kind: .file(Array("b".utf8))),
            ], format: .pax, in: sandbox)
        let rest = try #require(tar.firstRange(of: Array("dir/b.txt".utf8))).lowerBound
        let archive = sandbox.file("a.tar")
        try #require(mkfifo(archive.path, 0o644) == 0)
        Disk.setQuarantine(QuarantineTests.value, on: archive)

        let input = Pipe()
        let output = Pipe()
        let helper = Process()
        helper.executableURL = TestExtractor.helper
        helper.arguments = [
            ExtractionProcess.argument, archive.path, ArchiveFormat.tar.identifier, sandbox.destination.path,
        ]
        helper.environment = [:]
        helper.standardInput = input
        helper.standardOutput = output
        helper.standardError = FileHandle.nullDevice
        // Its end, as terminationHandler tells it, kept until it's awaited. waitUntilExit was
        // seen to wait for good, the helper long gone, when called after an await, as here: it
        // waits on the run loop of the thread it's called on, not the one that started it.
        let exited = AsyncStream<Void> { ended in
            helper.terminationHandler = { _ in ended.finish() }
        }
        try helper.run()
        defer {
            if helper.isRunning {
                helper.terminate()
            }
        }
        try input.fileHandleForWriting.write(contentsOf: Data([1]))

        // The FIFO opens to write once the helper has it open to read, on a thread of its own,
        // so none of the tests' threads waits on it.
        let path = archive.path
        let descriptor = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: open(path, O_WRONLY | O_CLOEXEC))
            }
        }
        try #require(descriptor >= 0, "The helper didn't open the archive.")
        // Not ended by SIGPIPE itself when the helper is.
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
        let fifo = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try fifo.write(contentsOf: Data(tar[..<rest]))

        var told: [UInt8] = []
        while told.firstRange(of: Array("edir/pad.bin\0".utf8)) == nil {
            let read = output.fileHandleForReading.availableData
            guard !read.isEmpty else {
                break
            }
            told += read
        }

        try output.fileHandleForReading.close()
        try? fifo.write(contentsOf: Data(tar[rest...]))
        try? fifo.close()
        for await _ in exited {}
        try input.fileHandleForWriting.close()

        #expect(helper.terminationReason == .exit, "Ended by signal \(helper.terminationStatus)")
        #expect(helper.terminationStatus == 0)
        for path in ["", "dir"] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) != nil, "\(path.debugDescription)")
        }
        #expect(Disk.modificationTime(of: "dir", under: sandbox.destination) == 1_200_000_000)
    }

    /// A helper started while an extraction in this process reads the umask, which sets it to 0
    /// for a moment, gets the process's umask: a file it writes has its mode without the
    /// umask's bits, not a mode that anyone can write.
    @Test
    func startsTheHelperWithTheUmask() async throws {
        let sandbox = Sandbox()
        let umask = Disk.umask()
        let archive = sandbox.file("open.zip")
        try ArchiveWriter.write(
            [Entry(path: "open", kind: .file(Array("o".utf8)), permissions: 0o666)], format: .zip, to: archive)
        // Reads the umask as extractions do, while the helpers start.
        let reader = Task.detached {
            while !Task.isCancelled { _ = LibArchive.umask() }
        }

        var modes: [Int?] = []
        for index in 0..<16 {
            let destination = sandbox.file("\(index)")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let result = await ExtractionProcess.extract(
                archive, as: .zip, into: destination, helper: TestExtractor.helper)
            #expect(result.failure == nil)
            modes.append(Disk.mode(of: "open", under: destination))
        }
        reader.cancel()
        await reader.value

        #expect(modes.allSatisfy { $0 == 0o666 & ~umask }, "\(modes.map { $0.map { String($0, radix: 8) } })")
    }
}

/// When the app ends its helper, by the times it's told: half a second after it's cancelled,
/// or 30 seconds after it last heard from the helper, whichever is due first.
@Suite
struct WatchTests {
    static func at(_ offset: Duration) -> ManualClock.Instant {
        ManualClock.Instant(offset: offset)
    }

    /// The helper is stalled 30 seconds after it last said anything, and not a nanosecond
    /// sooner: what it says puts it off.
    @Test
    func endsAHelperSilentForTheTimeItMayBe() {
        var watch = Watch(stalledAfter: .seconds(30), from: Self.at(.zero))
        #expect(watch.ending(at: Self.at(.seconds(30) - .nanoseconds(1))) == nil)
        #expect(watch.ending(at: Self.at(.seconds(30))) == .stalled)

        watch.heard(at: Self.at(.seconds(10)))
        #expect(watch.ending(at: Self.at(.seconds(40) - .nanoseconds(1))) == nil)
        #expect(watch.ending(at: Self.at(.seconds(40))) == .stalled)
    }

    /// A cancelled helper is ended half a second after it was first cancelled, though it
    /// isn't stalled, and cancelled though it's stalled too.
    @Test
    func endsACancelledHelperOnceItHasHadTimeToStop() {
        var watch = Watch(stalledAfter: .seconds(30), from: Self.at(.zero))
        watch.cancel(at: Self.at(.seconds(5)))
        watch.cancel(at: Self.at(.milliseconds(5400)))
        #expect(watch.ending(at: Self.at(.milliseconds(5500) - .nanoseconds(1))) == nil)
        #expect(watch.ending(at: Self.at(.milliseconds(5500))) == .cancelled)
        #expect(watch.ending(at: Self.at(.seconds(60))) == .cancelled)
    }
}

/// The watch, timed by the tests' clock.
typealias Watch = ExtractionProcess.Watch<ManualClock.Instant>
