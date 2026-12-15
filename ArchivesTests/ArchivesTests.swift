import ArchiveKit
import Foundation
import SparkleUI
import Synchronization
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

/// The empty window shows the app icon's box, drawn in the window's color.
@Suite
struct AppGlyphTests {
    /// The repository, two folders above this file.
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// The box the empty window draws is the app icon's, and the one kept in Assets.
    @Test
    func isTheAppIconsDrawing() throws {
        let read = { (path: String) in try Data(contentsOf: Self.repository.appending(path: path)) }
        let glyph = try read("Archives/Assets.xcassets/AppGlyph.imageset/glyph.svg")

        #expect(glyph == (try read("Archives/Archives.icon/Assets/icon.svg")))
        #expect(glyph == (try read("Assets/icon.svg")))
    }

    /// A template image, it takes the color it's given, not the white it's drawn in.
    @Test @MainActor
    func isATemplateImage() {
        #expect(NSImage(resource: .appGlyph).isTemplate)
    }
}

/// The Help menu, the About window and Settings link to support and the privacy policy on
/// 2dubs.com. The menu and Settings aren't checked here: SwiftUI shows a test neither its
/// commands nor, while no assistive app asks, its views' accessibility.
@Suite @MainActor
struct HelpLinksTests {
    /// The support form opens with Archives chosen: it picks the app its `app` names, by the
    /// name the app has.
    @Test
    func supportChoosesArchives() throws {
        let support = try #require(URLComponents(url: Links.support, resolvingAgainstBaseURL: false))
        #expect(support.scheme == "https")
        #expect(support.host == "2dubs.com")
        #expect(support.path == "/support")
        let name = try #require(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
        #expect(support.queryItems == [URLQueryItem(name: "app", value: name)])
    }

    /// The About window's credits are "Support · Privacy Policy", each name a link to its page.
    @Test
    func aboutLinksToBoth() {
        let credits = AboutPanel.credits
        var links: [String: URL] = [:]
        credits.enumerateAttribute(.link, in: NSRange(location: 0, length: credits.length)) { value, range, _ in
            if let url = value as? URL {
                links[(credits.string as NSString).substring(with: range)] = url
            }
        }

        #expect(credits.string == "Support  ·  Privacy Policy")
        #expect(links == ["Support": Links.support, "Privacy Policy": Links.privacyPolicy])
    }
}

/// Extracting an archive the app is given, of every format, with no tool installed: several
/// items into a new folder beside the archive, a single folder or file beside it.
@Suite
final class ExtractionTests {
    let workspace: URL
    /// Where the archives are, as Downloads is: what's extracted goes here too.
    let folder: URL
    let contents = Data("archived\n".utf8)

