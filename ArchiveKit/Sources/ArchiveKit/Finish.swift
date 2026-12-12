import CArchive
import Darwin

/// A folder entry's mode and times, which Finish gives the folder once libarchive is done.
///
/// libarchive would set a folder's times when it closes, opening the folder by its full path: a
/// folder whose path is longer than PATH_MAX can't be opened, and keeps the time it was made at.
/// And a folder that was made for an entry inside it before its own entry came gets its times
/// when that entry comes, which the next entry written inside it changes. So libarchive is
/// given a folder entry without its times, see ``Folder/take(from:)``, and Finish sets them, in
/// the one call setattrlistat makes.
struct Folder: Sendable {
    let mode: mode_t
    let created: timespec?
    let modified: timespec?
    let accessed: timespec?

    /// The folder `entry` is, or `nil` when it isn't one.
    init?(_ entry: OpaquePointer) {
        guard archive_entry_filetype(entry) == mode_t(S_IFDIR) else {
            return nil
        }
        mode = archive_entry_perm(entry)
        created =
            archive_entry_birthtime_is_set(entry) != 0
            ? timespec(tv_sec: archive_entry_birthtime(entry), tv_nsec: archive_entry_birthtime_nsec(entry))
            : nil
        modified =
            archive_entry_mtime_is_set(entry) != 0
            ? timespec(tv_sec: archive_entry_mtime(entry), tv_nsec: archive_entry_mtime_nsec(entry))
            : nil
        accessed =
            archive_entry_atime_is_set(entry) != 0
            ? timespec(tv_sec: archive_entry_atime(entry), tv_nsec: archive_entry_atime_nsec(entry))
            : nil
    }

    /// The folder `entry` is, with its times taken out of it, so libarchive doesn't set them
    /// too; `nil`, and `entry` as it was, when it isn't a folder.
    static func take(from entry: OpaquePointer) -> Folder? {
        guard let folder = Folder(entry) else {
            return nil
        }
        archive_entry_unset_birthtime(entry)
        archive_entry_unset_mtime(entry)
        archive_entry_unset_atime(entry)
        return folder
    }

    var hasTimes: Bool {
        created != nil || modified != nil || accessed != nil
    }

    /// Gives the item `name` in `folder` the times the entry has, in one call, not through a
    /// symlink. Returns setattrlistat's result.
    func setTimes(of name: [CChar], in folder: Int32) -> Int32 {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        return withUnsafeTemporaryAllocation(of: timespec.self, capacity: 3) { times in
            var count = 0
            func add(_ time: timespec?, as attribute: Int32) {
                guard let time else {
                    return
                }
                list.commonattr |= attrgroup_t(attribute)
                times[count] = time
                count += 1
            }
            // In the order of their bits, which is the order setattrlist reads them in.
            add(created, as: ATTR_CMN_CRTIME)
            add(modified, as: ATTR_CMN_MODTIME)
            add(accessed, as: ATTR_CMN_ACCTIME)
            return setattrlistat(
                folder, name, &list, times.baseAddress!, count * MemoryLayout<timespec>.stride,
                UInt32(FSOPT_NOFOLLOW))
        }
    }
}

