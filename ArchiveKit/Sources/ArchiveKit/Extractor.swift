import CArchive
import Darwin
import Dispatch
import FP
import FPBracket
import Foundation
import Synchronization

/// Extracts archives with the libarchive macOS ships.
public enum Extractor {
    /// The version of libarchive this Mac has, such as "libarchive 3.7.4".
    public static var libraryVersion: String {
        LibArchive.version
    }

    /// How many extractions this process has run itself, rather than in a helper: libarchive
    /// sets the umask of the process it runs in to 0 and back, so an app that extracts only in
    /// helpers checks that this stays 0.
    public static var extractionsInThisProcess: Int {
        Extraction.started.load(ordering: .relaxed)
    }

    /// Extracts `source`, a file of `format`, into `destination`, a folder that exists.
    ///
    /// - An archive's entries go under `destination` as they're named. An absolute path is read
    ///   as relative, and a path with `..` fails the extraction, as does an entry written
    ///   through a symlink. A hard link is made at any depth, to what's under `destination`.
    /// - A compressed file is extracted as its name without the format's extension.
    /// - When `source` is quarantined, what's extracted from it gets its quarantine, the folders
    ///   its entries are in and `destination` too, whether the extraction succeeds or not.
    /// - The first entry that can't be read or written ends the extraction, and what was
    ///   extracted before it stays.
    ///
    /// The work runs on one of GCD's worker threads, which it holds until it's done, not on Swift's
    /// cooperative pool. `onEntry` is called there with each entry's path, relative to
    /// `destination`, before the entry is written.
    /// `onProgress` is called there too, at most every quarter second, with how much of
    /// `source` has been read, from 0 to 1: how far the extraction has got. Cancelling the
    /// calling task ends the extraction before the next entry or block of data, with
    /// ``ArchiveError/cancelled``.
    public static func extract(
        _ source: URL,
        as format: ArchiveFormat,
        into destination: URL,
        onEntry: @escaping @Sendable (String) -> Void = { _ in },
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> Result<Void, ArchiveError> {
        let cancellation = Cancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // A thread of its own, as ExtractionProcess starts, costs each extraction 5 or 6
                // mallocs more, which the benchmarks of a single file find.
                DispatchQueue.global(qos: .userInitiated).async {
                    var extraction = Extraction(
                        source: source.path,
                        format: format,
                        destination: destination.path,
                        onEntry: onEntry,
                        cancellation: cancellation
                    )
                    if let onProgress {
                        extraction.onProgress = Self.paced(
                            onProgress, of: Self.size(of: source.path))
                    }
                    continuation.resume(returning: extraction.run())
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}

extension Extractor {
    /// The size of the file at `path`, or 0 when there's none, or it has none, as a FIFO.
    static func size(of path: String) -> Int64 {
        var status = stat()
        return stat(path, &status) == 0 ? Int64(status.st_size) : 0
    }

    /// How much of a file of `size` bytes `read` of them are, from 0 to 1: none of a file with
    /// no size.
    static func fraction(_ read: Int64, of size: Int64) -> Double {
        size > 0 ? min(1, max(0, Double(read) / Double(size))) : 0
    }

    /// Extraction's onProgress for `onProgress`, told how much of a file of `size` bytes has
    /// been read at the first call and then at most every quarter second, as a helper tells it.
    private static func paced(_ onProgress: @escaping @Sendable (Double) -> Void, of size: Int64)
        -> (Int64) -> Void
    {
        var told: ContinuousClock.Instant?
        return { read in
            let now = ContinuousClock.now
            guard told.map({ now - $0 >= .milliseconds(250) }) ?? true else {
                return
            }
            told = now
            onProgress(fraction(read, of: size))
        }
    }
}

/// Set when the task extracting is cancelled, read between entries and blocks.
final class Cancellation: Sendable {
    private let cancelled = Atomic<Bool>(false)

    var isCancelled: Bool {
        cancelled.load(ordering: .relaxed)
    }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }
}

/// One extraction, run synchronously on one thread.
struct Extraction {
    /// How many have started in this process.
    static let started = Atomic<Int>(0)

    let source: String
    let format: ArchiveFormat
    let destination: String
    let onEntry: @Sendable (String) -> Void
    let cancellation: Cancellation
    /// Called between entries and blocks of data with how many bytes of the archive's file
    /// have been read: what a process extracting tells the app it's alive, and how far it's
    /// got, by.
    var onProgress: (_ read: Int64) -> Void = { _ in }
    /// Called between the items Finish finishes, once the archive is read: what a process
    /// extracting tells the app it's alive by then.
    var onFinishing: () -> Void = {}

    func run() -> Result<Void, ArchiveError> {
        Self.started.add(1, ordering: .relaxed)
        return withUTF8Names {
            LibArchive.checkVersion()
                .flatMap { realDestination() }
                .flatMap { root in
                    let quarantine = Quarantine.read(source)
                    var extracted = Set<String>()
                    var quarantined = Set<String>()
                    var folders: [String: Folder] = [:]
                    let copied = copyEntries(
                        into: root, quarantine: quarantine, recording: &extracted, quarantined: &quarantined,
                        folders: &folders)
                    // Finished either way: a failure leaves what was extracted before it.
                    let finished = Finish.apply(
                        quarantine: quarantine, folders: folders, to: extracted, quarantinedFiles: quarantined,
                        under: root, onProgress: onFinishing)
                    return copied.flatMap { finished }
                }
        }
    }

    /// Tells `onProgress` how much of the archive's file `reader` has read: none until it has
    /// read a block of an entry's data, as `hasData` says. A format with its index at its end,
    /// as 7-Zip, reads it with the first header, and is at the end of the file until it reads
    /// the first entry's data.
    private func progress(_ reader: OpaquePointer, hasData: Bool) {
        onProgress(hasData ? archive_filter_bytes(reader, -1) : 0)
    }

    /// The destination's real path. libarchive refuses to write through any symlink on the
    /// way, and a path such as /var/folders, where /var is a symlink, would have one.
    private func realDestination() -> Result<String, ArchiveError> {
        guard let resolved = realpath(destination, nil) else {
            return .failure(.noDestination(destination))
        }
        defer { free(resolved) }

        let path = String(cString: resolved)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else {
            return .failure(.noDestination(destination))
        }
        return .success(path)
    }

    /// Writes every entry under `root`, recording each one's path in `extracted`, and each
    /// folder entry's mode and times in `folders`, by its path. A file given `quarantine` as it's
    /// written moves from `extracted` to `quarantined`: Finish has only the folders it's in left
    /// to quarantine. After a file `._name`, `name` is in `extracted` again: see
    /// ``describedFile(by:)``.
    private func copyEntries(
        into root: String,
        quarantine: [UInt8]?,
        recording extracted: inout Set<String>,
        quarantined: inout Set<String>,
        folders: inout [String: Folder]
    ) -> Result<Void, ArchiveError> {
        let handles = LibArchive.reader(source, format: format)
            .flatMap { reader in LibArchive.diskWriter().map { writer in (reader, writer) } }

        let umask = LibArchive.umask()
        return handles { handles in
            let (reader, writer) = handles
            // Made at the first hard link, and kept for the rest.
            var hardlinks: Hardlink?
            // Whether a block of an entry's data has been read: see progress(_:hasData:).
            var hasData = false
            // Whether a symlink has been written, which a later folder entry replaces.
            var wroteSymlink = false

            // `order` is the entry's place among the archive's entries.
            func extract(_ entry: OpaquePointer, order: Int) -> Result<Void, ArchiveError> {
                guard archive_entry_is_encrypted(entry) == 0 else {
                    return .failure(.encrypted)
                }
                return place(entry, under: root)
                    .flatMap { placed in
                        // The destination itself, such as tar's "./": nothing to write.
                        guard let placed else {
                            return .success(())
                        }
                        let relative = placed.path
                        // The mode tar restores for anyone but root: without setuid, setgid
                        // or sticky bits, and with the umask applied.
                        archive_entry_set_perm(entry, archive_entry_perm(entry) & 0o777 & ~umask)
                        extracted.insert(relative)
                        folders[relative] = Folder.take(from: entry, order: order)
                        onEntry(relative)
                        if let target = placed.hardlink {
                            let linking = hardlinks ?? Hardlink(root: root, umask: umask)
                            hardlinks = linking
                            return link(
                                entry, from: reader, at: relative, to: target, with: linking,
                                hasData: &hasData)
                        }
                        let type = archive_entry_filetype(entry)
                        if type == mode_t(S_IFLNK) {
                            wroteSymlink = true
                        } else if wroteSymlink, type == mode_t(S_IFDIR) {
                            Self.removeSymlink(at: entry)
                        }
                        return write(
                            entry, from: reader, to: writer, path: relative, quarantine: quarantine,
                            hasData: &hasData
                        )
                        .map { quarantinedHere in
                            if quarantinedHere {
                                extracted.remove(relative)
                                quarantined.insert(relative)
                            }
                            if quarantine != nil, type == mode_t(S_IFREG), Self.isAppleDouble(entry),
                                let described = Self.describedFile(by: relative)
                            {
                                extracted.insert(described)
                            }
                        }
                    }
            }

            var entries = 0
            var entry: OpaquePointer?
            while true {
                guard !cancellation.isCancelled else {
                    return .failure(.cancelled)
                }
                progress(reader, hasData: hasData)
                let status = archive_read_next_header(reader, &entry)
                if status == ARCHIVE_EOF {
                    break
                }
                guard status >= ARCHIVE_WARN, let entry else {
                    return .failure(LibArchive.readFailure(reader))
                }
                entries += 1
                if case .failure(let failure) = extract(entry, order: entries) {
                    return .failure(failure)
                }
            }

            // A compressed file of nothing has no entry: it's extracted as an empty file, as
            // gunzip extracts it.
            if format.layout == .compressedFile, entries == 0 {
                guard let empty = archive_entry_new() else {
                    return .failure(.unreadable("libarchive is out of memory."))
                }
                defer { archive_entry_free(empty) }
                archive_entry_set_size(empty, 0)
                if case .failure(let failure) = extract(empty, order: 1) {
                    return .failure(failure)
                }
            }

            guard archive_write_close(writer) >= ARCHIVE_WARN else {
                return .failure(LibArchive.writeFailure(writer, path: "."))
            }
            return .success(())
        }
    }

    /// Where an entry goes, relative to the destination, and the path it's a hard link to.
    private struct Placed {
        let path: String
        let hardlink: String?
    }

    /// Points the entry under `root`, and returns its path relative to `root`, with the path
    /// it's a hard link to, or `nil` when it's `root` itself.
    private func place(_ entry: OpaquePointer, under root: String) -> Result<
        Placed?, ArchiveError
    > {
        switch format.layout {
            case .compressedFile:
                let name = format.outputName(
                    forFilename: (source as NSString).lastPathComponent
                )
                archive_entry_set_filetype(entry, UInt32(S_IFREG))
                archive_entry_set_perm(entry, 0o644)
                Self.setPathname(of: entry, to: name, under: root)
                return .success(Placed(path: name, hardlink: nil))

            case .archive:
                // Read where libarchive keeps it, which setting the path frees.
                guard let name = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry) else {
                    return .failure(.unreadable("The archive has an entry without a name."))
                }
                let bytes = UnsafeBufferPointer(
                    start: UnsafeRawPointer(name).assumingMemoryBound(to: UInt8.self), count: strlen(name))
                return EntryPath.relative(bytes)
                    .flatMap { relative in
                        guard let relative else {
                            return .success(nil)
                        }
                        return hardlinkTarget(entry).map { target in
                            Self.setPathname(of: entry, to: relative, under: root)
                            return Placed(path: relative, hardlink: target)
                        }
                    }
        }
    }

    /// Removes the symlink at the entry's path, if one is there, as tar does before it makes a
    /// folder there: libarchive, given an absolute path, takes a symlink to a folder for the
    /// folder, and keeps it. AT_SYMLINK_NOFOLLOW_ANY fails on a symlink on the way, so nothing
    /// outside the destination is reached: libarchive refuses such an entry.
    private static func removeSymlink(at entry: OpaquePointer) {
        guard let path = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry) else {
            return
        }
        var status = stat()
        if fstatat(AT_FDCWD, path, &status, AT_SYMLINK_NOFOLLOW_ANY) == 0, status.st_mode & S_IFMT == S_IFLNK {
            unlinkat(AT_FDCWD, path, AT_SYMLINK_NOFOLLOW_ANY)
        }
    }

