import CArchive
import Darwin
import FP
import FPBracket
import Synchronization

/// libarchive's handles as Brackets, and its errors as ArchiveError.
enum LibArchive {
    /// 3.4.0 first read RAR 5.
    static let minimumVersion: Int32 = 3_004_000

    static var version: String {
        String(cString: archive_version_string())
    }

    static func checkVersion() -> Result<Void, ArchiveError> {
        archive_version_number() >= minimumVersion
            ? .success(())
            : .failure(.unsupportedLibrary(version: version))
    }

    /// A reader of the file at `path`, freed once used. An archive reads with every filter and
    /// every format but raw. A compressed file reads with raw alone, and with its format's
    /// filter applied once, so a .gz holding a zip is extracted as the zip, and one holding a
    /// .gz as that .gz, as gunzip extracts them. It must be compressed in its format.
    static func reader(_ path: String, format: ArchiveFormat) -> Bracket<
        OpaquePointer, ArchiveError
    > {
        // Taken out of the format, as a closure holding it retains each of its strings.
        let (layout, filter) = (format.layout, filter(of: format))
        return Bracket(
            acquire: { openReader(path, layout: layout, filter: filter) },
            dispose: { reader in
                archive_read_free(reader)
                return .success(())
            }
        )
    }

    /// macOS reads the umask only by setting it, and setting it back. libarchive reads it so
    /// when it makes a writer and when it writes an entry's header: two at once can leave it
    /// at 0, and everything the process makes after that writable by anyone. Writers are made,
    /// headers written and the umask read one at a time.
    private static let umaskLock = Mutex(())

    /// The process's umask.
    static func umask() -> mode_t {
        umaskLock.withLock { _ in
            let mask = Darwin.umask(0)
            Darwin.umask(mask)
            return mask
        }
    }

    /// Runs `body` while no writer is made, no header written and the umask not read, each of
    /// which sets the umask to 0 for a moment. A process spawned in `body` gets the process's
    /// umask.
    static func holdingTheUmask<T: Sendable, E: Error>(_ body: () throws(E) -> T) throws(E) -> T {
        try umaskLock.withLock { _ throws(E) -> T in try body() }
    }

    /// Writes `entry`'s header with `writer`, which makes the item for it, with the options of
    /// what it is: see ``options`` and ``folderOptions``.
    static func writeHeader(_ writer: OpaquePointer, _ entry: OpaquePointer) -> Int32 {
        archive_write_disk_set_options(
            writer, archive_entry_filetype(entry) == mode_t(S_IFDIR) ? folderOptions : options)
        return umaskLock.withLock { _ in archive_write_header(writer, entry) }
    }

    /// What the writer restores: times and modes, and macOS metadata, such as a zip's __MACOSX,
    /// as ditto restores it. No entry is written through a symlink, or to a path with `..`.
    /// XATTR sets the extended attributes an entry has: the extraction gives a file only the
    /// quarantine, see ``Extraction``.
    private static let options =
        ARCHIVE_EXTRACT_TIME
        | ARCHIVE_EXTRACT_PERM
        | ARCHIVE_EXTRACT_MAC_METADATA
        | ARCHIVE_EXTRACT_XATTR
        | ARCHIVE_EXTRACT_SECURE_SYMLINKS
        | ARCHIVE_EXTRACT_SECURE_NODOTDOT

    /// A folder's: the same, but for its mode, which Finish sets once libarchive is done, as it
    /// sets the folder's times. With its mode, libarchive sets it when it closes, every folder
    /// one after another by its path, where a helper can't say it's alive: 80,000 folders take
    /// 3 seconds.
    private static let folderOptions = options & ~ARCHIVE_EXTRACT_PERM

