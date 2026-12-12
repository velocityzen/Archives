import ArchiveKit
import CArchive
import Darwin
import Foundation
import Synchronization

/// A tree the benchmarks archive and extract.
public enum Shape: Hashable, Sendable, CustomStringConvertible {
    /// `count` files of `size` bytes of text, 50 to a folder, with an entry for each folder.
    case files(count: Int, size: Int)
    /// One file of `bytes` bytes.
    case file(bytes: Int, content: Content)
    /// A chain of `depth` folders, each with a file in it.
    case deep(depth: Int)
    /// `count` files at the bottom of five folders whose names are 250 bytes long, so their
    /// paths are past PATH_MAX, 1,024 bytes.
    case longPaths(count: Int)
    /// `count` files, each with a hard link to it in another folder.
    case hardLinks(count: Int)
    /// `count` empty folders, 100 to a folder, each with its times.
    case folders(count: Int)

    public var description: String {
        switch self {
            case .files(let count, let size): "files-\(count)x\(size)"
            case .file(let bytes, let content): "file-\(bytes)-\(content)"
            case .deep(let depth): "deep-\(depth)"
            case .longPaths(let count): "long-\(count)"
            case .hardLinks(let count): "links-\(count)"
            case .folders(let count): "folders-\(count)"
        }
    }

    /// The entries an archive of this shape holds, in the order they're written: each folder's
    /// entry before what's in it, as tar writes them.
    var entries: [Entry] {
        switch self {
            case .files(let count, let size):
                return stride(from: 0, to: count, by: 50).flatMap { first in
                    let folder = "folder-\(first / 50)"
                    return [Entry(path: folder, kind: .directory)]
                        + (first..<min(first + 50, count)).map { index in
                            Entry(
                                path: "\(folder)/file-\(index).txt", kind: .file(Content.text.bytes(size, seed: index)))
                        }
                }

            case .file(let bytes, let content):
                return [Entry(path: "data", kind: .file(content.bytes(bytes, seed: 1)))]

            case .deep(let depth):
                var path = ""
                return (1...depth).flatMap { level in
                    path += (path.isEmpty ? "" : "/") + "level-\(level)"
                    return [
                        Entry(path: path, kind: .directory),
                        Entry(path: "\(path)/file.txt", kind: .file(Content.text.bytes(256, seed: level))),
                    ]
                }

            case .longPaths(let count):
                var path = ""
                let folders = (1...5).map { level in
                    path += (path.isEmpty ? "" : "/") + String(repeating: "n", count: 248) + "-\(level)"
                    return Entry(path: path, kind: .directory)
                }
                return folders
                    + (0..<count).map { index in
                        Entry(path: "\(path)/file-\(index).txt", kind: .file(Content.text.bytes(256, seed: index)))
                    }

            case .hardLinks(let count):
                return [Entry(path: "files", kind: .directory)]
                    + (0..<count).map { index in
                        Entry(path: "files/file-\(index).txt", kind: .file(Content.text.bytes(1_024, seed: index)))
                    }
                    + [Entry(path: "links", kind: .directory)]
                    + (0..<count).map { index in
                        Entry(path: "links/link-\(index).txt", kind: .hardlink("files/file-\(index).txt"))
                    }

            case .folders(let count):
                return stride(from: 0, to: count, by: 100).flatMap { first in
                    let folder = "folder-\(first / 100)"
                    return [Entry(path: folder, kind: .directory)]
                        + (first..<min(first + 100, count)).map { index in
                            Entry(path: "\(folder)/empty-\(index)", kind: .directory)
                        }
                }
        }
    }
}

/// What a file holds.
public enum Content: Hashable, Sendable, CustomStringConvertible {
    /// Words, as source code or prose is, which compresses as they do.
    case text
    /// Bytes that don't compress, as a photo's or a video's.
    case random

    public var description: String {
        switch self {
            case .text: "text"
            case .random: "random"
        }
    }

    private static let words = Array(
        """
        archive extract folder file entry path quarantine link symlink header block data stream \
        compress inflate deflate read write open close name mode time owner group size offset
        """.split(separator: " ").map { Array($0.utf8) + [UInt8(ascii: " ")] }
    )

    /// `count` bytes of this content, the same for the same seed on every run.
    func bytes(_ count: Int, seed: Int) -> [UInt8] {
        var state = UInt64(truncatingIfNeeded: seed) &* 0x9E37_79B9_7F4A_7C15 | 1
        func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(count + 16)
        switch self {
            case .text:
                while bytes.count < count {
                    bytes += Self.words[Int(next() % UInt64(Self.words.count))]
                    if next() % 12 == 0 {
                        bytes.append(UInt8(ascii: "\n"))
                    }
                }
            case .random:
                while bytes.count < count {
                    withUnsafeBytes(of: next()) { bytes += $0 }
                }
        }
        return Array(bytes.prefix(count))
    }
}

