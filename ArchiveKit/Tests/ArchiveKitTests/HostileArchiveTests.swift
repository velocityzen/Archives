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
    /// which nothing is written through, or an empty folder. So is a file where one of its
    /// folders goes, as libarchive replaces it.
    @Test(arguments: [
        Entry(path: "b", kind: .file(Array("b".utf8))),
        Entry(path: "b", kind: .symlink("../../../../../outside/canary")),
        Entry(path: "b", kind: .directory),
        Entry(path: "f", kind: .file(Array("f".utf8))),
    ])
    func replacesWhatIsInTheWay(_ inTheWay: Entry) async throws {
        let sandbox = Sandbox()
        let link = inTheWay.path == "f" ? "f/b" : "b"

        let result = try await extract(
            [Entry(path: "a", kind: .file(Array("a".utf8))), inTheWay, Entry(path: link, kind: .hardlink("a"))],
            in: sandbox)

        #expect(result.failure == nil)
        expectLinked(link, "a", under: sandbox)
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
}

/// Extracting in a helper process, as the app does, which can be ended whatever it's doing. A
/// helper that hangs is a script that never answers: no archive is known to hang libarchive.
@Suite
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

    /// Cancelling an extraction whose helper doesn't answer ends it within a second, cancelled.
    @Test
    func cancelsAHelperThatDoesNotAnswerWithinASecond() async throws {
        let sandbox = Sandbox()
        let archive = try archive(in: sandbox)
        let helper = try helper("exec /bin/sleep 60", in: sandbox)
        let destination = sandbox.destination
        let task = Task {
            await ExtractionProcess.extract(archive, as: .zip, into: destination, helper: helper)
        }
        try await Task.sleep(for: .milliseconds(300))

        let clock = ContinuousClock()
        let cancelled = clock.now
        task.cancel()
        let result = await task.value

        #expect(result.failure == .cancelled)
        #expect(clock.now - cancelled < .seconds(1))
    }

    /// A helper that says nothing for `stalledAfter` is ended, stalled, and what it said it
    /// wrote and the destination get the archive's quarantine, which it didn't give them.
    @Test
    func endsAStalledHelper() async throws {
        let sandbox = Sandbox()
        let archive = try archive(in: sandbox, quarantined: true)
        let helper = try helper(
            #"/usr/bin/touch "$4/written"; printf 'ewritten\000'; exec /bin/sleep 60"#, in: sandbox)
        // Timed from the last it heard, not from the start: a shell and touch can take seconds to
        // start on a busy machine, as CI's can be. Bound well short of the 30 seconds it waits
        // when it's given no time, and of the minute the helper would sleep, with room for a
        // busy runner, where the end has come over 3 seconds after.
        let heard = Mutex<ContinuousClock.Instant?>(nil)

        let result = await ExtractionProcess.extract(
            archive, as: .zip, into: sandbox.destination, helper: helper, stalledAfter: .seconds(1),
            onEntry: { _ in heard.withLock { $0 = .now } })

        #expect(result.failure == .stalled)
        let last = try #require(heard.withLock { $0 })
        let silence = ContinuousClock.now - last
        #expect(silence < .seconds(15), "Ended \(silence) after the helper last said anything")
        #expect(Disk.items(under: sandbox.destination).map(\.path) == ["written"])
        for path in ["written", ""] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) != nil, "\(path.debugDescription)")
        }
    }

    /// A helper that keeps saying it's alive isn't stalled, however long it takes.
    @Test
    func waitsForAHelperThatIsAlive() async throws {
        let sandbox = Sandbox()
        let archive = try archive(in: sandbox)
        let helper = try helper(
            #"for i in 1 2 3 4 5 6 7 8 9 10; do printf 'a\000'; /bin/sleep 0.2; done; printf 'f\000'"#,
            in: sandbox)

        let result = await ExtractionProcess.extract(
            archive, as: .zip, into: sandbox.destination, helper: helper, stalledAfter: .seconds(1))

        #expect(result.failure == nil)
    }

    /// A helper that says it's finished and doesn't end is ended once it has said nothing for
    /// `stalledAfter`, and the extraction is what it said.
    @Test
    func endsAHelperThatDoesNotEndOnceFinished() async throws {
        let sandbox = Sandbox()
        let archive = try archive(in: sandbox)
        let helper = try helper(#"printf 'f\000'; exec /bin/sleep 60"#, in: sandbox)
        let clock = ContinuousClock()
        let started = clock.now

        let result = await ExtractionProcess.extract(
            archive, as: .zip, into: sandbox.destination, helper: helper, stalledAfter: .seconds(1))

        #expect(result.failure == nil)
        // Well short of the minute the helper would sleep, with room for a busy runner.
        let took = clock.now - started
        #expect(took < .seconds(15), "Took \(took)")
    }

    /// Cancelling an extraction whose helper has said it's finished and doesn't end ends it,
    /// cancelled, without waiting for it to stall.
    @Test
    func cancelsAHelperThatDoesNotEndOnceFinished() async throws {
        let sandbox = Sandbox()
        let archive = try archive(in: sandbox)
        // The entry after "f" tells the test the app has read "f".
        let helper = try helper(#"printf 'f\000ex\000'; exec /bin/sleep 60"#, in: sandbox)
        let (told, tell) = AsyncStream<Void>.makeStream()
        let destination = sandbox.destination
        let task = Task {
            await ExtractionProcess.extract(
                archive, as: .zip, into: destination, helper: helper, onEntry: { _ in tell.yield() })
        }
        for await _ in told { break }

        let clock = ContinuousClock()
        let cancelled = clock.now
        task.cancel()
        let result = await task.value

        #expect(result.failure == .cancelled)
        // Well short of the 30 seconds it would wait to find it stalled.
        let took = clock.now - cancelled
        #expect(took < .seconds(10), "Took \(took)")
    }

    /// The extraction ends once its helper has, though a process the helper started keeps its
    /// pipe open.
    @Test
    func endsOnceTheHelperHasThoughItsPipeIsHeld() async throws {
        let sandbox = Sandbox()
        let archive = try archive(in: sandbox)
        // The sleep holds the helper's standard output after the helper ends, and says where it
        // is, so the test can end it.
        let helper = try helper(#"/bin/sleep 60 & echo $! > "$4-sleeper"; printf 'f\000'"#, in: sandbox)
        let clock = ContinuousClock()
        let started = clock.now

        let result = await ExtractionProcess.extract(archive, as: .zip, into: sandbox.destination, helper: helper)

        let took = clock.now - started
        let sleeper = try String(contentsOfFile: sandbox.destination.path + "-sleeper", encoding: .utf8)
        if let pid = pid_t(sleeper.trimmingCharacters(in: .whitespacesAndNewlines)) {
            kill(pid, SIGKILL)
        }
        #expect(result.failure == nil)
        // Well short of the minute the sleep holds the pipe, with room for a busy runner.
        #expect(took < .seconds(15), "Took \(took)")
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

    /// A helper that finishes many folders once libarchive is done, quarantining each and giving
    /// it its mode and times, still says it's alive, and isn't ended as stalled.
    @Test
    func isNotStalledWhileItFinishes() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("folders.tar")
        try ArchiveWriter.write(
            (0..<10_000).map {
                Entry(path: "top/\($0 / 100)/\($0)", kind: .directory, modified: 1_200_000_000)
            },
            format: .pax, to: archive)
        Disk.setQuarantine(QuarantineTests.value, on: archive)

        let result = await ExtractionProcess.extract(
            archive, as: .tar, into: sandbox.destination, helper: TestExtractor.helper,
            stalledAfter: .milliseconds(500))

        #expect(result.failure == nil)
        let last = "top/99/9999"
        #expect(Disk.modificationTime(of: last, under: sandbox.destination) == 1_200_000_000)
        #expect(Disk.quarantine(of: last, under: sandbox.destination) != nil)
    }

    /// A helper whose app goes away while it reads a header, as a quit or a crash takes both
    /// ends of its pipes, is cancelled rather than ended by SIGPIPE when it next tells of an
    /// entry: it still quarantines what it wrote and gives its folders their times. The archive
    /// is a FIFO, so the helper waits in that header read until the test, having closed both
    /// pipes, writes the rest of it.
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

        // The FIFO opens to write once the helper has it open to read.
        var descriptor: Int32 = -1
        let deadline = ContinuousClock.now + .seconds(10)
        while descriptor < 0, ContinuousClock.now < deadline {
            descriptor = open(archive.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            if descriptor < 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try #require(descriptor >= 0, "The helper didn't open the archive.")
        _ = fcntl(descriptor, F_SETFL, 0)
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
        // It reads pad.bin's data, and waits for the next header.
        try await Task.sleep(for: .milliseconds(200))

        try input.fileHandleForWriting.close()
        try output.fileHandleForReading.close()
        try? fifo.write(contentsOf: Data(tar[rest...]))
        try? fifo.close()
        for await _ in exited {}

        #expect(helper.terminationReason == .exit, "Ended by signal \(helper.terminationStatus)")
        #expect(helper.terminationStatus == 0)
        for path in ["", "dir"] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) != nil, "\(path.debugDescription)")
        }
        #expect(Disk.modificationTime(of: "dir", under: sandbox.destination) == 1_200_000_000)
    }
}
