/// A format Archives extracts: its name, the names and types its files have, and whether it
/// holds entries or is one compressed file.
public struct ArchiveFormat: Hashable, Sendable {
    public enum Layout: Hashable, Sendable {
        /// Entries, each extracted under the destination as it's named.
        case archive
        /// One compressed file, extracted as the file's name without its extension.
        case compressedFile
    }

    public let identifier: String
    public let name: String
    /// Extensions without their dot, in lower case.
    public let fileExtensions: [String]
    /// The uniform type identifiers Info.plist declares for the format.
    public let contentTypes: [String]
    public let layout: Layout
}

extension ArchiveFormat {
    public static let zip = ArchiveFormat(
        identifier: "zip",
        name: "ZIP Archive",
        fileExtensions: ["zip"],
        contentTypes: ["com.pkware.zip-archive", "public.zip-archive"],
        layout: .archive
    )

    public static let sevenZip = ArchiveFormat(
        identifier: "7z",
        name: "7-Zip Archive",
        fileExtensions: ["7z"],
        contentTypes: ["org.7-zip.7-zip-archive"],
        layout: .archive
    )

    public static let rar = ArchiveFormat(
        identifier: "rar",
        name: "RAR Archive",
        fileExtensions: ["rar"],
        contentTypes: ["com.rarlab.rar-archive"],
        layout: .archive
    )

    public static let tar = ArchiveFormat(
        identifier: "tar",
        name: "Tape Archive",
        fileExtensions: ["tar"],
        contentTypes: ["public.tar-archive"],
        layout: .archive
    )

    public static let tarGz = ArchiveFormat(
        identifier: "tar.gz",
        name: "Gzip Compressed Archive",
        fileExtensions: ["tar.gz", "tgz"],
        contentTypes: ["org.gnu.gnu-zip-tar-archive"],
        layout: .archive
    )

    public static let tarBz2 = ArchiveFormat(
        identifier: "tar.bz2",
        name: "Bzip2 Compressed Archive",
        fileExtensions: ["tar.bz2", "tbz2", "tbz"],
        contentTypes: ["org.bzip.bzip2-tar-archive"],
        layout: .archive
    )

    public static let tarXz = ArchiveFormat(
        identifier: "tar.xz",
        name: "XZ Compressed Archive",
        fileExtensions: ["tar.xz", "txz"],
        contentTypes: ["org.tukaani.xz-tar-archive"],
        layout: .archive
    )

    public static let gzip = ArchiveFormat(
        identifier: "gz",
        name: "Gzip Compressed File",
        fileExtensions: ["gz"],
        contentTypes: ["org.gnu.gnu-zip-archive"],
        layout: .compressedFile
    )

    public static let bzip2 = ArchiveFormat(
        identifier: "bz2",
        name: "Bzip2 Compressed File",
        fileExtensions: ["bz2"],
        contentTypes: ["public.bzip2-archive"],
        layout: .compressedFile
    )

    /// Every format Archives extracts.
    public static let all: [ArchiveFormat] = [
        .zip, .sevenZip, .rar, .tar, .tarGz, .tarBz2, .tarXz, .gzip, .bzip2,
    ]

    /// The format of a file named `filename`: the one with the longest extension the name's
    /// bytes end with, after a dot and in any case, so `a.tar.gz` is a .tar.gz, not a .gz.
    public static func format(forFilename filename: String) -> ArchiveFormat? {
        all
            .flatMap { format in format.fileExtensions.map { (format, $0) } }
            .filter { _, fileExtension in filename.hasFileExtension(fileExtension) }
            .max { $0.1.count < $1.1.count }?
            .0
    }

    /// The name a compressed file named `filename` is extracted as: `filename` without the
    /// bytes of the format's extension it ends with, and the dot before it. A name that would be
    /// empty, `.` or `..` stays as it is.
    public func outputName(forFilename filename: String) -> String {
        // Cut before the dot, which is ASCII, what's left is whole UTF-8.
        let stripped =
            fileExtensions
            .filter { filename.hasFileExtension($0) }
            .max { $0.count < $1.count }
            .map { String(decoding: filename.utf8.dropLast($0.utf8.count + 1), as: UTF8.self) }

        guard let stripped, !["", ".", ".."].contains(stripped) else {
            return filename
        }
        return stripped
    }
}

extension String {
    /// Whether the name's bytes end with a dot and `fileExtension`, which is lowercase ASCII,
    /// each letter in either case, as the Finder reads an extension. Compared by bytes, not by
    /// Characters: a character such as U+0600 makes one Character with the dot after it, which
    /// is still the dot before the extension.
    fileprivate func hasFileExtension(_ fileExtension: String) -> Bool {
        let name = utf8
        let wanted = fileExtension.utf8
        guard name.count > wanted.count else {
            return false
        }
        var index = name.index(name.endIndex, offsetBy: -(wanted.count + 1))
        guard name[index] == UInt8(ascii: ".") else {
            return false
        }
        for byte in wanted {
            name.formIndex(after: &index)
            let have = name[index]
            guard (have >= UInt8(ascii: "A") && have <= UInt8(ascii: "Z") ? have | 0x20 : have) == byte else {
                return false
            }
        }
        return true
    }
}
