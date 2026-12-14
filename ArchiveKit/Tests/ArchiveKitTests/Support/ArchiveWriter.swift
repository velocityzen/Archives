import ArchiveKit
import CArchive
import Darwin
import Foundation

/// An entry to write into an archive.
struct Entry: Hashable, Sendable, CustomStringConvertible {
    enum Kind: Hashable, Sendable {
        case file([UInt8], executable: Bool = false)
        case directory
        case symlink(String)
        case hardlink(String)
    }

    var path: String
    var kind: Kind
    /// Seconds since 1970, or the writer's default.
    var modified: Int? = nil
    /// The entry's mode, or 644 for a file, 755 for an executable, a folder or a symlink.
    var permissions: Int? = nil
    /// Seconds since 1970 it was made at, which `paxFull` keeps when it's before `modified`.
    var created: Int? = nil
    /// Extended attributes the archive carries for it, by name, which pax keeps.
    var attributes: [String: [UInt8]] = [:]

    var description: String {
        let time = (modified.map { " @\($0)" } ?? "") + (permissions.map { " " + String($0, radix: 8) } ?? "")
        switch kind {
            case .file(let bytes, let executable):
                let shown = bytes.count <= 16 ? "\(bytes)" : "\(bytes.count) bytes"
                return "\(path.debugDescription): file\(executable ? " +x" : "") \(shown)\(time)"
            case .directory:
                return "\(path.debugDescription): directory\(time)"
            case .symlink(let target):
                return "\(path.debugDescription) -> \(target.debugDescription)"
            case .hardlink(let target):
                return "\(path.debugDescription) => \(target.debugDescription)"
        }
    }
}

/// The formats and filters libarchive writes, for archives the tests make. `pax` is the pax
/// tar writes by default, which keeps only what ustar can't; `paxFull` keeps every time an
/// entry has, its creation time too.
enum WriteFormat: String, CaseIterable, Sendable {
    case pax, paxFull, gnutar, ustar, zip, sevenZip, raw
}

enum WriteFilter: String, CaseIterable, Sendable {
    case none, gzip, bzip2, xz
}

extension WriteFormat {
    /// The format Archives extracts what this writes as, with `filter`.
    func archiveFormat(_ filter: WriteFilter = .none) -> ArchiveFormat {
        switch (self, filter) {
            case (.zip, _): .zip
            case (.sevenZip, _): .sevenZip
            case (.raw, .bzip2): .bzip2
            case (.raw, _): .gzip
            case (_, .none): .tar
            case (_, .gzip): .tarGz
            case (_, .bzip2): .tarBz2
            case (_, .xz): .tarXz
        }
    }
}

struct WriteError: Error, CustomStringConvertible {
    let description: String
}

