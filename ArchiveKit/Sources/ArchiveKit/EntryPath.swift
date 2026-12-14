/// Where an archive's entry goes, relative to the folder it's extracted into.
public enum EntryPath {
    /// The entry's path made relative to the destination: its components without the empty
    /// ones and `.`, so an absolute path is read as relative, as tar reads it. `nil` when
    /// nothing's left: the path names the destination itself. A `..` component fails, since it
    /// could leave the destination.
    ///
    /// Components are split at each `/` byte, as the file system splits them, not at each
    /// `Character`: a `/` followed by a combining mark is one `Character`, but still a
    /// separator on disk.
    public static func relative(_ path: String) -> Result<String?, ArchiveError> {
        var path = path
        return path.withUTF8 { relative($0) }
    }

    /// The relative path of the path in `bytes`, UTF-8 as libarchive gives it, made in one
    /// string: see ``relative(_:)-swift.type.method``.
    static func relative(_ bytes: UnsafeBufferPointer<UInt8>) -> Result<String?, ArchiveError> {
        // What's kept: how many components, and their bytes.
        var components = 0
        var kept = 0
        var unsafe = false
        forEachComponent(of: bytes) { component in
            if component.count == 2, component[component.startIndex] == dot, component[component.startIndex + 1] == dot
            {
                unsafe = true
            } else if !(component.count == 1 && component[component.startIndex] == dot) {
                components += 1
                kept += component.count
            }
        }
        guard !unsafe else {
            return .failure(.unsafePath(String(decoding: bytes, as: UTF8.self)))
        }
        guard components > 0 else {
            return .success(nil)
        }
        // Split at an ASCII byte, each component is whole UTF-8, and so is their join; the
        // string repairs what isn't UTF-8, as decoding it does.
        return .success(
            String(unsafeUninitializedCapacity: kept + components - 1) { joined in
                var written = 0
                forEachComponent(of: bytes) { component in
                    guard !(component.count == 1 && component[component.startIndex] == dot) else {
                        return
                    }
                    if written > 0 {
                        joined[written] = slash
                        written += 1
                    }
                    _ = UnsafeMutableBufferPointer(rebasing: joined[written..<(written + component.count)])
                        .initialize(from: component)
                    written += component.count
                }
                return written
            })
    }

    /// Whether `path` is one ``relative(_:)-swift.type.method`` makes: not empty, not absolute,
    /// with no empty component, `.` or `..` in it, split at each `/` byte. Read byte by byte,
    /// without making a string.
    static func isRelative(_ path: String) -> Bool {
        // The component read so far: how long it is, and whether it's only dots.
        var length = 0
        var dots = true
        for byte in path.utf8 {
            if byte == slash {
                guard length > 0, !dots || length > 2 else {
                    return false
                }
                length = 0
                dots = true
            } else {
                length += 1
                dots = dots && byte == dot
            }
        }
        return length > 0 && (!dots || length > 2)
    }

    private static let slash = UInt8(ascii: "/")
    private static let dot = UInt8(ascii: ".")

    /// Calls `body` with each component of `bytes` that isn't empty, in order.
    private static func forEachComponent(
        of bytes: UnsafeBufferPointer<UInt8>, _ body: (Slice<UnsafeBufferPointer<UInt8>>) -> Void
    ) {
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let end = bytes[start...].firstIndex(of: slash) ?? bytes.endIndex
            if end > start {
                body(bytes[start..<end])
            }
            start = end + 1
        }
    }
}
