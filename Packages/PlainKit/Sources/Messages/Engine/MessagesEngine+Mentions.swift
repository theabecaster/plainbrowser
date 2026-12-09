import Foundation
import MessagesCore
import PlainSQLite

// Group mentions on this device (docs/research/group-mentions-design.md): what a received
// message's ranges are worth here, stored with the text they count; and how a stored message's
// mentions read today.

/// What a received body says about mentions, read once outside the transaction.
struct ReceivedMentions: Sendable {
    /// The body's own `mention_ranges`, validated against its text.
    var supplied: [MentionRange]
    /// A `text` body's `mentions`: accounts an older sender pinged by `@handle`.
    var listed: [ID16]
    var ownAccount: ID16
    var ownName: String?
    var ownHandle: String?

    init(_ opened: OpenedEnvelope, own: OwnIdentity, ownName: String?) {
        supplied = MessageMentions.ranges(inBody: opened.plaintext.body)
        if case .text(_, let mentions) = opened.body { listed = mentions } else { listed = [] }
        ownAccount = own.account
        self.ownName = ownName
        ownHandle = own.handle
    }

    var isEmpty: Bool { supplied.isEmpty && listed.isEmpty }
}

extension MessagesEngine {
    /// The `mentions` column for a received text in a conversation: the one accepted set
    /// (supplied ranges, then the old `@handle`s), each marked named when its words were the
    /// person's name or `@username` as this phone knows them now. Nil in a DM, with no ranges, or
    /// when the sender names itself only.
    nonisolated static func storedMentions(
        _ received: ReceivedMentions, words: String?, sender: ID16, conversationRow: Int64, version: UInt64? = nil, in db: Database
    ) throws -> String? {
        guard !received.isEmpty, let words, !words.isEmpty,
              try db.int("SELECT 1 FROM conversation WHERE id = ? AND kind = 1", [conversationRow]) != nil
        else { return nil }
        var people = [ID16: (name: String?, handle: String?)]()
        let accounts = Set(received.supplied.map(\.account) + received.listed)
        for account in accounts {
            if account == received.ownAccount {
                people[account] = (received.ownName, received.ownHandle)
            } else if let r = try Row.fetchOne(db, sql: "SELECT display_name, handle FROM contact WHERE account_id = ?", arguments: [account.uuidString]) {
                let handle: String? = r["handle"]
                people[account] = (ShownName.of(name: r["display_name"], handle: handle ?? ""), handle)
            }
        }
        let ranges = MessageMentions.readerRanges(supplied: received.supplied, text: words, listed: received.listed) { people[$0]?.handle }
            .filter { $0.account != sender }
        guard !ranges.isEmpty else { return nil }
        let ns = words as NSString
        return StoredMentions.bind(ranges.map { r in
            let person = people[r.account]
            return StoredMention(range: r, named: MessageMentions.wordsName(ns.substring(with: r.nsRange), name: person?.name, handle: person?.handle))
        }, to: words, version: version)
    }

    /// A stored message's mentions as they read now (design §3.4, §4.4 step 3): accounts that
    /// were members when it was sent (at its `membership_version`) and still are, never its
    /// author. A named range reads as the person's current name; another keeps its sent words,
    /// styled and tappable as that person. Anyone else's range is left out: plain text.
    nonisolated static func mentionSpans(
        stored: String?, text: String?, author: Int64, conversationRow: Int64, version: Int64, in db: Database
    ) throws -> [MessageItem.Mention] {
        let mentions = StoredMentions.mentions(stored, for: text)
        guard !mentions.isEmpty,
              try db.int("SELECT 1 FROM conversation WHERE id = ? AND kind = 1", [conversationRow]) != nil
        else { return [] }
        // An edit's ranges were checked at the edit's version: someone added since the message
        // may be mentioned in its new words.
        let checkedAt = StoredMentions.version(stored).flatMap { Int64(exactly: $0) } ?? version
        var out = [MessageItem.Mention]()
        for m in mentions {
            guard let r = try Row.fetchOne(
                db,
                sql: """
                    SELECT c.id, c.account_id, c.handle, \(ShownName.sql(name: "c.display_name", handle: "c.handle")) AS shown,
                      EXISTS (SELECT 1 FROM member m WHERE m.conversation_id = ? AND m.contact_id = c.id AND m.joined_version <= ?
                        AND (m.left_version IS NULL OR m.left_version > ?)) AS was_member,
                      EXISTS (SELECT 1 FROM member m WHERE m.conversation_id = ? AND m.contact_id = c.id AND m.left_version IS NULL) AS is_member
                    FROM contact c WHERE c.account_id = ?
                    """,
                arguments: [conversationRow, checkedAt, checkedAt, conversationRow, m.range.account.uuidString]
            ), (r["id"] as Int64) != author, (r["was_member"] as Int64) == 1 || checkedAt == 0,
            // Someone who left reads as the sent words, plain, with no tap (design §3.4).
            (r["is_member"] as Int64) == 1
            else { continue }
            let current = m.named ? MentionDisplay.mentionName(r["shown"]) : nil
            out.append(MessageItem.Mention(
                accountID: m.range.account.uuidString, handle: r["handle"], start: m.range.start, length: m.range.length, currentName: current
            ))
        }
        return out
    }
}
