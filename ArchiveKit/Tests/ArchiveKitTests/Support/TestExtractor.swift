import ArchiveKit
import Foundation

/// How the tests extract: in this process, or, with ARCHIVEKIT_TESTS_IN_HELPER=1 in the
/// environment, in a helper process, as the app does. CI runs the tests both ways.
enum TestExtractor {
    static let inHelper = ProcessInfo.processInfo.environment["ARCHIVEKIT_TESTS_IN_HELPER"] == "1"

    /// The tests' helper, built with them, in the products folder their bundle is in, or that
    /// their resources are in, as each build system puts them.
    static let helper: URL = {
        var folder = Bundle.module.bundleURL
        for _ in 0..<4 {
            folder = folder.deletingLastPathComponent()
            let helper = folder.appendingPathComponent("ArchiveKitHelper")
            if FileManager.default.isExecutableFile(atPath: helper.path) {
                return helper
            }
        }
        return folder.appendingPathComponent("ArchiveKitHelper")
    }()

    static func extract(
        _ source: URL,
        as format: ArchiveFormat,
        into destination: URL,
        onEntry: @escaping @Sendable (String) -> Void = { _ in },
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> Result<Void, ArchiveError> {
        inHelper
            ? await ExtractionProcess.extract(
                source, as: format, into: destination, helper: helper, onEntry: onEntry,
                onProgress: onProgress)
            : await Extractor.extract(
                source, as: format, into: destination, onEntry: onEntry, onProgress: onProgress)
    }
}