    init() throws {
        workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchivesTests-\(UUID().uuidString)")
        folder = workspace.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: workspace)
    }

    /// How a Mac makes an archive, and RAR, which nothing on a Mac writes, from libarchive's
    /// test suite: test.txt, testlink, testdir and testemptydir.
    enum Maker: String, CaseIterable, Sendable {
        case zip, sevenZip, tar, tarGz, tgz, tarBz2, tarXz, rar

        static let writable = allCases.filter { $0 != .rar }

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

    /// What an archive holds at its top level.
    enum Holding {
        case notesAndTodo
        case folder(String)
        case notes
        case nothing
    }

    /// An archive named `name` holding `holding`, with a file named `marked` beside notes.txt
    /// when one's given, to tell its contents from another's.
    func make(_ maker: Maker, named name: String, holding: Holding = .notesAndTodo, marked: String? = nil) throws -> URL
    {
        let archive = folder.appendingPathComponent("\(name).\(maker.fileExtension)")
        let source = workspace.appendingPathComponent("source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        if let marked {
            var inside = source
            if case .folder(let name) = holding {
                inside = source.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
            }
            FileManager.default.createFile(atPath: inside.appendingPathComponent(marked).path, contents: contents)
        }
        switch holding {
            case .notesAndTodo:
                FileManager.default.createFile(
                    atPath: source.appendingPathComponent("notes.txt").path, contents: contents)
                FileManager.default.createFile(
                    atPath: source.appendingPathComponent("todo.txt").path, contents: contents)
            case .folder(let name):
                let inside = source.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
                FileManager.default.createFile(
                    atPath: inside.appendingPathComponent("notes.txt").path, contents: contents)
            case .notes:
                FileManager.default.createFile(
                    atPath: source.appendingPathComponent("notes.txt").path, contents: contents)
            case .nothing:
                break
        }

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

    /// What's beside the archives, as readdir lists it, hidden names too.
    func beside() throws -> Set<String> {
        Set(try names(inFolder: folder).get())
    }

    /// Several items extract into a folder named as the archive without its extension, with
    /// tar.gz and the other compressed tars losing both parts.
    @Test(arguments: Maker.allCases)
    func extractsSeveralItemsIntoAFolder(_ maker: Maker) async throws {
        let archive = try make(maker, named: "Photos")

        let extracted = try await extractArchive(at: archive, deleteAfterExtraction: false).get()

        #expect(extracted.path == folder.appendingPathComponent("Photos").path)
        let expected: Set =
            maker == .rar ? ["test.txt", "testlink", "testdir", "testemptydir"] : ["notes.txt", "todo.txt"]
        #expect(Set(try names(inFolder: extracted).get()) == expected)
        #expect(try beside() == [archive.lastPathComponent, "Photos"])
    }

    /// A single folder extracts beside the archive as it is, with no folder around it.
    @Test(arguments: Maker.writable)
    func extractsASingleFolderBesideIt(_ maker: Maker) async throws {
        let archive = try make(maker, named: "Archive", holding: .folder("Photos"))

        let extracted = try await extractArchive(at: archive, deleteAfterExtraction: false).get()

        #expect(extracted.path == folder.appendingPathComponent("Photos").path)
        #expect(FileManager.default.contents(atPath: extracted.appendingPathComponent("notes.txt").path) == contents)
        #expect(try beside() == [archive.lastPathComponent, "Photos"])
    }

    /// A single file extracts beside the archive, unless the setting puts it in a folder.
    @Test(arguments: Maker.writable, [false, true])
    func extractsASingleFile(_ maker: Maker, inAFolder: Bool) async throws {
        let archive = try make(maker, named: "Archive", holding: .notes)

        let extracted = try await extractArchive(
            at: archive, deleteAfterExtraction: false, folderForSingleFile: inAFolder
        ).get()

        let file = inAFolder ? "Archive/notes.txt" : "notes.txt"
        #expect(extracted.path == folder.appendingPathComponent(inAFolder ? "Archive" : "notes.txt").path)
        #expect(FileManager.default.contents(atPath: folder.appendingPathComponent(file).path) == contents)
        #expect(try beside() == [archive.lastPathComponent, inAFolder ? "Archive" : "notes.txt"])
    }

    /// Finder's Compress keeps a folder's extended attributes in a __MACOSX folder beside it;
    /// they're put back on its files, so the folder is still the archive's single item.
    @Test
    func extractsAFolderFinderCompressedBesideIt() async throws {
        let source = workspace.appendingPathComponent("Photos")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let notes = source.appendingPathComponent("notes.txt")
        FileManager.default.createFile(atPath: notes.path, contents: contents)
        #expect(setxattr(notes.path, "com.example.tag", "tagged", 6, 0, 0) == 0)
        let archive = folder.appendingPathComponent("Photos.zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", source.path, archive.path])

        let extracted = try await extractArchive(at: archive, deleteAfterExtraction: false).get()

        #expect(extracted.path == folder.appendingPathComponent("Photos").path)
        #expect(Set(try names(inFolder: extracted).get()) == ["notes.txt"])
        var value = [UInt8](repeating: 0, count: 16)
        let read = getxattr(extracted.appendingPathComponent("notes.txt").path, "com.example.tag", &value, 16, 0, 0)
        #expect(read == 6 && String(decoding: value.prefix(6), as: UTF8.self) == "tagged")
        #expect(try beside() == ["Photos.zip", "Photos"])
    }

    /// A single symlink stays in the new folder: moved, a relative one would point elsewhere.
    @Test
    func keepsASingleSymlinkInItsFolder() async throws {
        let source = workspace.appendingPathComponent("source-link")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: source.appendingPathComponent("link").path, withDestinationPath: "../notes.txt")
        let archive = folder.appendingPathComponent("Link.tar")
        try run("/usr/bin/tar", ["-cf", archive.path, "-C", source.path, "link"], ["COPYFILE_DISABLE": "1"])

        let extracted = try await extractArchive(at: archive, deleteAfterExtraction: false).get()

        #expect(extracted.path == folder.appendingPathComponent("Link").path)
        #expect(Set(try names(inFolder: extracted).get()) == ["link"])
        #expect(try beside() == ["Link.tar", "Link"])
    }

    /// A single folder named as the archive takes its name, not the next one: the new folder
    /// it was extracted into had that name only while it was there.
    @Test
    func givesASingleFolderTheArchivesName() async throws {
        let archive = try make(.zip, named: "Photos", holding: .folder("Photos"))

        let extracted = try await extractArchive(at: archive, deleteAfterExtraction: false).get()

        #expect(extracted.path == folder.appendingPathComponent("Photos").path)
        #expect(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("notes.txt").path))
        #expect(try beside() == ["Photos.zip", "Photos"])
    }

    /// A compressed file is a single file: it extracts beside the archive, or into a folder
    /// named as it when the setting says so.
    @Test(arguments: ["gzip", "bzip2"], [false, true])
    func extractsACompressedFile(_ tool: String, inAFolder: Bool) async throws {
        let file = folder.appendingPathComponent("notes.txt")
        FileManager.default.createFile(atPath: file.path, contents: contents)
        try run("/usr/bin/\(tool)", [file.path])
        let archive = folder.appendingPathComponent(tool == "gzip" ? "notes.txt.gz" : "notes.txt.bz2")

        let extracted = try await extractArchive(
            at: archive, deleteAfterExtraction: false, folderForSingleFile: inAFolder
        ).get()

        #expect(extracted.path == file.path)
        let written = inAFolder ? file.appendingPathComponent("notes.txt") : file
        #expect(FileManager.default.contents(atPath: written.path) == contents)
        #expect(try beside() == [archive.lastPathComponent, "notes.txt"])
    }

    /// What's already there is left alone: the next free name is taken, with a file's number
    /// before its extension.
    @Test
    func takesTheNextFreeName() async throws {
        for taken in ["Photos", "notes.txt", "Archive"] {
            FileManager.default.createFile(atPath: folder.appendingPathComponent(taken).path, contents: nil)
        }
        let several = try make(.zip, named: "Photos")
        let singleFolder = try make(.tar, named: "Archive", holding: .folder("Photos"))
        let singleFile = try make(.tarGz, named: "Notes", holding: .notes)

        let first = try await extractArchive(at: several, deleteAfterExtraction: false).get()
        let second = try await extractArchive(at: singleFolder, deleteAfterExtraction: false).get()
        let third = try await extractArchive(at: singleFile, deleteAfterExtraction: false).get()

        #expect(first.lastPathComponent == "Photos 1")
        #expect(second.lastPathComponent == "Photos 2")
        #expect(third.lastPathComponent == "notes 1.txt")
        #expect(
            try beside() == [
                "Photos", "notes.txt", "Archive", "Photos.zip", "Archive.tar", "Notes.tar.gz",
                "Photos 1", "Photos 2", "notes 1.txt",
            ])
    }

    /// Archives with one name extracted at once each get a folder of their own, with only
    /// their own contents, and so do the single folders of one name moved out of theirs.
    @Test(arguments: [false, true])
    func extractsArchivesWithOneNameAtOnce(singleFolders: Bool) async throws {
        var archives: [(URL, String)] = []
        for (index, maker) in Maker.writable.enumerated() {
            let marked = "only-\(index).txt"
            let archive =
                singleFolders
                ? try make(maker, named: "Archive \(index)", holding: .folder("Photos"), marked: marked)
                : try make(maker, named: "Photos", marked: marked)
            archives.append((archive, marked))
        }

        let extracted = await withTaskGroup(of: (String, URL?).self) { group in
            for (archive, marked) in archives {
                group.addTask {
                    (marked, try? await extractArchive(at: archive, deleteAfterExtraction: false).get())
                }
            }
            var extracted: [String: URL?] = [:]
            for await (marked, folder) in group {
                extracted[marked] = folder
            }
            return extracted
        }

        let folders = extracted.values.compactMap { $0?.lastPathComponent }
        #expect(folders.count == archives.count)
        #expect(Set(folders).count == archives.count)
        for (marked, folder) in extracted {
            let names = try #require(folder.map { try names(inFolder: $0).get() }, "\(marked)")
            let expected: Set = singleFolders ? ["notes.txt", marked] : ["notes.txt", "todo.txt", marked]
            #expect(Set(names) == expected, "\(marked)")
        }
        #expect(try beside().filter { $0.hasPrefix(".") }.isEmpty)
    }

    /// An archive with nothing in it leaves its new folder, empty, to show it was extracted.
    @Test
    func keepsTheFolderOfAnEmptyArchive() async throws {
        let archive = try make(.tar, named: "Empty", holding: .nothing)

        let extracted = try await extractArchive(at: archive, deleteAfterExtraction: false).get()

        #expect(extracted.path == folder.appendingPathComponent("Empty").path)
        #expect(try names(inFolder: extracted).get().isEmpty)
    }

    /// An archive that fails before it extracts anything, as an encrypted or an unreadable one
    /// does, leaves nothing beside it but itself.
    @Test
    func leavesNothingWhenItFailsAtOnce() async throws {
        let source = workspace.appendingPathComponent("source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let notes = source.appendingPathComponent("notes.txt")
        FileManager.default.createFile(atPath: notes.path, contents: contents)
        let encrypted = folder.appendingPathComponent("Secret.zip")
        try run("/usr/bin/zip", ["-q", "-j", "-P", "password", encrypted.path, notes.path])
        let broken = folder.appendingPathComponent("Broken.zip")
        FileManager.default.createFile(atPath: broken.path, contents: Data("not a zip".utf8))

        let secret = await extractArchive(at: encrypted, deleteAfterExtraction: false)
        let unreadable = await extractArchive(at: broken, deleteAfterExtraction: false)

        guard case .failure(.archive(.encrypted)) = secret else {
            Issue.record("Expected an encrypted archive, got \(secret)")
            return
        }
        guard case .failure(.archive(.unreadable)) = unreadable else {
            Issue.record("Expected an unreadable archive, got \(unreadable)")
            return
        }
        #expect(try beside() == ["Secret.zip", "Broken.zip"])
    }

    /// An archive that fails after some of its entries keeps what they extracted, in its folder.
    @Test
    func keepsWhatAFailureExtracted() async throws {
        let source = workspace.appendingPathComponent("source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let notes = source.appendingPathComponent("notes.txt")
        FileManager.default.createFile(atPath: notes.path, contents: contents)
        let large = source.appendingPathComponent("large.bin")
        FileManager.default.createFile(atPath: large.path, contents: Data(count: 64 * 1024))
        let archive = folder.appendingPathComponent("Partial.tar")
        try run(
            "/usr/bin/tar", ["-cf", archive.path, "-C", source.path, "notes.txt", "large.bin"],
            ["COPYFILE_DISABLE": "1"])
        // notes.txt's header and data, large.bin's header, and some of its data.
        let handle = try FileHandle(forWritingTo: archive)
        try handle.truncate(atOffset: 512 * 3 + 4096)
        try handle.close()

        let result = await extractArchive(at: archive, deleteAfterExtraction: false)

        guard case .failure(.archive(.unreadable)) = result else {
            Issue.record("Expected a truncated archive, got \(result)")
            return
        }
        #expect(try beside() == ["Partial.tar", "Partial"])
        let extracted = folder.appendingPathComponent("Partial").appendingPathComponent("notes.txt")
        #expect(try Data(contentsOf: extracted) == contents)
    }

    /// A single folder moved beside a quarantined archive keeps the archive's quarantine.
    @Test
    func keepsTheQuarantineOfASingleFolder() async throws {
        let archive = try make(.zip, named: "Archive", holding: .folder("Photos"))
        let quarantine = "0083;6759f1a0;Safari;"
        setxattr(archive.path, "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, 0)

        let extracted = try await extractArchive(at: archive, deleteAfterExtraction: false).get()

        for item in [extracted, extracted.appendingPathComponent("notes.txt")] {
            var value = [UInt8](repeating: 0, count: 256)
            let read = getxattr(item.path, "com.apple.quarantine", &value, value.count, 0, 0)
            #expect(read > 0 && String(decoding: value.prefix(read), as: UTF8.self) == quarantine, "\(item.path)")
        }
    }

    /// The app's umask, from the mode a new file gets: read as macOS reads it, by setting it
    /// and setting it back, it would change.
    static func umask(probing folder: URL) -> mode_t {
        let probe = folder.appendingPathComponent("umask-\(UUID().uuidString)").path
        let file = open(probe, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o777)
        guard file >= 0 else { return 0o7777 }
        defer {
            close(file)
            unlink(probe)
        }
        var status = stat()
        fstat(file, &status)
        return ~status.st_mode & 0o777
    }

    /// Extractions at once leave the app's umask as it was all the while: they run in
    /// processes of their own, where libarchive sets it to 0 and back for every entry. Sampling
    /// can miss a moment at 0, so the test also checks that no extraction ran in the app.
    @Test
    func leavesTheAppsUmaskAlone() async throws {
        let source = workspace.appendingPathComponent("many")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for index in 0..<500 {
            FileManager.default.createFile(
                atPath: source.appendingPathComponent("\(index).txt").path, contents: contents)
        }
        var archives: [URL] = []
        for index in 0..<8 {
            let archive = folder.appendingPathComponent("Many \(index).tar")
            try run("/usr/bin/tar", ["-cf", archive.path, "-C", source.path, "."], ["COPYFILE_DISABLE": "1"])
            archives.append(archive)
        }
        let probes = workspace.appendingPathComponent("probes")
        try FileManager.default.createDirectory(at: probes, withIntermediateDirectories: true)
        let before = Self.umask(probing: probes)
        let extractionsBefore = Extractor.extractionsInThisProcess

        let sampling = Task.detached {
            var seen = Set<mode_t>()
            while !Task.isCancelled {
                seen.insert(Self.umask(probing: probes))
            }
            return seen
        }
        await withTaskGroup { group in
            for archive in archives {
                group.addTask {
                    _ = await extractArchive(at: archive, deleteAfterExtraction: false)
                }
            }
        }
        sampling.cancel()
        let seen = await sampling.value

        #expect(seen == [before])
        #expect(Extractor.extractionsInThisProcess == extractionsBefore)
        for index in 0..<8 {
            #expect(try names(inFolder: folder.appendingPathComponent("Many \(index)")).get().count == 500)
        }
    }

    /// With deleteAfterExtraction, the archive goes to the Trash once it's extracted, and stays
    /// when the extraction fails.
    @Test
    func trashesTheArchiveOnlyWhenItExtracts() async throws {
        let name = "Photos \(UUID().uuidString)"
        let archive = try make(.tarGz, named: name)
        let bytes = try Data(contentsOf: archive)
        let broken = folder.appendingPathComponent("Broken.zip")
        FileManager.default.createFile(atPath: broken.path, contents: Data("not a zip".utf8))
        let trash = try FileManager.default.url(
            for: .trashDirectory, in: .userDomainMask, appropriateFor: archive, create: false)
        let inTrash = trash.appendingPathComponent(archive.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: inTrash) }

        let extracted = await extractArchive(at: archive, deleteAfterExtraction: true)
        let failed = await extractArchive(at: broken, deleteAfterExtraction: true)

        #expect((try? extracted.get())?.lastPathComponent == name)
        #expect(!FileManager.default.fileExists(atPath: archive.path))
        #expect(try Data(contentsOf: inTrash) == bytes)
        guard case .failure(.archive(.unreadable)) = failed else {
            Issue.record("Expected an unreadable archive, got \(failed)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: broken.path))
    }

    /// An item moved to the Trash goes from where it was, and the Trash says where it went; one
    /// that can't be moved stays, and is said not to be trashed.
    @Test
    func trashesAnItemAndSaysWhereItWent() throws {
        let item = folder.appendingPathComponent("Old \(UUID().uuidString).zip")
        FileManager.default.createFile(atPath: item.path, contents: contents)

        let trashed = try #require(try trashFile(at: item).get())
        defer { try? FileManager.default.removeItem(at: trashed) }

        #expect(!FileManager.default.fileExists(atPath: item.path))
        #expect(try Data(contentsOf: trashed) == contents)
        guard case .failure(.notTrashed) = trashFile(at: item) else {
            Issue.record("Expected an item no longer there not to be trashed")
            return
        }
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
        #expect(try beside() == ["notes.txt"])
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
    /// A suite named by an absolute path is kept in a file at that path, so the store is in a
    /// temporary folder, not ~/Library/Preferences, where the system writes a suite's file in
    /// the background and would put it back after the test removed it.
    @Test(arguments: [
        Preferences.deleteAfterExtraction, Preferences.quitAfterExtraction, Preferences.folderForSingleFile,
    ])
    func readsItsDefaultUntilChanged(_ preference: Preference<Bool>) throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "ArchivesTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try #require(UserDefaults(suiteName: folder.appending(path: "settings").path))

        let setting = AppStorage(preference, store: store)
        #expect(setting.wrappedValue == preference.defaultValue, "\(preference.key)")

        store.set(!preference.defaultValue, forKey: preference.key)
        #expect(setting.wrappedValue == !preference.defaultValue, "\(preference.key)")
    }

    /// A new install quits once its extractions succeed, keeps the archives, and puts a single
    /// file beside its archive.
    @Test
    func quitsAndKeepsArchivesByDefault() {
        #expect(Preferences.quitAfterExtraction.defaultValue)
        #expect(!Preferences.deleteAfterExtraction.defaultValue)
        #expect(!Preferences.folderForSingleFile.defaultValue)
    }
}

/// The queue extracts up to its limit of archives at once, and every one it's given.
///
/// Nothing here waits for time to pass: each test waits for what it's told, and the wait to
/// quit is timed by a clock the test moves. The time limit only fails a test that would
/// otherwise wait for good.
@Suite(.timeLimit(.minutes(1)))
@MainActor
struct QueueTests {
    /// A store of the test's own, which doesn't quit the app once the queue is done: the tests
    /// run in it.
    static func store(in folder: URL) throws -> UserDefaults {
        let store = try #require(UserDefaults(suiteName: folder.appending(path: "settings").path))
        store.set(false, forKey: Preferences.quitAfterExtraction.key)
        return store
    }

    /// A folder of the test's own, for its archives and its settings.
    static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ArchivesTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Returns once `condition` holds: Observation tells each change of what it reads, so
    /// nothing waits for time to pass.
    static func until(_ condition: @escaping @MainActor @Sendable () -> Bool) async {
        for await holds in Observations(condition) where holds {
            return
        }
    }

    /// No more than the limit extract at once, the limit is reached when the queue is longer,
    /// and every archive queued is extracted.
    @Test(arguments: [1, 3])
    func extractsUpToTheLimitAtOnce(limit: Int) async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let running = Mutex((now: 0, most: 0))
        let (started, starting) = AsyncStream<Void>.makeStream()
        let gate = Gate()
        let state = ArchivesState(
            store: try Self.store(in: folder), limit: limit,
            extract: { url, _, _, _ in
                running.withLock {
                    $0.now += 1; $0.most = max($0.most, $0.now)
                }
                starting.yield()
                await gate.pass()
                running.withLock { $0.now -= 1 }
                return .success(url.deletingPathExtension())
            })

        state.enqueue((0..<10).map { folder.appending(path: "archive \($0).zip") })
        #expect(
            state.items.map(\.status)
                == Array(repeating: .extracting, count: limit) + Array(repeating: .pending, count: 10 - limit))
        var starts = started.makeAsyncIterator()
        for _ in 0..<limit {
            await starts.next()
        }
        #expect(running.withLock { $0.now } == limit)

        gate.open()
        await Self.until { state.hasCompleted }

        #expect(state.items.count == 10)
        #expect(state.items.allSatisfy { if case .success = $0.status { true } else { false } })
        #expect(running.withLock { $0.most } == limit)
    }

    /// With "Quit app" on, an archive queued while the app waits to quit is extracted whole:
    /// the app quits only once it's done, 3 seconds after, by the clock, and once.
    @Test
    func quitsOnlyOnceEveryArchiveIsExtracted() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Self.store(in: folder)
        store.set(true, forKey: Preferences.quitAfterExtraction.key)
        let clock = TestClock()
        let quits = Mutex(0)
        let (quit, quitting) = AsyncStream<Void>.makeStream()
        let gate = Gate()
        let state = ArchivesState(
            store: store, clock: clock,
            terminate: {
                quits.withLock { $0 += 1 }
                quitting.yield()
            },
            extract: { url, _, _, _ in
                if url.lastPathComponent == "second.zip" {
                    await gate.pass()
                }
                return .success(url.deletingPathExtension())
            })

        state.enqueue(folder.appending(path: "first.zip"))
        await Self.until { state.hasCompleted }
        #expect(state.isWaiting)
        await clock.sleeping()

        state.enqueue(folder.appending(path: "second.zip"))
        #expect(!state.isWaiting)
        // Past when it would have quit, while the second extracts.
        clock.advance(by: .seconds(3))
        #expect(state.items.last?.status == .extracting)

        gate.open()
        await Self.until { state.hasCompleted }
        #expect(state.isWaiting)
        await clock.sleeping()
        clock.advance(by: .seconds(3) - .nanoseconds(1))
        #expect(clock.sleepers == 1)
        clock.advance(by: .nanoseconds(1))
        var quitsTold = quit.makeAsyncIterator()
        await quitsTold.next()

        #expect(state.items.allSatisfy { if case .success = $0.status { true } else { false } })
        #expect(quits.withLock { $0 } == 1)
        #expect(!state.isWaiting)
        #expect(clock.sleepers == 0)
    }

    /// With "Quit app" on, the app doesn't quit after its extractions while Settings is open,
    /// where "Quit app" may be turned off: the queue empties instead. It quits after the next
    /// with Settings closed.
    @Test
    func doesNotQuitWhileSettingsIsOpen() async throws {
        try await Self.doesNotQuit(while: { $0.isSettingsOpen = $1 })
    }

    /// With "Quit app" on, the app doesn't quit after its extractions while an update shows at
    /// the bottom of the main window, whose pill installs it: the queue empties instead. It quits
    /// after the next once none does.
    @Test
    func doesNotQuitWhileAnUpdateShows() async throws {
        try await Self.doesNotQuit(while: { $0.isUpdateShown = $1 })
    }

    /// Doesn't quit after the first archive while `setting` is set, but empties the queue once
    /// the wait is over, and quits after the second once it isn't.
    static func doesNotQuit(while setting: (ArchivesState, Bool) -> Void) async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Self.store(in: folder)
        store.set(true, forKey: Preferences.quitAfterExtraction.key)
        let clock = TestClock()
        let quits = Mutex(0)
        let (quit, quitting) = AsyncStream<Void>.makeStream()
        let state = ArchivesState(
            store: store, clock: clock,
            terminate: {
                quits.withLock { $0 += 1 }
                quitting.yield()
            },
            extract: { url, _, _, _ in .success(url.deletingPathExtension()) })

        setting(state, true)
        state.enqueue(folder.appending(path: "first.zip"))
        await Self.until { state.hasCompleted }
        #expect(state.isWaiting)
        await clock.sleeping()
        clock.advance(by: .seconds(3))
        await Self.until { state.items.isEmpty }
        #expect(quits.withLock { $0 } == 0)

        setting(state, false)
        state.enqueue(folder.appending(path: "second.zip"))
        await Self.until { state.hasCompleted }
        #expect(state.isWaiting)
        await clock.sleeping()
        clock.advance(by: .seconds(3))
        var quitsTold = quit.makeAsyncIterator()
        await quitsTold.next()
        #expect(state.items.count == 1)
    }

    /// With "Quit app" off, the queue empties once the wait after its extractions is over, and the
    /// window then shows what it shows empty, to drop more on. A failure stays, for its error to
    /// be read.
    @Test
    func emptiesOnceEveryArchiveIsExtracted() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let clock = TestClock()
        let quits = Mutex(0)
        let state = ArchivesState(
            store: try Self.store(in: folder), clock: clock, terminate: { quits.withLock { $0 += 1 } },
            extract: { url, _, _, _ in
                url.lastPathComponent == "failing.zip"
                    ? .failure(.archive(.encrypted)) : .success(url.deletingPathExtension())
            })

        state.enqueue([folder.appending(path: "first.zip"), folder.appending(path: "second.zip")])
        await Self.until { state.hasCompleted }
        #expect(state.isWaiting)
        await clock.sleeping()
        clock.advance(by: .seconds(3) - .nanoseconds(1))
        #expect(clock.sleepers == 1)
        #expect(state.items.count == 2)
        clock.advance(by: .nanoseconds(1))
        await Self.until { state.items.isEmpty }
        #expect(!state.isWaiting)
        #expect(quits.withLock { $0 } == 0)

        state.enqueue([folder.appending(path: "third.zip"), folder.appending(path: "failing.zip")])
        await Self.until { state.hasCompleted }
        #expect(state.hasErrors)
        #expect(!state.isWaiting)
        #expect(clock.sleepers == 0)
        #expect(state.items.count == 2)
    }

    /// Stopping, as the app quits, cancels what's extracting, starts nothing more, and says it's
    /// done once every extraction has ended.
    @Test
    func stopsWhenTheAppQuits() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let started = Mutex(0)
        let ended = Mutex(0)
        let (starts, starting) = AsyncStream<Void>.makeStream()
        // A clock that never moves: what sleeps on it, extracts until it's cancelled.
        let never = TestClock()
        let state = ArchivesState(
            store: try Self.store(in: folder), limit: 2,
            extract: { url, _, _, _ in
                started.withLock { $0 += 1 }
                defer { ended.withLock { $0 += 1 } }
                starting.yield()
                do {
                    try await never.sleep(for: .seconds(1))
                    return .success(url.deletingPathExtension())
                } catch {
                    return .failure(.archive(.cancelled))
                }
            })

        state.enqueue((0..<4).map { folder.appending(path: "archive \($0).zip") })
        var startsTold = starts.makeAsyncIterator()
        await startsTold.next()
        await startsTold.next()
        #expect(state.isExtracting)
        let (stopped, stopping) = AsyncStream<Void>.makeStream()
        state.stop {
            stopping.yield()
        }
        state.enqueue(folder.appending(path: "later.zip"))
        var stops = stopped.makeAsyncIterator()
        await stops.next()

        #expect(ended.withLock { $0 } == 2)
        #expect(started.withLock { $0 } == 2)
        #expect(!state.isExtracting)
        #expect(state.items.count == 4)
        #expect(state.items.allSatisfy { if case .error = $0.status { true } else { false } })
    }

    /// An archive that's done or failed, queued again, extracts again, in place of what it was,
    /// and from where it's queued from now; one waiting or extracting isn't queued twice, and
    /// keeps where it was queued from.
    @Test
    func queuesAnArchiveAgainOnceItsDone() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let calls = Mutex([String: Int]())
        let gate = Gate()
        let state = ArchivesState(
            store: try Self.store(in: folder), limit: 1,
            extract: { url, _, _, _ in
                let name = url.lastPathComponent
                let call = calls.withLock { calls in
                    calls[name, default: 0] += 1
                    return calls[name, default: 0]
                }
                if name == "slow.zip" {
                    await gate.pass()
                }
                return name == "failing.zip" && call == 1
                    ? .failure(.archive(.encrypted)) : .success(url.deletingPathExtension())
            })
        let failing = folder.appending(path: "failing.zip")
        let slow = folder.appending(path: "slow.zip")

        state.enqueue(failing, from: .window)
        await Self.until { state.hasCompleted }
        #expect(state.hasErrors)
        #expect(state.items.map(\.source) == [.window])

        state.enqueue(slow)
        state.enqueue(failing)
        // Extracting, and waiting.
        state.enqueue(slow, from: .window)
        state.enqueue(failing, from: .window)
        #expect(state.items.map(\.url) == [slow, failing])
        #expect(state.items.map(\.status) == [.extracting, .pending])
        #expect(state.items.map(\.source) == [.elsewhere, .elsewhere])

        gate.open()
        await Self.until { state.hasCompleted }
        #expect(!state.hasErrors)
        #expect(calls.withLock { $0 } == ["failing.zip": 2, "slow.zip": 1])
    }

    /// An archive extracting has its own progress, as its extraction tells it.
    @Test
    func showsEachArchivesProgress() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = Gate()
        let state = ArchivesState(
            store: try Self.store(in: folder), limit: 2,
            extract: { url, _, _, onProgress in
                onProgress(url.lastPathComponent == "first.zip" ? 0.25 : 0.5)
                await gate.pass()
                return .success(url.deletingPathExtension())
            })

        state.enqueue([folder.appending(path: "first.zip"), folder.appending(path: "second.zip")])
        await Self.until { state.items.map(\.progress) == [0.25, 0.5] }

        gate.open()
        await Self.until { state.hasCompleted }
    }

    /// An archive's progress only goes forward, as what its extraction tells arrives in tasks of
    /// its own, in any order, and isn't changed once it's done.
    @Test
    func keepsProgressOnlyForward() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = ArchivesState(store: try Self.store(in: folder))
        state.items = [
            ArchiveItem(url: folder.appending(path: "first.zip"), status: .extracting),
            ArchiveItem(url: folder.appending(path: "second.zip"), status: .success(destination: folder.path)),
        ]
        let (extracting, done) = (state.items[0].id, state.items[1].id)

        state.setProgress(0.5, of: extracting)
        state.setProgress(0.25, of: extracting)
        state.setProgress(1, of: done)

        #expect(state.items.map(\.progress) == [0.5, nil])
    }

    /// The limit is one fewer than the Mac's active cores, and at least one.
    @Test
    func leavesACoreFree() {
        #expect(ArchivesState.extractionLimit == max(1, ProcessInfo.processInfo.activeProcessorCount - 1))
    }
}