/// Writes archives with libarchive, in the UTF-8 locale the extractor reads them in.
enum ArchiveWriter {
    /// Writes `entries` to `url`. `options` are libarchive's writer options, such as
    /// "zip:compression=store".
    static func write(
        _ entries: [Entry],
        format: WriteFormat,
        filter: WriteFilter = .none,
        options: String? = nil,
        to url: URL
    ) throws(WriteError) {
        let locale = newlocale(LC_CTYPE_MASK, "UTF-8", nil)
        let previous = uselocale(locale)
        defer {
            uselocale(previous)
            freelocale(locale)
        }

        let archive = archive_write_new()!
        defer { archive_write_free(archive) }

        func check(_ status: Int32, _ step: String) throws(WriteError) {
            guard status >= ARCHIVE_WARN else {
                let message = archive_error_string(archive).map { String(cString: $0) } ?? "?"
                throw WriteError(description: "\(step): \(message)")
            }
        }

        switch format {
            case .pax: try check(archive_write_set_format_pax_restricted(archive), "pax")
            case .paxFull: try check(archive_write_set_format_pax(archive), "full pax")
            case .gnutar: try check(archive_write_set_format_gnutar(archive), "gnutar")
            case .ustar: try check(archive_write_set_format_ustar(archive), "ustar")
            case .zip: try check(archive_write_set_format_zip(archive), "zip")
            case .sevenZip: try check(archive_write_set_format_7zip(archive), "7zip")
            case .raw: try check(archive_write_set_format_raw(archive), "raw")
        }
        switch filter {
            case .none: break
            case .gzip: try check(archive_write_add_filter_gzip(archive), "gzip")
            case .bzip2: try check(archive_write_add_filter_bzip2(archive), "bzip2")
            case .xz: try check(archive_write_add_filter_xz(archive), "xz")
        }
        if let options {
            try check(archive_write_set_options(archive, options), "options \(options)")
        }
        try check(archive_write_open_filename(archive, url.path), "open")

        for spec in entries {
            let entry = archive_entry_new()!
            defer { archive_entry_free(entry) }

            archive_entry_set_pathname_utf8(entry, spec.path)
            if let modified = spec.modified {
                archive_entry_set_mtime(entry, modified, 0)
            }
            if let created = spec.created {
                archive_entry_set_birthtime(entry, created, 0)
            }
            for (name, value) in spec.attributes.sorted(by: { $0.key < $1.key }) {
                value.withUnsafeBytes { bytes in
                    archive_entry_xattr_add_entry(entry, name, bytes.baseAddress, bytes.count)
                }
            }
            switch spec.kind {
                case .file(let bytes, let executable):
                    archive_entry_set_filetype(entry, UInt32(S_IFREG))
                    archive_entry_set_perm(entry, mode_t(spec.permissions ?? (executable ? 0o755 : 0o644)))
                    archive_entry_set_size(entry, Int64(bytes.count))
                case .directory:
                    archive_entry_set_filetype(entry, UInt32(S_IFDIR))
                    archive_entry_set_perm(entry, mode_t(spec.permissions ?? 0o755))
                case .symlink(let target):
                    archive_entry_set_filetype(entry, UInt32(S_IFLNK))
                    archive_entry_set_perm(entry, 0o755)
                    archive_entry_set_symlink_utf8(entry, target)
                case .hardlink(let target):
                    archive_entry_set_filetype(entry, UInt32(S_IFREG))
                    archive_entry_set_perm(entry, 0o644)
                    archive_entry_set_hardlink_utf8(entry, target)
            }
            try check(archive_write_header(archive, entry), "header of \(spec)")

            if case .file(let bytes, _) = spec.kind, !bytes.isEmpty {
                let written = bytes.withUnsafeBytes { buffer in
                    archive_write_data(archive, buffer.baseAddress, buffer.count)
                }
                guard written == bytes.count else {
                    throw WriteError(description: "data of \(spec): wrote \(written)")
                }
            }
        }
        try check(archive_write_close(archive), "close")
    }

    /// The archive's bytes, written to a file in `sandbox` and read back.
    static func bytes(
        _ entries: [Entry],
        format: WriteFormat,
        filter: WriteFilter = .none,
        in sandbox: Sandbox
    ) throws(WriteError) -> [UInt8] {
        let url = sandbox.file("written-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try write(entries, format: format, filter: filter, to: url)
        return FileManager.default.contents(atPath: url.path).map(Array.init) ?? []
    }
}

/// An entry as libarchive reads it back from an archive a test wrote.
struct ReadEntry: Sendable {
    let path: String
    let isFolder: Bool
    let mode: Int
    /// Its modification time, or `nil` when the archive holds none.
    let modified: Int?
}

extension ArchiveWriter {
    /// The entries of `archive`, as libarchive reads them, in the order it reads them, which
    /// isn't always the order they were written in. Its 7-Zip writer keeps one entry of each
    /// name, and puts them in an order of its own: written "Docs" 755, then "docs" 700, it
    /// reads back "docs" 700, then "Docs" 755.
    static func entries(of archive: URL) -> [ReadEntry] {
        guard let reader = archive_read_new() else {
            return []
        }
        defer { archive_read_free(reader) }
        archive_read_support_format_all(reader)
        archive_read_support_filter_all(reader)
        guard archive_read_open_filename(reader, archive.path, 10_240) == ARCHIVE_OK else {
            return []
        }
        var entries: [ReadEntry] = []
        var entry: OpaquePointer?
        while archive_read_next_header(reader, &entry) == ARCHIVE_OK, let entry {
            let path = String(cString: archive_entry_pathname(entry))
            entries.append(
                ReadEntry(
                    path: path.hasSuffix("/") ? String(path.dropLast()) : path,
                    isFolder: archive_entry_filetype(entry) == mode_t(S_IFDIR), mode: Int(archive_entry_perm(entry)),
                    modified: archive_entry_mtime_is_set(entry) != 0 ? Int(archive_entry_mtime(entry)) : nil))
        }
        return entries
    }
}
