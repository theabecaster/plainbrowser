import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// What the store keeps for countdowns, the fold read for the conversation and for the reminders,
// and the sender's changes. The rules are MessagesCore's (`CountdownBody`, `CountdownTimeline`);
// this file only stores events and reads them back.

enum StoredCountdownEvent: Int64 {
    case extend = 1
    case cancel = 2
    case reaction = 3
}

extension MessagesEngine {
    /// The engine's clock until the server's `Date` came.
    var serverNowMs: UInt64 { config.serverTime.now(wallMs: nowMs) }

    /// Monotonic; nil before the first server sample of this boot session, never the wall clock.
    var sampledServerNowMs: UInt64? { config.serverTime.sampledNowMs(wallMs: nowMs) }

    // MARK: Storing (inside the apply or send transaction)

    /// A text or card message just stored: its countdown member, if it carries a valid one. `void`:
    /// stored while the chat was a request, never a countdown. `createdAtServerMs` (sampled server
    /// time) stamps the `countdown_known` row in the clock retention compares against; nil leaves
    /// `created_at` NULL until a server time arrives.
    @discardableResult
    nonisolated static func recordCountdown(
        _ body: Data, messageID: Int64, conversationRow: Int64, sender: ID16, client: ID16,
        createdAtServerMs: UInt64? = nil, in db: Database
    ) throws -> String? {
        guard let c = CountdownBody.countdown(inBody: body) else { return nil }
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
        guard let serverIDStr = try String.fetchOne(db, sql: "SELECT server_id FROM conversation WHERE id = ?", arguments: [conversationRow]),
              let convID = ID16(uuidString: serverIDStr)
        else { return nil }
        return CountdownBody.key(conversation: convID, sender: sender, clientID: client)
    }

    /// Kept as an event when its reply header names the target and the change comes from the
    /// target's sender. `seq`/`at` nil for this device's own send until the server accepts it. True
    /// when an event was recorded.
    @discardableResult
    nonisolated static func recordCountdownChange(
        _ body: Data, reply: ReplyTarget?, conversationRow: Int64, sender: ID16, client: ID16, seq: UInt64?, at: UInt64?, in db: Database
    ) throws -> Bool {
        guard let change = CountdownBody.change(inBody: body), let reply, reply.clientID == change.target, reply.senderAccount == sender
        else { return false }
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
        return true
    }

    /// Every reaction on a countdown is an event (an answer, or one that clears it). True when the
    /// target carries a countdown and its event was recorded.
    @discardableResult
    nonisolated static func recordCountdownReaction(
        _ body: Data, emoji: String, remove: Bool, messageID: Int64, conversationRow: Int64, reactor: ID16, client: ID16, seq: UInt64,
        at: UInt64, authorDevice: ID16? = nil, in db: Database
    ) throws -> Bool {
        guard let row = try Row.fetchOne(db, sql: "SELECT sender_account, client_id FROM countdown WHERE message_id = ?", arguments: [messageID])
        else { return false }
        let answer = CountdownBody.answer(inBody: body, emoji: emoji, remove: remove)
        try db.execute(
            sql: """
                INSERT INTO countdown_event (account, client_id, conversation_id, target_sender, target_client, kind, answer, seq, at, author_device)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (account, client_id) DO UPDATE SET seq = coalesce(countdown_event.seq, excluded.seq),
                  at = coalesce(countdown_event.at, excluded.at),
                  author_device = coalesce(countdown_event.author_device, excluded.author_device)
                """,
            arguments: [
                reactor.uuidString, client.bytes, conversationRow, row["sender_account"] as String, row["client_id"] as Data,
                StoredCountdownEvent.reaction.rawValue, answer?.rawValue, Int64(seq), Int64(at), authorDevice?.uuidString,
            ]
        )
        return true
    }

    /// Before a person's reaction row is replaced or removed: a plain 👍, ⏳ or 👎 whose event was
    /// stored without an answer gets it written on the event, so the fold keeps counting it after
    /// the row moves on. Idempotent.
    nonisolated static func keepLegacyAnswer(messageRow: Int64, reactor: Int64, in db: Database) throws {
        guard let r = try Row.fetchOne(
            db,
            sql: "SELECT r.emoji, r.client_id, c.account_id FROM reaction r JOIN contact c ON c.id = r.reactor_id WHERE r.message_id = ? AND r.reactor_id = ?",
            arguments: [messageRow, reactor]
        ), let emoji = r["emoji"] as String?, let answer = CountdownAnswer.allCases.first(where: { $0.emoji == emoji }) else { return }
        try db.execute(
            sql: "UPDATE countdown_event SET answer = ? WHERE account = ? AND client_id = ? AND kind = ? AND answer IS NULL",
            arguments: [answer.rawValue, r["account_id"] as String, r["client_id"] as Data, StoredCountdownEvent.reaction.rawValue]
        )
    }

