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
    /// `void`: stored while the chat was a request (§14 P15), never a countdown.
    nonisolated static func recordCountdown(
        _ body: Data, messageID: Int64, conversationRow: Int64, sender: ID16, client: ID16, in db: Database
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

    /// The server accepted one of this device's own sends: a change event takes its `seq`/`at`.
    nonisolated static func settleCountdownEvent(client: ID16, account: ID16, seq: UInt64, at: UInt64, in db: Database) throws {
        try db.execute(
            sql: "UPDATE countdown_event SET seq = coalesce(seq, ?), at = coalesce(at, ?) WHERE account = ? AND client_id = ?",
            arguments: [Int64(seq), Int64(at), account.uuidString, client.bytes]
        )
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
            if let mine = try Row.fetchOne(
                db,
                sql: "SELECT r.answer FROM reaction r JOIN contact c ON c.id = r.reactor_id WHERE r.message_id = ? AND c.account_id = ? AND r.emoji IS NOT NULL",
                arguments: [messageID, me]
            ) {
                read.myAnswer = (mine["answer"] as String?).flatMap(CountdownAnswer.init(rawValue:))
            }
            out[messageID] = read
        }
        return out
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
        let outcome = try await store.write { db -> MessagesError? in
            guard let ref = try Self.messageRef(messageID, conversation: conversation, in: db), ref.author == me, ref.state != .unsent
            else { return .notAllowed }
            guard let read = try Self.readCountdowns([ref.rowID], conversationRow: ref.conversationRow, me: me.uuidString, in: db)[ref.rowID],
                  let state = read.state, state.isRunning(now: serverNow)
            else { return .notAllowed }
            if change == .extend, state.extensions >= MessagesRules.countdownMaxExtensions { return .notAllowed }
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
            let content = OutboxContent(
                body: body, envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone, replyClientID: ref.clientID.uuidString,
                replyAuthor: me.uuidString
            )
            try Self.enqueue(content, kind: .message, clientID: client, conversationRow: ref.conversationRow, messageID: row, nowMs: now, in: db)
            return nil
        }
        if let outcome { throw outcome }
        emit(.messagesChanged(conversationID: conversationID))
        wakeOutbox()
    }

    /// An answer (§13.2): a reaction with the answer's emoji and `answer`; nil takes it back.
    func answerCountdown(_ answer: CountdownAnswer?, messageID: String, conversationID: String) async throws {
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
            return nil
        }
        if let outcome { throw outcome }
        emit(.messagesChanged(conversationID: conversationID))
        wakeOutbox()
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
}
