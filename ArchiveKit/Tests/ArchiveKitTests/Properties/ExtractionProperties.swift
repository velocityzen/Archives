import ArchiveKit
import Foundation
import HegelTesting
import Testing

@Suite(.hegel)
struct ExtractionProperties {
    /// Notes what the tree holds that the property has to reach.
    static func record(_ tree: Tree, _ tc: TestCase) throws {
        if tree.entries.isEmpty { try tc.event("no entries") }
        for entry in tree.entries {
            switch entry.kind {
                case .file(let bytes, _) where bytes.count > 65_536: try tc.event("a file over 64 KiB")
                case .symlink: try tc.event("a symlink")
                case .hardlink: try tc.event("a hard link")
                default: break
            }
            if entry.path.unicodeScalars.contains(where: { !$0.isASCII }) {
                try tc.event("a name that isn't ASCII")
            }
            if entry.path.utf8.split(separator: UInt8(ascii: "/")).count == 3 {
                try tc.event("three folders deep")
            }
            if let permissions = entry.permissions, permissions & 0o200 == 0 {
                try tc.event("an item its owner can't write")
            }
        }
        for (index, entry) in tree.entries.enumerated() where entry.kind == .directory {
            if tree.entries[..<index].contains(where: { $0.path.hasPrefix(entry.path + "/") }) {
                try tc.event("a folder after what's in it")
            }
        }
    }

    /// Whether the item at `relative` under `destination` has a path too long to open, as
    /// macOS writes names, decomposed: nothing can reach it by its full path.
    static func isPastPathMax(_ relative: String, under destination: URL) -> Bool {
        destination.path.utf8.count + 1 + relative.decomposedStringWithCanonicalMapping.utf8.count
            >= Int(PATH_MAX)
    }

    /// Notes what the property has to reach on disk: a path longer than PATH_MAX, as macOS
    /// writes names, decomposed; and quarantine on items their owner can't write.
    static func record(_ tree: Tree, quarantined: Bool, under destination: URL, _ tc: TestCase) throws {
        if tree.entries.contains(where: { isPastPathMax($0.path, under: destination) }) {
            try tc.event("a path past PATH_MAX")
        }
        for entry in tree.entries {
            if case .hardlink(let target) = entry.kind,
                isPastPathMax(entry.path, under: destination) || isPastPathMax(target, under: destination)
            {
                try tc.event("a hard link to or from a path past PATH_MAX")
                if [entry.path, target].contains(where: {
                    destination.path.utf8.count + 1 + $0.utf8.count >= Int(PATH_MAX)
                }) {
                    try tc.event("a hard link to or from a path past PATH_MAX however it's written")
                }
            }
        }
        if quarantined {
            try tc.event("quarantined")
            if tree.entries.contains(where: { ($0.permissions ?? 0o644) & 0o200 == 0 }) {
                try tc.event("quarantined, with an item its owner can't write")
            }
        }
    }

