import Darwin

/// The quarantine macOS puts on a downloaded file, which Gatekeeper checks before anything from
/// it runs. What's extracted from a quarantined archive gets the archive's quarantine, as ditto
/// and tar give it, or an app in a downloaded archive would run unchecked.
enum Quarantine {
    static let attribute = "com.apple.quarantine"

    /// The quarantine of the file at `path`, as its extended attribute's bytes, or `nil` when it
    /// has none.
    static func read(_ path: String) -> [UInt8]? {
        let size = getxattr(path, attribute, nil, 0, 0, 0)
        guard size > 0 else {
            return nil
        }
        var value = [UInt8](repeating: 0, count: size)
        let read = getxattr(path, attribute, &value, size, 0, 0)
        guard read > 0 else {
            return nil
        }
        return Array(value.prefix(read))
    }
}