    /// A reaction whose target has not arrived: its event, in case the target is a countdown;
    /// otherwise the row is never read. True when a row was inserted.
    @discardableResult
    nonisolated static func recordReactionEvent(
        _ body: Data, emoji: String, remove: Bool, conversationRow: Int64, targetSender: ID16, targetClient: ID16, reactor: ID16, client: ID16,
        seq: UInt64, at: UInt64, authorDevice: ID16? = nil, in db: Database
    ) throws -> Bool {
        let answer = CountdownBody.answer(inBody: body, emoji: emoji, remove: remove)
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO countdown_event (account, client_id, conversation_id, target_sender, target_client, kind, answer, seq, at, author_device)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                reactor.uuidString, client.bytes, conversationRow, targetSender.uuidString, targetClient.bytes, StoredCountdownEvent.reaction.rawValue,
                answer?.rawValue, Int64(seq), Int64(at), authorDevice?.uuidString,
            ]
        )
        return db.changesCount > 0
    }

    /// A change event takes its `seq`/`at` when the server accepts this device's own send.
    nonisolated static func settleCountdownEvent(client: ID16, account: ID16, seq: UInt64, at: UInt64?, in db: Database) throws {
        try db.execute(
            sql: "UPDATE countdown_event SET seq = coalesce(seq, ?), at = coalesce(at, ?) WHERE account = ? AND client_id = ?",
            arguments: [Int64(seq), at.map { Int64($0) }, account.uuidString, client.bytes]
        )
    }

    /// `text` with the countdown's compatibility line put back when the message had one and the new
    /// words lack it.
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

    struct CountdownRead: Sendable {
        var key: String
        var messageID: Int64
        var conversationRow: Int64
        var conversationServerID: String
        var sender: ID16
        var client: ID16
        var durationS: UInt64
        var line: Int?
        /// Nil until the server accepted the countdown message (own, on its way).
        var origin: CountdownTimeline.Origin?
        var sentAtMs: UInt64
        var unsent: Bool
        var failed: Bool = false
        /// Own and on its way, and a later own send in this chat, also on its way, replaces it: no
        /// `state` yet, shown and treated as replaced.
        var provisionalReplaced: Bool = false
        /// The sender's next countdown in this chat (acked or on its way), after this one was
        /// replaced, ended or was cancelled: a Live Activity of this one can change in place to it.
        var replacedByKey: String?
        var state: CountdownTimeline.State?
        var myAnswer: CountdownAnswer?
        /// For `CountdownOrder`'s derivations at read time.
        var orderFold: CountdownOrderFold? = nil
        /// Durable local actions (`countdown_action`).
        var actions: [CountdownActionRecord] = []
        /// Durable suppression cut (`countdown_cut`), if any.
        var cutLc: Int64? = nil
        var journalEntries: [CountdownJournalEntry] = []
    }

    /// Keyed by message row; `messageIDs` are rows of `conversationRow`.
    nonisolated static func readCountdowns(
        _ messageIDs: [Int64],
        conversationRow: Int64,
        me: String,
        ownDevice: ID16? = nil,
        accountTag: String? = nil,
        journalEntries: [CountdownJournalEntry] = [],
        serverNowMs: UInt64? = nil,
        wallNowMs: UInt64? = nil,
        in db: Database
    ) throws -> [Int64: CountdownRead] {
        guard !messageIDs.isEmpty else { return [:] }
        let marks = messageIDs.map { _ in "?" }.joined(separator: ",")
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT d.message_id, d.sender_account, d.client_id, d.duration_s, d.line, d.unsent_seq, m.seq, m.server_at, m.sent_at, m.state, c.server_id
                FROM countdown d JOIN message m ON m.id = d.message_id JOIN conversation c ON c.id = d.conversation_id
                WHERE d.void = 0 AND d.message_id IN (\(marks))
                """,
            arguments: StatementArguments(messageIDs)
        )
        guard !rows.isEmpty else { return [:] }
        struct CountdownTargetKey: Hashable {
            let sender: String
            let client: Data
        }
        // Every acked change event of this chat by target, so `CountdownTimeline.voided` can fold
        // each earlier countdown up to a later countdown's `seq`.
        var changeEventsByTarget = [CountdownTargetKey: [CountdownTimeline.Event]]()
        var maxAckedSeq: UInt64 = 0
        var ackedMaxAt: UInt64 = 0
        for e in try Row.fetchAll(
            db,
            sql: """
                SELECT account, target_sender, target_client, kind, seq, at FROM countdown_event
                WHERE conversation_id = ? AND kind IN (?, ?) AND seq IS NOT NULL AND at IS NOT NULL
                """,
            arguments: [conversationRow, StoredCountdownEvent.extend.rawValue, StoredCountdownEvent.cancel.rawValue]
        ) {
            guard let account = ID16(uuidString: e["account"]),
                  let kind = StoredCountdownEvent(rawValue: e["kind"]),
                  let targetClient = e["target_client"] as Data?
            else { continue }
            let eventSeq = UInt64(e["seq"] as Int64)
            let eventAt = UInt64(e["at"] as Int64)
            if eventSeq > maxAckedSeq { maxAckedSeq = eventSeq }
            if eventAt > ackedMaxAt { ackedMaxAt = eventAt }
            let k: CountdownTimeline.Kind = kind == .extend ? .extend : .cancel
            let key = CountdownTargetKey(sender: e["target_sender"], client: targetClient)
            changeEventsByTarget[key, default: []].append(.init(seq: eventSeq, at: eventAt, account: account, kind: k))
        }
        // Every acked non-void countdown of this chat, all senders, for the one-running-per-chat
        // rule and the hourly cap.
        var ackedEntries: [CountdownTimeline.Entry] = []
        var ackedSeqToMessage = [UInt64: Int64]()
        // Each kept countdown's key by its (acked or synthetic) seq, to name a replacer.
        let chatServerID: ID16? = rows.first.flatMap { row -> ID16? in
            let id: String = row["server_id"]
            return ID16(uuidString: id)
        }
        var keyBySeq = [UInt64: String]()
        for r in try Row.fetchAll(
            db,
            sql: """
                SELECT d.message_id, d.sender_account, d.client_id, d.duration_s, d.unsent_seq, m.seq, m.server_at, m.state
                FROM countdown d JOIN message m ON m.id = d.message_id
                WHERE d.conversation_id = ? AND d.void = 0 AND m.seq IS NOT NULL AND m.server_at IS NOT NULL
                """,
            arguments: [conversationRow]
        ) {
            guard let sender = ID16(uuidString: r["sender_account"]), let clientData = r["client_id"] as Data? else { continue }
            let messageID: Int64 = r["message_id"]
            let seq = UInt64(r["seq"] as Int64)
            let at = UInt64(r["server_at"] as Int64)
            let durationS = UInt64(r["duration_s"] as Int64)
            let unsent = (r["state"] as Int64) == StoredMessageState.unsent.rawValue
            let unsentSeq = (r["unsent_seq"] as Int64?).map(UInt64.init)
            if seq > maxAckedSeq { maxAckedSeq = seq }
            if at > ackedMaxAt { ackedMaxAt = at }
            var events = changeEventsByTarget[CountdownTargetKey(sender: r["sender_account"], client: clientData)] ?? []
            if unsent, let unsentSeq {
                if unsentSeq > maxAckedSeq { maxAckedSeq = unsentSeq }
                events.append(.init(seq: unsentSeq, at: UInt64.max, account: sender, kind: .unsend))
            }
            // A row with no `unsent_seq`, or an own unsend still in flight, counts as unsent before
            // any later countdown, so it never blocks one.
            ackedEntries.append(CountdownTimeline.Entry(
                seq: seq, at: at, durationS: durationS, sender: sender, events: events, unsentWithoutSeq: unsent && unsentSeq == nil
            ))
            ackedSeqToMessage[seq] = messageID
            if let chatServerID, let client = ID16(blob: clientData) {
                keyBySeq[seq] = CountdownBody.key(conversation: chatServerID, sender: sender, clientID: client)
            }
        }
        var voided = Set<Int64>()
        let ackedVoid = CountdownTimeline.voided(ackedEntries)
        for seq in ackedVoid {
            if let messageID = ackedSeqToMessage[seq] { voided.insert(messageID) }
        }
        // The kept countdowns (acked, then provisional) that replace their sender's earlier one.
        var keptForReplace = ackedEntries.filter { !ackedVoid.contains($0.seq) }
        // The same rule for provisional countdowns, in outbox send order after all acked ones: a
        // provisional start while another sender's runs never shows a ring or card that vanishes on
        // ack, and an own one replaces the running own one at once.
        let unackedRows = try Row.fetchAll(
            db,
            sql: """
                SELECT d.message_id, d.sender_account, d.client_id, d.duration_s, m.sent_at, m.state
                FROM countdown d JOIN message m ON m.id = d.message_id
                WHERE d.conversation_id = ? AND d.void = 0 AND (m.seq IS NULL OR m.server_at IS NULL) AND m.state != ?
                ORDER BY m.id ASC
                """,
            arguments: [conversationRow, StoredMessageState.failed.rawValue]
        )
        var syntheticSeqs: [Int64: UInt64] = [:]
        if !unackedRows.isEmpty {
            // Synthetic seqs go above every stored event of the chat, reactions too: a replace
            // sharing a seq with an answer would be dropped as a duplicate.
            if let top = try Int64.fetchOne(
                db, sql: "SELECT max(seq) FROM countdown_event WHERE conversation_id = ? AND seq IS NOT NULL", arguments: [conversationRow]
            ), top > 0, UInt64(top) > maxAckedSeq {
                maxAckedSeq = UInt64(top)
            }
            // The server judges by acceptance time, and an unacked row cannot be accepted before
            // now.
            let nowFloor = serverNowMs ?? wallNowMs ?? 0
            var combined = ackedEntries
            var nextSeq = maxAckedSeq &+ 1
            var floorAt = max(ackedMaxAt, nowFloor)
            var syntheticToMessage: [(seq: UInt64, message: Int64)] = []
            syntheticToMessage.reserveCapacity(unackedRows.count)
            for r in unackedRows {
                guard let sender = ID16(uuidString: r["sender_account"]) else { continue }
                let messageID: Int64 = r["message_id"]
                let durationS = UInt64(r["duration_s"] as Int64)
                let sentAt = UInt64(r["sent_at"] as Int64)
                let unsent = (r["state"] as Int64) == StoredMessageState.unsent.rawValue
                let at = max(Self.estimatedServerMs(sentAt, serverNowMs: serverNowMs, wallNowMs: wallNowMs), floorAt)
                floorAt = at
                let synthSeq = nextSeq
                nextSeq &+= 1
                combined.append(CountdownTimeline.Entry(
                    seq: synthSeq, at: at, durationS: durationS, sender: sender, events: [], unsentWithoutSeq: unsent
                ))
                syntheticToMessage.append((seq: synthSeq, message: messageID))
                syntheticSeqs[messageID] = synthSeq
                if let chatServerID, let client = (r["client_id"] as Data?).flatMap(ID16.init(blob:)) {
                    keyBySeq[synthSeq] = CountdownBody.key(conversation: chatServerID, sender: sender, clientID: client)
                }
            }
            let combinedVoid = CountdownTimeline.voided(combined)
            for entry in syntheticToMessage where combinedVoid.contains(entry.seq) {
                voided.insert(entry.message)
            }
            // An own send unsent before the server took it never reached anyone: it replaces
            // nothing.
            keptForReplace = combined.filter { !combinedVoid.contains($0.seq) && !($0.seq > maxAckedSeq && $0.unsentWithoutSeq) }
        }
        let replacers = CountdownTimeline.replacers(keptForReplace)
        let keptBySeq = Dictionary(keptForReplace.map { ($0.seq, $0) }, uniquingKeysWith: { a, _ in a })
        let meID = ID16(uuidString: me)
        let ownDeviceString = ownDevice?.uuidString
        var out = [Int64: CountdownRead]()
        for r in rows {
            let messageID: Int64 = r["message_id"]
            guard !voided.contains(messageID), let sender = ID16(uuidString: r["sender_account"]), let client = ID16(blob: r["client_id"] as Data),
                  let conversationServer = ID16(uuidString: r["server_id"])
            else { continue }
            let duration = UInt64(r["duration_s"] as Int64)
            let stateRaw: Int64 = r["state"]
            let unsent = stateRaw == StoredMessageState.unsent.rawValue
            let failed = stateRaw == StoredMessageState.failed.rawValue
            let key = CountdownBody.key(conversation: conversationServer, sender: sender, clientID: client)
            let actions: [CountdownActionRecord]
            let cutLc: Int64?
            if let accountTag, !accountTag.isEmpty {
                actions = try CountdownActionStore.readActions(accountTag: accountTag, key: key, in: db)
                cutLc = try CountdownActionStore.readCut(accountTag: accountTag, key: key, in: db)?.cutLc
            } else {
                actions = []
                cutLc = nil
            }
            let keyJournalEntries = journalEntries.filter { entry in
                if case .tap(let tap) = entry.kind { return tap.key == key }
                return false
            }
            let actionClientIDs = Set(actions.map(\.clientID))
            var read = CountdownRead(
                key: key, messageID: messageID,
                conversationRow: conversationRow, conversationServerID: r["server_id"], sender: sender, client: client, durationS: duration,
                line: (r["line"] as Int64?).map(Int.init), origin: nil, sentAtMs: UInt64(r["sent_at"] as Int64), unsent: unsent, failed: failed,
                state: nil, myAnswer: nil, orderFold: nil, actions: actions, cutLc: cutLc, journalEntries: keyJournalEntries
            )
            // Two quick own sends, both on their way: replaced at once, as the server will end it.
            if let synth = syntheticSeqs[messageID], let r = replacers[synth], let entry = keptBySeq[synth] {
                let origin = CountdownTimeline.Origin(seq: entry.seq, at: entry.at, durationS: entry.durationS, sender: entry.sender)
                read.provisionalReplaced = CountdownTimeline.fold(origin, events: [r]).terminal == .replaced
                if read.provisionalReplaced { read.replacedByKey = keyBySeq[r.seq] }
            }
            if let seq = r["seq"] as Int64?, let at = r["server_at"] as Int64? {
                let origin = CountdownTimeline.Origin(seq: UInt64(seq), at: UInt64(at), durationS: duration, sender: sender)
                read.origin = origin
                var events = [CountdownTimeline.Event]()
                var storedOwnEventClientIDs = Set<String>()
                var storedEventSeqs = Set<UInt64>()
                for e in try Row.fetchAll(
                    db,
                    sql: """
                        SELECT e.account, e.client_id, e.kind, e.answer, e.seq, e.at, e.author_device,
                          (SELECT r.emoji FROM reaction r WHERE r.client_id = e.client_id AND r.message_id = ?) AS reaction_emoji
                        FROM countdown_event e
                        WHERE e.conversation_id = ? AND e.target_sender = ? AND e.target_client = ? AND e.seq IS NOT NULL AND e.at IS NOT NULL
                        """,
                    arguments: [messageID, conversationRow, sender.uuidString, client.bytes]
                ) {
                    guard let account = ID16(uuidString: e["account"]), let kind = StoredCountdownEvent(rawValue: e["kind"]) else { continue }
                    let eventSeq = UInt64(e["seq"] as Int64)
                    let eventClientID = ID16(blob: e["client_id"] as Data)
                    let eventAuthorDevice = e["author_device"] as String?
                    let isOwnAccount = (meID == account)
                    let matchedAction = eventClientID.map { actionClientIDs.contains($0.uuidString) } ?? false
                    let matchedDevice = (ownDeviceString != nil && eventAuthorDevice == ownDeviceString)
                    let fromThisDevice = isOwnAccount && (matchedAction || matchedDevice)
                    let k: CountdownTimeline.Kind = switch kind {
                    case .extend: .extend
                    case .cancel: .cancel
                    // A plain 👍, ⏳ or 👎 stored with no `answer` counts by the emoji its reaction
                    // row still holds, so every phone folds it the same.
                    case .reaction: .reaction(
                        (e["answer"] as String?).flatMap(CountdownAnswer.init(rawValue:))
                            ?? (e["reaction_emoji"] as String?).flatMap { emoji in CountdownAnswer.allCases.first { $0.emoji == emoji } }
                    )
                    }
                    if kind == .reaction {
                        storedEventSeqs.insert(eventSeq)
                        if fromThisDevice, let eventClientID {
                            storedOwnEventClientIDs.insert(eventClientID.uuidString)
                        }
                    }
                    events.append(.init(
                        seq: eventSeq,
                        at: UInt64(e["at"] as Int64),
                        account: account,
                        kind: k,
                        clientID: eventClientID,
                        fromThisDevice: fromThisDevice
                    ))
                }
                // A later kept countdown by the same sender ends this one as replaced if it still
                // ran then.
                if let r = replacers[UInt64(seq)] { events.append(r) }
                if unsent {
                    // The stored retract `seq`, so events before it fold in server order; rows
                    // without one end the fold at `UInt64.max`.
                    let unsendSeq = (r["unsent_seq"] as Int64?).map(UInt64.init).flatMap { $0 > UInt64(seq) ? $0 : nil } ?? UInt64.max
                    events.append(.init(seq: unsendSeq, at: UInt64.max, account: sender, kind: .unsend))
                }
                let state = CountdownTimeline.fold(origin, events: events, ownAccount: meID)
                read.state = state
                // The sender's later countdown takes this one's card also when this one had ended
                // or was cancelled before it came: only the card changes hands, the fold stays. An
                // unsent one keeps the link so a chain reads through it; it hands no card on.
                if let r = replacers[UInt64(seq)] {
                    read.replacedByKey = keyBySeq[r.seq]
                }
                var countedEventSeqs = Set<UInt64>()
                for e in events {
                    if let cid = e.clientID, state.countedClientIDs.contains(cid) {
                        countedEventSeqs.insert(e.seq)
                    }
                }
                let orderFold = CountdownOrderFold(
                    held: true,
                    timeline: state,
                    actions: actions,
                    storedOwnEventClientIDs: storedOwnEventClientIDs,
                    storedEventSeqs: storedEventSeqs,
                    countedEventSeqs: countedEventSeqs
                )
                read.orderFold = orderFold
                read.myAnswer = CountdownOrder.selection(
                    key: key,
                    journal: keyJournalEntries,
                    actions: actions,
                    cutLc: cutLc,
                    fold: orderFold,
                    serverNowMs: serverNowMs
                ).answer.countdownAnswer
            } else if meID != nil {
                let unheldFold = CountdownOrderFold(held: false)
                read.myAnswer = CountdownOrder.selection(
                    key: key,
                    journal: keyJournalEntries,
                    actions: actions,
                    cutLc: cutLc,
                    fold: unheldFold,
                    serverNowMs: serverNowMs
                ).answer.countdownAnswer
            }
            out[messageID] = read
        }
        return out
    }

    enum CountdownDispatchCheck: Sendable {
        case proceed
        case dropped
        case hold
        case writeFailed
    }

    enum CountdownInFlightMarkResult: Sendable {
        case marked
        case notReady
        case writeFailed
    }

    /// When `CountdownOrder.shouldDropAtDispatch` drops an unsealed action, its outbox row goes and
    /// `countdown_action` stays as `.dropped`, so its pre-end `moment < end` stands.
    func checkCountdownDispatch(_ item: OutboxItem, actionLc: Int64) async -> CountdownDispatchCheck {
        guard let store, let own else { return .hold }
        guard let sampledNow = sampledServerNowMs else { return .hold }
        guard let accountTag = currentSignedInCountdownAccountTag(ensureSecret: false), !accountTag.isEmpty else {
            return .hold
        }
        let ownAccount = own.account
        let ownDevice = own.device
        let result: CountdownDispatchCheck
        do {
            result = try await store.write { db -> CountdownDispatchCheck in
                guard let stored = try CountdownActionStore.readStoredAction(
                    accountTag: accountTag,
                    lc: actionLc,
                    in: db
                ) else {
                    return .proceed
                }
                guard !stored.action.unread, stored.action.sentState == .queued else {
                    return .hold
                }
                if let lookup = try Self.lookupCountdownForOrder(
                    key: stored.action.key,
                    ownAccount: ownAccount,
                    ownDevice: ownDevice,
                    accountTag: accountTag,
                    sampledNow: sampledNow,
                    in: db
                ),
                   CountdownOrder.shouldDropAtDispatch(
                       action: stored.action,
                       fold: lookup.orderFold,
                       sampledServerNowMs: sampledNow
                   )
                {
                    try CountdownActionStore.updateSentState(
                        accountTag: accountTag,
                        lc: actionLc,
                        sentState: .dropped,
                        in: db
                    )
                    try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                    try db.execute(sql: "DELETE FROM reaction WHERE client_id = ?", arguments: [item.clientID.bytes])
                    return .dropped
                }
                return .proceed
            }
        } catch {
            return .writeFailed
        }
        if result == .dropped {
            emit(.messagesChanged(conversationID: item.conversation.uuidString))
            notifyCountdownDrained()
        }
        return result
    }

    /// Right before sealing or posting.
    func markCountdownActionInFlight(_ item: OutboxItem, actionLc: Int64) async -> CountdownInFlightMarkResult {
        guard let store,
              let accountTag = currentSignedInCountdownAccountTag(ensureSecret: false),
              !accountTag.isEmpty
        else { return .notReady }
        #if DEBUG
        let shouldFailWrite: Bool
        if countdownMarkInFlightFailuresRemaining > 0 {
            countdownMarkInFlightFailuresRemaining -= 1
            shouldFailWrite = true
        } else {
            shouldFailWrite = false
        }
        #else
        let shouldFailWrite = false
        #endif
        do {
            let marked = try await store.write { db -> Bool in
                if shouldFailWrite {
                    throw StoreWriteFailed()
                }
                return try CountdownActionStore.markInFlight(accountTag: accountTag, lc: actionLc, in: db)
            }
            return marked ? .marked : .notReady
        } catch {
            return .writeFailed
        }
    }

    /// Back to `.queued` when a send attempt stops or fails without a permanent refusal. True when
    /// the store write succeeded (or no store exists).
    @discardableResult
    func resetCountdownActionInFlight(_ item: OutboxItem, actionLc: Int64) async -> Bool {
        guard let store else { return true }
        let accountTag = currentSignedInCountdownAccountTag(ensureSecret: false)
        return (try? await store.write { db -> Bool in
            try CountdownActionStore.resetActionInFlightToQueued(
                accountTag: accountTag,
                lc: actionLc,
                clientID: item.clientID,
                in: db
            )
        }) != nil
    }

    nonisolated static func countdownItem(
        _ read: CountdownRead, me: String, now: UInt64, sampledNow: UInt64? = nil, wall: (UInt64) -> UInt64,
        people: [String: MessageItem.Sender], members: Set<String>
    ) -> MessageCountdown? {
        let isMine = read.sender.uuidString == me
        // Own and on its way: provisional, from the tap.
        guard let state = read.state else {
            guard isMine, !read.unsent else { return nil }
            let end = read.sentAtMs + read.durationS * 1000
            return MessageCountdown(
                key: read.key, phase: read.provisionalReplaced ? .replaced : now < end ? .running : .ended, end: Date(timeIntervalSince1970: TimeInterval(wall(end)) / 1000),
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
            guard var person = people[account.uuidString] else { return nil }
            // This account's own answer is said apart on screen ("Your answer"), never by name.
            person.isMe = person.isMe || account.uuidString.caseInsensitiveCompare(me) == .orderedSame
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
        // Through `CountdownOrder.selection` over the stored actions, cuts, fold and unsettled
        // journal entries.
        let mine: CountdownAnswer?
        if let orderFold = read.orderFold {
            mine = CountdownOrder.selection(
                key: read.key,
                journal: read.journalEntries,
                actions: read.actions,
                cutLc: read.cutLc,
                fold: orderFold,
                serverNowMs: sampledNow
            ).answer.countdownAnswer
        } else if let meID = ID16(uuidString: me) {
            mine = phase == .running ? read.myAnswer : state.answers[meID]
        } else {
            mine = nil
        }
        // The user's own answer counts at once: a tap still on its way stands in place of what the
        // fold last confirmed, so the row never shows nothing or the previous choice.
        var shown = answers
        if !isMine, phase == .running, shown.first(where: { $0.person.isMe })?.answer != mine {
            let person = shown.first(where: { $0.person.isMe })?.person
                ?? people[me].map { var p = $0; p.isMe = true; return p }
                ?? MessageItem.Sender(accountID: me, handle: nil, isMe: true)
            shown.removeAll { $0.person.isMe }
            // Taken back (offline too): no face of theirs is left beside the capsules.
            if let mine { shown.append(.init(person: person, answer: mine)) }
            shown.sort {
                let a = order.firstIndex(of: $0.answer)!, b = order.firstIndex(of: $1.answer)!
                return a != b ? a < b : $0.person.shownName.localizedStandardCompare($1.person.shownName) == .orderedAscending
            }
        }
        return MessageCountdown(
            key: read.key, phase: phase, end: Date(timeIntervalSince1970: TimeInterval(wall(state.end)) / 1000), durationS: Int(read.durationS),
            extensions: state.extensions, answers: shown, myAnswer: isMine ? nil : mine, isMine: isMine, nudgeHandles: nudge
        )
    }

    // MARK: The sender's changes and the answers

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
            // The server moves or ends the Lock Screen cards with the change message.
            content.countdownChange = change == .extend
                ? .init(key: read.key, addS: MessagesRules.countdownExtendSeconds) : .init(key: read.key, cancel: true)
            try Self.enqueue(content, kind: .message, clientID: client, conversationRow: ref.conversationRow, messageID: row, nowMs: now, in: db)
            return (nil, read.key)
        }
        if let error = outcome.error { throw error }
        countdownWorkLive = true
        emit(.messagesChanged(conversationID: conversationID))
        notifyCountdownDrained(keys: outcome.key.map { [$0] })
        wakeOutbox()
    }

    /// A reaction with the answer's emoji and `answer`; nil takes it back. From a notification
    /// Plain may have just been launched and not hold the message yet: the queue is read once
    /// first.
    func answerCountdown(_ answer: CountdownAnswer?, messageID: String, conversationID: String) async throws {
        try await answerCountdown(
            answer, messageID: messageID, conversationID: conversationID, expectedOwnership: nil
        )
    }

    /// For direct callers with no runner attached. `expectedOwnership` is checked in the same actor
    /// turn that runs `store.write`.
    func answerCountdown(
        _ answer: CountdownAnswer?,
        messageID: String,
        conversationID: String,
        expectedOwnership: CountdownOpOwnership?
    ) async throws {
        await boot()
        if let expectedOwnership {
            let owned = await matchesCountdownOwnership(expectedOwnership)
            if !owned { throw MessagesError.notSignedIn }
        }
        countdownWorkLive = true
        if let conversation = ID16(uuidString: conversationID), let store,
           (try? await store.read({ db in try Self.messageRef(messageID, conversation: conversation, in: db) })) == nil, token != nil {
            _ = await drainQueue()
        }
        if let expectedOwnership {
            let owned = await matchesCountdownOwnership(expectedOwnership)
            if !owned { throw MessagesError.notSignedIn }
        }
        guard let initialStore = store, let initialOwn = own, let conversation = ID16(uuidString: conversationID) else {
            throw MessagesError.notSignedIn
        }
        let initialAccountTag = CountdownAccountTag.make(account: initialOwn.account, ensuringIn: config.secrets)
        let actionLc: Int64?
        if let initialAccountTag, !initialAccountTag.isEmpty {
            actionLc = await allocateCountdownLc(for: initialAccountTag, in: initialStore.base)
        } else {
            actionLc = nil
        }
        if let expectedOwnership {
            let owned = await matchesCountdownOwnership(expectedOwnership)
            if !owned { throw MessagesError.notSignedIn }
        }
        guard let store, let own, initialStore.sameLease(store), own.account == initialOwn.account else {
            throw MessagesError.notSignedIn
        }
        let now = nowMs
        let sampledNow = sampledServerNowMs
        let tappedAtMs = sampledNow ?? now
        let client = Identifiers.makeClientID(nowMs: now)
        let me = own.account
        let ownDevice = own.device
        let accountTag = initialAccountTag
        let outcome = try await store.write { db -> MessagesError? in
            guard let ref = try Self.messageRef(messageID, conversation: conversation, in: db), ref.author != me, ref.state != .unsent
            else { return .notAllowed }
            guard let read = try Self.readCountdowns(
                [ref.rowID],
                conversationRow: ref.conversationRow,
                me: me.uuidString,
                ownDevice: ownDevice,
                accountTag: accountTag,
                serverNowMs: sampledNow,
                in: db
            )[ref.rowID],
                  let state = read.state,
                  let orderFold = read.orderFold,
                  CountdownOrder.notEnded(fold: orderFold, serverNowMs: sampledNow)
            else { return .notAllowed }
            let reactor = try db.contactID(me, nowMs: now)
            let existing = try Row.fetchOne(db, sql: "SELECT emoji, seq FROM reaction WHERE message_id = ? AND reactor_id = ?", arguments: [ref.rowID, reactor])
            let current: String? = existing?["emoji"]
            let emoji = answer?.emoji
            guard let wire = emoji ?? current else { return nil }
            try Self.keepLegacyAnswer(messageRow: ref.rowID, reactor: reactor, in: db)
            try db.execute(
                sql: "INSERT OR REPLACE INTO reaction (message_id, reactor_id, emoji, client_id, seq, sent_at, answer) VALUES (?, ?, ?, ?, ?, ?, ?)",
                arguments: [ref.rowID, reactor, emoji, client.bytes, (existing?["seq"] as Int64?) ?? 0, Int64(now), answer?.rawValue]
            )
            let content = OutboxContent(
                body: BodyEncoder.reaction(target: ref.clientID, targetAuthor: ref.author, emoji: wire, remove: emoji == nil, answer: answer),
                envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone,
                quietAccount: emoji == nil ? nil : ref.author.uuidString
            )
            if let accountTag, !accountTag.isEmpty, let actionLc {
                let action = CountdownActionRecord(
                    lc: actionLc,
                    key: read.key,
                    clientID: client.uuidString,
                    value: CountdownJournalAnswer(answer),
                    momentServerMs: sampledNow,
                    sentState: .queued,
                    postEnd: false,
                    unread: false,
                    fromRow: false
                )
                try CountdownActionStore.drainInsert(
                    CountdownDrainInsertRequest(
                        accountTag: accountTag,
                        action: action,
                        clientID: client,
                        tappedAtMs: tappedAtMs,
                        heldEndServerMs: state.end,
                        outbox: CountdownActionOutboxPayload(
                            content: content,
                            conversationRow: ref.conversationRow,
                            messageID: ref.rowID,
                            nowMs: now
                        )
                    ),
                    in: db
                )
            } else {
                try Self.enqueue(content, kind: .reaction, clientID: client, conversationRow: ref.conversationRow, messageID: ref.rowID, nowMs: now, in: db)
            }
            return nil
        }
        if let outcome { throw outcome }
        if let expectedOwnership {
            let owned = await matchesCountdownOwnership(expectedOwnership)
            if !owned { throw MessagesError.notSignedIn }
        }
        emit(.messagesChanged(conversationID: conversationID))
        notifyCountdownSchedulePass()
        wakeOutbox()
        // The person knows the buttons: the one-time moment is had. On its own task, so the answer
        // never waits for it.
        if answer != nil {
            let key = Self.bound ?? current.key
            _ = Self.$bound.withValue(key) { Task { await self.markTaught(FixedChoices.messagesCountdownIntroTopic) } }
        }
    }

    private func matchesCountdownOwnership(_ expected: CountdownOpOwnership) async -> Bool {
        guard expected.hasAccount,
              let expectedTag = expected.accountTag,
              currentBatchEpoch == expected.sessionEpoch,
              let account = own?.account,
              store != nil,
              session?.enrolled == true,
              session?.invalid == false,
              session?.banned == false,
              token != nil
        else { return false }
        let currentTag = CountdownAccountTag.make(account: account, readingFrom: config.secrets)
        guard currentTag == expectedTag else { return false }
        let signOutOpen = await countdownEffectsStore.isSignOutOpen(for: expectedTag)
        guard !signOutOpen,
              currentBatchEpoch == expected.sessionEpoch,
              let postAccount = own?.account,
              store != nil,
              session?.enrolled == true,
              session?.invalid == false,
              session?.banned == false,
              token != nil
        else { return false }
        let postTag = CountdownAccountTag.make(account: postAccount, readingFrom: config.secrets)
        return postTag == expectedTag
    }
}

extension MessagesEngine {
    /// A reminder's and card's words: the text without the line old builds read, else a link card's
    /// title, else "Countdown".
    nonisolated static func countdownLabel(body: String?, cardTitle: String?, line: Int?) -> String {
        let words = CountdownBody.display(body ?? "", line: line).trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty { return words }
        if let title = cardTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        return CountdownWords.countdown
    }

    func countdownCatchingUp() -> Bool { queueDrains > 0 || !queueCaughtUpOnce }

    /// A pushed card's message is judged after a queue read that reached the end.
    func countdownDrainsCompleted() -> Int { queueDrainsCompleted }

    func countdownCatchUp() async {
        _ = await runCountdownCatchUp()
    }

    /// True only when a queue drain that started during this call reached the queue's head. False
    /// otherwise, so the runner keeps the unmatched card's read outstanding.
    func runCountdownCatchUp() async -> Bool {
        await boot()
        guard !signOutQuarantined, store != nil, token != nil, session?.enrolled == true, queueDrains == 0 else { return false }
        countdownWorkLive = true
        if await drainQueue() {
            notifyCountdownDrained()
            return true
        }
        return false
    }

    /// The journal never allocates an `lc` below SQLite's durable floor or this engine's own
    /// counter.
    @discardableResult
    func syncCountdownJournalFloor(for accountTag: String, in targetStore: MessagesStore? = nil) async -> Int64 {
        guard !accountTag.isEmpty else { return CountdownChoices.initialLc }
        let activeStore = targetStore ?? store?.base
        let dbFloor: Int64
        if let activeStore {
            dbFloor = (try? await activeStore.read { db in
                try CountdownActionStore.durableNextLcFloor(accountTag: accountTag, in: db)
            }) ?? CountdownChoices.initialLc
        } else {
            dbFloor = CountdownChoices.initialLc
        }
        let localFloor = countdownNextLcByAccount[accountTag] ?? CountdownChoices.initialLc
        let floor = max(dbFloor, localFloor, CountdownChoices.initialLc)
        countdownNextLcByAccount[accountTag] = floor
        countdownIntakeJournal?.raiseLcFloor(to: floor, for: accountTag)
        return floor
    }

    /// The next strictly increasing local order number (`lc`), from the attached journal, else
    /// above SQLite's durable floor.
    func allocateCountdownLc(for accountTag: String, in targetStore: MessagesStore? = nil) async -> Int64 {
        let floor = await syncCountdownJournalFloor(for: accountTag, in: targetStore)
        if let journal = countdownIntakeJournal {
            journal.raiseLcFloor(to: floor, for: accountTag)
            let fence = CountdownIntakeJournal.OwnershipFence(accountTag: accountTag, sessionEpoch: currentBatchEpoch)
            if let lc = try? await journal.allocateReadLc(accountTag: accountTag, ownership: fence) {
                countdownNextLcByAccount[accountTag] = max(countdownNextLcByAccount[accountTag] ?? CountdownChoices.initialLc, lc + 1)
                return lc
            }
        }
        let lc = max(floor, countdownNextLcByAccount[accountTag] ?? CountdownChoices.initialLc, CountdownChoices.initialLc)
        countdownNextLcByAccount[accountTag] = lc + 1
        return lc
    }

    /// The next `lc`, without advancing it.
    func peekCountdownNextLc(for accountTag: String, dbFloor: Int64 = CountdownChoices.initialLc) async -> Int64 {
        let journalNext: Int64
        if let journal = countdownIntakeJournal {
            journalNext = (try? await journal.peekNextLc(for: accountTag)) ?? CountdownChoices.initialLc
        } else {
            journalNext = CountdownChoices.initialLc
        }
        let localNext = countdownNextLcByAccount[accountTag] ?? CountdownChoices.initialLc
        return max(dbFloor, localNext, journalNext, CountdownChoices.initialLc)
    }

    /// Does not call `boot()`, so it is safe inside `bootOnce()`. Nil when signed out, invalid,
    /// banned, or the tag is unreadable.
    func currentSignedInCountdownAccountTag(ensureSecret: Bool) -> String? {
        guard case .signedIn(let tag) = currentCountdownAccountIdentity(ensureSecret: ensureSecret) else {
            return nil
        }
        return tag
    }

    /// For destructive countdown operations: tells confirmed signed-out from identity unavailable
    /// (an active session whose tag secret cannot be read or whose enrolled store is not yet open).
    func currentCountdownAccountIdentity(ensureSecret: Bool) -> CountdownAccountIdentityState {
        guard !signOutQuarantined else {
            return .unavailable
        }
        guard let session,
              session.invalid == false,
              session.banned == false,
              token != nil
        else {
            return .signedOut
        }
        guard session.enrolled == true,
              store != nil,
              let account = own?.account
        else {
            return .unavailable
        }
        let tag = ensureSecret
            ? CountdownAccountTag.make(account: account, ensuringIn: config.secrets)
            : CountdownAccountTag.make(account: account, readingFrom: config.secrets)
        guard let tag, !tag.isEmpty else { return .unavailable }
        return .signedIn(accountTag: tag)
    }

    /// The session epoch to retire when opening sign-out for `accountTag`; nil when a different
    /// session already replaced it.
    func countdownRetiringEpoch(for accountTag: String) -> Int? {
        if CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) {
            return currentBatchEpoch
        }
        if currentSignedInCountdownAccountTag(ensureSecret: false) == accountTag {
            return currentBatchEpoch
        }
        return nil
    }

    /// Drops every journal bucket outside `expectedIdentity`, checked both on the actor and inside
    /// `journal.lock`. Never sweeps when the identity is `.unavailable` or stale.
    @discardableResult
    func sweepOrphanCountdownJournalBuckets(
        expectedIdentity: CountdownAccountIdentityState,
        expectedSessionEpoch: Int
    ) async -> Bool {
        guard expectedIdentity != .unavailable,
              currentBatchEpoch == expectedSessionEpoch,
              let journal = countdownIntakeJournal
        else { return false }
        let currentIdentity = currentCountdownAccountIdentity(ensureSecret: false)
        guard currentIdentity != .unavailable,
              currentIdentity == expectedIdentity
        else { return false }
        let keepTag: String? = switch expectedIdentity {
        case .signedIn(let tag): tag
        case .signedOut: nil
        case .unavailable: nil
        }
        return (try? await journal.dropOrphanBuckets(
            keepingAccountTag: keepTag,
            expectedSessionEpoch: expectedSessionEpoch
        )) ?? false
    }

    /// Races a queue read against `seconds` for a pending tap at `throughLc`. Reaching the head
    /// raises `read_lc` and `full_read_lc`; a timeout or failure raises `read_lc` ONLY, so the tap
    /// can settle without claiming a full read.
    @discardableResult
    func catchUpForCountdownTap(
        throughLc: Int64,
        within seconds: TimeInterval = CountdownChoices.tapReadTimeoutSeconds
    ) async -> Bool {
        await boot()
        guard let startStore = store,
              let currentToken = token,
              let accountTag = currentSignedInCountdownAccountTag(ensureSecret: true),
              !accountTag.isEmpty
        else { return false }
        countdownWorkLive = true
        let epoch = currentBatchEpoch
        if let meta = try? await CountdownActionStore.readMeta(accountTag: accountTag, from: startStore.base),
           meta.readLc > throughLc
        {
            return true
        }
        let minNextLc = max(throughLc + 1, CountdownChoices.initialLc)
        countdownNextLcByAccount[accountTag] = max(countdownNextLcByAccount[accountTag] ?? CountdownChoices.initialLc, minNextLc)
        countdownIntakeJournal?.raiseLcFloor(to: minNextLc, for: accountTag)
        let readLc = await allocateCountdownLc(for: accountTag, in: startStore.base)
        guard currentBatchEpoch == epoch, self.token == currentToken, startStore.sameLease(self.store) else {
            return false
        }
        let gate = CountdownTapReadRaceGate()
        let drainTask = MessagesEngine.$bound.withValue(nil) {
            Task { [weak self] in
                guard let self else {
                    gate.finish(reachedHead: false)
                    return
                }
                let ok = await self.drainQueue(preallocatedReadLc: (accountTag: accountTag, readLc: readLc))
                gate.finish(reachedHead: ok)
            }
        }
        let timeoutSeconds = max(0.01, seconds)
        let timerTask = Task {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            if !Task.isCancelled {
                gate.finish(reachedHead: false)
            }
        }
        let reachedHead = await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            drainTask.cancel()
            timerTask.cancel()
            gate.finish(reachedHead: false)
        }
        timerTask.cancel()
        if !reachedHead {
            drainTask.cancel()
            if !Task.isCancelled,
               currentBatchEpoch == epoch,
               self.token == currentToken,
               startStore.sameLease(self.store)
            {
                _ = try? await CountdownActionStore.recordQueueReadCompletion(
                    accountTag: accountTag,
                    readLc: readLc,
                    reachedHead: false,
                    in: startStore.base
                )
            }
        }
        notifyCountdownSchedulePass()
        return reachedHead
    }

    /// On local leave, at once, with a `.cut(scope: .chat)` journal entry; `leaves_cut` advances to
    /// `leaves_seen`.
    func recordImmediateLeaveCut(conversationServerID: String) async {
        guard countdownWorkLive,
              let store,
              let accountTag = currentSignedInCountdownAccountTag(ensureSecret: true),
              !accountTag.isEmpty,
              !conversationServerID.isEmpty
        else { return }
        let now = nowMs
        let sampledNow = sampledServerNowMs
        let provisionalAtMs: UInt64? = sampledNow == nil ? now : nil
        let expiresAtMs = CountdownActionStore.unreadAndCutExpiresAtMs(from: sampledNow ?? now)
        let cut = CountdownJournalCut(
            scope: .chat,
            conversationServerID: conversationServerID,
            provisionalWallMs: now
        )
        let cutLc: Int64
        _ = await syncCountdownJournalFloor(for: accountTag, in: store.base)
        if let journal = countdownIntakeJournal,
           let entry = try? await journal.appendCut(
               accountTag: accountTag,
               scope: .chat,
               conversationServerID: conversationServerID,
               provisionalWallMs: now,
               ownership: CountdownIntakeJournal.OwnershipFence(accountTag: accountTag, sessionEpoch: currentBatchEpoch)
           )
        {
            cutLc = entry.lc
            countdownNextLcByAccount[accountTag] = max(countdownNextLcByAccount[accountTag] ?? CountdownChoices.initialLc, cutLc + 1)
        } else {
            cutLc = await allocateCountdownLc(for: accountTag, in: store.base)
        }
        _ = try? await store.write { db in
            _ = try CountdownActionStore.applyCutToKnownCountdowns(
                accountTag: accountTag,
                cut: cut,
                cutLc: cutLc,
                provisionalAtMs: provisionalAtMs,
                expiresAtMs: expiresAtMs,
                in: db
            )
            if let chatCut = try CountdownActionStore.readChatCut(
                accountTag: accountTag,
                conversationServerID: conversationServerID,
                in: db
            ), chatCut.leavesSeen > chatCut.leavesCut {
                _ = try CountdownActionStore.advanceChatLeavesCut(
                    accountTag: accountTag,
                    conversationServerID: conversationServerID,
                    to: chatCut.leavesSeen,
                    in: db
                )
            }
        }
    }

    /// Reserved order state for writing a sender's suppression cut inside the block's own
    /// transaction.
    struct PreparedBlockCut: Sendable {
        var accountTag: String
        var cutLc: Int64
    }

    /// Reserves an `lc` above all prior journal entries when countdown work is live, appending
    /// nothing to `journal.json` before SQLite commits the block. Idle accounts never touch the
    /// journal or Keychain.
    func prepareBlockCut(for senderAccountID: String) async -> PreparedBlockCut? {
        guard countdownWorkLive,
              let store,
              let accountTag = currentSignedInCountdownAccountTag(ensureSecret: true),
              !accountTag.isEmpty,
              !senderAccountID.isEmpty
        else { return nil }
        let cutLc = await allocateCountdownLc(for: accountTag, in: store.base)
        return PreparedBlockCut(accountTag: accountTag, cutLc: cutLc)
    }

    /// In the block's own transaction, so a crash right after it commits never loses the cut.
    @discardableResult
    nonisolated static func applyBlockCutInTransaction(
        accountTag: String,
        senderAccountID: String,
        preallocatedCutLc: Int64,
        nowMs: UInt64,
        sampledNowMs: UInt64?,
        in db: Database
    ) throws -> Int64 {
        guard !accountTag.isEmpty, !senderAccountID.isEmpty else { return preallocatedCutLc }
        let dbFloor = try CountdownActionStore.durableNextLcFloor(accountTag: accountTag, in: db)
        let effectiveCutLc = max(preallocatedCutLc, dbFloor, CountdownChoices.initialLc)
        let cut = CountdownJournalCut(
            scope: .sender,
            senderAccountID: senderAccountID,
            provisionalWallMs: nowMs
        )
        let provisionalAtMs: UInt64? = sampledNowMs == nil ? nowMs : nil
        let expiresAtMs = CountdownActionStore.unreadAndCutExpiresAtMs(from: sampledNowMs ?? nowMs)
        _ = try CountdownActionStore.applyCutToKnownCountdowns(
            accountTag: accountTag,
            cut: cut,
            cutLc: effectiveCutLc,
            provisionalAtMs: provisionalAtMs,
            expiresAtMs: expiresAtMs,
            in: db
        )
        return effectiveCutLc
    }

    /// Raises the in-process and journal `lc` floor after the block's transaction committed its
    /// cut.
    func finishBlockCutJournalSync(accountTag: String, cutLc: Int64) {
        let nextFloor = max(cutLc + 1, CountdownChoices.initialLc)
        countdownNextLcByAccount[accountTag] = max(countdownNextLcByAccount[accountTag] ?? CountdownChoices.initialLc, nextFloor)
        countdownIntakeJournal?.raiseLcFloor(to: nextFloor, for: accountTag)
    }

    /// Only after SQLite committed the block and its cut, so any undrained journal tap also sees
    /// it.
    func appendJournalBlockCutIfNeeded(
        accountTag: String,
        senderAccountID: String,
        cutLc: Int64,
        nowMs: UInt64
    ) async {
        guard countdownWorkLive,
              let journal = countdownIntakeJournal,
              !accountTag.isEmpty,
              !senderAccountID.isEmpty,
              currentSignedInCountdownAccountTag(ensureSecret: false) == accountTag
        else { return }
        _ = try? await journal.appendCut(
            accountTag: accountTag,
            scope: .sender,
            senderAccountID: senderAccountID,
            provisionalWallMs: nowMs,
            preallocatedLc: cutLc,
            ownership: CountdownIntakeJournal.OwnershipFence(accountTag: accountTag, sessionEpoch: currentBatchEpoch)
        )
    }

    /// On block, at once, with a `.cut(scope: .sender)` journal entry.
    func recordBlockCut(senderAccountID: String) async {
        guard countdownWorkLive,
              let store,
              let accountTag = currentSignedInCountdownAccountTag(ensureSecret: true),
              !accountTag.isEmpty,
              !senderAccountID.isEmpty
        else { return }
        let now = nowMs
        let sampledNow = sampledServerNowMs
        let provisionalAtMs: UInt64? = sampledNow == nil ? now : nil
        let expiresAtMs = CountdownActionStore.unreadAndCutExpiresAtMs(from: sampledNow ?? now)
        let cut = CountdownJournalCut(
            scope: .sender,
            senderAccountID: senderAccountID,
            provisionalWallMs: now
        )
        let cutLc: Int64
        _ = await syncCountdownJournalFloor(for: accountTag, in: store.base)
        if let journal = countdownIntakeJournal,
           let entry = try? await journal.appendCut(
               accountTag: accountTag,
               scope: .sender,
               senderAccountID: senderAccountID,
               provisionalWallMs: now,
               ownership: CountdownIntakeJournal.OwnershipFence(accountTag: accountTag, sessionEpoch: currentBatchEpoch)
           )
        {
            cutLc = entry.lc
            countdownNextLcByAccount[accountTag] = max(countdownNextLcByAccount[accountTag] ?? CountdownChoices.initialLc, cutLc + 1)
        } else {
            cutLc = await allocateCountdownLc(for: accountTag, in: store.base)
        }
        _ = try? await store.write { db in
            _ = try CountdownActionStore.applyCutToKnownCountdowns(
                accountTag: accountTag,
                cut: cut,
                cutLc: cutLc,
                provisionalAtMs: provisionalAtMs,
                expiresAtMs: expiresAtMs,
                in: db
            )
        }
    }

    /// Crash recovery: repairs `leaves_seen > leaves_cut` in `countdown_chat_cut`.
    @discardableResult
    func processPendingCountdownLeaveCuts(for accountTag: String) async -> Bool {
        guard !accountTag.isEmpty else { return false }
        let signOutOpen = await countdownEffectsStore.isSignOutOpen(for: accountTag)
        guard !signOutOpen,
              let store,
              currentSignedInCountdownAccountTag(ensureSecret: false) == accountTag
        else { return false }
        let pending = (try? await store.read { db in
            try CountdownActionStore.readPendingChatLeaveCuts(accountTag: accountTag, in: db)
        }) ?? []
        guard !pending.isEmpty else { return false }
        var didWork = false
        for record in pending {
            var currentLeavesCut = record.leavesCut
            while true {
                let nextLc = await peekCountdownNextLc(for: accountTag)
                guard let decision = CountdownOrder.leaveCutDecision(
                    isAccountSignedIn: true,
                    leavesSeen: record.leavesSeen,
                    leavesCut: currentLeavesCut,
                    nextLc: nextLc
                ) else { break }
                let now = nowMs
                let sampledNow = sampledServerNowMs
                let provisionalAtMs: UInt64? = sampledNow == nil ? now : nil
                let expiresAtMs = CountdownActionStore.unreadAndCutExpiresAtMs(from: sampledNow ?? now)
                let cut = CountdownJournalCut(
                    scope: .chat,
                    conversationServerID: record.conversationServerID,
                    provisionalWallMs: now
                )
                let cutLc: Int64
                _ = await syncCountdownJournalFloor(for: accountTag, in: store.base)
                if let journal = countdownIntakeJournal,
                   let entry = try? await journal.appendCut(
                       accountTag: accountTag,
                       scope: .chat,
                       conversationServerID: record.conversationServerID,
                       provisionalWallMs: now,
                       ownership: CountdownIntakeJournal.OwnershipFence(accountTag: accountTag, sessionEpoch: currentBatchEpoch)
                   )
                {
                    cutLc = entry.lc
                    countdownNextLcByAccount[accountTag] = max(countdownNextLcByAccount[accountTag] ?? CountdownChoices.initialLc, cutLc + 1)
                } else {
                    cutLc = await allocateCountdownLc(for: accountTag, in: store.base)
                }
                _ = try? await store.write { db in
                    _ = try CountdownActionStore.applyCutToKnownCountdowns(
                        accountTag: accountTag,
                        cut: cut,
                        cutLc: cutLc,
                        provisionalAtMs: provisionalAtMs,
                        expiresAtMs: expiresAtMs,
                        in: db
                    )
                    _ = try CountdownActionStore.advanceChatLeavesCut(
                        accountTag: accountTag,
                        conversationServerID: record.conversationServerID,
                        to: decision.newLeavesCut,
                        in: db
                    )
                }
                currentLeavesCut = decision.newLeavesCut
                didWork = true
            }
        }
        return didWork
    }

    /// One journal entry, in one transaction: the action row, its outbox row when queued and held,
    /// and the cuts it brings.
    func drainCountdownJournalEntry(
        _ entry: CountdownJournalEntry,
        accountTag: String,
        expectedOwnership: CountdownOpOwnership?,
        hasOwnDeliveredRow: Bool
    ) async -> CountdownJournalDrainOutcome {
        await boot()
        if let expectedOwnership {
            let owned = await matchesCountdownOwnership(expectedOwnership)
            if !owned { return .ownershipMismatch }
        }
        let signOutOpen = await countdownEffectsStore.isSignOutOpen(for: accountTag)
        if let expectedOwnership {
            if signOutOpen || currentBatchEpoch != expectedOwnership.sessionEpoch {
                return .ownershipMismatch
            }
        }
        guard let store, let own else { return .ownershipMismatch }
        let currentTag = currentSignedInCountdownAccountTag(ensureSecret: false)
        guard currentTag == accountTag else { return .ownershipMismatch }
        // A settings write this drain starts goes under its session alone.
        let sessionKey = scope?.key
        countdownWorkLive = true
        let isSignedIn = !signOutOpen
        let now = nowMs
        let sampledNow = sampledServerNowMs
        let ownAccount = own.account
        let ownDevice = own.device
        let actionClientID = Identifiers.makeClientID(nowMs: now)

        struct TxOutcome: Sendable {
            var drainOutcome: CountdownJournalDrainOutcome
            var conversationServerID: String?
            /// An answer (not a take-back) was taken: the person knows the buttons.
            var teaches = false
            var taughtHere = false
        }

        let txResult: TxOutcome? = try? await store.write { db -> TxOutcome in
            let meta = try CountdownActionStore.readMeta(accountTag: accountTag, in: db)
            switch entry.kind {
            case .cut(let cut):
                let decision = CountdownOrder.drainDecision(
                    head: entry,
                    readLc: meta.readLc,
                    isAccountSignedIn: true,
                    signedIn: isSignedIn,
                    fold: CountdownOrderFold(),
                    answerable: false,
                    cutLc: nil,
                    stopLc: nil,
                    hasOwnDeliveredRow: false
                )
                guard case .cut(let resolvedCut, let newCutLc) = decision else {
                    return TxOutcome(drainOutcome: .ownershipMismatch, conversationServerID: nil)
                }
                let provisionalAtMs: UInt64? = sampledNow == nil ? resolvedCut.provisionalWallMs : nil
                let expiresAtMs = CountdownActionStore.unreadAndCutExpiresAtMs(from: sampledNow ?? resolvedCut.provisionalWallMs)
                _ = try CountdownActionStore.applyCutToKnownCountdowns(
                    accountTag: accountTag,
                    cut: resolvedCut,
                    cutLc: newCutLc,
                    provisionalAtMs: provisionalAtMs,
                    expiresAtMs: expiresAtMs,
                    in: db
                )
                return TxOutcome(
                    drainOutcome: .drained(
                        affectedKey: resolvedCut.key,
                        answerAccepted: false,
                        markRowAnsweredNothing: false,
                        enqueuedOutbox: false
                    ),
                    conversationServerID: resolvedCut.conversationServerID
                )

            case .tap(let tap):
                // Before any mutation, so a replay after a crash between the SQLite commit and the
                // journal trim never overwrites `reaction.client_id`, `outbox`, or local state.
                if let existing = try CountdownActionStore.readStoredAction(
                    accountTag: accountTag,
                    lc: entry.lc,
                    in: db
                ) {
                    let markedNothing: Bool
                    if existing.action.sentState == .ignored && existing.action.fromRow {
                        markedNothing = ((try Int64.fetchOne(
                            db,
                            sql: "SELECT row_answered_nothing FROM countdown_local WHERE (account_tag = ? OR account_tag = '') AND key = ? ORDER BY CASE WHEN account_tag = ? THEN 0 ELSE 1 END LIMIT 1",
                            arguments: [accountTag, existing.action.key, accountTag]
                        )) ?? 0) != 0
                    } else {
                        markedNothing = false
                    }
                    return TxOutcome(
                        drainOutcome: .drained(
                            affectedKey: existing.action.key,
                            answerAccepted: existing.action.sentState != .ignored,
                            markRowAnsweredNothing: markedNothing,
                            enqueuedOutbox: false
                        ),
                        conversationServerID: nil
                    )
                }
                if meta.readLc <= entry.lc {
                    return TxOutcome(drainOutcome: .blockedWaitingForRead(entryLc: entry.lc), conversationServerID: nil)
                }
                let lookup = try Self.lookupCountdownForOrder(
                    key: tap.key,
                    ownAccount: ownAccount,
                    ownDevice: ownDevice,
                    accountTag: accountTag,
                    sampledNow: sampledNow,
                    in: db
                )
                let orderFold = lookup?.orderFold ?? CountdownOrderFold(held: false)
                let answerable = isSignedIn && (lookup?.answerable ?? false)
                let cutLc = try CountdownActionStore.readCut(accountTag: accountTag, key: tap.key, in: db)?.cutLc
                let stopLc = try Int64.fetchOne(
                    db,
                    sql: "SELECT stop_lc FROM countdown_local WHERE account_tag = ? AND key = ?",
                    arguments: [accountTag, tap.key]
                )
                let decision = CountdownOrder.drainDecision(
                    head: entry,
                    readLc: meta.readLc,
                    isAccountSignedIn: true,
                    signedIn: isSignedIn,
                    fold: orderFold,
                    answerable: answerable,
                    cutLc: cutLc,
                    stopLc: stopLc,
                    hasOwnDeliveredRow: hasOwnDeliveredRow,
                    actionClientID: actionClientID.uuidString
                )
                switch decision {
                case .empty:
                    return TxOutcome(drainOutcome: .ownershipMismatch, conversationServerID: nil)
                case .blockedWaitingForRead:
                    return TxOutcome(drainOutcome: .blockedWaitingForRead(entryLc: entry.lc), conversationServerID: nil)
                case .cut:
                    return TxOutcome(drainOutcome: .ownershipMismatch, conversationServerID: nil)
                case .tap(var action, let clearStop, let markRowAnsweredNothing):
                    var outboxPayload: CountdownActionOutboxPayload? = nil
                    var ordinaryReactionPayload: CountdownActionOutboxPayload? = nil
                    if !action.unread, action.sentState == .queued, let target = lookup {
                        outboxPayload = try Self.buildReactionOutboxPayload(
                            answer: action.value.countdownAnswer,
                            plainReaction: tap.plainReaction,
                            clientID: actionClientID,
                            target: target,
                            ownAccount: ownAccount,
                            nowMs: now,
                            in: db
                        )
                        // Nothing to send (the same reaction again): stored as ignored, never left
                        // queued with no outbox.
                        if outboxPayload == nil, tap.plainReaction != nil { action.sentState = .ignored }
                    } else if let plain = tap.plainReaction,
                              !action.unread,
                              action.sentState == .ignored,
                              isSignedIn,
                              !entry.lost,
                              let target = lookup,
                              target.orderFold.held,
                              target.canSendOrdinaryReaction,
                              target.orderFold.state == .cancelled || target.orderFold.state == .replaced
                    {
                        // A plain reaction on a cancelled or replaced countdown is `.ignored` as an
                        // answer and still goes as an ordinary chat reaction, unlinked from
                        // `countdown_action_lc`.
                        ordinaryReactionPayload = try Self.buildReactionOutboxPayload(
                            answer: nil,
                            plainReaction: plain,
                            clientID: actionClientID,
                            target: target,
                            ownAccount: ownAccount,
                            nowMs: now,
                            in: db
                        )
                    }
                    // The retention deadline uses the tap's own time, never the drain's;
                    // `momentServerMs` stays nil when unsampled and is never filled from it.
                    let tapTappedAtMs: UInt64
                    if let momentServerMs = tap.momentServerMs {
                        tapTappedAtMs = momentServerMs
                    } else if tap.tappedWallMs > 0 {
                        tapTappedAtMs = tap.tappedWallMs
                    } else {
                        tapTappedAtMs = sampledNow ?? now
                    }
                    let insertResult = try CountdownActionStore.drainInsert(
                        CountdownDrainInsertRequest(
                            accountTag: accountTag,
                            action: action,
                            clientID: actionClientID,
                            tappedAtMs: tapTappedAtMs,
                            heldEndServerMs: lookup?.heldEndServerMs,
                            outbox: outboxPayload,
                            clearStop: clearStop,
                            markRowAnsweredNothing: markRowAnsweredNothing,
                            unreadTarget: action.unread ? tap.unreadTarget : nil
                        ),
                        in: db
                    )
                    var enqueued = insertResult.enqueuedOutbox
                    // The answer and the account's having had the one-time moment commit together.
                    let answers = insertResult.inserted && action.sentState != .ignored && action.value.countdownAnswer != nil
                    // Never at the answer's cost: a taught write that fails is made again after the
                    // commit (`markTaught`).
                    let teaches = answers && !((try? Self.taughtTopics(in: db).contains(FixedChoices.messagesCountdownIntroTopic)) ?? false)
                    let taughtHere = teaches && (try? Self.keepSettings([.taught(FixedChoices.messagesCountdownIntroTopic)], in: db)) != nil
                    if let ordinaryReactionPayload, insertResult.inserted {
                        try Self.enqueue(
                            ordinaryReactionPayload.content,
                            kind: .reaction,
                            clientID: actionClientID,
                            conversationRow: ordinaryReactionPayload.conversationRow,
                            messageID: ordinaryReactionPayload.messageID,
                            nowMs: ordinaryReactionPayload.nowMs,
                            in: db
                        )
                        enqueued = true
                    }
                    return TxOutcome(
                        drainOutcome: .drained(
                            affectedKey: tap.key,
                            answerAccepted: action.sentState != .ignored,
                            markRowAnsweredNothing: markRowAnsweredNothing,
                            enqueuedOutbox: enqueued
                        ),
                        conversationServerID: lookup?.conversationServerID ?? tap.unreadTarget?.conversationServerID,
                        teaches: teaches,
                        taughtHere: taughtHere
                    )
                }
            }
        }

        guard let txResult else { return .ownershipMismatch }
        if case .drained(_, _, _, let enqueuedOutbox) = txResult.drainOutcome {
            if let convID = txResult.conversationServerID, !convID.isEmpty {
                emit(.messagesChanged(conversationID: convID))
            }
            if enqueuedOutbox {
                wakeOutbox()
            }
            // Never on the answer's time: the drain returns at once, and the record's sync, the
            // cards' redraw or a taught write the transaction could not make follow on their own
            // task, under this drain's session.
            if txResult.teaches, let sessionKey, scope?.key == sessionKey {
                let written = txResult.taughtHere
                _ = Self.$bound.withValue(sessionKey) {
                    Task {
                        if written {
                            _ = await self.syncSettings()
                            await self.noteTaughtCards()
                        } else {
                            await self.markTaught(FixedChoices.messagesCountdownIntroTopic)
                        }
                    }
                }
            }
        }
        return txResult.drainOutcome
    }

    /// Once the countdown is held, in ascending `lc` order. True when at least one promoted action
    /// was enqueued into `outbox`.
    @discardableResult
    nonisolated static func promoteUnreadCountdownInTransaction(
        key: String,
        accountTag: String,
        ownAccount: ID16,
        ownDevice: ID16? = nil,
        nowMs: UInt64,
        in db: Database
    ) throws -> Bool {
        guard !key.isEmpty, !accountTag.isEmpty else { return false }
        let hasUnread = try db.int(
            "SELECT 1 FROM countdown_action WHERE account_tag = ? AND key = ? AND unread = 1 LIMIT 1",
            [accountTag, key]
        ) != nil
        guard hasUnread else { return false }
        guard let target = try lookupCountdownForOrder(
            key: key,
            ownAccount: ownAccount,
            ownDevice: ownDevice,
            accountTag: accountTag,
            sampledNow: nil,
            in: db
        ) else { return false }
        let result = try CountdownActionStore.promoteUnreadActions(
            accountTag: accountTag,
            key: key,
            answerable: target.answerable,
            heldEndServerMs: target.heldEndServerMs,
            in: db
        ) { stored in
            try Self.buildReactionOutboxPayload(
                answer: stored.action.value.countdownAnswer,
                clientID: stored.clientID,
                target: target,
                ownAccount: ownAccount,
                nowMs: nowMs,
                in: db
            )
        }
        return !result.enqueuedLcs.isEmpty
    }

    /// Every `unread = 1` action whose countdown is now held, each key in one transaction in
    /// ascending `lc` order.
    @discardableResult
    func promotePendingUnreadCountdowns(for accountTag: String) async -> Bool {
        guard !accountTag.isEmpty else { return false }
        let signOutOpen = await countdownEffectsStore.isSignOutOpen(for: accountTag)
        guard !signOutOpen,
              let store,
              let own,
              currentSignedInCountdownAccountTag(ensureSecret: false) == accountTag
        else { return false }
        let unreadKeys = (try? await store.read { db in
            try CountdownActionStore.readPendingUnreadKeys(accountTag: accountTag, in: db)
        }) ?? []
        guard !unreadKeys.isEmpty else { return false }
        let ownAccount = own.account
        let ownDevice = own.device
        let now = nowMs
        var promotedAny = false
        var enqueuedAny = false
        var changedConversations = Set<String>()
        for key in unreadKeys {
            let outcome: (promoted: Bool, enqueued: Bool, conversationID: String?)? = try? await store.write { db in
                guard let target = try Self.lookupCountdownForOrder(
                    key: key,
                    ownAccount: ownAccount,
                    ownDevice: ownDevice,
                    accountTag: accountTag,
                    sampledNow: nil,
                    in: db
                ) else {
                    return (false, false, nil)
                }
                let result = try CountdownActionStore.promoteUnreadActions(
                    accountTag: accountTag,
                    key: key,
                    answerable: target.answerable,
                    heldEndServerMs: target.heldEndServerMs,
                    in: db
                ) { stored in
                    try Self.buildReactionOutboxPayload(
                        answer: stored.action.value.countdownAnswer,
                        clientID: stored.clientID,
                        target: target,
                        ownAccount: ownAccount,
                        nowMs: now,
                        in: db
                    )
                }
                return (!result.promotedLcs.isEmpty, !result.enqueuedLcs.isEmpty, target.conversationServerID)
            }
            if let outcome, outcome.promoted {
                promotedAny = true
                if outcome.enqueued { enqueuedAny = true }
                if let convID = outcome.conversationID { changedConversations.insert(convID) }
            }
        }
        for convID in changedConversations.sorted() {
            emit(.messagesChanged(conversationID: convID))
        }
        if enqueuedAny {
            wakeOutbox()
        }
        return promotedAny
    }

    private struct CountdownOrderLookup: Sendable {
        var messageRowID: Int64
        var conversationRowID: Int64
        var conversationServerID: String
        var targetSender: ID16
        var targetClientID: ID16
        var orderFold: CountdownOrderFold
        var heldEndServerMs: UInt64
        var answerable: Bool
        var canSendOrdinaryReaction: Bool = false
    }

    private nonisolated static func lookupCountdownForOrder(
        key: String,
        ownAccount: ID16,
        ownDevice: ID16?,
        accountTag: String,
        sampledNow: UInt64?,
        in db: Database
    ) throws -> CountdownOrderLookup? {
        let me = ownAccount.uuidString
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT d.message_id, d.conversation_id, d.sender_account, d.client_id, d.duration_s, d.void,
                  m.state AS message_state, m.server_at, m.sent_at,
                  c.server_id, c.kind, c.state AS conv_state,
                  EXISTS (
                    SELECT 1 FROM member mb JOIN contact s ON s.id = mb.contact_id
                    WHERE mb.conversation_id = c.id AND s.account_id = ? AND mb.left_version IS NULL
                  ) AS is_current_member,
                  EXISTS (SELECT 1 FROM block b WHERE b.account_id = d.sender_account) AS sender_blocked
                FROM countdown d
                JOIN message m ON m.id = d.message_id
                JOIN conversation c ON c.id = d.conversation_id
                """,
            arguments: [me]
        )
        for r in rows {
            guard let convServerID = ID16(uuidString: r["server_id"] as String),
                  let sender = ID16(uuidString: r["sender_account"] as String),
                  let client = ID16(blob: r["client_id"] as Data)
            else { continue }
            guard CountdownBody.key(conversation: convServerID, sender: sender, clientID: client) == key else { continue }
            let messageRowID: Int64 = r["message_id"]
            let convRowID: Int64 = r["conversation_id"]
            let isVoid = (r["void"] as Int64) == 1
            let isGroup = (r["kind"] as Int64) == 1
            let convState = StoredConversationState(rawValue: r["conv_state"]) ?? .active
            let isMember = convState == .active && (!isGroup || (r["is_current_member"] as Int64) == 1)
            let isDeleted = convState == .deleted
            let unsent = (r["message_state"] as Int64) == StoredMessageState.unsent.rawValue
            let senderBlocked = (r["sender_blocked"] as Int64) == 1
            let isMine = sender == ownAccount
            let durationS = UInt64(max(0, r["duration_s"] as Int64))
            let baseAt = UInt64(max(0, (r["server_at"] as Int64?) ?? (r["sent_at"] as Int64)))
            let fallbackEnd = baseAt + durationS * 1_000

            if isVoid {
                return CountdownOrderLookup(
                    messageRowID: messageRowID,
                    conversationRowID: convRowID,
                    conversationServerID: convServerID.uuidString,
                    targetSender: sender,
                    targetClientID: client,
                    orderFold: CountdownOrderFold(held: true, state: unsent ? .unsent : .running, endServerMs: fallbackEnd),
                    heldEndServerMs: fallbackEnd,
                    answerable: false
                )
            }
            let read = try Self.readCountdowns(
                [messageRowID],
                conversationRow: convRowID,
                me: me,
                ownDevice: ownDevice,
                accountTag: accountTag,
                journalEntries: [],
                serverNowMs: sampledNow,
                in: db
            )[messageRowID]
            guard let read, let state = read.state else {
                return CountdownOrderLookup(
                    messageRowID: messageRowID,
                    conversationRowID: convRowID,
                    conversationServerID: convServerID.uuidString,
                    targetSender: sender,
                    targetClientID: client,
                    orderFold: CountdownOrderFold(held: true, state: unsent ? .unsent : .running, endServerMs: fallbackEnd),
                    heldEndServerMs: fallbackEnd,
                    answerable: false
                )
            }
            let orderFold = read.orderFold ?? CountdownOrderFold(held: true, timeline: state, actions: read.actions)
            let answerable = !isMine
                && !unsent
                && isMember
                && !isDeleted
                && !senderBlocked
                && state.terminal == nil
            return CountdownOrderLookup(
                messageRowID: messageRowID,
                conversationRowID: convRowID,
                conversationServerID: convServerID.uuidString,
                targetSender: sender,
                targetClientID: client,
                orderFold: orderFold,
                heldEndServerMs: state.end,
                answerable: answerable,
                canSendOrdinaryReaction: !unsent && isMember && !isDeleted && !senderBlocked
            )
        }
        return nil
    }

    private nonisolated static func buildReactionOutboxPayload(
        answer: CountdownAnswer?,
        plainReaction: CountdownPlainReactionPayload? = nil,
        clientID: ID16,
        target: CountdownOrderLookup,
        ownAccount: ID16,
        nowMs: UInt64,
        in db: Database
    ) throws -> CountdownActionOutboxPayload? {
        let reactor = try db.contactID(ownAccount, nowMs: nowMs)
        let existing = try Row.fetchOne(
            db,
            sql: "SELECT emoji, seq FROM reaction WHERE message_id = ? AND reactor_id = ?",
            arguments: [target.messageRowID, reactor]
        )
        let current: String? = existing?["emoji"]
        if let plain = plainReaction {
            let one: String? = plain.remove ? nil : plain.emoji
            guard current != one else { return nil }
            guard let wire = one ?? current else { return nil }
            try Self.keepLegacyAnswer(messageRow: target.messageRowID, reactor: reactor, in: db)
            try db.execute(
                sql: "INSERT OR REPLACE INTO reaction (message_id, reactor_id, emoji, client_id, seq, sent_at, answer) VALUES (?, ?, ?, ?, ?, ?, NULL)",
                arguments: [
                    target.messageRowID, reactor, one, clientID.bytes, (existing?["seq"] as Int64?) ?? 0, Int64(nowMs),
                ]
            )
            let content = OutboxContent(
                body: BodyEncoder.reaction(
                    target: target.targetClientID,
                    targetAuthor: target.targetSender,
                    emoji: wire,
                    remove: one == nil
                ),
                envelopeClass: EnvelopeClass.message.rawValue,
                audience: .everyone,
                quietAccount: target.targetSender == ownAccount || one == nil ? nil : target.targetSender.uuidString
            )
            return CountdownActionOutboxPayload(
                content: content,
                conversationRow: target.conversationRowID,
                messageID: target.messageRowID,
                nowMs: nowMs
            )
        }
        let emoji = answer?.emoji
        guard let wire = emoji ?? current else { return nil }
        try Self.keepLegacyAnswer(messageRow: target.messageRowID, reactor: reactor, in: db)
        try db.execute(
            sql: "INSERT OR REPLACE INTO reaction (message_id, reactor_id, emoji, client_id, seq, sent_at, answer) VALUES (?, ?, ?, ?, ?, ?, ?)",
            arguments: [
                target.messageRowID, reactor, emoji, clientID.bytes, (existing?["seq"] as Int64?) ?? 0, Int64(nowMs), answer?.rawValue,
            ]
        )
        let content = OutboxContent(
            body: BodyEncoder.reaction(
                target: target.targetClientID,
                targetAuthor: target.targetSender,
                emoji: wire,
                remove: emoji == nil,
                answer: answer
            ),
            envelopeClass: EnvelopeClass.message.rawValue,
            audience: .everyone,
            quietAccount: emoji == nil ? nil : target.targetSender.uuidString
        )
        return CountdownActionOutboxPayload(
            content: content,
            conversationRow: target.conversationRowID,
            messageID: target.messageRowID,
            nowMs: nowMs
        )
    }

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

    /// Retention, at sampled server time. Accounts with no countdown work touch nothing; the outbox
    /// wakes when pruning removes an expired unread dispatch barrier.
    @discardableResult
    func runCountdownRetentionMaintenance(
        for accountTag: String? = nil,
        sampledNowMs: UInt64? = nil
    ) async -> CountdownRetentionResult {
        guard countdownWorkLive, let store else { return CountdownRetentionResult() }
        let tag = accountTag ?? currentSignedInCountdownAccountTag(ensureSecret: false)
        guard let tag, !tag.isEmpty else { return CountdownRetentionResult() }
        guard let sampledNow = sampledNowMs ?? sampledServerNowMs else { return CountdownRetentionResult() }
        let hasDue = (try? await store.read { db in
            try CountdownActionStore.hasDueRetentionWork(accountTag: tag, nowMs: sampledNow, in: db)
        }) ?? false
        guard hasDue else { return CountdownRetentionResult() }
        let result = (try? await store.write { db -> CountdownRetentionResult in
            let refreshed = try CountdownActionStore.refreshProvisionalCuts(
                accountTag: tag,
                sampledNowMs: sampledNow,
                in: db
            )
            var pruned = try CountdownActionStore.pruneExpired(
                accountTag: tag,
                nowMs: sampledNow,
                in: db
            )
            pruned.refreshedProvisionalCuts = refreshed
            return pruned
        }) ?? CountdownRetentionResult()
        if result.prunedUnreadActions > 0, active, outboxWake != nil {
            wakeOutbox()
        }
        return result
    }

    // MARK: Idle Gate (`countdownWorkLive`)

    /// One cheap indexed check: any countdown row, event, non-terminal action, local or card state,
    /// or unrepaired leave cut.
    nonisolated static func hasStoredCountdownWork(accountTag: String?, in db: Database) throws -> Bool {
        if try db.int("SELECT 1 FROM countdown LIMIT 1") != nil { return true }
        if try db.int("SELECT 1 FROM countdown_event LIMIT 1") != nil { return true }
        if let accountTag, !accountTag.isEmpty {
            if try db.int(
                "SELECT 1 FROM countdown_action WHERE account_tag = ? OR account_tag = '' LIMIT 1",
                [accountTag]
            ) != nil { return true }
            if try db.int(
                "SELECT 1 FROM countdown_cut WHERE account_tag = ? OR account_tag = '' LIMIT 1",
                [accountTag]
            ) != nil { return true }
            if try db.int(
                "SELECT 1 FROM countdown_local WHERE account_tag = ? OR account_tag = '' LIMIT 1",
                [accountTag]
            ) != nil { return true }
            if try db.int(
                "SELECT 1 FROM countdown_card_local WHERE account_tag = ? OR account_tag = '' LIMIT 1",
                [accountTag]
            ) != nil { return true }
            if try db.int(
                "SELECT 1 FROM countdown_chat_cut WHERE account_tag = ? AND leaves_seen > leaves_cut LIMIT 1",
                [accountTag]
            ) != nil { return true }
        } else {
            if try db.int("SELECT 1 FROM countdown_action LIMIT 1") != nil { return true }
            if try db.int("SELECT 1 FROM countdown_cut LIMIT 1") != nil { return true }
            if try db.int("SELECT 1 FROM countdown_local LIMIT 1") != nil { return true }
            if try db.int("SELECT 1 FROM countdown_card_local LIMIT 1") != nil { return true }
            if try db.int("SELECT 1 FROM countdown_chat_cut WHERE leaves_seen > leaves_cut LIMIT 1") != nil { return true }
        }
        return false
    }

    /// From one cheap, indexed SQLite read off the main thread plus lightweight metadata checks. It
    /// must never say false while live countdown work exists for this account:
    /// - Messages, folds and events have rows in `countdown` and `countdown_event`; a tap not yet
    ///   settled, on an unheld countdown too, has a non-terminal row in `countdown_action`.
    /// - Reminder, card and stop state is in `countdown_local` or `countdown_card_local`; an
    ///   unrepaired group-leave cut has `leaves_seen > leaves_cut` in `countdown_chat_cut`.
    /// - Tombstones and open sign-out intents live in `countdownEffectsStore`.
    /// - A tap or cut from an extension writes `journal.json`: absent on disk (`stat(2)` only), no
    ///   bucket exists; a read error counts as true.
    /// - System artifacts without rows (pushed cards, reminders, App Group records) are checked by
    ///   `CountdownEffectsRunner`, which sets the flag. So does every arrival, send, change and
    ///   tap, before it schedules a pass.
    ///
    /// The same read says whether the first history read is still owed: every way a store opens comes
    /// through here before the account shows as ready, and the list asks from then on.
    func refreshCountdownWorkLive(in targetStore: MessagesStore, account: ID16, accountTag: String? = nil) async {
        let resolvedTag: String?
        if let accountTag, !accountTag.isEmpty {
            resolvedTag = accountTag
        } else {
            resolvedTag = CountdownAccountTag.make(account: account, readingFrom: config.secrets)
        }
        let tag = (resolvedTag?.isEmpty == false) ? resolvedTag : nil

        let stored = try? await targetStore.read { db in
            (hasWork: try? Self.hasStoredCountdownWork(accountTag: tag, in: db), owesHistory: (try? FirstHistoryRead.isOwed(in: db)) ?? false)
        }
        // Unknown counts as read: a phone that is not new never says that it loads.
        scope?.historyRetry.first = FirstHistoryRead(isOwed: stored?.owesHistory ?? false)
        let dbHasWork = stored?.hasWork ?? true
        if dbHasWork {
            countdownWorkLive = true
            return
        }

        let openSignOutTag = await countdownEffectsStore.openSignOutAccountTag()
        if openSignOutTag != nil {
            countdownWorkLive = true
            return
        }
        if let tag {
            let hasEffectsEntry = await countdownEffectsStore.hasEntry(for: tag)
            if hasEffectsEntry {
                countdownWorkLive = true
                return
            }
        }

        if let journal = countdownIntakeJournal, journal.hasJournalFileOnDisk {
            if let tag {
                let hasBucketOpt = try? await journal.hasAccountBucket(for: tag)
                let hasBucket = hasBucketOpt ?? true
                if hasBucket {
                    countdownWorkLive = true
                    return
                }
            } else {
                countdownWorkLive = true
                return
            }
        }

        countdownWorkLive = false
    }

    func markCountdownWorkLive(schedulePass: Bool = false) {
        countdownWorkLive = true
        if schedulePass {
            notifyCountdownSchedulePass()
        }
    }

    #if DEBUG
    /// Test seam: countdown state seeded without the engine's own paths.
    func setCountdownWorkLiveForTesting(_ live: Bool) {
        countdownWorkLive = live
    }
    #endif

    // MARK: Effects runner triggers

    private var hasPendingCountdownSignOut: Bool {
        countdownSignOutsInFlight > 0 || pendingCountdownEffects.contains(where: \.isSignOut)
    }

    private func ensureCountdownSignOutTask() {
        guard countdownSignOutContinuation == nil else { return }
        countdownSignOutTaskGeneration &+= 1
        let generation = countdownSignOutTaskGeneration
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        countdownSignOutContinuation = continuation
        lastCountdownSignOutTask = MessagesEngine.$bound.withValue(nil) {
            Task { [weak self] in
                for await _ in stream { break }
                await self?.clearCountdownSignOutTask(generation: generation)
            }
        }
    }

    private func clearCountdownSignOutTask(generation: UInt64) {
        guard countdownSignOutTaskGeneration == generation, countdownSignOutContinuation == nil else { return }
        lastCountdownSignOutTask = nil
    }

    nonisolated func beginCountdownEffectsAttach() {
        countdownAttachesInProgress.increment()
    }

    private var isCountdownAttachInProgress: Bool {
        countdownAttachesInProgress.isNonZero
    }

    private func resumeCountdownSignOutCallersIfSettledOrDetached() {
        guard !hasPendingCountdownSignOut || (countdownEffectsRunner == nil && !isCountdownAttachInProgress) else { return }
        let waiters = countdownSignOutCallers
        countdownSignOutCallers.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Waits only while a runner is attached or being attached. Otherwise the durable sign-out
    /// intent, written before the destructive steps, drives cleanup at the next attach or launch.
    func waitForCountdownSignOut() async {
        guard hasPendingCountdownSignOut, countdownEffectsRunner != nil || isCountdownAttachInProgress else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if !hasPendingCountdownSignOut || (countdownEffectsRunner == nil && !isCountdownAttachInProgress) {
                continuation.resume()
                return
            }
            countdownSignOutCallers.append(continuation)
        }
    }

    private func finishCountdownSignOutIfSettled() {
        guard !hasPendingCountdownSignOut else { return }
        let continuation = countdownSignOutContinuation
        countdownSignOutContinuation = nil
        continuation?.finish()
        resumeCountdownSignOutCallersIfSettledOrDetached()
    }

    /// Installs or detaches the runner. An undelivered event stays at the front of
    /// `pendingCountdownEffects` until it is handed over, so detaching or replacing a runner
    /// mid-replay loses nothing: the next runner gets them in order, then `schedulePass()` (or
    /// `handleFullReconcile()` when `needsFullReconcile` is set, which clears only once that
    /// completes), with live triggers behind them. Never clears `lastCountdownSignOutTask` while a
    /// sign-out is pending or in flight. The first attach picks up a durable sign-out intent on
    /// disk, also when the buffer is empty.
    func attachCountdownEffects(_ runner: CountdownEffectsRunner?, fromServiceHop: Bool = false) async {
        defer {
            if fromServiceHop {
                countdownAttachesInProgress.decrement()
            }
            resumeCountdownSignOutCallersIfSettledOrDetached()
        }
        if let runner, countdownEffectsRunner === runner {
            let generation = countdownAttachGeneration
            if hasPendingCountdownSignOut {
                ensureCountdownSignOutTask()
            }
            let openSignOutTag = await countdownEffectsStore.openSignOutAccountTag()
            let hasDurableSignOut = openSignOutTag != nil
            guard countdownAttachGeneration == generation, countdownEffectsRunner === runner else { return }
            if countdownDeliveryTask == nil, !pendingCountdownEffects.isEmpty || needsFullReconcile || hasDurableSignOut {
                startCountdownDeliveryTask(
                    runner: runner,
                    generation: generation,
                    trailingSchedulePass: true,
                    waitForTrailingIdle: hasDurableSignOut
                )
            } else if hasDurableSignOut {
                await runner.schedulePass()
            }
            return
        }
        countdownAttachGeneration &+= 1
        let generation = countdownAttachGeneration
        countdownEffectsRunner = runner
        countdownDeliveryTask = nil
        guard let runner else { return }
        if hasPendingCountdownSignOut {
            ensureCountdownSignOutTask()
        }
        let openSignOutTag = await countdownEffectsStore.openSignOutAccountTag()
        let hasDurableSignOut = openSignOutTag != nil
        guard countdownAttachGeneration == generation, countdownEffectsRunner === runner else { return }
        guard !pendingCountdownEffects.isEmpty || needsFullReconcile || hasDurableSignOut else { return }
        if countdownDeliveryTask == nil {
            startCountdownDeliveryTask(
                runner: runner,
                generation: generation,
                trailingSchedulePass: true,
                waitForTrailingIdle: hasDurableSignOut
            )
        } else if hasDurableSignOut {
            await runner.schedulePass()
        }
    }

    #if DEBUG
    func setCountdownEffectsBufferLimit(_ limit: Int) {
        countdownEffectsBufferLimit = max(1, limit)
    }
    #endif

    private nonisolated static func normalizedSignOutTag(_ tag: String?) -> String {
        if let tag, !tag.isEmpty { return tag }
        return CountdownAccountEffectsStore.anyAccountSignOutTag
    }

    private nonisolated static func deduplicatedKeys(_ keys: [String]?) -> [String]? {
        guard let keys else { return nil }
        var out: [String] = []
        out.reserveCapacity(keys.count)
        var seen = Set<String>()
        for key in keys where seen.insert(key).inserted {
            out.append(key)
        }
        return out
    }

    private nonisolated static func sameOptionalKeySet(_ lhs: [String]?, _ rhs: [String]?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (let left?, let right?):
            return Set(left) == Set(right)
        default:
            return false
        }
    }

    private nonisolated static func blocksChatOpenMerge(_ event: PendingCountdownEffect) -> Bool {
        event.isStopEvent
    }

    private nonisolated static func blocksPlainReactionMerge(_ event: PendingCountdownEffect, for key: String) -> Bool {
        switch event {
        case .signOut, .removeDeliveredCountdownNotifications:
            return true
        case .hide(let hiddenKey):
            return hiddenKey == key
        case .leave(let keys), .block(let keys), .deleteConversation(let keys):
            guard let keys else { return true }
            return keys.contains(key)
        case .drained, .schedulePass, .chatOpen, .plainReaction:
            return false
        }
    }

    private nonisolated static func trimOverflowNonSignOutEvents(
        in buffer: inout [PendingCountdownEffect],
        cap: Int
    ) {
        var nonSignOutCount = buffer.reduce(0) { $0 + ($1.isAccountLifecycleCleanup ? 0 : 1) }
        guard nonSignOutCount > cap else { return }
        var index = 0
        while nonSignOutCount > cap, index < buffer.count {
            if !buffer[index].isAccountLifecycleCleanup {
                buffer.remove(at: index)
                nonSignOutCount -= 1
            } else {
                index += 1
            }
        }
    }

    private nonisolated static func appendInOverflowMode(
        _ event: PendingCountdownEffect,
        to buffer: inout [PendingCountdownEffect],
        cap: Int
    ) {
        switch event {
        case .signOut(let accountTag):
            // In overflow only: the latest `.signOut` per account tag (`"*"` counts as one
            // account), in its order among the kept events, never merged back into an earlier
            // position.
            let normalized = normalizedSignOutTag(accountTag)
            if let existingIndex = buffer.lastIndex(where: {
                if case .signOut(let existing) = $0 {
                    return normalizedSignOutTag(existing) == normalized
                }
                return false
            }) {
                if existingIndex == buffer.count - 1 {
                    return
                }
                buffer.remove(at: existingIndex)
            }
            buffer.append(event)
        case .removeDeliveredCountdownNotifications(let accountTag):
            if let existingIndex = buffer.lastIndex(where: {
                if case .removeDeliveredCountdownNotifications(let existing) = $0 {
                    return existing == accountTag
                }
                return false
            }) {
                if existingIndex == buffer.count - 1 {
                    return
                }
                buffer.remove(at: existingIndex)
            }
            buffer.append(event)
        case .chatOpen(let conversationID):
            // The latest `.chatOpen` per conversation since the last `.signOut`, in order;
            // non-sign-out events are capped at `cap`.
            let segmentStart = buffer.lastIndex(where: \.isSignOut).map { $0 + 1 } ?? 0
            if let existingIndex = buffer[segmentStart...].firstIndex(where: {
                if case .chatOpen(let existing) = $0 { return existing == conversationID }
                return false
            }) {
                buffer.remove(at: existingIndex)
            }
            buffer.append(event)
            trimOverflowNonSignOutEvents(in: &buffer, cap: cap)
        case .plainReaction(let key):
            // The latest `.plainReaction` per key since the last `.signOut`, in order; non-sign-out
            // events are capped at `cap`.
            let segmentStart = buffer.lastIndex(where: \.isSignOut).map { $0 + 1 } ?? 0
            if let existingIndex = buffer[segmentStart...].firstIndex(where: {
                if case .plainReaction(let existing) = $0 { return existing == key }
                return false
            }) {
                buffer.remove(at: existingIndex)
            }
            buffer.append(event)
            trimOverflowNonSignOutEvents(in: &buffer, cap: cap)
        case .leave, .block, .deleteConversation, .hide, .drained, .schedulePass:
            // The trailing full reconcile re-derives every stop and pass trigger from durable
            // state.
            return
        }
    }

    private nonisolated static func compactForOverflow(
        _ events: [PendingCountdownEffect],
        cap: Int
    ) -> [PendingCountdownEffect] {
        var compacted: [PendingCountdownEffect] = []
        compacted.reserveCapacity(min(events.count, cap + 4))
        for item in events {
            appendInOverflowMode(item, to: &compacted, cap: cap)
        }
        return compacted
    }

    /// Appends `event` under a hard cap, losing nothing.
    ///
    /// Before overflow, stop events merge only with an identical neighbour, so every stop applies
    /// in order; `.chatOpen` and `.plainReaction` merge with their latest twin only when no stop
    /// event (for that key) came between; `.drained` and `.schedulePass` merge only when adjacent.
    ///
    /// Past `limit`, `needsFullReconcile` is set, and only the latest `.signOut` per account tag
    /// and up to `limit` `.chatOpen` / `.plainReaction` events stay, in order.
    /// `handleFullReconcile()` re-derives the rest from durable state.
    nonisolated static func appendBufferedCountdownEffect(
        _ event: PendingCountdownEffect,
        to buffer: inout [PendingCountdownEffect],
        needsFullReconcile: inout Bool,
        limit: Int = CountdownChoices.maxBufferedEffectsBeforeAttach
    ) {
        let cap = max(1, limit)
        if needsFullReconcile {
            appendInOverflowMode(event, to: &buffer, cap: cap)
            return
        }
        switch event {
        case .chatOpen(let conversationID):
            if let lastIndex = buffer.lastIndex(where: {
                if case .chatOpen(let existing) = $0 { return existing == conversationID }
                return false
            }) {
                let blocked = buffer.dropFirst(lastIndex + 1).contains(where: blocksChatOpenMerge)
                if !blocked { return }
            }
            buffer.append(event)
        case .plainReaction(let key):
            if let lastIndex = buffer.lastIndex(where: {
                if case .plainReaction(let existing) = $0 { return existing == key }
                return false
            }) {
                let blocked = buffer.dropFirst(lastIndex + 1).contains { blocksPlainReactionMerge($0, for: key) }
                if !blocked { return }
            }
            buffer.append(event)
        case .hide(let key):
            if case .hide(let existing) = buffer.last, existing == key { return }
            buffer.append(event)
        case .signOut(let accountTag):
            let normalized = normalizedSignOutTag(accountTag)
            if case .signOut(let existing) = buffer.last, normalizedSignOutTag(existing) == normalized { return }
            buffer.append(event)
        case .removeDeliveredCountdownNotifications(let accountTag):
            if case .removeDeliveredCountdownNotifications(let existing) = buffer.last, existing == accountTag { return }
            buffer.append(event)
        case .leave(let keys):
            if case .leave(let existing) = buffer.last, sameOptionalKeySet(existing, keys) { return }
            buffer.append(.leave(keys: deduplicatedKeys(keys)))
        case .block(let keys):
            if case .block(let existing) = buffer.last, sameOptionalKeySet(existing, keys) { return }
            buffer.append(.block(keys: deduplicatedKeys(keys)))
        case .deleteConversation(let keys):
            if case .deleteConversation(let existing) = buffer.last, sameOptionalKeySet(existing, keys) { return }
            buffer.append(.deleteConversation(keys: deduplicatedKeys(keys)))
        case .drained(let keys):
            if case .drained(let existing) = buffer.last, sameOptionalKeySet(existing, keys) { return }
            buffer.append(.drained(keys: deduplicatedKeys(keys)))
        case .schedulePass:
            if case .schedulePass = buffer.last { return }
            buffer.append(event)
        }

        guard buffer.count > cap else { return }
        needsFullReconcile = true
        buffer = compactForOverflow(buffer, cap: cap)
    }

    private func enqueueCountdownEffect(_ event: PendingCountdownEffect) {
        if !countdownWorkLive, !event.isStopEvent {
            return
        }
        let wasNeedingFullReconcile = needsFullReconcile
        #if DEBUG
        let bufferLimit = countdownEffectsBufferLimit
        #else
        let bufferLimit = CountdownChoices.maxBufferedEffectsBeforeAttach
        #endif
        Self.appendBufferedCountdownEffect(
            event,
            to: &pendingCountdownEffects,
            needsFullReconcile: &needsFullReconcile,
            limit: bufferLimit
        )
        if needsFullReconcile, !wasNeedingFullReconcile || !event.isRetainedOnOverflow {
            countdownReconcileEpoch &+= 1
        }
        guard let runner = countdownEffectsRunner else {
            return
        }
        if event.isSignOut {
            ensureCountdownSignOutTask()
        }
        if countdownDeliveryTask != nil {
            return
        }
        startCountdownDeliveryTask(
            runner: runner,
            generation: countdownAttachGeneration,
            trailingSchedulePass: false
        )
    }

    private func startCountdownDeliveryTask(
        runner: CountdownEffectsRunner,
        generation: UInt64,
        trailingSchedulePass: Bool,
        waitForTrailingIdle: Bool = false
    ) {
        if hasPendingCountdownSignOut {
            ensureCountdownSignOutTask()
        }
        let task = MessagesEngine.$bound.withValue(nil) {
            Task {
                await self.runCountdownDeliveryLoop(
                    runner: runner,
                    generation: generation,
                    trailingSchedulePass: trailingSchedulePass,
                    waitForTrailingIdle: waitForTrailingIdle
                )
            }
        }
        countdownDeliveryTask = task
    }

    private func runCountdownDeliveryLoop(
        runner: CountdownEffectsRunner,
        generation: UInt64,
        trailingSchedulePass: Bool,
        waitForTrailingIdle: Bool
    ) async {
        var needsTrailingPass = trailingSchedulePass
        var sawSignOut = waitForTrailingIdle
        while true {
            guard countdownAttachGeneration == generation, countdownEffectsRunner === runner else { return }
            if !pendingCountdownEffects.isEmpty {
                let event = pendingCountdownEffects.removeFirst()
                if event.isSignOut {
                    sawSignOut = true
                    countdownSignOutsInFlight += 1
                }
                await Self.deliverCountdownEffect(event, to: runner)
                if event.isSignOut {
                    countdownSignOutsInFlight -= 1
                    finishCountdownSignOutIfSettled()
                }
                continue
            }
            if needsFullReconcile {
                let epoch = countdownReconcileEpoch
                let reconciled = await runner.handleFullReconcile()
                guard countdownAttachGeneration == generation, countdownEffectsRunner === runner else { return }
                if reconciled {
                    needsTrailingPass = false
                    sawSignOut = false
                    if countdownReconcileEpoch == epoch {
                        needsFullReconcile = false
                        if !pendingCountdownEffects.isEmpty {
                            continue
                        }
                    } else {
                        continue
                    }
                } else {
                    if !pendingCountdownEffects.isEmpty {
                        continue
                    }
                    countdownDeliveryTask = nil
                    return
                }
            }
            if needsTrailingPass {
                needsTrailingPass = false
                await runner.schedulePass()
                if sawSignOut {
                    sawSignOut = false
                    await runner.waitUntilIdle()
                }
                guard countdownAttachGeneration == generation, countdownEffectsRunner === runner else { return }
                if !pendingCountdownEffects.isEmpty || needsFullReconcile {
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
        case .removeDeliveredCountdownNotifications(let accountTag):
            await runner.handleRemoveDeliveredCountdownNotifications(forAccountTag: accountTag)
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

    func notifyCountdownRemoveDeliveredNotifications(accountTag: String) {
        guard !accountTag.isEmpty, !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) else { return }
        enqueueCountdownEffect(.removeDeliveredCountdownNotifications(accountTag: accountTag))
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

    /// The handles a Nudge would mention: from zero until settle, current members who answered Late
    /// or nothing.
    func countdownNudgeHandles(key: String, conversationID: String) async -> [String] {
        guard let store, let own, let conversation = ID16(uuidString: conversationID) else { return [] }
        let me = own.account.uuidString
        let now = serverNowMs
        let sampledNow = sampledServerNowMs
        return (try? await store.read { db -> [String] in
            guard let row = try db.conversationRowID(conversation) else { return [] }
            let ids = try Int64.fetchAll(db, sql: "SELECT message_id FROM countdown WHERE conversation_id = ? AND void = 0", arguments: [row])
            guard let read = try Self.readCountdowns(ids, conversationRow: row, me: me, in: db).values.first(where: { $0.key == key }) else { return [] }
            let (people, members) = try Self.countdownPeople(conversationRow: row, me: me, in: db)
            return Self.countdownItem(read, me: me, now: now, sampledNow: sampledNow, wall: { $0 }, people: people, members: members)?.nudgeHandles ?? []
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
            if (r["blocked"] as Int64) == 1 { continue }
            people[account] = .init(accountID: account, handle: r["handle"], name: r["display_name"], isMe: account == me)
            if (r["current"] as Int64?) == 1, (r["state"] as Int64) != 2, (r["state"] as Int64) != 3 { members.insert(account) }
        }
        return (people, members)
    }

    /// A local `sent_at` (ms) moved onto server time by the current offset, for provisional
    /// countdowns.
    nonisolated static func estimatedServerMs(_ sentAt: UInt64, serverNowMs: UInt64?, wallNowMs: UInt64?) -> UInt64 {
        guard let serverNowMs, let wallNowMs else { return sentAt }
        if wallNowMs >= sentAt {
            let age = wallNowMs - sentAt
            return serverNowMs > age ? serverNowMs - age : 0
        } else {
            let ahead = sentAt - wallNowMs
            let (sum, overflow) = serverNowMs.addingReportingOverflow(ahead)
            return overflow ? UInt64.max : sum
        }
    }

    /// Wall-clock end of the countdown running in the chat by server time, this device's own
    /// unacked one included.
    func runningCountdownEnd(conversationID: String) async -> Date? {
        await runningCountdown(conversationID: conversationID)?.end
    }

    /// By server time, this device's own unacked countdown included.
    func runningCountdown(conversationID: String) async -> RunningCountdown? {
        guard let store, let own, let conversation = ID16(uuidString: conversationID) else { return nil }
        let serverNow = serverNowMs
        let wallNow = nowMs
        return (try? await store.read { db -> RunningCountdown? in
            guard let row = try db.conversationRowID(conversation) else { return nil }
            // Whether a countdown may start is the server's question, so the end goes to the wall
            // clock by the exact offset: the bubbles' 2 s display tolerance would let a phone a
            // second ahead offer Countdown while the server still holds one running.
            return try Self.runningCountdown(
                conversationRow: row, me: own.account, serverNowMs: serverNow, wallNowMs: wallNow, exactClock: true, in: db
            )
        }).flatMap { $0 }
    }

    /// The countdown running in a chat now (the latest end if old data holds more), on this phone's
    /// clock. The same rule and fold as the bubbles (`readCountdowns`), so the list, the composer
    /// and the chat always agree. An own send not yet accepted counts from its estimated server
    /// time.
    nonisolated static func runningCountdown(
        conversationRow row: Int64, me: ID16, serverNowMs serverNow: UInt64, wallNowMs wallNow: UInt64, exactClock: Bool = false,
        in db: Database
    ) throws -> RunningCountdown? {
        let ids = try Int64.fetchAll(
            db,
            sql: "SELECT message_id FROM countdown WHERE conversation_id = ? AND void = 0",
            arguments: [row]
        )
        guard !ids.isEmpty else { return nil }
        let reads = try readCountdowns(ids, conversationRow: row, me: me.uuidString, serverNowMs: serverNow, wallNowMs: wallNow, in: db)
        var best: (start: UInt64, end: UInt64, client: ID16, sender: ID16)?
        for read in reads.values {
            var span: (start: UInt64, end: UInt64)?
            if let state = read.state, let origin = read.origin {
                if state.isRunning(now: serverNow) { span = (origin.at, state.end) }
            } else if read.state == nil, read.sender == me, !read.unsent, !read.failed, !read.provisionalReplaced {
                // On its way: the composer's question goes by the server's clock; the row shows
                // exactly what its bubble shows.
                let at = exactClock ? estimatedServerMs(read.sentAtMs, serverNowMs: serverNow, wallNowMs: wallNow) : read.sentAtMs
                let end = at + read.durationS * 1000
                if serverNow < end { span = (at, end) }
            }
            if let span, best.map({ span.end > $0.end }) ?? true { best = (span.start, span.end, read.client, read.sender) }
        }
        guard let best else { return nil }
        // `Date` headers have whole-second resolution: for display, shift to the wall clock only
        // when the clocks differ by more than 2 s, as the bubbles do. `exactClock` always shifts.
        let skew = serverNow >= wallNow ? serverNow - wallNow : wallNow - serverNow
        let shift = exactClock || skew > CountdownChoices.dueWindowMs
        func wall(_ serverMs: UInt64) -> Date {
            var ms = serverMs
            if shift {
                ms = serverMs >= serverNow ? wallNow + (serverMs - serverNow) : wallNow - min(wallNow, serverNow - serverMs)
            }
            return Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        }
        return RunningCountdown(
            messageID: best.client.uuidString, start: wall(best.start), end: wall(best.end), sender: best.sender.uuidString.lowercased()
        )
    }
}

/// A long countdown message waiting for its short Live Activity text.
struct CountdownShortLabelRequest: Hashable, Sendable {
    var sender: String
    var client: String
    var label: String
}

extension MessagesEngine {
    /// Short Live Activity texts for long countdown messages, off the main thread, on this device's
    /// model, once per message and words. The answer is kept (`countdown.short_label`), then a
    /// countdown pass redraws the card. With no usable answer the card keeps the text cut at a
    /// word.
    func requestCountdownShortLabels(_ requests: [CountdownShortLabelRequest]) {
        guard let shortener = config.countdownLabelShortener, let store else { return }
        for request in requests {
            let id = "\(request.sender)/\(request.client)"
            guard countdownShortLabelsInFlight.insert(id).inserted else { continue }
            Task.detached(priority: .utility) { [weak self] in
                let max = CountdownCardLabel.max
                let answer = await shortener.shorten(request.label, maxCharacters: max)
                let short = CountdownCardLabel.validated(answer, for: request.label, max: max)
                // The attempt is kept even when the answer is unusable, so these words are not
                // asked again. Only for a message still shown: an unsend meanwhile wiped the words,
                // so nothing of them is written back.
                var stored = false
                if let client = ID16(uuidString: request.client) {
                    stored = (try? await store.write { db -> Bool in
                        try db.execute(
                            sql: """
                                UPDATE countdown SET short_label = ?, short_label_source = ?
                                WHERE client_id = ? AND upper(sender_account) = upper(?)
                                  AND message_id IN (SELECT id FROM message WHERE state != ?)
                                """,
                            arguments: [short, request.label, client.bytes, request.sender, StoredMessageState.unsent.rawValue]
                        )
                        return db.changesCount > 0
                    }) ?? false
                }
                await self?.finishCountdownShortLabel(id, stored: stored && short != nil)
            }
        }
    }

    #if DEBUG
    var countdownShortLabelsInFlightForTest: Bool { !countdownShortLabelsInFlight.isEmpty }
    #endif

    private func finishCountdownShortLabel(_ id: String, stored: Bool) async {
        countdownShortLabelsInFlight.remove(id)
        guard stored else { return }
        await countdownEffectsRunner?.schedulePass()
    }
}

/// A trigger buffered while no `CountdownEffectsRunner` is attached or while a serial delivery
/// drains.
enum PendingCountdownEffect: Equatable, Sendable {
    case drained(keys: [String]?)
    case schedulePass
    case hide(key: String)
    case signOut(accountTag: String?)
    case removeDeliveredCountdownNotifications(accountTag: String)
    case block(keys: [String]?)
    case leave(keys: [String]?)
    case deleteConversation(keys: [String]?)
    case chatOpen(conversationID: String)
    case plainReaction(key: String)

    var isStopEvent: Bool {
        switch self {
        case .signOut, .removeDeliveredCountdownNotifications, .leave, .block, .deleteConversation, .hide:
            return true
        case .drained, .schedulePass, .chatOpen, .plainReaction:
            return false
        }
    }

    /// Kept in the buffer after overflow. Everything else is dropped:
    /// `CountdownEffectsRunner.handleFullReconcile()` re-derives it from durable state.
    var isRetainedOnOverflow: Bool {
        switch self {
        case .signOut, .removeDeliveredCountdownNotifications, .chatOpen, .plainReaction:
            return true
        case .leave, .block, .deleteConversation, .hide, .drained, .schedulePass:
            return false
        }
    }

    var isSignOut: Bool {
        if case .signOut = self { return true }
        return false
    }

    var isAccountLifecycleCleanup: Bool {
        switch self {
        case .signOut, .removeDeliveredCountdownNotifications:
            return true
        default:
            return false
        }
    }
}

/// The sender's two changes.
public enum CountdownChange: Sendable {
    case extend
    case cancel
}

/// Countdown values Messages decides (the presets and caps are `FixedChoices` in BrowserCore).
public enum CountdownChoices {
    /// "Now" turns into the quiet record 15 minutes after zero.
    public static let settleSeconds = 15 * 60
    /// A reminder needs this much left to be worth scheduling.
    public static let reminderMinLeadMs: UInt64 = 5_000
    /// A Live Activity needs this much left.
    public static let activityMinLeadMs: UInt64 = 30_000
    /// How long Plain keeps a replaced countdown's pushed card for its server's move (one channel
    /// push, seconds after the start). Past this the card ends and the new countdown may start its
    /// own, so a lost push never leaves the old card waiting.
    public static let handoffWaitMs: UInt64 = 120_000
    /// The soonest ends; iOS keeps 64 pending requests.
    public static let reminderBudget = 20
    /// Plain countdown Live Activities on a phone, the soonest ends.
    public static let maxActivities = 2
    /// A reminder made late by a clock correction rings once within 60 s after the end, else is
    /// removed as noise.
    public static let lateReminderGraceMs: UInt64 = 60_000
    /// A pending request this close to firing is due and left untouched; also the clock-offset
    /// tolerance before replacing or redrawing.
    public static let dueWindowMs: UInt64 = 2_000
    /// How long a Can't stop waits for the effect lock before ending without it, so a stalled
    /// system call never holds a stop back.
    public static let stopFastPathDeadlineMs: UInt64 = 500
    /// Margin above the wall clock for a local Live Activity's stamp `w`, so normal start latency
    /// never makes the verification write older than the start.
    public static let stampMarginSeconds: Int64 = 60
    /// Added to a card's stamp `w` when Plain ends it: above every update a countdown can receive,
    /// without reading a clock.
    public static let endStampOffsetSeconds: Int64 = 10 * 365 * 86_400
    /// A lasting iOS error never spins the pass; the next trigger tries again.
    public static let maxOpFailuresPerPass = 3
    /// Work steps per serial pass before yielding: enough for a small set of countdowns to converge
    /// in one turn without starving other tasks.
    public static let minPassSteps = 64
    /// Additional work steps per tracked key, so large sets converge steadily.
    public static let passStepsPerKey = 16
    /// Stop-intent close steps inside a Can't stop fast path before the serial pass takes over.
    public static let maxStopFastPathSteps = 16
    /// Lock-free removal steps per key in a fast sweep: pending request, delivered row, and
    /// re-check without spinning.
    public static let maxAtOnceStepsPerKey = 4
    /// Redraw steps inside a tap's or Hide's fast redraw before the serial pass takes over.
    public static let maxFastRedrawSteps = 8
    /// Consecutive redraw retries when a pushed card's `w` advances during an update: bounds the
    /// loop under rapid server pushes.
    public static let maxRedrawRetries = 4
    /// How far back held folds are loaded: the 4-hour maximum, three 5-minute extensions, the
    /// 15-minute settle, and clock margin.
    public static let lookupHorizonMs: UInt64 = 6 * MessagesRules.hourMs
    /// Truncated keyed digest used for `accountTag` (22 base64url characters; the server's limit is
    /// 64).
    public static let accountTagBytes = 16
    /// Domain separation, prepended to the account ID under the per-install `.countdownTagKey`
    /// secret.
    public static let accountTagDomain = "plain.countdown.account-tag.v1"
    /// Written when the signing-out account's tag cannot be computed. `"*"` is outside the
    /// base64url alphabet, so it never collides with a real tag, and it directs fail-closed cleanup
    /// of every card, reminder and App Group record not belonging to a signed-in account.
    public static let wildcardSignOutTag = "*"
    /// Absorbs a cold launch's burst in exact order without unbounded memory; past it,
    /// `appendBufferedCountdownEffect` overflows losslessly.
    public static let maxBufferedEffectsBeforeAttach = 256
    /// Lifetime of countdown local records (`CountdownAccountEffectsStore`, `countdown_known`): the
    /// longest countdown plus clock skew and offline reconnects.
    public static let effectsRecordTTLMs: UInt64 = 2 * MessagesRules.dayMs
    /// Strictly positive, so `0` and `-1` stay sentinels (`read_lc = -1`, `full_read_lc = -1`).
    public static let initialLc: Int64 = 1
    /// Of `<appGroup>/countdowns/journal.json`: an unknown layout fails closed instead of resetting
    /// `nextLc`.
    public static let intakeJournalSchemaVersion = 1
    /// Held countdown actions (`unread = 0`): 1 day after the end, longer only while an action for
    /// that key is still `queued` or `inFlight`.
    public static let heldRetentionMs: UInt64 = MessagesRules.dayMs
    /// Unread taps (from `tapped_at_ms`) and suppression cuts (`countdown_cut`): 1 day plus the
    /// longest countdown with its extensions and settle.
    public static let unreadAndCutRetentionMs: UInt64 = MessagesRules.dayMs + 4 * MessagesRules.hourMs + 30 * 60 * 1_000
    /// How long a tap's queue catch-up waits before advancing `read_lc` without `full_read_lc`:
    /// inside iOS's 30 s for a background notification action (`NotificationChoices.replyWait`).
    public static let tapReadTimeoutSeconds: TimeInterval = 15
    /// A stalled Notification Center call never blocks sign-out or an account switch.
    public static let deliveredNotificationCleanupTimeoutSeconds: TimeInterval = 5
    /// Seconds, for a failed `.inFlight -> .queued` reset of `countdown_action`. Exhausted, it is
    /// retried at the next activation or store-ready event.
    public static let inFlightResetRetryBackoff: [TimeInterval] = [1, 5, 15, 30]
    /// Seconds, when the server's outcome is unknown. Countdown actions never move to outbox state
    /// 3 while queued, which would strand every later one: they keep their identical sealed bundle
    /// and retry (at once on reconnect).
    public static let countdownOutboxRetryBackoff: [TimeInterval] = [0.5, 1, 2, 5, 15, 30, 60, 120, 300]
    /// Longest single sleep of the runner's boundary timer, so it re-evaluates against fresh server
    /// time.
    public static let maxBoundarySleepMs: UInt64 = 6 * MessagesRules.hourMs
    /// One deadline (seconds) for a whole answer from a notification button: tap intake, journal
    /// drain and bundle POST. iOS grants about 30 s; this leaves margin before suspension.
    public static let notificationAnswerBudgetSeconds: TimeInterval = 20
    /// Longest wait for a cross-process or storage lock (`journal.lock`, `record.lock`,
    /// `CountdownAccountEffectsStore`) before failing closed for retry. Long enough for a loaded
    /// device, and well inside iOS's 30 s of background time if a suspended process holds the lock.
    /// Always waited off the main thread.
    public static let fileLockTimeoutMs: UInt64 = 15_000
    /// Between nonblocking `flock` attempts, so waiters yield instead of pinning a thread.
    public static let fileLockPollIntervalMs: UInt64 = 10
    /// How long `SharedFileLock.tryLock` polls for a background assertion that is still starting
    /// before it answers busy (a start is never a refusal).
    public static let sharedLockAssertionStartMs: UInt64 = 1_000
    /// When a lock holder's background time runs out, how long it has to let go before
    /// `SharedFileLock` drops the lock for it. iOS calls the expiry a few seconds before it
    /// suspends (0xdead10cc).
    public static let sharedLockExpiryGraceMs: UInt64 = 500
    /// How long the shared background assertion stays after its last lock, so a burst of locks
    /// shares one start: each start is a trip to the system. Ended at once at expiry.
    public static let sharedLockLingerMs: UInt64 = 300
    /// How long an ordinary runner op waits for `CountdownEffectLock` before deferring the key:
    /// bounds the pass against a stuck holder. Urgent stops and Hide use lock-free `.atOnce`
    /// removals and `stopFastPathDeadlineMs`.
    public static let ordinaryEffectLockDeadlineMs: UInt64 = 15_000
    /// Seconds, for work deferred by a lock timeout.
    public static let lockTimeoutRetryBackoff: [TimeInterval] = [0.1, 0.25, 0.5, 1, 2, 5, 15, 30]
    /// UTF-8 bytes of one account-tag or key component in `nse/verify/<tag>.<key>.json` and
    /// `nse/marks/<tag>.<key>`: keeps the file name below the 255-byte limit.
    public static let nseMaxNameComponentBytes: Int = 100
    /// How long the Notification Service Extension waits for a countdown's effect lock before
    /// removing without it. It has about 30 s for the whole push; Plain holds a key's lock only
    /// around one add.
    public static let nseEffectLockDeadlineMs: UInt64 = 5_000
    /// The extension writes a card's record only until this long past its end (the "Now" a card
    /// keeps, as `messagesCountdownSettle`).
    public static let nseRecordEndMarginMs: UInt64 = 15 * 60 * 1_000
    /// The most the extension spends on that record, after the notification is decided: a held lock
    /// or a slow disk never holds the notification up.
    public static let nseRecordBudgetMs: UInt64 = 3_000
    /// Seconds for a woken Plain's countdown pass; then the background task ends whatever is left.
    public static let backgroundPassSeconds: Double = 20
    /// Seconds a background launch waits for a countdown card to be listed before it lets Messages
    /// stay asleep. A card comes about a second after the launch; the rest is room for a slow
    /// phone.
    public static let backgroundCardWaitSeconds: Double = 10
    /// How old a leftover `.tmp.*` file in `nse/verify/` or `nse/marks/` must be to count as
    /// orphaned by a crash: far longer than one atomic write. Sign Out uses the same age, so it
    /// never unlinks a write the extension has in flight.
    public static let nseTempFileMaxAgeMs: UInt64 = 60_000
    /// How old another account's NSE record or mark must be before the sweep deletes it: the
    /// extension may write one just after a Sign Out, and an account that signed in during the
    /// sweep writes fresh ones.
    public static let nseForeignFileMinAgeMs: UInt64 = 60_000
}

public enum CountdownJournalDrainOutcome: Hashable, Sendable {
    case blockedWaitingForRead(entryLc: Int64)
    case drained(affectedKey: String?, answerAccepted: Bool, markRowAnsweredNothing: Bool, enqueuedOutbox: Bool)
    case ownershipMismatch
}

private final class CountdownTapReadRaceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var result: Bool?

    func wait() async -> Bool {
        await withCheckedContinuation { cont in
            let ready: Bool? = {
                lock.lock(); defer { lock.unlock() }
                if let existing = result { return existing }
                continuation = cont
                return nil
            }()
            if let ready {
                cont.resume(returning: ready)
            }
        }
    }

    func finish(reachedHead: Bool) {
        let cont: CheckedContinuation<Bool, Never>? = {
            lock.lock(); defer { lock.unlock() }
            guard result == nil else { return nil }
            result = reachedHead
            let existing = continuation
            continuation = nil
            return existing
        }()
        cont?.resume(returning: reachedHead)
    }
}
