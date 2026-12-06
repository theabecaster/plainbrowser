import Foundation
import MessagesCore
import PlainSQLite

// The history log (docs/messages-account-data.md §4, protocol §9C, api §4C): every envelope the
// account's devices accept, sealed under the account's history key and kept once by the server.
// Each device uploads what it accepts and reads, behind its queue, what the others accepted. A new
// phone reads it from the start; a phone already set up finds only what its queue missed. Both go
// through the same idempotent apply as the queue, so the transcript is one.
extension MessagesEngine {
    /// How a record from the log is applied: no queue cursor, no receipts, no notifications.
    struct HistoryApply: Sendable {
        let recordID: Data
        /// Older than this device's enrollment: never unread.
        let old: Bool
    }

    /// A message whose words leave the server's copy (an unsend, a deletion).
    struct ForgetTarget: Sendable {
        let conversation: ID16
        let seq: UInt64?
        let author: ID16
        let device: ID16?
        let client: ID16
    }

    enum HistoryWire {
        struct Upload: Encodable, Sendable { let records: [Record] }
        struct Record: Codable, Sendable {
            let id: Wire.B64
            let blob: Wire.B64
        }

        struct Uploaded: Decodable, Sendable { let head: UInt64 }

        struct Page: Decodable, Sendable {
            let records: [Stored]
            let head: UInt64
            let floor: UInt64
        }

        struct Stored: Decodable, Sendable {
            let pos: UInt64
            let id: Wire.B64
            let blob: Wire.B64
        }

        struct Forget: Encodable, Sendable { let ids: [Wire.B64] }
    }

    /// What the log keeps (§9C): messages and their effects, receipts, names, group names and
    /// the account's own `sync`. Not `typing`, resends, or `met`.
    nonisolated static func isRecorded(_ body: Body, met: Bool) -> Bool {
        switch body {
        case .text, .card, .media, .unknown: !met
        case .reaction, .editText, .editCard, .unsend, .receipt, .profile, .groupMeta, .sync: true
        case .resendRequest, .resend, .typing: false
        }
    }

    /// The record of an envelope this device accepted, and its id.
    func historyRecord(_ opened: OpenedEnvelope, fields: Wire.EnvelopeFields) -> (id: Data, plain: Data)? {
        guard Self.isRecorded(opened.body, met: BodyEncoder.metNonce(opened.plaintext.body) != nil), let keys = accountDataKeys() else { return nil }
        let record = HistoryRecord.envelope(.init(
            conversation: fields.conversationID, seq: fields.seq, at: fields.at, header: opened.plaintext.header,
            headerBytes: opened.plaintext.headerBytes, body: opened.plaintext.body, sig: opened.plaintext.sig
        ))
        guard let plain = try? record.plaintext() else { return nil }
        return (keys.recordID(of: record), plain)
    }

    // MARK: Uploading

    /// Sends what waits in `history_out` and `history_forget`. A failure leaves them for the next
    /// queue batch or start.
    func flushHistory() async {
        guard !historyFlushing else {
            historyFlushAgain = true
            return
        }
        historyFlushing = true
        defer { historyFlushing = false }
        repeat {
            historyFlushAgain = false
            await flushHistoryOnce()
        } while historyFlushAgain
    }

