import BrowserCore
import Foundation
import MessagesCore
import PerfSignposts
import PlainSQLite

// What an accepted envelope does to the store (docs/messages-storage.md §6 "Receiving";
// `ConversationLedger`): the message or the effect, its replay record and the queue cursor, in one
// transaction.
extension MessagesEngine {
    struct ApplyContext: Sendable {
        let own: OwnIdentity
        let ownShownName: String?
        let now: UInt64
        let waits: String
        let keys: AccountData.Keys?
        let countdownAccountTag: String?
        let plainTeam: ID16?
        let plainTeamKey: Data?
        /// A delete of the help chat moves the help log's turn in the delete's transaction
        /// (`TeamLogGate.chatDeleted`).
        let teamLogGate: TeamLogGate?

        init(
            own: OwnIdentity,
            ownShownName: String?,
            now: UInt64,
            waits: String,
            keys: AccountData.Keys?,
            countdownAccountTag: String? = nil,
            plainTeam: ID16?,
            plainTeamKey: Data?,
            teamLogGate: TeamLogGate?
        ) {
            self.own = own
            self.ownShownName = ownShownName
            self.now = now
            self.waits = waits
            self.keys = keys
            self.countdownAccountTag = countdownAccountTag
            self.plainTeam = plainTeam
            self.plainTeamKey = plainTeamKey
            self.teamLogGate = teamLogGate
        }
    }

    struct PreparedApply: Sendable {
        let fields: Wire.EnvelopeFields
        let body: Body
        let heldID: Int64?
        let metN: String?
        let write: @Sendable (Database) throws -> ApplyResult
    }

    func apply(_ opened: OpenedEnvelope, row: Wire.EnvelopeRow) async throws {
        try await applyBody(opened, fields: Wire.EnvelopeFields(row), heldID: nil)
    }

    /// `heldID`: nil for a queue row, a held envelope's id, -1 for a parked effect applied again, or
    /// `recoveredID` for the original inside an answer. `history`: a record from the account's history log (no queue, no receipts).
    /// `replayTarget`: for a parked effect, the client id of the message it waited for.
    func applyBody(
        _ opened: OpenedEnvelope, fields: Wire.EnvelopeFields, heldID: Int64?, history: HistoryApply? = nil,
        keys preloadedKeys: AccountData.Keys? = nil, replayTarget: Data? = nil
    ) async throws {
        guard let store, let prepared = prepareApplyBody(
            opened, fields: fields, heldID: heldID, history: history, keys: preloadedKeys, replayTarget: replayTarget
        ) else { return }
        let isRow = heldID == nil && history == nil
        let recovered: Recovered? = if case .resend(let original) = opened.body, history == nil { try await recover(original, from: opened.header) } else { nil }
        let (result, taken) = try await store.write { db -> (ApplyResult, [(PreparedApply, ApplyResult)]) in
            if isRow { try self.checkQueuePosition() }
            return (try prepared.write(db), try recovered.map { try Self.takeIn($0, in: db) } ?? [])
        }
        await finishApplyBody(prepared, result: result, emitCommitted: true)
        for (one, result) in taken { await finishApplyBody(one, result: result, emitCommitted: true) }
    }

    func applyContext(own: OwnIdentity, keys: AccountData.Keys?, countdownAccountTag: String?) -> ApplyContext {
        ApplyContext(
            own: own, ownShownName: ownShownName, now: nowMs, waits: waitsSQL(), keys: keys, countdownAccountTag: countdownAccountTag,
            plainTeam: config.plainTeam, plainTeamKey: config.plainTeamKey, teamLogGate: teamLogGate
        )
    }

    /// The database write of `applyBody`, so callers can combine local-only rows into one
    /// transaction and run `finishApplyBody` after the commit.
    func prepareApplyBody(
        _ opened: OpenedEnvelope, fields: Wire.EnvelopeFields, heldID: Int64?, history: HistoryApply? = nil,
        keys preloadedKeys: AccountData.Keys? = nil, countdownAccountTag preloadedCountdownTag: String?? = nil,
        replayTarget: Data? = nil
    ) -> PreparedApply? {
        guard let s = scope, s.store != nil, let own = s.own else { return nil }
        let tag: String? = if let preloadedCountdownTag {
            preloadedCountdownTag
        } else {
            CountdownAccountTag.make(account: own.account, readingFrom: config.secrets)
        }
        let context = applyContext(own: own, keys: preloadedKeys ?? accountDataKeys(), countdownAccountTag: tag)
        return Self.makePreparedApply(opened, fields: fields, heldID: heldID, history: history, context: context, replayTarget: replayTarget)
    }

    /// Someone else's new group name or photo keeps its signed envelope for 30 days, on its line: a
    /// report of it sends it (docs/messages-moderation.md §5.1). The line's row is the message the
    /// report sheet chooses.
    nonisolated static func keepNoticeEvidence(
        _ row: Int64, fromMe: Bool, fields: Wire.EnvelopeFields, evidence: Data, now: UInt64, in db: Database
    ) throws {
        guard !fromMe else { return }
        try db.execute(
            sql: "INSERT INTO message_evidence (message_id, seq, author_device, evidence, keep_until) VALUES (?, ?, ?, ?, ?)",
            arguments: [row, Int64(fields.seq), fields.senderDevice.uuidString, evidence, Int64(now + 30 * MessagesRules.dayMs)]
        )
    }