/// The main window opens where it was left while empty, kept on its screen, and goes to the top
/// right of the active screen at its minimum size once archives are queued.
@Suite
@MainActor
struct MainWindowTests {
    nonisolated static let main = CGRect(x: 0, y: 0, width: 1728, height: 1084)
    nonisolated static let above = CGRect(x: -832, y: 1117, width: 2560, height: 1410)
    nonisolated static let minimum = CGSize(width: 250, height: 232)

    /// A frame, the screens it's fitted onto, and where it goes.
    nonisolated static let fits: [(CGRect, CGRect)] = [
        // On the main screen: where it is.
        (CGRect(x: 100, y: 100, width: 400, height: 300), CGRect(x: 100, y: 100, width: 400, height: 300)),
        // Off its right edge.
        (CGRect(x: 1600, y: 300, width: 400, height: 300), CGRect(x: 1328, y: 300, width: 400, height: 300)),
        // On both screens, most on the one above.
        (CGRect(x: 1600, y: 1000, width: 400, height: 300), CGRect(x: 1328, y: 1117, width: 400, height: 300)),
        // On no screen: onto the first.
        (CGRect(x: 5000, y: 5000, width: 400, height: 300), CGRect(x: 1328, y: 784, width: 400, height: 300)),
        // Taller than its screen.
        (CGRect(x: 100, y: 50, width: 400, height: 1200), CGRect(x: 100, y: 0, width: 400, height: 1084)),
        // Smaller than the minimum.
        (CGRect(x: 100, y: 100, width: 100, height: 100), CGRect(x: 100, y: 100, width: 250, height: 232)),
    ]