    private func flushHistoryOnce() async {
        guard let store, let keys = accountDataKeys() else { return }
        // Forgetting first, whatever happens to uploads: an unsend must not wait on a full log.
        await flushForgets()
        await seedHistory(keys)
        for _ in 0..<1000 {
            guard let token else { return }
            let rows = (try? await store.read { db in
                try Row.fetchAll(db, sql: "SELECT record_id, record FROM history_out ORDER BY created_at, record_id LIMIT 100")
                    .map { (id: $0["record_id"] as Data, plain: $0["record"] as Data) }
            }) ?? []
            guard !rows.isEmpty else { break }
            var upload = [HistoryWire.Record]()
            var broken = [Data]()
            for row in rows {
                guard let record = HistoryRecord.parse(row.plain), let sealed = try? keys.sealRecord(record), sealed.id == row.id else {
                    broken.append(row.id)
                    continue
                }
                upload.append(HistoryWire.Record(id: Wire.B64(sealed.id), blob: Wire.B64(sealed.blob)))
            }
            if !upload.isEmpty {
                do {
                    let _: HistoryWire.Uploaded = try await api.call("POST", "/v1/history/records", token: token, body: HistoryWire.Upload(records: upload))
                } catch {
                    handleSessionError(error)
                    if error.code == "history_full" { Self.log.error("history log full on the server") }
                    return
                }
            }
            let done = rows.map(\.id)
            _ = try? await store.write { db in
                for id in done { try db.execute(sql: "DELETE FROM history_out WHERE record_id = ?", arguments: [id]) }
            }
            if !broken.isEmpty { Self.log.error("history: \(broken.count) records could not be sealed") }
        }
    }

    private func flushForgets() async {
        guard let store else { return }
        for _ in 0..<100 {
            guard let token else { return }
            let ids = (try? await store.read { db in try Data.fetchAll(db, sql: "SELECT record_id FROM history_forget LIMIT 200") }) ?? []
            guard !ids.isEmpty else { break }
            do {
                try await api.run("POST", "/v1/history/forget", token: token, body: HistoryWire.Forget(ids: ids.map { Wire.B64($0) }))
            } catch {
                handleSessionError(error)
                return
            }
            _ = try? await store.write { db in
                for id in ids { try db.execute(sql: "DELETE FROM history_forget WHERE record_id = ?", arguments: [id]) }
            }
        }
    }

    /// Takes the words of erased messages off the server's copy: their envelope and snapshot
    /// records, here and on the server (§4.3a).
    func forget(_ targets: [ForgetTarget]) async {
        guard let store, !targets.isEmpty, let keys = accountDataKeys() else { return }
        var ids = [Data]()
        for t in targets {
            ids.append(keys.snapshotRecordID(conversation: t.conversation, author: t.author, client: t.client))
            if let seq = t.seq, let device = t.device {
                ids.append(keys.envelopeRecordID(conversation: t.conversation, seq: seq, sender: t.author, senderDevice: device, client: t.client))
            }
        }
        let list = ids
        let refs = targets.map { Self.historyTarget($0.conversation, $0.author, $0.client) }
        _ = try? await store.write { db in
            // The records of its edits carry its words too.
            var all = list
            for target in refs {
                all += try Data.fetchAll(db, sql: "SELECT record_id FROM history_ref WHERE target = ?", arguments: [target])
                try db.execute(sql: "DELETE FROM history_ref WHERE target = ?", arguments: [target])
            }
            for id in all {
                try db.execute(sql: "DELETE FROM history_out WHERE record_id = ?", arguments: [id])
                try db.execute(sql: "INSERT OR IGNORE INTO history_forget (record_id) VALUES (?)", arguments: [id])
            }
        }
        Task { await self.flushHistory() }
    }