    nonisolated static func makePreparedApply(
        _ opened: OpenedEnvelope, fields: Wire.EnvelopeFields, heldID: Int64?, history: HistoryApply? = nil,
        context: ApplyContext, replayTarget: Data? = nil
    ) -> PreparedApply {
        let own = context.own
        let now = context.now
        let header = opened.header
        let metN: String? = if case .unknown(kind: "met") = opened.body { BodyEncoder.metNonce(opened.plaintext.body) } else { nil }
        let evidence = SignedBlob.encode(opened.plaintext.headerBytes, SignedBlob.encode(opened.plaintext.body, opened.plaintext.sig))
        let notify = opened.notify
        let body = opened.body
        let plainTeam = context.plainTeam
        let plainTeamKey = context.plainTeamKey
        /// The sender is Plain Team with the shipped key, read in the transaction.
        @Sendable func isTrustedPlainTeam(_ db: Database) throws -> Bool {
            guard let plainTeam, let plainTeamKey, fields.senderAccount == plainTeam else { return false }
            return try Data.fetchOne(db, sql: "SELECT account_key FROM contact WHERE account_id = ?", arguments: [plainTeam.uuidString]) == plainTeamKey
        }
        // What this device accepted goes to the account's history log, once (protocol §9C); a
        // record read from the log is not written again.
        let keys = context.keys
        let isTeamAnswer = if case .unknown(TeamBodies.answerKind) = body { true } else { false }
        let record = history == nil && heldID != -1 && !isTeamAnswer ? Self.historyRecord(opened, fields: fields, keys: keys) : nil
        // Whether the `team` mark is honoured is decided when it shows: the account key must still
        // be the shipped one.
        let candidateMark: String? = if case .text = body, let team = plainTeam, fields.senderAccount == team,
            let mark = TeamMark.of(textBody: opened.plaintext.body), let data = try? JSONEncoder().encode(mark) {
            String(decoding: data, as: UTF8.self)
        } else { nil }
        let waits = context.waits
        let received = ReceivedMentions(opened, own: own, ownName: context.ownShownName)
        let countdownAccountTag = context.countdownAccountTag

        @Sendable func effect(_ db: Database) throws -> ApplyResult {
            var result = ApplyResult()
            defer { _ = result }
            // R1: the replay record commits with the effect and claims it. The queue and the
            // history log may bring the same envelope at once, and only the first applies it (a
            // parked effect applied again already holds its key).
            try db.execute(
                sql: "INSERT OR IGNORE INTO replay (sender_account, sender_device, client_id, sent_at) VALUES (?, ?, ?, ?)",
                arguments: [fields.senderAccount.uuidString, fields.senderDevice.uuidString, fields.clientID.bytes, Int64(header.senderTs)]
            )
            let fresh = db.changesCount > 0 || heldID == -1
            let waited = fields.senderAccount == own.account ? try Self.takeUnanswered(fields.clientID, in: db) : nil
            let claimed = fresh || waited?.unsent == true
            if let history {
                // Not `ingest_seq`: that is the queue's own place, which a membership chain read
                // back from the store trusts (a record from the log moving it would make later
                // queue rows look old). `last_seq` follows the message.
                try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [history.recordID])
            } else if let heldID {
                try db.execute(sql: "DELETE FROM held_envelope WHERE id = ?", arguments: [heldID])
            } else {
                try Self.noteIngest(fields.conversationID, seq: fields.seq, in: db)
                try Self.commitQueue(fields.q, in: db)
            }
            try Self.noteAbilities(
                body, opened.plaintext.body, header: header, own: own, isLive: history == nil && heldID == nil, nowMs: now, in: db
            )
            let conversation = try Row.fetchOne(
                db, sql: "SELECT id, state, cleared_seq, kind FROM conversation WHERE server_id = ?", arguments: [fields.conversationID.uuidString]
            )
            // Said up to the account's delete of the chat: nothing of it is kept.
            let isCovered = conversation.map { fields.seq <= UInt64(max(0, $0["cleared_seq"] as Int64)) } ?? false
            // A word about a group's name or photo for a chat this account deleted or is no longer
            // in is ignored whole: not kept for the history log either (a photo's record carries
            // its key).
            var ignored = false
            if case .groupMeta = body, let conversation {
                let state: Int64 = conversation["state"]
                // Also one from before a delete, or before this account was taken out, that only
                // arrives now (it waited for a key): what went stays away.
                if try state == StoredConversationState.deleted.rawValue || state == StoredConversationState.left.rawValue || isCovered
                    || Self.wasOut(after: fields.seq, of: conversation["id"], own: own.account, in: db) {
                    ignored = true
                    // Its record leaves the history log too: another phone of the account may have
                    // kept it before it knew.
                    if let id = record?.id ?? history?.recordID {
                        try db.execute(sql: "DELETE FROM history_out WHERE record_id = ?", arguments: [id])
                        try db.execute(sql: "INSERT OR IGNORE INTO history_forget (record_id) VALUES (?)", arguments: [id])
                        result.forgot = true
                    }
                }
            }
            if let record, !ignored, !isCovered {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)", arguments: [record.id, record.plain, Int64(now)]
                )
                try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [record.id])
                result.recorded = true
            }
            guard claimed, !ignored else { return result }
            guard let conversation else {
                // Another phone of the account deleted a chat that is not here.
                if case .sync(.deleteConversation(let target, let through, let deleteID)) = body, fields.senderAccount == own.account,
                   try db.conversationRowID(target) == nil {
                    result.wipes = try Self.noteDeleteOfAbsentChat(target, deleteID?.uuidString, through: through, in: db)
                }
                return result
            }
            let conversationID: Int64 = conversation["id"]
            // The copy of an unsent message: the unsend follows it, from a chat deleted on another
            // device too, and its words stay away. A place with its `seq` has had its unsend.
            if let waited, waited.unsent {
                result.forget.append(ForgetTarget(
                    conversation: fields.conversationID, seq: fields.seq, author: fields.senderAccount, device: fields.senderDevice,
                    client: fields.clientID
                ))
                let row = try Row.fetchOne(
                    db, sql: "SELECT id, state, seq FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?",
                    arguments: [conversationID, try db.contactID(fields.senderAccount, nowMs: now), fields.clientID.bytes]
                )
                if let row {
                    if (row["state"] as Int64) == StoredMessageState.unsent.rawValue, (row["seq"] as Int64?) != nil { return result }
                    let id: Int64 = row["id"]
                    try db.execute(
                        sql: "UPDATE message SET seq = ?, sort_key = ?, server_at = ? WHERE id = ?",
                        arguments: [Int64(fields.seq), Int64(fields.seq), Int64(fields.at), id]
                    )
                    try Self.eraseMessage(id, in: db)
                    try db.execute(sql: "DELETE FROM outbox WHERE message_id = ? AND kind IN (0, 1, 3)", arguments: [id])
                    try Self.bumpConversation(conversationID, seq: fields.seq, unread: false, in: db)
                    result.changed = true
                }
                var content = OutboxContent(
                    body: BodyEncoder.unsend(target: fields.clientID, targetSeq: fields.seq),
                    envelopeClass: EnvelopeClass.control.rawValue, audience: .members, retractSeq: fields.seq
                )
                if waited.countdown {
                    content.countdownChange = .init(
                        key: CountdownBody.key(conversation: fields.conversationID, sender: fields.senderAccount, clientID: fields.clientID), unsend: true
                    )
                }
                try Self.enqueue(
                    content, kind: .unsend, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: conversationID,
                    messageID: row.map { $0["id"] as Int64 }, nowMs: now, in: db
                )
                result.wake = true
                return result
            }
            // A deleted conversation keeps old messages from returning (R4).
            if isCovered { return result }
            let author = try db.contactID(fields.senderAccount, nowMs: now)
            let fromMe = fields.senderAccount == own.account
            let fromThisDevice = fromMe && fields.senderDevice == own.device
            // A message the other member wrote in a DM is their accept, signed by their device and
            // bound to this DM's create commit (protocol §10A): a wait this account's request was
            // in ends on it, from the queue or from the history log.
            if !fromMe, header.envelopeClass == .message, (conversation["kind"] as Int64) == 0,
               try db.int(
                   "SELECT 1 FROM membership_change WHERE conversation_id = ? AND commit_hash = ? AND version = (SELECT min(version) FROM membership_change WHERE conversation_id = ?)",
                   [conversationID, header.membershipHash.raw, conversationID]
               ) != nil,
               try Self.noteProvenAccept(conversationRow: conversationID, waits: waits, nowMs: now, in: db) {
                result.acceptedBy = fields.senderAccount
                result.wake = true
            }
            // Someone else spoke here while this account's photo is still owed: a request that held
            // it back may be accepted now.
            if !fromMe, history == nil, try db.int("SELECT profile_sent FROM conversation WHERE id = ?", [conversationID]) == 2 {
                result.photoOwed = true
            }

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

            /// Whole now, and no message: nothing stands at its place.
            func dropPlaceholder() throws {
                guard !fromMe, let row = try Self.placeholder(of: fields, in: db) else { return }
                try Self.dropFailure(fields, in: db)
                try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [row])
                try Self.recountUnread(conversationID, in: db)
                try Self.relist(conversationID, in: db)
                result.removed[fields.conversationID, default: []].append(fields.clientID)
                result.changed = true
            }

            /// An edit waits for the words it changes.
            func isPlaceholder(_ message: Row) -> Bool {
                (message["kind"] as Int64) == StoredMessageKind.undecryptable.rawValue
                    && (message["state"] as Int64) != StoredMessageState.unsent.rawValue
            }

            /// `words`: an edit, whose record carries words of its message.
            func park(_ targetClient: ID16, author targetAuthor: ID16, words: Bool = false) throws {
                // Its message was deleted for me: it never comes, so nothing waits for it, and an
                // edit's words leave the log.
                if try Self.isDeletedForMe(fields.conversationID, targetAuthor, targetClient, in: db) {
                    if words, let id = record?.id ?? history?.recordID {
                        try db.execute(sql: "DELETE FROM history_out WHERE record_id = ?", arguments: [id])
                        try db.execute(sql: "INSERT OR IGNORE INTO history_forget (record_id) VALUES (?)", arguments: [id])
                        result.wake = true
                    }
                    return
                }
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
            case .unknown(let kind) where kind == TeamBodies.answerKind && header.envelopeClass == .control:
                // Plain Team's answer to a question this device asked: never a message, never in
                // the history log; shown only if the question still waits.
                if history == nil, try isTrustedPlainTeam(db) {
                    result.teamAnswer = TeamAnswer.parse(opened.plaintext.body)
                    if let kind = result.teamAnswer?.kind, kind != TeamAnswer.consentKind, kind != TeamAnswer.deviceKind {
                        result.teamAnswer?.evidence = evidence
                    }
                }
                return result
            case .unknown where header.envelopeClass != .message:
                // An unknown `t` outside class `message` is dropped; its replay record is written
                // (protocol §9). Some older builds show it as a message that needs a newer Plain,
                // so new kinds of control never use a `t` of their own.
                return result
            case .text, .card, .media, .file, .unknown:
                if metN != nil {
                    // `met` shows as nothing.
                    try dropPlaceholder()
                    result.metFrom = fromMe || history != nil ? nil : fields.senderAccount
                    return result
                }
                var kind = StoredMessageKind.unsupported
                var text: String?
                var card: CardData?
                // A photo message's "2 Photos", a file's name: the list's preview and search.
                var mediaTitle: String?
                switch body {
                case .text(let t, _):
                    kind = .text
                    text = t
                case .card(let c, let t):
                    kind = .card
                    card = c
                    text = t
                case .media(let items, let t):
                    kind = .media
                    text = t
                    mediaTitle = Self.mediaTitle(items)
                case .file(let f, let t):
                    kind = .file
                    text = t
                    mediaTitle = f.name
                default: break
                }
                let cardExtras = card.map {
                    StoredCardData(
                        handle: $0.handle, video: $0.video, durationMs: $0.durationMs,
                        imageAspect: $0.image.flatMap { $0.h > 0 ? Double($0.w) / Double($0.h) : nil }, thumb: $0.image?.thumb,
                        mention: $0.mention != nil ? true : nil, page: $0.mention?.page
                    )
                }
                let existing = try target(fields.clientID, author: fields.senderAccount)
                var replyID: Int64?
                var replyAuthor: Int64?
                func findReply() throws {
                    guard let reply = header.reply else { return }
                    replyAuthor = try db.contactID(reply.senderAccount, nowMs: now)
                    replyID = try db.int(
                        "SELECT id FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?",
                        [conversationID, replyAuthor, reply.clientID.bytes]
                    )
                }
                func waiting() throws -> [ParkedEffect] {
                    try Row.fetchAll(
                        db, sql: "SELECT id, effect, seq, target_client_id FROM pending_effect WHERE conversation_id = ? AND target_author_id = ? AND target_client_id = ? ORDER BY seq",
                        arguments: [conversationID, author, fields.clientID.bytes]
                    ).map { ParkedEffect(id: $0["id"], bytes: $0["effect"], seq: UInt64($0["seq"] as Int64), target: $0["target_client_id"]) }
                }
                if let existing, isPlaceholder(existing) {
                    // A placeholder this device could not open, filled from another device's copy
                    // (the history log) or from its sender's answer, where the bubble already
                    // stands. It was counted when it came, and keeps no copy to report.
                    try findReply()
                    try db.execute(
                        sql: """
                            UPDATE message SET kind = ?, body = ?, card_url = ?, card_title = ?, card_caption = ?, card_author = ?, card_data = ?,
                              sent_at = ?, membership_version = ?, author_device = ?, mentions = ?, counted = ?,
                              reply_to_id = ?, reply_to_author_id = ?, reply_to_client_id = ? WHERE id = ?
                            """,
                        arguments: [
                            kind.rawValue, text, card?.url, card?.title ?? mediaTitle, card?.caption, card?.author, cardExtras.flatMap { try? JSONEncoder().encode($0) },
                            Int64(header.senderTs), Int64(header.membershipVersion), fields.senderDevice.uuidString,
                            try Self.storedMentions(received, words: text, sender: fields.senderAccount, conversationRow: conversationID, in: db),
                            !fromMe, replyID, replyAuthor, header.reply?.clientID.bytes, existing["id"] as Int64,
                        ]
                    )
                    result.loads += try Self.insertIncoming(body, messageID: existing["id"], nowMs: now, in: db)
                    if let ref = card?.image {
                        try Self.recordCardImage(ref, messageID: existing["id"], nowMs: now, in: db)
                        result.image = existing["id"]
                    }
                    // Its countdown or change too.
                    if kind == .text || kind == .card {
                        if let cdKey = try Self.recordCountdown(
                            opened.plaintext.body, messageID: existing["id"], conversationRow: conversationID, sender: fields.senderAccount,
                            client: fields.clientID, in: db
                        ) {
                            result.countdownTouched = true
                            if let tag = countdownAccountTag, !tag.isEmpty,
                               try Self.promoteUnreadCountdownInTransaction(
                                   key: cdKey, accountTag: tag, ownAccount: own.account, nowMs: now, in: db
                               )
                            {
                                result.wake = true
                            }
                        }
                        if try Self.recordCountdownChange(
                            opened.plaintext.body, reply: header.reply, conversationRow: conversationID, sender: fields.senderAccount,
                            client: fields.clientID, seq: fields.seq, at: fields.at, in: db
                        ) {
                            result.countdownTouched = true
                        }
                    }
                    try Self.dropFailure(fields, in: db)
                    if !fromMe, history == nil {
                        result.deliveredTo = fields.senderAccount
                        result.landed = true
                    }
                    result.parked = try waiting()
                    result.changed = true
                    return result
                }
                if let existing {
                    // An unsent message's words back in the log (a copy uploaded late, after the
                    // server stopped remembering its forgotten id), or here only now, after the
                    // unsend: forgotten again.
                    if (existing["state"] as Int64) == StoredMessageState.unsent.rawValue, (existing["seq"] as Int64?) != nil {
                        result.forget.append(ForgetTarget(
                            conversation: fields.conversationID, seq: fields.seq, author: fields.senderAccount, device: fields.senderDevice,
                            client: fields.clientID
                        ))
                        if history != nil { return result }
                    }
                    // The own message's self copy, or a repeat: only its place becomes known.
                    let id: Int64 = existing["id"]
                    // Its server time, and a countdown change's, when the send's answer could not
                    // say it (`id_reused`): from the copy, never a guess.
                    try Self.fillServerTime(id, at: Int64(fields.at), conversation: conversationID, in: db)
                    try Self.settleCountdownEvent(client: fields.clientID, account: fields.senderAccount, seq: fields.seq, at: fields.at, in: db)
                    if (existing["author_device"] as String?) == nil {
                        try db.execute(sql: "UPDATE message SET author_device = ? WHERE id = ?", arguments: [fields.senderDevice.uuidString, id])
                    }
                    if (existing["seq"] as Int64?) == nil {
                        try db.execute(
                            sql: "UPDATE message SET seq = ?, sort_key = ?, server_at = ?, state = CASE WHEN state IN (0, 2) THEN 1 ELSE state END WHERE id = ?",
                            arguments: [Int64(fields.seq), Int64(fields.seq), Int64(fields.at), id]
                        )
                        try db.execute(sql: "DELETE FROM outbox WHERE message_id = ? AND kind = 0", arguments: [id])
                        try Self.settleCountdownEvent(client: fields.clientID, account: fields.senderAccount, seq: fields.seq, at: fields.at, in: db)
                        try Self.keepSentAttachments(message: id, in: db)
                        try Self.bumpConversation(conversationID, seq: fields.seq, unread: false, in: db)
                        // Unsent while it was on its way: the unsend follows it now.
                        if fromMe, (existing["state"] as Int64) == StoredMessageState.unsent.rawValue,
                           try db.int("SELECT 1 FROM outbox WHERE message_id = ? AND kind = 2", [id]) == nil {
                            var content = OutboxContent(
                                body: BodyEncoder.unsend(target: fields.clientID, targetSeq: fields.seq),
                                envelopeClass: EnvelopeClass.control.rawValue, audience: .members, retractSeq: fields.seq
                            )
                            // A countdown's Lock Screen cards end with it.
                            if try db.int("SELECT 1 FROM countdown WHERE message_id = ? AND void = 0", [id]) != nil,
                               let server = try String.fetchOne(db, sql: "SELECT server_id FROM conversation WHERE id = ?", arguments: [conversationID]),
                               let conversation = ID16(uuidString: server) {
                                content.countdownChange = .init(
                                    key: CountdownBody.key(conversation: conversation, sender: fields.senderAccount, clientID: fields.clientID), unsend: true
                                )
                            }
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
                // Deleted for me on a phone of this account: it never comes back, and a copy the
                // log still holds is forgotten again.
                if try Self.isDeletedForMe(fields.conversationID, fields.senderAccount, fields.clientID, in: db) {
                    result.forget.append(ForgetTarget(
                        conversation: fields.conversationID, seq: fields.seq, author: fields.senderAccount, device: fields.senderDevice,
                        client: fields.clientID
                    ))
                    return result
                }
                // The self copy of a copy sent to someone a message left out: the message is
                // already here under its own id.
                if fromMe, try db.int("SELECT 1 FROM message_exclusion WHERE copy_client_id = ?", [fields.clientID.bytes]) != nil {
                    return result
                }
                try findReply()
                // Others' messages count toward unread, from the queue or the log alike. One from
                // the log is unread only past the account's read position; the history pass
                // recounts once it has that position.
                let counts = !fromMe
                try db.execute(
                    sql: """
                        INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state,
                          body, card_url, card_title, card_caption, card_author, card_data, reply_to_id, reply_to_author_id, reply_to_client_id,
                          notify, mentions_me, counted, author_device, mentions, team)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        conversationID, author, fields.clientID.bytes, Int64(fields.seq), Int64(fields.seq), Int64(header.membershipVersion),
                        Int64(header.senderTs), Int64(fields.at), kind.rawValue,
                        (fromMe ? StoredMessageState.sent : StoredMessageState.received).rawValue,
                        text, card?.url, card?.title ?? mediaTitle, card?.caption, card?.author, cardExtras.flatMap { try? JSONEncoder().encode($0) },
                        replyID, replyAuthor, header.reply?.clientID.bytes, Int64(notify.rawValue), notify == .ping && counts, counts,
                        fields.senderDevice.uuidString,
                        try Self.storedMentions(received, words: text, sender: fields.senderAccount, conversationRow: conversationID, in: db),
                        candidateMark != nil && (try isTrustedPlainTeam(db)) ? candidateMark : nil,
                    ]
                )
                let messageID = db.lastInsertedRowID
                // A countdown, or a change to one: kept as the fold's inputs.
                if kind == .text || kind == .card {
                    if let cdKey = try Self.recordCountdown(
                        opened.plaintext.body, messageID: messageID, conversationRow: conversationID, sender: fields.senderAccount, client: fields.clientID,
                        in: db
                    ) {
                        result.countdownTouched = true
                        if let tag = countdownAccountTag, !tag.isEmpty,
                           try Self.promoteUnreadCountdownInTransaction(
                               key: cdKey, accountTag: tag, ownAccount: own.account, nowMs: now, in: db
                           )
                        {
                            result.wake = true
                        }
                    }
                    if try Self.recordCountdownChange(
                        opened.plaintext.body, reply: header.reply, conversationRow: conversationID, sender: fields.senderAccount, client: fields.clientID,
                        seq: fields.seq, at: fields.at, in: db
                    ) {
                        result.countdownTouched = true
                    }
                }
                // An own group message a member's read already covers (the history log can bring
                // the receipt first): Read. A member's own messages move their face at read time
                // (`placeFaces`).
                if fromMe { try Self.markCoveredRead(messageID, conversation: conversationID, author: author, seq: fields.seq, in: db) }
                // Their rows now, their bytes after the batch (S12.3).
                result.loads += try Self.insertIncoming(body, messageID: messageID, nowMs: now, in: db)
                if !fromMe {
                    try db.execute(
                        sql: "INSERT INTO message_evidence (message_id, seq, author_device, evidence, keep_until) VALUES (?, ?, ?, ?, ?)",
                        arguments: [messageID, Int64(fields.seq), fields.senderDevice.uuidString, evidence, Int64(now + 30 * MessagesRules.dayMs)]
                    )
                    result.deliveredTo = history == nil ? fields.senderAccount : nil
                }
                // Fetched on every device that did not send it, this account's other phones
                // included. The sending device keeps the picture it sent.
                if !fromThisDevice, let ref = card?.image {
                    try Self.recordCardImage(ref, messageID: messageID, nowMs: now, in: db)
                    result.image = messageID
                }
                if (conversation["state"] as Int64) == StoredConversationState.deleted.rawValue {
                    try Self.reopenDeleted(conversationID, own: own.account, in: db)
                }
                // A message on screen is read at the end of the batch: its read position and its
                // `read` receipt move in one transaction (`flushReceipts`), so a quit in between
                // leaves it unread, never read without a receipt. One from the log counts by the
                // account's read position (`recountRestored`).
                try Self.bumpConversation(conversationID, seq: fields.seq, unread: counts && history == nil, in: db)
                if !fromMe, history == nil { result.landed = true }
                // Replies that arrived before their target now point at it.
                try db.execute(
                    sql: "UPDATE message SET reply_to_id = ? WHERE conversation_id = ? AND reply_to_author_id = ? AND reply_to_client_id = ? AND reply_to_id IS NULL",
                    arguments: [messageID, conversationID, author, fields.clientID.bytes]
                )
                result.parked = try waiting()
                result.changed = true

            case .reaction(let targetClient, let targetAuthor, let emoji, let remove):
                try dropPlaceholder()
                guard let message = try target(targetClient, author: targetAuthor) else {
                    // Kept now, with this row's own server time: the parked copy is applied later
                    // without it.
                    if try Self.recordReactionEvent(
                        opened.plaintext.body, emoji: emoji, remove: remove, conversationRow: conversationID, targetSender: targetAuthor,
                        targetClient: targetClient, reactor: fields.senderAccount, client: fields.clientID, seq: fields.seq, at: fields.at,
                        authorDevice: fields.senderDevice, in: db
                    ) {
                        result.countdownTouched = true
                    }
                    if fromThisDevice, try CountdownActionStore.markSentIfUnsettledByClientID(
                        clientID: fields.clientID,
                        seq: fields.seq,
                        in: db
                    ) {
                        result.wake = true
                    }
                    try park(targetClient, author: targetAuthor)
                    return result
                }
                guard (message["state"] as Int64) != StoredMessageState.unsent.rawValue else { return result }
                let id: Int64 = message["id"]
                // On a countdown every reaction is an event of its fold.
                let landedCountdownReaction = try Self.recordCountdownReaction(
                    opened.plaintext.body, emoji: emoji, remove: remove, messageID: id, conversationRow: conversationID, reactor: fields.senderAccount,
                    client: fields.clientID, seq: fields.seq, at: fields.at, authorDevice: fields.senderDevice, in: db
                )
                if landedCountdownReaction {
                    result.countdownTouched = true
                }
                if fromThisDevice {
                    try db.execute(sql: "DELETE FROM outbox WHERE client_id = ?", arguments: [fields.clientID.bytes])
                    if landedCountdownReaction {
                        if try CountdownActionStore.markSentIfUnsettledByClientID(
                            clientID: fields.clientID,
                            seq: fields.seq,
                            in: db
                        ) {
                            result.wake = true
                        }
                        result.changed = true
                    }
                    let shown = try Row.fetchOne(db, sql: "SELECT client_id FROM reaction WHERE message_id = ? AND reactor_id = ?", arguments: [id, author])
                    let shownClient = shown?["client_id"] as Data?
                    // Shown when it was sent; the copy gives it its place.
                    if shownClient == fields.clientID.bytes {
                        try db.execute(sql: "UPDATE reaction SET seq = ? WHERE message_id = ? AND reactor_id = ?", arguments: [Int64(fields.seq), id, author])
                        return result
                    }
                    // A newer reaction of this phone, still on its way, replaced it: that one comes
                    // later, above this place, which it takes meanwhile.
                    if let shownClient, try db.int("SELECT 1 FROM outbox WHERE client_id = ?", [shownClient]) != nil {
                        try db.execute(
                            sql: "UPDATE reaction SET seq = max(seq, ?) WHERE message_id = ? AND reactor_id = ?", arguments: [Int64(fields.seq), id, author]
                        )
                        return result
                    }
                    // Replaced by one from another phone of the account: the newer of the two wins,
                    // as on that phone.
                }
                let last = try db.int("SELECT seq FROM reaction WHERE message_id = ? AND reactor_id = ?", [id, author])
                // The newest reaction of a person wins, by `seq` (S6.6).
                guard last.map({ UInt64($0) < fields.seq }) ?? true else { return result }
                try Self.keepLegacyAnswer(messageRow: id, reactor: author, in: db)
                // Someone else's reaction keeps its signed envelope for 30 days, for a report
                // (docs/messages-moderation.md §5.1). Only one whose emoji was sent whole: a report
                // shows the moderator what the reporter saw, never words after the emoji that the
                // chat drops.
                let keepsEvidence = !fromMe && !remove && Self.reactionSentWhole(opened.plaintext.body, emoji: emoji)
                try db.execute(
                    sql: """
                        INSERT OR REPLACE INTO reaction (message_id, reactor_id, emoji, client_id, seq, sent_at, answer, evidence, keep_until)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        id, author, remove ? nil : emoji, fields.clientID.bytes, Int64(fields.seq), Int64(header.senderTs),
                        CountdownBody.answer(inBody: opened.plaintext.body, emoji: emoji, remove: remove)?.rawValue,
                        keepsEvidence ? evidence : nil, keepsEvidence ? Int64(now + 30 * MessagesRules.dayMs) : nil,
                    ]
                )
                try db.execute(sql: "DELETE FROM outbox WHERE client_id = ?", arguments: [fields.clientID.bytes])
                result.changed = true

            case .editText(let targetClient, let text):
                try noteRef(targetClient, author: fields.senderAccount)
                // Only the target's author edits it (the target is looked up under the sender).
                guard let message = try target(targetClient, author: fields.senderAccount), !isPlaceholder(message) else {
                    try park(targetClient, author: fields.senderAccount, words: true)
                    return result
                }
                let id: Int64 = message["id"]
                if try dropIfUnsent(message) { return result }
                if fromThisDevice {
                    // Applied when it was sent; the copy gives it its place. An edit from another
                    // phone of the account that came in meanwhile, with a lower place, set its
                    // words: this one is newer and its words come back, unless a later edit of this
                    // phone is still on its way.
                    let ownRow = try db.int("SELECT id FROM outbox WHERE client_id = ?", [fields.clientID.bytes])
                    try db.execute(sql: "DELETE FROM outbox WHERE client_id = ?", arguments: [fields.clientID.bytes])
                    if Int64(fields.seq) > (message["last_effect_seq"] as Int64),
                       try !Self.laterOwnEdit(message: id, after: header.senderTs, row: ownRow, in: db) {
                        let oldBody = message["body"] as String?
                        try db.execute(
                            sql: "UPDATE message SET body = ?, last_effect_seq = ?, mentions = ? WHERE id = ?",
                            arguments: [
                                text, Int64(fields.seq),
                                try Self.storedMentions(received, words: text, sender: fields.senderAccount, conversationRow: conversationID, version: header.membershipVersion, in: db), id,
                            ]
                        )
                        if Self.editRemovedLink(from: oldBody, to: text) {
                            result.removed[fields.conversationID, default: []].append(targetClient)
                        }
                        result.changed = true
                    } else {
                        try db.execute(sql: "UPDATE message SET last_effect_seq = max(last_effect_seq, ?) WHERE id = ?", arguments: [Int64(fields.seq), id])
                    }
                    return result
                }
                let sentAt = UInt64(message["sent_at"] as Int64)
                let count: Int64 = message["edit_count"]
                // A message restored from a snapshot already holds the edits up to its effect seq.
                guard Int64(fields.seq) > (message["snapshot_seq"] as Int64) else { return result }
                guard (message["state"] as Int64) != StoredMessageState.unsent.rawValue,
                      Self.editableKinds.contains(message["kind"] as Int64),
                      header.senderTs >= sentAt, header.senderTs - sentAt <= MessagesRules.editWindowMs, count < Int64(MessagesRules.maxEdits)
                else { return result }
                // A text edit below one already applied changes no text and still counts (S6.6).
                if Int64(fields.seq) > (message["last_effect_seq"] as Int64) {
                    let oldBody = message["body"] as String?
                    // Sent again, a message has its newest words already: no earlier ones to keep.
                    if oldBody != text {
                        try db.execute(
                            sql: "INSERT OR REPLACE INTO message_edit (message_id, edit_index, body, edited_at, seq) VALUES (?, ?, ?, ?, ?)",
                            arguments: [id, count, oldBody, Int64(header.senderTs), Int64(fields.seq)]
                        )
                    }
                    // The new text's ranges replace the old (none sent: none).
                    try db.execute(
                        sql: "UPDATE message SET body = ?, edit_count = edit_count + 1, edited_at = ?, last_effect_seq = ?, mentions = ? WHERE id = ?",
                        arguments: [
                            text, Int64(header.senderTs), Int64(fields.seq),
                            try Self.storedMentions(received, words: text, sender: fields.senderAccount, conversationRow: conversationID, version: header.membershipVersion, in: db), id,
                        ]
                    )
                    if Self.editRemovedLink(from: oldBody, to: text) {
                        result.removed[fields.conversationID, default: []].append(targetClient)
                    }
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

            case .editObject(let targetClient, let edit):
                try noteRef(targetClient, author: fields.senderAccount)
                let message = try target(targetClient, author: fields.senderAccount)
                if let message, (message["state"] as Int64) == StoredMessageState.unsent.rawValue {
                    if let id = record?.id ?? history?.recordID {
                        try Self.forgetRecord(id, in: db)
                        result.forgot = true
                    }
                    return result
                }
                guard let message, !isPlaceholder(message) else {
                    try park(targetClient, author: fields.senderAccount, words: true)
                    return result
                }
                guard (message["author_device"] as String?) == fields.senderDevice.uuidString,
                      let row = try Self.applyObjectEdit(edit, message: message["id"], nowMs: now, in: db)
                else { return result }
                result.awaited.append(row)
                result.changed = true

            case .editCard(let targetClient, let card):
                try noteRef(targetClient, author: fields.senderAccount)
                guard let message = try target(targetClient, author: fields.senderAccount), !isPlaceholder(message) else {
                    try park(targetClient, author: fields.senderAccount, words: true)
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
                // A `card_data` edit never turns a mention card into an ordinary one, or the
                // reverse.
                let kept = (row["card_data"] as Data?).flatMap { try? JSONDecoder().decode(StoredCardData.self, from: $0) }
                let extras = StoredCardData(
                    handle: card.handle, video: card.video, durationMs: card.durationMs,
                    imageAspect: card.image.flatMap { $0.h > 0 ? Double($0.w) / Double($0.h) : nil }, thumb: card.image?.thumb,
                    mention: kept?.mention, page: kept?.page
                )
                try db.execute(
                    sql: "UPDATE message SET card_title = ?, card_caption = ?, card_author = ?, card_data = ? WHERE id = ?",
                    arguments: [card.title, card.caption, card.author, try? JSONEncoder().encode(extras), id]
                )
                if !fromThisDevice, let ref = card.image {
                    try Self.recordCardImage(ref, messageID: id, nowMs: now, in: db)
                    result.image = id
                }
                if !fromMe {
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
                                // The unsend's server time is not the message's: the target's own
                                // time is only its client id's.
                                Int64(Identifiers.clientIDTimestamp(targetClient) ?? header.senderTs), nil as Int64?,
                                StoredMessageKind.text.rawValue, StoredMessageState.unsent.rawValue,
                            ]
                        )
                        try Self.bumpConversation(conversationID, seq: targetSeq, unread: false, in: db)
                        try Self.forgetEdits(of: Self.historyTarget(fields.conversationID, fields.senderAccount, targetClient), in: db)
                        result.forgot = true
                        result.changed = true
                        return result
                    }
                    try park(targetClient, author: fields.senderAccount)
                    return result
                }
                let sentAt = UInt64(message["sent_at"] as Int64)
                guard header.senderTs - min(header.senderTs, sentAt) <= MessagesRules.unsendAcceptWindowMs else { return result }
                let wasUnsent = (message["state"] as Int64) == StoredMessageState.unsent.rawValue
                // Its words leave the account's history log too.
                result.forget.append(ForgetTarget(
                    conversation: fields.conversationID, seq: (message["seq"] as Int64?).map { UInt64($0) }, author: fields.senderAccount,
                    device: (message["author_device"] as String?).flatMap(ID16.init(uuidString:)), client: targetClient
                ))
                try Self.eraseMessage(message["id"], in: db)
                // On any countdown row, so the one-running-per-chat rule knows whether the unsend
                // came before or after a later countdown. The smallest seq makes duplicate
                // deliveries deterministic.
                if fields.seq > 0 {
                    try db.execute(
                        sql: """
                            UPDATE countdown SET unsent_seq = CASE WHEN unsent_seq IS NULL OR unsent_seq > ? THEN ? ELSE unsent_seq END
                            WHERE message_id = ?
                            """,
                        arguments: [Int64(fields.seq), Int64(fields.seq), message["id"] as Int64]
                    )
                    if db.changesCount > 0 { result.countdownTouched = true }
                }
                if !wasUnsent { result.removed[fields.conversationID, default: []].append(targetClient) }
                result.erased = true
                try db.execute(sql: "DELETE FROM outbox WHERE client_id = ?", arguments: [fields.clientID.bytes])
                try Self.recountUnread(conversationID, in: db)
                result.changed = true

            case .receipt(let state, let targets, let position):
                // Receipts are about this account's own messages, and in a group about how far
                // their sender has read.
                guard !fromMe else { return result }
                let me = try db.contactID(own.account, nowMs: now)
                let group = (conversation["kind"] as Int64) == 1
                // What a positioned `read` names that is not here is someone else's message, or one
                // its own snapshot will say was read, so nothing waits for it.
                let positioned = group && state == .read && position != nil
                // A build without positions names only this account's messages: the reader's face
                // goes to the newest of them (storage D4), here only.
                var named: UInt64 = 0
                // A parked copy applies to the message it waited for alone: the others it names
                // were here, or have copies of their own.
                for client in targets where replayTarget.map({ $0 == client.bytes }) ?? true {
                    // A receipt can come before its message (from the log, or on a phone that has
                    // the message only in the log). It waits for it: applied to nothing it is lost,
                    // since its log copy is then skipped as seen.
                    if heldID != -1, !positioned, try db.int(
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
                    if group, state == .read, position == nil, let seq = try db.int(
                        "SELECT seq FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?", [conversationID, me, client.bytes]
                    ) {
                        named = max(named, UInt64(seq))
                    }
                }
                // Only below the receipt's own place: nobody reads what was not there yet.
                if group, state == .read, let seq = position ?? (named > 0 ? named : nil), seq < fields.seq {
                    try Self.notePosition(conversationID, contact: author, seq: seq, in: db)
                    // Every own message up to the position is read, named or not (a read names at
                    // most 100).
                    if position != nil {
                        try db.execute(
                            sql: "UPDATE message SET delivered = 1, read = 1 WHERE conversation_id = ? AND author_id = ? AND seq <= ? AND state != 4 AND read = 0",
                            arguments: [conversationID, me, Int64(seq)]
                        )
                    }
                }
                result.changed = true

            case .profile(let name, let photo):
                guard !fromMe else {
                    // From another of the account's phones: a cue to read the account's profile.
                    if !fromThisDevice, history == nil { result.ownName = name }
                    return result
                }
                // The newest name wins, by the server's time, whatever order the queue and the
                // history log bring them in.
                try db.execute(
                    sql: "UPDATE contact SET display_name = ?, name_at = ? WHERE id = ? AND name_at <= ?",
                    arguments: [name.isEmpty ? nil : name, Int64(fields.at), author, Int64(fields.at)]
                )
                // The newest word about the photo wins, the same way.
                result.photoFetch = try Self.applyProfilePhoto(photo, contact: author, at: fields.at, now: now, in: db)
                result.photoRemoved = photo == .none
                result.changed = true

            case .groupMeta(_, .name(let name, let of)):
                // The newest name wins, by its order, whatever order the queue and the history log
                // bring them in. A name said again (`of`: to someone added, to a member's new
                // phone) is ordered where the name it repeats was, never above its own envelope, so
                // said late it never undoes a newer name. A DM has no name.
                guard (conversation["kind"] as Int64) == 1 else { return result }
                let order = min(of ?? fields.seq, fields.seq)
                // At the same order two different names are only ever a false `of`: the greater one
                // stands, on every phone, so they still agree.
                try db.execute(
                    sql: "UPDATE conversation SET title = ?, title_seq = ? WHERE id = ? AND (title_seq < ? OR (title_seq = ? AND coalesce(title, '') < ?))",
                    arguments: [name.isEmpty ? nil : name, Int64(order), conversationID, Int64(order), Int64(order), name]
                )
                // A new name is also a line in the conversation, where it happened (a `system` row:
                // never unread, never the list's preview). Every name is kept, and a line shows
                // only where it differs from the name before it, so every phone ends with the same
                // lines in whatever order the names came. The name after this one is judged again
                // against it.
                if of == nil, try target(fields.clientID, author: fields.senderAccount) == nil {
                    let around = try Self.noticeLines(conversationID, around: fields.seq, photo: false, in: db)
                    let repeated = (around.before?.value ?? "") == name
                    if let after = around.after {
                        try db.execute(
                            sql: "UPDATE message SET card_data = ? WHERE id = ?",
                            arguments: [try JSONEncoder().encode(StoredNotice(renamed: after.value, repeated: after.value == name ? true : nil)), after.id]
                        )
                    }
                    try db.execute(
                        sql: """
                            INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind,
                              state, card_data, author_device)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                        arguments: [
                            conversationID, author, fields.clientID.bytes, Int64(fields.seq), Int64(fields.seq), Int64(header.membershipVersion),
                            Int64(header.senderTs), Int64(fields.at), StoredMessageKind.system.rawValue,
                            (fromMe ? StoredMessageState.sent : StoredMessageState.received).rawValue,
                            try JSONEncoder().encode(StoredNotice(renamed: name, repeated: repeated ? true : nil)),
                            // What the history log's record of it is forgotten by.
                            fields.senderDevice.uuidString,
                        ]
                    )
                    try Self.keepNoticeEvidence(db.lastInsertedRowID, fromMe: fromMe, fields: fields, evidence: evidence, now: now, in: db)
                }
                result.changed = true

            case .groupMeta(_, let change):
                // The newest word about the group's photo wins by `seq`, so every member's phones
                // end on the same picture whatever order the changes arrive in. A DM has no photo
                // of its own. A chat this account deleted keeps none.
                guard (conversation["kind"] as Int64) == 1, (conversation["state"] as Int64) != StoredConversationState.deleted.rawValue else { return result }
                let photo: (ref: AttachmentRef, hash: Bytes32)?
                let of: UInt64?
                switch change {
                case .photo(let ref, let hash, let said): (photo, of) = ((ref, hash), said)
                case .noPhoto(let said): (photo, of) = (nil, said)
                case .wantPhoto:
                    // An older build asks for the photo: ignored. Answering would let one member's
                    // phone move the whole group's traffic; the photo comes with the next change or
                    // fresh copy.
                    return result
                case .name: return result
                }
                result.groupPhotoFetch = try Self.applyGroupPhoto(photo, conversation: conversationID, by: author, seq: fields.seq, of: of, now: now, in: db)
                result.groupPhotoGone = photo == nil
                // This phone's own change lost to one with a higher order: its picture's file has
                // no row and no queued change to name it, so it goes now, with the note of its
                // upload.
                if fromThisDevice, of == nil, let photo,
                   try db.int("SELECT 1 FROM conversation WHERE id = ? AND photo_hash = ?", [conversationID, photo.hash.raw]) == nil {
                    try db.execute(sql: "INSERT OR IGNORE INTO file_removal (name) VALUES (?)", arguments: [Self.avatarFile(photo.hash)])
                    result.ownPhotoLost = photo.ref.id
                    result.groupPhotoGone = true
                }
                // Nothing of a group is fetched before this account accepted it: the picture comes
                // at Accept (`fetchPendingGroupPhotos`).
                if (conversation["state"] as Int64) == StoredConversationState.request.rawValue { result.groupPhotoFetch = nil }
                // One line where it happened, by the name's rule: a repeat, or the same photo set
                // again, is none.
                if of == nil, try target(fields.clientID, author: fields.senderAccount) == nil {
                    let word = photo?.hash.hex ?? ""
                    let around = try Self.noticeLines(conversationID, around: fields.seq, photo: true, in: db)
                    let repeated = (around.before?.value ?? "") == word
                    if let after = around.after {
                        try db.execute(
                            sql: "UPDATE message SET card_data = ? WHERE id = ?",
                            arguments: [try JSONEncoder().encode(StoredNotice(photo: after.value, repeated: after.value == word ? true : nil)), after.id]
                        )
                    }
                    try db.execute(
                        sql: """
                            INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind,
                              state, card_data, author_device)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                        arguments: [
                            conversationID, author, fields.clientID.bytes, Int64(fields.seq), Int64(fields.seq), Int64(header.membershipVersion),
                            Int64(header.senderTs), Int64(fields.at), StoredMessageKind.system.rawValue,
                            (fromMe ? StoredMessageState.sent : StoredMessageState.received).rawValue,
                            try JSONEncoder().encode(StoredNotice(photo: word, repeated: repeated ? true : nil)),
                            // What the history log's record of it is forgotten by.
                            fields.senderDevice.uuidString,
                        ]
                    )
                    try Self.keepNoticeEvidence(db.lastInsertedRowID, fromMe: fromMe, fields: fields, evidence: evidence, now: now, in: db)
                }
                result.changed = true

            case .sync(let op):
                guard fromMe, !fromThisDevice else { return result }
                switch op {
                // Read above (`noteAbilities`).
                case .can: break
                case .prefs(let readReceipts):
                    // An older Plain's switch; the account's settings record decides once read.
                    if try db.engineValue("settings.restored") == nil {
                        try db.execute(sql: "UPDATE account SET read_receipts = ? WHERE id = 1", arguments: [readReceipts])
                    }
                case .deleteConversation(let target, let throughSeq, let deleteID):
                    if let id = try db.conversationRowID(target) {
                        if try Self.oweTeamHelpErase(
                            id, through: throughSeq, team: plainTeam, nowMs: now, repeated: true, deleteID: deleteID?.uuidString, in: db
                        ) {
                            // Before the erase owed can be read: a help chat made before this
                            // delete never opens after it.
                            context.teamLogGate?.chatDeleted()
                            result.teamHelpErase = true
                        }
                        let cleared = try Self.applyClear(id, server: target, through: throughSeq, deleteID: deleteID?.uuidString, in: db)
                        result.forget += cleared
                        let removed = cleared.filter { $0.seq != nil }.map(\.client)
                        if !removed.isEmpty { result.removed[target, default: []] += removed }
                        result.erased = true
                        result.wipes = true
                        if try db.int("SELECT state FROM conversation WHERE id = ?", [id]) == StoredConversationState.deleted.rawValue {
                            result.deletedChat = target
                        }
                    } else {
                        result.wipes = try Self.noteDeleteOfAbsentChat(target, deleteID?.uuidString, through: throughSeq, in: db)
                    }
                case .markUnread(let target, let unread):
                    try db.execute(sql: "UPDATE conversation SET marked_unread = ? WHERE server_id = ?", arguments: [unread, target.uuidString])
                }
                result.changed = true

            case .resendRequest(let targets):
                // Only what this phone sealed for that device in this chat; the outbox answers when it
                // has nothing else (`queueAnswer`).
                for client in targets where !fromMe {
                    try db.execute(
                        sql: """
                            UPDATE sent_audience SET asked_at = ? WHERE client_id = ? AND device_id = ? AND asked_at IS NULL AND answers < ?
                              AND EXISTS (SELECT 1 FROM sent_record r WHERE r.client_id = sent_audience.client_id AND r.conversation_id = ?)
                            """,
                        arguments: [Int64(now), client.bytes, fields.senderDevice.uuidString, MessagesRules.resendAnswersPerDevice, conversationID]
                    )
                    if db.changesCount > 0 { result.isAsked = true }
                }

            // An answer's original is applied beside it (`recover`).
            case .resend, .typing:
                break
            }
            return result
        }
        return PreparedApply(fields: fields, body: body, heldID: heldID, metN: metN) { db in
            let result = try effect(db)
            try Self.noteForget(result.forget, keys: keys, in: db)
            return result
        }
    }

    func finishApplyBody(_ prepared: PreparedApply, result: ApplyResult, emitCommitted: Bool) async {
        guard let s = scope else { return }
        let fields = prepared.fields
        let body = prepared.body
        let heldID = prepared.heldID
        let metN = prepared.metN
        if result.wipes { wipeLog() }
        if let chat = result.deletedChat { dropUnsavedDraft(conversationID: chat.uuidString, through: .max) }
        if emitCommitted {
            // Right after the commit, before attachment cleanup, trust snapshots or later queue
            // rows.
            var committed = [fields.conversationID.uuidString]
            if case .sync(.deleteConversation(let target, _, _)) = body, target != fields.conversationID {
                committed.append(target.uuidString)
            }
            emit(.messagesCommitted(conversationIDs: committed, removedMessages: Self.removedMessageUUIDs(result.removed)))
            if let hook = applyAfterCommit { await hook() }
        }

        if let hook = applyAfterWrite { await hook() }
        guard s.live else { return }

        if result.countdownTouched {
            countdownWorkLive = true
            if heldID == -1 {
                notifyCountdownDrained()
            }
        }

        if !result.forget.isEmpty || result.forgot { Task { await self.flushHistory() } }
        // Never during a sign-out's quarantine; the erase stays owed in the store
        // (`eraseTeamHelpIfOwed`).
        if !signOutQuarantined {
            if let answer = result.teamAnswer { emit(.teamAnswer(answer)) }
            if result.teamHelpErase { emit(.teamChatCleared) }
        }
        if let account = result.acceptedBy {
            noteAccept(fields.conversationID)
            didAccept(fields.conversationID, by: account)
            kickTransfers()
        }
        if let name = result.ownName, Self.cleanName(name) != s.stored?.profileName {
            Task { await self.syncProfile(force: true) }
        }
        if let id = result.photoFetch { Task { await self.fetchProfilePhoto(id) } }
        if let id = result.groupPhotoFetch { Task { await self.fetchProfilePhoto(id) } }
        // The sweep keeps what a row still names.
        if let upload = result.ownPhotoLost { groupPhotoUploads[upload] = nil }
        if result.photoRemoved || result.groupPhotoGone { Task { await self.sweepAttachmentFiles() } }
        if result.photoOwed { retryOwedPhoto(fields.conversationID) }
        // Decided now that it is stored: a chat opened while its message was being stored found
        // nothing to read, and the message would stay unread on screen. Only while Plain is active:
        // nobody has read what a background send's queue read takes.
        let readNow = result.landed && active && !signOutQuarantined && s.visibleConversations.contains(fields.conversationID)
        if let sender = result.deliveredTo {
            pendingDelivered[fields.conversationID, default: [:]][sender, default: []].append(fields.clientID)
            // `read` goes with the batch's receipts, one per sender.
            if readNow {
                pendingRead[fields.conversationID, default: [:]][sender, default: []].append(ReadTarget(client: fields.clientID, seq: fields.seq))
            }
        }
        if let metFrom = result.metFrom, let n = metN { await noteScan(n: n, from: metFrom, conversation: fields.conversationID) }
        if let messageID = result.image { fetchCardImage(messageID: messageID, conversation: fields.conversationID) }
        if !result.loads.isEmpty { startLoads(result.loads, conversation: fields.conversationID) }
        if !result.awaited.isEmpty { loadAwaited(result.awaited, conversation: fields.conversationID) }
        if result.landed, s.visibleConversations.contains(fields.conversationID) { await syncOpenChatLoads() }
        // A held message is read now: its release publishes, and tells the position after.
        if readNow, heldID != nil { await storeReceipts() }
        if result.isAsked { s.answersMayWait = true }
        if result.wake || result.isAsked { wakeOutbox() }
        if result.erased {
            if case .sync(.deleteConversation) = body { notifyCountdownDeleteConversation() }
            await sweepAttachmentFiles()
            // The App Group holds only what the store names now.
            await writeTrustSnapshotIfNeeded(force: true)
        }
        await applyParked(result.parked, conversation: fields.conversationID)
    }

    /// Applies parked effects in the transaction that wrote their target, deleting each applied row
    /// from `pending_effect`: an earlier parked edit lands before a newer edit of the same batch.
    nonisolated static func applyParkedInTransaction(
        _ effects: [ParkedEffect], conversation: ID16, context: ApplyContext, in db: Database
    ) throws -> [(PreparedApply, ApplyResult)] {
        guard !effects.isEmpty else { return [] }
        var applied: [(PreparedApply, ApplyResult)] = []
        applied.reserveCapacity(effects.count)
        for parked in effects {
            if let (headerBytes, rest) = SignedBlob.decode(parked.bytes), let (bodyBytes, sig) = SignedBlob.decode(rest),
               let h = try? EnvelopeHeader(parsing: headerBytes), let bodyJSON = try? StrictJSON.parse(bodyBytes),
               let parsed = try? Body.parse(bodyJSON) {
                let p = EnvelopePlaintext(header: h, headerBytes: headerBytes, body: bodyBytes, sig: sig, bucket: MessagesRules.paddingBuckets[0])
                let again = OpenedEnvelope(plaintext: p, body: parsed, notify: h.notify, mentionRanges: MessageMentions.ranges(inBody: bodyJSON))
                let fields = Wire.EnvelopeFields(q: 0, seq: parked.seq, at: h.senderTs, conversationID: conversation, header: h)
                let prepared = Self.makePreparedApply(again, fields: fields, heldID: -1, history: nil, context: context, replayTarget: parked.target)
                let result = try prepared.write(db)
                applied.append((prepared, result))
            }
            try db.execute(sql: "DELETE FROM pending_effect WHERE id = ?", arguments: [parked.id])
        }
        return applied
    }

    /// Each is opened again as if it had just come, and leaves the parked table only once it is
    /// applied, so a quit in between loses nothing.
    func applyParked(_ effects: [ParkedEffect], conversation: ID16) async {
        guard let s = scope, let startStore = s.store else { return }
        for parked in effects {
            guard s.live else { return }
            let id = parked.id, seq = Int64(parked.seq), target = parked.target, bytes = parked.bytes
            if let (headerBytes, rest) = SignedBlob.decode(parked.bytes), let (bodyBytes, sig) = SignedBlob.decode(rest),
               let h = try? EnvelopeHeader(parsing: headerBytes), let bodyJSON = try? StrictJSON.parse(bodyBytes),
               let parsed = try? Body.parse(bodyJSON) {
                let p = EnvelopePlaintext(header: h, headerBytes: headerBytes, body: bodyBytes, sig: sig, bucket: MessagesRules.paddingBuckets[0])
                let again = OpenedEnvelope(plaintext: p, body: parsed, notify: h.notify, mentionRanges: MessageMentions.ranges(inBody: bodyJSON))
                // Its queue row is long committed: the heldID path skips the cursor.
                do {
                    try await applyBody(
                        again, fields: Wire.EnvelopeFields(q: 0, seq: parked.seq, at: h.senderTs, conversationID: conversation, header: h), heldID: -1,
                        replayTarget: parked.target
                    )
                } catch { continue }
            }
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
            // Lost, it is applied again at the next start, which sets the same effect again. Only
            // this row: a clear may have removed it meanwhile and a newly parked effect taken its
            // id.
            await writeStore.attempt("messages.parkedDone") { db -> Void in
                try db.execute(
                    sql: "DELETE FROM pending_effect WHERE id = ? AND seq = ? AND target_client_id = ? AND effect = ?",
                    arguments: [id, seq, target, bytes]
                )
            }
        }
    }

    /// Parked effects whose message is already here (the app quit between the two).
    func resumeParked() async {
        guard let store else { return }
        let rows = (try? await store.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT p.id, p.effect, p.seq, p.target_client_id, c.server_id FROM pending_effect p JOIN conversation c ON c.id = p.conversation_id
                    WHERE EXISTS (SELECT 1 FROM message m WHERE m.conversation_id = p.conversation_id
                      AND m.author_id = p.target_author_id AND m.client_id = p.target_client_id AND m.kind != 4)
                    ORDER BY p.seq
                    """
            ).map { (ParkedEffect(id: $0["id"], bytes: $0["effect"], seq: UInt64($0["seq"] as Int64), target: $0["target_client_id"]), $0["server_id"] as String) }
        }) ?? []
        for (effect, conversation) in rows {
            guard let id = ID16(uuidString: conversation) else { continue }
            await applyParked([effect], conversation: id)
        }
    }

    /// Every attachment row's file, and the picture of a group photo this phone set whose change is
    /// still in the outbox (it has no row yet).
    nonisolated static func namedAttachmentFiles(in db: Database) throws -> Set<String> {
        var names = try String.fetchSet(db, sql: "SELECT file_name FROM attachment WHERE file_name IS NOT NULL")
        for data in try Data.fetchAll(db, sql: "SELECT content FROM outbox WHERE kind = ?", arguments: [StoredOutboxKind.control.rawValue]) {
            if let content = try? JSONDecoder().decode(OutboxContent.self, from: data), case .groupMeta(_, .photo(_, let hash, _))? = try? Body.parse(content.body) {
                names.insert(avatarFile(hash))
            }
        }
        return names
    }

    /// Deletes files nothing names. One read picks the candidates; each bounded write names the
    /// files again, unlinks what is still unnamed and clears its `file_removal` records, so
    /// thousands of files never hold the writer.
    func sweepAttachmentFiles() async {
        await sweepIncoming()
        await sweepSending()
        guard let s = scope, let startStore = s.store, let directory = attachmentsFolder() else { return }
        guard let initial = try? await startStore.read({ db -> (marked: [String], named: Set<String>) in
            let marked = try String.fetchAll(db, sql: "SELECT name FROM file_removal")
            let named = try Self.namedAttachmentFiles(in: db)
            return (marked, named)
        }) else { return }
        guard s.live, startStore.sameLease(s.store) else { return }
        if !initial.marked.isEmpty {
            if let hook = sweepHook { await hook() }
            guard s.live, startStore.sameLease(s.store) else { return }
        }
        let markedCandidates = initial.marked.filter { !$0.contains("..") && !initial.named.contains($0) }
        let markedSet = Set(markedCandidates)

        let fm = FileManager.default
        // Names are relative to `Attachments/` ("Outgoing/<name>" for a file on its way up).
        let files = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0 != "Outgoing" }
            + ((try? fm.contentsOfDirectory(atPath: directory.appending(path: "Outgoing").path)) ?? []).map { "Outgoing/" + $0 }
        var orphanCandidates: [String] = []
        for file in files where !initial.named.contains(file) && !markedSet.contains(file) && !(file as NSString).lastPathComponent.hasPrefix(".") {
            guard s.live else { return }
            let url = directory.appending(path: file)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            // A file just written may not have its row yet (an upload or download in progress).
            guard let written = fileModificationDate(at: url), Date().timeIntervalSince(written) > 60 else { continue }
            orphanCandidates.append(file)
        }
        enum SweepItem: Sendable {
            case marked(String)
            case orphan(String)
        }
        let work = markedCandidates.map(SweepItem.marked) + orphanCandidates.map(SweepItem.orphan)
        guard !work.isEmpty else { return }
        let chunkSize = FixedChoices.messagesAttachmentSweepChunkSize
        for start in stride(from: 0, to: work.count, by: chunkSize) {
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
            let chunk = Array(work[start..<min(start + chunkSize, work.count)])
            await writeStore.attempt("messages.sweepFile") { db -> Void in
                let liveNamed = try Self.namedAttachmentFiles(in: db)
                let fileManager = FileManager.default
                for item in chunk {
                    switch item {
                    case .marked(let name):
                        guard !liveNamed.contains(name) else { continue }
                        let url = directory.appending(path: name)
                        let gone: Bool
                        do {
                            try fileManager.removeItem(at: url)
                            gone = true
                        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                            gone = true
                        } catch {
                            gone = false
                        }
                        if gone {
                            try db.execute(sql: "DELETE FROM file_removal WHERE name = ?", arguments: [name])
                        }
                    case .orphan(let file):
                        guard !liveNamed.contains(file) else { continue }
                        try? fileManager.removeItem(at: directory.appending(path: file))
                    }
                }
            }
        }
    }

    private func fileModificationDate(at url: URL) -> Date? {
        if fileModDateReadFailuresRemaining > 0 {
            fileModDateReadFailuresRemaining -= 1
            return nil
        }
        return try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    /// Conversation, author, client id: a message's key in `history_ref`.
    nonisolated static func historyTarget(_ conversation: ID16, _ author: ID16, _ client: ID16) -> Data {
        conversation.bytes + author.bytes + client.bytes
    }

    struct ParkedEffect: Sendable {
        let id: Int64
        let bytes: Data
        let seq: UInt64
        /// The client id of the message it waited for: a receipt naming several is parked once per
        /// missing one, and each copy applies to its own message alone.
        let target: Data
    }

    struct ApplyResult: Sendable {
        var changed = false
        var teamAnswer: TeamAnswer?
        var photoFetch: Int64?
        var groupPhotoFetch: Int64?
        /// Its file may go.
        var groupPhotoGone = false
        /// This phone's own photo change lost the order: the note of its upload goes.
        var ownPhotoLost: ID16?
        /// A record was marked to leave the history log: the log is flushed.
        var forgot = false
        /// This account's photo is owed to the conversation: try it again.
        var photoOwed = false
        var photoRemoved = false
        var deliveredTo: ID16?
        var metFrom: ID16?
        /// A message of someone else's landed: read at once when its conversation shows.
        var landed = false
        var parked: [ParkedEffect] = []
        var wake = false
        /// Someone waits for a message sent again.
        var isAsked = false
        var erased = false
        /// A deletion took words: they leave the store's log too.
        var wipes = false
        /// The chat another device deleted, when nothing kept it here: its unsaved draft goes too.
        var deletedChat: ID16?
        /// The DM with Plain Team was deleted on another phone: this phone's help log is owed an
        /// erase.
        var teamHelpErase = false
        /// A received card's picture, fetched after the batch.
        var image: Int64?
        var loads: [Int64] = []
        /// Photos whose object was named now: a load of an earlier one gives way.
        var awaited: [Int64] = []
        /// Written to `history_out`: the uploader runs after the batch.
        var recorded = false
        var forget: [ForgetTarget] = []
        /// The name in a `profile` body from another phone of this account.
        var ownName: String?
        /// The DM's other member, whose message ended this account's wait for their accept.
        var acceptedBy: ID16?
        var removed: [ID16: [ID16]] = [:]
        /// This apply stored a `countdown` or `countdown_event` row.
        var countdownTouched = false
    }

    nonisolated static func removedMessageUUIDs(_ removed: [ID16: [ID16]]) -> [String: [UUID]] {
        var out: [String: [UUID]] = [:]
        for (conversation, clients) in removed {
            let ids = clients.compactMap { UUID(uuidString: $0.uuidString) }
            if !ids.isEmpty { out[conversation.uuidString] = ids }
        }
        return out
    }

    /// Whether an edit removed a web address the gallery's Links tab could hold.
    nonisolated static func editRemovedLink(from oldBody: String?, to newBody: String?) -> Bool {
        guard let oldBody, !oldBody.isEmpty else { return false }
        let oldLinks = Set(MessageMentions.links(in: oldBody).map(\.url.absoluteString))
        guard !oldLinks.isEmpty else { return false }
        let newLinks: Set<String> = if let newBody, !newBody.isEmpty {
            Set(MessageMentions.links(in: newBody).map(\.url.absoluteString))
        } else {
            []
        }
        return !oldLinks.isSubset(of: newLinks)
    }

    /// A conversation's time in the list, and its order there (docs/state-rules.md, "Messages: list
    /// order"), as SQL over `conversation` (`column` names its id): its latest message by the
    /// server's order at the time the server took it (which a sender's clock cannot move), or,
    /// newer still, the user's own message on its way. Lines about the group do not count; an
    /// unsent message keeps its place. With no message the row takes the time it was made here
    /// (`created_at`), never the time of a message that is gone.
    nonisolated static func listTime(_ column: String) -> String {
        let pending = Int64(1) << 62
        let system = StoredMessageKind.system.rawValue
        return """
            coalesce(nullif(max(
              coalesce((SELECT coalesce(m.server_at, m.sent_at) FROM message m WHERE m.conversation_id = \(column)
                AND m.sort_key < \(pending) AND m.kind != \(system) ORDER BY m.sort_key DESC LIMIT 1), 0),
              coalesce((SELECT max(m.sent_at) FROM message m WHERE m.conversation_id = \(column)
                AND m.sort_key >= \(pending) AND m.kind != \(system)), 0)
            ), 0), created_at)
            """
    }

    /// Repairs rows dated by their restore (storage migration `m15.list-time`). Idempotent.
    nonisolated static func repairListTimes(in db: Database) throws {
        let state = Signposts.signposter.beginInterval(Signposts.messagesListTimeRepair)
        defer { Signposts.signposter.endInterval(Signposts.messagesListTimeRepair, state) }
        try db.execute(sql: "UPDATE conversation SET last_activity_at = \(listTime("conversation.id"))")
    }

    /// Repairs a message whose place is known but still sorts as one on its way (storage migration
    /// `m15.list-time`). Idempotent.
    nonisolated static func repairThreadOrder(in db: Database) throws {
        try db.execute(sql: "UPDATE message SET sort_key = seq WHERE seq IS NOT NULL AND sort_key >= \(Int64(1) << 62)")
    }

    /// After a message left it, the row falls back to the message before, the same time a phone
    /// that never had the deleted one shows.
    nonisolated static func relist(_ conversation: Int64, in db: Database) throws {
        try db.execute(sql: "UPDATE conversation SET last_activity_at = \(listTime("conversation.id")) WHERE id = ?", arguments: [conversation])
    }

    /// An own message's server time from its self copy, when the send's answer could not say it
    /// (`id_reused`). A message already numbered dates its conversation again; one not numbered yet
    /// is dated by its numbering (`bumpConversation`).
    nonisolated static func fillServerTime(_ message: Int64, at: Int64, conversation: Int64, in db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT seq FROM message WHERE id = ? AND server_at IS NULL", arguments: [message]) else { return }
        try db.execute(sql: "UPDATE message SET server_at = ? WHERE id = ?", arguments: [at, message])
        if (row["seq"] as Int64?) != nil { try relist(conversation, in: db) }
    }

    /// A new message's order, time, preview and unread. One at or below the read position is not
    /// unread. The time is read from the stored messages (`listTime`), never the time this phone
    /// wrote the row.
    nonisolated static func bumpConversation(_ id: Int64, seq: UInt64, unread: Bool, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE conversation SET unread_count = unread_count + CASE WHEN ? AND ? > read_seq THEN 1 ELSE 0 END,
                  last_seq = max(last_seq, ?), last_activity_at = \(listTime("conversation.id")) WHERE id = ?
                """,
            arguments: [unread, Int64(seq), Int64(seq), id]
        )
    }

    /// An own group message that a member's read position already covers is Read (the log can bring
    /// the read first). A DM has no positions.
    nonisolated static func markCoveredRead(_ messageID: Int64, conversation: Int64, author: Int64, seq: UInt64, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE message SET delivered = 1, read = 1 WHERE id = ? AND read = 0 AND EXISTS (
                  SELECT 1 FROM member WHERE conversation_id = ? AND contact_id != ? AND left_version IS NULL AND read_seq >= ?)
                """,
            arguments: [messageID, conversation, author, Int64(seq)]
        )
    }

    /// A group member's read position only moves forward, and only while they are a member: one
    /// added again starts with none (their new row). Not scoped by membership version: a phone that
    /// first reads a group stores every member with that version as their join, so a check would
    /// drop every earlier receipt the history log brings.
    nonisolated static func notePosition(_ conversation: Int64, contact: Int64, seq: UInt64, in db: Database) throws {
        try db.execute(
            sql: "UPDATE member SET read_seq = max(read_seq, ?) WHERE conversation_id = ? AND contact_id = ? AND left_version IS NULL",
            arguments: [Int64(seq), conversation, contact]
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

    /// The reaction's `emoji` as sent is exactly the one shown: only then can a report of it show
    /// what the reporter saw.
    nonisolated static func reactionSentWhole(_ body: Data, emoji: String) -> Bool {
        guard let json = try? StrictJSON.parse(body), let object = try? JSONObjectReader(json), let raw = try? object.string("emoji") else { return false }
        return raw == emoji
    }

    /// The text leaves the file (S10.4, `secure_delete`), the row stays as "Message unsent".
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
        // An edit that waited for a placeholder's words.
        try db.execute(
            sql: """
                DELETE FROM pending_effect WHERE (conversation_id, target_author_id, target_client_id)
                  = (SELECT conversation_id, author_id, client_id FROM message WHERE id = ?)
                """,
            arguments: [id]
        )
        // What was kept to copy to someone the message left out goes with it.
        try db.execute(sql: "UPDATE message_exclusion SET content = NULL, delivered = 1 WHERE message_id = ?", arguments: [id])
        // A countdown card's short text goes with the words it was made from.
        try db.execute(sql: "UPDATE countdown SET short_label = NULL, short_label_source = NULL WHERE message_id = ?", arguments: [id])
    }

    /// An edit of this phone to the message made after the one sent at `sentAt` that is still on
    /// its way. `row` is that edit's own outbox row, nil once it is gone. Copies for people the
    /// message left out are not later edits. Two edits of the same millisecond are told apart by
    /// their order in the outbox: by time alone the older one's answer would set its words back
    /// over the newer one's.
    nonisolated static func laterOwnEdit(message: Int64, after sentAt: UInt64, row: Int64?, in db: Database) throws -> Bool {
        for r in try Row.fetchAll(
            db, sql: "SELECT id, created_at, content FROM outbox WHERE message_id = ? AND kind = ? AND created_at >= ?",
            arguments: [message, StoredOutboxKind.edit.rawValue, Int64(sentAt)]
        ) {
            if (r["created_at"] as Int64) > Int64(sentAt) { return true }
            if let row, (r["id"] as Int64) <= row { continue }
            if (try? JSONDecoder().decode(OutboxContent.self, from: r["content"] as Data))?.audience != .account { return true }
        }
        return false
    }

    /// One rule for both ways a delete reaches a phone: the settings record's `cleared` and the
    /// deleting phone's `sync` message. The messages through `through` go, and the chat leaves the
    /// list when nothing past them is left (unless a message of this phone is still on its way
    /// there). Whichever comes second changes nothing. The words to forget in the history log come
    /// back.
    ///
    /// `deleteID`: the delete's own id (`noteChatDelete`). One this phone has not seen is a new
    /// delete, applied though its cutoff is the one already applied (a chat started again here,
    /// then deleted on another phone at the same point). One applied before changes nothing again;
    /// one that came below the cutoff already applied is looked at anew with a higher one.
    ///
    /// `late`: a message of this phone has only now, by its send's answer, a `seq` that the delete
    /// already applied covers.
    nonisolated static func applyClear(
        _ id: Int64, server: ID16, through: UInt64, deleteID: String? = nil, late: Bool = false, in db: Database
    ) throws -> [ForgetTarget] {
        let fresh = try late || noteChatDelete(server, deleteID, through: through, in: db)
        guard let row = try Row.fetchOne(db, sql: "SELECT cleared_seq, last_seq FROM conversation WHERE id = ?", arguments: [id]) else { return [] }
        let applied = UInt64(max(0, row["cleared_seq"] as Int64))
        guard applied < through || (fresh && applied == through) else { return [] }
        // The deleted words leave this device's log uploads and the server's copy too.
        // Late, one still on its way is newer than the delete and stays.
        let forget = try forgetTargets(id, server: server, through: through, in: db).filter { !late || $0.seq != nil }
        // The deleted messages' Hide marks go with them.
        for target in forget {
            try db.execute(
                sql: "DELETE FROM hidden_mark WHERE lower(conversation) = lower(?) AND lower(message) = lower(?)",
                arguments: [server.uuidString, target.client.uuidString]
            )
        }
        try db.execute(sql: "UPDATE conversation SET cleared_seq = ? WHERE id = ?", arguments: [Int64(through), id])
        try unpinCleared(id, server: server, through: through, in: db)
        try retireDeletions(server, through: through, in: db)
        try dropWaiting(server, through: through, in: db)
        // The group's name and photo given up to there go, whether or not the chat itself stays;
        // one given after the delete stands. Not again for a late message: a member may have given
        // them anew since, under their old `seq`.
        if !late { try forgetGroupWords(id, server: server, through: through, keys: nil, in: db) }
        // An unsend on its way still reaches the others: it does not go with its message's row.
        try db.execute(
            sql: """
                UPDATE outbox SET message_id = NULL WHERE kind = 2
                  AND message_id IN (SELECT id FROM message WHERE conversation_id = ? AND seq IS NOT NULL AND seq <= ?)
                """,
            arguments: [id, Int64(through)]
        )
        try db.execute(sql: "DELETE FROM message WHERE conversation_id = ? AND seq IS NOT NULL AND seq <= ?", arguments: [id, Int64(through)])
        // An effect comes after its message: that one was deleted too, so it never applies.
        try db.execute(sql: "DELETE FROM pending_effect WHERE conversation_id = ? AND seq <= ?", arguments: [id, Int64(through)])
        try relist(id, in: db)
        try clearKeyNotices(id, through: Int64(through), in: db)
        if UInt64(row["last_seq"] as Int64) <= through {
            // A friend stays one with no chat (wire §8 "Friends"). Proved accepts only: one the
            // server's word alone made comes from the server's list instead.
            try MessagesEngine.keepFriend(of: id, waits: "(c.outgoing_request = 1 OR \(unprovenSQL))", in: db)
            try hideCleared(id, in: db)
        }
        // The delete left the chat deleted here too: it keeps no name or photo, whatever their
        // order (one given after the delete would stay with no screen to remove it from). Their
        // lines' records leave the history log with the rest.
        var words: [ForgetTarget] = []
        if try db.int("SELECT state FROM conversation WHERE id = ?", [id]) == StoredConversationState.deleted.rawValue {
            words = try forgetGroupWords(id, server: server, through: nil, keys: nil, in: db)
            // No draft stays for a chat started again.
            try db.execute(sql: "DELETE FROM draft WHERE conversation_id = ?", arguments: [id])
        }
        try recountUnread(id, in: db)
        return forget + words
    }

    /// The name lines (or, with `photo`, the photo lines) nearest a `seq` on each side, with the
    /// name (or the photo's hash, hex; empty for none) each one says.
    nonisolated static func noticeLines(_ conversation: Int64, around seq: UInt64, photo: Bool, in db: Database) throws -> (
        before: (id: Int64, value: String)?, after: (id: Int64, value: String)?
    ) {
        // A row is one or the other by the member its JSON holds.
        let member = photo ? "photo" : "renamed"
        func line(_ order: String) throws -> (id: Int64, value: String)? {
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT id, card_data FROM message WHERE conversation_id = ? AND kind = ? AND seq \(order) LIMIT 1
                    """,
                arguments: [conversation, StoredMessageKind.system.rawValue, "\"\(member)\":", Int64(seq)]
            ) else { return nil }
            let notice = (row["card_data"] as Data?).flatMap { try? JSONDecoder().decode(StoredNotice.self, from: $0) }
            return (row["id"], (photo ? notice?.photo : notice?.renamed) ?? "")
        }
        return (
            try line("< ?4 AND instr(CAST(card_data AS TEXT), ?3) > 0 ORDER BY seq DESC"),
            try line("> ?4 AND instr(CAST(card_data AS TEXT), ?3) > 0 ORDER BY seq")
        )
    }

    /// Its row, with the key of the server's copy; the file goes at the next sweep.
    nonisolated static func dropGroupPhoto(_ id: Int64, in db: Database) throws {
        let held = try Row.fetchOne(db, sql: "SELECT avatar_attachment_id, photo_pending_id FROM conversation WHERE id = ?", arguments: [id])
        let photos = [held?["avatar_attachment_id"] as Int64?, held?["photo_pending_id"] as Int64?].compactMap { $0 }
        try db.execute(
            sql: """
                UPDATE conversation SET avatar_attachment_id = NULL, photo_pending_id = NULL, photo_hash = NULL, photo_by = NULL, photo_seq = 0, photo_repeat = 0,
                  photo_fresh_until = 0
                WHERE id = ?
                """,
            arguments: [id]
        )
        for photo in photos { try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [photo]) }
    }

    /// A new message brings a deleted conversation back, without what was cleared; a group this
    /// account is out of by now comes back as left.
    nonisolated static func reopenDeleted(_ id: Int64, own: ID16, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE conversation SET state = CASE WHEN kind = 0 OR EXISTS (
                  SELECT 1 FROM member m JOIN contact p ON p.id = m.contact_id
                  WHERE m.conversation_id = conversation.id AND m.left_version IS NULL AND p.account_id = ?) THEN 0 ELSE 2 END
                WHERE id = ? AND state = 3
                """,
            arguments: [own.uuidString, id]
        )
    }

    /// Every message goes; replay keys and `cleared_seq` keep them gone.
    nonisolated static func clearConversation(_ id: Int64, in db: Database) throws {
        // Up to the newest row held: a name or photo change read from the history log sits above
        // `last_seq` and `ingest_seq`. The group's name goes too: a group that comes back has it
        // again with the next change or fresh copy.
        try db.execute(
            sql: """
                UPDATE conversation SET cleared_seq = max(cleared_seq, last_seq, ingest_seq, coalesce((SELECT max(seq) FROM message WHERE conversation_id = ?), 0)),
                  unread_count = 0, title = CASE WHEN kind = 1 THEN NULL ELSE title END, title_seq = CASE WHEN kind = 1 THEN 0 ELSE title_seq END
                WHERE id = ?
                """,
            arguments: [id, id]
        )
        // The caller forgets the chat's records in the history log itself, with every message's.
        if let server = (try String.fetchOne(db, sql: "SELECT server_id FROM conversation WHERE id = ?", arguments: [id])).flatMap(ID16.init(uuidString:)) {
            try forgetGroupWords(id, server: server, through: nil, keys: nil, in: db)
            try dropUnanswered(conversation: server, in: db)
        }
        try db.execute(sql: "DELETE FROM sent_record WHERE conversation_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM message WHERE conversation_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM outbox WHERE conversation_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM draft WHERE conversation_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM pending_effect WHERE conversation_id = ?", arguments: [id])
        try clearKeyNotices(id, through: db.int("SELECT cleared_seq FROM conversation WHERE id = ?", [id]) ?? Int64.max, in: db)
        if let row = try Row.fetchOne(db, sql: "SELECT server_id, cleared_seq FROM conversation WHERE id = ?", arguments: [id]),
           let server = ID16(uuidString: row["server_id"] as String) {
            try retireDeletions(server, through: UInt64(row["cleared_seq"] as Int64), in: db)
            try dropWaiting(server, through: UInt64(row["cleared_seq"] as Int64), in: db)
        }
        try settleDeletes(id, in: db)
    }
}