    /// A writer to disk, freed once used. What an entry's mode should be, as tar restores it for
    /// anyone but root, is Extraction's to set; a folder's times and mode are Finish's.
    ///
    /// The writer is closed by `close`, whose failure is the extraction's. Freeing it after a
    /// failure can't hide the failure that ended the extraction.
    static func diskWriter() -> Bracket<OpaquePointer, ArchiveError> {
        Bracket(
            acquire: {
                guard let writer = umaskLock.withLock({ _ in archive_write_disk_new() }) else {
                    return .failure(.unwritable(path: "", message: "libarchive is out of memory."))
                }
                archive_write_disk_set_options(writer, options)
                return .success(writer)
            },
            dispose: { writer in
                archive_write_free(writer)
                return .success(())
            }
        )
    }

    private static func openReader(
        _ path: String, layout: ArchiveFormat.Layout, filter: Int32?
    ) -> Result<OpaquePointer, ArchiveError> {
        // Given an empty path, libarchive reads standard input, which isn't the archive.
        guard !path.isEmpty else {
            return .failure(.unreadable("The archive's path is empty."))
        }
        guard let reader = archive_read_new() else {
            return .failure(.unreadable("libarchive is out of memory."))
        }
        switch layout {
            case .archive:
                archive_read_support_filter_all(reader)
                archive_read_support_format_all(reader)
            case .compressedFile:
                // Appended, not bid for: libarchive bids every filter it has again on what one
                // decompresses, so a .gz of a .gz was decompressed twice, and data that looked
                // like lzma failed as damaged lzma.
                guard let filter else {
                    archive_read_free(reader)
                    return .failure(.unreadable("ArchiveKit has no filter for this compressed file."))
                }
                guard archive_read_append_filter(reader, filter) >= ARCHIVE_WARN else {
                    let failure = readFailure(reader)
                    archive_read_free(reader)
                    return .failure(failure)
                }
                // Raw doesn't bid on a stream of nothing, which empty reads as no entry.
                archive_read_support_format_raw(reader)
                archive_read_support_format_empty(reader)
        }

        guard archive_read_open_filename(reader, path, 64 * 1024) == ARCHIVE_OK else {
            let failure = readFailure(reader)
            archive_read_free(reader)
            return .failure(failure)
        }
        if layout == .compressedFile {
            // A filter that fails before it gives a byte, as on a file cut off, fails while
            // libarchive picks the format, which drops the failure and reads nothing. It's
            // still the reader's error.
            guard archive_errno(reader) == 0 else {
                let failure = readFailure(reader)
                archive_read_free(reader)
                return .failure(failure)
            }
            // A filter takes no byte of a file that doesn't start with its header: the file
            // isn't compressed, or not in its format.
            guard archive_filter_bytes(reader, -1) > 0 else {
                archive_read_free(reader)
                return .failure(.notCompressed)
            }
        }
        return .success(reader)
    }

    /// The libarchive filter a compressed file of `format` is in.
    private static func filter(of format: ArchiveFormat) -> Int32? {
        switch format.identifier {
            case ArchiveFormat.gzip.identifier: ARCHIVE_FILTER_GZIP
            case ArchiveFormat.bzip2.identifier: ARCHIVE_FILTER_BZIP2
            default: nil
        }
    }

    /// The path the entry is a hard link to, if it's one.
    static func hardlink(_ entry: OpaquePointer) -> String? {
        (archive_entry_hardlink_utf8(entry) ?? archive_entry_hardlink(entry))
            .map { String(cString: $0) }
    }

    /// Whether a block of an entry's data, read with `status`, was read whole. A warning there
    /// is the data failing its check, such as 7-Zip's CRC, which tar fails too, where a warning
    /// reading or writing a header, such as a time that can't be restored, is let through.
    static func readData(_ status: Int32) -> Bool {
        status == ARCHIVE_OK
    }

    static func readFailure(_ reader: OpaquePointer) -> ArchiveError {
        archive_read_has_encrypted_entries(reader) > 0
            ? .encrypted
            : .unreadable(message(reader) ?? "The archive is damaged.")
    }

    static func writeFailure(_ writer: OpaquePointer, path: String) -> ArchiveError {
        .unwritable(path: path, message: message(writer) ?? "libarchive gave no reason.")
    }

    private static func message(_ archive: OpaquePointer) -> String? {
        archive_error_string(archive).map { String(cString: $0) }
    }
}
