import Foundation
import MessagesCore
import PlainSQLite

// Countdowns on messages (docs/research/chat-timer-plan.md §13, §14): what the store keeps for
// them, the fold read for the conversation and for the reminders, and the sender's changes. The
// rules themselves are MessagesCore's (`CountdownBody`, `CountdownTimeline`); this file only
// stores events and reads them back.

/// `countdown_event.kind`.
enum StoredCountdownEvent: Int64 {
    case extend = 1
    case cancel = 2
    case reaction = 3
}

extension MessagesEngine {
    /// Server now, ms (chat-timer-plan §14 G2): the engine's clock until the server's `Date` came.
    var serverNowMs: UInt64 { ServerTime.shared.now(wallMs: nowMs) }

    // MARK: Storing (inside the apply or send transaction)

    /// A text or card message just stored: its countdown member, if it carries a valid one.
    /// `void`: stored while the chat was a request (§14 P15), never a countdown. When
    /// `createdAtServerMs` is supplied (sampled server time, ms) and the message has no `server_at`
    /// yet, stamps the new `countdown_known` row in the same server-time clock that retention
    /// compares against; when `nil`, leaves `created_at` `NULL` until `server_at` or a sampled
    /// clock arrives.
    nonisolated static func recordCountdown(
        _ body: Data, messageID: Int64, conversationRow: Int64, sender: ID16, client: ID16,
        createdAtServerMs: UInt64? = nil, in db: Database
    ) throws {
        guard let c = CountdownBody.countdown(inBody: body) else { return }
        let state = try db.int("SELECT state FROM conversation WHERE id = ?", [conversationRow]) ?? 0
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO countdown (message_id, conversation_id, sender_account, client_id, duration_s, line, void)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                messageID, conversationRow, sender.uuidString, client.bytes, Int64(c.durationS), c.line.map { Int64($0) },
                state == StoredConversationState.request.rawValue ? 1 : 0,
            ]
        )
        if let createdAtServerMs {
            try db.execute(
                sql: """
                    UPDATE countdown_known
                    SET created_at = ?
                    WHERE conversation_id = ? AND sender_account = ? AND client_id = ? AND created_at IS NULL
                    """,
                arguments: [Int64(clamping: createdAtServerMs), conversationRow, sender.uuidString, client.bytes]
            )
        }
    }

    /// A text message that carries a `countdown_change`: kept as an event when its reply header
    /// names the target and the change comes from the target's sender (§13.1). `seq`/`at` nil
    /// for this device's own send until the server accepts it.
    nonisolated static func recordCountdownChange(
        _ body: Data, reply: ReplyTarget?, conversationRow: Int64, sender: ID16, client: ID16, seq: UInt64?, at: UInt64?, in db: Database
    ) throws {
        guard let change = CountdownBody.change(inBody: body), let reply, reply.clientID == change.target, reply.senderAccount == sender
        else { return }
        let kind: StoredCountdownEvent = if case .extend = change { .extend } else { .cancel }
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO countdown_event (account, client_id, conversation_id, target_sender, target_client, kind, seq, at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                sender.uuidString, client.bytes, conversationRow, sender.uuidString, change.target.bytes, kind.rawValue,
                seq.map { Int64($0) }, at.map { Int64($0) },
            ]
        )
    }

    /// A reaction on a message that carries a countdown: every reaction is an event (an answer,
    /// or one that clears it), with its own `seq` and `at` (§13.2).
    nonisolated static func recordCountdownReaction(
        _ body: Data, emoji: String, remove: Bool, messageID: Int64, conversationRow: Int64, reactor: ID16, client: ID16, seq: UInt64,
        at: UInt64, in db: Database
    ) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT sender_account, client_id FROM countdown WHERE message_id = ?", arguments: [messageID])
        else { return }
        let answer = CountdownBody.answer(inBody: body, emoji: emoji, remove: remove)
        try db.execute(
            sql: """
                INSERT INTO countdown_event (account, client_id, conversation_id, target_sender, target_client, kind, answer, seq, at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (account, client_id) DO UPDATE SET seq = coalesce(countdown_event.seq, excluded.seq),
                  at = coalesce(countdown_event.at, excluded.at)
                """,
            arguments: [
                reactor.uuidString, client.bytes, conversationRow, row["sender_account"] as String, row["client_id"] as Data,
                StoredCountdownEvent.reaction.rawValue, answer?.rawValue, Int64(seq), Int64(at),
            ]
        )
    }

    /// A reaction whose target has not arrived: its event, in case the target is a countdown. The
    /// fold reads it only for a countdown; the row it adds otherwise is never read.
    nonisolated static func recordReactionEvent(
        _ body: Data, emoji: String, remove: Bool, conversationRow: Int64, targetSender: ID16, targetClient: ID16, reactor: ID16, client: ID16,
        seq: UInt64, at: UInt64, in db: Database
    ) throws {
        let answer = CountdownBody.answer(inBody: body, emoji: emoji, remove: remove)
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO countdown_event (account, client_id, conversation_id, target_sender, target_client, kind, answer, seq, at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                reactor.uuidString, client.bytes, conversationRow, targetSender.uuidString, targetClient.bytes, StoredCountdownEvent.reaction.rawValue,
                answer?.rawValue, Int64(seq), Int64(at),
            ]
        )
    }

    /// The server accepted one of this device's own sends: a change event takes its `seq`/`at`.
    nonisolated static func settleCountdownEvent(client: ID16, account: ID16, seq: UInt64, at: UInt64?, in db: Database) throws {
        try db.execute(
            sql: "UPDATE countdown_event SET seq = coalesce(seq, ?), at = coalesce(at, ?) WHERE account = ? AND client_id = ?",
            arguments: [Int64(seq), at.map { Int64($0) }, account.uuidString, client.bytes]
        )
    }

    /// `text` with the countdown's compatibility line put back when the message had one and the
    /// new words lack it (§14 T16, T25).
    nonisolated static func keepingCountdownLine(_ text: String, of messageID: Int64, body: String?, in db: Database) throws -> String {
        guard let line = try db.int("SELECT line FROM countdown WHERE message_id = ?", [messageID]), let body else { return text }
        let units = Array(body.utf16)
        let count = Int(line)
        guard count < units.count else { return text }
        let tail = Array(units[(units.count - count)...])
        let suffix = String(utf16CodeUnits: tail, count: tail.count)
        guard suffix.hasPrefix("\n⏱"), !text.hasSuffix(suffix) else { return text }
        return text + suffix
    }

    // MARK: Reading

    /// One countdown's facts for the fold, read from the store.
    struct CountdownRead: Sendable {
        var key: String
        var messageID: Int64
        var conversationRow: Int64
        var conversationServerID: String
        var sender: ID16
        var client: ID16
        var durationS: UInt64
        var line: Int?
        /// nil until the server accepted the countdown message (own, on its way).
        var origin: CountdownTimeline.Origin?
        var sentAtMs: UInt64
        var unsent: Bool
        var state: CountdownTimeline.State?
        /// This account's shown reaction's answer (its own tap included while on its way).
        var myAnswer: CountdownAnswer?
    }

    /// Reads and folds the countdowns of `messageIDs` (rows of `conversationRow`), keyed by row.
    nonisolated static func readCountdowns(_ messageIDs: [Int64], conversationRow: Int64, me: String, in db: Database) throws -> [Int64: CountdownRead] {
        guard !messageIDs.isEmpty else { return [:] }
        let marks = messageIDs.map { _ in "?" }.joined(separator: ",")
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT d.message_id, d.sender_account, d.client_id, d.duration_s, d.line, m.seq, m.server_at, m.sent_at, m.state, c.server_id
                FROM countdown d JOIN message m ON m.id = d.message_id JOIN conversation c ON c.id = d.conversation_id
                WHERE d.void = 0 AND d.message_id IN (\(marks))
                """,
            arguments: StatementArguments(messageIDs)
        )
        guard !rows.isEmpty else { return [:] }
        // Every non-void countdown of the senders here, for the hourly cap and replacement (§13.1).
        var bySender = [String: [(seq: UInt64, at: UInt64, message: Int64)]]()
        for r in try Row.fetchAll(
            db,
            sql: """
                SELECT d.sender_account, d.message_id, m.seq, m.server_at FROM countdown d JOIN message m ON m.id = d.message_id
                WHERE d.conversation_id = ? AND d.void = 0 AND m.seq IS NOT NULL AND m.server_at IS NOT NULL
                """,
            arguments: [conversationRow]
        ) {
            bySender[r["sender_account"], default: []].append((UInt64(r["seq"] as Int64), UInt64(r["server_at"] as Int64), r["message_id"]))
        }
        var capped = Set<Int64>()
        for (_, list) in bySender {
            let over = CountdownTimeline.overCap(list.map { ($0.seq, $0.at) })
            for c in list where over.contains(c.seq) { capped.insert(c.message) }
        }
        var out = [Int64: CountdownRead]()
        for r in rows {
            let messageID: Int64 = r["message_id"]
            guard !capped.contains(messageID), let sender = ID16(uuidString: r["sender_account"]), let client = ID16(blob: r["client_id"] as Data),
                  let conversationServer = ID16(uuidString: r["server_id"])
            else { continue }
            let duration = UInt64(r["duration_s"] as Int64)
            let unsent = (r["state"] as Int64) == StoredMessageState.unsent.rawValue
            var read = CountdownRead(
                key: CountdownBody.key(conversation: conversationServer, sender: sender, clientID: client), messageID: messageID,
                conversationRow: conversationRow, conversationServerID: r["server_id"], sender: sender, client: client, durationS: duration,
                line: (r["line"] as Int64?).map(Int.init), origin: nil, sentAtMs: UInt64(r["sent_at"] as Int64), unsent: unsent, state: nil, myAnswer: nil
            )
            if let seq = r["seq"] as Int64?, let at = r["server_at"] as Int64? {
                let origin = CountdownTimeline.Origin(seq: UInt64(seq), at: UInt64(at), durationS: duration, sender: sender)
                read.origin = origin
                var events = [CountdownTimeline.Event]()
                for e in try Row.fetchAll(
                    db,
                    sql: """
                        SELECT account, kind, answer, seq, at FROM countdown_event
                        WHERE conversation_id = ? AND target_sender = ? AND target_client = ? AND seq IS NOT NULL AND at IS NOT NULL
                        """,
                    arguments: [conversationRow, sender.uuidString, client.bytes]
                ) {
                    guard let account = ID16(uuidString: e["account"]), let kind = StoredCountdownEvent(rawValue: e["kind"]) else { continue }
                    let k: CountdownTimeline.Kind = switch kind {
                    case .extend: .extend
                    case .cancel: .cancel
                    case .reaction: .reaction((e["answer"] as String?).flatMap(CountdownAnswer.init(rawValue:)))
                    }
                    events.append(.init(seq: UInt64(e["seq"] as Int64), at: UInt64(e["at"] as Int64), account: account, kind: k))
                }
                // A newer non-void countdown of the same sender replaces it (§13.1).
                for other in bySender[sender.uuidString] ?? [] where other.seq > UInt64(seq) && !capped.contains(other.message) {
                    events.append(.init(seq: other.seq, at: other.at, account: sender, kind: .replacedBy))
                }
                if unsent { events.append(.init(seq: UInt64.max, at: UInt64.max, account: sender, kind: .unsend)) }
                read.state = CountdownTimeline.fold(origin, events: events)
            }
            // This account's answer: the fold's, unless this device's own answer is still on its
            // way (an outbox row not failed or expired): that one counts here at once (§14.8 R11).
            if let meID = ID16(uuidString: me) { read.myAnswer = read.state?.answers[meID] }
            // Read from the outbox itself, so another device's newer reaction replacing the
            // shared row never hides it (code review B2 #4).
            if let data = try Data.fetchOne(
                db, sql: "SELECT content FROM outbox WHERE message_id = ? AND kind = 3 AND state IN (0, 1, 2) ORDER BY id DESC LIMIT 1",
                arguments: [messageID]
            ), let content = try? JSONDecoder().decode(OutboxContent.self, from: data),
               case .reaction(_, _, let emoji, let remove)? = try? Body.parse(content.body) {
                read.myAnswer = CountdownBody.answer(inBody: content.body, emoji: emoji, remove: remove)
            }
            out[messageID] = read
        }
        return out
    }

    /// Drops `item` when it is a countdown answer whose countdown stopped before it could leave:
    /// the outbox row and its local reaction go (code review B2 #3). True when dropped.
    func dropExpiredAnswer(_ item: OutboxItem) async -> Bool {
        guard item.kind == .reaction, let store, let me = own?.account.uuidString,
              case .reaction(_, _, let emoji, let remove)? = try? Body.parse(item.content.body),
              CountdownBody.answer(inBody: item.content.body, emoji: emoji, remove: remove) != nil
        else { return false }
        let now = serverNowMs
        let dropped = try? await store.write { db -> Bool in
            guard let message = try item.message(in: db),
                  let read = try Self.readCountdowns([message], conversationRow: item.conversationRow, me: me, in: db)[message],
                  let state = read.state, !state.isRunning(now: now)
            else { return false }
            try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
            try db.execute(sql: "DELETE FROM reaction WHERE client_id = ?", arguments: [item.clientID.bytes])
            return true
        }
        guard dropped == true else { return false }
        emit(.messagesChanged(conversationID: item.conversation.uuidString))
        notifyCountdownDrained()
        return true
    }

    /// The conversation's view of a countdown (`MessageCountdown`), at server time `now`.
    nonisolated static func countdownItem(
        _ read: CountdownRead, me: String, now: UInt64, wall: (UInt64) -> UInt64, people: [String: MessageItem.Sender],
        members: Set<String>
    ) -> MessageCountdown? {
        let isMine = read.sender.uuidString == me
        // Own and on its way: provisional, from the tap (§14 P1).
        guard let state = read.state else {
            guard isMine, !read.unsent else { return nil }
            let end = read.sentAtMs + read.durationS * 1000
            return MessageCountdown(
                key: read.key, phase: now < end ? .running : .ended, end: Date(timeIntervalSince1970: TimeInterval(wall(end)) / 1000),
                durationS: Int(read.durationS), extensions: 0, answers: [], myAnswer: nil, isMine: true, isProvisional: true
            )
        }
        let phase: MessageCountdown.Phase
        switch state.phase(now: now) {
        case .running: phase = .running
        case .ended: phase = .ended
        case .cancelled: phase = .cancelled
        case .replaced: phase = .replaced
        case .unsent: return nil
        }
        let order: [CountdownAnswer] = [.going, .late, .out]
        let answers = state.answers.compactMap { account, answer -> MessageCountdown.Answer? in
            guard let person = people[account.uuidString] else { return nil }
            return .init(person: person, answer: answer)
        }.sorted {
            let a = order.firstIndex(of: $0.answer)!, b = order.firstIndex(of: $1.answer)!
            return a != b ? a < b : $0.person.shownName.localizedStandardCompare($1.person.shownName) == .orderedAscending
        }
        // The sender's Nudge: from zero until settle, current members who said Late or nothing.
        var nudge = [String]()
        if isMine, phase == .ended, now < state.end + UInt64(CountdownChoices.settleSeconds) * 1000 {
            for account in members where account != me {
                guard let id = ID16(uuidString: account) else { continue }
                let answer = state.answers[id]
                guard answer == nil || answer == .late, let handle = people[account]?.handle else { continue }
                nudge.append(handle)
            }
            nudge.sort()
        }
        // This account's answer: its own shown reaction while it runs (a tap on its way counts at
        // once, §14 T24), the frozen record once it stopped.
        let mine: CountdownAnswer? = if let meID = ID16(uuidString: me) {
            phase == .running ? read.myAnswer : state.answers[meID]
        } else { nil }
        return MessageCountdown(
            key: read.key, phase: phase, end: Date(timeIntervalSince1970: TimeInterval(wall(state.end)) / 1000), durationS: Int(read.durationS),
            extensions: state.extensions, answers: answers, myAnswer: isMine ? nil : mine, isMine: isMine, nudgeHandles: nudge
        )
    }

    // MARK: The sender's changes and the answers

    /// "+5 Min" or Cancel Countdown (§13.1): a text message replying to the countdown, with
    /// `countdown_change`; refused unless this account sent it and it still runs.
    func changeCountdown(messageID: String, conversationID: String, change: CountdownChange, words: String) async throws {
        guard let store, let own, let conversation = ID16(uuidString: conversationID) else { throw MessagesError.notSignedIn }
        let now = nowMs
        let serverNow = serverNowMs
        let client = Identifiers.makeClientID(nowMs: now)
        let me = own.account
        let outcome = try await store.write { db -> (error: MessagesError?, key: String?) in
            guard let ref = try Self.messageRef(messageID, conversation: conversation, in: db), ref.author == me, ref.state != .unsent
            else { return (.notAllowed, nil) }
            guard let read = try Self.readCountdowns([ref.rowID], conversationRow: ref.conversationRow, me: me.uuidString, in: db)[ref.rowID],
                  let state = read.state, state.isRunning(now: serverNow)
            else { return (.notAllowed, nil) }
            if change == .extend, state.extensions >= MessagesRules.countdownMaxExtensions { return (.notAllowed, nil) }
            let body = BodyEncoder.text(words, change: change == .extend ? .extend(target: ref.clientID) : .cancel(target: ref.clientID))
            let author = try db.contactID(me, nowMs: now)
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, sort_key, membership_version, sent_at, kind, state, body,
                      reply_to_id, reply_to_author_id, reply_to_client_id, author_device)
                    VALUES (?, ?, ?, 0, 0, ?, ?, 0, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    ref.conversationRow, author, client.bytes, Int64(now), StoredMessageKind.text.rawValue, words, ref.rowID, ref.authorContact,
                    ref.clientID.bytes, own.device.uuidString,
                ]
            )
            let row = db.lastInsertedRowID
            try db.execute(sql: "UPDATE message SET sort_key = ? WHERE id = ?", arguments: [(Int64(1) << 62) + row, row])
            try Self.recordCountdownChange(
                body, reply: ReplyTarget(clientID: ref.clientID, senderAccount: me), conversationRow: ref.conversationRow, sender: me, client: client,
                seq: nil, at: nil, in: db
            )
            var content = OutboxContent(
                body: body, envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone, replyClientID: ref.clientID.uuidString,
                replyAuthor: me.uuidString
            )
            // Tier B: the server moves or ends the Lock Screen cards with the change message.
            content.countdownChange = change == .extend
                ? .init(key: read.key, addS: MessagesRules.countdownExtendSeconds) : .init(key: read.key, cancel: true)
            try Self.enqueue(content, kind: .message, clientID: client, conversationRow: ref.conversationRow, messageID: row, nowMs: now, in: db)
            return (nil, read.key)
        }
        if let error = outcome.error { throw error }
        emit(.messagesChanged(conversationID: conversationID))
        notifyCountdownDrained(keys: outcome.key.map { [$0] })
        wakeOutbox()
    }

    /// An answer (§13.2): a reaction with the answer's emoji and `answer`; nil takes it back. From a
    /// notification Plain may have just been launched in the background and not hold the message
    /// yet: the queue is read once first (as Reply does), never a guess (§5.2).
    func answerCountdown(_ answer: CountdownAnswer?, messageID: String, conversationID: String) async throws {
        try await answerCountdown(
            answer, messageID: messageID, conversationID: conversationID, expectedOwnership: nil
        )
    }

    /// Ownership-fenced countdown answer (L2 r2 F1 / B1): verifies `expectedOwnership` inside the
    /// `MessagesEngine` actor in the exact same turn that executes `store.write` (zero `await`
    /// between the ownership check and `store.write`), refusing to record or enqueue under a
    /// switched account or session epoch.
    func answerCountdown(
        _ answer: CountdownAnswer?,
        messageID: String,
        conversationID: String,
        expectedOwnership: CountdownOpOwnership?
    ) async throws {
        await boot()
        if let expectedOwnership, !matchesCountdownOwnership(expectedOwnership) {
            throw MessagesError.notSignedIn
        }
        if let conversation = ID16(uuidString: conversationID), let store,
           (try? await store.read({ db in try Self.messageRef(messageID, conversation: conversation, in: db) })) == nil, token != nil {
            _ = await drainQueue()
        }
        // Re-verify ownership in the exact same actor turn that calls `store.write` so `store` and
        // `own` are guaranteed to still belong to `expectedOwnership` (L2 r2 F1 / B1).
        if let expectedOwnership, !matchesCountdownOwnership(expectedOwnership) {
            throw MessagesError.notSignedIn
        }
        guard let store, let own, let conversation = ID16(uuidString: conversationID) else { throw MessagesError.notSignedIn }
        let now = nowMs
        let serverNow = serverNowMs
        let client = Identifiers.makeClientID(nowMs: now)
        let me = own.account
        let outcome = try await store.write { db -> MessagesError? in
            guard let ref = try Self.messageRef(messageID, conversation: conversation, in: db), ref.author != me, ref.state != .unsent
            else { return .notAllowed }
            guard let read = try Self.readCountdowns([ref.rowID], conversationRow: ref.conversationRow, me: me.uuidString, in: db)[ref.rowID],
                  let state = read.state, state.isRunning(now: serverNow)
            else { return .notAllowed }
            let reactor = try db.contactID(me, nowMs: now)
            let existing = try Row.fetchOne(db, sql: "SELECT emoji, seq FROM reaction WHERE message_id = ? AND reactor_id = ?", arguments: [ref.rowID, reactor])
            let current: String? = existing?["emoji"]
            let emoji = answer?.emoji
            guard let wire = emoji ?? current else { return nil }
            try db.execute(
                sql: "INSERT OR REPLACE INTO reaction (message_id, reactor_id, emoji, client_id, seq, sent_at, answer) VALUES (?, ?, ?, ?, ?, ?, ?)",
                arguments: [ref.rowID, reactor, emoji, client.bytes, (existing?["seq"] as Int64?) ?? 0, Int64(now), answer?.rawValue]
            )
            let content = OutboxContent(
                body: BodyEncoder.reaction(target: ref.clientID, targetAuthor: ref.author, emoji: wire, remove: emoji == nil, answer: answer),
                envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone,
                quietAccount: emoji == nil ? nil : ref.author.uuidString
            )
            try Self.enqueue(content, kind: .reaction, clientID: client, conversationRow: ref.conversationRow, messageID: ref.rowID, nowMs: now, in: db)
            // A tap here is fresh consent: it ends a leave's or a block's suppression (§14.8 R28).
            try db.execute(sql: "UPDATE countdown_local SET suppressed = 0 WHERE key = ?", arguments: [read.key])
            try db.execute(sql: "DELETE FROM countdown_suppressed WHERE message_id = ?", arguments: [ref.rowID])
            return nil
        }
        if let outcome { throw outcome }
        if let expectedOwnership, !matchesCountdownOwnership(expectedOwnership) {
            throw MessagesError.notSignedIn
        }
        emit(.messagesChanged(conversationID: conversationID))
        wakeOutbox()
    }

    private func matchesCountdownOwnership(_ expected: CountdownOpOwnership) -> Bool {
        guard expected.hasAccount,
              let expectedTag = expected.accountTag,
              currentBatchEpoch == expected.sessionEpoch,
              let account = own?.account,
              store != nil,
              session?.enrolled == true,
              session?.invalid == false,
              session?.banned == false,
              token != nil,
              !countdownEffectsStore.isSignOutOpenSync(for: expectedTag)
        else { return false }
        let currentTag = CountdownAccountTag.make(account: account, readingFrom: config.secrets)
        return currentTag == expectedTag
    }
}

extension MessagesEngine {
    /// A reminder's and card's words (§5.1): the text without the line old builds read, else a
    /// link card's title, else "Countdown".
    nonisolated static func countdownLabel(body: String?, cardTitle: String?, line: Int?) -> String {
        let words = CountdownBody.display(body ?? "", line: line).trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty { return words }
        if let title = cardTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        return CountdownWords.countdown
    }

    func countdownCatchingUp() -> Bool { queueDrains > 0 || !queueCaughtUpOnce }

    /// How many queue reads reached the end so far (a pushed card's message is judged after one).
    func countdownDrainsCompleted() -> Int { queueDrainsCompleted }

    /// Reads the queue now (a pushed card whose message this phone has not seen, Plain in the
    /// background): bounded by the queue read itself.
    func countdownCatchUp() async {
        _ = await runCountdownCatchUp()
    }

    /// Reads the queue now and returns `true` only when a fresh queue drain that started during
    /// this call completed by reaching the queue's head (chat-timer-plan §13.4 row 8). Returns
    /// `false` when offline, signed out, already draining, or when the drain fails, so the runner
    /// keeps the unmatched card's read outstanding for a later retry.
    func runCountdownCatchUp() async -> Bool {
        await boot()
        guard store != nil, token != nil, session?.enrolled == true, queueDrains == 0 else { return false }
        if await drainQueue() {
            notifyCountdownDrained()
            return true
        }
        return false
    }

    /// Returns the signed-in account's opaque countdown tag, or nil when signed out or when the
    /// per-install secret is unreadable.
    func countdownAccountTag() async -> String? {
        await boot()
        guard let account = own?.account,
              store != nil,
              session?.enrolled == true,
              session?.invalid == false,
              session?.banned == false,
              token != nil
        else { return nil }
        return CountdownAccountTag.make(account: account, readingFrom: config.secrets)
    }

    /// Looks up the countdown key for a non-void countdown message, if any.
    func countdownKey(messageID: String, conversationID: String) async -> String? {
        guard let store, let conversation = ID16(uuidString: conversationID), let client = ID16(uuidString: messageID) else { return nil }
        let key = try? await store.read { db -> String? in
            guard let convRow = try db.conversationRowID(conversation),
                  let sender = try String.fetchOne(
                      db,
                      sql: "SELECT sender_account FROM countdown WHERE conversation_id = ? AND client_id = ? AND void = 0",
                      arguments: [convRow, client.bytes]
                  ),
                  let senderID = ID16(uuidString: sender)
            else { return nil }
            return CountdownBody.key(conversation: conversation, sender: senderID, clientID: client)
        }
        return key ?? nil
    }

    /// Returns keys of non-void countdowns currently hidden (by `hidden_mark` or `hides_media` on
    /// link-card countdowns) in any of `conversationIDs`.
    func hiddenCountdownKeys(in conversationIDs: Set<String>) async -> [String] {
        guard let store, !conversationIDs.isEmpty else { return [] }
        let targets = Set(conversationIDs.compactMap { ID16(uuidString: $0)?.uuidString })
        guard !targets.isEmpty else { return [] }
        let keys = try? await store.read { db -> [String] in
            let marks = try Set(
                Row.fetchAll(db, sql: "SELECT conversation, message FROM hidden_mark")
                    .map { "\($0["conversation"] as String)/\($0["message"] as String)" }
            )
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT c.server_id, c.hides_media, d.sender_account, d.client_id, m.kind
                    FROM countdown d
                    JOIN message m ON m.id = d.message_id
                    JOIN conversation c ON c.id = d.conversation_id
                    WHERE d.void = 0
                    """
            )
            var out = [String]()
            for r in rows {
                let serverID: String = r["server_id"]
                guard targets.contains(serverID),
                      let conversation = ID16(uuidString: serverID),
                      let sender = ID16(uuidString: r["sender_account"] as String),
                      let client = ID16(blob: r["client_id"] as Data)
                else { continue }
                let hidesMedia = (r["hides_media"] as Int64) == 1
                let isHidden = marks.contains("\(serverID)/\(client.uuidString)")
                    || (hidesMedia && (r["kind"] as Int64) == StoredMessageKind.card.rawValue)
                if isHidden {
                    out.append(CountdownBody.key(conversation: conversation, sender: sender, clientID: client))
                }
            }
            return out
        }
        return keys ?? []
    }

    // MARK: Effects runner triggers (l2-design-plan §5.2)

    /// Installs or detaches the countdown effects runner on the engine actor. When attaching a
    /// non-nil runner with buffered triggers, clears the buffer first and replays them sequentially
    /// in a single task followed by `schedulePass()`, while routing live triggers arriving during
    /// replay through the same ordered queue so nothing overtakes replay (L2 r1 #15).
    func attachCountdownEffects(_ runner: CountdownEffectsRunner?) {
        if let runner, countdownEffectsRunner === runner {
            if countdownDeliveryTask == nil, !pendingCountdownEffects.isEmpty {
                let initial = pendingCountdownEffects
                pendingCountdownEffects.removeAll()
                startCountdownDeliveryTask(
                    initial: initial,
                    runner: runner,
                    generation: countdownAttachGeneration,
                    trailingSchedulePass: true
                )
            }
            return
        }
        countdownAttachGeneration &+= 1
        let generation = countdownAttachGeneration
        countdownEffectsRunner = runner
        countdownDeliveryTask = nil
        guard let runner else { return }
        guard !pendingCountdownEffects.isEmpty else { return }
        let initial = pendingCountdownEffects
        pendingCountdownEffects.removeAll()
        startCountdownDeliveryTask(
            initial: initial,
            runner: runner,
            generation: generation,
            trailingSchedulePass: true
        )
    }

    /// Appends `event` to `buffer`, keeping original order and bounding size to `limit`. On
    /// overflow, stop events (`signOut`, `leave`, `block`, `deleteConversation`, `hide`) are never
    /// dropped; droppable events collapse into one `.schedulePass` marker in place.
    nonisolated static func appendBufferedCountdownEffect(
        _ event: PendingCountdownEffect,
        to buffer: inout [PendingCountdownEffect],
        limit: Int = CountdownChoices.maxBufferedEffectsBeforeAttach
    ) {
        let cap = max(1, limit)
        buffer.append(event)
        guard buffer.count > cap else { return }
        guard let lastDroppable = buffer.lastIndex(where: { !$0.isStopEvent }) else { return }
        var compacted: [PendingCountdownEffect] = []
        compacted.reserveCapacity(min(buffer.count, cap))
        for (index, item) in buffer.enumerated() {
            if item.isStopEvent {
                compacted.append(item)
            } else if index == lastDroppable {
                compacted.append(.schedulePass)
            }
        }
        buffer = compacted
    }

    private func enqueueCountdownEffect(_ event: PendingCountdownEffect) {
        guard let runner = countdownEffectsRunner else {
            Self.appendBufferedCountdownEffect(event, to: &pendingCountdownEffects)
            if event.isSignOut {
                lastCountdownSignOutTask = nil
            }
            return
        }
        if let activeTask = countdownDeliveryTask {
            Self.appendBufferedCountdownEffect(event, to: &pendingCountdownEffects)
            if event.isSignOut {
                lastCountdownSignOutTask = activeTask
            }
            return
        }
        startCountdownDeliveryTask(
            initial: [event],
            runner: runner,
            generation: countdownAttachGeneration,
            trailingSchedulePass: false
        )
    }

    private func startCountdownDeliveryTask(
        initial: [PendingCountdownEffect],
        runner: CountdownEffectsRunner,
        generation: UInt64,
        trailingSchedulePass: Bool
    ) {
        let task = MessagesEngine.$batchEpoch.withValue(nil) {
            Task {
                await self.runCountdownDeliveryLoop(
                    initial: initial,
                    runner: runner,
                    generation: generation,
                    trailingSchedulePass: trailingSchedulePass
                )
            }
        }
        countdownDeliveryTask = task
        if initial.contains(where: \.isSignOut) {
            lastCountdownSignOutTask = task
        }
    }

    private func runCountdownDeliveryLoop(
        initial: [PendingCountdownEffect],
        runner: CountdownEffectsRunner,
        generation: UInt64,
        trailingSchedulePass: Bool
    ) async {
        var batch = initial
        var needsTrailingPass = trailingSchedulePass
        var sawSignOut = initial.contains(where: \.isSignOut)
        while true {
            for event in batch {
                guard countdownAttachGeneration == generation, countdownEffectsRunner === runner else { return }
                await Self.deliverCountdownEffect(event, to: runner)
            }
            guard countdownAttachGeneration == generation, countdownEffectsRunner === runner else { return }
            if !pendingCountdownEffects.isEmpty {
                let more = pendingCountdownEffects
                pendingCountdownEffects.removeAll()
                if more.contains(where: \.isSignOut) { sawSignOut = true }
                batch = more
                continue
            }
            if needsTrailingPass {
                needsTrailingPass = false
                await runner.schedulePass()
                if sawSignOut {
                    sawSignOut = false
                    await runner.waitUntilIdle()
                }
                guard countdownAttachGeneration == generation, countdownEffectsRunner === runner else { return }
                if !pendingCountdownEffects.isEmpty {
                    let more = pendingCountdownEffects
                    pendingCountdownEffects.removeAll()
                    if more.contains(where: \.isSignOut) { sawSignOut = true }
                    batch = more
                    continue
                }
            }
            countdownDeliveryTask = nil
            return
        }
    }

    private nonisolated static func deliverCountdownEffect(
        _ event: PendingCountdownEffect,
        to runner: CountdownEffectsRunner
    ) async {
        switch event {
        case .drained(let keys):
            await runner.handleDrained(keys: keys)
        case .schedulePass:
            await runner.schedulePass()
        case .hide(let key):
            await runner.handleHide(key: key)
        case .signOut(let accountTag):
            let targetTag = (accountTag?.isEmpty == false)
                ? accountTag!
                : CountdownAccountEffectsStore.anyAccountSignOutTag
            await runner.handleSignOut(accountTag: targetTag)
            await runner.waitUntilIdle()
        case .block(let keys):
            await runner.handleBlock(keys: keys)
        case .leave(let keys):
            await runner.handleLeave(keys: keys)
        case .deleteConversation(let keys):
            await runner.handleDeleteConversation(keys: keys)
        case .chatOpen(let conversationID):
            await runner.handleChatOpen(conversationID: conversationID)
        case .plainReaction(let key):
            await runner.handlePlainReaction(key: key)
        }
    }

    func notifyCountdownDrained(keys: [String]? = nil) {
        enqueueCountdownEffect(.drained(keys: keys))
    }

    func notifyCountdownSchedulePass() {
        enqueueCountdownEffect(.schedulePass)
    }

    func notifyCountdownHide(key: String) {
        enqueueCountdownEffect(.hide(key: key))
    }

    func notifyCountdownSignOut(accountTag: String?) {
        enqueueCountdownEffect(.signOut(accountTag: accountTag))
    }

    func notifyCountdownBlock(keys: [String]? = nil) {
        enqueueCountdownEffect(.block(keys: keys))
    }

    func notifyCountdownLeave(keys: [String]? = nil) {
        enqueueCountdownEffect(.leave(keys: keys))
    }

    func notifyCountdownDeleteConversation(keys: [String]? = nil) {
        enqueueCountdownEffect(.deleteConversation(keys: keys))
    }

    func notifyCountdownChatOpen(conversationID: String) {
        enqueueCountdownEffect(.chatOpen(conversationID: conversationID))
    }

    func notifyCountdownPlainReaction(key: String) {
        enqueueCountdownEffect(.plainReaction(key: key))
    }

    /// The handles a Nudge would mention for the countdown `key` (§14 L5): from zero until
    /// settle, current members who answered Late or nothing. Empty otherwise.
    func countdownNudgeHandles(key: String, conversationID: String) async -> [String] {
        guard let store, let own, let conversation = ID16(uuidString: conversationID) else { return [] }
        let me = own.account.uuidString
        let now = serverNowMs
        return (try? await store.read { db -> [String] in
            guard let row = try db.conversationRowID(conversation) else { return [] }
            let ids = try Int64.fetchAll(db, sql: "SELECT message_id FROM countdown WHERE conversation_id = ? AND void = 0", arguments: [row])
            guard let read = try Self.readCountdowns(ids, conversationRow: row, me: me, in: db).values.first(where: { $0.key == key }) else { return [] }
            let (people, members) = try Self.countdownPeople(conversationRow: row, me: me, in: db)
            return Self.countdownItem(read, me: me, now: now, wall: { $0 }, people: people, members: members)?.nudgeHandles ?? []
        }) ?? []
    }

    /// Who a countdown's faces and Nudge may name: every member the chat had, and the current,
    /// unblocked, undeleted ones.
    nonisolated static func countdownPeople(conversationRow: Int64, me: String, in db: Database) throws -> ([String: MessageItem.Sender], Set<String>) {
        var people = [String: MessageItem.Sender]()
        var members = Set<String>()
        for r in try Row.fetchAll(
            db,
            sql: """
                SELECT c.account_id, c.handle, c.display_name, (SELECT 1 FROM member m WHERE m.conversation_id = ? AND m.contact_id = c.id
                  AND m.left_version IS NULL LIMIT 1) AS current, c.state,
                  EXISTS (SELECT 1 FROM block b WHERE b.account_id = c.account_id) AS blocked FROM contact c
                WHERE c.id IN (SELECT contact_id FROM member WHERE conversation_id = ?)
                """,
            arguments: [conversationRow, conversationRow]
        ) {
            let account: String = r["account_id"]
            // A blocked account is no one to nudge and shows no face (§14 L5, P7).
            if (r["blocked"] as Int64) == 1 { continue }
            people[account] = .init(accountID: account, handle: r["handle"], name: r["display_name"], isMe: account == me)
            if (r["current"] as Int64?) == 1, (r["state"] as Int64) != 2, (r["state"] as Int64) != 3 { members.insert(account) }
        }
        return (people, members)
    }

    /// How many countdowns this account sent in this chat in the last hour, and in the last 24
    /// hours across chats, from the store (unsent ones count: the fold counts them, §14.8 R12):
    /// the sender's own caps (R20).
    func ownCountdownCounts(conversationID: String) async -> (hour: Int, day: Int) {
        guard let store, let own, let conversation = ID16(uuidString: conversationID) else { return (0, 0) }
        let now = Int64(nowMs)
        return (try? await store.read { db -> (Int, Int) in
            let me = own.account.uuidString
            let day = try db.int(
                "SELECT count(*) FROM countdown d JOIN message m ON m.id = d.message_id WHERE d.sender_account = ? AND d.void = 0 AND m.sent_at > ?",
                [me, now - Int64(MessagesRules.dayMs)]
            ) ?? 0
            let row = try db.conversationRowID(conversation) ?? -1
            let hour = try db.int(
                """
                SELECT count(*) FROM countdown d JOIN message m ON m.id = d.message_id
                WHERE d.sender_account = ? AND d.void = 0 AND d.conversation_id = ? AND m.sent_at > ?
                """,
                [me, row, now - Int64(MessagesRules.countdownCapWindowMs)]
            ) ?? 0
            return (Int(hour), Int(day))
        }) ?? (0, 0)
    }
}

