import Foundation

/// The `number`th name to try for `url`: `url` itself, then "Photos 1" for a folder, "notes 1.txt"
/// for a file, its number before its extension.
nonisolated func candidate(_ url: URL, _ number: Int, isDirectory: Bool) -> URL {
    guard number > 0 else {
        return url
    }
    let filename = url.lastPathComponent
    let pathExtension = isDirectory ? "" : (filename as NSString).pathExtension
    let base = pathExtension.isEmpty ? filename : (filename as NSString).deletingPathExtension
    let name = "\(base) \(number)" + (pathExtension.isEmpty ? "" : ".\(pathExtension)")
    return url.deletingLastPathComponent().appendingPathComponent(name)
}

/// Makes a new folder at `url`, or at the next free name beside it, and returns it. mkdir fails
/// when something's there already, so extractions at once each get a folder of their own.
nonisolated func makeFolder(atFreeName url: URL) -> Result<URL, ExtractionError> {
    var number = 0
    while true {
        let folder = candidate(url, number, isDirectory: true)
        if mkdir(folder.path, 0o777) == 0 {
            return .success(folder)
        }
        guard errno == EEXIST else {
            return .failure(.fileSystemError(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)))
        }
        number += 1
    }
}

/// Moves `item` to `url`, or to the next free name beside it, never onto what's there, and
/// returns where it went: renamex_np with RENAME_EXCL fails when something's there already.
nonisolated func move(_ item: URL, toFreeName url: URL, isDirectory: Bool) -> Result<URL, ExtractionError> {
    var number = 0
    while true {
        let target = candidate(url, number, isDirectory: isDirectory)
        if renamex_np(item.path, target.path, UInt32(RENAME_EXCL)) == 0 {
            return .success(target)
        }
        guard errno == EEXIST else {
            return .failure(.fileSystemError(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)))
        }
        number += 1
    }
}

/// The names in the folder at `url`, as readdir lists them: FileManager leaves out names that
/// start with "._".
nonisolated func names(inFolder url: URL) -> Result<[String], ExtractionError> {
    guard let folder = opendir(url.path) else {
        return .failure(.fileSystemError(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)))
    }
    defer { closedir(folder) }

    var names: [String] = []
    while let entry = readdir(folder) {
        let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
            String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
        }
        if name != ".", name != ".." {
            names.append(name)
        }
    }
    return .success(names)
}

/// The type of the item at `url` itself, not of what a symlink there points to.
nonisolated func itemType(at url: URL) -> FileAttributeType? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return attributes?[.type] as? FileAttributeType
}

/// Moves the item at `url` to the Trash, its volume's, and returns where it went, when the
/// Trash says. On a volume with no Trash, as some network shares are, it fails, and the item
/// stays where it is: nothing is deleted outright.
nonisolated func trashFile(at url: URL) -> Result<URL?, ExtractionError> {
    var trashed: NSURL?
    do {
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
        return .success(trashed as URL?)
    } catch {
        return .failure(.notTrashed(error))
    }
}

nonisolated func removeFile(at url: URL) -> Result<Void, ExtractionError> {
    do {
        try FileManager.default.removeItem(at: url)
        return .success(())
    } catch {
        return .failure(.fileSystemError(error))
    }
}
