import Foundation
import Testing

@testable import Archives

/// CLIExtractor with tools every Mac has, both ways it runs one: into a
/// folder (tar), and into a file through the tool's stdout (gunzip).
@MainActor
final class CLIExtractorTests {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CLIExtractorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    @Test func extractsIntoAFolder() async throws {
        let source = try makeFile("hello.txt", text: "hello")
        let archive = directory.appendingPathComponent("hello.tar.gz")
        try shell("/usr/bin/tar", ["-czf", archive.path, "-C", directory.path, "hello.txt"])
        try FileManager.default.removeItem(at: source)
        let destination = try makeFolder("out")

        try await extractor(.tarGz, at: "/usr/bin/tar").extract(from: archive, to: destination).get()

        let extracted = destination.appendingPathComponent("hello.txt")
        #expect(try String(contentsOf: extracted, encoding: .utf8) == "hello")
    }

    @Test func extractsThroughStdout() async throws {
        try makeFile("hello.txt", text: "hello")
        try shell("/usr/bin/gzip", [directory.appendingPathComponent("hello.txt").path])
        let archive = directory.appendingPathComponent("hello.txt.gz")
        let destination = try makeFolder("out")

        try await extractor(.gzip, at: "/usr/bin/gunzip").extract(from: archive, to: destination).get()

        let extracted = destination.appendingPathComponent("hello.txt")
        #expect(try String(contentsOf: extracted, encoding: .utf8) == "hello")
    }

    @Test func reportsTheToolsExitCodeAndError() async throws {
        let archive = try makeFile("broken.tar.gz", text: "not an archive")
        let destination = try makeFolder("out")

        let result = await extractor(.tarGz, at: "/usr/bin/tar").extract(from: archive, to: destination)

        guard case .failure(.processError(let exitCode, let message)) = result else {
            Issue.record("Expected the tool's error, got \(result)")
            return
        }
        #expect(exitCode != 0)
        #expect(message?.isEmpty == false)
    }

    @Test func removesTheOutputWhenTheToolFails() async throws {
        let archive = try makeFile("broken.txt.gz", text: "not gzip")
        let destination = try makeFolder("out")

        let result = await extractor(.gzip, at: "/usr/bin/gunzip").extract(from: archive, to: destination)

        guard case .failure(.processError(let exitCode, _)) = result else {
            Issue.record("Expected the tool's error, got \(result)")
            return
        }
        #expect(exitCode != 0)
        #expect(!fileExists(at: destination.appendingPathComponent("broken.txt")))
    }

    @Test func namesAToolThatIsntInstalled() async throws {
        let archive = try makeFile("hello.7z", text: "")
        let destination = try makeFolder("out")

        let result = await CLIExtractor(tool: .sevenZip).extract(from: archive, to: destination)

        guard case .failure(.processError(let exitCode, let message)) = result else {
            Issue.record("Expected the tool to be missing, got \(result)")
            return
        }
        #expect(exitCode == -1)
        #expect(message?.contains("brew install 7-zip") == true)
    }

    private func extractor(_ tool: CLITool, at path: String) -> CLIExtractor {
        var tool = tool
        tool.detectedPath = path
        return CLIExtractor(tool: tool)
    }

    @discardableResult
    private func makeFile(_ name: String, text: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeFolder(_ name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func shell(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(path) \(arguments) failed")
    }
}
