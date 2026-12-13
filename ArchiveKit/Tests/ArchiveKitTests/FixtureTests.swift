import ArchiveKit
import FP
import Foundation
import Testing

/// libarchive's own test archives, from its 3.7.4 suite: RAR 4 and 5, which nothing on a Mac
/// writes, 7-Zip with every codec, encrypted archives, and archives made to break readers. The
/// time limit fails only an extraction that would never end: one in a helper is ended as
/// stalled sooner.
@Suite(.timeLimit(.minutes(1)))
struct FixtureTests {
    static let text = Array("test text document\r\n".utf8)

    /// A RAR 4 archive extracts to the files, folders and symlink libarchive's test reads in it.
    @Test
    func extractsRAR4() async throws {
        let sandbox = Sandbox()

        try await TestExtractor.extract(
            Fixtures.url("test_read_format_rar.rar"), as: .rar, into: sandbox.destination
        ).get()

        #expect(
            Disk.items(under: sandbox.destination) == [
                Item(path: "test.txt", kind: .file(contents: Self.text, executable: false)),
                Item(path: "testlink", kind: .symlink(target: "test.txt")),
                Item(path: "testdir", kind: .directory),
                Item(path: "testdir/test.txt", kind: .file(contents: Self.text, executable: false)),
                Item(path: "testemptydir", kind: .directory),
            ])
    }

    /// A stored RAR 5 archive extracts to its one file.
    @Test
    func extractsRAR5() async throws {
        let sandbox = Sandbox()

        try await TestExtractor.extract(
            Fixtures.url("test_read_format_rar5_stored.rar"), as: .rar, into: sandbox.destination
        ).get()

        let contents = Array("hello libarchive test suite!\n".utf8)
        #expect(
            Disk.items(under: sandbox.destination) == [
                Item(path: "helloworld.txt", kind: .file(contents: contents, executable: false))
            ])
    }

    /// RAR 5's symlinks, to a file and to a folder, extract as symlinks.
    @Test
    func extractsRAR5Symlinks() async throws {
        let sandbox = Sandbox()

        try await TestExtractor.extract(
            Fixtures.url("test_read_format_rar5_symlink.rar"), as: .rar, into: sandbox.destination
        ).get()

        let items = Disk.items(under: sandbox.destination)
        #expect(items.contains(Item(path: "symlink.txt", kind: .symlink(target: "file.txt"))))
        #expect(items.contains(Item(path: "dirlink", kind: .symlink(target: "dir"))))
        #expect(items.contains(Item(path: "dir", kind: .directory)))
    }

    /// RAR 4's Unicode names extract as they're named, in the C locale as an app runs.
    @Test
    func extractsRAR4UnicodeNames() async throws {
        let sandbox = Sandbox()

        try await TestExtractor.extract(
            Fixtures.url("test_read_format_rar_unicode.rar"), as: .rar, into: sandbox.destination
        ).get()

        let paths = Disk.items(under: sandbox.destination).map(\.path)
        #expect(paths.contains { $0.hasSuffix("漢字長いファイル名long-filename-in-漢字.txt") })
    }

    /// The RAR 5 macOS's tar never finishes, skipping one entry it can't read after another,
    /// fails at the first, as unreadable.
    @Test
    func failsTheArchiveTarNeverFinishes() async throws {
        let sandbox = Sandbox()

        // Past its time limit, which fails it.
        guard let result = await extract(Fixtures.url(Fixtures.hanging), as: .rar, into: sandbox.destination) else {
            return
        }

        guard case .failure(.unreadable) = result else {
            Issue.record("Expected .unreadable, got \(String(describing: result))")
            return
        }
    }

    /// Every encrypted archive, whether its data or its headers or only some entries are
    /// encrypted, fails as encrypted.
    @Test(
        arguments: [
            "test_read_format_rar_encryption_data.rar",
            "test_read_format_rar_encryption_header.rar",
            "test_read_format_rar_encryption_partially.rar",
            "test_read_format_7zip_encryption.7z",
            "test_read_format_7zip_encryption_header.7z",
            "test_read_format_7zip_encryption_partially.7z",
            "test_read_format_zip_encryption_data.zip",
            "test_read_format_zip_encryption_header.zip",
            "test_read_format_zip_encryption_partially.zip",
        ])
    func refusesEncryptedArchives(_ name: String) async throws {
        let sandbox = Sandbox()
        let format = try #require(ArchiveFormat.format(forFilename: name))

        let result = await TestExtractor.extract(Fixtures.url(name), as: format, into: sandbox.destination)

        #expect(result.failure == .encrypted)
    }

    /// Each fixture extracts as macOS's tar extracts it, on the same libarchive: both succeed and
    /// extract the same items, or both fail. Neither writes outside the destination.
    @Test(arguments: Fixtures.names)
    func extractsAsTarDoes(_ name: String) async throws {
        let sandbox = Sandbox()
        let format = try #require(ArchiveFormat.format(forFilename: name))
        let before = sandbox.outside()
        let byTar = sandbox.file("by-tar")
        try FileManager.default.createDirectory(at: byTar, withIntermediateDirectories: true)

        let tarSucceeded =
            try shell("/usr/bin/tar", ["-xf", Fixtures.url(name).path, "-C", byTar.path]) == 0
        // Past its time limit, which fails it.
        guard let result = await extract(Fixtures.url(name), as: format, into: sandbox.destination) else {
            return
        }

        #expect(result.isSuccess == tarSucceeded, "\(result)")
        if tarSucceeded, result.isSuccess {
            #expect(Disk.items(under: sandbox.destination) == Disk.items(under: byTar))
        }
        try FileManager.default.removeItem(at: byTar)
        #expect(sandbox.outside() == before)
    }
}
