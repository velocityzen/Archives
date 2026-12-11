import ArchiveKit
import Foundation
import SwiftUI
import Testing

@testable import Archives

/// Info.plist opens what Archives extracts, no more and no less.
@Suite
struct DocumentTypeTests {
    static var info: [String: Any] {
        Bundle.main.infoDictionary ?? [:]
    }

    @Test
    func opensTheContentTypesOfEveryFormat() {
        let documentTypes = Self.info["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        let opened = Set(documentTypes.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] })

        #expect(opened == Set(ArchiveFormat.all.flatMap(\.contentTypes)))
    }

    /// Each type Archives declares has the extensions of the format with that content type.
    @Test
    func declaresTheExtensionsOfEachFormat() {
        let declarations = Self.info["UTImportedTypeDeclarations"] as? [[String: Any]] ?? []
        #expect(!declarations.isEmpty)

        for declaration in declarations {
            let identifier = declaration["UTTypeIdentifier"] as? String ?? ""
            let tags = declaration["UTTypeTagSpecification"] as? [String: Any] ?? [:]
            let extensions = tags["public.filename-extension"] as? [String] ?? []
            let format = ArchiveFormat.all.first { $0.contentTypes.contains(identifier) }
            #expect(format?.fileExtensions == extensions, "\(identifier)")
        }
    }
}

/// Extracting an archive the app is given: every format without a tool installed, into a new
/// folder beside the archive.
@Suite
final class ExtractionTests {
    let folder: URL
    let contents = Data("archived\n".utf8)

    init() throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchivesTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        folder = temporary
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// How a Mac makes an archive of a folder holding notes.txt, and RAR, which nothing on a Mac
    /// writes, from libarchive's test suite.
    enum Maker: String, CaseIterable, Sendable {
        case zip, sevenZip, tar, tarGz, tgz, tarBz2, tarXz, rar

        var fileExtension: String {
            switch self {
                case .zip: "zip"
                case .sevenZip: "7z"
                case .tar: "tar"
                case .tarGz: "tar.gz"
                case .tgz: "tgz"
                case .tarBz2: "tar.bz2"
                case .tarXz: "tar.xz"
                case .rar: "rar"
            }
        }
    }

    func make(_ maker: Maker, named name: String) throws -> URL {
        let archive = folder.appendingPathComponent("\(name).\(maker.fileExtension)")
        let source = folder.appendingPathComponent("source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: source.appendingPathComponent("notes.txt").path, contents: contents)

        let noMetadata = ["COPYFILE_DISABLE": "1"]
        switch maker {
            case .zip:
                try run("/usr/bin/ditto", ["-ck", source.path, archive.path])
            case .sevenZip:
                try run("/usr/bin/tar", ["--format", "7zip", "-cf", archive.path, "-C", source.path, "."], noMetadata)
            case .tar:
                try run("/usr/bin/tar", ["-cf", archive.path, "-C", source.path, "."], noMetadata)
            case .tarGz, .tgz:
                try run("/usr/bin/tar", ["-czf", archive.path, "-C", source.path, "."], noMetadata)
            case .tarBz2:
                try run("/usr/bin/tar", ["-cjf", archive.path, "-C", source.path, "."], noMetadata)
            case .tarXz:
                try run("/usr/bin/tar", ["-cJf", archive.path, "-C", source.path, "."], noMetadata)
            case .rar:
                let fixture = try #require(
                    Bundle(for: ExtractionTests.self).url(forResource: "rar4", withExtension: "rar"))
                try FileManager.default.copyItem(at: fixture, to: archive)
        }
        return archive
    }

    func run(_ tool: String, _ arguments: [String], _ environment: [String: String] = [:]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(tool) \(arguments)")
    }

