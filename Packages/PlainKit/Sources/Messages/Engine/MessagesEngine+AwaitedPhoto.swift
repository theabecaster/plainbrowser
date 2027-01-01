import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

/// A photo whose message came before its object (protocol §9, `later`): what names the object, the
/// questions for one whose edit was lost, and which devices can take such a message.
extension MessagesEngine {
    /// Nothing says that its object is up. `auto` is set once its sender or the server did, and ends with
    /// a load that came to nothing.
    nonisolated static func awaitedSQL(_ table: String? = "a") -> String {
        let t = table.map { $0 + "." } ?? ""
        return "(\(t)direction = 0 AND \(t)later = 1 AND \(t)object_n = 0 AND \(t)auto = 0 AND \(t)state != 2)"
    }

    nonisolated static var awaitedSQL: String { awaitedSQL("a") }

    // MARK: Its object

    /// The attachment's row, when the edit is for a photo of `message` that still waits for it. The caller
    /// has checked who wrote both.
    nonisolated static func applyObjectEdit(_ edit: Body.ObjectEdit, message: Int64, nowMs: UInt64, in db: Database) throws -> Int64? {
        // A load that runs finds `state` 0: it installs nothing and gives nothing back (`loadAwaited`).
        try Int64.fetchOne(
            db,
            sql: """
                UPDATE attachment SET server_id = ?, expires_at = ?, object_n = ?, state = 0, auto = 1, attempts = 0, next_attempt_at = 0, updated_at = ?
                WHERE message_id = ? AND position = ? AND kind = ? AND direction = 0 AND later = 1 AND sha256 = ? AND state != 2 AND object_n < ?
                RETURNING id
                """,
            arguments: [
                edit.id.uuidString, Int64(clamping: edit.expiresAt), edit.n, Int64(nowMs), message, edit.index, StoredAttachmentKind.photo.rawValue,
                edit.sha256.raw, edit.n,
            ]
        )
    }

    /// A load that runs is of what was named before: it ends first, and the row loads again after it.
    func loadAwaited(_ rows: [Int64], conversation: ID16) {
        guard let s = scope else { return }
        for row in rows {
            guard let running = s.loadTasks[row] else { continue }
            s.askedLoads.insert(row)
            s.stoppingLoads.insert(row)
            running.task.cancel()
        }
        startLoads(rows, conversation: conversation)
    }

    /// An edit named the object of a load that ends: what came of it stays for the next one.
    func isNamedAgain(_ row: Int64, _ serverID: String) async -> Bool {
        guard let store = scope?.store else { return false }
        return await Task {
            (try? await store.read { db in
                try db.int("SELECT 1 FROM attachment WHERE id = ? AND server_id = ? AND later = 1 AND state IN (0, 1)", [row, serverID])
            }) ?? nil
        }.value != nil
    }

    nonisolated static func forgetRecord(_ id: Data, in db: Database) throws {
        try db.execute(sql: "DELETE FROM history_out WHERE record_id = ?", arguments: [id])
        try db.execute(sql: "INSERT OR IGNORE INTO history_forget (record_id) VALUES (?)", arguments: [id])
    }

    /// Of a message that went before it came here: its edits were here first.
    nonisolated static func forgetEdits(of target: Data, in db: Database) throws {
        for id in try Data.fetchAll(db, sql: "SELECT record_id FROM history_ref WHERE target = ?", arguments: [target]) { try forgetRecord(id, in: db) }
        try db.execute(sql: "DELETE FROM history_ref WHERE target = ?", arguments: [target])
    }

    // MARK: Its edit was lost

    struct AwaitedQuestion: Sendable {
        let object: SealedObject
        let conversation: ID16
        let askedAt: Int64
        let asks: Int64
    }

    /// The object often lies under the first id: a chat that opens asks for it, off the opening's path.
    func askForAwaitedPhotos() {
        guard let s = scope, active, !s.visibleConversations.isEmpty else { return }
        let before = s.awaitedQuestions, conversations = s.visibleConversations
        s.awaitedQuestions = Self.$bound.withValue(s.key) {
            Task {
                await before?.value
                await self.askForAwaited(in: conversations)
            }
        }
    }

