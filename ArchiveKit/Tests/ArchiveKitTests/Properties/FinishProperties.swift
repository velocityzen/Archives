import Foundation
import HegelTesting
import Testing

@testable import ArchiveKit

/// A tree of folders as deep as Finish keeps open, and deeper: a trunk, and branches off it, each
/// a chain of its own. A folder of the trunk is named "t"; the first of branch `k`, "b`k`", and
/// the rest of it "b".
struct DeepTree: Sendable, CustomStringConvertible {
    struct Branch: Sendable {
        /// How many of the trunk's folders it's in: 0 for one in the destination.
        let at: Int
        let length: Int
    }

    let trunk: Int
    let branches: [Branch]

    /// Depths around the most folders Finish keeps open, ``Finish/openFolders``, and twice it,
    /// or any up to 300.
    static let depth: Gen<Int> = .oneOf(
        .element(of: [
            1, 2, Finish.openFolders - 1, Finish.openFolders, Finish.openFolders + 1, Finish.openFolders + 2,
            2 * Finish.openFolders, 2 * Finish.openFolders + 1, 300,
        ]),
        .int(in: 1...300)
    )

    static let any: Gen<DeepTree> = zip(
        depth,
        Gen.array(of: zip(Gen.int(in: 0...300), depth), count: 0...4)
    )
    .map { trunk, branches in
        DeepTree(trunk: trunk, branches: branches.map { Branch(at: min($0, trunk), length: $1) })
    }

    /// Each folder's path, the trunk's first, from the top down, then each branch's.
    var folders: [String] {
        var paths: [String] = []
        var path = ""
        for _ in 0..<trunk {
            path += path.isEmpty ? "t" : "/t"
            paths.append(path)
        }
        for (index, branch) in branches.enumerated() {
            var path = Array(repeating: "t", count: branch.at).joined(separator: "/")
            for level in 0..<branch.length {
                let name = level == 0 ? "b\(index)" : "b"
                path += path.isEmpty ? name : "/" + name
                paths.append(path)
            }
        }
        return paths
    }

    var description: String {
        "trunk \(trunk), branches \(branches.map { "\($0.length) at \($0.at)" })"
    }
}

@Suite(.hegel, .propertyTimeLimit)
struct FinishProperties {
    /// Modes a folder's entry may give it: read-only, owner-only, open to all, and ones its
    /// owner can't read, write or enter, which Finish opens while it finishes the folder.
    static let folderMode: Gen<Int> = .element(of: [
        0o755, 0o700, 0o555, 0o500, 0o750, 0o511, 0o777, 0o000, 0o100, 0o300, 0o311, 0o600, 0o644,
    ])

