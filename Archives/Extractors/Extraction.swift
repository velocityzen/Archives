import ArchiveKit
import FP
import Foundation

/// Extracts the archive at `url` beside it, and returns what it put there.
///
/// Several items at the archive's top level go into a new folder named as the archive without
/// its format's extension: x.tar.gz into x, or x 1 when x is taken. A single folder goes beside
/// the archive as it is, and so does a single file, unless `folderForSingleFile`: a compressed
/// file, such as a .gz, is a single file. An extraction that fails keeps what it extracted, and
/// its folder goes when it's empty. With `deleteAfterExtraction`, the archive is moved to
/// the Trash once it's extracted, so it can be put back; when it can't be, it's kept, and the
/// extraction fails with ``ExtractionError/notTrashed(_:)``. `onProgress` is told how much of the
/// archive has been read, from 0 to 1, at most every quarter second.
@concurrent
nonisolated func extractArchive(
    at url: URL,
    deleteAfterExtraction: Bool,
    folderForSingleFile: Bool = false,
    onProgress: (@Sendable (Double) -> Void)? = nil
) async -> Result<URL, ExtractionError> {
    await ArchiveRegistry.format(for: url)
        .flatMap { format in
            let name = format.outputName(forFilename: url.lastPathComponent)
            return makeFolder(atFreeName: url.deletingLastPathComponent().appendingPathComponent(name))
                .map { (format, $0) }
        }
        .flatMapAsync { format, destination in
            await ExtractionProcess.extract(
                url, as: format, into: destination, helper: helper, onProgress: onProgress
            )
            .mapError(ExtractionError.archive)
            // A failure that extracted nothing, as an encrypted or unreadable archive's,
            // leaves nothing: rmdir removes the folder only when it's empty, so what a
            // failure extracted stays.
            .tapError { _ in rmdir(destination.path) }
            .map { destination }
        }
        .flatMap { folder in
            settle(folder, folderForSingleFile: folderForSingleFile)
        }
        .tap { _ in
            deleteAfterExtraction ? trashFile(at: url).map { _ in } : .success(())
        }
}

/// The app itself, which Main makes the helper ArchiveKit extracts in: an extraction runs in a
/// process of its own, which is ended when it stops making progress, and whose umask, which
/// libarchive sets to 0 and back, is no one else's.
nonisolated let helper = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])

/// Returns `folder`, the new folder an archive was extracted into, or when the archive held a
/// single folder, or a single file and not `folderForSingleFile`, that item, moved beside
/// `folder`, which goes. A folder that's empty, holds several items, or a single symlink or
/// other special file, stays.
nonisolated func settle(_ folder: URL, folderForSingleFile: Bool) -> Result<URL, ExtractionError> {
    names(inFolder: folder).flatMap { names in
        guard names.count == 1, let name = names.first else {
            return .success(folder)
        }
        switch itemType(at: folder.appendingPathComponent(name)) {
            case .typeDirectory:
                return moveOut(name, from: folder, isDirectory: true)
            case .typeRegular where !folderForSingleFile:
                return moveOut(name, from: folder, isDirectory: false)
            default:
                return .success(folder)
        }
    }
}

/// Moves the item `name` out of `folder`, to beside it, under its own name or the next free
/// one, and removes `folder`. The item may be named as `folder` is, so `folder` steps aside
/// first, under a hidden name, and comes back, under a free name, if the item can't be moved.
private nonisolated func moveOut(_ name: String, from folder: URL, isDirectory: Bool) -> Result<
    URL, ExtractionError
> {
    let parent = folder.deletingLastPathComponent()
    let hidden = parent.appendingPathComponent(".\(folder.lastPathComponent)-\(UUID().uuidString)")
    return move(folder, toFreeName: hidden, isDirectory: true).flatMap { aside in
        let moved = move(
            aside.appendingPathComponent(name), toFreeName: parent.appendingPathComponent(name),
            isDirectory: isDirectory)
        guard case .success(let target) = moved else {
            _ = move(aside, toFreeName: folder, isDirectory: true)
            return moved
        }
        return removeFile(at: aside).map { target }
    }
}

enum ExtractionError: LocalizedError {
    case unsupportedFormat(String)
    case archive(ArchiveError)
    case fileSystemError(Error)
    /// The archive was extracted, but couldn't be moved to the Trash, as on a volume with none,
    /// and was kept.
    case notTrashed(Error)

    var errorDescription: String? {
        switch self {
            case .unsupportedFormat(let ext):
                return "Unsupported archive format: \(ext)"
            case .archive(let error):
                return error.localizedDescription
            case .fileSystemError(let error):
                return error.localizedDescription
            case .notTrashed(let error):
                return "Extracted, but the archive couldn't be moved to the Trash, so it's kept: "
                    + error.localizedDescription
        }
    }
}
