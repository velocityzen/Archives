import ArchiveKit
import FP
import Foundation

/// The formats Archives extracts: every one with ArchiveKit, so none needs a tool installed.
nonisolated enum ArchiveRegistry {
    static let formats = ArchiveFormat.all

    /// The format a file's name says it is, by its longest extension: x.tar.gz is a gzipped tar.
    static func format(for url: URL) -> Result<ArchiveFormat, ExtractionError> {
        .fromOptional(
            ArchiveFormat.format(forFilename: url.lastPathComponent),
            error: .unsupportedFormat(url.pathExtension)
        )
    }

    static func isSupported(url: URL) -> Bool {
        ArchiveFormat.format(forFilename: url.lastPathComponent) != nil
    }
}
