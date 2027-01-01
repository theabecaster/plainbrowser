import Foundation

/// How long the server keeps a queue row for this device (protocol §7 rule 1), and every limit that
/// follows from it.
public struct Keeping: Hashable, Sendable {
    /// What every device has.
    public static let standard = Keeping(rowLifeMs: MessagesRules.queueTTLMs)
    /// What one that asks may have.
    public static let long = Keeping(rowLifeMs: MessagesRules.longQueueTTLMs)

    public let rowLifeMs: UInt64

    /// A server's word, held between the two: less would drop keys a row still needs, more would
    /// keep them for nothing.
    public init(rowLifeMs: UInt64) {
        self.rowLifeMs = min(max(rowLifeMs, MessagesRules.queueTTLMs), MessagesRules.longQueueTTLMs)
    }

    /// Windows to hold: the whole weeks of a row's life and the current one, so a device away for
    /// all of it has a key in every week.
    public var prekeyWindows: Int { Int(rowLifeMs / MessagesRules.prekeyWindowMs) + 1 }

    /// A private prekey goes this long after its `not_after`, whatever the server says (§7 rule 6).
    public var prekeyHardDeleteMs: UInt64 { rowLifeMs + MessagesRules.hourMs }

    /// Opening's step 7: sent up to 30 days after it was written, in the queue for a row's life,
    /// and a day of margin.
    public var recipientMaxAgeMs: UInt64 { MessagesRules.submitMaxAgeMs + rowLifeMs + MessagesRules.dayMs }

    /// The time by which a removal learned out of band is judged (§5). It is final 30 days after it
    /// was learned, but not while rows from before it may wait unread: only once the queue was read
    /// to its end since (`queueReadMs`), or a row's life after it was learned. What was final when
    /// rows began to wait longer (`longSinceMs`) stays final.
    public func removalClockMs(nowMs: UInt64, queueReadMs: UInt64?, longSinceMs: UInt64? = nil) -> UInt64 {
        let read = (queueReadMs ?? 0) + MessagesRules.pendingRemovalFinalMs
        let unread = nowMs - min(nowMs, rowLifeMs - MessagesRules.queueTTLMs)
        return min(nowMs, max(read, unread, longSinceMs ?? 0))
    }
}