    private func askForAwaited(in conversations: [ID16]) async {
        guard let s = scope, s.live, let store = s.store, let token = s.token else { return }
        let now = nowMs
        // Nearly always none: the read spares the write.
        guard let found = try? await store.read({ db in try Self.dueQuestions(conversations, nowMs: now, in: db) }), !found.isEmpty, s.live else { return }
        // Noted before it is asked, so a run that ends in between never asks without end.
        let due = await store.attempt("messages.noteQuestions") { db -> [AwaitedQuestion] in
            let due = try Self.dueQuestions(conversations, nowMs: now, in: db)
            for one in due {
                try db.execute(sql: "UPDATE attachment SET asked_at = ?, asks = asks + 1 WHERE id = ?", arguments: [Int64(now), one.object.row])
            }
            return due
        }
        for one in due ?? [] {
            guard s.live, !Task.isCancelled else { return }
            do {
                _ = try await downloadAddress(one.object, s, token: token)
            } catch let error as APIError {
                if handleBestEffortSessionError(error, session: s.key, token: token) { return }
                // `not_ready` is an answer, though a 503: the upload is still on its way.
                if case .http(_, "not_ready", _, _) = error { continue }
                if error.isUnknownOutcome { await takeBack(one, askedAt: now, in: store) }
                continue
            } catch {
                await takeBack(one, askedAt: now, in: store)
                continue
            }
            guard s.live else { return }
            let isThere = await store.attempt("messages.awaitedIsThere") { db -> Bool in
                try db.execute(
                    sql: "UPDATE attachment AS a SET auto = 1, attempts = 0, next_attempt_at = 0 WHERE id = ? AND server_id = ? AND state = 0 AND \(Self.awaitedSQL)",
                    arguments: [one.object.row, one.object.serverID]
                )
                return db.changesCount > 0
            }
            guard s.live else { return }
            if isThere == true { startLoads([one.object.row], conversation: one.conversation) }
        }
    }

    /// The server did not hear it: it was no question.
    private func takeBack(_ one: AwaitedQuestion, askedAt: UInt64, in store: SessionStore) async {
        await store.attempt("messages.takeBackQuestion") { db -> Void in
            try db.execute(
                sql: "UPDATE attachment SET asked_at = ?, asks = ? WHERE id = ? AND asked_at = ?",
                arguments: [one.askedAt, one.asks, one.object.row, Int64(askedAt)]
            )
        }
    }

    /// Whether a photo asked for `asks` times, last at `asked_at`, is asked for again at `?2`. A clock that
    /// was set back never silences it.
    nonisolated static let isQuestionDueSQL: String = {
        let gaps = FixedChoices.messagesAwaitedAskGaps.map { Int64($0 * 1000) }
        let cases = gaps.dropLast().enumerated().map { "WHEN \($0.offset + 1) THEN \($0.element)" }.joined(separator: " ")
        return "(a.asks = 0 OR a.asked_at > ?2 OR ?2 - a.asked_at >= CASE a.asks \(cases) ELSE \(gaps.last ?? 0) END)"
    }()

    /// The first two terms are those of `attachment_on_awaited`, which the read starts from. The longest
    /// unasked first, so a few new ones never keep an old one from its turn.
    nonisolated static let dueQuestionsSQL = """
        SELECT a.id, a.server_id, a.byte_size, a.sha256, a.asked_at, a.asks FROM attachment a JOIN message m ON m.id = a.message_id
          JOIN conversation c ON c.id = m.conversation_id
        WHERE a.later = 1 AND a.object_n = 0 AND \(awaitedSQL) AND a.state = 0 AND a.server_id IS NOT NULL AND a.key IS NOT NULL
          AND c.server_id = ?1 AND m.state != 4 AND coalesce(m.server_at, m.sent_at) > ?3 AND \(isQuestionDueSQL)
        ORDER BY a.asked_at, m.sort_key DESC, a.position LIMIT ?4
        """

    nonisolated static func dueQuestions(_ conversations: [ID16], nowMs: UInt64, in db: Database) throws -> [AwaitedQuestion] {
        let now = Int64(nowMs)
        var due: [AwaitedQuestion] = []
        for conversation in conversations {
            let rows = try Row.fetchAll(
                db, sql: dueQuestionsSQL,
                arguments: [
                    conversation.uuidString, now, now - Int64(FixedChoices.messagesAwaitedAskFor * 1000), FixedChoices.messagesAwaitedAskAtOnce - due.count,
                ]
            )
            for r in rows {
                guard let sha: Data = r["sha256"], let hash = Bytes32(sha) else { continue }
                due.append(AwaitedQuestion(
                    object: SealedObject(row: r["id"], serverID: r["server_id"], size: Int(r["byte_size"] as Int64), sha256: hash),
                    conversation: conversation, askedAt: r["asked_at"], asks: r["asks"]
                ))
            }
        }
        return due
    }

    // MARK: Who can take one

