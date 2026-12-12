import ArchiveKit
import HegelTesting
import Testing

@Suite(.hegel)
struct EntryPathProperties {
    static let separators = ["/", "//", "/./", "/.//"]
    static let prefixes = ["", "/", "./", "//", "/./", "././"]
    static let suffixes = ["", "/", "/.", "/./"]

    /// Draws a path of `names`, with drawn separators, a leading and a trailing part.
    static func path(of names: [String], _ tc: TestCase) throws -> String {
        var path = try tc.draw(.element(of: prefixes), named: "prefix")
        for (index, name) in names.enumerated() {
            if index > 0 {
                path += try tc.draw(.element(of: separators), named: "separator\(index)")
            }
            path += name
        }
        path += try tc.draw(.element(of: suffixes), named: "suffix")
        tc.note("path: \(path.debugDescription)")
        return path
    }

    /// A path of names, with any mix of repeated slashes, `.` and a leading slash around them,
    /// is relative as its names joined by one slash, and is the destination itself without any.
    @Test
    func keepsOnlyTheNames() throws {
        try property { tc in
            let names = try #draw(.array(of: Names.any, count: 0...4), from: tc)
            let path = try Self.path(of: names, tc)

            let expected = names.isEmpty ? nil : names.joined(separator: "/")
            #expect(EntryPath.relative(path) == .success(expected))
        }
    }

    /// A `..` anywhere in a path fails it, whatever's around it.
    @Test
    func refusesDotDotAnywhere() throws {
        try property { tc in
            var names = try #draw(.array(of: Names.any, count: 0...4), from: tc)
            let position = try #draw(.int(in: 0...names.count), from: tc)
            names.insert("..", at: position)
            let path = try Self.path(of: names, tc)

            #expect(EntryPath.relative(path) == .failure(.unsafePath(path)))
        }
    }

    /// Any string of slashes, dots, letters and combining marks is split at each slash, even
    /// one a combining mark makes a single Character with: what's relative has no empty, `.` or
    /// `..` component, is its own relative path, and keeps the path's other components in order.
    @Test
    func splitsAtEverySlash() throws {
        try property { tc in
            let path = try #draw(.string(of: .characters("/.a\u{301}é"), count: 0...16), from: tc)
            let components = path.unicodeScalars.split(separator: "/").map { String($0) }
            let kept = components.filter { $0.unicodeScalars.elementsEqual(".".unicodeScalars) == false }

            switch EntryPath.relative(path) {
                case .failure(let failure):
                    try tc.event("refused")
                    #expect(failure == .unsafePath(path))
                    #expect(kept.contains { $0.unicodeScalars.elementsEqual("..".unicodeScalars) })
                case .success(nil):
                    try tc.event("the destination")
                    #expect(kept.isEmpty)
                case .success(let relative?):
                    try tc.event("relative")
                    let parts = relative.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false)
                        .map { String($0) }
                    #expect(
                        parts.map(\.unicodeScalars).elementsEqual(kept.map(\.unicodeScalars)) { $0.elementsEqual($1) })
                    #expect(EntryPath.relative(relative) == .success(relative))
            }
        }
    }
}

@Suite(.hegel)
struct ArchiveFormatProperties {
    static let bases: Gen<String> = .oneOf(
        Names.any,
        .element(of: ["", "x.tar", "x.TAR", ".tar", "tar", "x.tar.", "x.ta", "archive.Tar"])
    )

    /// An extension of `format`, each letter in either case.
    static func fileExtension(of format: ArchiveFormat, _ tc: TestCase) throws -> String {
        let fileExtension = try tc.draw(.element(of: format.fileExtensions), named: "fileExtension")
        let upper = try tc.draw(
            .array(of: .bool(), count: fileExtension.count...fileExtension.count), named: "upper")
        return String(zip(fileExtension, upper).map { $1 ? Character($0.uppercased()) : $0 })
    }

    /// A name ending in a dot and one of a format's extensions, in any case, is that format's,
    /// unless it ends in a longer extension of another: x.tar.gz is a gzipped tar, not a
    /// gzipped file.
    @Test
    func findsTheFormatByItsLongestExtension() throws {
        try property { tc in
            let base = try #draw(Self.bases, from: tc)
            let format = try #draw(.element(of: ArchiveFormat.all), from: tc)
            let fileExtension = try Self.fileExtension(of: format, tc)

            let isTar = base.lowercased().hasSuffix(".tar")
            let expected: ArchiveFormat =
                switch (fileExtension.lowercased(), isTar) {
                    case ("gz", true): .tarGz
                    case ("bz2", true): .tarBz2
                    default: format
                }
            #expect(ArchiveFormat.format(forFilename: base + "." + fileExtension) == expected)
        }
    }

    /// A name that doesn't end in a dot and a format's extension has no format: .xz alone,
    /// .zst and .lz4 aren't extracted. (A base ending in .tar would make .xz a tar.xz.)
    @Test
    func findsNoFormatForOtherNames() throws {
        try property { tc in
            let base = try #draw(Self.bases.filter { !$0.lowercased().hasSuffix(".tar") }, from: tc)
            let other = try #draw(
                .element(of: ["txt", "tar.zst", "zst", "lz4", "", "gz.txt", "rar5", "zipx", "7zz", "xz", "tar.", "z"]),
                from: tc)

            #expect(ArchiveFormat.format(forFilename: base + "." + other) == nil)
        }
    }

    /// A compressed file is extracted as its name without the extension, unless that leaves
    /// nothing, `.` or `..`, and a name without the extension stays as it is.
    @Test
    func namesTheOutputWithoutTheExtension() throws {
        try property { tc in
            let base = try #draw(.oneOf(Self.bases, .element(of: [".", ".."])), from: tc)
            let format = try #draw(.element(of: [ArchiveFormat.gzip, .bzip2]), from: tc)
            let fileExtension = try Self.fileExtension(of: format, tc)
            let name = base + "." + fileExtension

            let expected = ["", ".", ".."].contains(base) ? name : base
            #expect(format.outputName(forFilename: name) == expected)
            #expect(format.outputName(forFilename: base + ".txt") == base + ".txt")
        }
    }
}