    @Test(arguments: fits)
    func fitsAFrameOntoTheScreenMostOfItIsOn(frame: CGRect, fitted: CGRect) {
        #expect(MainWindow.fitted(frame, onto: [Self.main, Self.above], minimum: Self.minimum) == fitted)
    }

    @Test
    func putsAFrameInTheTopRightCorner() {
        let frame = MainWindow.topRight(of: Self.above, size: Self.minimum, margin: 16)
        #expect(frame == CGRect(x: 1462, y: 2279, width: 250, height: 232))
    }

    @Test
    func remembersWhereTheUserLeavesTheEmptyWindowOnly() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        window.orderFront(nil)
        let placement = MainWindow(store: store)
        placement.attach(window, isEmpty: true)

        let left = CGRect(x: 120, y: 140, width: 320, height: 280)
        window.setFrame(left, display: false)
        await Self.settle()
        #expect(Self.saved(store) == left)

        await placement.showQueue(from: .elsewhere)
        #expect(window.frame == Self.topRight(of: window))
        // Where it's moved with archives queued isn't remembered.
        window.setFrame(CGRect(x: 200, y: 200, width: 300, height: 300), display: false)
        await Self.settle()
        #expect(Self.saved(store) == left)
    }

    @Test
    func opensWhereTheEmptyWindowWasLeftOnItsScreen() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        let screen = NSScreen.screens[0].visibleFrame
        let offRight = CGRect(x: screen.maxX - 100, y: screen.minY + 100, width: 400, height: 300)
        store.set(NSStringFromRect(offRight), forKey: MainWindow.frameKey)

        let placement = MainWindow(store: store)
        placement.attach(window, isEmpty: true)
        let opened = MainWindow.fitted(
            offRight, onto: NSScreen.screens.map(\.visibleFrame), minimum: Self.minimumFrame(of: window))
        #expect(window.frame == opened)
        #expect(screen.contains(opened) || NSScreen.screens.count > 1)

        // SwiftUI places the window after its content is in it, before it shows it.
        window.setFrame(CGRect(x: 10, y: 10, width: 260, height: 260), display: false)
        await Self.settle()
        #expect(window.frame == opened)
        #expect(Self.saved(store) == offRight)
        withExtendedLifetime(placement) {}
    }

    @Test
    func doesNotRememberWhereTheWindowFirstOpens() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        let placement = MainWindow(store: store)
        placement.attach(window, isEmpty: true)

        let centered = CGRect(x: 30, y: 40, width: 250, height: 250)
        window.setFrame(centered, display: false)
        await Self.settle()
        #expect(window.frame == centered)
        #expect(store.string(forKey: MainWindow.frameKey) == nil)
        withExtendedLifetime(placement) {}
    }

    @Test
    func opensAtTheTopRightWithArchivesQueued() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        store.set(NSStringFromRect(CGRect(x: 100, y: 100, width: 400, height: 300)), forKey: MainWindow.frameKey)

        let placement = MainWindow(store: store)
        placement.attach(window, isEmpty: true)
        // An archive opened from Finder, before the window shows.
        await placement.showQueue(from: .elsewhere)
        window.setFrame(CGRect(x: 10, y: 10, width: 260, height: 260), display: false)
        await Self.settle()
        #expect(window.frame == Self.topRight(of: window))
    }

    /// As archives extract, the window grows by the update bar's height as it shows, its top
    /// where it is, and shrinks back as it goes.
    @Test
    func makesRoomForAnUpdateWhileArchivesExtract() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        window.orderFront(nil)
        let placement = MainWindow(store: store)
        placement.attach(window, isEmpty: false)
        let queued = window.frame

        await placement.setUpdateBar(height: UpdateBar.height)
        #expect(window.frame.maxY == queued.maxY)
        #expect(window.frame.height == queued.height + UpdateBar.height)
        #expect(window.frame.width == queued.width)

        await placement.setUpdateBar(height: 0)
        #expect(window.frame == queued)

        // Placed for archives queued while the bar shows, at the minimum with room for it.
        await placement.setUpdateBar(height: UpdateBar.height)
        await placement.showQueue(from: .elsewhere)
        #expect(window.frame.height == queued.height + UpdateBar.height)
        #expect(Self.saved(store) == nil)
    }

    /// Empty, the window grows at its bottom by the update bar's height as it shows, its top
    /// where it is, and shrinks back as it goes. Where it's left is remembered without the bar.
    @Test
    func growsTheEmptyWindowForAnUpdate() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        window.orderFront(nil)
        let placement = MainWindow(store: store)
        placement.attach(window, isEmpty: true)
        let left = CGRect(x: 120, y: 300, width: 320, height: 280)
        window.setFrame(left, display: false)
        await Self.settle()

        await placement.setUpdateBar(height: UpdateBar.height)
        await Self.settle()
        #expect(window.frame == Self.grown(left))
        #expect(Self.saved(store) == left)

        // Moved while the bar shows, it's remembered without the bar.
        let moved = CGRect(x: 200, y: 260, width: 320, height: 320)
        window.setFrame(moved, display: false)
        await Self.settle()
        let movedLeft = CGRect(x: 200, y: 300, width: 320, height: 280)
        #expect(Self.saved(store) == movedLeft)

        await placement.setUpdateBar(height: 0)
        await Self.settle()
        #expect(window.frame == movedLeft)
        #expect(Self.saved(store) == movedLeft)
    }

    /// Empty, the window opens where it was left with room for an update that already shows.
    @Test
    func opensWithRoomForAnUpdateThatShows() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        let left = CGRect(x: 120, y: 300, width: 320, height: 280)
        store.set(NSStringFromRect(left), forKey: MainWindow.frameKey)

        let placement = MainWindow(store: store)
        await placement.setUpdateBar(height: UpdateBar.height)
        placement.attach(window, isEmpty: true)
        #expect(window.frame == Self.grown(left))
        #expect(Self.saved(store) == left)
    }

    /// The window grows for the update bar over `UpdateBar.duration`, or at once for a user who
    /// asked for less motion.
    @Test(arguments: [false, true])
    func animatesTheWindowUnlessMotionIsReduced(reduces: Bool) async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        window.orderFront(nil)
        let placement = MainWindow(store: store, reducesMotion: { reduces })
        placement.attach(window, isEmpty: true)
        let left = CGRect(x: 120, y: 300, width: 320, height: 280)
        window.setFrame(left, display: false)
        await Self.settle()

        let change = await Self.watch(window) { await placement.setUpdateBar(height: UpdateBar.height) }
        #expect(window.frame == Self.grown(left))
        Self.expect(change, from: left, to: window.frame, animated: !reduces)
    }

    /// A change of the window's frame besides the update bar's.
    enum Change: CaseIterable, Sendable {
        case queueFromElsewhere, queueFromTheWindow, queueHeight, empty
    }

    /// The window's frame changes as archives are queued, as the queue grows and as it empties
    /// as it does for the update bar: over `UpdateBar.duration`, or at once for a user who asked
    /// for less motion.
    @Test(arguments: Change.allCases, [false, true])
    func animatesEveryChangeUnlessMotionIsReduced(_ change: Change, reduces: Bool) async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        window.orderFront(nil)
        let placement = MainWindow(store: store, reducesMotion: { reduces })
        placement.attach(window, isEmpty: true)
        window.setFrame(CGRect(x: 120, y: 300, width: 320, height: 280), display: false)
        await Self.settle()
        if change == .queueHeight || change == .empty {
            await placement.showQueue(from: .window)
        }
        let before = window.frame

        let watched = await Self.watch(window) {
            switch change {
                case .queueFromElsewhere: await placement.showQueue(from: .elsewhere)
                case .queueFromTheWindow: await placement.showQueue(from: .window)
                case .queueHeight: await placement.setQueue(height: 300)
                case .empty: await placement.showEmpty()
            }
        }
        #expect(window.frame != before)
        Self.expect(watched, from: before, to: window.frame, animated: !reduces)
    }

    /// What's told while the window is on its way.
    enum Told: CaseIterable, Sendable {
        case queueHeight, updateBar
    }

    /// The queue's height, or an update's bar, told as the window goes to the top right, as the
    /// app tells the height once archives are queued, fits the window there, not where it is on
    /// the way.
    @Test(arguments: Told.allCases)
    func fitsTheWindowWhereItGoes(_ told: Told) async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        window.orderFront(nil)
        let placement = MainWindow(store: store, reducesMotion: { false })
        placement.attach(window, isEmpty: true)
        window.setFrame(CGRect(x: 120, y: 300, width: 320, height: 280), display: false)
        await Self.settle()

        let before = window.frame
        // Runs until the animation starts, in this turn of the main actor: the window is where it
        // was, on its way to the corner, as the height or the bar is told.
        let queueing = Task.immediate { await placement.showQueue(from: .elsewhere) }
        #expect(window.frame == before)
        switch told {
            case .queueHeight: await placement.setQueue(height: 300)
            case .updateBar: await placement.setUpdateBar(height: UpdateBar.height)
        }
        await queueing.value
        let corner = Self.topRight(of: window)
        #expect(window.frame.maxX == corner.maxX)
        #expect(window.frame.maxY == corner.maxY)
        #expect(
            window.contentLayoutRect.height
                == (told == .queueHeight ? 300 : MainWindow.minimumSize.height + UpdateBar.height))
    }

    /// An update that goes as the window grows for it shrinks the window back to where it was,
    /// not by the bar from where it's on the way.
    @Test
    func shrinksBackFromWhereItGrowsTo() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        window.orderFront(nil)
        let placement = MainWindow(store: store, reducesMotion: { false })
        placement.attach(window, isEmpty: true)
        let left = CGRect(x: 120, y: 300, width: 320, height: 280)
        window.setFrame(left, display: false)
        await Self.settle()

        let growing = Task { await placement.setUpdateBar(height: UpdateBar.height) }
        try? await Task.sleep(for: .milliseconds(50))
        await placement.setUpdateBar(height: 0)
        await growing.value
        await Self.settle()
        #expect(window.frame == left)
        #expect(Self.saved(store) == left)
    }

    /// Archives queued as the window grows for an update put it where they put it, with room for
    /// the bar: at the top right from Finder, and at its top left from the window. The animation
    /// doesn't set its frames over that.
    @Test(arguments: [ArchiveItem.Source.elsewhere, .window])
    func placesTheQueueOverTheWindowsAnimation(from source: ArchiveItem.Source) async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        window.orderFront(nil)
        let placement = MainWindow(store: store, reducesMotion: { false })
        placement.attach(window, isEmpty: true)
        let left = CGRect(x: 120, y: 300, width: 320, height: 280)
        window.setFrame(left, display: false)
        await Self.settle()

        let growing = Task { await placement.setUpdateBar(height: UpdateBar.height) }
        try? await Task.sleep(for: .milliseconds(50))
        await placement.showQueue(from: source)
        await growing.value
        // Past where the animation would end.
        try? await Task.sleep(for: .seconds(UpdateBar.duration))
        let size = Self.minimumFrame(of: window)
        let queued =
            source == .elsewhere
            ? Self.topRight(of: window)
            : CGRect(x: left.minX, y: left.maxY - size.height, width: size.width, height: size.height)
        #expect(window.frame == Self.grown(queued))
    }

    /// Archives from the window as it grows for an update at its screen's bottom, which moves its
    /// top up, leave its top where the growth takes it, not where it is on the way.
    @Test
    func placesTheQueueFromTheWindowWhereItsGrowthTakesIt() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        let screen = NSScreen.screens[0].visibleFrame
        window.orderFront(nil)
        let placement = MainWindow(store: store, reducesMotion: { false })
        placement.attach(window, isEmpty: true)
        let low = CGRect(x: screen.minX + 120, y: screen.minY, width: 320, height: 280)
        window.setFrame(low, display: false)
        await Self.settle()

        let growing = Task { await placement.setUpdateBar(height: UpdateBar.height) }
        try? await Task.sleep(for: .milliseconds(50))
        await placement.showQueue(from: .window)
        await growing.value
        // Past where the animation would end.
        try? await Task.sleep(for: .seconds(UpdateBar.duration))
        // The growth keeps the bottom at the screen's, so it takes the top up by the bar.
        #expect(window.frame.maxY == low.maxY + UpdateBar.height)
        #expect(window.frame.minX == low.minX)
        #expect(window.frame.width == Self.minimumFrame(of: window).width)
    }

    /// As archives extract, the window is as tall as the queue, its top where it is, and no
    /// shorter than its minimum.
    @Test
    func fitsTheWindowToTheQueue() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        window.orderFront(nil)
        let placement = MainWindow(store: store)
        placement.attach(window, isEmpty: false)
        let queued = window.frame

        await placement.setQueue(height: 300)
        #expect(window.contentLayoutRect.height == 300)
        #expect(window.frame.maxY == queued.maxY)
        #expect(window.frame.width == queued.width)

        await placement.setUpdateBar(height: UpdateBar.height)
        #expect(window.contentLayoutRect.height == 300 + UpdateBar.height)
        #expect(window.frame.maxY == queued.maxY)

        await placement.setUpdateBar(height: 0)
        await placement.setQueue(height: 50)
        #expect(window.frame == queued)
        #expect(Self.saved(store) == nil)
    }

    /// Archives queued put the window at the top right as tall as the queue already is.
    @Test
    func showsTheQueueAsTallAsItIs() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        window.orderFront(nil)
        let placement = MainWindow(store: store)
        placement.attach(window, isEmpty: true)
        let left = CGRect(x: 120, y: 140, width: 320, height: 280)
        window.setFrame(left, display: false)
        await Self.settle()

        // Empty, the window stays where its user left it.
        await placement.setQueue(height: 300)
        #expect(window.frame == left)

        await placement.showQueue(from: .elsewhere)
        let corner = Self.topRight(of: window)
        #expect(window.contentLayoutRect.height == 300)
        #expect(window.frame.maxX == corner.maxX)
        #expect(window.frame.maxY == corner.maxY)
        #expect(Self.saved(store) == left)
    }

    /// Archives dropped on the window, or chosen in its open panel, leave its top left where it
    /// is, where the user looks: it takes its minimum width and the queue's height there. More
    /// from it leave it where its user moves it, and more from Finder put it at the top right.
    @Test
    func staysWhereItIsWithArchivesFromIt() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        let screen = NSScreen.screens[0].visibleFrame
        window.orderFront(nil)
        let placement = MainWindow(store: store)
        placement.attach(window, isEmpty: true)
        let left = CGRect(x: screen.minX + 120, y: screen.minY + 300, width: 320, height: 280)
        window.setFrame(left, display: false)
        await Self.settle()

        await placement.setQueue(height: 150)
        await placement.showQueue(from: .window)
        #expect(window.frame.minX == left.minX)
        #expect(window.frame.maxY == left.maxY)
        #expect(window.frame.width == Self.minimumFrame(of: window).width)
        #expect(window.contentLayoutRect.height == 150)
        #expect(Self.saved(store) == left)

        let moved = window.frame.offsetBy(dx: 200, dy: -100)
        window.setFrame(moved, display: false)
        await Self.settle()
        await placement.showQueue(from: .window)
        #expect(window.frame == moved)

        await placement.showQueue(from: .elsewhere)
        let corner = Self.topRight(of: window)
        #expect(window.frame.maxX == corner.maxX)
        #expect(window.frame.maxY == corner.maxY)
        #expect(Self.saved(store) == left)
    }

    /// Archives from the window that make it reach below its screen move it up, `margin` from
    /// the screen's bottom, its left where it is.
    @Test
    func movesUpForAQueueFromItBelowItsScreen() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        let screen = NSScreen.screens[0].visibleFrame
        window.orderFront(nil)
        let placement = MainWindow(store: store)
        placement.attach(window, isEmpty: true)
        let low = CGRect(x: screen.minX + 120, y: screen.minY + 20, width: 320, height: 280)
        window.setFrame(low, display: false)
        await Self.settle()

        await placement.setQueue(height: 400)
        await placement.showQueue(from: .window)
        #expect(window.frame.minX == low.minX)
        #expect(window.frame.minY == screen.minY + MainWindow.margin)
        #expect(window.contentLayoutRect.height == 400)
    }

    /// As the queue empties, the window takes the size it was last left at empty, its top left
    /// where it is, and where its user leaves it is remembered again.
    @Test
    func showsTheEmptyWindowAgainWhereItIs() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        let screen = NSScreen.screens[0].visibleFrame
        window.orderFront(nil)
        let placement = MainWindow(store: store)
        placement.attach(window, isEmpty: true)
        let left = CGRect(x: screen.minX + 120, y: screen.minY + 300, width: 320, height: 280)
        window.setFrame(left, display: false)
        await Self.settle()
        await placement.showQueue(from: .window)
        let moved = window.frame.offsetBy(dx: 200, dy: -100)
        window.setFrame(moved, display: false)
        await Self.settle()

        await placement.showEmpty()
        #expect(
            window.frame == CGRect(x: moved.minX, y: moved.maxY - left.height, width: left.width, height: left.height))
        #expect(Self.saved(store) == left)

        let leftAgain = window.frame.offsetBy(dx: -50, dy: 20)
        window.setFrame(leftAgain, display: false)
        await Self.settle()
        #expect(Self.saved(store) == leftAgain)
    }

    /// Never left empty, the window takes the size it first opens at, with room for the update
    /// bar while one shows: at the top right, it stays there.
    @Test
    func showsTheEmptyWindowAgainAtItsFirstSize() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        window.orderFront(nil)
        let placement = MainWindow(store: store, reducesMotion: { true })
        placement.attach(window, isEmpty: false)
        await placement.setUpdateBar(height: UpdateBar.height)
        let queued = window.frame

        await placement.showEmpty()
        let first = window.frameRect(forContentRect: CGRect(origin: .zero, size: MainWindow.emptySize)).size
        #expect(
            window.frame
                == CGRect(
                    x: queued.minX, y: queued.maxY - first.height - UpdateBar.height, width: first.width,
                    height: first.height + UpdateBar.height))
        #expect(Self.saved(store) == nil)
    }

    /// The queue emptied as the window grows for an update near its screen's bottom, which
    /// moves its top up, leaves its top where the growth takes it, not where it is on the way.
    @Test
    func showsTheEmptyWindowWhereItsGrowthTakesIt() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        let screen = NSScreen.screens[0].visibleFrame
        window.orderFront(nil)
        let placement = MainWindow(store: store, reducesMotion: { false })
        placement.attach(window, isEmpty: true)
        let left = CGRect(x: screen.minX + 120, y: screen.minY + MainWindow.margin, width: 320, height: 140)
        window.setFrame(left, display: false)
        await Self.settle()
        await placement.showQueue(from: .window)
        let queued = window.frame

        let growing = Task { await placement.setUpdateBar(height: UpdateBar.height) }
        try? await Task.sleep(for: .milliseconds(50))
        await placement.showEmpty()
        await growing.value
        // Past where the animation would end.
        try? await Task.sleep(for: .seconds(UpdateBar.duration))
        // The growth keeps the bottom `margin` above the screen's, so it takes the top up.
        let bottom = max(queued.maxY - queued.height - UpdateBar.height, screen.minY + MainWindow.margin)
        let top = bottom + queued.height + UpdateBar.height
        #expect(
            window.frame
                == CGRect(
                    x: left.minX, y: top - left.height - UpdateBar.height, width: left.width,
                    height: left.height + UpdateBar.height))
    }

    /// A queue taller than the screen takes the screen's height, `margin` from its top and
    /// bottom, and the list scrolls.
    @Test
    func fitsTheWindowToTheQueueNoTallerThanItsScreen() async {
        let (store, window, suite) = Self.make()
        defer { Self.end(window, suite) }
        window.orderFront(nil)
        let placement = MainWindow(store: store)
        placement.attach(window, isEmpty: false)

        await placement.setQueue(height: 10_000)
        let screen = (window.screen ?? NSScreen.main!).visibleFrame
        #expect(window.frame.height == screen.height - 2 * MainWindow.margin)
        #expect(window.frame.minY == screen.minY + MainWindow.margin)
        #expect(window.frame.maxY == screen.maxY - MainWindow.margin)
    }

    @Test
    func capsAHeightAtTheScreen() {
        #expect(MainWindow.capped(500, minimum: 132, to: Self.main, margin: 16) == 500)
        #expect(MainWindow.capped(5000, minimum: 132, to: Self.main, margin: 16) == 1052)
        #expect(MainWindow.capped(50, minimum: 132, to: Self.main, margin: 16) == 132)
    }

    /// A store of its own, a titled window not yet shown, and the store's name.
    static func make() -> (UserDefaults, NSWindow, String) {
        let suite = "MainWindowTests-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return (store, window, suite)
    }

    static func end(_ window: NSWindow, _ suite: String) {
        window.orderOut(nil)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    /// `frame` grown at its bottom by the update bar, its top where it is.
    static func grown(_ frame: CGRect) -> CGRect {
        CGRect(
            x: frame.minX, y: frame.minY - UpdateBar.height, width: frame.width,
            height: frame.height + UpdateBar.height)
    }

    /// The heights a window takes, as it posts them.
    @MainActor
    /// How `change` moved the window: its frame just as the change started, and how long the
    /// change took.
    struct Watched {
        var atStart: CGRect
        var took: Duration
    }

    /// Runs `change` and watches it move `window`. The frame at its start is read in the turn
    /// of the main actor in which it started, before any step of an animation could run, however
    /// slow the Mac is.
    static func watch(_ window: NSWindow, _ change: @escaping @MainActor () async -> Void) async -> Watched {
        let clock = ContinuousClock()
        let start = clock.now
        let changing = Task.immediate { await change() }
        let atStart = window.frame
        await changing.value
        return Watched(atStart: atStart, took: start.duration(to: clock.now))
    }

    /// Expects a change of the window from `before` to `after`: animated, it left the window at
    /// `before` as it started and took `UpdateBar.duration`, which a slow Mac only stretches. At
    /// once, it left the window at `after` as it started.
    static func expect(
        _ watched: Watched, from before: CGRect, to after: CGRect, animated: Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(
            watched.atStart == (animated ? before : after), "\(before) → \(watched.atStart) → \(after)",
            sourceLocation: sourceLocation)
        if animated {
            // Half of it, for the clocks of the animation and of the test.
            #expect(
                watched.took >= .seconds(UpdateBar.duration / 2), "took \(watched.took)",
                sourceLocation: sourceLocation)
        }
    }

    static func saved(_ store: UserDefaults) -> CGRect? {
        store.string(forKey: MainWindow.frameKey).map(NSRectFromString)
    }

    static func minimumFrame(of window: NSWindow) -> CGSize {
        CGSize(
            width: MainWindow.minimumSize.width + window.frame.width - window.contentLayoutRect.width,
            height: MainWindow.minimumSize.height + window.frame.height - window.contentLayoutRect.height)
    }

    static func topRight(of window: NSWindow) -> CGRect {
        let screen = MainWindow.activeScreen ?? window.screen ?? NSScreen.main!
        return MainWindow.topRight(
            of: screen.visibleFrame, size: minimumFrame(of: window), margin: MainWindow.margin)
    }

    /// Lets the window post what it posts once its frame is set, while the main actor is free:
    /// a run of the main run loop from it would hold up other tests' work on it.
    static func settle() async {
        try? await Task.sleep(for: .milliseconds(50))
    }
}

