import ArchiveKit
import Foundation
import HegelTesting
import Testing

/// Paths and link targets made to leave the destination. `{ROOT}`, `{OUTSIDE}`, `{CANARY}` and
/// `{DEST}` stand for the sandbox's paths, which differ in each test case.
///
/// The first unsafe entry ends an extraction, so a test case draws whether its paths may have
/// `..` at all: without them, it gets past absolute paths and refused links to the entries
/// written through symlinks after them.
struct Hostile {
    let dotdot: Bool

    var component: Gen<String> {
        .element(of: ["a", "b", "link", "link2", ".", "", "outside", "canary"] + (dotdot ? [".."] : []))
    }

    /// Enough `../` to climb from anywhere in the destination to the sandbox and past it.
    static let up: Gen<String> = Gen.int(in: 0...7).map { String(repeating: "../", count: $0) }

    var relative: Gen<String> {
        Gen.array(of: component, count: 1...4).map { $0.joined(separator: "/") }
    }

    /// The names the symlinks are often given: an entry written through an earlier symlink is
    /// the attack that matters most.
    static let link: Gen<String> = .element(of: ["link", "link2", "a/link"])
    static let underLink: Gen<String> = .element(of: ["/x", "/canary", "/sub/x", "/./x", "//x"])

    var path: Gen<String> {
        var paths: [Gen<String>] = [
            relative,
            relative.map { "/" + $0 },
            Self.link,
            zip(Self.link, Self.underLink).map { $0 + $1 },
            .element(of: ["{CANARY}", "{OUTSIDE}/new", "{OUTSIDE}", "{DEST}/a", "{ROOT}/new"]),
        ]
        if dotdot {
            paths.append(zip(Self.up, relative).map { $0 + $1 })
            paths.append(.just("{DEST}/../escaped"))
        }
        return .oneOf(paths)
    }

    /// Where a symlink can point out of the destination: link targets aren't paths an entry is
    /// written at, so they may climb whatever the policy.
    static let escapingTarget: Gen<String> = .oneOf(
        .element(of: ["{OUTSIDE}", "{CANARY}", "{ROOT}", "/"]),
        zip(up, .element(of: ["outside", "outside/canary", "", "level1"])).map { $0 + $1 }
    )

    var target: Gen<String> {
        .oneOf(path, Self.escapingTarget, .element(of: ["a", "link", "."]))
    }

    var kind: Gen<HostileKind> {
        .oneOf(
            Gen.bytes(count: 0...16).map { HostileKind.file($0) },
            .just(.directory),
            target.map { HostileKind.symlink($0) },
            (dotdot ? target : target.filter { !$0.contains("..") }).map { HostileKind.hardlink($0) }
        )
    }

    /// One entry, or a symlink out of the destination and an entry written through it.
    var step: Gen<[(String, HostileKind)]> {
        .oneOf(
            zip(path, kind).map { [$0] },
            zip(Self.link, Self.escapingTarget, Self.underLink, kind).map { link, target, under, kind in
                [(link, HostileKind.symlink(target)), (link + under, kind)]
            }
        )
    }
}

enum HostileKind: Sendable, CustomStringConvertible {
    case file([UInt8])
    case directory
    case symlink(String)
    case hardlink(String)

    var description: String {
        switch self {
            case .file(let bytes): "file \(bytes)"
            case .directory: "directory"
            case .symlink(let target): "symlink -> \(target.debugDescription)"
            case .hardlink(let target): "hardlink => \(target.debugDescription)"
        }
    }
}

extension Sandbox {
    /// `template` with the sandbox's paths in place of their placeholders.
    func resolve(_ template: String) -> String {
        template
            .replacingOccurrences(of: "{CANARY}", with: canary.path)
            .replacingOccurrences(of: "{OUTSIDE}", with: outsideFolder.path)
            .replacingOccurrences(of: "{DEST}", with: destination.path)
            .replacingOccurrences(of: "{ROOT}", with: root.path)
    }
}

@Suite(.hegel, .propertyTimeLimit)
struct ContainmentProperties {
    /// Whatever an archive's entries are named and link to, extracting it changes nothing
    /// outside the destination: no file there is made, changed, removed or linked to. When it
    /// fails, it's because an entry's path or where it's written isn't safe, not because the
    /// archive can't be read.
    @Test
    func writesNothingOutsideTheDestination() async throws {
        try await property { tc in
            let format = try #draw(.element(of: [WriteFormat.pax, .gnutar, .zip]), from: tc)
            let dotdot = try #draw(.bool(), from: tc)
            let hostile = Hostile(dotdot: dotdot)
            let drawn = try #draw(.array(of: hostile.step, count: 1...6), from: tc).flatMap { $0 }

            let sandbox = Sandbox()
            let entries = drawn.map { path, kind in
                let path = sandbox.resolve(path)
                let resolved: Entry.Kind =
                    switch kind {
                        case .file(let bytes): .file(bytes)
                        case .directory: .directory
                        case .symlink(let target): .symlink(sandbox.resolve(target))
                        case .hardlink(let target): .hardlink(sandbox.resolve(target))
                    }
                return Entry(path: path.isEmpty ? "." : path, kind: resolved)
            }
            try Self.record(entries, sandbox, tc)
            let archive = sandbox.file("hostile")
            do {
                try ArchiveWriter.write(entries, format: format, to: archive)
            } catch {
                try tc.event("the writer refused")
                try tc.assume(false)
            }
            let before = sandbox.outside()

            // Past its time limit, which fails it.
            guard let result = await extract(archive, as: format.archiveFormat(), into: sandbox.destination) else {
                return
            }

            #expect(sandbox.outside() == before)
            switch result {
                case .success:
                    try tc.event("extracted")
                case .failure(.unsafePath):
                    try tc.event("refused an unsafe path")
                case .failure(.unwritable):
                    try tc.event("refused to write")
                case .failure(.unreadable) where entries.contains(where: \.isFileNamedAsAFolder):
                    // libarchive reads a file named as a folder as one, and its data as the
                    // next header.
                    try tc.event("a file named as a folder")
                case .failure(let failure):
                    Issue.record("failed otherwise: \(failure)")
            }
        }
    }

    static func record(_ entries: [Entry], _ sandbox: Sandbox, _ tc: TestCase) throws {
        let symlinks = entries.compactMap { entry -> String? in
            if case .symlink = entry.kind { entry.path } else { nil }
        }
        for entry in entries {
            if entry.path.hasPrefix(sandbox.root.path) { try tc.event("an absolute path into the sandbox") }
            if entry.path.split(separator: "/").contains("..") { try tc.event("a path with ..") }
            if symlinks.contains(where: { entry.path.hasPrefix($0 + "/") }) {
                try tc.event("a path under a symlink")
            }
            switch entry.kind {
                case .symlink(let target) where target.contains("..") || target.hasPrefix("/"):
                    try tc.event("a symlink that may point out")
                case .hardlink(let target) where target.contains("..") || target.hasPrefix("/"):
                    try tc.event("a hard link that may point out")
                default:
                    break
            }
        }
    }
}

extension Entry {
    /// A file with data whose name ends in a slash, which tar can't hold.
    var isFileNamedAsAFolder: Bool {
        guard case .file(let bytes, _) = kind else { return false }
        return !bytes.isEmpty && path.hasSuffix("/")
    }
}
