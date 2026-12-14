import CArchive
import Darwin

/// Makes the hard links an archive holds, as libarchive makes them, but reaching both paths
/// from the destination one name at a time with openat: libarchive links by two full paths,
/// and a path longer than PATH_MAX can't be linked to or from.
///
/// - The target's folders are entered, never made, and not through a symlink. The target may
///   be a symlink: the link is to the symlink itself, as linkat makes it.
/// - The link's missing folders are made. A symlink in their way fails the link; anything else
///   that isn't a folder is replaced by one, as libarchive replaces it.
/// - What's at the link's own path is replaced, a folder only when it's empty, unless it's the
///   target already: a link to itself is left as it is.
/// - A link that carries data, as pax allows, writes it into the linked file, which then gets
///   the entry's mode and times, as libarchive gives them, but not its extended attributes.
///
/// One makes every link of an extraction. The destination is opened at the first and kept
/// for the rest, as no entry replaces it; each link's folders are opened again, as an entry
/// written since may have. Each folder is opened with O_SEARCH, to enter, not to read, as
/// tar needs no more to link in it: a folder its owner can write and enter but not read
/// takes a link.
final class Hardlink {
    /// The destination's real path.
    let root: String
    /// The umask, which a folder made for the link is made with, whatever the process's is
    /// while it's made.
    let umask: mode_t
    /// The destination, once a link has opened it.
    private var destination: Int32 = -1

    init(root: String, umask: mode_t) {
        self.root = root
        self.umask = umask
    }

    deinit {
        if destination >= 0 {
            close(destination)
        }
    }

    /// Links `path` to `target`, both relative to the destination, and returns the linked file,
    /// opened to write, when `opening` and it's a file.
    func make(_ path: String, to target: String, opening: Bool) -> Result<Int32?, ArchiveError> {
        if destination < 0 {
            destination = open(root, O_SEARCH | O_CLOEXEC)
            guard destination >= 0 else {
                return .failure(.unwritable(path: path, errno: errno))
            }
        }

        let targetNames = Self.names(target)
        let linkNames = Self.names(path)
        guard let targetName = targetNames.last, let linkName = linkNames.last else {
            return .failure(.unsafePath(target))
        }

        // Switched on rather than flatMapped: a closure would hold this object for each link.
        let targetFolder: Folder
        switch enter(targetNames.dropLast(), making: false, for: path) {
            case .success(let folder): targetFolder = folder
            case .failure(let failure): return .failure(failure)
        }
        defer { targetFolder.close() }

        let linkFolder: Folder
        switch enter(linkNames.dropLast(), making: true, for: path) {
            case .success(let folder): linkFolder = folder
            case .failure(let failure): return .failure(failure)
        }
        defer { linkFolder.close() }

        if case .failure(let failure) = link(
            linkName, in: linkFolder.descriptor, to: targetName, in: targetFolder.descriptor, for: path)
        {
            return .failure(failure)
        }
        return opening ? openFile(linkName, in: linkFolder.descriptor, for: path) : .success(nil)
    }

    /// A folder a link is made in or to: the destination, which stays open, or one opened for
    /// the link.
    private struct Folder {
        let descriptor: Int32
        let opened: Bool

        func close() {
            if opened {
                Darwin.close(descriptor)
            }
        }
    }