/// The queue is as tall as its header and its rows, up to `maxVisibleRows` of them.
@Suite
@MainActor
struct QueueHeightTests {
    @Test
    func showsUpToTheMostRows() {
        #expect(ArchiveView.listHeight(rows: 3, rowHeight: 33) == 99)
        #expect(ArchiveView.listHeight(rows: 20, rowHeight: 33) == 660)
        #expect(ArchiveView.listHeight(rows: 30, rowHeight: 33) == 660)
    }

    /// Laid out in a window at its minimum size, with no room for the list, as archives are first
    /// queued, the queue tells its height: the header's and its rows', all of them, or
    /// `maxVisibleRows` of them.
    @Test
    func tellsTheHeightOfItsRows() async {
        let three = await Self.queueHeight(listing: 3)
        let row = await Self.queueHeight(listing: 4) - three
        let header = three - 3 * row
        #expect(row > 20 && row < 50)
        #expect(header >= ArchiveView.minimumHeaderHeight)
        // Taller than the window, most of the rows aren't laid out.
        #expect(await Self.queueHeight(listing: 20) == header + 20 * row)
        #expect(await Self.queueHeight(listing: 40) == header + 20 * row)
    }

    /// The header above the list is its minimum height while what it shows fits, and grows to
    /// fit what doesn't.
    @Test
    func fitsTheHeaderToWhatItShows() async {
        let row = await Self.queueHeight(listing: 4) - Self.queueHeight(listing: 3)
        // That all is done.
        #expect(await Self.queueHeight(Self.done(3)) == ArchiveView.minimumHeaderHeight + 3 * row)
        // What's extracting, its progress, and how many more are extracting and waiting.
        #expect(await Self.queueHeight(listing: 3) - 3 * row > ArchiveView.minimumHeaderHeight)
        // Archives done, and some failed: what the empty window says.
        let failed = [ArchiveItem(url: URL(fileURLWithPath: "/tmp/bad.zip"), status: .error("Corrupted"))]
        #expect(await Self.queueHeight(Self.done(2) + failed) == ArchiveView.minimumHeaderHeight + 3 * row)
    }