/// What's left once libarchive is done: the archive's quarantine on everything extracted, the
/// folders made for it and the destination, and each folder entry's mode and times, its
/// creation time too.
///
/// Each item is reached from the destination one name at a time with openat, so a path longer
/// than PATH_MAX is reached too, and nothing is reached through a symlink: a symlink is
/// quarantined itself. A folder's items are read with getattrlistbulk, many a call, and a name
/// it doesn't list as it was given with fstatat. A folder is finished after everything in it.
/// An item that isn't there, having failed before it was written, is left out.
///
/// macOS lets an item's owner change its attributes only when they can write it, and open it
/// only when they can read it: an item without read and write for its owner, or a folder its
/// owner can't enter, gets them while it's finished, and then its mode, or its entry's.
///
/// An item is quarantined through a descriptor of it: openat, fsetxattr and close. Most files
/// aren't Finish's to quarantine: libarchive gave them the quarantine while it had them open,
/// see ``Extraction``. Those are in `quarantinedFiles`, and only the folders they're in are
/// Finish's.
///
/// `onProgress` is called before each item is finished, as Extraction calls it between entries,
/// so a helper that's finishing many items still tells the app it's alive.
enum Finish {
    static func apply(
        quarantine: [UInt8]?,
        folders: [String: Folder],
        to extracted: Set<String>,
        quarantinedFiles: Set<String> = [],
        under root: String,
        onProgress: @escaping () -> Void = {}
    ) -> Result<Void, ArchiveError> {
        let names =
            quarantine == nil
            ? Names([], folders: folders, onProgress: onProgress)
            : Names(extracted, inside: quarantinedFiles, folders: folders, onProgress: onProgress)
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
        return Walk(quarantine: quarantine, onProgress: onProgress).finish(names, in: folder, at: { root })
    }
}

private struct Walk {
    let quarantine: [UInt8]?
    let onProgress: () -> Void

    /// Finishes what `names` holds in `folder`, whose path `path` gives, for messages.
    func finish(_ names: Names, in folder: Int32, at path: () -> String) -> Result<Void, ArchiveError> {
        // A dictionary not changed lists its keys in the order it's walked in.
        let listed = Listing.statuses(of: names.children.keys, in: folder)
        for (index, (name, inside)) in names.children.enumerated() {
            func childPath() -> String {
                path() + "/" + String(decoding: name.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            if case .failure(let failure) = finish(name, inside, listed: listed?[index], in: folder, at: childPath) {
                return .failure(failure)
            }
        }
        return .success(())
    }

    /// Finishes the item `name` in `folder`, and what's in it. `listed` is what the folder's
    /// listing said of it, if it found it.
    private func finish(
        _ name: [CChar], _ inside: Names, listed: Status?, in folder: Int32, at path: () -> String
    ) -> Result<Void, ArchiveError> {
        onProgress()
        guard let status = listed ?? Status(of: name, in: folder) else {
            // Not there: it failed before it was written, or what it's in isn't a folder.
            return errno == ENOENT || errno == ENOTDIR
                ? .success(()) : .failure(.unwritable(path: path(), errno: errno))
        }

        // Only what is a folder: a later entry may have put something else in its place.
        let entry = status.isFolder ? inside.folder : nil
        let entering = status.isFolder && !inside.children.isEmpty
        let mode = status.mode
        let wanted = entry?.mode ?? mode

        var current = mode
        if quarantine != nil || entering {
            let needed = S_IRUSR | (quarantine != nil ? S_IWUSR : 0) | (entering ? S_IXUSR : 0)
            if mode & needed != needed {
                guard fchmodat(folder, name, mode | needed, AT_SYMLINK_NOFOLLOW) == 0 else {
                    return .failure(.unwritable(path: path(), errno: errno))
                }
                current = mode | needed
            }
            let opened = withItem(name, in: folder, at: path) { item in
                if let quarantine {
                    guard fsetxattr(item, Quarantine.attribute, quarantine, quarantine.count, 0, 0) == 0 else {
                        return .failure(.unquarantined(path: path(), errno: errno))
                    }
                }
                return entering ? finish(inside, in: item, at: path) : .success(())
            }
            if case .failure = opened {
                if current != mode {
                    fchmodat(folder, name, mode, AT_SYMLINK_NOFOLLOW)
                }
                return opened
            }
        }

        if current != wanted {
            guard fchmodat(folder, name, wanted, AT_SYMLINK_NOFOLLOW) == 0 else {
                return .failure(.unwritable(path: path(), errno: errno))
            }
        }
        if let entry, entry.hasTimes {
            guard entry.setTimes(of: name, in: folder) == 0 else {
                return .failure(.unwritable(path: path(), errno: errno))
            }
        }
        return .success(())
    }

    /// Opens the item `name` in `folder`, a symlink itself rather than what it points to.
    private func withItem(
        _ name: [CChar], in folder: Int32, at path: () -> String,
        _ body: (Int32) -> Result<Void, ArchiveError>
    ) -> Result<Void, ArchiveError> {
        // O_NONBLOCK: opening a FIFO waits for a writer otherwise.
        let item = openat(folder, name, O_RDONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC)
        guard item >= 0 else {
            return .failure(.unwritable(path: path(), errno: errno))
        }
        defer { close(item) }
        return body(item)
    }
}

/// Whether an item is a folder, and its permissions, not through a symlink.
private struct Status {
    let isFolder: Bool
    let mode: mode_t

    init(isFolder: Bool, mode: mode_t) {
        self.isFolder = isFolder
        self.mode = mode
    }

    /// The item `name` in `folder`'s, or `nil`, with errno set, when it can't be read.
    init?(of name: [CChar], in folder: Int32) {
        var status = stat()
        guard fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            return nil
        }
        isFolder = status.st_mode & S_IFMT == S_IFDIR
        mode = status.st_mode & 0o7777
    }
}

/// What a folder holds, read with getattrlistbulk: many items a call, where fstatat reads one.
private enum Listing {
    /// The most a listing reads past the names it looks for, so a folder that holds far more
    /// than was extracted into it costs no more than reading each name.
    static let slack = 512

