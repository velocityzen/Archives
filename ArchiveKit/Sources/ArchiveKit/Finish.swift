import CArchive
import Darwin

/// A folder entry's mode and times, which Finish gives the folder once libarchive is done.
///
/// libarchive would set a folder's times when it closes, opening the folder by its full path: a
/// folder whose path is longer than PATH_MAX can't be opened, and keeps the time it was made at.
/// And a folder that was made for an entry inside it before its own entry came gets its times
/// when that entry comes, which the next entry written inside it changes. So libarchive is
/// given a folder entry without its times, see ``Folder/take(from:order:)``, and Finish sets
/// them, in the one call setattrlistat makes.
struct Folder: Sendable {
    /// The entry's place among the archive's entries: of entries that name one folder, spelled
    /// several ways, the last one's mode and times are the folder's.
    let order: Int
    let mode: mode_t
    let created: timespec?
    let modified: timespec?
    let accessed: timespec?

    /// The folder `entry` is, or `nil` when it isn't one.
    init?(_ entry: OpaquePointer, order: Int) {
        guard archive_entry_filetype(entry) == mode_t(S_IFDIR) else {
            return nil
        }
        self.order = order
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
    static func take(from entry: OpaquePointer, order: Int) -> Folder? {
        guard let folder = Folder(entry, order: order) else {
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
/// quarantined itself. A folder's items are read with getattrlistbulk, many a call. When it
/// doesn't list each name as it was given, each is read with fstatat: on a file system that
/// ignores case or normalization, several spellings can name one item. Folders named so, by
/// their device and inode, are made one, with the names in each and the last of their entries,
/// see ``Names/merge(_:into:)``. So each folder is finished once, after everything in it, and
/// gets its last entry's mode and times.
/// An item that isn't there, having failed before it was written, is left out, as is one whose
/// name is too long to be there.
///
/// An item that can't be finished doesn't stop the rest: Finish goes on with every other item
/// it can reach, and into a folder it could open but not quarantine, and fails with the first
/// failure once it's done. So when one item of a hostile archive fails, the rest still get the
/// quarantine. Only a folder that moved while the walk had it closed ends the walk, as what's
/// left can't be reached safely: see ``Walk``.
///
/// However deep the folders go, finishing them takes no more of the thread's stack, and keeps
/// no more than ``openFolders`` of them open: see ``Walk``.
///
/// macOS lets an item's owner change its attributes only when they can write it, and open it
/// only when they can read it: an item without read and write for its owner, or a folder its
/// owner can't enter, gets them while it's finished, and then its mode, or its entry's.
///
/// An item is quarantined through a descriptor of it: openat, fsetxattr and close. Most files
/// aren't Finish's to quarantine: Extraction gave them the quarantine as libarchive finished
/// them, see ``Extraction``. Those are in `quarantinedFiles`, and only the folders they're in
/// are Finish's.
///
/// `onProgress` is called before each item is finished, as Extraction calls it between entries,
/// so a helper that's finishing many items still tells the app it's alive.
enum Finish {
    /// The most folders the walk keeps open at once, besides the destination: one for each
    /// level it's in, up to this many. No archive but a hostile one nests folders this deep,
    /// and it's half the 256 files an app opened from Finder may have open.
    static let openFolders = 128

    static func apply(
        quarantine: [UInt8]?,
        folders: [String: Folder],
        to extracted: Set<String>,
        quarantinedFiles: Set<String> = [],
        under root: String,
        onProgress: @escaping () -> Void = {}
    ) -> Result<Void, ArchiveError> {
        var names =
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

        var failure: ArchiveError?
        if let quarantine, fsetxattr(folder, Quarantine.attribute, quarantine, quarantine.count, 0, 0) != 0 {
            failure = .unquarantined(path: root, errno: errno)
        }
        return Walk(quarantine: quarantine, onProgress: onProgress)
            .finish(&names, in: folder, at: root, failing: failure)
    }
}

/// Finishes what a Names holds in a loop with a stack of its own, rather than by calling
/// itself for each folder: a hostile archive can nest folders many thousands deep, more than a
/// thread's stack holds calls for.
///
/// The walk is in one folder at a time, the level, with the folders it's in above it, each
/// open, so the items in each are reached by name. Past ``Finish/openFolders``, the shallowest
/// one open is closed, and once the walk comes back up to it, it's opened again as ".." of the
/// folder that was in it. That has to be the folder it was when it was closed: one moved
/// meanwhile ends the walk, rather than leading it anywhere else. Any other failure is kept,
/// the first one, and the walk goes on.
///
/// The benchmarks count each retain, release and allocation. So each level is changed where
/// it is on the stack, a name is moved rather than copied, a failure gives back its item's
/// name for the path in its message, and an archive with no folder to enter makes no stack.
/// What starting an item does only when it fails is in functions of its own, so the compiler
/// inlines the rest: a call of its own costs a retain for each folder entered.
private struct Walk {
    let quarantine: [UInt8]?
    let onProgress: () -> Void

    /// Where the walk is among a folder's items, with what was read of each.
    private struct Cursor {
        let items: [[CChar]: Names.Item]
        var next: Dictionary<[CChar], Names.Item>.Index
        /// What was read of each item, by the folder's listing or with fstatat, in the order
        /// they're walked in, if it was read: a dictionary not changed lists its keys in the
        /// order it's walked in.
        let listed: [Status?]?
        var listedIndex = 0

        /// At the start of `items`, in the folder open as `folder`, listed once, as it was just
        /// opened, at its start.
        init(_ items: [[CChar]: Names.Item], in folder: Int32) {
            self.items = items
            next = items.startIndex
            listed = Listing.statuses(of: items.keys, in: folder)
        }

        /// At the start of `items`, with what was read of each, in the order they're walked in.
        init(_ items: [[CChar]: Names.Item], listed: [Status?]?) {
            self.items = items
            next = items.startIndex
            self.listed = listed
        }

        /// The next item to finish, with what was read of it, or `nil` once there's none.
        mutating func advance() -> (name: [CChar], item: Names.Item, listed: Status?)? {
            guard next != items.endIndex else {
                return nil
            }
            let (name, item) = items[next]
            next = items.index(after: next)
            listedIndex += 1
            return (name, item, listed?[listedIndex - 1])
        }
    }

    /// A folder the walk is in: where it is among the folder's items, and what's left to finish
    /// the folder itself once they're finished.
    private struct Level {
        /// The folder, or -1 while it's closed to keep few open.
        var descriptor: Int32
        /// The folder's device and inode, taken as it was closed.
        var identity: (device: dev_t, inode: ino_t)?
        var cursor: Cursor
        /// Its name in the folder it's in: empty for the destination.
        let name: [CChar]
        /// Its mode as it was found, its mode while it's walked, and its entry.
        let mode: mode_t
        let current: mode_t
        let entry: Folder?
        /// Why it couldn't be quarantined, if it couldn't: the walk still goes into it.
        var unquarantined: Failure? = nil
    }

    /// Why an item failed, which becomes an ArchiveError once the walk puts in its path: the
    /// walk builds paths only for messages, and only on a failure.
    private enum Failure: Error {
        case unwritable(errno: Int32)
        case unquarantined(errno: Int32)
        case moved

        func error(at path: String) -> ArchiveError {
            switch self {
                case .unwritable(let code): .unwritable(path: path, errno: code)
                case .unquarantined(let code): .unquarantined(path: path, errno: code)
                case .moved: .unwritable(path: path, message: "The folder moved while it was extracted.")
            }
        }
    }

    /// Finishes what `names` holds under the destination, open as `root`, whose path is `path`,
    /// for messages, and fails with `failure`, if it's given one, or the first of its own.
    func finish(_ names: inout Names, in root: Int32, at path: String, failing failure: ArchiveError?)
        -> Result<Void, ArchiveError>
    {
        var failure = failure
        // Listed before the cursor is made: changed once it's made, it's copied, not moved,
        // into the level of the first folder the walk enters.
        let statuses = Listing.statuses(of: names.destination.keys, in: root)
        var destination =
            statuses == nil && names.destination.count > 1
            ? Self.unaliased(names.destination, in: root, names: &names)
            : Cursor(names.destination, listed: statuses)
        while let (name, item, listed) = destination.advance() {
            // The name is moved into the level of a folder the walk enters, or given back.
            switch start(consume name, item, of: &names, listed: listed, in: root) {
                case .finished:
                    continue
                case .entered(let entered):
                    let destination = Level(
                        descriptor: root, cursor: destination, name: [], mode: 0, current: 0, entry: nil)
                    return descend(into: entered, from: destination, of: &names, at: path, failing: failure)
                case .failed(let failed, let name):
                    if failure == nil {
                        failure = failed.error(at: Self.path(path, EmptyCollection(), name))
                    }
            }
        }
        return failure.map { .failure($0) } ?? .success(())
    }

    /// Finishes what's in `entered`, a folder in the `destination`, `entered` itself, and the
    /// rest of the destination, as the walk goes down into folders and back up, and fails with
    /// `failure`, if it's given one, or the first of its own. An archive that has nothing to
    /// enter never needs the stack of levels, so it's made here.
    private func descend(
        into entered: Level, from destination: Level, of names: inout Names, at path: String,
        failing failure: ArchiveError?
    ) -> Result<Void, ArchiveError> {
        // The folders the walk is in, from the destination, never closed, to the one it's in.
        // Those from `firstOpen` on are open. Each is changed where it is.
        var levels: [Level] = []
        // Room for the levels most archives go to, made once.
        levels.reserveCapacity(16)
        levels.append(destination)
        levels.append(entered)
        var firstOpen = 1
        var failure = failure
        if failure == nil, let unquarantined = entered.unquarantined {
            failure = unquarantined.error(at: Self.path(path, levels))
        }

        while true {
            guard let (name, item, listed) = levels[levels.count - 1].cursor.advance() else {
                // Everything in the folder is finished: back up to the folder it's in, to finish it.
                guard levels.count > 1 else {
                    return failure.map { .failure($0) } ?? .success(())
                }
                let finished = levels.removeLast()
                let up = levels.count - 1
                if levels[up].descriptor < 0 {
                    switch Self.reopen(levels[up].identity, from: finished.descriptor) {
                        case .success(let descriptor): levels[up].descriptor = descriptor
                        case .failure(let moved):
                            let error = failure ?? moved.error(at: Self.path(path, levels))
                            levels.append(finished)
                            return Self.unwind(error, &levels)
                    }
                    firstOpen = up
                }
                Darwin.close(finished.descriptor)
                let ended = Self.end(
                    finished.name, mode: finished.mode, current: finished.current, entry: finished.entry,
                    in: levels[up].descriptor)
                if case .failure(let failed) = ended, failure == nil {
                    failure = failed.error(at: Self.path(path, levels, finished.name))
                }
                continue
            }

            var unquarantined: Failure?
            switch start(consume name, item, of: &names, listed: listed, in: levels[levels.count - 1].descriptor) {
                case .finished:
                    break
                case .entered(let entered):
                    unquarantined = entered.unquarantined
                    levels.append(entered)
                    // Over the limit: the shallowest open is closed.
                    if levels.count - firstOpen > Finish.openFolders {
                        if case .failure(let closing) = Self.closeForNow(&levels[firstOpen]) {
                            let error = failure ?? closing.error(at: Self.path(path, levels[...firstOpen]))
                            return Self.unwind(error, &levels)
                        }
                        firstOpen += 1
                    }
                case .failed(let failed, let name):
                    if failure == nil {
                        failure = failed.error(at: Self.path(path, levels, name))
                    }
            }
            // The failure is kept after the switch. Kept in it, where it may release the failure
            // before it, it would have the level the switch entered copied into `levels`, not
            // moved: three retains for each folder.
            if let unquarantined, failure == nil {
                failure = unquarantined.error(at: Self.path(path, levels))
            }
        }
    }

    /// What came of starting an item.
    private enum Started {
        /// It's finished, or it isn't there.
        case finished
        /// A folder with items to finish, open, as the level the walk goes into, even if it
        /// couldn't be quarantined.
        case entered(Level)
        /// It failed: its name is given back, for the path in the message.
        case failed(Failure, name: [CChar])
    }

    /// Starts finishing the item `name`, `item` in `names`, in `folder`: gives it what its owner
    /// needs to quarantine and enter it, and the quarantine. A folder with items to finish is
    /// returned open, as the level the walk goes into, even when it couldn't be quarantined, so
    /// what's in it still is, and is finished once they are; anything else is finished now.
    /// `listed` is what was read of it with the rest of the folder, if it was.
    private func start(
        _ name: __owned [CChar], _ item: Names.Item, of names: inout Names, listed: Status?, in folder: Int32
    ) -> Started {
        onProgress()
        guard let status = listed ?? Status(of: name, in: folder) else {
            return Self.unread(name, errno: errno)
        }

        // Only what is a folder: a later entry may have put something else in its place.
        let items = status.isFolder && item.node >= 0 ? names.items(of: item.node) : [:]
        let entry = status.isFolder ? item.folder : nil
        let entering = !items.isEmpty
        let mode = status.mode

        var current = mode
        if quarantine != nil || entering {
            let needed = S_IRUSR | (quarantine != nil ? S_IWUSR : 0) | (entering ? S_IXUSR : 0)
            if mode & needed != needed {
                guard fchmodat(folder, name, mode | needed, AT_SYMLINK_NOFOLLOW) == 0 else {
                    return .failed(.unwritable(errno: errno), name: name)
                }
                current = mode | needed
            }
            // A symlink itself rather than what it points to. O_NONBLOCK: opening a FIFO waits
            // for a writer otherwise.
            let opened = openat(folder, name, O_RDONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC)
            var failure: Failure?
            if opened < 0 {
                failure = .unwritable(errno: errno)
            } else if let quarantine, fsetxattr(opened, Quarantine.attribute, quarantine, quarantine.count, 0, 0) != 0 {
                failure = .unquarantined(errno: errno)
                if !entering {
                    Darwin.close(opened)
                }
            }
            // A folder that couldn't be quarantined is still gone into, if it opened.
            if let failure, !entering || opened < 0 {
                return Self.failed(name, failure, mode: mode, current: current, in: folder)
            }
            if entering {
                var cursor = Cursor(items, in: opened)
                if cursor.listed == nil, cursor.items.count > 1 {
                    cursor = Self.unaliased(cursor.items, in: opened, names: &names)
                }
                return .entered(
                    Level(
                        descriptor: opened, cursor: cursor, name: consume name, mode: mode, current: current,
                        entry: entry, unquarantined: failure))
            }
            Darwin.close(opened)
        }
        switch Self.end(name, mode: mode, current: current, entry: entry, in: folder) {
            case .success: return .finished
            case .failure(let failure): return .failed(failure, name: name)
        }
    }

    /// A cursor at the start of `items`, in `folder`, whose listing didn't hold each of them
    /// byte for byte. Each is read with fstatat, and the names of one folder are made one: on a
    /// file system that ignores case or normalization, several spellings can name it. Folders
    /// with one device and inode are merged, see ``Names/merge(_:into:)``, under the name first
    /// by bytes, and then each name is read again as the walk gets to it. Without such names,
    /// the cursor keeps what was read of each.
    @inline(never)
    private static func unaliased(_ items: [[CChar]: Names.Item], in folder: Int32, names: inout Names) -> Cursor {
        let keys = Array(items.keys)
        var statuses: [Status?] = []
        statuses.reserveCapacity(keys.count)
        // The folders among them, by device and inode, then name.
        var folders: [(device: dev_t, inode: ino_t, index: Int)] = []
        for (index, key) in keys.enumerated() {
            var status = stat()
            guard fstatat(folder, key, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                statuses.append(nil)
                continue
            }
            let isFolder = status.st_mode & S_IFMT == S_IFDIR
            statuses.append(Status(isFolder: isFolder, mode: status.st_mode & 0o7777))
            if isFolder {
                folders.append((status.st_dev, status.st_ino, index))
            }
        }
        folders.sort { first, second in
            guard first.device == second.device, first.inode == second.inode else {
                return (first.device, first.inode) < (second.device, second.inode)
            }
            return keys[first.index].lexicographicallyPrecedes(keys[second.index])
        }

        var merging = items
        var merged = false
        var first = 0
        while first < folders.count {
            var end = first + 1
            while end < folders.count, folders[end].device == folders[first].device,
                folders[end].inode == folders[first].inode
            {
                end += 1
            }
            if end - first > 1, let kept = merging[keys[folders[first].index]] {
                var item = kept
                for other in folders[(first + 1)..<end] {
                    if let spelled = merging.removeValue(forKey: keys[other.index]) {
                        item = names.merge(spelled, into: item)
                    }
                }
                merging[keys[folders[first].index]] = item
                merged = true
            }
            first = end
        }
        // Merged, the dictionary walks its names in another order than they were read in.
        return merged ? Cursor(merging, listed: nil) : Cursor(items, listed: statuses)
    }

    /// What came of the item `name`, which couldn't be read, as errno, `code`, says. One that
    /// isn't there is finished: it failed before it was written, its name is too long to be, or
    /// what it's in isn't a folder.
    @inline(never)
    private static func unread(_ name: __owned [CChar], errno code: Int32) -> Started {
        switch code {
            case ENOENT, ENAMETOOLONG, ENOTDIR: .finished
            default: .failed(.unwritable(errno: code), name: name)
        }
    }

    /// Fails the item `name` in `folder` with `failure`, once it has back the mode it was found
    /// with, if it was given another.
    @inline(never)
    private static func failed(
        _ name: __owned [CChar], _ failure: Failure, mode: mode_t, current: mode_t, in folder: Int32
    ) -> Started {
        if current != mode {
            fchmodat(folder, name, mode, AT_SYMLINK_NOFOLLOW)
        }
        return .failed(failure, name: name)
    }

    /// Finishes the item `name` in `folder`, once what's in it is: gives it its entry's mode, or
    /// back the mode it was found with, and its entry's times.
    private static func end(
        _ name: [CChar], mode: mode_t, current: mode_t, entry: Folder?, in folder: Int32
    ) -> Result<Void, Failure> {
        let wanted = entry?.mode ?? mode
        if current != wanted {
            guard fchmodat(folder, name, wanted, AT_SYMLINK_NOFOLLOW) == 0 else {
                return .failure(.unwritable(errno: errno))
            }
        }
        if let entry, entry.hasTimes {
            guard entry.setTimes(of: name, in: folder) == 0 else {
                return .failure(.unwritable(errno: errno))
            }
        }
        return .success(())
    }

    /// Closes `level`'s folder until the walk comes back up to it, taking its identity first.
    private static func closeForNow(_ level: inout Level) -> Result<Void, Failure> {
        var status = stat()
        guard fstat(level.descriptor, &status) == 0 else {
            return .failure(.unwritable(errno: errno))
        }
        Darwin.close(level.descriptor)
        level.descriptor = -1
        level.identity = (status.st_dev, status.st_ino)
        return .success(())
    }

    /// Opens a folder closed with `identity` again, as ".." of the folder in it, open as
    /// `inside`: it has to be the folder it was when it was closed.
    private static func reopen(_ identity: (device: dev_t, inode: ino_t)?, from inside: Int32) -> Result<Int32, Failure>
    {
        let folder = openat(inside, "..", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else {
            return .failure(.unwritable(errno: errno))
        }
        var status = stat()
        guard fstat(folder, &status) == 0, let identity, status.st_dev == identity.device,
            status.st_ino == identity.inode
        else {
            Darwin.close(folder)
            return .failure(.moved)
        }
        return .success(folder)
    }

    /// Fails the walk with `failure`: closes each of `levels` but the destination, which Finish
    /// closes, and gives each the mode it was found with, if it was given another, when the
    /// folder it's in can be reached.
    private static func unwind(_ failure: ArchiveError, _ levels: inout [Level]) -> Result<Void, ArchiveError> {
        while levels.count > 1 {
            let level = levels.removeLast()
            let up = levels.count - 1
            if levels[up].descriptor < 0, level.descriptor >= 0,
                case .success(let descriptor) = reopen(levels[up].identity, from: level.descriptor)
            {
                levels[up].descriptor = descriptor
            }
            if level.current != level.mode, levels[up].descriptor >= 0 {
                fchmodat(levels[up].descriptor, level.name, level.mode, AT_SYMLINK_NOFOLLOW)
            }
            if level.descriptor >= 0 {
                Darwin.close(level.descriptor)
            }
        }
        return .failure(failure)
    }

    /// The path of `levels`, the destination first, at `root`, and of the item `name` in the
    /// last, for messages.
    private static func path(_ root: String, _ levels: some Sequence<Level>, _ name: [CChar]? = nil) -> String {
        (levels.map(\.name) + [name ?? []])
            .filter { !$0.isEmpty }
            .reduce(root) { path, name in
                path + "/" + String(decoding: name.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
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

    /// The status of each of `names` in `folder`, as its listing gives it, or `nil` when there
    /// are too few to be worth a listing, it fails, or it doesn't hold each name byte for byte.
    /// A name it doesn't hold may still be there, as another name's item, named another way on
    /// a file system that ignores case or normalization: finishing one changes the other, and
    /// a status listed before that is stale.
    static func statuses(of keys: Dictionary<[CChar], Names.Item>.Keys, in folder: Int32) -> [Status?]? {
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
            return found == names.count ? statuses : nil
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
///
/// The names in each folder that holds any are a node, in one array, so the tree is made and
/// freed without recursion, however deep it goes. A name holds the index of its node, and a
/// folder with no names in it needs none. The destination's names are held apart: names only
/// in the destination need no array.
private struct Names {
    /// A name's folder entry, if any, and the node of the names in it, or -1.
    struct Item {
        var folder: Folder?
        var node = -1
    }

    /// The names in the destination.
    private(set) var destination: [[CChar]: Item] = [:]
    /// The names in each folder that holds any, by node.
    private var nodes: [[[CChar]: Item]] = []
    /// How many nodes the array makes room for when it's first needed.
    private var room = 0

    var isEmpty: Bool { destination.isEmpty }

    /// The names in `node`.
    func items(of node: Int) -> [[CChar]: Item] {
        nodes[node]
    }

    init() {}

    /// The names of `paths`, of the folders `inside` are in, and of `folders`, with their
    /// entries' modes and times. `onProgress` is called before each path is inserted.
    init(
        _ paths: Set<String>, inside: Set<String> = [], folders: [String: Folder],
        onProgress: () -> Void = {}
    ) {
        // Most paths add one name, and those `inside` few: one array, grown rarely.
        room = paths.count + folders.count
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
        // The node of the names the next one goes in: -1 for the destination's.
        var node = -1
        // Each name is found by index: a slice of `path` would retain its string.
        var index = Self.skippingSlashes(in: path, from: path.startIndex)
        while index < path.endIndex {
            let start = index
            while index < path.endIndex, path[index] != Self.slash {
                path.formIndex(after: &index)
            }
            let count = path.distance(from: start, to: index)
            index = Self.skippingSlashes(in: path, from: index)
            let last = index == path.endIndex
            let key = [CChar](unsafeUninitializedCapacity: count + 1) { buffer, initialized in
                var byte = start
                for offset in 0..<count {
                    buffer[offset] = CChar(bitPattern: path[byte])
                    path.formIndex(after: &byte)
                }
                buffer[count] = 0
                initialized = count + 1
            }

            // Looked up, and set only when it's new or changes: a dictionary's subscript with a
            // default releases the default's closure on each call.
            let found = node < 0 ? destination[key] : nodes[node][key]
            var item = found ?? Item()
            if last {
                if let folder {
                    item.folder = folder
                }
            } else if item.node < 0 {
                if nodes.capacity == 0 {
                    nodes.reserveCapacity(room)
                }
                item.node = nodes.count
                nodes.append([:])
            }
            if found == nil || last && folder != nil || found?.node != item.node {
                if node < 0 {
                    destination[key] = item
                } else {
                    nodes[node][key] = item
                }
            }
            node = item.node
        }
    }

    /// `other` merged into `item`, names of one folder, spelled two ways that the file system
    /// takes as one: the later of their entries, see ``Folder/order``, and the names in each.
    /// A name in both is merged the same way, in a loop, however deep they go, and what was
    /// `other`'s is left empty.
    mutating func merge(_ other: Item, into item: Item) -> Item {
        let merged = Item(folder: Self.later(item.folder, other.folder), node: item.node >= 0 ? item.node : other.node)
        guard item.node >= 0, other.node >= 0 else {
            return merged
        }
        // Nodes whose names move into another's.
        var moving = [(into: item.node, from: other.node)]
        while let (into, from) = moving.popLast() {
            for (name, theirs) in nodes[from] {
                guard let ours = nodes[into][name] else {
                    nodes[into][name] = theirs
                    continue
                }
                if ours.node >= 0, theirs.node >= 0 {
                    moving.append((ours.node, theirs.node))
                }
                nodes[into][name] = Item(
                    folder: Self.later(ours.folder, theirs.folder), node: ours.node >= 0 ? ours.node : theirs.node)
            }
            nodes[from] = [:]
        }
        return merged
    }

    /// The later of two entries of a folder, by their place in the archive.
    private static func later(_ first: Folder?, _ second: Folder?) -> Folder? {
        guard let first, let second else {
            return first ?? second
        }
        return second.order > first.order ? second : first
    }

    /// The index of the first byte of `path` from `index` on that isn't "/", or its end.
    private static func skippingSlashes(in path: Substring.UTF8View, from index: String.Index) -> String.Index {
        var index = index
        while index < path.endIndex, path[index] == slash {
            path.formIndex(after: &index)
        }
        return index
    }
}