/// An archive's format and filter, as libarchive writes them.
public enum Format: String, Hashable, Sendable, CaseIterable {
    case tar
    case tarGz = "tar.gz"
    case tarBz2 = "tar.bz2"
    case tarXz = "tar.xz"
    case zip
    case sevenZip = "7z"
    case gzip = "gz"
    case bzip2 = "bz2"

    /// The format ArchiveKit extracts it as.
    public var archiveFormat: ArchiveFormat {
        switch self {
            case .tar: .tar
            case .tarGz: .tarGz
            case .tarBz2: .tarBz2
            case .tarXz: .tarXz
            case .zip: .zip
            case .sevenZip: .sevenZip
            case .gzip: .gzip
            case .bzip2: .bzip2
        }
    }
}

/// An entry to write into an archive.
struct Entry {
    enum Kind {
        case file([UInt8])
        case directory
        case hardlink(String)
    }

    let path: String
    let kind: Kind
}

/// The archives benchmarks extract, written once and kept in the temporary folder: the same
/// shape and format always writes the same archive, so a later run uses what an earlier one
/// wrote.
public enum Corpus {
    /// Changed whenever what a shape writes changes, so archives written before aren't used.
    static let version = 1

    static let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("ArchiveKitBenchmarks-corpus-\(version)")

    /// The quarantine a quarantined archive has, as Safari gives a download.
    static let quarantine = Array("0083;65a1b2c3;Safari;".utf8)

    private static let written = Mutex<[String: URL]>([:])

    /// The archive of `shape` as `format`, quarantined as a download is when `quarantined`,
    /// written when it isn't there yet.
    public static func archive(_ shape: Shape, as format: Format, quarantined: Bool = false) throws -> URL {
        let name = "\(shape)\(quarantined ? "-quarantined" : "").\(format.rawValue)"
        if let url = written.withLock({ $0[name] }) {
            return url
        }

        let url = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Written aside and moved in, so an archive that's there is whole.
            let aside = folder.appendingPathComponent(".\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: aside) }
            try write(shape.entries, as: format, to: aside)
            if quarantined {
                guard setxattr(aside.path, "com.apple.quarantine", quarantine, quarantine.count, 0, 0) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            if rename(aside.path, url.path) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        written.withLock { $0[name] = url }
        return url
    }

    struct WriteError: Error, CustomStringConvertible {
        let description: String
    }

    /// Writes `entries` as `format` to `url`, with libarchive, in UTF-8, every entry dated the
    /// same moment.
    static func write(_ entries: [Entry], as format: Format, to url: URL) throws {
        let archive = archive_write_new()!
        defer { archive_write_free(archive) }

        func check(_ status: Int32, _ step: String) throws {
            guard status >= ARCHIVE_WARN else {
                let message = archive_error_string(archive).map { String(cString: $0) } ?? "?"
                throw WriteError(description: "\(step): \(message)")
            }
        }

        switch format {
            case .tar, .tarGz, .tarBz2, .tarXz: try check(archive_write_set_format_pax_restricted(archive), "pax")
            case .zip: try check(archive_write_set_format_zip(archive), "zip")
            case .sevenZip: try check(archive_write_set_format_7zip(archive), "7z")
            case .gzip, .bzip2: try check(archive_write_set_format_raw(archive), "raw")
        }
        switch format {
            case .tarGz, .gzip: try check(archive_write_add_filter_gzip(archive), "gzip")
            case .tarBz2, .bzip2: try check(archive_write_add_filter_bzip2(archive), "bzip2")
            case .tarXz: try check(archive_write_add_filter_xz(archive), "xz")
            case .tar, .zip, .sevenZip: break
        }
        try check(archive_write_open_filename(archive, url.path), "open")

        for spec in entries {
            let entry = archive_entry_new()!
            defer { archive_entry_free(entry) }
            archive_entry_set_pathname_utf8(entry, spec.path)
            archive_entry_set_mtime(entry, 1_700_000_000, 0)
            switch spec.kind {
                case .file(let bytes):
                    archive_entry_set_filetype(entry, UInt32(S_IFREG))
                    archive_entry_set_perm(entry, 0o644)
                    archive_entry_set_size(entry, Int64(bytes.count))
                case .directory:
                    archive_entry_set_filetype(entry, UInt32(S_IFDIR))
                    archive_entry_set_perm(entry, 0o755)
                case .hardlink(let target):
                    archive_entry_set_filetype(entry, UInt32(S_IFREG))
                    archive_entry_set_perm(entry, 0o644)
                    archive_entry_set_hardlink_utf8(entry, target)
            }
            try check(archive_write_header(archive, entry), "header of \(spec.path)")
            if case .file(let bytes) = spec.kind, !bytes.isEmpty {
                let wrote = bytes.withUnsafeBytes { archive_write_data(archive, $0.baseAddress, $0.count) }
                guard wrote == bytes.count else {
                    throw WriteError(description: "data of \(spec.path): wrote \(wrote)")
                }
            }
        }
        try check(archive_write_close(archive), "close")
    }
}