    /// The status of each of `names` in `folder`, as its listing gives it: `nil` for a name the
    /// listing doesn't hold byte for byte, which may still be there, named another way on a
    /// file system that ignores case or normalization; and `nil` for all of them when there
    /// are too few to be worth a listing, or it fails.
    static func statuses(of keys: Dictionary<[CChar], Names>.Keys, in folder: Int32) -> [Status?]? {
        guard keys.count > 1 else {
            return nil
        }
        let names = Array(keys)
        let lookup = Lookup(names)
        var statuses = [Status?](repeating: nil, count: names.count)
        var found = 0
        var read = 0
        let limit = names.count * 4 + slack

        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr =
            attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_NAME | ATTR_CMN_ERROR | ATTR_CMN_OBJTYPE | ATTR_CMN_ACCESSMASK)

        return withUnsafeTemporaryAllocation(byteCount: 32 * 1024, alignment: 8) { buffer in
            // `folder` was just opened, at its start, and is listed once.
            while found < names.count, read < limit {
                let count = getattrlistbulk(folder, &list, buffer.baseAddress!, buffer.count, 0)
                guard count > 0 else {
                    // The end, or a failure: what wasn't found is read with fstatat.
                    break
                }
                var item = UnsafeRawPointer(buffer.baseAddress!)
                for _ in 0..<count {
                    let length = Int(item.loadUnaligned(as: UInt32.self))
                    defer { item += length }
                    read += 1
                    if let (name, status) = entry(at: item), let index = lookup.index(of: name),
                        statuses[index] == nil
                    {
                        statuses[index] = status
                        found += 1
                    }
                }
            }
            return statuses
        }
    }

    /// The name and status in the listed item at `item`, or `nil` when it has an error or
    /// lacks one of them. Its attributes follow its length and the set returned, in the order
    /// of their bits, but for the error, which comes first.
    private static func entry(at item: UnsafeRawPointer) -> (UnsafeRawBufferPointer, Status)? {
        var field = item + MemoryLayout<UInt32>.size
        let returned = field.loadUnaligned(as: attribute_set_t.self).commonattr
        field += MemoryLayout<attribute_set_t>.size
        if returned & attrgroup_t(ATTR_CMN_ERROR) != 0 {
            guard field.loadUnaligned(as: UInt32.self) == 0 else {
                return nil
            }
            field += MemoryLayout<UInt32>.size
        }
        let all = attrgroup_t(ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_ACCESSMASK)
        guard returned & all == all else {
            return nil
        }
        let reference = field.loadUnaligned(as: attrreference_t.self)
        // Its length counts the NUL that ends it.
        let name = UnsafeRawBufferPointer(
            start: field + Int(reference.attr_dataoffset), count: max(Int(reference.attr_length) - 1, 0))
        field += MemoryLayout<attrreference_t>.size
        let type = field.loadUnaligned(as: fsobj_type_t.self)
        field += MemoryLayout<fsobj_type_t>.size
        let mask = field.loadUnaligned(as: UInt32.self)
        return (name, Status(isFolder: type == fsobj_type_t(VDIR.rawValue), mode: mode_t(mask & 0o7777)))
    }

