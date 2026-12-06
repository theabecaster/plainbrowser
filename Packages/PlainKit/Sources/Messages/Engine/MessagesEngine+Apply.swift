import Foundation
import MessagesCore
import PlainSQLite

// What an accepted envelope does to the store (docs/messages-storage.md §6 "Receiving"; the
// rules of ConversationLedger): the message or the effect, its replay record and the queue
// cursor, in one transaction.
extension MessagesEngine {
    func apply(_ opened: OpenedEnvelope, row: Wire.EnvelopeRow) async throws {
        try await applyBody(opened, fields: Wire.EnvelopeFields(row), heldID: nil)
    }

    func applyBody(_ opened: OpenedEnvelope, fields: Wire.EnvelopeFields, heldID: Int64?) async throws {
        guard let store, let own else { return }
        let now = nowMs
        let header = opened.header
        let visible = visibleConversation == fields.conversationID
        let metN = BodyEncoder.metNonce(opened.plaintext.body)
        let evidence = SignedBlob.encode(opened.plaintext.headerBytes, SignedBlob.encode(opened.plaintext.body, opened.plaintext.sig))
        let notify = opened.notify
        let body = opened.body

        let result = try await store.write { db -> ApplyResult in
            var result = ApplyResult()
            defer { _ = result }
            // Step 11: the replay record commits with the effect.
            try db.execute(
                sql: "INSERT OR IGNORE INTO replay (sender_account, sender_device, client_id, sent_at) VALUES (?, ?, ?, ?)",
                arguments: [fields.senderAccount.uuidString, fields.senderDevice.uuidString, fields.clientID.bytes, Int64(header.senderTs)]
            )
            if let heldID {
                try db.execute(sql: "DELETE FROM held_envelope WHERE id = ?", arguments: [heldID])
            } else {
                try Self.noteIngest(fields.conversationID, seq: fields.seq, in: db)
                try self.commitQueue(fields.q, in: db)
            }
            guard let conversation = try Row.fetchOne(
                db, sql: "SELECT id, state, cleared_seq, kind FROM conversation WHERE server_id = ?", arguments: [fields.conversationID.uuidString]
            ) else { return result }
            let conversationID: Int64 = conversation["id"]
            // A deleted conversation keeps old messages from returning (R4).
            if fields.seq <= UInt64(conversation["cleared_seq"] as Int64) { return result }
            let author = try db.contactID(fields.senderAccount, nowMs: now)
            let fromMe = fields.senderAccount == own.account
            let fromThisDevice = fromMe && fields.senderDevice == own.device

            func target(_ client: ID16, author targetAuthor: ID16) throws -> Row? {
                let contact = try db.contactID(targetAuthor, nowMs: now)
                return try Row.fetchOne(
                    db, sql: "SELECT id, state, kind, sent_at, edit_count, last_effect_seq, body, seq FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?",
                    arguments: [conversationID, contact, client.bytes]
                )
            }

            func park(_ targetClient: ID16, author targetAuthor: ID16) throws {
                let contact = try db.contactID(targetAuthor, nowMs: now)
                try db.execute(
                    sql: "INSERT INTO pending_effect (conversation_id, target_author_id, target_client_id, seq, sent_at, effect) VALUES (?, ?, ?, ?, ?, ?)",
                    arguments: [conversationID, contact, targetClient.bytes, Int64(fields.seq), Int64(header.senderTs), evidence]
                )
            }

            switch body {
            case .text, .card, .media, .unknown:
                if metN != nil {
                    // `met` shows as nothing (share-profile §5.4).
                    result.metFrom = fromMe ? nil : fields.senderAccount
                    return result
                }
                var kind = StoredMessageKind.unsupported
                var text: String?
                var card: CardData?
                switch body {
                case .text(let t, _):
                    kind = .text
                    text = t
                case .card(let c, let t):
                    kind = .card
                    card = c
                    text = t
                default: break
                }
                let cardExtras = card.map {
                    StoredCardData(
                        handle: $0.handle, video: $0.video, durationMs: $0.durationMs,
                        imageAspect: $0.image.flatMap { $0.h > 0 ? Double($0.w) / Double($0.h) : nil }, thumb: $0.image?.thumb
                    )
                }
                let existing = try target(fields.clientID, author: fields.senderAccount)
                if let existing {
                    // The own message's self copy, or a repeat: only its place becomes known.
                    let id: Int64 = existing["id"]
                    if (existing["seq"] as Int64?) == nil {
                        try db.execute(
                            sql: "UPDATE message SET seq = ?, sort_key = ?, server_at = ?, state = CASE WHEN state IN (0, 2) THEN 1 ELSE state END WHERE id = ?",
                            arguments: [Int64(fields.seq), Int64(fields.seq), Int64(fields.at), id]
                        )
                        try db.execute(sql: "DELETE FROM outbox WHERE message_id = ? AND kind = 0", arguments: [id])
                        try Self.bumpConversation(conversationID, seq: fields.seq, at: fields.at, unread: false, in: db)
                        // Unsent while it was on its way: the unsend follows it now.
                        if fromThisDevice, (existing["state"] as Int64) == StoredMessageState.unsent.rawValue,
                           try db.int("SELECT 1 FROM outbox WHERE message_id = ? AND kind = 2", [id]) == nil {
                            let content = OutboxContent(
                                body: BodyEncoder.unsend(target: fields.clientID, targetSeq: fields.seq),
                                envelopeClass: EnvelopeClass.control.rawValue, audience: .members, retractSeq: fields.seq
                            )
                            try Self.enqueue(
                                content, kind: .unsend, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: conversationID,
                                messageID: id, nowMs: now, in: db
                            )
                            result.wake = true
                        }
                    }
                    result.changed = true
                    return result
                }
                var replyID: Int64?
                var replyAuthor: Int64?
                if let reply = header.reply {
                    replyAuthor = try db.contactID(reply.senderAccount, nowMs: now)
                    replyID = try db.int(
                        "SELECT id FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?",
                        [conversationID, replyAuthor, reply.clientID.bytes]
                    )
                }
                let counts = !fromMe
                try db.execute(
                    sql: """
                        INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state,
                          body, card_url, card_title, card_caption, card_author, card_data, reply_to_id, reply_to_author_id, reply_to_client_id,
                          notify, mentions_me, counted)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        conversationID, author, fields.clientID.bytes, Int64(fields.seq), Int64(fields.seq), Int64(header.membershipVersion),
                        Int64(header.senderTs), Int64(fields.at), kind.rawValue,
                        (fromMe ? StoredMessageState.sent : StoredMessageState.received).rawValue,
                        text, card?.url, card?.title, card?.caption, card?.author, cardExtras.flatMap { try? JSONEncoder().encode($0) },
                        replyID, replyAuthor, header.reply?.clientID.bytes, Int64(notify.rawValue), notify == .ping, counts,
                    ]
                )
                let messageID = db.lastInsertedRowID
                if !fromMe {
                    try db.execute(
                        sql: "INSERT INTO message_evidence (message_id, seq, author_device, evidence, keep_until) VALUES (?, ?, ?, ?, ?)",
                        arguments: [messageID, Int64(fields.seq), fields.senderDevice.uuidString, evidence, Int64(now + 30 * MessagesRules.dayMs)]
                    )
                    result.deliveredTo = fields.senderAccount
                    result.image = card?.image.map { (messageID, $0) }
                }
                // A new message brings a deleted conversation back, without what was cleared.
                try db.execute(sql: "UPDATE conversation SET state = 0 WHERE id = ? AND state = 3", arguments: [conversationID])
                // A message the conversation shows on screen is read as it lands.
                try Self.bumpConversation(conversationID, seq: fields.seq, at: fields.at, unread: !fromMe && !visible, in: db)
                if !fromMe, visible {
                    try db.execute(sql: "UPDATE conversation SET read_seq = max(read_seq, ?) WHERE id = ?", arguments: [Int64(fields.seq), conversationID])
                    result.readNow = true
                }
                // Replies that arrived before their target now point at it.
                try db.execute(
                    sql: "UPDATE message SET reply_to_id = ? WHERE conversation_id = ? AND reply_to_author_id = ? AND reply_to_client_id = ? AND reply_to_id IS NULL",
                    arguments: [messageID, conversationID, author, fields.clientID.bytes]
                )
                result.parked = try Row.fetchAll(
                    db, sql: "SELECT id, effect, seq FROM pending_effect WHERE conversation_id = ? AND target_author_id = ? AND target_client_id = ? ORDER BY seq",
                    arguments: [conversationID, author, fields.clientID.bytes]
                ).map { ParkedEffect(id: $0["id"], bytes: $0["effect"], seq: UInt64($0["seq"] as Int64)) }
                result.changed = true

            case .reaction(let targetClient, let targetAuthor, let emoji, let remove):
                guard let message = try target(targetClient, author: targetAuthor) else {
                    try park(targetClient, author: targetAuthor)
                    return result
                }
                guard (message["state"] as Int64) != StoredMessageState.unsent.rawValue else { return result }
                let id: Int64 = message["id"]
                if fromThisDevice {
                    // Shown when it was sent; the copy gives it its place, unless a newer own
                    // reaction already replaced it.
                    try db.execute(
                        sql: "UPDATE reaction SET seq = ? WHERE message_id = ? AND reactor_id = ? AND client_id = ?",
                        arguments: [Int64(fields.seq), id, author, fields.clientID.bytes]
                    )
                    try db.execute(sql: "DELETE FROM outbox WHERE client_id = ?", arguments: [fields.clientID.bytes])
                    return result
                }
                let last = try db.int("SELECT seq FROM reaction WHERE message_id = ? AND reactor_id = ?", [id, author])
                // The newest reaction of a person wins, by `seq` (S6.6).
                guard last.map({ UInt64($0) < fields.seq }) ?? true else { return result }
                try db.execute(
                    sql: "INSERT OR REPLACE INTO reaction (message_id, reactor_id, emoji, client_id, seq, sent_at) VALUES (?, ?, ?, ?, ?, ?)",
                    arguments: [id, author, remove ? nil : emoji, fields.clientID.bytes, Int64(fields.seq), Int64(header.senderTs)]
                )
                try db.execute(sql: "DELETE FROM outbox WHERE client_id = ?", arguments: [fields.clientID.bytes])
                result.changed = true

            case .editText(let targetClient, let text):
                // Only the target's author edits it (the target is looked up under the sender).
                guard let message = try target(targetClient, author: fields.senderAccount) else {
                    try park(targetClient, author: fields.senderAccount)
                    return result
                }
                let id: Int64 = message["id"]
                if fromThisDevice {
                    // Applied when it was sent; the copy only gives it its place.
                    try db.execute(sql: "UPDATE message SET last_effect_seq = max(last_effect_seq, ?) WHERE id = ?", arguments: [Int64(fields.seq), id])
                    try db.execute(sql: "DELETE FROM outbox WHERE client_id = ?", arguments: [fields.clientID.bytes])
                    return result
                }
                let sentAt = UInt64(message["sent_at"] as Int64)
                let count: Int64 = message["edit_count"]
                guard (message["state"] as Int64) != StoredMessageState.unsent.rawValue,
                      (message["kind"] as Int64) == StoredMessageKind.text.rawValue,
                      header.senderTs >= sentAt, header.senderTs - sentAt <= MessagesRules.editWindowMs, count < Int64(MessagesRules.maxEdits)
                else { return result }
                // A text edit below one already applied changes no text and still counts (S6.6).
                if Int64(fields.seq) > (message["last_effect_seq"] as Int64) {
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO message_edit (message_id, edit_index, body, edited_at, seq) VALUES (?, ?, ?, ?, ?)",
                        arguments: [id, count, message["body"] as String?, Int64(header.senderTs), Int64(fields.seq)]
                    )
                    try db.execute(
                        sql: "UPDATE message SET body = ?, edit_count = edit_count + 1, edited_at = ?, last_effect_seq = ? WHERE id = ?",
                        arguments: [text, Int64(header.senderTs), Int64(fields.seq), id]
                    )
                } else {
                    try db.execute(sql: "UPDATE message SET edit_count = edit_count + 1 WHERE id = ?", arguments: [id])
                }
                if !fromMe {
                    try db.execute(
                        sql: "INSERT INTO message_evidence (message_id, seq, author_device, evidence, keep_until) VALUES (?, ?, ?, ?, ?)",
                        arguments: [id, Int64(fields.seq), fields.senderDevice.uuidString, evidence, Int64(now + 30 * MessagesRules.dayMs)]
                    )
                }
                result.changed = true

            case .editCard(let targetClient, let card):
                guard let message = try target(targetClient, author: fields.senderAccount) else { return result }
                let id: Int64 = message["id"]
                // Once per target, within 24 h, only a card with nothing but its address.
                let row = try Row.fetchOne(db, sql: "SELECT card_url, card_title, card_caption, card_author, card_data FROM message WHERE id = ?", arguments: [id])
                guard (message["kind"] as Int64) == StoredMessageKind.card.rawValue, let row, (row["card_url"] as String?) == card.url,
                      (row["card_title"] as String?) == nil, (row["card_caption"] as String?) == nil, (row["card_author"] as String?) == nil,
                      header.senderTs - min(header.senderTs, UInt64(message["sent_at"] as Int64)) <= MessagesRules.cardDataWindowMs
                else { return result }
                let extras = StoredCardData(
                    handle: card.handle, video: card.video, durationMs: card.durationMs,
                    imageAspect: card.image.flatMap { $0.h > 0 ? Double($0.w) / Double($0.h) : nil }, thumb: card.image?.thumb
                )
                try db.execute(
                    sql: "UPDATE message SET card_title = ?, card_caption = ?, card_author = ?, card_data = ? WHERE id = ?",
                    arguments: [card.title, card.caption, card.author, try? JSONEncoder().encode(extras), id]
                )
                if !fromMe {
                    result.image = card.image.map { (id, $0) }
                    try db.execute(
                        sql: "INSERT INTO message_evidence (message_id, seq, author_device, evidence, keep_until) VALUES (?, ?, ?, ?, ?)",
                        arguments: [id, Int64(fields.seq), fields.senderDevice.uuidString, evidence, Int64(now + 30 * MessagesRules.dayMs)]
                    )
                }
                result.changed = true

            case .unsend(let targetClient, _, _):
                guard let message = try target(targetClient, author: fields.senderAccount) else {
                    try park(targetClient, author: fields.senderAccount)
                    return result
                }
                let sentAt = UInt64(message["sent_at"] as Int64)
                guard header.senderTs - min(header.senderTs, sentAt) <= MessagesRules.unsendWindowMs else { return result }
                try Self.eraseMessage(message["id"], in: db)
                result.erased = true
                try db.execute(sql: "DELETE FROM outbox WHERE client_id = ?", arguments: [fields.clientID.bytes])
                try Self.recountUnread(conversationID, in: db)
                result.changed = true

            case .receipt(let state, let targets):
                // Receipts are about this account's own messages.
                guard !fromMe else { return result }
                let me = try db.contactID(own.account, nowMs: now)
                for client in targets {
                    try db.execute(
                        sql: "UPDATE message SET delivered = 1, read = max(read, ?) WHERE conversation_id = ? AND author_id = ? AND client_id = ?",
                        arguments: [state == .read ? 1 : 0, conversationID, me, client.bytes]
                    )
                }
                result.changed = true

            case .profile(let name, _):
                guard !fromMe else { return result }
                try db.execute(sql: "UPDATE contact SET display_name = ? WHERE id = ?", arguments: [name.isEmpty ? nil : name, author])
                result.changed = true

            case .groupMeta(_, let name, _):
                try db.execute(sql: "UPDATE conversation SET title = ? WHERE id = ?", arguments: [name.isEmpty ? nil : name, conversationID])
                // The new name is also a line in the conversation, where it happened (a `system`
                // row: never unread, never the list's preview).
                if try target(fields.clientID, author: fields.senderAccount) == nil {
                    try db.execute(
                        sql: """
                            INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind,
                              state, card_data)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                        arguments: [
                            conversationID, author, fields.clientID.bytes, Int64(fields.seq), Int64(fields.seq), Int64(header.membershipVersion),
                            Int64(header.senderTs), Int64(fields.at), StoredMessageKind.system.rawValue,
                            (fromMe ? StoredMessageState.sent : StoredMessageState.received).rawValue,
                            try JSONEncoder().encode(StoredNotice(renamed: name)),
                        ]
                    )
                }
                result.changed = true

            case .sync(let op):
                guard fromMe, !fromThisDevice else { return result }
                switch op {
                case .prefs(let readReceipts):
                    try db.execute(sql: "UPDATE account SET read_receipts = ? WHERE id = 1", arguments: [readReceipts])
                case .deleteConversation(let target, let throughSeq):
                    if let id = try db.conversationRowID(target) {
                        try db.execute(sql: "UPDATE conversation SET cleared_seq = max(cleared_seq, ?) WHERE id = ?", arguments: [Int64(throughSeq), id])
                        try db.execute(sql: "DELETE FROM message WHERE conversation_id = ? AND seq IS NOT NULL AND seq <= ?", arguments: [id, Int64(throughSeq)])
                        try Self.recountUnread(id, in: db)
                    }
                case .markUnread(let target, let unread):
                    try db.execute(sql: "UPDATE conversation SET marked_unread = ? WHERE server_id = ?", arguments: [unread, target.uuidString])
                }
                result.changed = true

            case .resendRequest, .resend, .typing:
                break
            }
            return result
        }

        if let sender = result.deliveredTo {
            pendingDelivered[fields.conversationID, default: [:]][sender, default: []].append(fields.clientID)
        }
        if let metFrom = result.metFrom, let n = metN { await noteScan(n: n, from: metFrom, conversation: fields.conversationID) }
        if let (messageID, ref) = result.image { fetchCardImage(messageID: messageID, ref: ref, conversation: fields.conversationID) }
        if result.readNow { await sendReadPosition(fields.conversationID) }
        if result.wake { wakeOutbox() }
        if result.erased { await sweepAttachmentFiles() }
        await applyParked(result.parked, conversation: fields.conversationID)
    }

    /// Effects that waited for their message: each is opened again as if it had just come, and
    /// leaves the parked table only once it is applied, so a quit in between loses nothing.
    func applyParked(_ effects: [ParkedEffect], conversation: ID16) async {
        guard let store else { return }
        for parked in effects {
            let id = parked.id
            if let (headerBytes, rest) = SignedBlob.decode(parked.bytes), let (bodyBytes, sig) = SignedBlob.decode(rest),
               let h = try? EnvelopeHeader(parsing: headerBytes), let parsed = try? Body.parse(bodyBytes) {
                let p = EnvelopePlaintext(header: h, headerBytes: headerBytes, body: bodyBytes, sig: sig, bucket: MessagesRules.paddingBuckets[0])
                let again = OpenedEnvelope(plaintext: p, body: parsed, notify: h.notify)
                // Its queue row is long committed: only the effect runs (the heldID path skips the cursor).
                do {
                    try await applyBody(
                        again, fields: Wire.EnvelopeFields(q: 0, seq: parked.seq, at: h.senderTs, conversationID: conversation, header: h), heldID: -1
                    )
                } catch { continue }
            }
            _ = try? await store.write { db in try db.execute(sql: "DELETE FROM pending_effect WHERE id = ?", arguments: [id]) }
        }
    }

    /// Parked effects whose message is already here (the app quit between the two): applied now.
    func resumeParked() async {
        guard let store else { return }
        let rows = (try? await store.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT p.id, p.effect, p.seq, c.server_id FROM pending_effect p JOIN conversation c ON c.id = p.conversation_id
                    WHERE EXISTS (SELECT 1 FROM message m WHERE m.conversation_id = p.conversation_id
                      AND m.author_id = p.target_author_id AND m.client_id = p.target_client_id)
                    ORDER BY p.seq
                    """
            ).map { (ParkedEffect(id: $0["id"], bytes: $0["effect"], seq: UInt64($0["seq"] as Int64)), $0["server_id"] as String) }
        }) ?? []
        for (effect, conversation) in rows {
            guard let id = ID16(uuidString: conversation) else { continue }
            await applyParked([effect], conversation: id)
        }
    }

    /// Unsend removes the picture's file with its row: files no attachment row names are deleted.
    func sweepAttachmentFiles() async {
        guard let store, let directory = store.directory?.appending(path: "Attachments") else { return }
        guard let names = try? await store.read({ db in try String.fetchSet(db, sql: "SELECT file_name FROM attachment WHERE file_name IS NOT NULL") })
        else { return }
        let fm = FileManager.default
        for file in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where !names.contains(file) && !file.hasPrefix(".") {
            let url = directory.appending(path: file)
            // A file just written may not have its row yet (an upload or download in progress).
            let written = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
            if Date().timeIntervalSince(written) > 60 { try? fm.removeItem(at: url) }
        }
    }

    struct ParkedEffect: Sendable {
        let id: Int64
        let bytes: Data
        let seq: UInt64
    }

    struct ApplyResult: Sendable {
        var changed = false
        var deliveredTo: ID16?
        var metFrom: ID16?
        var readNow = false
        var parked: [ParkedEffect] = []
        var wake = false
        var erased = false
        var image: (Int64, AttachmentRef)?
    }

    /// A new message's effect on its conversation row: order, time, preview, unread. A message at
    /// or below the read position (the account read past it on another device first) is not unread.
    nonisolated static func bumpConversation(_ id: Int64, seq: UInt64, at: UInt64, unread: Bool, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE conversation SET unread_count = unread_count + CASE WHEN ? AND ? > read_seq THEN 1 ELSE 0 END,
                  last_seq = max(last_seq, ?), last_activity_at = max(last_activity_at, ?) WHERE id = ?
                """,
            arguments: [unread, Int64(seq), Int64(seq), Int64(at), id]
        )
    }

    nonisolated static func recountUnread(_ id: Int64, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE conversation SET unread_count = (
                  SELECT count(*) FROM message m WHERE m.conversation_id = conversation.id AND m.counted = 1 AND m.state = 3
                    AND m.seq > conversation.read_seq
                ) WHERE id = ?
                """,
            arguments: [id]
        )
    }

    /// Unsend: the text leaves the file (S10.4, `secure_delete`), the row stays as "Message unsent".
    nonisolated static func eraseMessage(_ id: Int64, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE message SET state = 4, body = NULL, card_url = NULL, card_title = NULL, card_caption = NULL, card_author = NULL,
                  card_data = NULL, reply_to_id = NULL, reply_to_author_id = NULL, reply_to_client_id = NULL, counted = 0 WHERE id = ?
                """,
            arguments: [id]
        )
        try db.execute(sql: "DELETE FROM reaction WHERE message_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM message_edit WHERE message_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM message_evidence WHERE message_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM attachment WHERE message_id = ?", arguments: [id])
    }

    /// Delete on this account: every message goes; replay keys and `cleared_seq` keep them gone.
    nonisolated static func clearConversation(_ id: Int64, in db: Database) throws {
        try db.execute(sql: "UPDATE conversation SET cleared_seq = max(cleared_seq, last_seq, ingest_seq), unread_count = 0 WHERE id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM message WHERE conversation_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM outbox WHERE conversation_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM draft WHERE conversation_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM pending_effect WHERE conversation_id = ?", arguments: [id])
    }
}