    /// Gives the entry the path `relative` under `root`, made where it's passed rather than in
    /// a string of its own.
    private static func setPathname(of entry: OpaquePointer, to relative: String, under root: String) {
        var root = root
        var relative = relative
        root.withUTF8 { root in
            relative.withUTF8 { relative in
                withUnsafeTemporaryAllocation(of: UInt8.self, capacity: root.count + relative.count + 2) { path in
                    _ = UnsafeMutableBufferPointer(rebasing: path[..<root.count]).initialize(from: root)
                    path[root.count] = UInt8(ascii: "/")
                    _ = UnsafeMutableBufferPointer(rebasing: path[(root.count + 1)...]).initialize(from: relative)
                    path[root.count + 1 + relative.count] = 0
                    path.withMemoryRebound(to: CChar.self) { archive_entry_set_pathname_utf8(entry, $0.baseAddress) }
                }
            }
        }
    }

    /// The path the entry is a hard link to, relative to the destination, if it's one. It has
    /// to name something under the destination, which isn't the destination itself.
    private func hardlinkTarget(_ entry: OpaquePointer) -> Result<String?, ArchiveError> {
        guard let target = LibArchive.hardlink(entry) else {
            return .success(nil)
        }
        return EntryPath.relative(target)
            .flatMap { relative in
                guard let relative else {
                    return .failure(.unsafePath(target))
                }
                return .success(relative)
            }
    }