/// Countdown effect trigger buffered on `MessagesEngine` while no `CountdownEffectsRunner` is
/// attached or while a serial delivery/replay task is draining (L2 r1 #15).
enum PendingCountdownEffect: Equatable, Sendable {
    case drained(keys: [String]?)
    case schedulePass
    case hide(key: String)
    case signOut(accountTag: String?)
    case block(keys: [String]?)
    case leave(keys: [String]?)
    case deleteConversation(keys: [String]?)
    case chatOpen(conversationID: String)
    case plainReaction(key: String)

    /// Stop-rule events that must never be dropped on buffer overflow.
    var isStopEvent: Bool {
        switch self {
        case .signOut, .leave, .block, .deleteConversation, .hide:
            return true
        case .drained, .schedulePass, .chatOpen, .plainReaction:
            return false
        }
    }

    var isSignOut: Bool {
        if case .signOut = self { return true }
        return false
    }
}

/// The sender's two changes (§13.1).
public enum CountdownChange: Sendable {
    case extend
    case cancel
}

/// Countdown values Messages decides (the presets and caps are `FixedChoices` in BrowserCore;
/// these are the engine's, each with its reason in chat-timer-plan §14).
public enum CountdownChoices {
    /// "Now" turns into the quiet record 15 minutes after zero (§4.1).
    public static let settleSeconds = 15 * 60
    /// A reminder needs this much left to be worth scheduling (§14 T8).
    public static let reminderMinLeadMs: UInt64 = 5_000
    /// A Live Activity needs this much left (§14 T8).
    public static let activityMinLeadMs: UInt64 = 30_000
    /// At most this many pending countdown reminders, the soonest ends (§14 S21; iOS keeps 64).
    public static let reminderBudget = 20
    /// At most this many Plain countdown Live Activities on a phone, the soonest ends (§14 L2).
    public static let maxActivities = 2
    /// A reminder made late by a clock correction rings once within 60 s after the end, else is
    /// removed as noise (§4.5, §13.3 step 4).
    public static let lateReminderGraceMs: UInt64 = 60_000
    /// A pending request 2 s or less ahead of firing is due and left untouched before the end;
    /// also the fire-moment and clock-offset tolerance before replacing or redrawing (§13.3, §13.4).
    public static let dueWindowMs: UInt64 = 2_000
    /// How long a Can't stop waits for the effect lock before removing and ending without it,
    /// well under a second so a stalled system call never holds a stop back (§13.7).
    public static let stopFastPathDeadlineMs: UInt64 = 500
    /// Margin above the wall clock for a local Live Activity's verification stamp `w`, so normal
    /// start latency never makes the verification write older than the start (§13.4 Stamps).
    public static let stampMarginSeconds: Int64 = 60
    /// Offset added to a card's stamp `w` when Plain ends it, placing the end above every update
    /// a countdown can receive over its 8-hour lifetime without reading a clock (§13.4 Writers).
    public static let endStampOffsetSeconds: Int64 = 10 * 365 * 86_400
    /// A system call that fails is tried again at most this many times in one countdown pass, so a
    /// lasting iOS error never spins the pass; the next trigger tries again.
    public static let maxOpFailuresPerPass = 3
    /// Minimum work steps per serial countdown pass before yielding to a continuation pass, large
    /// enough for a small set of countdowns to converge in one turn without starving other tasks.
    public static let minPassSteps = 64
    /// Additional work steps per tracked countdown key in one serial pass before yielding to a
    /// continuation pass, bounding work per turn while ensuring large sets converge steadily.
    public static let passStepsPerKey = 16
    /// Maximum stop-intent close steps inside a Can't stop fast path (under the lock or at its
    /// deadline) before handing any remaining work to the serial pass (§13.7).
    public static let maxStopFastPathSteps = 16
    /// Maximum lock-free at-once removal steps per key during a fast removal sweep (covers
    /// pending request, delivered row, and re-check without spinning; §13.9).
    public static let maxAtOnceStepsPerKey = 4
    /// Maximum redraw steps inside a tap or Hide fast redraw under the lock before deferring
    /// remaining work to the serial pass (§13.7).
    public static let maxFastRedrawSteps = 8
    /// Maximum consecutive redraw retries when a pushed card's `w` advances during an update
    /// (§13.4 "The redraw rule"), preventing an unbounded loop under rapid server pushes.
    public static let maxRedrawRetries = 4
    /// Recency horizon when loading held countdown folds from SQLite: 6 hours covers the 4-hour
    /// maximum countdown duration plus three 5-minute extensions, 15-minute settle, and clock margin.
    public static let lookupHorizonMs: UInt64 = 6 * MessagesRules.hourMs
    /// Byte length of the truncated keyed digest used for `accountTag` (22 base64url characters,
    /// well within the server's 64-character limit; chat-timer-plan §5.3, §13.3, l2-design-plan).
    public static let accountTagBytes = 16
    /// Domain-separation prefix prepended to the account ID when computing `accountTag` with the
    /// per-install `.countdownTagKey` secret (§13.3; lead ruling 2026-12-13).
    public static let accountTagDomain = "plain.countdown.account-tag.v1"
    /// Reserved wildcard sign-out key written when the signing-out account's `accountTag` cannot
    /// be computed (e.g. `.countdownTagKey` unreadable or missing). `"*"` lies outside the
    /// base64url alphabet `[A-Za-z0-9_-]` so it can never collide with a real account tag, and
    /// directs fail-closed cleanup of every card, pending/delivered reminder, and App Group record
    /// not belonging to a currently signed-in account (L2 r2 F4a / #5).
    public static let wildcardSignOutTag = "*"
    /// Maximum pending countdown effects buffered on `MessagesEngine` while no runner is attached
    /// or while attach replay is draining; large enough for startup bursts without growing
    /// unboundedly when detached, while stop events are never dropped on overflow (L2 r1 #15).
    public static let maxBufferedEffectsBeforeAttach = 64
    /// Lifetime for countdown local records (`CountdownAccountEffectsStore` consumed/gone-boot
    /// records and `countdown_known` retention): 2 days covers the maximum 5-hour countdown
    /// lifetime plus clock skew and offline reconnects without growing unboundedly (§14.8 R29,
    /// plan G12, l2-design-plan §5.4).
    public static let effectsRecordTTLMs: UInt64 = 2 * MessagesRules.dayMs
}
