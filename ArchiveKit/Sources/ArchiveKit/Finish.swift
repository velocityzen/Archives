import CArchive
import Darwin

/// A folder entry's mode and times, which Finish sets again once libarchive is done with them.
///
/// libarchive sets a folder's mode and times when it closes, opening the folder by its full
/// path: a folder whose path is longer than PATH_MAX can't be opened, and keeps the time it was
/// made at. And a folder that was made for an entry inside it before its own entry came gets
/// its times when that entry comes, which the next entry written inside it changes.
struct Folder: Sendable {
    let mode: mode_t
    let accessed: timespec?
    let modified: timespec?

    /// The folder `entry` is, or `nil` when it isn't one.
    init?(_ entry: OpaquePointer) {
        guard archive_entry_filetype(entry) == mode_t(S_IFDIR) else {
            return nil
        }
        mode = archive_entry_perm(entry)
        accessed =
            archive_entry_atime_is_set(entry) != 0
            ? timespec(tv_sec: archive_entry_atime(entry), tv_nsec: archive_entry_atime_nsec(entry))
            : nil
        modified =
            archive_entry_mtime_is_set(entry) != 0
            ? timespec(tv_sec: archive_entry_mtime(entry), tv_nsec: archive_entry_mtime_nsec(entry))
            : nil
    }
}

/// What's left once libarchive is done: the archive's quarantine on everything extracted, the
/// folders made for it and the destination, and each folder entry's mode and times.
///
/// Each item is reached from the destination one name at a time with openat, so a path longer
/// than PATH_MAX is reached too, and nothing is reached through a symlink: a symlink is
/// quarantined itself. A folder is finished after everything in it. An item that isn't there,
/// having failed before it was written, is left out.
///
/// macOS lets an item's owner change its attributes only when they can write it, and open it
/// only when they can read it: an item without read and write for its owner, or a folder its
/// owner can't enter, gets them while it's finished, and then its mode, or its entry's.
enum Finish {
    static func apply(
        quarantine: [UInt8]?,
        folders: [String: Folder],
        to extracted: Set<String>,
        under root: String
    ) -> Result<Void, ArchiveError> {
        let names = Names(quarantine == nil ? [] : extracted, folders: folders)
        guard quarantine != nil || !names.isEmpty else {
            return .success(())
        }

        let folder = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else {
            return .failure(.unwritable(path: root, message: String(cString: strerror(errno))))
        }
        defer { close(folder) }

        if let quarantine {
            guard fsetxattr(folder, Quarantine.attribute, quarantine, quarantine.count, 0, 0) == 0 else {
                return .failure(.unquarantined(path: root, errno: errno))
            }
        }
        return Walk(quarantine: quarantine).finish(names, in: folder, at: root)
    }
}

private struct Walk {
    let quarantine: [UInt8]?

    func finish(_ names: Names, in folder: Int32, at path: String) -> Result<Void, ArchiveError> {
        for (name, inside) in names.children {
            if case .failure(let failure) = finish(
                name, inside, in: folder, at: path + "/" + String(decoding: name, as: UTF8.self))
            {
                return .failure(failure)
            }
        }
        return .success(())
    }

    /// Finishes the item `name` in `folder`, and what's in it.
    private func finish(_ name: [UInt8], _ inside: Names, in folder: Int32, at path: String)
        -> Result<Void, ArchiveError>
    {
        let cName = name.map { CChar(bitPattern: $0) } + [0]
        var status = stat()
        guard fstatat(folder, cName, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            // Not there: it failed before it was written, or what it's in isn't a folder.
            return errno == ENOENT || errno == ENOTDIR ? .success(()) : .failure(.unwritable(path: path, errno: errno))
        }

        let isFolder = status.st_mode & S_IFMT == S_IFDIR
        // Only what is a folder: a later entry may have put something else in its place.
        let entry = isFolder ? inside.folder : nil
        let entering = isFolder && !inside.children.isEmpty
        let mode = status.st_mode & 0o7777
        let wanted = entry?.mode ?? mode

        var current = mode
        if quarantine != nil || entering {
            let needed = S_IRUSR | (quarantine != nil ? S_IWUSR : 0) | (entering ? S_IXUSR : 0)
            if mode & needed != needed {
                guard fchmodat(folder, cName, mode | needed, AT_SYMLINK_NOFOLLOW) == 0 else {
                    return .failure(.unwritable(path: path, errno: errno))
                }
                current = mode | needed
            }
            let opened = withItem(cName, in: folder, at: path) { item in
                if let quarantine {
                    guard fsetxattr(item, Quarantine.attribute, quarantine, quarantine.count, 0, 0) == 0 else {
                        return .failure(.unquarantined(path: path, errno: errno))
                    }
                }
                return entering ? finish(inside, in: item, at: path) : .success(())
            }
            if case .failure = opened {
                if current != mode {
                    fchmodat(folder, cName, mode, AT_SYMLINK_NOFOLLOW)
                }
                return opened
            }
        }

        if current != wanted {
            guard fchmodat(folder, cName, wanted, AT_SYMLINK_NOFOLLOW) == 0 else {
                return .failure(.unwritable(path: path, errno: errno))
            }
        }
        if let entry, entry.accessed != nil || entry.modified != nil {
            let omitted = timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))
            let times = [entry.accessed ?? omitted, entry.modified ?? omitted]
            guard utimensat(folder, cName, times, AT_SYMLINK_NOFOLLOW) == 0 else {
                return .failure(.unwritable(path: path, errno: errno))
            }
        }
        return .success(())
    }

    /// Opens the item `name` in `folder`, a symlink itself rather than what it points to.
    private func withItem(
        _ name: [CChar], in folder: Int32, at path: String,
        _ body: (Int32) -> Result<Void, ArchiveError>
    ) -> Result<Void, ArchiveError> {
        // O_NONBLOCK: opening a FIFO waits for a writer otherwise.
        let item = openat(folder, name, O_RDONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC)
        guard item >= 0 else {
            return .failure(.unwritable(path: path, errno: errno))
        }
        defer { close(item) }
        return body(item)
    }
}

/// Relative paths as a tree of their names, split at each "/" byte: a "/" followed by a
/// combining mark is one Character with it. A folder entry's mode and times are on its name.
private struct Names {
    var children: [[UInt8]: Names] = [:]
    var folder: Folder?

    var isEmpty: Bool { children.isEmpty }

    init() {}

    init(_ paths: Set<String>, folders: [String: Folder]) {
        for path in paths {
            insert(Self.split(path), folder: nil)
        }
        for (path, folder) in folders {
            insert(Self.split(path), folder: folder)
        }
    }

    private static func split(_ path: String) -> ArraySlice<[UInt8]> {
        path.utf8.split(separator: UInt8(ascii: "/")).map(Array.init)[...]
    }

    private mutating func insert(_ names: ArraySlice<[UInt8]>, folder: Folder?) {
        guard let first = names.first else {
            if let folder {
                self.folder = folder
            }
            return
        }
        children[first, default: Names()].insert(names.dropFirst(), folder: folder)
    }
}

extension ArchiveError {
    fileprivate static func unwritable(path: String, errno code: Int32) -> ArchiveError {
        .unwritable(path: path, message: String(cString: strerror(code)))
    }
}