    /// Makes the hard link at `path` to `target`, rather than libarchive, and writes the data
    /// it carries, if any, into the linked file: see ``Hardlink``.
    private func link(
        _ entry: OpaquePointer,
        from reader: OpaquePointer,
        at path: String,
        to target: String,
        with hardlinks: Hardlink,
        hasData: inout Bool
    ) -> Result<Void, ArchiveError> {
        let carriesData = archive_entry_size_is_set(entry) != 0 && archive_entry_size(entry) > 0
        return hardlinks.make(path, to: target, opening: carriesData)
            .flatMap { file in
                guard let file else {
                    return .success(())
                }
                defer { close(file) }
                return copyData(
                    from: reader, into: file, size: archive_entry_size(entry), path: path,
                    hasData: &hasData
                )
                .flatMap { Hardlink.finish(file, as: entry, for: path) }
            }
    }

    /// Writes the entry's data from `reader` into `file`, at the offsets it's read at, and makes
    /// the file `size` long, as a sparse file ending in a hole is.
    private func copyData(
        from reader: OpaquePointer, into file: Int32, size: Int64, path: String, hasData: inout Bool
    ) -> Result<Void, ArchiveError> {
        var buffer: UnsafeRawPointer?
        var count = 0
        var offset: Int64 = 0
        while true {
            guard !cancellation.isCancelled else {
                return .failure(.cancelled)
            }
            progress(reader, hasData: hasData)
            let status = archive_read_data_block(reader, &buffer, &count, &offset)
            if status == ARCHIVE_EOF {
                break
            }
            guard LibArchive.readData(status) else {
                return .failure(LibArchive.readFailure(reader))
            }
            hasData = true
            var written = 0
            while written < count, let buffer {
                let wrote = pwrite(file, buffer + written, count - written, off_t(offset) + off_t(written))
                guard wrote > 0 else {
                    return .failure(.unwritable(path: path, errno: errno))
                }
                written += wrote
            }
        }
        guard ftruncate(file, off_t(size)) == 0 else {
            return .failure(.unwritable(path: path, errno: errno))
        }
        return .success(())
    }