    /// As the last archive extracting fails, the others done, the header shows what the empty
    /// window says, above the list, which stays.
    @Test
    func showsTheDropMessageAsTheLastFails() async {
        let row = await Self.queueHeight(listing: 4) - Self.queueHeight(listing: 3)
        let current = ArchiveItem(url: URL(fileURLWithPath: "/tmp/current.zip"), status: .extracting, progress: 0.5)
        let height = await Self.queueHeight([current] + Self.done(2)) { state in
            #expect(state.items[0].id == current.id)
            state.items[0].status = .error("Corrupted")
        }
        #expect(height == ArchiveView.minimumHeaderHeight + 3 * row)
    }

    static func done(_ count: Int) -> [ArchiveItem] {
        (1...count).map {
            ArchiveItem(url: URL(fileURLWithPath: "/tmp/\($0).zip"), status: .success(destination: "/tmp/\($0)"))
        }
    }

    /// The height the view tells for an archive extracting, and `listing` more waiting below it.
    static func queueHeight(listing: Int) async -> CGFloat {
        await queueHeight(
            [ArchiveItem(url: URL(fileURLWithPath: "/tmp/current.zip"), status: .extracting, progress: 0.5)]
                + (1...listing).map { ArchiveItem(url: URL(fileURLWithPath: "/tmp/\($0).zip"), status: .pending) })
    }

