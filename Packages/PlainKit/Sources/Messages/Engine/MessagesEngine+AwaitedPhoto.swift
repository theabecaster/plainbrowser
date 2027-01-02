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

    /// What this device last told the account's other devices, when the server took it. `devices`: those
    /// the word was sealed for; one the server calls dormant, or without a prekey, is told once it is back.
    private struct ToldAbilities: Codable {
        static let key = "can.told"
        var takenAt: UInt64
        var can: [String]
        var devices: [String]
    }

    /// From a try until the server takes the word. In the store, so reconnects and relaunches add no tries.
    struct WordRest: Codable {
        static let key = "can.rest"
        var until: UInt64
        /// Chats that could not carry it: another one is next.
        var refused: [ID16] = []
    }

    /// They get no receipts from this one, so they are told: by a new build, to a new device, and again
    /// before they forget it. Owed until the server took it. Nobody waits for this word, so it is no item of
    /// the outbox: it goes while that has nothing to do, and gives way to the next send.
    func tellOwnDevices() async {
        guard let s = scope, s.live else { return }
        s.isWordOwed = true
        tellWhenQuiet()
        await s.ownWord?.value
    }

    /// Asked again at the end of each drain (`drainOutbox`).
    func tellWhenQuiet() {
        guard let s = scope, s.live, active, s.isWordOwed, s.ownWord == nil, s.serverWaits[.bundles] == nil,
              !s.draining, !s.outboxWoken, !s.outboxResting, s.uploadTasks.isEmpty
        else { return }
        s.isWordOwed = false
        s.ownWord = Self.$bound.withValue(s.key) {
            LifecycleGateContext.$heldEngines.withValue([]) {
                Task {
                    let isTold = await self.tellNow(s)
                    s.ownWord = nil
                    // Asked for meanwhile, or the drain it gave way to may have ended first.
                    let looksAgain = s.isWordOwed || Task.isCancelled
                    if !isTold { s.isWordOwed = true }
                    if looksAgain { self.tellWhenQuiet() }
                }
            }
        }
    }

    /// False while it stays owed.
    private func tellNow(_ s: AccountSession) async -> Bool {
        guard let store = s.store, let token = s.token, let own = s.own, let deviceKey = s.deviceKey, let list = s.trust[own.account]?.head.list
        else { return false }
        let others = list.devices.map(\.deviceID).filter { $0 != own.device }.map(\.uuidString).sorted(), now = nowMs
        guard !others.isEmpty else { return true }
        enum Look { case isTold, notNow, goes(ID16, WordRest, Set<String>) }
        let look = try? await store.read { db -> Look in
            var untold = Set(others)
            if let data = try db.engineValue(ToldAbilities.key), let told = try? JSONDecoder().decode(ToldAbilities.self, from: data),
               told.can == BodyEncoder.abilities, told.takenAt <= now,
               now - told.takenAt < UInt64(FixedChoices.messagesAbilityRepeat * 1000) { untold.subtract(told.devices) }
            if untold.isEmpty { return .isTold }
            var rest = try db.engineValue(WordRest.key).flatMap { try? JSONDecoder().decode(WordRest.self, from: $0) } ?? WordRest(until: 0)
            // One that ends later than any could was written before this device's clock went back.
            let isResting = rest.until > now && rest.until - now <= UInt64(FixedChoices.messagesRetryAfterRange.upperBound * 1000)
            guard !isResting, try db.serverWait(.bundles, now: now) == nil,
                  try db.int("SELECT 1 FROM outbox o WHERE o.state IN (1, 2) AND \(Self.firstInLine) AND NOT \(Self.waitsForFriend("o")) LIMIT 1") == nil
            else { return .notNow }
            let chats = try String.fetchAll(
                db, sql: "SELECT server_id FROM conversation WHERE state = 0 AND outgoing_request = 0 ORDER BY last_activity_at DESC, id DESC"
            ).compactMap(ID16.init(uuidString:))
            // With no chat to carry it, it stays owed.
            let free = chats.filter { !rest.refused.contains($0) }
            if free.isEmpty { rest.refused = [] }
            guard let chat = free.first ?? chats.first else { return .notNow }
            rest.until = now + UInt64(FixedChoices.messagesAbilityRetry * 1000)
            return .goes(chat, rest, untold)
        }
        if case .isTold? = look { return true }
        // Noted before it goes, so one that is cut off rests too.
        guard case .goes(let chat, var rest, let untold)? = look, await keepRest(rest, in: store) else { return false }
        for isSecond in [false, true] {
            let bundle: Wire.BundleRequest, reached: Set<String>
            switch await sealWord(in: chat, for: untold, s, own: own, deviceKey: deviceKey) {
            case .sealed(let b, let devices): (bundle, reached) = (b, devices)
            case .notNow(let wait):
                await restEnds(wait)
                return false
            case .nobody: return true
            case .chatCannot:
                await restEnds(nil, chatCannot: true)
                return false
            }
            guard s.live, !Task.isCancelled else { return false }
            do {
                let _: Wire.BundleResponse = try await api.call("POST", "/v1/bundles", token: token, body: bundle)
            } catch {
                guard s.live, !handleBestEffortSessionError(error, session: s.key, token: token), case .http(let status, let code, _, let wait) = error
                else { return false }
                // Its devices or their keys changed: they are read again.
                if status == 409, code != "membership_stale", !isSecond {
                    s.offered[own.account] = nil
                    continue
                }
                await restEnds(wait, chatCannot: status == 409 || ["not_member", "not_found", "request_pending", "forbidden"].contains(code))
                return false
            }
            guard s.live else { return false }
            let told = ToldAbilities(takenAt: now, can: BodyEncoder.abilities, devices: others.filter(reached.contains))
            let isAll = told.devices.count == others.count
            // Stored also when a send cuts it off now.
            return await Task {
                // With one left the rest stays: the next connect after it looks again.
                await store.attempt("messages.tellOwnDevices") { db -> Void in
                    try db.setEngineValue(ToldAbilities.key, try JSONEncoder().encode(told))
                    if isAll { try db.setEngineValue(WordRest.key, nil) }
                } != nil
            }.value
        }
        return false

        /// What an answer said holds also when a send cut the try off.
        func restEnds(_ wait: TimeInterval?, chatCannot: Bool = false) async {
            guard s.live, wait != nil || chatCannot else { return }
            if let wait { rest.until = max(rest.until, nowMs + UInt64(wait * 1000)) }
            if chatCannot { rest.refused.append(chat) }
            _ = await Task { [rest] in await self.keepRest(rest, in: store) }.value
        }
    }

    private func keepRest(_ rest: WordRest, in store: SessionStore) async -> Bool {
        await store.attempt("messages.wordRests") { db -> Void in try db.setEngineValue(WordRest.key, try JSONEncoder().encode(rest)) } != nil
    }

    private enum SealedWord {
        case sealed(Wire.BundleRequest, devices: Set<String>)
        /// The time is one the server named.
        case notNow(TimeInterval?)
        case chatCannot
        /// None of them can be reached now.
        case nobody
    }

    /// For all own devices that can be reached, when one of `untold` is among them.
    private func sealWord(
        in conversation: ID16, for untold: Set<String>, _ s: AccountSession, own: OwnIdentity, deviceKey: DeviceKey
    ) async -> SealedWord {
        let now = nowMs, known = s.offered[own.account]
        let names = Set((known?.devices ?? [:]).keys.map(\.uuidString))
        if known.map({ now - min(now, $0.at) >= MessagesRules.hourMs }) ?? true || !untold.isSubset(of: names) {
            // Whole even when a send comes, so the list it brings is stored. The send waits for none of it: it
            // needs the same devices, and reads them itself.
            let failed = await Task { () async -> APIError? in
                do throws(APIError) { try await self.refreshDevices(own.account, yields: true) } catch { return error }
                return nil
            }.value
            if case .http(_, _, _, let wait)? = failed { return .notNow(wait) }
            guard failed == nil else { return .notNow(nil) }
        }
        guard s.live, !Task.isCancelled else { return .notNow(nil) }
        let chain = await localChain(of: conversation)
        guard s.live, !Task.isCancelled else { return .notNow(nil) }
        guard let chain, chain.sendRefusal(for: own.account) == nil else { return .chatCannot }
        guard case .success(let audience) = planAudience(members: [own.account], own: own.account, nowMs: now) else { return .notNow(nil) }
        let devices = Set(audience.targets.map(\.device.uuidString))
        guard !devices.isDisjoint(with: untold) else { return .nobody }
        let content = OutboxContent(body: BodyEncoder.syncCan(), envelopeClass: EnvelopeClass.selfCopy.rawValue, audience: .own)
        let bundle = try? BundleSealer.seal(
            content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversation: conversation,
            version: chain.sendState.version, hash: chain.sendState.hash,
            sender: .init(account: own.account, device: own.device, key: deviceKey), targets: audience.targets, excluded: []
        )
        return bundle.map { .sealed($0, devices: devices) } ?? .notNow(nil)
    }
}
