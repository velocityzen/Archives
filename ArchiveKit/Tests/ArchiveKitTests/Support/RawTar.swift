import Foundation

/// Tar written a byte at a time, for what libarchive's writer won't write: a hard link that
/// carries data, which pax allows, libarchive reads, and macOS's tar writes into the linked
/// file. libarchive's writer gives every hard link a size of 0.
enum RawTar {
    struct Member {
        var name: String
        /// The ustar type: "0" for a file, "1" for a hard link.
        var type: Character
        var linkName = ""
        var mode = 0o644
        var modified = 0
        var data: [UInt8] = []
        /// Pax records for the member, in a header of their own before it.
        var pax: [String: String] = [:]
    }

    static func write(_ members: [Member], to url: URL) throws {
        var bytes: [UInt8] = []
        for member in members {
            if !member.pax.isEmpty {
                let records = member.pax.sorted { $0.key < $1.key }.flatMap { record($0.key, $0.value) }
                bytes += header(name: "PaxHeader/" + member.name, type: "x", size: records.count) + padded(records)
            }
            // A pax size overrides the header's, which is left 0, as Python's tarfile leaves it.
            let size = member.pax["size"] == nil ? member.data.count : 0
            bytes += header(
                name: member.name, type: member.type, size: size, linkName: member.linkName,
                mode: member.mode, modified: member.modified)
            bytes += padded(member.data)
        }
        bytes += [UInt8](repeating: 0, count: 1024)
        try Data(bytes).write(to: url)
    }

    /// A pax record, "length key=value\n", its length counting its own digits.
    private static func record(_ key: String, _ value: String) -> [UInt8] {
        let rest = " \(key)=\(value)\n".utf8.count
        var length = rest + 1
        while String(length).count + rest != length {
            length = String(length).count + rest
        }
        return Array("\(length) \(key)=\(value)\n".utf8)
    }

    private static func header(
        name: String, type: Character, size: Int, linkName: String = "", mode: Int = 0o644, modified: Int = 0
    ) -> [UInt8] {
        var block = [UInt8](repeating: 0, count: 512)
        func put(_ field: [UInt8], at offset: Int) {
            block.replaceSubrange(offset..<offset + field.count, with: field)
        }
        func octal(_ value: Int, width: Int) -> [UInt8] {
            let digits = String(value, radix: 8)
            return Array((String(repeating: "0", count: width - 1 - digits.count) + digits).utf8) + [0]
        }
        put(Array(name.utf8), at: 0)
        put(octal(mode, width: 8), at: 100)
        put(octal(0, width: 8), at: 108)
        put(octal(0, width: 8), at: 116)
        put(octal(size, width: 12), at: 124)
        put(octal(modified, width: 12), at: 136)
        put(Array(String(repeating: " ", count: 8).utf8), at: 148)
        put(Array(String(type).utf8), at: 156)
        put(Array(linkName.utf8), at: 157)
        put(Array("ustar".utf8) + [0], at: 257)
        put(Array("00".utf8), at: 263)
        let sum = block.reduce(0) { $0 + Int($1) }
        put(Array(octal(sum, width: 7)) + [UInt8(ascii: " ")], at: 148)
        return block
    }

    private static func padded(_ data: [UInt8]) -> [UInt8] {
        data + [UInt8](repeating: 0, count: (512 - data.count % 512) % 512)
    }
}