    /// What the device that wrote a `receipt` or `sync` takes. Said without `later`, whatever the time it
    /// carries, it went back to an older build; said with it, only if that is newer than the last such word.
    /// - Parameter isLive: from the queue, which alone teaches it. What the log or a hold brings can only end
    ///   it, and only when newer: the log's copy may come first, and the queue's is then a duplicate.
    nonisolated static func noteAbilities(
        _ body: Body, _ bytes: Data, header: EnvelopeHeader, own: OwnIdentity, isLive: Bool, nowMs: UInt64, in db: Database
    ) throws {
        switch body {
        case .receipt, .sync: break
        default: return
        }
        guard header.senderDevice != own.device else { return }
        let device = header.senderDevice.uuidString, account = header.senderAccount.uuidString, sent = Int64(clamping: header.senderTs)
        if Body.abilities(in: bytes).contains(MessagesRules.canLater) {
            // A device that left its account's list may still have words on their way.
            guard isLive, try db.int(
                "SELECT 1 FROM contact_device d JOIN contact c ON c.id = d.contact_id WHERE c.account_id = ? AND d.device_id = ? AND d.removed = 0",
                [account, device]
            ) != nil else { return }
            try db.execute(
                sql: """
                    INSERT INTO device_can (device_id, account_id, later, told_at, denied_at) VALUES (?, ?, 1, ?, 0)
                    ON CONFLICT (device_id) DO UPDATE SET later = 1, told_at = CASE WHEN later = 1 THEN max(told_at, excluded.told_at) ELSE excluded.told_at END
                    WHERE ? > denied_at
                    """,
                arguments: [device, account, min(sent, Int64(nowMs)), sent]
            )
        } else {
            if !isLive {
                // Older than any word that still holds: a whole log read again writes nothing here.
                guard sent > Int64(nowMs) - Int64(FixedChoices.messagesAbilityLife * 1000),
                      try db.int("SELECT 1 FROM device_can WHERE device_id = ? AND (told_at >= ? OR denied_at >= ?)", [device, sent, sent]) == nil
                else { return }
            }
            try db.execute(
                sql: """
                    INSERT INTO device_can (device_id, account_id, later, told_at, denied_at) VALUES (?, ?, 0, 0, ?)
                    ON CONFLICT (device_id) DO UPDATE SET later = 0, denied_at = max(denied_at, excluded.denied_at)
                    """,
                arguments: [device, account, sent]
            )
        }
    }

    nonisolated static func takesLater(_ device: ID16, nowMs: UInt64, in db: Database) throws -> Bool {
        try db.int(
            "SELECT 1 FROM device_can WHERE device_id = ? AND later = 1 AND told_at > ?",
            [device.uuidString, Int64(nowMs) - Int64(FixedChoices.messagesAbilityLife * 1000)]
        ) != nil
    }

    nonisolated static func forgetAbilities(of account: ID16, except devices: Set<ID16>, in db: Database) throws {
        for device in try String.fetchAll(db, sql: "SELECT device_id FROM device_can WHERE account_id = ?", arguments: [account.uuidString])
            where ID16(uuidString: device).map({ !devices.contains($0) }) ?? true {
            try db.execute(sql: "DELETE FROM device_can WHERE device_id = ?", arguments: [device])
        }
    }

    /// What this device last told the account's other devices.
    private struct ToldAbilities: Codable {
        static let key = "can.told"
        var at: UInt64
        var can: [String]
        var devices: [String]
    }

    /// They get no receipts from this one, so they are told: by a new build, to a new device, and again
    /// before they forget it.
    func tellOwnDevices() async {
        guard let s = scope, s.live, let store = s.store, let own, let list = s.trust[own.account]?.head.list else { return }
        let others = list.devices.map(\.deviceID).filter { $0 != own.device }.map(\.uuidString).sorted(), now = nowMs
        guard !others.isEmpty else { return }
        @Sendable func isDue(_ db: Database) throws -> Bool {
            guard let data = try db.engineValue(ToldAbilities.key), let told = try? JSONDecoder().decode(ToldAbilities.self, from: data) else { return true }
            return told.can != BodyEncoder.abilities || !Set(others).isSubset(of: told.devices) || told.at > now
                || now - told.at >= UInt64(FixedChoices.messagesAbilityRepeat * 1000)
        }
        guard (try? await store.read(isDue)) == true, s.live else { return }
        let isQueued = await store.attempt("messages.tellOwnDevices") { db -> Bool in
            // With no chat to carry it, it stays due.
            guard try isDue(db), let conversation = try db.int(
                "SELECT id FROM conversation WHERE state = 0 AND outgoing_request = 0 ORDER BY last_activity_at DESC, id DESC LIMIT 1"
            ) else { return false }
            let content = OutboxContent(body: BodyEncoder.syncCan(), envelopeClass: EnvelopeClass.selfCopy.rawValue, audience: .own)
            try Self.enqueue(
                content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: conversation, messageID: nil, nowMs: now, in: db
            )
            try db.setEngineValue(ToldAbilities.key, try JSONEncoder().encode(ToldAbilities(at: now, can: BodyEncoder.abilities, devices: others)))
            return true
        }
        if isQueued == true { wakeOutbox() }
    }
}
