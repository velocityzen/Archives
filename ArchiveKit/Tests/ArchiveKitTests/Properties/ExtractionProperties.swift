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
}
