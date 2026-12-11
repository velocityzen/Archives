import ArchiveKit
import Foundation
import Synchronization
import Testing

/// Runs a tool macOS has, such as ditto or tar, and returns its exit status.
@discardableResult
func shell(
    _ path: String,
    _ arguments: [String],
    environment: [String: String] = [:]
) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
}

/// Runs a tool macOS has, and fails the test unless it succeeds.
func make(
    _ path: String,
    _ arguments: [String],
    environment: [String: String] = [:],
    sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let status = try shell(path, arguments, environment: environment)
    try #require(status == 0, "\(path) \(arguments) exited \(status)", sourceLocation: sourceLocation)
}

/// The test fixtures: libarchive's own, from its 3.7.4 test suite.
enum Fixtures {
    static let folder = Bundle.module.resourceURL!.appendingPathComponent("Fixtures")

    static func url(_ name: String) -> URL {
        folder.appendingPathComponent(name)
    }

    /// A RAR 5 macOS's tar never finishes: it skips each of the entries with no name libarchive
    /// reads from it, and there's always another. ArchiveKit fails it at the second.
    static let hanging = "test_read_format_rar5_bad_window_sz_in_mltarc_file.rar"

    /// Every fixture but the one tar never finishes.
    static var names: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix("test_read_format_") && $0 != hanging }
            .sorted()
    }
}

/// Extracts, or gives up after `limit` and returns `nil`, without waiting for an extraction that
/// doesn't end: libarchive can loop inside one call, where cancelling can't reach it.
func extract(
    _ source: URL,
    as format: ArchiveFormat,
    into destination: URL,
    within limit: Duration
) async -> Result<Void, ArchiveError>? {
    await withCheckedContinuation { continuation in
        let first = FirstResult(continuation)
        Task.detached {
            first.resume(await TestExtractor.extract(source, as: format, into: destination))
        }
        Task.detached {
            try? await Task.sleep(for: limit)
            first.resume(nil)
        }
    }
}

/// Resumes its continuation with the first result it's given, and ignores the rest.
private final class FirstResult: Sendable {
    private let continuation: Mutex<CheckedContinuation<Result<Void, ArchiveError>?, Never>?>

    init(_ continuation: CheckedContinuation<Result<Void, ArchiveError>?, Never>) {
        self.continuation = Mutex(continuation)
    }

    func resume(_ result: Result<Void, ArchiveError>?) {
        continuation.withLock { continuation in
            continuation?.resume(returning: result)
            continuation = nil
        }
    }
}

extension Result {
    /// The failure, or `nil` on success: a `Result<Void, _>` isn't Equatable.
    var failure: Failure? {
        if case .failure(let failure) = self { failure } else { nil }
    }
}