    /// Writes the entry with libarchive, and returns whether it gave the entry `quarantine`.
    ///
    /// The extended attributes the archive carries aren't restored. A file gets `quarantine` once
    /// libarchive has finished it, by the path libarchive wrote it at, not through a symlink: one
    /// setxattr, where Finish would open the file, set it and close the file. libarchive sets no
    /// quarantine itself: the one in macOS 27.3 drops an entry's com.apple.quarantine, and tells
    /// it wrote the entry. Mac metadata is restored by then, so a quarantine it carries is
    /// replaced. A file libarchive warns about, or that setxattr fails on, such as a file its
    /// owner can't write or one past PATH_MAX, is left to Finish.
    private func write(
        _ entry: OpaquePointer,
        from reader: OpaquePointer,
        to writer: OpaquePointer,
        path: String,
        quarantine: [UInt8]?,
        hasData: inout Bool
    ) -> Result<Bool, ArchiveError> {
        archive_entry_xattr_clear(entry)

        guard LibArchive.writeHeader(writer, entry) >= ARCHIVE_WARN else {
            return .failure(LibArchive.writeFailure(writer, path: path))
        }

        // Data is read only for an entry that may have some, as libarchive's own extract reads
        // it: RAR 5 fails reading data from a directory, which a symlink to one is marked as.
        let mayHaveData = archive_entry_size_is_set(entry) == 0 || archive_entry_size(entry) > 0
        // A .gz's data is checked against its trailer, which libarchive doesn't check.
        var gzip = format == .gzip ? GzipCheck() : nil
        var buffer: UnsafeRawPointer?
        var size = 0
        var offset: Int64 = 0
        while mayHaveData {
            guard !cancellation.isCancelled else {
                return .failure(.cancelled)
            }
            progress(reader, hasData: hasData)
            let status = archive_read_data_block(reader, &buffer, &size, &offset)
            if status == ARCHIVE_EOF {
                break
            }
            guard LibArchive.readData(status) else {
                return .failure(LibArchive.readFailure(reader))
            }
            hasData = true
            gzip?.add(buffer, count: size, at: offset)
            guard archive_write_data_block(writer, buffer, size, offset) >= ARCHIVE_WARN else {
                return .failure(LibArchive.writeFailure(writer, path: path))
            }
        }

        let finished = archive_write_finish_entry(writer)
        guard finished >= ARCHIVE_WARN else {
            return .failure(LibArchive.writeFailure(writer, path: path))
        }
        if let gzip, case .failure(let failure) = gzip.check(source, read: archive_filter_bytes(reader, -1)) {
            return .failure(failure)
        }
        guard finished == ARCHIVE_OK, let quarantine else {
            return .success(false)
        }
        return .success(Self.quarantine(entry, with: quarantine))
    }

