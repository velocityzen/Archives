import Darwin
import Foundation

/// An item on disk as the tests compare them: its path under a folder, its kind, a file's
/// contents and executable bit, a symlink's target.
struct Item: Hashable, Sendable, CustomStringConvertible {
    enum Kind: Hashable, Sendable {
        case file(contents: [UInt8], executable: Bool)
        case directory
        case symlink(target: String)
    }

    let path: String
    let kind: Kind

    var description: String {
        switch kind {
            case .file(let contents, let executable):
                let shown =
                    contents.count <= 32
                    ? "\(contents)" : "\(contents.count) bytes, hash \(contents.hashValue)"
                return "\(path): file\(executable ? ", executable" : ""), \(shown)"
            case .directory:
                return "\(path)/"
            case .symlink(let target):
                return "\(path) -> \(target)"
        }
    }
}

/// Reads what an extraction wrote. Everything is reached from the folder it's under one name at
/// a time, with openat and without following symlinks, so a path longer than PATH_MAX is read
/// too; and names are listed with readdir, as FileManager leaves out those starting with "._".
enum Disk {
    /// Every item under `root`, by its path relative to `root`, without the folders `skipping`
    /// names.
    static func items(under root: URL, skipping skipped: Set<String> = []) -> Set<Item> {
        var items = Set<Item>()
        walk(root) { folder, name, path, status in
            if skipped.contains(path) {
                return false
            }
            switch status.st_mode & S_IFMT {
                case S_IFDIR:
                    items.insert(Item(path: path, kind: .directory))
                case S_IFLNK:
                    items.insert(Item(path: path, kind: .symlink(target: readLink(name, in: folder))))
                default:
                    let executable = status.st_mode & S_IXUSR != 0
                    items.insert(
                        Item(path: path, kind: .file(contents: read(name, in: folder), executable: executable)))
            }
            return true
        }
        return items
    }

    /// Gives every item under `root` read and write for its owner, and every folder search, so
    /// it can be read and removed whatever an archive set its modes to.
    static func makeWritable(_ root: URL) {
        walk(
            root,
            before: { folder, name, status in
                let needed = S_IRUSR | S_IWUSR | (status.st_mode & S_IFMT == S_IFDIR ? S_IXUSR : 0)
                if status.st_mode & needed != needed {
                    fchmodat(folder, name, (status.st_mode & 0o7777) | needed, AT_SYMLINK_NOFOLLOW)
                }
            }
        ) { _, _, _, _ in true }
    }

    /// Calls `visit` with each item under `root`, its folder, its name and its path, entering
    /// the folders `visit` returns true for. `before` runs before an item is visited.
    private static func walk(
        _ root: URL,
        before: (Int32, String, stat) -> Void = { _, _, _ in },
        _ visit: (Int32, String, String, stat) -> Bool
    ) {
        let folder = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else {
            return
        }
        defer { close(folder) }
        walk(folder, "", before, visit)
    }

