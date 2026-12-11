import Darwin
import Foundation

/// A folder of the test's own, removed with it. The destination is five folders down, and a
/// canary file sits outside it, so a path that climbs out of the destination by up to five `..`
/// still lands in the sandbox, where `outside()` sees it. The root is a real path, without
/// /var's symlink to /private/var.
final class Sandbox: @unchecked Sendable {
    let root: URL
    let destination: URL
    let outsideFolder: URL
    let canary: URL

    static let depth = 5

    init() {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveKitTests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: String(cString: realpath(temporary.path, nil)!))

        destination = (1..<Self.depth)
            .reduce(root) { url, level in url.appendingPathComponent("level\(level)") }
            .appendingPathComponent("destination")
        try! FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        outsideFolder = root.appendingPathComponent("outside")
        try! FileManager.default.createDirectory(at: outsideFolder, withIntermediateDirectories: true)
        canary = outsideFolder.appendingPathComponent("canary")
        FileManager.default.createFile(atPath: canary.path, contents: Data("canary".utf8))
    }

    deinit {
        Disk.makeWritable(root)
        try? FileManager.default.removeItem(at: root)
    }

    /// A file in the sandbox, outside the destination, for an archive.
    func file(_ name: String) -> URL {
        root.appendingPathComponent(name)
    }

    /// Everything in the sandbox outside the destination, and the canary's link count, which a
    /// hard link to it would raise.
    func outside() -> Outside {
        let relative = destination.path.dropFirst(root.path.count + 1)
        return Outside(
            items: Disk.items(under: root, skipping: [String(relative)]),
            canaryLinks: Disk.linkCount(canary)
        )
    }

    struct Outside: Equatable, CustomStringConvertible {
        let items: Set<Item>
        let canaryLinks: Int

        var description: String {
            "canary links: \(canaryLinks)\n" + items.map(\.description).sorted().joined(separator: "\n")
        }
    }
}
