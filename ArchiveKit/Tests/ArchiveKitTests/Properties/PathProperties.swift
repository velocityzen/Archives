import HegelTesting
import Testing

@testable import ArchiveKit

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

    /// Bytes a path is made of, as libarchive gives a name: slashes and dots, ASCII, the
    /// pieces of names that aren't ASCII, which split apart aren't UTF-8, and bytes that never
    /// are, such as 0xFF and a lone continuation. Never a NUL, which ends a C string.
    static let pathByte: Gen<UInt8> = .oneOf(
        .element(of: Array("/.a".utf8) + [0xC3, 0xA9, 0xCC, 0x81, 0xE6, 0x97, 0xA5, 0xF0, 0x9F, 0x99, 0x82]),
        .element(of: [0x80, 0xBF, 0xC0, 0xC1, 0xED, 0xF5, 0xFF]),
        .integer(in: 1...255)
    )

    /// A path's bytes, as libarchive gives them, have the relative path the string they
    /// decode to has, UTF-8 or not: they're split at each "/" byte, and what isn't UTF-8 is
    /// repaired as decoding repairs it, in the path and in the failure's message alike.
    @Test
    func readsBytesAsTheStringTheyDecodeTo() throws {
        try property { tc in
            let bytes = try #draw(.array(of: Self.pathByte, count: 0...24), from: tc)
            let string = String(decoding: bytes, as: UTF8.self)
            if Array(string.utf8) != bytes {
                try tc.event("not UTF-8")
            }

            let relative = bytes.withUnsafeBufferPointer { EntryPath.relative($0) }

            #expect(relative == EntryPath.relative(string))
        }
    }

    /// A component of a path: empty, dots, names that begin or end with a dot, or any bytes a
    /// path can hold.
    static let component: Gen<String> = .oneOf(
        .element(of: ["", ".", "..", "...", ".a", "a.", "a", "é"]),
        Gen.array(of: pathByte, count: 0...6).map { String(decoding: $0, as: UTF8.self) }
    )

    /// A path is one EntryPath makes, as isRelative tells without making a string, exactly when
    /// EntryPath leaves it as it is.
    @Test
    func tellsAPathEntryPathLeavesAsItIs() throws {
        try property { tc in
            let components = try #draw(.array(of: Self.component, count: 0...5), from: tc)
            let path = components.joined(separator: "/")

            let leaves = EntryPath.relative(path) == .success(path)
            try tc.event(leaves ? "left as it is" : "changed or refused")
            #expect(EntryPath.isRelative(path) == leaves)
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

    /// A piece of a file's name: a dot; a character that makes one Character with the one after
    /// it, as U+0600 does a dot; one that makes one with the one before it, as a combining mark
    /// does; a letter that isn't ASCII but lowercases to one, as the Kelvin sign does; a
    /// format's extension; or any name.
    static let namePiece: Gen<String> = .oneOf(
        .element(of: [
            ".", "\u{600}", "\u{6DD}", "\u{110BD}", "\u{301}", "\u{200D}", "\u{FE0F}", "\u{212A}", "İ", "🙂", " ",
        ]),
        anyCaseExtension,
        Names.any
    )

    /// One of `extensions`, each letter in either case.
    static func anyCase(_ extensions: [String]) -> Gen<String> {
        Gen.element(of: extensions).flatMap { fileExtension in
            Gen.array(of: .bool(), count: fileExtension.count...fileExtension.count).map { upper in
                String(zip(fileExtension, upper).map { $1 ? Character($0.uppercased()) : $0 })
            }
        }
    }

    /// A format's extension, each letter in either case.
    static let anyCaseExtension: Gen<String> = anyCase(ArchiveFormat.all.flatMap(\.fileExtensions))

    /// A name that mostly ends in a dot and a format's extension, one of `extensions` or any,
    /// after any pieces, and sometimes has a piece in place of the dot, or one after the
    /// extension.
    static func name(_ tc: TestCase, ending extensions: [String]) throws -> String {
        let pieces = try tc.draw(.array(of: namePiece, count: 0...4), named: "pieces")
        let dot = try tc.draw(.oneOf(.just("."), namePiece), named: "dot")
        let fileExtension = try tc.draw(.oneOf(anyCase(extensions), anyCaseExtension), named: "fileExtension")
        let after = try tc.draw(.bool(probability: 0.2), named: "after") ? try tc.draw(namePiece, named: "piece") : ""
        return pieces.joined() + dot + fileExtension + after
    }

    /// Whether `name`'s bytes end with a dot and `fileExtension`, each ASCII letter in either
    /// case: the extension the Finder and Launch Services read, which picks the app that opens
    /// the file.
    static func endsWith(_ name: String, _ fileExtension: String) -> Bool {
        let suffix = Array(("." + fileExtension).utf8)
        let bytes = Array(name.utf8)
        guard bytes.count >= suffix.count else {
            return false
        }
        return zip(bytes.suffix(suffix.count), suffix).allSatisfy { byte, wanted in
            (byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte) == wanted
        }
    }

    /// The format of a name is the one with the longest extension its bytes end with, after a
    /// dot and in any case, whatever comes before the dot: a name Archives was asked to open
    /// by its extension has the format of that extension.
    @Test
    func findsTheFormatByTheNamesLastBytes() throws {
        try property { tc in
            let name = try Self.name(tc, ending: ArchiveFormat.all.flatMap(\.fileExtensions))

            let expected = ArchiveFormat.all
                .flatMap { format in format.fileExtensions.map { (format, $0) } }
                .filter { Self.endsWith(name, $0.1) }
                .max { $0.1.count < $1.1.count }?
                .0
            if expected != nil { try tc.event("has a format") }
            #expect(ArchiveFormat.format(forFilename: name) == expected)
        }
    }

    /// A compressed file is extracted as its name without the bytes of the longest of its
    /// format's extensions the name ends with, and the dot before it, unless that leaves
    /// nothing, `.` or `..`, whatever comes before the dot.
    @Test
    func namesTheOutputByTheNamesLastBytes() throws {
        try property { tc in
            let format = try #draw(.element(of: [ArchiveFormat.gzip, .bzip2]), from: tc)
            let name = try Self.name(tc, ending: format.fileExtensions)

            let stripped = format.fileExtensions
                .filter { Self.endsWith(name, $0) }
                .max { $0.count < $1.count }
                .map { String(decoding: name.utf8.dropLast($0.utf8.count + 1), as: UTF8.self) }
            if stripped != nil { try tc.event("has the format's extension") }
            let expected = stripped.flatMap { ["", ".", ".."].contains($0) ? nil : $0 } ?? name
            #expect(format.outputName(forFilename: name) == expected)
        }
    }
}
