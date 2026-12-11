import ArchiveKit
import FP
import Foundation

/// Extracts the archive at `url` into a new folder beside it, named as the archive without its
/// format's extension (x.tar.gz into x, or x 1 when x is taken), and returns the folder. With
/// `deleteAfterExtraction`, the archive is removed once it's extracted.
@concurrent
nonisolated func extractArchive(at url: URL, deleteAfterExtraction: Bool) async -> Result<
    URL, ExtractionError
> {
    await ArchiveRegistry.format(for: url)
        .flatMap { format in
            let name = format.outputName(forFilename: url.lastPathComponent)
            let destination = uniqueDestination(
                for: url.deletingLastPathComponent().appendingPathComponent(name)
            )
            return createDirectory(at: destination).map { (format, destination) }
        }
        .flatMapAsync { format, destination in
            await Extractor.extract(url, as: format, into: destination)
                .mapError(ExtractionError.archive)
                .map { destination }
        }
        .tap { _ in
            deleteAfterExtraction ? removeFile(at: url) : .success(())
        }
}

enum ExtractionError: LocalizedError {
    case unsupportedFormat(String)
    case archive(ArchiveError)
    case fileSystemError(Error)

    var errorDescription: String? {
        switch self {
            case .unsupportedFormat(let ext):
                return "Unsupported archive format: \(ext)"
            case .archive(let error):
                return error.localizedDescription
            case .fileSystemError(let error):
                return error.localizedDescription
        }
    }
}