    /// Whether `entry`'s name, the last part of its path, is an AppleDouble file's: `._name`. It's
    /// read from libarchive's copy of the path, which retains nothing, as each entry's is.
    private static func isAppleDouble(_ entry: OpaquePointer) -> Bool {
        guard let path = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry) else {
            return false
        }
        let name = strrchr(path, Int32(UInt8(ascii: "/"))).map { UnsafePointer($0) + 1 } ?? path
        return name[0] == CChar(UInt8(ascii: ".")) && name[1] == CChar(UInt8(ascii: "_")) && name[2] != 0
    }

    /// The file that an AppleDouble file at `path`, `._name`, describes: `name`, in its folder.
    /// libarchive restores an AppleDouble file onto the file it describes, if one is there, with
    /// the quarantine it carries, and removes it. So that file, however it's spelled on disk, is
    /// Finish's to quarantine again.
    static func describedFile(by path: String) -> String? {
        let utf8 = path.utf8
        let start = utf8.lastIndex(of: UInt8(ascii: "/")).map { utf8.index(after: $0) } ?? utf8.startIndex
        let prefix = "._".utf8
        guard utf8[start...].starts(with: prefix) else {
            return nil
        }
        let name = utf8.index(start, offsetBy: prefix.count)
        guard name < utf8.endIndex else {
            return nil
        }
        return String(path[..<start] + path[name...])
    }

    /// Gives the regular file libarchive wrote for `entry` `quarantine`, by the entry's path, and
    /// returns whether it did. A symlink at the path isn't followed, and gets nothing.
    private static func quarantine(_ entry: OpaquePointer, with quarantine: [UInt8]) -> Bool {
        guard archive_entry_filetype(entry) == mode_t(S_IFREG),
            let path = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry)
        else {
            return false
        }
        return setxattr(path, Quarantine.attribute, quarantine, quarantine.count, 0, XATTR_NOFOLLOW) == 0
    }
}

/// Runs `body` with this thread's character type in UTF-8. libarchive converts names to and from
/// the locale's, and an app runs in the C locale, ASCII, where no other name converts.
private func withUTF8Names<T>(_ body: () -> T) -> T {
    guard let utf8 = newlocale(LC_CTYPE_MASK, "UTF-8", nil) else {
        return body()
    }
    let previous = uselocale(utf8)
    defer {
        uselocale(previous)
        freelocale(utf8)
    }
    return body()
}