    /// Each archive format extracts into a folder named as the archive without its extension,
    /// with tar.gz and the other compressed tars losing both parts.
    @Test(arguments: Maker.allCases)
    func extractsIntoAFolderBesideIt(_ maker: Maker) async throws {
        let archive = try make(maker, named: "Photos")

        let destination = try await extractArchive(at: archive, deleteAfterExtraction: false).get()

        #expect(destination.path == folder.appendingPathComponent("Photos").path)
        let expected = maker == .rar ? "test.txt" : "notes.txt"
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent(expected).path))
        #expect(FileManager.default.fileExists(atPath: archive.path))
    }

    /// A compressed file extracts into a folder named as the file, holding the file.
    @Test(arguments: ["gzip", "bzip2"])
    func extractsACompressedFile(_ tool: String) async throws {
        let file = folder.appendingPathComponent("notes.txt")
        FileManager.default.createFile(atPath: file.path, contents: contents)
        try run("/usr/bin/\(tool)", [file.path])
        let archive = folder.appendingPathComponent(tool == "gzip" ? "notes.txt.gz" : "notes.txt.bz2")

        let destination = try await extractArchive(at: archive, deleteAfterExtraction: false).get()

        #expect(destination.path == folder.appendingPathComponent("notes.txt").path)
        #expect(FileManager.default.contents(atPath: destination.appendingPathComponent("notes.txt").path) == contents)
    }

    /// A folder already named as the archive is left alone: the next free name is used.
    @Test
    func takesTheNextFreeName() async throws {
        let archive = try make(.zip, named: "Photos")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("Photos"), withIntermediateDirectories: true)

        let destination = try await extractArchive(at: archive, deleteAfterExtraction: false).get()

        #expect(destination.path == folder.appendingPathComponent("Photos 1").path)
    }

    /// With deleteAfterExtraction, the archive goes once it's extracted, and stays when the
    /// extraction fails.
    @Test
    func deletesTheArchiveOnlyWhenItExtracts() async throws {
        let archive = try make(.tarGz, named: "Photos")
        let broken = folder.appendingPathComponent("Broken.zip")
        FileManager.default.createFile(atPath: broken.path, contents: Data("not a zip".utf8))

        let extracted = await extractArchive(at: archive, deleteAfterExtraction: true)
        let failed = await extractArchive(at: broken, deleteAfterExtraction: true)

        #expect((try? extracted.get()) != nil)
        #expect(!FileManager.default.fileExists(atPath: archive.path))
        guard case .failure(.archive(.unreadable)) = failed else {
            Issue.record("Expected an unreadable archive, got \(failed)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: broken.path))
    }

    /// A file of no format Archives extracts fails, and makes no folder.
    @Test
    func refusesOtherFiles() async throws {
        let file = folder.appendingPathComponent("notes.txt")
        FileManager.default.createFile(atPath: file.path, contents: contents)

        let result = await extractArchive(at: file, deleteAfterExtraction: false)

        guard case .failure(.unsupportedFormat("txt")) = result else {
            Issue.record("Expected an unsupported format, got \(result)")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("notes").path))
        #expect(!ArchiveRegistry.isSupported(url: file))
        #expect(ArchiveRegistry.isSupported(url: folder.appendingPathComponent("A.TAR.GZ")))
    }
}

/// Each setting has one default, in Preferences, which the app and Settings both read until
/// the setting is first changed.
@Suite
@MainActor
struct PreferenceTests {
    /// A setting reads its default with nothing stored, and what's stored after it's changed.
    /// The store is the test's own: the tests run in the app, whose settings are the user's.
    @Test(arguments: [Preferences.deleteAfterExtraction, Preferences.quitAfterExtraction])
    func readsItsDefaultUntilChanged(_ preference: Preference<Bool>) throws {
        let suite = "ArchivesTests-\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer {
            // Emptied, the suite still leaves its file.
            store.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(
                at: URL.libraryDirectory.appending(path: "Preferences/\(suite).plist"))
        }

        let setting = AppStorage(preference, store: store)
        #expect(setting.wrappedValue == preference.defaultValue, "\(preference.key)")

        store.set(!preference.defaultValue, forKey: preference.key)
        #expect(setting.wrappedValue == !preference.defaultValue, "\(preference.key)")
    }

    /// A new install quits once its extractions succeed, and keeps the archives.
    @Test
    func quitsAndKeepsArchivesByDefault() {
        #expect(Preferences.quitAfterExtraction.defaultValue)
        #expect(!Preferences.deleteAfterExtraction.defaultValue)
    }
}
