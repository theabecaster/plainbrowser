import Foundation
import MessagesCore

/// A message's upload. A row number can be taken again after a delete, and a task that was cancelled
/// can end after the next one began: `id` tells the two apart.
struct UploadTask: Sendable {
    let id: UUID
    /// The message's client id.
    let client: Data
    let task: Task<Void, Never>
    /// The message was due while this task had it. It may have ended its try before that.
    var lookAgain = false
}

/// A sealed object whose reserve, PUT or finalize got no answer, or whose finalize could not be stored.
/// The next try goes on with it, so the server makes one object of them.
struct OpenReserve: Sendable {
    let idempotencyKey: String
    let key: Data
    let size: Int
    let sha256: Bytes32
    /// Asked for an upload in parts; the request's body, so it stays with the key.
    var isInParts = false
    /// The sealed object, until the server has it whole.
    var file: URL?
    /// The server's object, from the start of its PUT.
    var object: ID16?
    /// When its last try ended; nil while one runs.
    var idleSince: UInt64?

    /// The names of those to drop, oldest first, until the files no try reads are `limit` bytes in all.
    static func past(_ limit: Int, in all: [String: OpenReserve]) -> [String] {
        let idle = all.filter { $0.value.idleSince != nil && $0.value.file != nil }.sorted { ($0.value.idleSince ?? 0) < ($1.value.idleSince ?? 0) }
        var total = idle.reduce(0) { $0 + $1.value.size }
        return idle.prefix(while: { open in
            guard total > limit else { return false }
            total -= open.value.size
            return true
        }).map(\.key)
    }
}