    /// An archive libarchive writes extracts to what was written: the same folders, files with
    /// the same bytes and executable bits, symlinks to the same targets, hard links to the
    /// files they name at any depth, files and folders with the times and modes they were
    /// written with, whatever order they're in; and all of it quarantined when the archive is,
    /// read-only or not, and none of it when it isn't.
    @Test
    func extractsWhatWasWritten() async throws {
        try await property { tc in
            let policy = try #draw(Policies.archive, from: tc)
            let (format, filter) = policy
            let longNames = try #draw(.bool(), from: tc)
            let entry = longNames ? DrawnEntry.any(names: Names.long, depth: 1...5) : DrawnEntry.any
            let drawn = try #draw(.array(of: entry, count: 0...12), from: tc)
            let quarantined = try #draw(.bool(), from: tc)
            let sandbox = Sandbox()
            let tree = Tree(drawn, for: format)
            try Self.record(tree, tc)
            try Self.record(tree, quarantined: quarantined, under: sandbox.destination, tc)
            let archive = sandbox.file("archive")
            try ArchiveWriter.write(tree.entries, format: format, filter: filter, to: archive)
            if quarantined {
                Disk.setQuarantine(QuarantineTests.value, on: archive)
            }

            let result = await TestExtractor.extract(
                archive, as: format.archiveFormat(filter), into: sandbox.destination)

            #expect(result.failure == nil)
            #expect(Disk.items(under: sandbox.destination) == tree.expected)
            let umask = Disk.umask()
            for entry in tree.entries {
                switch entry.kind {
                    case .file, .directory:
                        if let modified = entry.modified {
                            let time = Disk.modificationTime(of: entry.path, under: sandbox.destination)
                            #expect(time == modified, "\(entry)")
                        }
                        if let permissions = entry.permissions {
                            let mode = Disk.mode(of: entry.path, under: sandbox.destination)
                            #expect(mode == permissions & ~umask, "\(entry)")
                        }
                    case .hardlink(let target):
                        let link = Disk.identity(of: entry.path, under: sandbox.destination)
                        #expect(
                            link != nil && link == Disk.identity(of: target, under: sandbox.destination), "\(entry)")
                    default:
                        break
                }
            }
            for path in tree.expected.map(\.path) + [""] {
                let quarantine = Disk.quarantine(of: path, under: sandbox.destination)
                #expect((quarantine != nil) == quarantined, "\(path.debugDescription)")
            }
        }
    }

    /// A file compressed with gzip or bzip2 extracts as its name without the extension, with
    /// the bytes it was made of.
    @Test
    func extractsACompressedFile() async throws {
        try await property { tc in
            let filter = try #draw(.element(of: [WriteFilter.gzip, .bzip2]), from: tc)
            let contents = try #draw(Contents.any, from: tc)
            let base = try #draw(Names.any.filter { $0.utf8.count <= 250 }, from: tc)
            let format = WriteFormat.raw.archiveFormat(filter)

            let sandbox = Sandbox()
            let archive = sandbox.file(base + "." + format.fileExtensions[0])
            try ArchiveWriter.write(
                [Entry(path: "data", kind: .file(contents))], format: .raw, filter: filter, to: archive)

            let result = await TestExtractor.extract(archive, as: format, into: sandbox.destination)

            #expect(result.failure == nil)
            #expect(
                Disk.items(under: sandbox.destination)
                    == [Item(path: base, kind: .file(contents: contents, executable: false))])
        }
    }

    /// An extraction cancelled at any entry ends promptly with `cancelled`, and one that isn't
    /// cancelled extracts everything. Either way, what's on disk is part of what was written,
    /// all of it quarantined, and nothing outside the destination changes.
    @Test
    func endsWhenCancelled() async throws {
        try await property { tc in
            let policy = try #draw(Policies.archive, from: tc)
            let (format, filter) = policy
            let drawn = try #draw(.array(of: DrawnEntry.any, count: 0...12), from: tc)
            let tree = Tree(drawn, for: format)

            let sandbox = Sandbox()
            let archive = sandbox.file("archive")
            try ArchiveWriter.write(tree.entries, format: format, filter: filter, to: archive)
            Disk.setQuarantine(QuarantineTests.value, on: archive)
            let before = sandbox.outside()
            let destination = sandbox.destination
            let archiveFormat = format.archiveFormat(filter)

            let run = try await tc.withRandomCancellation(
                checkpoints: 0...tree.entries.count, endsWithin: .seconds(10)
            ) { cancellation in
                await TestExtractor.extract(
                    archive, as: archiveFormat, into: destination,
                    onEntry: { _ in cancellation.checkpoint() })
            }

            let items = Disk.items(under: destination)
            if run.cancelledAt == nil {
                try tc.event("not cancelled")
                #expect(run.value.failure == nil)
                #expect(items == tree.expected)
            } else {
                try tc.event("cancelled")
                #expect(run.value.failure == .cancelled)
                #expect(Set(items.map(\.path)).isSubset(of: tree.expected.map(\.path)))
            }
            for path in items.map(\.path) + [""] {
                #expect(Disk.quarantine(of: path, under: destination) != nil, "\(path.debugDescription)")
            }
            #expect(sandbox.outside() == before)
        }
    }

    /// An entry at a path of the names "a" and "b", one to three deep, so most paths are
    /// written more than once, or under what an earlier entry made something else: a file, a
    /// folder of any mode, its owner able to enter it or not, and, when a test case draws them,
    /// a symlink, or a hard link to any of those paths. Symlinks and hard links fail most
    /// archives they're in, as one is written through or links to nothing, so some test cases
    /// have neither.
    static func overlapping(symlinks: Bool, hardlinks: Bool) -> Gen<Entry> {
        var kinds: [Gen<Entry.Kind>] = [
            zip(Gen.bytes(count: 0...8), .bool()).map { .file($0, executable: $1) },
            .just(.directory),
        ]
        if symlinks {
            kinds.append(Gen.element(of: ["a", "b", "a/b", "missing", ".", "../outside"]).map { .symlink($0) })
        }
        if hardlinks {
            kinds.append(Gen.element(of: ["a", "b", "a/b", "b/a", "a/a", "missing"]).map { .hardlink($0) })
        }
        return zip(
            Gen.array(of: .element(of: ["a", "b"]), count: 1...3).map { $0.joined(separator: "/") },
            Gen<Entry.Kind>.oneOf(kinds),
            Permissions.any,
            Gen.optional(FinishProperties.folderMode)
        )
        .map { path, kind, permissions, folderMode in
            Entry(path: path, kind: kind, permissions: kind == .directory ? folderMode : permissions)
        }
    }

    /// A tar or a zip whose entries land on each other, a path written again, a file where a
    /// folder is, a folder where a file or a symlink is, a link where anything is, extracts as
    /// macOS's tar extracts it, on the same libarchive: both succeed, with the same items, of
    /// the same modes and link counts, or both fail. Where ArchiveKit means to differ, it's held
    /// to what it says it does: a folder gets its last entry's mode, even one after what's in
    /// it, where tar gives it its first entry's, and none after what's in it; a hard link to
    /// itself is left as it is; and a folder entry replaces a symlink at its path at any depth,
    /// where tar replaces one only at the archive's top level.
    @Test
    func extractsOverlappingEntriesAsTarDoes() async throws {
        try await property { tc in
            // Not 7-Zip, whose writer keeps one entry of each path.
            let format = try #draw(.element(of: [WriteFormat.pax, .gnutar, .ustar, .zip]), from: tc)
            let symlinks = try #draw(.bool(), from: tc)
            // Zip holds no hard links.
            let hardlinks = format == .zip ? false : try tc.draw(.bool(), named: "hardlinks")
            var entries = try #draw(
                .array(of: Self.overlapping(symlinks: symlinks, hardlinks: hardlinks), count: 1...8), from: tc)
            // A folder entry at a symlink's path, after it, which the draws above seldom make
            // below the archive's top level.
            let symlinkIndices = entries.indices.filter {
                if case .symlink = entries[$0].kind { true } else { false }
            }
            if !symlinkIndices.isEmpty, try tc.draw(.bool(), named: "folderAtASymlink") {
                let symlink = try tc.draw(.element(of: symlinkIndices), named: "symlink")
                let at = try tc.draw(.int(in: (symlink + 1)...entries.count), named: "at")
                let folderMode = try tc.draw(.optional(FinishProperties.folderMode), named: "folderMode")
                entries.insert(Entry(path: entries[symlink].path, kind: .directory, permissions: folderMode), at: at)
            }
            if Set(entries.map(\.path)).count < entries.count {
                try tc.event("a path written again")
            }
            if format == .zip { try tc.event("a zip") }
            if entries.contains(where: { $0.kind == .directory && ($0.permissions ?? 0o755) & 0o500 != 0o500 }) {
                try tc.event("a folder its owner can't read or enter")
            }
            // Whether a symlink is at the path of the folder entry at `index` as it's extracted:
            // the last entry at that path made one, and no entry above it since replaced a
            // folder it's in. A folder entry above it keeps what's in the folder, and a hard
            // link to itself, which is left as it is, changes nothing.
            func symlinked(_ index: Int) -> Bool {
                let path = entries[index].path
                guard entries[index].kind == .directory else {
                    return false
                }
                for earlier in entries[..<index].reversed() {
                    if case .hardlink(let target) = earlier.kind, target == earlier.path {
                        continue
                    }
                    if earlier.path == path {
                        if case .symlink = earlier.kind { return true } else { return false }
                    }
                    if path.hasPrefix(earlier.path + "/"), earlier.kind != .directory {
                        return false
                    }
                }
                return false
            }
            let replaced = entries.indices.filter(symlinked)
            if !replaced.isEmpty { try tc.event("a folder entry after a symlink at its path") }
            if replaced.contains(where: { entries[$0].path.contains("/") }) {
                try tc.event("a folder entry after a symlink at its path below the top")
            }

            // A link to itself is left as it is, where tar removes what's there and fails. So
            // tar is given the archive without it, or, with nothing at its path yet, with a link
            // to nothing there, which both fail. A folder entry replaces a symlink at its path,
            // where tar keeps one below the archive's top level, and fails what's written in the
            // folder through it. So tar is given a file there first: it replaces a symlink with
            // a file at any depth, and the file with the folder.
            let forTar = entries.enumerated().flatMap { index, entry -> [Entry] in
                if replaced.contains(index) {
                    return [Entry(path: entry.path, kind: .file([])), entry]
                }
                guard case .hardlink(let target) = entry.kind, target == entry.path else {
                    return [entry]
                }
                let made = entries[..<index].contains { $0.path == entry.path || $0.path.hasPrefix(entry.path + "/") }
                return made ? [] : [Entry(path: entry.path, kind: .hardlink("missing"))]
            }
            let linksToItself = entries.contains {
                if case .hardlink(let target) = $0.kind { target == $0.path } else { false }
            }
            if linksToItself { try tc.event("a link to itself") }

            let sandbox = Sandbox()
            let archive = sandbox.file("overlapping")
            try ArchiveWriter.write(entries, format: format, to: archive)
            let archiveForTar = sandbox.file("for-tar")
            try ArchiveWriter.write(forTar, format: format, to: archiveForTar)
            // Beside the destination, with a path as long.
            let byTar = sandbox.destination.deletingLastPathComponent().appendingPathComponent("destinatio2")
            try FileManager.default.createDirectory(at: byTar, withIntermediateDirectories: false)
            let tarSucceeded = try shell("/usr/bin/tar", ["-xf", archiveForTar.path, "-C", byTar.path]) == 0

            guard let result = await extract(archive, as: format.archiveFormat(), into: sandbox.destination) else {
                return
            }

            switch (result, tarSucceeded) {
                case (.success, true): try tc.event("both extracted")
                case (.failure(let failure), false): try tc.event("both failed: \(failure.kind)")
                default: break
            }
            #expect(result.isSuccess == tarSucceeded, "\(result)")
            if tarSucceeded, result.isSuccess {
                // Read before the items: each walk lets the owner enter every folder it reads.
                let attributes = Disk.attributes(openingUnder: sandbox.destination)
                let attributesByTar = Disk.attributes(openingUnder: byTar)
                let items = Disk.items(under: byTar)
                #expect(Disk.items(under: sandbox.destination) == items)
                // A folder gets its last entry's mode, even after what's in it, or the mode a
                // folder is made with: tar's would be its first entry's, and none after what's
                // in it.
                var expected = attributesByTar.mapValues { [$0.mode, $0.links] }
                let umask = Disk.umask()
                let folders = Dictionary(grouping: entries.filter { $0.kind == .directory }, by: \.path)
                for item in items where item.kind == .directory {
                    if (folders[item.path]?.count ?? 0) > 1 { try tc.event("a folder with several entries") }
                    expected[item.path]?[0] =
                        (folders[item.path]?.last.map { $0.permissions ?? 0o755 } ?? 0o777) & ~umask
                }
                #expect(attributes.mapValues { [$0.mode, $0.links] } == expected)
            }
        }
    }

    /// What ends an extraction, put among entries that extract: a name longer than the 255
    /// bytes a name can have, a path with `..`, or a hard link to nothing.
    enum Ending: String, Sendable, CaseIterable {
        case longName, escaping, linkToNothing
    }

    /// An entry that ends the extraction, wherever it is among others, fails it, and what was
    /// extracted before it is quarantined, with the folders it's in and the destination, as
    /// Extractor says: whether the extraction succeeds or not.
    @Test
    func quarantinesWhateverEndsTheExtraction() async throws {
        try await property { tc in
            let policy = try #draw(Policies.archive, from: tc)
            let (format, filter) = policy
            let drawn = try #draw(.array(of: DrawnEntry.any, count: 0...12), from: tc)
            let tree = Tree(drawn, for: format)
            let hardlinks = format == .pax || format == .gnutar
            let ending = try #draw(.element(of: hardlinks ? Ending.allCases : [.longName, .escaping]), from: tc)
            let folders = tree.items.filter { $0.value == .directory }.keys.sorted()
            let entry: Entry
            switch ending {
                case .longName:
                    let length = try #draw(.oneOf(.element(of: [256, 257, 1024]), .int(in: 256...1024)), from: tc)
                    var folder: String?
                    if !folders.isEmpty {
                        folder = try #draw(.optional(.element(of: folders)), from: tc)
                    }
                    let name = String(repeating: "x", count: length)
                    entry = Entry(path: folder.map { $0 + "/" + name } ?? name, kind: .file(Array("long".utf8)))
                case .escaping:
                    let path = try #draw(.element(of: ["../escaped", "a/../../escaped", "./..", ".."]), from: tc)
                    entry = Entry(path: path, kind: .file(Array("escaped".utf8)))
                case .linkToNothing:
                    entry = Entry(path: "link-to-nothing", kind: .hardlink("missing-target"))
            }
            let position = try #draw(.int(in: 0...tree.entries.count), from: tc)
            var entries = tree.entries
            entries.insert(entry, at: position)

            let sandbox = Sandbox()
            let archive = sandbox.file("archive")
            try ArchiveWriter.write(entries, format: format, filter: filter, to: archive)
            Disk.setQuarantine(QuarantineTests.value, on: archive)

            let result = await TestExtractor.extract(
                archive, as: format.archiveFormat(filter), into: sandbox.destination)

            let attributes = Disk.attributes(under: sandbox.destination)
            try tc.event(ending.rawValue)
            if attributes.count > 1 { try tc.event("more than one item left") }
            switch (ending, result.failure) {
                case (.escaping, .unsafePath(let path)?): #expect(path == entry.path)
                case (.longName, .unwritable?), (.linkToNothing, .unwritable?): break
                default: Issue.record("Ended otherwise: \(result)")
            }
            let unquarantined = attributes.filter { $0.value.quarantine == nil }.keys.sorted()
            #expect(unquarantined.isEmpty)
            #expect(Disk.quarantine(of: "", under: sandbox.destination) != nil)
        }
    }

    /// Archives with paths longer than PATH_MAX, which libarchive reaches by changing the
    /// process's working folder, extract side by side in this process, each into its own
    /// destination: each to what was written, and nothing outside its destination changes. In
    /// a helper, each extraction has a process, and a working folder, of its own.
    @Test
    func extractsDeepArchivesSideBySide() async throws {
        try await property { tc in
            let policy = try #draw(Policies.archive, from: tc)
            let (format, filter) = policy
            let count = try #draw(.int(in: 2...4), from: tc)
            let drawn = try #draw(
                .array(
                    of: .array(of: DrawnEntry.any(names: Names.long, depth: 5...7), count: 1...8),
                    count: count...count),
                from: tc)

            let trees = drawn.map { Tree($0, for: format) }
            let sandboxes = trees.map { _ in Sandbox() }
            var archives: [URL] = []
            for (tree, sandbox) in zip(trees, sandboxes) {
                let archive = sandbox.file("archive")
                try ArchiveWriter.write(tree.entries, format: format, filter: filter, to: archive)
                archives.append(archive)
            }
            let before = sandboxes.map { $0.outside() }
            let destinations = sandboxes.map(\.destination)
            if trees.filter({ $0.entries.contains { Self.isPastPathMax($0.path, under: destinations[0]) } }).count > 1 {
                try tc.event("more than one archive past PATH_MAX")
            }

            let archiveFormat = format.archiveFormat(filter)
            let results = await withTaskGroup(of: (Int, Result<Void, ArchiveError>).self) { group in
                for (index, (archive, destination)) in zip(archives, destinations).enumerated() {
                    group.addTask {
                        (index, await Extractor.extract(archive, as: archiveFormat, into: destination))
                    }
                }
                var results: [Int: Result<Void, ArchiveError>] = [:]
                for await (index, result) in group {
                    results[index] = result
                }
                return results
            }

            for (index, tree) in trees.enumerated() {
                #expect(results[index]?.failure == nil, "\(index)")
                #expect(Disk.items(under: destinations[index]) == tree.expected, "\(index)")
                #expect(sandboxes[index].outside() == before[index], "\(index)")
            }
        }
    }

    /// Modification times from a menu around the ones a Mac's file system can't hold, before
    /// 1678 or after 2262, which its signed 64-bit nanoseconds hold, and the ones 32 bits
    /// can't; or any of a trillion seconds either way.
    static let anyTime: Gen<Int> = .oneOf(
        .element(of: [
            0, -1, 2_147_483_647, 2_147_483_648, 4_294_967_296, 9_223_372_036, 9_223_372_037, -9_223_372_036,
            -9_223_372_037, 10_000_000_000, -10_000_000_000, 253_402_300_799, -62_135_596_800,
        ]),
        .int(in: -1_000_000_000_000...1_000_000_000_000)
    )

    /// What a timed entry is: a file, a folder, or a hard link to a file.
    enum Timed: String, Sendable, CaseIterable {
        case file, folder, hardlink
    }

    /// An entry extracts whatever its modification time, as libarchive lets a file's time
    /// through when it can't be set, with a warning, and LibArchive lets a header's warning
    /// through: a folder or a hard link with a time the file system can't hold extracts as a
    /// file with that time does. A file or a folder with a time it holds gets that time. A hard
    /// link carries no time of its own: libarchive takes a link with no data as not deciding
    /// its item's metadata, as GNU tar does. Only tar's formats hold all of these times: zip
    /// holds 32 bits of them, and 7-Zip none before 1601.
    @Test
    func extractsEntriesWithAnyTime() async throws {
        try await property { tc in
            let format = try #draw(.element(of: [WriteFormat.pax, .gnutar]), from: tc)
            let timed = try #draw(.element(of: Timed.allCases), from: tc)
            let modified = try #draw(Self.anyTime, from: tc)

            let entries: [Entry]
            let expected: Set<Item>
            switch timed {
                case .file:
                    entries = [Entry(path: "item", kind: .file(Array("item".utf8)), modified: modified)]
                    expected = [Item(path: "item", kind: .file(contents: Array("item".utf8), executable: false))]
                case .folder:
                    entries = [Entry(path: "item", kind: .directory, modified: modified)]
                    expected = [Item(path: "item", kind: .directory)]
                case .hardlink:
                    entries = [
                        Entry(path: "target", kind: .file(Array("target".utf8))),
                        Entry(path: "item", kind: .hardlink("target"), modified: modified),
                    ]
                    let file = Item.Kind.file(contents: Array("target".utf8), executable: false)
                    expected = [Item(path: "target", kind: file), Item(path: "item", kind: file)]
            }
            try tc.event(timed.rawValue)
            if abs(modified) > 9_223_372_036 { try tc.event("a time the file system can't hold") }

            let sandbox = Sandbox()
            let archive = sandbox.file("timed.tar")
            try ArchiveWriter.write(entries, format: format, to: archive)

            let result = await TestExtractor.extract(archive, as: .tar, into: sandbox.destination)

            #expect(result.failure == nil)
            #expect(Disk.items(under: sandbox.destination) == expected)
            // The time the archive holds, which its format may not hold as drawn.
            let held = ArchiveWriter.entries(of: archive).last { $0.path == "item" }?.modified
            if held != modified { try tc.event("a time the format doesn't hold") }
            if timed != .hardlink, let held, abs(held) <= 9_223_372_036 {
                try tc.event("a time the file system holds")
                #expect(Disk.modificationTime(of: "item", under: sandbox.destination) == held)
            }
        }
    }
}
