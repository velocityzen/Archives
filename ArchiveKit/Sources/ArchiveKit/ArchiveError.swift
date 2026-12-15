import Foundation

/// Why an extraction failed.
public enum ArchiveError: Error, Equatable, Sendable, Codable {
    /// macOS's libarchive is older than 3.4, which first read RAR 5.
    case unsupportedLibrary(version: String)
    /// The folder to extract into doesn't exist, or isn't a folder.
    case noDestination(String)
    /// libarchive can't read the archive: it's in no format it knows, or damaged. The message is
    /// libarchive's.
    case unreadable(String)
    /// A file named as compressed, such as a .gz, that isn't, or isn't in the format its name
    /// gives, such as a .gz of bzip2 data.
    case notCompressed
    /// The archive, or an entry in it, is encrypted. Passwords aren't supported.
    case encrypted
    /// An entry's path, or the path its hard link names, would leave the destination.
    case unsafePath(String)
    /// An entry couldn't be written, or its mode or times set. The message is libarchive's, or
    /// the system's.
    case unwritable(path: String, message: String)
    /// The archive's quarantine couldn't be applied to something extracted from it.
    case unquarantined(path: String, errno: Int32)
    /// The task extracting was cancelled.
    case cancelled
    /// The process extracting stopped making progress, as libarchive does looping inside one
    /// call, and was ended.
    case stalled
    /// The process extracting ended without saying how the extraction went: it crashed, or
    /// couldn't be started.
    case processEnded(String)
}

extension ArchiveError: LocalizedError {
    public var errorDescription: String? {
        switch self {
            case .unsupportedLibrary(let version):
                "This Mac's libarchive, \(version), is too old to extract archives."
            case .noDestination(let path):
                "There's no folder at \(path) to extract into."
            case .unreadable(let message):
                message
            case .notCompressed:
                "The file isn't compressed, or not as its name says."
            case .encrypted:
                "Password-protected archives aren't supported."
            case .unsafePath(let path):
                "The archive has an entry that leaves its folder: \(path)"
            case .unwritable(let path, let message):
                "Couldn't extract \(path): \(message)"
            case .unquarantined(let path, let code):
                "Couldn't quarantine \(path): \(String(cString: strerror(code)))"
            case .cancelled:
                "Extraction was cancelled."
            case .stalled:
                "The extraction stopped making progress, and was ended."
            case .processEnded(let reason):
                "The extraction ended unexpectedly: \(reason)"
        }
    }
}
