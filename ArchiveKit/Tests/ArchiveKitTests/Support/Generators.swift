import ArchiveKit
import Foundation
import HegelTesting

/// Names a file can have, from a menu of the ones that break code: not ASCII, decomposed, a
/// leading combining mark that makes one `Character` with the `/` before it, the 255-byte
/// limit, spaces and control characters. All lowercase, so no two differ only in case, which
/// the file system can't tell apart.
enum Names {
    static let menu: [String] = [
        "a", "b", "file.txt", "café", "e\u{301}cole", "日本語", "🙂", "with space", " lead",
        "trail ", "-dash", ".hidden", "...", "\u{301}mark", "tab\tname", "new\nline",
        "back\\slash", "colon:name", "%41", "~",
        String(repeating: "x", count: 255),
        String(repeating: "é", count: 127),
    ]

    /// A name from the menu, or one drawn from an alphabet of letters, digits, dots and
    /// characters that aren't ASCII.
    static let any: Gen<String> = .oneOf(
        .element(of: menu),
        Gen.string(of: .characters("az09 .-_éü日🙂"), count: 1...24)
            .filter { $0 != "." && $0 != ".." }
    )

    /// Names as long as a name can be, 255 bytes, and 381 as macOS writes "é" decomposed:
    /// three make a path longer than PATH_MAX under the sandbox's destination.
    static let long: Gen<String> = .element(of: [
        String(repeating: "x", count: 255),
        String(repeating: "é", count: 127),
        String(repeating: "日", count: 85),
    ])

    /// A relative path of one to three names, as its names: a name starting with a combining
    /// mark makes one `Character` with the `/` before it, so a path can't be split at them.
    static func path(of names: Gen<String>) -> Gen<[String]> {
        Gen.array(of: names, count: 1...3)
    }

    static let path: Gen<[String]> = path(of: any)
}

/// Bytes to put in a file: a size from a menu of libarchive's and the formats' block sizes, or
/// any up to a few kilobytes, filled from a drawn seed.
enum Contents {
    static let size: Gen<Int> = .oneOf(
        .element(of: [0, 1, 511, 512, 513, 10_240, 65_535, 65_536, 65_537, 200_000]),
        .int(in: 0...4_096)
    )

    static let any: Gen<[UInt8]> = zip(size, Gen<UInt8>.integer()).map { size, seed in
        (0..<size).map { UInt8(truncatingIfNeeded: $0 &* Int(seed | 1) &+ $0 >> 8) }
    }
}

/// Modification times every format can hold: from 1980, zip's first year, to 2037, before a
/// 32-bit time ends.
enum Times {
    static let any: Gen<Int?> = .optional(
        .oneOf(
            .element(of: [315_619_200, 946_684_800, 2_145_916_799]),
            .int(in: 315_619_200...2_145_916_799)
        )
    )
}

/// Modes an archive may give: read-only, owner-only, executable. The owner can always read, so
/// the tests can; a folder's owner can always enter it.
enum Permissions {
    static let any: Gen<Int?> = .optional(
        .element(of: [0o644, 0o755, 0o444, 0o400, 0o600, 0o500, 0o700, 0o555]))
}

/// What an entry of an archive the tests write can be, before it's given a path.
enum Kinds {
    static let symlinkTargets = ["a", "../b", "file.txt", "/elsewhere/absolute", "missing", "日本語", "."]

    /// A file, a folder, a symlink, or a hard link to the file a drawn index picks among those
    /// written before it.
    static let any: Gen<DrawnKind> = .oneOf(
        zip(Contents.any, .bool()).map { DrawnKind.file($0, executable: $1) },
        .just(.directory),
        Gen.element(of: symlinkTargets).map { DrawnKind.symlink($0) },
        Gen.int(in: 0...63).map { DrawnKind.hardlink(index: $0) }
    )
}

enum DrawnKind: Sendable, CustomStringConvertible {
    case file([UInt8], executable: Bool)
    case directory
    case symlink(String)
    case hardlink(index: Int)

    var description: String {
        switch self {
            case .file(let bytes, let executable):
                "file\(executable ? " +x" : "") \(bytes.count <= 16 ? "\(bytes)" : "\(bytes.count) bytes")"
            case .directory: "directory"
            case .symlink(let target): "symlink -> \(target.debugDescription)"
            case .hardlink(let index): "hardlink to file #\(index)"
        }
    }
}

struct DrawnEntry: Sendable, CustomStringConvertible {
    let components: [String]
    let kind: DrawnKind
    let modified: Int?
    let permissions: Int?

    var path: String { components.joined(separator: "/") }

