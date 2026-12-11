import ArchiveKit
import Foundation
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

        let result = await Extractor.extract(archive, as: .tar, into: sandbox.destination)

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

        try await Extractor.extract(archive, as: .tar, into: sandbox.destination).get()

        let mode = try FileManager.default.attributesOfItem(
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

        try await Extractor.extract(archive, as: format.archiveFormat(), into: sandbox.destination).get()

        #expect(Disk.mode(of: "private", under: sandbox.destination) == 0o700 & ~Disk.umask())
    }

    /// A folder keeps its entry's time and mode when more is written in it after its entry.
    @Test
    func keepsAFolderTimeWhenMoreIsWrittenInIt() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("mixed.tar")
        try ArchiveWriter.write(
            [
                Entry(path: "folder/first", kind: .file(Array("1".utf8))),
                Entry(path: "folder", kind: .directory, modified: 315_619_200, permissions: 0o750),
                Entry(path: "folder/second", kind: .file(Array("2".utf8))),
            ],
            format: .pax, to: archive)

        try await Extractor.extract(archive, as: .tar, into: sandbox.destination).get()

        #expect(Disk.modificationTime(of: "folder", under: sandbox.destination) == 315_619_200)
        #expect(Disk.mode(of: "folder", under: sandbox.destination) == 0o750 & ~Disk.umask())
    }

    /// A folder deeper than a path can name, past PATH_MAX, keeps its entry's time and mode.
    @Test
    func keepsAFolderTimePastTheLongestPath() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("deep.tar")
        let name = String(repeating: "d", count: 255)
        let path = [name, name, name, name, "folder"].joined(separator: "/")
        try ArchiveWriter.write(
            [
                Entry(path: path, kind: .directory, modified: 315_619_200, permissions: 0o700),
                Entry(path: path + "/file", kind: .file(Array("f".utf8))),
            ],
            format: .pax, to: archive)
        #expect(sandbox.destination.path.utf8.count + path.utf8.count > Int(PATH_MAX))

        try await Extractor.extract(archive, as: .tar, into: sandbox.destination).get()

        #expect(Disk.modificationTime(of: path, under: sandbox.destination) == 315_619_200)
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

        try await Extractor.extract(archive, as: .tar, into: sandbox.destination).get()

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

        try await Extractor.extract(archive, as: .tarGz, into: sandbox.destination).get()

        let paths = Disk.items(under: sandbox.destination).map(\.path)
        #expect(paths.count == 7)
        for path in paths + [""] {
            #expect(Disk.quarantine(of: path, under: sandbox.destination) == Array(Self.value.utf8), "\(path)")
        }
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

        try await Extractor.extract(archive, as: .gzip, into: sandbox.destination).get()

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

        let result = await Extractor.extract(archive, as: .tar, into: sandbox.destination)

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

        try await Extractor.extract(archive, as: .tar, into: sandbox.destination).get()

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

        try await Extractor.extract(archive, as: .tar, into: sandbox.destination).get()

        let items = Disk.items(under: sandbox.destination)
        #expect(items.contains(Item(path: path, kind: .file(contents: Array("deep".utf8), executable: false))))
        for item in items {
            #expect(Disk.quarantine(of: item.path, under: sandbox.destination) == Array(Self.value.utf8), "\(item.path.count)")
        }
    }

    /// A hard link to a file past PATH_MAX fails the extraction, naming the link: libarchive
    /// links by full paths. MM-1369.
    @Test
    func failsAHardLinkPastTheLongestPath() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("deep.tar")
        let name = String(repeating: "d", count: 255)
        let path = [name, name, name, name, "file"].joined(separator: "/")
        try ArchiveWriter.write(
            [Entry(path: path, kind: .file(Array("deep".utf8))), Entry(path: "link", kind: .hardlink(path))],
            format: .pax, to: archive)

        let result = await Extractor.extract(archive, as: .tar, into: sandbox.destination)

        guard case .unwritable(let failed, _) = result.failure else {
            Issue.record("Expected .unwritable, got \(result)")
            return
        }
        #expect(failed == "link")
        #expect(Disk.items(under: sandbox.destination).contains { $0.path == path })
    }

    /// An archive that isn't quarantined puts no quarantine on what it extracts.
    @Test
    func quarantinesNothingFromAnArchiveThatIsNot() async throws {
        let sandbox = Sandbox()
        let archive = sandbox.file("local.zip")
        try ArchiveWriter.write(
            [Entry(path: "a/b.txt", kind: .file(Array("b".utf8)))], format: .zip, to: archive)

        try await Extractor.extract(archive, as: .zip, into: sandbox.destination).get()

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
            await Extractor.extract(archive, as: .zip, into: destination)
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

        let result = await Extractor.extract(archive, as: .zip, into: missing)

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

        try await Extractor.extract(archive, as: .zip, into: link).get()

        #expect(Disk.items(under: sandbox.destination).map(\.path) == ["a.txt"])
    }
}
