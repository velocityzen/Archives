@testable import ArchiveKit
import HegelTesting
import Testing

/// What a helper tells the app it was started by: a stream of messages, each a byte for what it
/// is, what it carries and a NUL.
@Suite(.hegel)
struct MessageProperties {
    typealias Message = ExtractionProcess.Message

    /// A failure as a helper reports it, of any kind, carrying drawn text.
    static let failure: Gen<ArchiveError> = .oneOf(
        Names.any.map { .unsupportedLibrary(version: $0) },
        Names.any.map { .noDestination($0) },
        Names.any.map { .unreadable($0) },
        Names.any.map { .unsafePath($0) },
        zip(Names.any, Names.any).map { .unwritable(path: $0, message: $1) },
        zip(Names.any, Gen.int(in: 0...106)).map { .unquarantined(path: $0, errno: Int32($1)) },
        Names.any.map { .processEnded($0) },
        .element(of: [.notCompressed, .encrypted, .cancelled, .stalled])
    )

    /// Names that could end or begin a message, were it framed some other way: newlines,
    /// other control characters, and the letters messages begin with. A path never has a NUL.
    static let awkward: Gen<String> = .element(of: [
        "new\nline", "\n", "\r\n", "tab\t", "\u{1}\u{1F}\u{7F}", "e", "a", "f", "x", "{\"entry\":1}",
    ])

    /// Any message: an entry at any path, with newlines, control characters and names that
    /// aren't ASCII in it; alive, with how much was read or without; or finished, with a failure
    /// or without.
    static let message: Gen<Message> = .oneOf(
        Names.path(of: .oneOf(Names.any, awkward)).map { .entry($0.joined(separator: "/")) },
        .just(.alive(read: nil)),
        Gen.int(in: 0...Int.max).map { .alive(read: Int64($0)) },
        .just(.finished(nil)),
        failure.map { .finished($0) }
    )

    /// Messages written one after another, and read in pieces of any size, as reads of a pipe
    /// return them, are read back as they were written, in order, with nothing left over: a
    /// message ends at its NUL, and nothing it carries has one.
    @Test
    func readsBackWhatWasWritten() throws {
        try property { tc in
            let messages = try #draw(.array(of: Self.message, count: 0...8), from: tc)
            let sizes = try #draw(.array(of: Gen.int(in: 1...64), count: 1...8), from: tc)
            let stream = messages.flatMap(\.encoded)

            for message in messages {
                #expect(message.encoded.firstIndex(of: Message.end) == message.encoded.count - 1, "\(message)")
                switch message {
                    case .entry(let path) where path.contains("\n"):
                        try tc.event("an entry with a newline in its path")
                    case .finished(.some):
                        try tc.event("a failure")
                    default:
                        break
                }
            }

            var reader = ExtractionProcess.Reader()
            var read: [Message?] = []
            var offset = 0
            var piece = 0
            while offset < stream.count {
                let size = min(sizes[piece % sizes.count], stream.count - offset)
                reader.read(stream[offset..<(offset + size)]) { read.append($0) }
                offset += size
                piece += 1
            }

            #expect(read == messages)
            #expect(reader.pending.isEmpty)
        }
    }
}
