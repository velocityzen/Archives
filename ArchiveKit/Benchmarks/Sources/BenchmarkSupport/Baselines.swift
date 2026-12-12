import ArchiveKit
import CArchive
import Darwin
import Foundation

/// libarchive extracting on its own: the loop its `archive_read_extract` runs, with none of
/// ArchiveKit's own work. No entry's path is checked or made relative, no hard link is made
/// by ArchiveKit, nothing's quarantined and no folder is finished. The gap between it and
/// ArchiveKit is what ArchiveKit adds.
public enum Libarchive {
    /// The options the writer is made with.
    public enum Checks: Sendable {
        /// ArchiveKit's: times and modes restored, macOS metadata restored, nothing written
        /// through a symlink or to a path with `..`.
        case archiveKit
        /// Times and modes restored, and nothing else: libarchive checks no symlink on the way
        /// to an entry, which costs a system call for each folder in its path.
        case none

        var flags: Int32 {
            switch self {
                case .archiveKit:
                    ARCHIVE_EXTRACT_TIME | ARCHIVE_EXTRACT_PERM | ARCHIVE_EXTRACT_MAC_METADATA
                        | ARCHIVE_EXTRACT_SECURE_SYMLINKS | ARCHIVE_EXTRACT_SECURE_NODOTDOT
                case .none:
                    ARCHIVE_EXTRACT_TIME | ARCHIVE_EXTRACT_PERM
            }
        }
    }

    /// Extracts `source` into `destination` with libarchive alone, in UTF-8 as ArchiveKit reads
    /// names, and returns why it failed, or `nil`. `onEntry` is called with each entry's full
    /// path once it's written.
    public static func extract(
        _ source: URL,
        as format: ArchiveFormat,
        into destination: URL,
        checks: Checks,
        onEntry: (String) -> Void = { _ in }
    ) -> String? {
        let locale = newlocale(LC_CTYPE_MASK, "UTF-8", nil)
        let previous = uselocale(locale)
        defer {
            uselocale(previous)
            freelocale(locale)
        }

        let root =
            realpath(destination.path, nil).map { path in
                defer { free(path) }
                return String(cString: path)
            } ?? destination.path

        let reader = archive_read_new()!
        defer { archive_read_free(reader) }
        archive_read_support_filter_all(reader)
        if format.layout == .compressedFile {
            archive_read_support_format_raw(reader)
        } else {
            archive_read_support_format_all(reader)
        }
        guard archive_read_open_filename(reader, source.path, 64 * 1024) == ARCHIVE_OK else {
            return message(reader)
        }

        let writer = archive_write_disk_new()!
        defer { archive_write_free(writer) }
        archive_write_disk_set_options(writer, checks.flags)

        var entry: OpaquePointer?
        while true {
            let status = archive_read_next_header(reader, &entry)
            if status == ARCHIVE_EOF {
                break
            }
            guard status >= ARCHIVE_WARN, let entry else {
                return message(reader)
            }

            let name =
                format.layout == .compressedFile
                ? format.outputName(forFilename: source.lastPathComponent)
                : String(cString: archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry))
            let path = root + "/" + name
            archive_entry_set_pathname_utf8(entry, path)
            if let target = archive_entry_hardlink_utf8(entry) ?? archive_entry_hardlink(entry) {
                archive_entry_set_hardlink_utf8(entry, root + "/" + String(cString: target))
            }
            guard archive_write_header(writer, entry) >= ARCHIVE_WARN else {
                return message(writer)
            }

            if archive_entry_size_is_set(entry) == 0 || archive_entry_size(entry) > 0 {
                var buffer: UnsafeRawPointer?
                var size = 0
                var offset: Int64 = 0
                while true {
                    let read = archive_read_data_block(reader, &buffer, &size, &offset)
                    if read == ARCHIVE_EOF {
                        break
                    }
                    guard read >= ARCHIVE_WARN else {
                        return message(reader)
                    }
                    guard archive_write_data_block(writer, buffer, size, offset) >= ARCHIVE_WARN else {
                        return message(writer)
                    }
                }
            }
            guard archive_write_finish_entry(writer) >= ARCHIVE_WARN else {
                return message(writer)
            }
            onEntry(path)
        }
        guard archive_write_close(writer) >= ARCHIVE_WARN else {
            return message(writer)
        }
        return nil
    }

    /// Extracts with libarchive alone, then gives everything it wrote, and the destination, the
    /// archive's quarantine by its full path: the simplest way to quarantine what's extracted.
    /// Paths past PATH_MAX can't be reached this way.
    public static func extractQuarantining(
        _ source: URL,
        as format: ArchiveFormat,
        into destination: URL
    ) -> String? {
        let size = getxattr(source.path, "com.apple.quarantine", nil, 0, 0, 0)
        guard size > 0 else {
            return "\(source.lastPathComponent) isn't quarantined"
        }
        var quarantine = [UInt8](repeating: 0, count: size)
        getxattr(source.path, "com.apple.quarantine", &quarantine, size, 0, 0)

        var written: [String] = []
        if let failure = extract(
            source, as: format, into: destination, checks: .archiveKit, onEntry: { written.append($0) })
        {
            return failure
        }
        for path in [destination.path] + written {
            guard setxattr(path, "com.apple.quarantine", quarantine, quarantine.count, 0, XATTR_NOFOLLOW) == 0 else {
                return "setxattr \(path): \(String(cString: strerror(errno)))"
            }
        }
        return nil
    }

    private static func message(_ archive: OpaquePointer) -> String {
        archive_error_string(archive).map { String(cString: $0) } ?? "libarchive gave no reason"
    }
}

/// macOS's tar, bsdtar, which is libarchive too: extracting with it is what the app would cost
/// if it ran tar, a process each archive, as it once ran 7zz and unrar.
public enum Tar {
    /// Extracts `source` into `destination` with /usr/bin/tar, its output thrown away, and
    /// returns why it failed, or `nil`.
    public static func extract(_ source: URL, into destination: URL) -> String? {
        run("/usr/bin/tar", ["-xf", source.path, "-C", destination.path])
    }
}

/// The helper ProcessBenchmarks extracts in: ExtractionHelper, built next to the suite.
public var extractionHelper: URL {
    (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
        .deletingLastPathComponent()
        .appendingPathComponent("ExtractionHelper")
}

/// Runs `path` with `arguments`, its output thrown away and an empty environment, and returns
/// why it failed, or `nil`.
func run(_ path: String, _ arguments: [String]) -> String? {
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

    var argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var environment: [UnsafeMutablePointer<CChar>?] = [nil]

    var process: pid_t = 0
    let code = posix_spawn(&process, path, &actions, nil, &argv, &environment)
    guard code == 0 else {
        return "Couldn't start \(path): \(String(cString: strerror(code)))"
    }
    var status: Int32 = 0
    while waitpid(process, &status, 0) < 0, errno == EINTR {}
    return status == 0 ? nil : "\(path) ended with status \(status)"
}