    private static func walk(
        _ folder: Int32,
        _ relative: String,
        _ before: (Int32, String, stat) -> Void,
        _ visit: (Int32, String, String, stat) -> Bool
    ) {
        for name in names(in: folder) {
            var status = stat()
            guard fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                continue
            }
            before(folder, name, status)
            guard fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                continue
            }
            let path = relative.isEmpty ? name : relative + "/" + name
            guard visit(folder, name, path, status), status.st_mode & S_IFMT == S_IFDIR else {
                continue
            }
            let inside = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard inside >= 0 else {
                continue
            }
            walk(inside, path, before, visit)
            close(inside)
        }
    }

    private static func names(in folder: Int32) -> [String] {
        let listing = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listing >= 0 else {
            return []
        }
        guard let directory = fdopendir(listing) else {
            close(listing)
            return []
        }
        defer { closedir(directory) }

        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." {
                names.append(name)
            }
        }
        return names
    }

    private static func read(_ name: String, in folder: Int32) -> [UInt8] {
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            return []
        }
        return Array(FileHandle(fileDescriptor: file, closeOnDealloc: true).readDataToEndOfFile())
    }

    private static func readLink(_ name: String, in folder: Int32) -> String {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = buffer.withUnsafeMutableBytes { bytes in
            readlinkat(folder, name, bytes.baseAddress!.assumingMemoryBound(to: CChar.self), bytes.count)
        }
        return String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
    }

    /// Calls `body` with the folder `relative` is in under `root`, opened, and its last name.
    private static func at<T>(_ relative: String, under root: URL, _ body: (Int32, String) -> T?) -> T? {
        let names = relative.utf8.split(separator: UInt8(ascii: "/"))
            .map { String(decoding: $0, as: UTF8.self) }
        guard let last = names.last else {
            return nil
        }
        var folder = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        for name in names.dropLast() where folder >= 0 {
            let inside = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(folder)
            folder = inside
        }
        guard folder >= 0 else {
            return nil
        }
        defer { close(folder) }
        return body(folder, last)
    }

    /// The modification time, in whole seconds, of the item at `relative` under `root`, not of
    /// what a symlink points to.
    static func modificationTime(of relative: String, under root: URL) -> Int? {
        at(relative, under: root) { folder, name in
            var status = stat()
            return fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0
                ? Int(status.st_mtimespec.tv_sec) : nil
        }
    }

    /// The creation time, in whole seconds, of the item at `relative` under `root`, not of
    /// what a symlink points to.
    static func creationTime(of relative: String, under root: URL) -> Int? {
        at(relative, under: root) { folder, name in
            var status = stat()
            return fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0
                ? Int(status.st_birthtimespec.tv_sec) : nil
        }
    }

    /// The device and inode of the item at `relative` under `root`, not of what a symlink
    /// points to: two paths with the same are hard links to one item.
    static func identity(of relative: String, under root: URL) -> [UInt64]? {
        at(relative, under: root) { folder, name in
            var status = stat()
            return fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0
                ? [UInt64(status.st_dev), status.st_ino] : nil
        }
    }

    /// The permissions of the item at `relative` under `root`.
    static func mode(of relative: String, under root: URL) -> Int? {
        at(relative, under: root) { folder, name in
            var status = stat()
            return fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0
                ? Int(status.st_mode & 0o7777) : nil
        }
    }

    /// The quarantine of the item at `relative` under `root`, or of `root` itself for "", on a
    /// symlink itself. The item has to be readable by its owner.
    static func quarantine(of relative: String, under root: URL) -> [UInt8]? {
        guard !relative.isEmpty else {
            return quarantine(root)
        }
        return at(relative, under: root) { folder, name in
            let item = openat(folder, name, O_RDONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC)
            guard item >= 0 else {
                return nil
            }
            defer { close(item) }
            var value = [UInt8](repeating: 0, count: 1024)
            let read = fgetxattr(item, "com.apple.quarantine", &value, value.count, 0, 0)
            return read > 0 ? Array(value.prefix(read)) : nil
        }
    }

    /// The process's umask, from the mode a new file gets. Read as macOS reads it, by setting
    /// it and setting it back, it could change what an extraction running at the same time
    /// makes.
    static func umask() -> Int {
        let probe = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveKitTests-umask-\(UUID().uuidString)").path
        let file = open(probe, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o777)
        precondition(file >= 0, "Can't make \(probe): \(String(cString: strerror(errno)))")
        defer {
            close(file)
            unlink(probe)
        }
        var status = stat()
        fstat(file, &status)
        return Int(~status.st_mode & 0o777)
    }

    static func linkCount(_ url: URL) -> Int {
        var status = stat()
        return lstat(url.path, &status) == 0 ? Int(status.st_nlink) : -1
    }

    static func quarantine(_ url: URL) -> [UInt8]? {
        let size = getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0 else {
            return nil
        }
        var value = [UInt8](repeating: 0, count: size)
        let read = getxattr(url.path, "com.apple.quarantine", &value, size, 0, XATTR_NOFOLLOW)
        return read > 0 ? Array(value.prefix(read)) : nil
    }

    static func setQuarantine(_ value: String, on url: URL) {
        _ = setxattr(url.path, "com.apple.quarantine", value, value.utf8.count, 0, 0)
    }
}
