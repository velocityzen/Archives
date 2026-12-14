import Darwin
import zlib

/// Checks a .gz's data against the CRC in its trailer, which libarchive doesn't: its gzip filter
/// reads the trailer but leaves checking it to do, so a .gz whose data is damaged in a way
/// inflating doesn't find, as in a stored block, would extract as a success. gunzip fails it.
///
/// The data is checked against the trailer at the end of the file when that gives the data's
/// length. A .gz of several members, as bgzip makes them or cat joins them, has the last
/// member's trailer there, which only that member's data matches, so it isn't checked; nor is
/// one with anything after its trailer, where libarchive's read of the file ends before its
/// end, and the last 8 bytes aren't a trailer. Neither is a .tar.gz: libarchive hands on its
/// entries' data, not the tar it inflates. Nor is a .gz that isn't a file, such as a FIFO,
/// whose trailer can't be read again once libarchive has read it.
struct GzipCheck {
    private var crc = crc32(0, nil, 0)
    private var length: Int64 = 0
    /// Whether the data came in order with nothing missing, as a compressed file's does.
    private var isWhole = true

    /// Adds `count` bytes of data at `offset`.
    mutating func add(_ data: UnsafeRawPointer?, count: Int, at offset: Int64) {
        guard isWhole, offset == length else {
            isWhole = false
            return
        }
        guard count > 0, let data else {
            return
        }
        crc = crc32(crc, data.assumingMemoryBound(to: Bytef.self), uInt(count))
        length += Int64(count)
    }

    /// Fails, as unreadable, when the trailer at the end of the .gz at `path` gives the data's
    /// length and a CRC the data doesn't have. `read` is how many of its bytes libarchive read,
    /// which ends right after the last trailer it read: the trailer is checked only when that's
    /// the file's end.
    func check(_ path: String, read: Int64) -> Result<Void, ArchiveError> {
        guard isWhole, let trailer = Self.trailer(of: path, endingAt: read),
            trailer.length == UInt32(truncatingIfNeeded: length),
            trailer.crc != UInt32(truncatingIfNeeded: crc)
        else {
            return .success(())
        }
        return .failure(.unreadable("The data doesn't match its gzip CRC: the file is damaged."))
    }

    /// The CRC and the length of the data, modulo 2^32, which a gzip member's trailer holds in
    /// its last 8 bytes, little-endian: here the last 8 bytes of the file at `path`, or `nil`
    /// when it isn't a file, or its size isn't `end`. Opening a FIFO without O_NONBLOCK waits
    /// for a writer, which has gone once libarchive has read it.
    private static func trailer(of path: String, endingAt end: Int64) -> (crc: UInt32, length: UInt32)? {
        // Through withCString: a String passed as the path is copied to an object first.
        let file = path.withCString { open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) }
        guard file >= 0 else {
            return nil
        }
        defer { close(file) }
        var status = stat()
        var trailer: (crc: UInt32, length: UInt32) = (0, 0)
        guard fstat(file, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size == end,
            lseek(file, -8, SEEK_END) >= 0,
            withUnsafeMutableBytes(of: &trailer, { read(file, $0.baseAddress, 8) }) == 8
        else {
            return nil
        }
        return (UInt32(littleEndian: trailer.crc), UInt32(littleEndian: trailer.length))
    }
}