    /// The messages of a conversation up to `through`, as forget targets (read before they are
    /// deleted).
    nonisolated static func forgetTargets(_ conversationRow: Int64, server: ID16, through: UInt64?, in db: Database) throws -> [ForgetTarget] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT m.seq, m.author_device, m.client_id, c.account_id FROM message m JOIN contact c ON c.id = m.author_id
                WHERE m.conversation_id = ? AND (? IS NULL OR m.seq IS NULL OR m.seq <= ?)
                """,
            arguments: [conversationRow, through.map { Int64($0) }, through.map { Int64($0) }]
        ).compactMap { r in
            guard let author = ID16(uuidString: r["account_id"] as String), let client = ID16(blob: r["client_id"] as Data) else { return nil }
            return ForgetTarget(
                conversation: server, seq: (r["seq"] as Int64?).map { UInt64($0) }, author: author,
                device: (r["author_device"] as String?).flatMap(ID16.init(uuidString:)), client: client
            )
        }
    }

    // MARK: History from before the log

    /// Messages stored before the log existed go up once as snapshot records, a batch per run, so
    /// the first new phone after this release still gets the old chats (§9C "Snapshots").
    private func seedHistory(_ keys: AccountData.Keys) async {
        guard let store else { return }
        let now = Int64(nowMs)
        for _ in 0..<1000 {
            let more = (try? await store.write { db -> Bool in
                let ids = try Int64.fetchAll(db, sql: "SELECT message_id FROM history_seed ORDER BY message_id LIMIT 100")
                guard !ids.isEmpty else { return false }
                for id in ids {
                    try db.execute(sql: "DELETE FROM history_seed WHERE message_id = ?", arguments: [id])
                    guard let snapshot = try Self.snapshot(of: id, in: db), let plain = try? HistoryRecord.snapshot(snapshot).plaintext() else { continue }
                    let recordID = keys.snapshotRecordID(conversation: snapshot.conversation, author: snapshot.author, client: snapshot.client)
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)", arguments: [recordID, plain, now]
                    )
                    try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [recordID])
                }
                return true
            }) ?? false
            if !more { return }
        }
    }

    /// One stored message as a snapshot; nil for one that is not content (a placeholder, unsent).
    nonisolated static func snapshot(of messageID: Int64, in db: Database) throws -> HistoryRecord.Snapshot? {
        guard let r = try Row.fetchOne(
            db,
            sql: """
                SELECT m.*, c.server_id, a.account_id AS author, ra.account_id AS reply_author FROM message m
                JOIN conversation c ON c.id = m.conversation_id JOIN contact a ON a.id = m.author_id
                LEFT JOIN contact ra ON ra.id = m.reply_to_author_id WHERE m.id = ?
                """,
            arguments: [messageID]
        ), let seq = r["seq"] as Int64?, let conversation = ID16(uuidString: r["server_id"] as String),
              let author = ID16(uuidString: r["author"] as String), let client = ID16(blob: r["client_id"] as Data),
              (r["state"] as Int64) != StoredMessageState.unsent.rawValue
        else { return nil }
        let reactions = try Row.fetchAll(
            db, sql: "SELECT c.account_id, r.emoji, r.client_id, r.seq, r.sent_at FROM reaction r JOIN contact c ON c.id = r.reactor_id WHERE r.message_id = ?",
            arguments: [messageID]
        ).map {
            HistorySnapshot.Reaction(
                account: $0["account_id"], emoji: $0["emoji"], client: ID16(blob: $0["client_id"] as Data)?.uuidString ?? "",
                seq: $0["seq"], sentAt: $0["sent_at"]
            )
        }
        let s = HistorySnapshot(
            kind: r["kind"], sentAt: r["sent_at"], body: r["body"], cardURL: r["card_url"], cardTitle: r["card_title"],
            cardCaption: r["card_caption"], cardAuthor: r["card_author"], cardData: r["card_data"],
            replyClient: ID16(blob: r["reply_to_client_id"] as Data?)?.uuidString, replyAuthor: r["reply_author"],
            editCount: r["edit_count"], editedAt: r["edited_at"], lastEffectSeq: r["last_effect_seq"],
            delivered: (r["delivered"] as Int64) == 1, read: (r["read"] as Int64) == 1, reactions: reactions
        )
        guard let json = try? JSONEncoder().encode(s) else { return nil }
        return HistoryRecord.Snapshot(
            conversation: conversation, seq: UInt64(seq), at: UInt64((r["server_at"] as Int64?) ?? (r["sent_at"] as Int64)),
            author: author, client: client, json: json
        )
    }

    // MARK: Reading

    /// Reads the log from this device's cursor to its head and applies what is new. Runs after
    /// every queue catch-up and on the stream's `history` event.
    func readHistory() async {
        guard !historyReading else {
            historyReadAgain = true
            return
        }
        historyReading = true
        defer { historyReading = false }
        repeat {
            historyReadAgain = false
            await readHistoryOnce()
        } while historyReadAgain
    }

    private func readHistoryOnce() async {
        guard let store, let keys = accountDataKeys() else { return }
        await drainHistoryInbox(keys)
        for _ in 0..<10_000 {
            guard let token else { return }
            let cursor = (try? await store.read { db in
                (try db.engineValue("history.cursor")).flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } ?? 0
            }) ?? 0
            let page: HistoryWire.Page
            do { page = try await api.call("GET", "/v1/history/records?after=\(cursor)&limit=200", token: token) } catch {
                handleSessionError(error)
                return
            }
            guard self.token == token, !page.records.isEmpty else { return }
            let ids = page.records.map(\.id.data)
            let seen = (try? await store.read { db in
                Set(try ids.filter { try db.int("SELECT 1 FROM history_seen WHERE record_id = ?", [$0]) != nil })
            }) ?? []
            var through = cursor
            var touched = Set<ID16>()
            for stored in page.records {
                if !seen.contains(stored.id.data) {
                    switch keys.openRecord(id: stored.id.data, blob: stored.blob.data) {
                    case .record(let record):
                        do {
                            if try await applyHistory(record, id: stored.id.data) { touched.insert(record.conversation) }
                        } catch {
                            // A record that must wait (a fetch failed): the cursor stays before it.
                            Self.log.error("history record waits: \(String(describing: error), privacy: .public)")
                            await saveHistoryCursor(through)
                            await publishHistory(touched)
                            return
                        }
                    case .otherKey, .newerVersion, .unreadable:
                        Self.log.error("history record skipped: cannot open")
                        await markSeen(stored.id.data)
                    }
                }
                through = stored.pos
            }
            await saveHistoryCursor(through)
            await publishHistory(touched)
            if through >= page.head { return }
        }
    }

    private func saveHistoryCursor(_ pos: UInt64) async {
        _ = try? await store?.write { db in try db.setEngineValue("history.cursor", Data(String(pos).utf8)) }
    }

    private func markSeen(_ id: Data) async {
        _ = try? await store?.write { db in try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [id]) }
    }

    private func publishHistory(_ touched: Set<ID16>) async {
        guard !touched.isEmpty else { return }
        await publishAll()
        for c in touched { emit(.messagesChanged(conversationID: c.uuidString)) }
    }

    /// Records whose conversation was not here when they came: applied once it is.
    private func drainHistoryInbox(_ keys: AccountData.Keys) async {
        guard let store else { return }
        let rows = (try? await store.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT i.record_id, i.record FROM history_inbox i JOIN conversation c ON c.server_id = i.conversation_server_id
                    ORDER BY i.conversation_server_id, i.seq
                    """
            ).map { (id: $0["record_id"] as Data, plain: $0["record"] as Data) }
        }) ?? []
        var touched = Set<ID16>()
        for row in rows {
            guard let record = HistoryRecord.parse(row.plain) else { continue }
            // It leaves the inbox only once applied (or refused for good); a failed fetch keeps it.
            do {
                if try await applyHistory(record, id: row.id) { touched.insert(record.conversation) }
            } catch { continue }
            _ = try? await store.write { db in try db.execute(sql: "DELETE FROM history_inbox WHERE record_id = ?", arguments: [row.id]) }
        }
        await publishHistory(touched)
    }

    /// Applies one opened record. False when it changed nothing here (seen, waiting for its
    /// conversation, a duplicate).
    private func applyHistory(_ record: HistoryRecord, id: Data) async throws -> Bool {
        guard let store else { return false }
        let conversation = record.conversation
        let known = (try? await store.read { db in try db.conversationRowID(conversation) }) ?? nil
        guard known != nil else {
            let plain = try? record.plaintext()
            let now = nowMs
            _ = try? await store.write { db in
                guard let plain else { return }
                try db.execute(
                    sql: "INSERT OR IGNORE INTO history_inbox (record_id, conversation_server_id, seq, record, received_at) VALUES (?, ?, ?, ?, ?)",
                    arguments: [id, conversation.uuidString, Int64(record.seq), plain, Int64(now)]
                )
                try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [id])
            }
            return false
        }
        let enrolled = UInt64((try? await store.read { db in try db.int("SELECT created_at FROM account WHERE id = 1") } ?? 0) ?? 0)
        switch record {
        case .envelope(let e):
            let h = e.header
            let replayed = (try? await store.read { db in
                try db.int(
                    "SELECT 1 FROM replay WHERE sender_account = ? AND sender_device = ? AND client_id = ?",
                    [h.senderAccount.uuidString, h.senderDevice.uuidString, h.clientID.bytes]
                )
            } ?? nil) != nil
            guard !replayed, let body = try? Body.parse(e.body) else {
                await markSeen(id)
                return false
            }
            let plaintext = EnvelopePlaintext(header: h, headerBytes: e.headerBytes, body: e.body, sig: e.sig, bucket: MessagesRules.paddingBuckets[0])
            // The sender's own signature, under a key of its account's list chain: the account
            // key seals the log, but only the sender could have written the words.
            guard let key = try await historyDeviceKey(h.senderAccount, h.senderDevice), plaintext.isSigned(by: key) else {
                Self.log.error("history record skipped: signature")
                await markSeen(id)
                return false
            }
            let opened = OpenedEnvelope(plaintext: plaintext, body: body, notify: h.notify)
            let fields = Wire.EnvelopeFields(q: 0, seq: e.seq, at: e.at, conversationID: conversation, header: h)
            try await applyBody(opened, fields: fields, heldID: nil, history: HistoryApply(recordID: id, old: e.at < enrolled))
            return true
        case .snapshot(let s):
            return try await applySnapshot(s, id: id)
        }
    }

    /// A device key from any list of the account's chain, fetching the chain when this device has
    /// not seen it. Nil when no list of the account ever held the device; throws when the server
    /// could not be asked (the record waits).
    private func historyDeviceKey(_ account: ID16, _ device: ID16) async throws -> Bytes32? {
        await loadPins([account])
        if let key = trust[account]?.historicalDeviceKey(device) { return key }
        guard var t = trust[account] else { throw APIError.transport }
        let page: Wire.ListHistoryResponse
        do {
            page = try await authed { token throws(APIError) in
                try await self.api.call("GET", "/v1/accounts/\(account.uuidString)/devices/history?after=0&limit=100", token: token)
            }
        } catch {
            // No answer: the record waits. A refusal: the chain is not there to be had.
            if error.isUnknownOutcome { throw error }
            return nil
        }
        if t.addHistory(page.lists.compactMap { try? $0.parsed() }) { trust[account] = t }
        return trust[account]?.historicalDeviceKey(device)
    }

    /// A snapshot fills a message this device does not have; it never changes one it has.
    private func applySnapshot(_ s: HistoryRecord.Snapshot, id: Data) async throws -> Bool {
        guard let store, let own, let value = try? JSONDecoder().decode(HistorySnapshot.self, from: s.json) else {
            await markSeen(id)
            return false
        }
        let now = nowMs
        let parked = try await store.write { db -> [ParkedEffect]? in
            try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [id])
            guard let conversation = try Row.fetchOne(db, sql: "SELECT id, cleared_seq FROM conversation WHERE server_id = ?", arguments: [s.conversation.uuidString]),
                  s.seq > UInt64(conversation["cleared_seq"] as Int64)
            else { return nil }
            let conversationID: Int64 = conversation["id"]
            let author = try db.contactID(s.author, nowMs: now)
            guard try db.int("SELECT 1 FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?", [conversationID, author, s.client.bytes]) == nil
            else { return nil }
            let fromMe = s.author == own.account
            var replyID: Int64?
            var replyAuthor: Int64?
            if let a = value.replyAuthor.flatMap(ID16.init(uuidString:)), let c = value.replyClient.flatMap(ID16.init(uuidString:)) {
                replyAuthor = try db.contactID(a, nowMs: now)
                replyID = try db.int("SELECT id FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?", [conversationID, replyAuthor, c.bytes])
            }
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state,
                      body, card_url, card_title, card_caption, card_author, card_data, reply_to_id, reply_to_author_id, reply_to_client_id,
                      edit_count, edited_at, last_effect_seq, snapshot_seq, delivered, read, counted)
                    VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                    """,
                arguments: [
                    conversationID, author, s.client.bytes, Int64(s.seq), Int64(s.seq), value.sentAt, Int64(s.at), value.kind,
                    (fromMe ? StoredMessageState.sent : StoredMessageState.received).rawValue,
                    value.body, value.cardURL, value.cardTitle, value.cardCaption, value.cardAuthor, value.cardData, replyID, replyAuthor,
                    value.replyClient.flatMap(ID16.init(uuidString:))?.bytes, value.editCount, value.editedAt, value.lastEffectSeq,
                    value.lastEffectSeq, value.delivered, value.read,
                ]
            )
            let messageID = db.lastInsertedRowID
            for r in value.reactions {
                guard let reactor = ID16(uuidString: r.account), let client = ID16(uuidString: r.client) else { continue }
                let contact = try db.contactID(reactor, nowMs: now)
                let last = try db.int("SELECT seq FROM reaction WHERE message_id = ? AND reactor_id = ?", [messageID, contact])
                guard last.map({ $0 < r.seq }) ?? true else { continue }
                try db.execute(
                    sql: "INSERT OR REPLACE INTO reaction (message_id, reactor_id, emoji, client_id, seq, sent_at) VALUES (?, ?, ?, ?, ?, ?)",
                    arguments: [messageID, contact, r.emoji, client.bytes, r.seq, r.sentAt]
                )
            }
            try Self.bumpConversation(conversationID, seq: s.seq, at: s.at, unread: false, in: db)
            try db.execute(
                sql: "UPDATE message SET reply_to_id = ? WHERE conversation_id = ? AND reply_to_author_id = ? AND reply_to_client_id = ? AND reply_to_id IS NULL",
                arguments: [messageID, conversationID, author, s.client.bytes]
            )
            return try Row.fetchAll(
                db, sql: "SELECT id, effect, seq FROM pending_effect WHERE conversation_id = ? AND target_author_id = ? AND target_client_id = ? ORDER BY seq",
                arguments: [conversationID, author, s.client.bytes]
            ).map { ParkedEffect(id: $0["id"], bytes: $0["effect"], seq: UInt64($0["seq"] as Int64)) }
        }
        guard let parked else { return false }
        await applyParked(parked, conversation: s.conversation)
        return true
    }
}

/// A stored message as a snapshot record carries it (§9C "Snapshots"): the app's own format.
struct HistorySnapshot: Codable, Sendable {
    struct Reaction: Codable, Sendable {
        var account: String
        var emoji: String?
        var client: String
        var seq: Int64
        var sentAt: Int64
    }

    var kind: Int64
    var sentAt: Int64
    var body: String?
    var cardURL: String?
    var cardTitle: String?
    var cardCaption: String?
    var cardAuthor: String?
    var cardData: Data?
    var replyClient: String?
    var replyAuthor: String?
    var editCount: Int64
    var editedAt: Int64?
    var lastEffectSeq: Int64
    var delivered: Bool
    var read: Bool
    var reactions: [Reaction]
}