    var description: String {
        "\(path.debugDescription): \(kind)\(modified.map { " @\($0)" } ?? "")"
            + (permissions.map { " " + String($0, radix: 8) } ?? "")
    }

    static func any(names: Gen<String>) -> Gen<DrawnEntry> {
        zip(Names.path(of: names), Kinds.any, Times.any, Permissions.any)
            .map { DrawnEntry(components: $0, kind: $1, modified: $2, permissions: $3) }
    }

    static let any: Gen<DrawnEntry> = any(names: Names.any)
}

/// The archive a list of drawn entries makes, and what extracting it puts on disk. An entry that
/// would land on or under one written before it that isn't a folder, or on a path already
/// written, is left out: overwriting is a property of its own. A folder's entry may come after
/// an entry inside it, which made the folder first.
struct Tree {
    private(set) var entries: [Entry] = []
    /// What each path holds, keyed by the path: String equality is canonical, as the file
    /// system's names are, so a decomposed name is the same key as its composed one.
    private(set) var items: [String: Item.Kind] = [:]
    private var files: [String] = []
    /// Folders made for an entry inside them, which have no entry of their own yet.
    private var made: Set<String> = []

    /// The tree `format` holds of `drawn`: hard links only in tar, and only the entries
    /// libarchive reads back as written. `linkable` says which paths a hard link can have and
    /// point to: libarchive links by full paths, which can't be longer than PATH_MAX.
    init(_ drawn: [DrawnEntry], for format: WriteFormat, linkable: (String) -> Bool = { _ in true }) {
        let hardlinks = format == .pax || format == .gnutar
        for entry in drawn where Self.readsBack(entry, in: format) {
            add(entry, hardlinks: hardlinks, linkable: linkable)
        }
    }

    /// Whether libarchive reads `entry` back as the entry it was written as. In zip, a name with
    /// a backslash and no slash is read as Windows writes paths, each backslash a separator. In
    /// tar on a Mac, an entry named "._" and more is the AppleDouble metadata of the entry
    /// after it, as macOS's tar reads it. FormatTests checks both.
    static func readsBack(_ entry: DrawnEntry, in format: WriteFormat) -> Bool {
        switch format {
            case .zip: !entry.path.contains("\\")
            case .pax, .gnutar, .ustar: !(entry.components.last ?? "").hasPrefix("._")
            case .sevenZip, .raw: true
        }
    }

    private mutating func add(_ drawn: DrawnEntry, hardlinks: Bool, linkable: (String) -> Bool) {
        let components = drawn.components
        let ancestors = (1..<components.count).map { components.prefix($0).joined(separator: "/") }
        let isFolder = if case .directory = drawn.kind { true } else { false }
        let folderMadeFirst = isFolder && made.contains(drawn.path)
        guard
            items[drawn.path] == nil || folderMadeFirst,
            ancestors.allSatisfy({ items[$0] == nil || items[$0] == .directory })
        else {
            return
        }

        let kind: Entry.Kind
        let item: Item.Kind
        var permissions = drawn.permissions
        switch drawn.kind {
            case .file(let bytes, let executable):
                let mode = drawn.permissions ?? (executable ? 0o755 : 0o644)
                kind = .file(bytes, executable: executable)
                item = .file(contents: bytes, executable: mode & 0o100 != 0)
                permissions = mode
                files.append(drawn.path)
            case .directory:
                kind = .directory
                item = .directory
                permissions = drawn.permissions.map { $0 | 0o500 }
            case .symlink(let target):
                kind = .symlink(target)
                item = .symlink(target: target)
                permissions = nil
            case .hardlink(let index):
                guard hardlinks, !files.isEmpty else { return }
                let target = files[index % files.count]
                guard linkable(drawn.path), linkable(target) else { return }
                kind = .hardlink(target)
                item = items[target]!
                permissions = nil
        }
        for ancestor in ancestors where items[ancestor] == nil {
            items[ancestor] = .directory
            made.insert(ancestor)
        }
        made.remove(drawn.path)
        items[drawn.path] = item
        entries.append(Entry(path: drawn.path, kind: kind, modified: drawn.modified, permissions: permissions))
    }

    /// The items extracting the archive puts under the destination.
    var expected: Set<Item> {
        Set(items.map { Item(path: $0.key, kind: $0.value) })
    }
}

/// The formats libarchive writes that Archives extracts, with the filters each takes.
enum Policies {
    static let archive: Gen<(WriteFormat, WriteFilter)> = .oneOf(
        zip(Gen.element(of: [WriteFormat.pax, .gnutar]), Gen.element(of: WriteFilter.allCases)),
        Gen.element(of: [WriteFormat.zip, .sevenZip]).map { ($0, WriteFilter.none) }
    )
}