    /// Finds a name among `names`, by bytes, without making an array of each name listed.
    private struct Lookup {
        let names: [[CChar]]
        /// The first of `names` with each hash, by its index.
        private var first: [Int: Int] = [:]
        /// The next of `names` with the same hash as the one at each index, or -1.
        private var next: [Int]

        init(_ names: [[CChar]]) {
            self.names = names
            next = [Int](repeating: -1, count: names.count)
            for (index, name) in names.enumerated() {
                let hash = name.withUnsafeBytes { Self.hash(UnsafeRawBufferPointer(rebasing: $0.dropLast())) }
                next[index] = first[hash] ?? -1
                first[hash] = index
            }
        }

        func index(of name: UnsafeRawBufferPointer) -> Int? {
            var index = first[Self.hash(name)] ?? -1
            while index >= 0 {
                let same = names[index].withUnsafeBytes { bytes in
                    bytes.count - 1 == name.count
                        && (name.count == 0 || memcmp(bytes.baseAddress!, name.baseAddress!, name.count) == 0)
                }
                if same {
                    return index
                }
                index = next[index]
            }
            return nil
        }

        private static func hash(_ bytes: UnsafeRawBufferPointer) -> Int {
            var hasher = Hasher()
            hasher.combine(bytes: bytes)
            return hasher.finalize()
        }
    }
}

/// Relative paths as a tree of their names, split at each "/" byte: a "/" followed by a
/// combining mark is one Character with it. Each name is a C string, as the calls that take it
/// read it. A folder entry's mode and times are on its name.
private struct Names {
    var children: [[CChar]: Names] = [:]
    var folder: Folder?

    var isEmpty: Bool { children.isEmpty }

    init() {}

    /// The names of `paths`, of the folders `inside` are in, and of `folders`, with their
    /// entries' modes and times. `onProgress` is called before each path is inserted.
    init(
        _ paths: Set<String>, inside: Set<String> = [], folders: [String: Folder],
        onProgress: () -> Void = {}
    ) {
        for path in paths {
            onProgress()
            insert(path.utf8[...], folder: nil)
        }
        for path in inside {
            onProgress()
            // Only the folders it's in: what's before its last name.
            if let slash = path.utf8.lastIndex(of: Self.slash) {
                insert(path.utf8[..<slash], folder: nil)
            }
        }
        for (path, folder) in folders {
            onProgress()
            insert(path.utf8[...], folder: folder)
        }
    }

    private static let slash = UInt8(ascii: "/")

    /// Inserts the names in `path`, split at each "/" byte, with `folder` on the last.
    private mutating func insert(_ path: Substring.UTF8View, folder: Folder?) {
        guard let start = path.firstIndex(where: { $0 != Self.slash }) else {
            if let folder {
                self.folder = folder
            }
            return
        }
        let end = path[start...].firstIndex(of: Self.slash) ?? path.endIndex
        let name = path[start..<end]
        let key = [CChar](unsafeUninitializedCapacity: name.count + 1) { buffer, count in
            for (index, byte) in name.enumerated() {
                buffer[index] = CChar(bitPattern: byte)
            }
            buffer[name.count] = 0
            count = name.count + 1
        }
        children[key, default: Names()].insert(path[end...], folder: folder)
    }
}
