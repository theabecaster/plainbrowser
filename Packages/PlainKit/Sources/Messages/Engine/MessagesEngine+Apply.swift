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

    /// `heldID`: nil for a queue row, a held envelope's id, or -1 for a parked effect applied
    /// again. `history`: a record from the account's history log (no queue, no receipts).
    func applyBody(_ opened: OpenedEnvelope, fields: Wire.EnvelopeFields, heldID: Int64?, history: HistoryApply? = nil) async throws {
        guard let store, let own else { return }
        let now = nowMs
        let header = opened.header
        // On screen only while Plain is active: a message a background send's queue read takes
        // is not read by anyone yet.
        let visible = active && visibleConversation == fields.conversationID
        let metN = BodyEncoder.metNonce(opened.plaintext.body)
        let evidence = SignedBlob.encode(opened.plaintext.headerBytes, SignedBlob.encode(opened.plaintext.body, opened.plaintext.sig))
        let notify = opened.notify
        let body = opened.body
        // What this device accepted goes to the account's history log, once (§9C); a record read
        // from the log is not written again.
        let record = history == nil && heldID != -1 ? historyRecord(opened, fields: fields) : nil

        let result = try await store.write { db -> ApplyResult in
            var result = ApplyResult()
            defer { _ = result }
            // Step 11: the replay record commits with the effect.
            try db.execute(
                sql: "INSERT OR IGNORE INTO replay (sender_account, sender_device, client_id, sent_at) VALUES (?, ?, ?, ?)",
                arguments: [fields.senderAccount.uuidString, fields.senderDevice.uuidString, fields.clientID.bytes, Int64(header.senderTs)]
            )
            // R1: a record already there is a duplicate, whoever checked first: no other effect.
            // The replay key claims the effect: the queue and the history log may bring the same
            // envelope at once, and only the first applies it (a parked effect applied again
            // already holds its key).
            let claimed = db.changesCount > 0 || heldID == -1
            if let history {
                // Not `ingest_seq`: that is the queue's own place, which a membership chain read
                // back from the store trusts (a record from the log moving it would make later
                // queue rows look old). `last_seq` follows the message.
                try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [history.recordID])
            } else if let heldID {
                try db.execute(sql: "DELETE FROM held_envelope WHERE id = ?", arguments: [heldID])
            } else {
                try Self.noteIngest(fields.conversationID, seq: fields.seq, in: db)
                try self.commitQueue(fields.q, in: db)
            }
            if let record {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)", arguments: [record.id, record.plain, Int64(now)]
                )
                try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [record.id])
                result.recorded = true
            }
            guard claimed else { return result }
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
                    db,
                    sql: """
                        SELECT id, state, kind, sent_at, edit_count, last_effect_seq, snapshot_seq, body, seq, author_device FROM message
                        WHERE conversation_id = ? AND author_id = ? AND client_id = ?
                        """,
                    arguments: [conversationID, contact, client.bytes]
                )
            }

            // The log records whose words concern a message (its edits): forgotten with it.
            func noteRef(_ targetClient: ID16, author targetAuthor: ID16) throws {
                guard let id = record?.id ?? history?.recordID else { return }
                try db.execute(
                    sql: "INSERT OR IGNORE INTO history_ref (target, record_id) VALUES (?, ?)",
                    arguments: [Self.historyTarget(fields.conversationID, targetAuthor, targetClient), id]
                )
            }

            // An edit of a message already unsent keeps no words in the log.
            func dropIfUnsent(_ message: Row) throws -> Bool {
                guard (message["state"] as Int64) == StoredMessageState.unsent.rawValue else { return false }
                if let id = record?.id {
                    try db.execute(sql: "DELETE FROM history_out WHERE record_id = ?", arguments: [id])
                    try db.execute(sql: "INSERT OR IGNORE INTO history_forget (record_id) VALUES (?)", arguments: [id])
                    result.wake = true
                }
                return true
            }

            func park(_ targetClient: ID16, author targetAuthor: ID16) throws {
                let contact = try db.contactID(targetAuthor, nowMs: now)
                try db.execute(
                    sql: """
                        INSERT INTO pending_effect (conversation_id, target_author_id, target_client_id, seq, sent_at, effect, parked_at)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [conversationID, contact, targetClient.bytes, Int64(fields.seq), Int64(header.senderTs), evidence, Int64(now)]
                )
            }

            switch body {
            case .text, .card, .media, .unknown:
                if metN != nil {
                    // `met` shows as nothing (share-profile §5.4).
                    result.metFrom = fromMe || history != nil ? nil : fields.senderAccount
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
                if let existing, (existing["kind"] as Int64) == StoredMessageKind.undecryptable.rawValue, kind != .undecryptable {
                    // A placeholder this device could not open, filled from another device's copy
                    // (the history log): the words arrive where the bubble already stands.
                    try db.execute(
                        sql: """
                            UPDATE message SET kind = ?, body = ?, card_url = ?, card_title = ?, card_caption = ?, card_author = ?, card_data = ?,
                              sent_at = ?, membership_version = ?, author_device = ? WHERE id = ?
                            """,
                        arguments: [
                            kind.rawValue, text, card?.url, card?.title, card?.caption, card?.author, cardExtras.flatMap { try? JSONEncoder().encode($0) },
                            Int64(header.senderTs), Int64(header.membershipVersion), fields.senderDevice.uuidString, existing["id"] as Int64,
                        ]
                    )
                    try db.execute(
                        sql: "DELETE FROM receive_failure WHERE sender_account = ? AND sender_device = ? AND client_id = ?",
                        arguments: [fields.senderAccount.uuidString, fields.senderDevice.uuidString, fields.clientID.bytes]
                    )
                    result.changed = true
                    return result
                }
                if let existing {
                    // The own message's self copy, or a repeat: only its place becomes known.
                    let id: Int64 = existing["id"]
                    if (existing["author_device"] as String?) == nil {
                        try db.execute(sql: "UPDATE message SET author_device = ? WHERE id = ?", arguments: [fields.senderDevice.uuidString, id])
                    }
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
                // The self copy of a copy this account sent to someone a message left out: the
                // message is already here under its own id.
                if fromMe, try db.int("SELECT 1 FROM message_exclusion WHERE copy_client_id = ?", [fields.clientID.bytes]) != nil {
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
                // Others' messages count toward unread, from the queue or the log alike. One from
                // the log is unread only past the account's read position, the same on every
                // device; the history pass recounts once it has that position (§4.4).
                let counts = !fromMe
                try db.execute(
                    sql: """
                        INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state,
                          body, card_url, card_title, card_caption, card_author, card_data, reply_to_id, reply_to_author_id, reply_to_client_id,
                          notify, mentions_me, counted, author_device)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        conversationID, author, fields.clientID.bytes, Int64(fields.seq), Int64(fields.seq), Int64(header.membershipVersion),
                        Int64(header.senderTs), Int64(fields.at), kind.rawValue,
                        (fromMe ? StoredMessageState.sent : StoredMessageState.received).rawValue,
                        text, card?.url, card?.title, card?.caption, card?.author, cardExtras.flatMap { try? JSONEncoder().encode($0) },
                        replyID, replyAuthor, header.reply?.clientID.bytes, Int64(notify.rawValue), notify == .ping && counts, counts,
                        fields.senderDevice.uuidString,
                    ]
                )
                let messageID = db.lastInsertedRowID
                if !fromMe {
                    try db.execute(
                        sql: "INSERT INTO message_evidence (message_id, seq, author_device, evidence, keep_until) VALUES (?, ?, ?, ?, ?)",
                        arguments: [messageID, Int64(fields.seq), fields.senderDevice.uuidString, evidence, Int64(now + 30 * MessagesRules.dayMs)]
                    )
                    result.deliveredTo = history == nil ? fields.senderAccount : nil
                    result.image = card?.image.map { (messageID, $0) }
                }
                // A new message brings a deleted conversation back, without what was cleared.
                try db.execute(sql: "UPDATE conversation SET state = 0 WHERE id = ? AND state = 3", arguments: [conversationID])
                // A message the conversation shows on screen is read as it lands: its read position
                // moves with its `read` receipt at the end of the batch (`flushReceipts`), in one
                // transaction, so a quit in between leaves it unread, never read without a receipt
                // (review N2). One from the log counts by the account's read position: the history
                // pass reads it, then recounts (`recountRestored`).
                try Self.bumpConversation(conversationID, seq: fields.seq, at: fields.at, unread: counts && history == nil, in: db)
                if !fromMe, visible, history == nil { result.readNow = true }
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
                try noteRef(targetClient, author: fields.senderAccount)
                // Only the target's author edits it (the target is looked up under the sender).
                guard let message = try target(targetClient, author: fields.senderAccount) else {
                    try park(targetClient, author: fields.senderAccount)
                    return result
                }
                let id: Int64 = message["id"]
                if try dropIfUnsent(message) { return result }
                if fromThisDevice {
                    // Applied when it was sent; the copy only gives it its place.
                    try db.execute(sql: "UPDATE message SET last_effect_seq = max(last_effect_seq, ?) WHERE id = ?", arguments: [Int64(fields.seq), id])
                    try db.execute(sql: "DELETE FROM outbox WHERE client_id = ?", arguments: [fields.clientID.bytes])
                    return result
                }
                let sentAt = UInt64(message["sent_at"] as Int64)
                let count: Int64 = message["edit_count"]
                // A message restored from a snapshot already holds the edits up to its effect seq.
                guard Int64(fields.seq) > (message["snapshot_seq"] as Int64) else { return result }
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
                try noteRef(targetClient, author: fields.senderAccount)
                guard let message = try target(targetClient, author: fields.senderAccount) else {
                    try park(targetClient, author: fields.senderAccount)
                    return result
                }
                let id: Int64 = message["id"]
                if try dropIfUnsent(message) { return result }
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

            case .unsend(let targetClient, let targetSeq, _):
                guard let message = try target(targetClient, author: fields.senderAccount) else {
                    if history != nil, targetSeq > UInt64(conversation["cleared_seq"] as Int64) {
                        // From the log, whose copy of the target was forgotten: the bubble stands
                        // as "Message unsent" at the target's place, as on the devices that saw it.
                        try db.execute(
                            sql: """
                                INSERT OR IGNORE INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at,
                                  server_at, kind, state)
                                VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?)
                                """,
                            arguments: [
                                conversationID, author, targetClient.bytes, Int64(targetSeq), Int64(targetSeq),
                                Int64(Identifiers.clientIDTimestamp(targetClient) ?? header.senderTs), Int64(fields.at),
                                StoredMessageKind.text.rawValue, StoredMessageState.unsent.rawValue,
                            ]
                        )
                        try Self.bumpConversation(conversationID, seq: targetSeq, at: fields.at, unread: false, in: db)
                        result.changed = true
                        return result
                    }
                    try park(targetClient, author: fields.senderAccount)
                    return result
                }
                let sentAt = UInt64(message["sent_at"] as Int64)
                guard header.senderTs - min(header.senderTs, sentAt) <= MessagesRules.unsendWindowMs else { return result }
                // Its words leave the account's history log too (§4.3a).
                result.forget.append(ForgetTarget(
                    conversation: fields.conversationID, seq: (message["seq"] as Int64?).map { UInt64($0) }, author: fields.senderAccount,
                    device: (message["author_device"] as String?).flatMap(ID16.init(uuidString:)), client: targetClient
                ))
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
                    // From the log, a receipt can come before its message: it waits for it.
                    if history != nil, heldID != -1, try db.int(
                        "SELECT 1 FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?", [conversationID, me, client.bytes]
                    ) == nil {
                        try park(client, author: own.account)
                        continue
                    }
                    try db.execute(
                        // An unsent message keeps no receipts: the same on every device, whenever
                        // its receipts came.
                        sql: "UPDATE message SET delivered = 1, read = max(read, ?) WHERE conversation_id = ? AND author_id = ? AND client_id = ? AND state != 4",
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
                    // An older Plain's switch; the account's settings record decides once read.
                    if try db.engineValue("settings.restored") == nil {
                        try db.execute(sql: "UPDATE account SET read_receipts = ? WHERE id = 1", arguments: [readReceipts])
                    }
                case .deleteConversation(let target, let throughSeq):
                    if let id = try db.conversationRowID(target) {
                        // The chat leaves the list here too, exactly as the settings record's
                        // `cleared` does (`applySettings`): whichever of the two reaches this phone
                        // first, the other then finds it cleared and changes nothing.
                        if let row = try Row.fetchOne(db, sql: "SELECT cleared_seq, last_seq FROM conversation WHERE id = ?", arguments: [id]),
                           UInt64(row["cleared_seq"] as Int64) < throughSeq, UInt64(row["last_seq"] as Int64) <= throughSeq {
                            try db.execute(sql: "UPDATE conversation SET state = 3, unread_count = 0 WHERE id = ? AND state IN (0, 1)", arguments: [id])
                        }
                        result.forget += try Self.forgetTargets(id, server: target, through: throughSeq, in: db)
                        try db.execute(sql: "UPDATE conversation SET cleared_seq = max(cleared_seq, ?) WHERE id = ?", arguments: [Int64(throughSeq), id])
                        try db.execute(sql: "DELETE FROM message WHERE conversation_id = ? AND seq IS NOT NULL AND seq <= ?", arguments: [id, Int64(throughSeq)])
                        try Self.clearKeyNotices(id, through: Int64(throughSeq), in: db)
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

        if !result.forget.isEmpty { await forget(result.forget) }
        if let sender = result.deliveredTo {
            pendingDelivered[fields.conversationID, default: [:]][sender, default: []].append(fields.clientID)
            // Read as it landed in the conversation on screen: `read` goes with the batch's
            // receipts, one per sender (review N2).
            if result.readNow {
                pendingRead[fields.conversationID, default: [:]][sender, default: []].append(ReadTarget(client: fields.clientID, seq: fields.seq))
            }
        }
        if let metFrom = result.metFrom, let n = metN { await noteScan(n: n, from: metFrom, conversation: fields.conversationID) }
        if let (messageID, ref) = result.image { fetchCardImage(messageID: messageID, ref: ref, conversation: fields.conversationID) }
        // A held message released outside a queue batch (an Accept) is read now.
        if result.readNow, heldID != nil { await flushReceipts() }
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

    /// A message's key in `history_ref`: conversation, author, client id.
    nonisolated static func historyTarget(_ conversation: ID16, _ author: ID16, _ client: ID16) -> Data {
        conversation.bytes + author.bytes + client.bytes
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
        /// Written to `history_out`: the uploader runs after the batch.
        var recorded = false
        var forget: [ForgetTarget] = []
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
                  card_data = NULL, reply_to_id = NULL, reply_to_author_id = NULL, reply_to_client_id = NULL, counted = 0,
                  delivered = 0, read = 0, edit_count = 0, edited_at = NULL WHERE id = ?
                """,
            arguments: [id]
        )
        try db.execute(sql: "DELETE FROM reaction WHERE message_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM message_edit WHERE message_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM message_evidence WHERE message_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM attachment WHERE message_id = ?", arguments: [id])
        // What was kept to copy to someone the message left out goes with it.
        try db.execute(sql: "UPDATE message_exclusion SET content = NULL, delivered = 1 WHERE message_id = ?", arguments: [id])
    }

    /// Delete on this account: every message goes; replay keys and `cleared_seq` keep them gone.
    nonisolated static func clearConversation(_ id: Int64, in db: Database) throws {
        try db.execute(sql: "UPDATE conversation SET cleared_seq = max(cleared_seq, last_seq, ingest_seq), unread_count = 0 WHERE id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM message WHERE conversation_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM outbox WHERE conversation_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM draft WHERE conversation_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM pending_effect WHERE conversation_id = ?", arguments: [id])
        try clearKeyNotices(id, through: db.int("SELECT cleared_seq FROM conversation WHERE id = ?", [id]) ?? Int64.max, in: db)
    }
}