    /// A tree of folders nested deeper than Finish keeps open, branching off at any depth, each
    /// with an entry of its own, before what's in it or after: every folder gets its entry's
    /// mode and time, and, when the archive is quarantined, everything and the destination get
    /// its quarantine. Finish closes the shallowest folders it holds past its limit and opens
    /// them again on its way back up, then goes down another branch.
    ///
    /// An archive hundreds of folders deep takes up to a few seconds to write and extract, so
    /// the property runs fewer cases than the others, unless HEGEL_TEST_CASES gives more.
    @Test(.hegel(testCases: 20))
    func finishesEveryFolderHoweverDeep() async throws {
        try await property { tc in
            let policy = try #draw(Policies.archive, from: tc)
            let (format, filter) = policy
            let tree = try #draw(DeepTree.any, from: tc)
            let order = try #draw(.element(of: ["top down", "bottom up", "drawn"]), from: tc)
            let quarantined = try #draw(.bool(), from: tc)
            let folders = tree.folders
            let modes = try #draw(.array(of: Self.folderMode, count: folders.count...folders.count), from: tc)
            let times = try #draw(.array(of: Times.any, count: folders.count...folders.count), from: tc)
            let leaves = try #draw(.array(of: .bool(), count: folders.count...folders.count), from: tc)

            var entries = folders.indices.map { index in
                Entry(path: folders[index], kind: .directory, modified: times[index], permissions: modes[index])
            }
            switch order {
                case "bottom up": entries.reverse()
                case "drawn":
                    let keys = try #draw(
                        .array(of: Gen<UInt8>.integer(), count: entries.count...entries.count), from: tc)
                    entries = zip(keys, entries).sorted { $0.0 < $1.0 }.map(\.1)
                default: break
            }
            // A file at the bottom of a chain, or in any folder the draw puts one in.
            let files = folders.indices.filter { leaves[$0] }.map { folders[$0] + "/f" }
            entries += files.map { Entry(path: $0, kind: .file(Array($0.utf8.suffix(8)))) }
            let deepest = folders.map { $0.utf8.split(separator: UInt8(ascii: "/")).count }.max() ?? 0
            if deepest > Finish.openFolders { try tc.event("deeper than Finish keeps open") }
            if modes.contains(where: { $0 & 0o500 != 0o500 }) { try tc.event("a folder its owner can't read or enter") }
            if tree.branches.contains(where: { $0.at > Finish.openFolders }) {
                try tc.event("a branch off a folder Finish closed")
            }
            if tree.branches.contains(where: { $0.at + $0.length > Finish.openFolders }) {
                try tc.event("a branch deeper than Finish keeps open")
            }

            let sandbox = Sandbox()
            let archive = sandbox.file("deep")
            try ArchiveWriter.write(entries, format: format, filter: filter, to: archive)
            if quarantined {
                Disk.setQuarantine(QuarantineTests.value, on: archive)
            }

            guard let result = await extract(archive, as: format.archiveFormat(filter), into: sandbox.destination)
            else {
                return
            }

            #expect(result.failure == nil)
            let umask = Disk.umask()
            let attributes = Disk.attributes(openingUnder: sandbox.destination)
            #expect(Set(attributes.keys) == Set(folders + files))
            let wrongModes = folders.indices.filter { attributes[folders[$0]]?.mode != modes[$0] & ~umask }
            #expect(
                wrongModes.isEmpty,
                "\(wrongModes.map { "\(folders[$0]): \(attributes[folders[$0]].map(\.description) ?? "")" })")
            let wrongTimes = folders.indices.filter { index in
                times[index].map { attributes[folders[index]]?.modified != $0 } ?? false
            }
            #expect(
                wrongTimes.isEmpty,
                "\(wrongTimes.map { "\(folders[$0]): \(attributes[folders[$0]].map(\.description) ?? "")" })")
            let wrongQuarantine = attributes.filter { ($0.value.quarantine != nil) != quarantined }.keys
            #expect(wrongQuarantine.isEmpty, "\(wrongQuarantine.sorted())")
            #expect((Disk.quarantine(sandbox.destination) != nil) == quarantined)
        }
    }

    /// How many items a folder holds before the archive is extracted into it: none, around
    /// what Finish reads of a listing past the names it looks for, 512, or
    /// any up to 1,100.
    static let kept: Gen<Int> = .oneOf(
        .element(of: [0, 1, 2, 511, 512, 513, 600, 1_100]),
        .int(in: 0...1_100)
    )

    /// Modes an item already there may have: ones its owner can read, and ones it can't.
    static let keptMode: Gen<Int> = .element(of: [0o640, 0o604, 0o644, 0o755, 0o777, 0o400, 0o200, 0o000, 0o111])

    /// Times an item already there may have: from before 1970, at it and any up to 2037.
    static let keptTime: Gen<Int> = .oneOf(
        .element(of: [-86_400, -1, 0, 1, 1_000_000_000, 2_145_916_799]),
        .int(in: 0...2_145_916_799)
    )

    /// Modes the folder the archive shares may have: ones its owner can write and enter, as
    /// the extraction has to, and ones it can't.
    static let sharedMode: Gen<Int> = .element(of: [
        0o755, 0o700, 0o750, 0o777, 0o300, 0o711, 0o555, 0o500, 0o600, 0o644, 0o200, 0o000,
    ])

    /// A name that's never one of the items already there, however the file system compares
    /// names: they're all "kept-" and a number, and "shared".
    static let name: Gen<String> = Names.any.filter {
        !$0.lowercased().hasPrefix("kept") && $0.lowercased() != "shared"
            && !$0.decomposedStringWithCanonicalMapping.lowercased().hasPrefix("kept")
    }

    /// An archive extracted into a folder that already holds items, hundreds of them or none,
    /// of any mode and time, and a folder of them the archive also writes into, changes none of
    /// them: each keeps its contents, mode and time, and gets no quarantine. What's extracted
    /// gets the archive's quarantine, and so do the folder it shares and the destination. The
    /// shared folder keeps its mode, even one its owner can't write or enter, which fails the
    /// extraction, and which Finish changes while it quarantines the folder.
    ///
    /// Making a thousand items before each extraction takes most of a second, so the property
    /// runs fewer cases than the others, unless HEGEL_TEST_CASES gives more.
    @Test(.hegel(testCases: 50))
    func leavesWhatItDidNotExtract() async throws {
        try await property { tc in
            let policy = try #draw(Policies.archive, from: tc)
            let (format, filter) = policy
            let keptHere = try #draw(Self.kept, from: tc)
            let keptShared = try #draw(Self.kept, from: tc)
            let sharedMode = try #draw(Self.sharedMode, from: tc)
            // A few of each, given to the items in turn.
            let keptModes = try #draw(.array(of: Self.keptMode, count: 1...3), from: tc)
            let keptTimes = try #draw(.array(of: Self.keptTime, count: 1...3), from: tc)
            let here = try #draw(.array(of: DrawnEntry.any(names: Self.name, depth: 1...2), count: 0...16), from: tc)
            let shared = try #draw(.array(of: DrawnEntry.any(names: Self.name, depth: 1...2), count: 0...16), from: tc)
            let drawn =
                here
                + shared.map {
                    DrawnEntry(
                        components: ["shared"] + $0.components, kind: $0.kind, modified: $0.modified,
                        permissions: $0.permissions)
                }
            let tree = Tree(drawn, for: format)
            // By bytes: a name that starts with a combining mark makes one Character with the "/".
            let writesShared = tree.entries.contains { $0.path.utf8.starts(with: "shared/".utf8) }
            // A listing reads 512 items past four for each name Finish looks for in a folder.
            if keptHere > 512 + 4 * tree.entries.count { try tc.event("more kept than a listing reads") }
            if writesShared { try tc.event("written into the folder it shares") }
            // Its owner can't make anything in the folder it shares, as the extraction tries to.
            let refused = writesShared && sharedMode & 0o300 != 0o300
            if refused { try tc.event("written into a folder its owner can't write") }
            if writesShared && !refused && sharedMode & 0o400 == 0 {
                try tc.event("written into a folder its owner can't read")
            }
            if keptHere + keptShared > 0 && keptModes.contains(where: { $0 & 0o400 == 0 }) {
                try tc.event("an item already there its owner can't read")
            }

            let sandbox = Sandbox()
            let destination = sandbox.destination
            var kept = Set<Item>()
            var made = 0
            func keep(_ path: String) throws {
                let contents = Array(path.utf8)
                let url = destination.appendingPathComponent(path)
                let mode = keptModes[made % keptModes.count]
                let time = keptTimes[made % keptTimes.count]
                made += 1
                try #require(FileManager.default.createFile(atPath: url.path, contents: Data(contents)))
                try FileManager.default.setAttributes(
                    [.posixPermissions: mode, .modificationDate: Date(timeIntervalSince1970: Double(time))],
                    ofItemAtPath: url.path)
                kept.insert(Item(path: path, kind: .file(contents: contents, executable: mode & 0o100 != 0)))
            }
            for index in 0..<keptHere {
                try keep("kept-\(index)")
            }
            let sharedFolder = destination.appendingPathComponent("shared")
            try FileManager.default.createDirectory(at: sharedFolder, withIntermediateDirectories: false)
            for index in 0..<keptShared {
                try keep("shared/kept-\(index)")
            }
            // Read while the shared folder is open: its owner may not be able to enter it after.
            let before = Disk.attributes(under: destination)
            try FileManager.default.setAttributes([.posixPermissions: sharedMode], ofItemAtPath: sharedFolder.path)
            kept.insert(Item(path: "shared", kind: .directory))

            let archive = sandbox.file("archive")
            try ArchiveWriter.write(tree.entries, format: format, filter: filter, to: archive)
            Disk.setQuarantine(QuarantineTests.value, on: archive)

            guard let result = await extract(archive, as: format.archiveFormat(filter), into: destination) else {
                return
            }

            // Read before the items: the walk lets the owner read every item it reads.
            let after = Disk.attributes(openingUnder: destination)
            let items = Disk.items(under: destination)
            if refused {
                #expect(result.failure?.kind == "unwritable", "\(result)")
                #expect(items.isSubset(of: tree.expected.union(kept)))
            } else {
                #expect(result.failure == nil)
                #expect(items == tree.expected.union(kept))
            }
            for (path, attributes) in before where path != "shared" {
                #expect(after[path] == attributes, "\(path)")
            }
            #expect(after["shared"]?.mode == sharedMode)
            #expect((after["shared"]?.quarantine != nil) == writesShared)
            let keptPaths = Set(kept.map(\.path))
            for item in items where !keptPaths.contains(item.path) {
                #expect(after[item.path]?.quarantine != nil, "\(item.path)")
            }
            #expect(Disk.quarantine(destination) != nil)
        }
    }

    /// Spellings of one name that a file system that ignores case and normalization, as a
    /// Mac's does unless it's formatted otherwise, takes as one name: an archive made where
    /// names are told apart by case can hold several of them.
    static let spellings: [[String]] = [
        ["docs", "Docs", "DOCS", "dOcS"],
        ["café", "cafe\u{301}", "CAFÉ", "CAFE\u{301}", "Café"],
        ["kelvin", "Kelvin", "\u{212A}elvin"],
        ["σοφία", "ΣΟΦΊΑ", "σοφι\u{301}α", "ςοφία"],
    ]

    /// An entry for a folder named one of `outer`, or, `nested` or not, one of `inner` in it:
    /// the folder, with any mode and time, or a file in it, or in a folder in it. A folder in it
    /// is one Finish quarantines only under the spelling that holds it: libarchive quarantines
    /// files.
    static func spelled(_ outer: [String], _ inner: [String], nested: Bool) -> Gen<Entry> {
        let inside = zip(Gen.element(of: outer), Gen.element(of: inner)).map { $0 + "/" + $1 }
        let folder = nested ? inside : Gen<String>.oneOf(.element(of: outer), inside)
        return .oneOf(
            zip(folder, folderMode, Times.any).map {
                Entry(path: $0, kind: .directory, modified: $2, permissions: $1)
            },
            zip(folder, Gen.element(of: ["f", "sub/g", "dir/h"])).map {
                Entry(path: $0 + "/" + $1, kind: .file(Array($1.utf8)))
            }
        )
    }

    /// `strings` without repeats, in their order.
    static func distinct(_ strings: [String]) -> [String] {
        var seen = Set<String>()
        return strings.filter { seen.insert($0).inserted }
    }

    /// Entries of one folder under several spellings that the file system takes as one name
    /// extract as entries of one folder spelled one way do, and so do entries of a folder in
    /// it, spelled several ways under the folder's spellings: the extraction succeeds, each
    /// folder gets its last entry's mode and time, and, when the archive is quarantined, everything,
    /// the folders too, gets the quarantine. Finish merges the spellings of a folder, found by
    /// device and inode, when the listing doesn't hold each name byte for byte.
    @Test
    func finishesAFolderHoweverItsNameIsSpelled() async throws {
        try await property { tc in
            let policy = try #draw(Policies.archive, from: tc)
            let (format, filter) = policy
            // A few of each family's spellings, so a case often repeats one.
            let outerFamily = try #draw(.element(of: Self.spellings), from: tc)
            let innerFamily = try #draw(.element(of: Self.spellings), from: tc)
            let outerDrawn = try #draw(.array(of: .element(of: outerFamily), count: 1...4), from: tc)
            let innerDrawn = try #draw(.array(of: .element(of: innerFamily), count: 1...4), from: tc)
            let (outer, inner) = (Self.distinct(outerDrawn), Self.distinct(innerDrawn))
            let nested = try #draw(.bool(), from: tc)
            let entries = try #draw(.array(of: Self.spelled(outer, inner, nested: nested), count: 1...12), from: tc)
            let quarantined = try #draw(.bool(), from: tc)
            let folderEntries = entries.filter { $0.kind == .directory }
            if folderEntries.contains(where: { ($0.permissions ?? 0o755) & 0o500 != 0o500 }) {
                try tc.event("a folder its owner can't read or enter")
            }
            if Set(folderEntries.map { Array($0.path.utf8) }).count > 1 {
                try tc.event("folder entries spelled more than one way")
                if Set(folderEntries.map(\.permissions)).count > 1 {
                    try tc.event("folder entries spelled more than one way, with different modes")
                }
            }
            // Entries of a folder in the outer one, under more than one spelling of the outer.
            let inside = folderEntries.filter { $0.path.contains("/") }
            if Set(inside.map { Array($0.path.prefix { $0 != "/" }.utf8) }).count > 1 {
                try tc.event("folder entries in a folder spelled more than one way")
            }
            // A folder in the outer one, spelled one way, holding a folder of its own under each
            // of two spellings of the outer: Finish quarantines both only once it merges them.
            let deep = entries.map { $0.path.split(separator: "/").map { Array($0.utf8) } }.filter { $0.count == 4 }
            let split = Dictionary(grouping: deep) { $0[1] }.values.contains { paths in
                Set(paths.map(\.[0])).count > 1 && Set(paths.map(\.[2])).count > 1
            }
            if quarantined && split {
                try tc.event("a quarantined folder under two spellings, holding a folder of its own under each")
            }

            let sandbox = Sandbox()
            let destination = sandbox.destination
            let archive = sandbox.file("spelled")
            try ArchiveWriter.write(entries, format: format, filter: filter, to: archive)
            if quarantined {
                Disk.setQuarantine(QuarantineTests.value, on: archive)
            }

            let result = await TestExtractor.extract(archive, as: format.archiveFormat(filter), into: destination)

            #expect(result.failure == nil)
            // Read before the identities: the walk lets the owner enter every folder it reads.
            let attributes = Disk.attributes(openingUnder: destination)
            var byIdentity: [[UInt64]: Disk.Attributes] = [:]
            var unidentified: [String] = []
            for (path, item) in attributes {
                if let identity = Disk.identity(of: path, under: destination) {
                    byIdentity[identity] = item
                } else {
                    unidentified.append(path)
                }
            }
            // Each folder's last entry, as libarchive reads them, by the folder its spelling
            // names on disk.
            var last: [[UInt64]: ReadEntry] = [:]
            for entry in ArchiveWriter.entries(of: archive) where entry.isFolder {
                if let identity = Disk.identity(of: entry.path, under: destination) {
                    last[identity] = entry
                } else {
                    unidentified.append(entry.path)
                }
            }
            #expect(unidentified.isEmpty, "Paths not found by device and inode: \(unidentified.sorted())")
            if last.values.contains(where: { $0.modified != nil }) {
                try tc.event("a folder whose last entry has a time")
            }
            let umask = Disk.umask()
            let wrongModes = last.compactMap { identity, entry -> String? in
                let expected = entry.mode & ~umask
                let found = byIdentity[identity]?.mode
                guard found != expected else {
                    return nil
                }
                let octal = { (mode: Int) in String(mode, radix: 8) }
                return "\(entry.path): \(octal(expected)) expected, \(found.map(octal) ?? "nothing") found"
            }
            #expect(wrongModes.isEmpty, "With the umask \(String(umask, radix: 8)): \(wrongModes.sorted())")
            let wrongTimes = last.filter { identity, entry in
                entry.modified.map { byIdentity[identity]?.modified != $0 } ?? false
            }
            #expect(wrongTimes.values.map { "\($0.path) @\($0.modified ?? 0)" }.isEmpty)
            if quarantined {
                let unquarantined = attributes.filter { $0.value.quarantine == nil }.keys
                #expect(unquarantined.sorted().isEmpty)
                #expect(Disk.quarantine(destination) != nil)
            }
        }
    }
}
