import Foundation
import PlainSQLite
import MessagesCore

// Who reacted with what (reaction-who): read only when the reactions' card opens, never for the
// rows of a conversation, so scrolling a long chat costs nothing more.
extension MessagesEngine {
    /// The reactions on one message with the people behind each, in the chips' order (each emoji
    /// where its first reaction came) and each emoji's people in the order they reacted. Only what
    /// this account may see: nobody it blocked, nothing on a message that was unsent. Empty when
    /// the message is not stored here.
    func reactors(conversationID: String, messageID: String, author: String) async -> [MessageItem.Reaction] {
        await withSession(orElse: []) {
            guard let store, let own, let client = ID16(uuidString: messageID) else { return [] }
            let me = own.account.uuidString
            let found = (try? await store.read { db -> [MessageItem.Reaction] in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT r.emoji, c.account_id, c.handle, c.display_name
                        FROM message m
                        JOIN conversation v ON v.id = m.conversation_id
                        JOIN contact a ON a.id = m.author_id
                        JOIN reaction r ON r.message_id = m.id
                        JOIN contact c ON c.id = r.reactor_id
                        WHERE v.server_id = ? AND m.client_id = ? AND a.account_id = ? COLLATE NOCASE AND m.state != ?
                          AND r.emoji IS NOT NULL AND NOT EXISTS (SELECT 1 FROM block b WHERE b.account_id = c.account_id COLLATE NOCASE)
                        ORDER BY r.sent_at, r.reactor_id
                        """,
                    arguments: [conversationID, client.bytes, author, StoredMessageState.unsent.rawValue]
                )
                return Self.groupReactors(rows.map { r in
                    (emoji: r["emoji"] as String, sender: MessageItem.Sender(
                        accountID: r["account_id"], handle: r["handle"], name: r["display_name"],
                        isMe: (r["account_id"] as String).caseInsensitiveCompare(me) == .orderedSame
                    ))
                })
            }) ?? []
            return found
        }
    }

    /// Groups reactions, oldest first, by emoji in the order each emoji first came.
    nonisolated static func groupReactors(_ reactions: [(emoji: String, sender: MessageItem.Sender)]) -> [MessageItem.Reaction] {
        var grouped: [MessageItem.Reaction] = []
        for (emoji, sender) in reactions {
            if let i = grouped.firstIndex(where: { $0.emoji == emoji }) {
                grouped[i].count += 1
                grouped[i].senders.append(sender.accountID)
                grouped[i].people.append(sender)
                grouped[i].includesMe = grouped[i].includesMe || sender.isMe
            } else {
                grouped.append(.init(emoji: emoji, count: 1, includesMe: sender.isMe, senders: [sender.accountID], people: [sender]))
            }
        }
        return grouped
    }
}