    /// The height the view tells for `items`, after `change`, if any, once it's told one before.
    static func queueHeight(
        _ items: [ArchiveItem], then change: ((ArchivesState) -> Void)? = nil
    ) async -> CGFloat {
        final class Told { var height: CGFloat = 0 }
        let told = Told()
        let state = ArchivesState()
        state.items = items
        let view = ArchiveView(state: state, updates: .preview(.idle)) { told.height = $0 }
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: MainWindow.minimumSize),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        defer { window.orderOut(nil) }
        // Until it's told the rows' height, and then a little longer, for any change after, while
        // the main actor is free: a run of the main run loop from it would hold up other tests'
        // work on it.
        func settle() async {
            var settled = 0
            for _ in 0..<100 where settled < 5 {
                try? await Task.sleep(for: .milliseconds(20))
                if told.height > 0 { settled += 1 }
            }
        }
        await settle()
        if let change {
            change(state)
            await settle()
        }
        return told.height
    }
}

/// The panel a click on the empty window opens enables folders and what Archives extracts, no
/// more, and shows once however often it's asked for.
@Suite
@MainActor
struct ArchivePickerTests {
    nonisolated static let extensions = ArchiveFormat.all.flatMap(\.fileExtensions)

    @Test(arguments: extensions)
    func enablesEveryExtensionArchivesExtracts(_ fileExtension: String) throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("archive.\(fileExtension)")
        FileManager.default.createFile(atPath: file.path, contents: Data())
        #expect(ArchivePicker.accepts(file))
    }

    @Test(arguments: ["archive.xz", "notes.txt", "paper.pdf", "README", "archive.zip.txt"])
    func disablesWhatArchivesDoesNotExtract(_ name: String) throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(name)
        FileManager.default.createFile(atPath: file.path, contents: Data())
        #expect(!ArchivePicker.accepts(file))
    }

    @Test
    func enablesFoldersToLookInButNotPackages() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let inside = folder.appendingPathComponent("Downloads", isDirectory: true)
        let app = folder.appendingPathComponent("Tool.app", isDirectory: true)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        #expect(ArchivePicker.accepts(inside))
        #expect(!ArchivePicker.accepts(app))
    }

    @Test
    func showsOnePanelForADoubleClick() async throws {
        let picker = ArchivePicker()
        var chosen: [URL]?
        picker.choose { chosen = $0 }
        picker.choose { chosen = $0 }
        try #require(await Self.wait { !Self.panels.isEmpty })
        #expect(Self.panels.count == 1)
        #expect(picker.isChoosing)

        Self.panels.first?.cancel(nil)
        #expect(await Self.wait { !picker.isChoosing })
        #expect(chosen == nil)
    }

    static var panels: [NSOpenPanel] {
        NSApp.windows.compactMap { $0 as? NSOpenPanel }.filter(\.isVisible)
    }

    static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ArchivePickerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Whether `condition` holds within 5 seconds, while the main actor is free: a run of the
    /// main run loop from it would hold up other tests' work on it.
    static func wait(for condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}

/// The bar at the bottom of the main window takes the room the window grows by for it only once
/// it has it: before, it hangs below the window, and takes none.
@Suite
@MainActor
struct UpdateBarTests {
    @Test(arguments: [false, true])
    func takesItsRoomOnlyOnceItHasIt(hasRoom: Bool) {
        let updates = Updates.preview(
            .available(UpdateRelease(version: "0.2.0"), isDownloaded: false), appName: "Archives",
            currentVersion: "0.1.0")
        let bar = NSHostingView(rootView: UpdateBar(updates: updates, hasRoom: hasRoom, isVisible: hasRoom))
        #expect(bar.fittingSize.height == (hasRoom ? UpdateBar.height : 0))
    }
}
