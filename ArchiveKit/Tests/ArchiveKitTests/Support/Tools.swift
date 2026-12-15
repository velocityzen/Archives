@testable import ArchiveKit
import Foundation
import Synchronization
import Testing

/// Runs a tool macOS has, such as ditto or tar, and returns its exit status. It's spawned with
/// the process's umask, not the 0 that an extraction in another test sets for a moment.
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
    try LibArchive.holdingTheUmask { () throws -> Void in try process.run() }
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

/// Extracts, or returns `nil` once the test is cancelled, as one past its time limit is, without
/// waiting for an extraction that doesn't end: libarchive can loop inside one call, where
/// cancelling can't reach it. Swift Testing ends a test past its time limit only once the test
/// returns, so a test waiting for that extraction would never end, nor would the run.
func extract(
    _ source: URL,
    as format: ArchiveFormat,
    into destination: URL,
    onEntry: @escaping @Sendable (String) -> Void = { _ in }
) async -> Result<Void, ArchiveError>? {
    guard !Task.isCancelled else {
        return nil
    }
    let first = FirstResult()
    let extraction = Task.detached {
        first.resume(await TestExtractor.extract(source, as: format, into: destination, onEntry: onEntry))
    }
    return await withTaskCancellationHandler {
        await first.value()
    } onCancel: {
        extraction.cancel()
        first.resume(nil)
    }
}

/// The first result it's given, for the task that waits for it, whether it's given before that
/// task waits or after.
private final class FirstResult: Sendable {
    private typealias Given = Result<Void, ArchiveError>?

    private let state = Mutex<(given: Given?, waiting: CheckedContinuation<Given, Never>?)>((nil, nil))

    func resume(_ result: Result<Void, ArchiveError>?) {
        let waiting: CheckedContinuation<Given, Never>? = state.withLock { state in
            guard case .none = state.given else {
                return nil
            }
            state.given = .some(result)
            defer { state.waiting = nil }
            return state.waiting
        }
        waiting?.resume(returning: result)
    }

    func value() async -> Result<Void, ArchiveError>? {
        await withCheckedContinuation { continuation in
            let given: Given? = state.withLock { state in
                if case .none = state.given {
                    state.waiting = continuation
                }
                return state.given
            }
            if case .some(let result) = given {
                continuation.resume(returning: result)
            }
        }
    }
}

extension Trait where Self == TimeLimitTrait {
    /// A property's time limit, which fails only one that would otherwise wait for good: 3
    /// seconds a case, and at least 5 minutes, for the cases the run gives it, 100 unless
    /// `HEGEL_TEST_CASES` or `HEGEL_TEST_CASES_SCALE` give more. Under load, a property that
    /// extracts takes about 0.15 seconds a case.
    static var propertyTimeLimit: Self {
        let environment = ProcessInfo.processInfo.environment
        let cases =
            (environment["HEGEL_TEST_CASES"].flatMap { Int($0) } ?? 100)
            * (environment["HEGEL_TEST_CASES_SCALE"].flatMap { Int($0) } ?? 1)
        return .timeLimit(.minutes(max(5, cases * 3 / 60)))
    }
}

extension Result {
    /// The failure, or `nil` on success: a `Result<Void, _>` isn't Equatable.
    var failure: Failure? {
        if case .failure(let failure) = self { failure } else { nil }
    }
}