    /// Gives the linked file the mode and times `entry` has, once its data is written.
    static func finish(_ file: Int32, as entry: OpaquePointer, for path: String) -> Result<Void, ArchiveError> {
        guard fchmod(file, archive_entry_perm(entry)) == 0 else {
            return .failure(.unwritable(path: path, errno: errno))
        }
        let omitted = timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))
        let times = [
            archive_entry_atime_is_set(entry) != 0
                ? timespec(tv_sec: archive_entry_atime(entry), tv_nsec: archive_entry_atime_nsec(entry))
                : omitted,
            archive_entry_mtime_is_set(entry) != 0
                ? timespec(tv_sec: archive_entry_mtime(entry), tv_nsec: archive_entry_mtime_nsec(entry))
                : omitted,
        ]
        guard futimens(file, times) == 0 else {
            return .failure(.unwritable(path: path, errno: errno))
        }
        return .success(())
    }

    /// A path's names, split at each "/" byte, as C strings.
    private static func names(_ path: String) -> [[CChar]] {
        path.utf8.split(separator: UInt8(ascii: "/")).map { $0.map { CChar(bitPattern: $0) } + [0] }
    }

    /// The folder `names` lead to from the destination, never through a symlink, making those
    /// that are missing when `making`.
    private func enter(_ names: ArraySlice<[CChar]>, making: Bool, for path: String)
        -> Result<Folder, ArchiveError>
    {
        var folder = destination
        var opened = false
        for name in names {
            var next = openat(folder, name, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
            var failure: ArchiveError?
            if next < 0 {
                let code = errno
                if making {
                    switch makeFolder(name, in: folder, failedWith: code, for: path) {
                        case .success(let made): next = made
                        case .failure(let error): failure = error
                    }
                } else {
                    failure = .unwritable(path: path, errno: code)
                }
            }
            if opened {
                close(folder)
            }
            if let failure {
                return .failure(failure)
            }
            folder = next
            opened = true
        }
        return .success(Folder(descriptor: folder, opened: opened))
    }

    /// Makes the folder `name` in `folder`, which opening failed with `code`, replacing anything
    /// in its way that isn't a folder or a symlink, and opens it.
    private func makeFolder(_ name: [CChar], in folder: Int32, failedWith code: Int32, for path: String)
        -> Result<Int32, ArchiveError>
    {
        var status = stat()
        if fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0 {
            switch status.st_mode & S_IFMT {
                case S_IFLNK:
                    return .failure(.unwritable(path: path, message: "Cannot extract through a symlink."))
                case S_IFDIR:
                    return .failure(.unwritable(path: path, errno: code))
                default:
                    guard unlinkat(folder, name, 0) == 0 else {
                        return .failure(.unwritable(path: path, errno: errno))
                    }
            }
        } else if errno != ENOENT {
            return .failure(.unwritable(path: path, errno: errno))
        }

        guard mkdirat(folder, name, 0o777 & ~umask) == 0 || errno == EEXIST else {
            return .failure(.unwritable(path: path, errno: errno))
        }
        let made = openat(folder, name, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        guard made >= 0 else {
            return .failure(.unwritable(path: path, errno: errno))
        }
        return .success(made)
    }

    /// Links `linkName` in `linkFolder` to `targetName` in `targetFolder`, replacing what's at
    /// the link's path unless it's the target already.
    private func link(
        _ linkName: [CChar], in linkFolder: Int32, to targetName: [CChar], in targetFolder: Int32,
        for path: String
    ) -> Result<Void, ArchiveError> {
        var target = stat()
        guard fstatat(targetFolder, targetName, &target, AT_SYMLINK_NOFOLLOW) == 0 else {
            return .failure(.unwritable(path: path, errno: errno))
        }

        var existing = stat()
        if fstatat(linkFolder, linkName, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            if existing.st_dev == target.st_dev, existing.st_ino == target.st_ino {
                return .success(())
            }
            let flags = existing.st_mode & S_IFMT == S_IFDIR ? AT_REMOVEDIR : 0
            guard unlinkat(linkFolder, linkName, flags) == 0 else {
                return .failure(.unwritable(path: path, errno: errno))
            }
        }

        guard linkat(targetFolder, targetName, linkFolder, linkName, 0) == 0 else {
            return .failure(.unwritable(path: path, errno: errno))
        }
        return .success(())
    }

    /// Opens the linked file to write its data, or returns `nil` when it isn't a file.
    private func openFile(_ name: [CChar], in folder: Int32, for path: String) -> Result<Int32?, ArchiveError> {
        var status = stat()
        guard fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            return .failure(.unwritable(path: path, errno: errno))
        }
        guard status.st_mode & S_IFMT == S_IFREG else {
            return .success(nil)
        }
        let file = openat(folder, name, O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else {
            return .failure(.unwritable(path: path, errno: errno))
        }
        return .success(file)
    }
}

extension ArchiveError {
    static func unwritable(path: String, errno code: Int32) -> ArchiveError {
        .unwritable(path: path, message: String(cString: strerror(code)))
    }
}
