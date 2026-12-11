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
    /// The work runs on a thread of its own, not on Swift's cooperative pool. `onEntry` is called
    /// there with each entry's path, relative to `destination`, before the entry is written.
    /// Cancelling the calling task ends the extraction before the next entry or block of data,
    /// with ``ArchiveError/cancelled``.
    public static func extract(
        _ source: URL,
        as format: ArchiveFormat,
        into destination: URL,
        onEntry: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> Result<Void, ArchiveError> {
        let cancellation = Cancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let extraction = Extraction(
                        source: source.path,
                        format: format,
                        destination: destination.path,
                        onEntry: onEntry,
                        cancellation: cancellation
                    )
                    continuation.resume(returning: extraction.run())
                }
            }
        } onCancel: {
            cancellation.cancel()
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
    /// Called between entries and blocks of data: what a process extracting tells the app
    /// it's alive by.
    var onProgress: () -> Void = {}
    /// Whether the process is this extraction's alone, as a helper's is, whose working
    /// directory Finish may change.
    var ownsProcess = false

    func run() -> Result<Void, ArchiveError> {
        Self.started.add(1, ordering: .relaxed)
        return withUTF8Names {
            LibArchive.checkVersion()
                .flatMap { realDestination() }
                .flatMap { root in
                    var extracted = Set<String>()
                    var folders: [String: Folder] = [:]
                    let copied = copyEntries(into: root, recording: &extracted, folders: &folders)
                    // Finished either way: a failure leaves what was extracted before it.
                    let finished = Finish.apply(
                        quarantine: Quarantine.read(source), folders: folders, to: extracted, under: root,
                        changingDirectory: ownsProcess)
                    return copied.flatMap { finished }
                }
        }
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
    /// folder entry's mode and times in `folders`, by its path.
    private func copyEntries(
        into root: String,
        recording extracted: inout Set<String>,
        folders: inout [String: Folder]
    ) -> Result<Void, ArchiveError> {
        let handles = LibArchive.reader(source, layout: format.layout)
            .flatMap { reader in LibArchive.diskWriter().map { writer in (reader, writer) } }

        let umask = LibArchive.umask()
        return handles { handles in
            let (reader, writer) = handles
            // Made at the first hard link, and kept for the rest.
            var hardlinks: Hardlink?

            func extract(_ entry: OpaquePointer) -> Result<Void, ArchiveError> {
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
                        folders[relative] = Folder.take(from: entry)
                        onEntry(relative)
                        if let target = placed.hardlink {
                            let linking = hardlinks ?? Hardlink(root: root, umask: umask)
                            hardlinks = linking
                            return link(entry, from: reader, at: relative, to: target, with: linking)
                        }
                        return write(entry, from: reader, to: writer, path: relative)
                    }
            }

            var entries = 0
            var entry: OpaquePointer?
            while true {
                guard !cancellation.isCancelled else {
                    return .failure(.cancelled)
                }
                onProgress()
                let status = archive_read_next_header(reader, &entry)
                if status == ARCHIVE_EOF {
                    break
                }
                guard status >= ARCHIVE_WARN, let entry else {
                    return .failure(LibArchive.readFailure(reader))
                }
                entries += 1
                if case .failure(let failure) = extract(entry) {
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
                if case .failure(let failure) = extract(empty) {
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
                archive_entry_set_pathname_utf8(entry, root + "/" + name)
                return .success(Placed(path: name, hardlink: nil))

            case .archive:
                return LibArchive.pathname(entry)
                    .flatMap(EntryPath.relative)
                    .flatMap { relative in
                        guard let relative else {
                            return .success(nil)
                        }
                        return hardlinkTarget(entry).map { target in
                            archive_entry_set_pathname_utf8(entry, root + "/" + relative)
                            return Placed(path: relative, hardlink: target)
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
        with hardlinks: Hardlink
    ) -> Result<Void, ArchiveError> {
        let carriesData = archive_entry_size_is_set(entry) != 0 && archive_entry_size(entry) > 0
        return hardlinks.make(path, to: target, opening: carriesData)
            .flatMap { file in
                guard let file else {
                    return .success(())
                }
                defer { close(file) }
                return copyData(from: reader, into: file, size: archive_entry_size(entry), path: path)
                    .flatMap { Hardlink.finish(file, as: entry, for: path) }
            }
    }

    /// Writes the entry's data from `reader` into `file`, at the offsets it's read at, and makes
    /// the file `size` long, as a sparse file ending in a hole is.
    private func copyData(from reader: OpaquePointer, into file: Int32, size: Int64, path: String)
        -> Result<Void, ArchiveError>
    {
        var buffer: UnsafeRawPointer?
        var count = 0
        var offset: Int64 = 0
        while true {
            guard !cancellation.isCancelled else {
                return .failure(.cancelled)
            }
            onProgress()
            let status = archive_read_data_block(reader, &buffer, &count, &offset)
            if status == ARCHIVE_EOF {
                break
            }
            guard status >= ARCHIVE_WARN else {
                return .failure(LibArchive.readFailure(reader))
            }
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

    private func write(
        _ entry: OpaquePointer,
        from reader: OpaquePointer,
        to writer: OpaquePointer,
        path: String
    ) -> Result<Void, ArchiveError> {
        guard LibArchive.writeHeader(writer, entry) >= ARCHIVE_WARN else {
            return .failure(LibArchive.writeFailure(writer, path: path))
        }

        // Data is read only for an entry that may have some, as libarchive's own extract reads
        // it: RAR 5 fails reading data from a directory, which a symlink to one is marked as.
        let mayHaveData = archive_entry_size_is_set(entry) == 0 || archive_entry_size(entry) > 0
        var buffer: UnsafeRawPointer?
        var size = 0
        var offset: Int64 = 0
        while mayHaveData {
            guard !cancellation.isCancelled else {
                return .failure(.cancelled)
            }
            onProgress()
            let status = archive_read_data_block(reader, &buffer, &size, &offset)
            if status == ARCHIVE_EOF {
                break
            }
            guard status >= ARCHIVE_WARN else {
                return .failure(LibArchive.readFailure(reader))
            }
            guard archive_write_data_block(writer, buffer, size, offset) >= ARCHIVE_WARN else {
                return .failure(LibArchive.writeFailure(writer, path: path))
            }
        }

        guard archive_write_finish_entry(writer) >= ARCHIVE_WARN else {
            return .failure(LibArchive.writeFailure(writer, path: path))
        }
        return .success(())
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
