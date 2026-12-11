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
        let slash = UInt8(ascii: "/")
        let dot = UInt8(ascii: ".")
        let components = path.utf8
            .split(separator: slash, omittingEmptySubsequences: true)
            .filter { !$0.elementsEqual([dot]) }

        guard !components.contains(where: { $0.elementsEqual([dot, dot]) }) else {
            return .failure(.unsafePath(path))
        }
        guard !components.isEmpty else {
            return .success(nil)
        }
        // Split at an ASCII byte, each component is whole UTF-8, and so is their join.
        let bytes = Array(components.joined(separator: [slash]))
        return .success(String(decoding: bytes, as: UTF8.self))
    }
}
