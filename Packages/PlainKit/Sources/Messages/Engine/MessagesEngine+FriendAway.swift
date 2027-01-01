import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// A chat of two whose other person has no device to take a message now (protocol §7 rule 3,
// docs/messages-storage.md S6.14): its messages wait whole in the outbox, and looks at that
// person's devices, off the outbox's own path, let them go.
extension MessagesEngine {
    /// The `outbox` row `o` waits for a friend's device. Never in a group, which goes on without them.
    nonisolated static func waitsForFriend(_ o: String) -> String {
        """
        (\(o).kind = 0 AND \(o).state IN (1, 6) AND \(o).last_error IS '\(OutboxItem.prekeyWait)'
          AND EXISTS (SELECT 1 FROM conversation w WHERE w.id = \(o).conversation_id AND w.kind = 0))
        """
    }

    /// The row `o` is one, or stands behind one.
    nonisolated static func heldByFriend(_ o: String) -> String {
        "EXISTS (SELECT 1 FROM outbox f WHERE f.conversation_id = \(o).conversation_id AND f.id <= \(o).id AND \(waitsForFriend("f")))"
    }

    // MARK: Who can be reached

    /// The devices `members` can be sent to, as known here. A prekey window is judged on the own
    /// clock first. Only where that finds none does the server's time, when measured, get a say,
    /// with a small allowance ahead (`MessagesRules.prekeyClockAllowanceMs`, protocol §7 rule 4): a
    /// recipient's first window starts at its own clock, which can be ahead. The server's time and
    /// the allowance only ever add a window, never take one away: what the own clock reached and
    /// the server's does not keeps its place in the plan.
    func planAudience(members: [ID16], own: ID16, nowMs now: UInt64) -> Result<Audience, AudienceFailure> {
        let trust = trust, offered = offered, serverNow = sampledServerNowMs
        let byOwnClock = AudiencePlanner.plan(
            members: members, ownAccount: own, trust: { trust[$0] }, offered: { account, device in offered[account]?.devices[device] }, nowMs: now
        )
        guard case .success(let first) = byOwnClock else { return byOwnClock }
        func isIn(_ targets: [SealTarget], _ account: ID16, _ device: ID16) -> Bool { targets.contains { $0.account == account && $0.device == device } }
        let hasMissed = members.contains { account in
            (trust[account]?.sendDevices ?? []).contains {
                offered[account]?.devices[$0.deviceID]?.dormant == false && !isIn(first.targets, account, $0.deviceID)
            }
        }
        guard hasMissed else { return byOwnClock }
        let second = AudiencePlanner.plan(
            members: members, ownAccount: own, trust: { trust[$0] }, offered: { account, device in offered[account]?.devices[device] },
            nowMs: serverNow ?? now, aheadAllowanceMs: MessagesRules.prekeyClockAllowanceMs
        )
        guard case .success(let late) = second else { return byOwnClock }
        let kept = first.targets.filter { !isIn(late.targets, $0.account, $0.device) }
        guard late.targets.count + kept.count > first.targets.count else { return byOwnClock }
        return .success(Audience(
            targets: late.targets + kept, excluded: first.excluded, waiting: first.waiting.filter(late.waiting.contains), away: first.away
        ))
    }

    /// Whether a message to `account` needs to wait for a device of theirs, as known here. Nil when
    /// their list is not known. A changed key or a deleted account is no wait of this kind: sealing
    /// says what follows.
    private func isAway(_ account: ID16) async -> Bool? {
        guard let own = scope?.own?.account else { return nil }
        if trust[account] == nil { _ = await pin(of: account) }
        guard case .success(let plan) = planAudience(members: [account], own: own, nowMs: nowMs) else { return nil }
        return plan.away.contains(account) || plan.waiting.contains(account)
    }

    // MARK: Waiting

    nonisolated static func awayLookDelay(_ looks: Int) -> UInt64 {
        let ladder = FixedChoices.messagesAwayLooks
        return UInt64(ladder[min(max(looks, 1), ladder.count) - 1] * 1000)
    }

    /// A message starts to wait for `account`, just looked at: its row is marked.
    func friendWaitBegan(_ account: ID16?) {
        guard let s = scope else { return }
        s.friendWaits += 1
        s.mayHaveFriendWaits = true
        if let account { s.friendLooked[account] = nowMs }
        startFriendLooks()
    }

    /// Photos and files go up only when the message can go: false when the one in `conversation`
    /// waits for its friend instead. Devices that can't be asked for now are no reason to wait by
    /// themselves: the upload meets the same network.
    func friendTakesUpload(_ conversation: ID16, message: Int64, outbox: Int64, client: ID16) async -> Bool {
        guard let s = scope, let store = s.store else { return true }
        let found = try? await store.read { db in
            try Row.fetchOne(
                db,
                sql: """
                    SELECT p.account_id, EXISTS (
                      SELECT 1 FROM outbox o WHERE o.conversation_id = c.id AND o.message_id IS NOT ? AND \(Self.waitsForFriend("o"))
                        AND o.id < (SELECT id FROM outbox WHERE message_id = ? AND kind = 0)
                    ) AS behind
                    FROM conversation c JOIN contact p ON p.id = c.peer_contact_id WHERE c.server_id = ? AND c.kind = 0
                    """,
                arguments: [message, message, conversation.uuidString]
            ).map { (account: ID16(uuidString: $0["account_id"] as String), behind: ($0["behind"] as Int64) == 1) }
        }
        guard let found, let account = found.account, account != s.own?.account else { return true }
        if trust[account] == nil { _ = await pin(of: account) }
        // Nobody is left to take it: nothing goes up.
        if trust[account]?.deleted == true {
            await failUpload(message: message, outbox: outbox, client: client, conversation: conversation, reason: "account_deleted")
            return false
        }
        if !found.behind {
            let now = nowMs
            let isFresh = s.offered[account].map { now - min(now, $0.at) < MessagesRules.hourMs } ?? false
            if isFresh, await isAway(account) == false { return true }
            let fetched = await fetchDevicesBatch([account])
            guard s.live else { return false }
            _ = await applyDevicesResponses(Self.answered(fetched))
            // No answer: what was known last counts.
            guard await isAway(account) == true else { return s.live }
        }
        let now = nowMs
        guard await store.attempt("messages.uploadWaitsForFriend", { db -> Void in
            try db.execute(
                sql: "UPDATE outbox SET last_error = ?, attempts = 1, next_attempt_at = ? WHERE message_id = ? AND client_id = ? AND kind = 0 AND state = 6",
                arguments: [OutboxItem.prekeyWait, Int64(now + Self.awayLookDelay(1)), message, client.bytes]
            )
        }) != nil else {
            wakeTransfers(at: nowMs + UInt64(FixedChoices.messagesWriteRetryDelay * 1000))
            return false
        }
        guard s.live else { return false }
        friendWaitBegan(found.behind ? nil : account)
        await publishAll()
        emitTransfer(conversation: conversation.uuidString, message: client.uuidString, nil)
        emit(.messagesChanged(conversationID: conversation.uuidString))
        return false
    }

    // MARK: Looking

    enum FriendSign {
        /// Their devices were just read: nothing is asked for.
        case devices
        /// A word from them, a new device list, a connect, the chat opened: the server is asked.
        case ask
    }

    /// `account` may be back; nil: everyone who is waited for is looked at. Costs one look at a flag
    /// when nothing waits, which is nearly always.
    func friendMayBeBack(_ account: ID16?, _ sign: FriendSign) {
        guard let s = scope, s.mayHaveFriendWaits, account == nil || account != s.own?.account else { return }
        switch (account, sign) {
        case (let account?, .devices): s.friendSigns.known.insert(account)
        case (let account?, .ask): s.friendSigns.asked.insert(account)
        case (nil, _): s.friendSigns.everyone = true
        }
        startFriendLooks()
    }

    func friendMayBeBack(in conversation: ID16) async {
        guard let s = scope, s.mayHaveFriendWaits, let store = s.store else { return }
        let account = try? await store.read { db in
            try String.fetchOne(
                db, sql: "SELECT p.account_id FROM conversation c JOIN contact p ON p.id = c.peer_contact_id WHERE c.server_id = ? AND c.kind = 0",
                arguments: [conversation.uuidString]
            ).flatMap(ID16.init(uuidString:))
        }
        if let account { friendMayBeBack(account, .ask) }
    }

    /// One pass runs at a time; a call while one runs makes it look again. Only while Plain is open:
    /// a wait that begins in the background is looked at when it is (`startLoops`).
    func startFriendLooks() {
        guard let s = scope, s.mayHaveFriendWaits, s.outboxTask != nil, active else { return }
        guard !s.friendLooking else {
            s.friendLookAgain = true
            return
        }
        s.friendLooking = true
        Self.$bound.withValue(s.key) {
            LifecycleGateContext.$heldEngines.withValue([]) {
                _ = Task { [weak self] in await self?.runFriendLooks() }
            }
        }
    }

    private func runFriendLooks() async {
        guard let s = scope else { return }
        defer { s.friendLooking = false }
        repeat {
            s.friendLookAgain = false
            await lookForFriends(in: s)
        } while s.friendLookAgain && s.live && s.outboxTask != nil && active
    }

    private struct FriendWait: Sendable {
        let account: ID16
        let looks: Int
        let next: UInt64
        let isBlocked: Bool
    }

    private func lookForFriends(in s: AccountSession) async {
        guard s.live, let store = s.store else { return }
        let signs = s.friendSigns, begun = s.friendWaits
        s.friendSigns = ([], [], false)
        guard let waits = try? await store.read({ db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT p.account_id, max(o.attempts) AS looks, min(o.next_attempt_at) AS next,
                      EXISTS (SELECT 1 FROM block b WHERE b.account_id = p.account_id) AS blocked
                    FROM outbox o JOIN conversation c ON c.id = o.conversation_id JOIN contact p ON p.id = c.peer_contact_id
                    WHERE \(Self.waitsForFriend("o"))
                    GROUP BY p.account_id ORDER BY next
                    """
            ).compactMap { r in
                ID16(uuidString: r["account_id"] as String).map {
                    FriendWait(account: $0, looks: Int(r["looks"] as Int64), next: UInt64(r["next"] as Int64), isBlocked: (r["blocked"] as Int64) == 1)
                }
            }
        }), s.live else {
            // Not read: another look after a rest, with the same signs.
            guard s.live else { return }
            s.friendSigns.known.formUnion(signs.known)
            s.friendSigns.asked.formUnion(signs.asked)
            if signs.everyone { s.friendSigns.everyone = true }
            armFriendTimer(nowMs + UInt64(FixedChoices.messagesWriteRetryDelay * 1000), in: s)
            return
        }
        if waits.isEmpty, s.friendWaits == begun { s.mayHaveFriendWaits = false }
        // Nobody blocked is looked for; an unblock looks again.
        let found = waits.filter { !$0.isBlocked }
        guard !found.isEmpty else {
            s.friendTimer?.cancel()
            s.friendTimer = nil
            return
        }
        var ask = [FriendWait](), back = Set<ID16>(), soon = [ID16: UInt64]()
        let now = nowMs, gap = UInt64(FixedChoices.messagesAwayLookGap * 1000)
        for wait in found {
            let isAsked = signs.everyone || signs.asked.contains(wait.account)
            // What is known here costs nothing, and can say it: a new key, a deleted account.
            if isAsked || signs.known.contains(wait.account), await isAway(wait.account) == false {
                back.insert(wait.account)
            } else if wait.next <= now || (signs.known.contains(wait.account) && s.offered[wait.account] == nil) {
                // After a new device list nothing is known of its devices.
                ask.append(wait)
            } else if isAsked {
                let soonest = s.friendLooked[wait.account].map { $0 + gap } ?? 0
                if soonest <= now { ask.append(wait) } else if soonest < wait.next { soon[wait.account] = soonest }
            }
        }
        if !ask.isEmpty {
            let fetched = await fetchDevicesBatch(ask.map(\.account))
            guard s.live else { return }
            let failed = await applyDevicesResponses(Self.answered(fetched))
            guard s.live else { return }
            let after = nowMs
            for wait in ask {
                s.friendLooked[wait.account] = after
                let isAnswered = fetched.contains { if $0.account == wait.account, case .success = $0.result { true } else { false } }
                if isAnswered, !failed.contains(wait.account), await isAway(wait.account) != true {
                    back.insert(wait.account)
                } else {
                    soon[wait.account] = after + Self.awayLookDelay(wait.looks + 1)
                }
            }
        }
        guard s.live else { return }
        let looked = Set(ask.map(\.account))
        if !soon.isEmpty {
            _ = await store.attempt("messages.friendLook") { [soon, back] db -> Void in
                for (account, next) in soon where !back.contains(account) {
                    try db.execute(
                        sql: """
                            UPDATE outbox AS o SET attempts = attempts + ?, next_attempt_at = ? WHERE \(Self.waitsForFriend("o"))
                              AND conversation_id IN (SELECT c.id FROM conversation c JOIN contact p ON p.id = c.peer_contact_id WHERE p.account_id = ?)
                            """,
                        arguments: [looked.contains(account) ? 1 : 0, Int64(next), account.uuidString]
                    )
                }
            }
        }
        for account in back.sorted() {
            if await letGo(to: account) { continue }
            // Not stored: another look after a rest.
            soon[account] = nowMs + UInt64(FixedChoices.messagesWriteRetryDelay * 1000)
            back.remove(account)
        }
        guard s.live else { return }
        let next = found.filter { !back.contains($0.account) }.map { soon[$0.account] ?? $0.next }.min()
        // A wait that could not be stored is not looked at again at once.
        armFriendTimer(next.map { max($0, nowMs + Self.awayLookDelay(1)) }, in: s)
    }

    private func armFriendTimer(_ time: UInt64?, in s: AccountSession) {
        s.friendTimer?.cancel()
        s.friendTimer = nil
        guard let time, s.outboxTask != nil, active else { return }
        let wait = Double(time - min(time, nowMs)) / 1000, sleep = config.sleep
        s.friendTimer = Self.$bound.withValue(s.key) {
            LifecycleGateContext.$heldEngines.withValue([]) {
                Task { [weak self] in
                    await sleep(wait)
                    guard !Task.isCancelled else { return }
                    await self?.startFriendLooks()
                }
            }
        }
    }

    /// What waited for `account` goes, in the chat's order, with fresh tries. False: not stored.
    private func letGo(to account: ID16) async -> Bool {
        guard let s = scope, let store = s.store else { return true }
        let now = nowMs, serverNow = sampledServerNowMs ?? now
        let stored = await store.attempt("messages.friendIsBack") { db -> String? in
            guard let chat = try Row.fetchOne(
                db,
                sql: """
                    SELECT c.id, c.server_id FROM conversation c JOIN contact p ON p.id = c.peer_contact_id
                    WHERE p.account_id = ? AND c.kind = 0 AND EXISTS (SELECT 1 FROM outbox o WHERE o.conversation_id = c.id AND \(Self.waitsForFriend("o")))
                      AND NOT EXISTS (SELECT 1 FROM block b WHERE b.account_id = p.account_id)
                    """,
                arguments: [account.uuidString]
            ) else { return nil }
            let row: Int64 = chat["id"]
            // An object that ends soon goes up again first, and the body is made anew.
            try db.execute(
                sql: """
                    UPDATE outbox SET state = 6 WHERE conversation_id = ? AND kind = 0 AND state = 1 AND bundle IS NULL AND message_id IN (
                      SELECT message_id FROM attachment WHERE direction = 1 AND state = 12 AND kind IN (0, 1, 4) AND expires_at <= ?)
                    """,
                arguments: [row, Int64(serverNow) + Int64(FixedChoices.messagesUploadedObjectMargin * 1000)]
            )
            try db.execute(
                sql: """
                    UPDATE outbox SET attempts = 0, created_at = ?, next_attempt_at = ?, last_error = CASE WHEN state = 1 THEN '\(OutboxItem.waited)' END
                    WHERE conversation_id = ? AND kind = 0 AND state IN (1, 6) AND bundle IS NULL AND last_error IS NOT '\(Self.uploadHeld)'
                    """,
                arguments: [Int64(now), Int64(now), row]
            )
            // The name and photo that went with the first message reached nobody.
            try db.execute(sql: "UPDATE conversation SET profile_sent = 0 WHERE id = ? AND profile_sent = 1", arguments: [row])
            return chat["server_id"]
        }
        guard s.live else { return true }
        guard let stored else { return false }
        guard let released = stored, let conversation = ID16(uuidString: released) else { return true }
        await sendProfileIfNeeded(conversation, withMessage: true)
        await publishAll()
        emit(.messagesChanged(conversationID: released))
        kickTransfers()
        wakeOutbox()
        return true
    }

    // MARK: A fresh client id

    /// Whether a message of a chat of two waited so long that the server would refuse its client id
    /// (`MessagesRules.submitMaxAgeMs`).
    func needsFreshID(_ item: OutboxItem) -> Bool {
        guard item.kind == .message, item.state == .ready, item.bundle == nil, item.content.audience == .everyone,
              let made = Identifiers.clientIDTimestamp(item.clientID)
        else { return false }
        let now = sampledServerNowMs ?? nowMs
        return now - min(now, made) >= UInt64(FixedChoices.messagesRenewIDAfter * 1000)
    }

    /// The message goes on as the same bubble under a fresh client id. The id is its identity
    /// everywhere (its time is `sender_ts`, protocol §8), so all that names it here follows in one
    /// write, and no other device ever saw the old one. Its edits become its words: an edit is as
    /// old as the message and would be refused too. `sent_at` stays: in this chat it was written
    /// then. False: it keeps its id, in a group, or where a try under it had no answer and the server
    /// may have it. Nil: not stored now.
    func renewID(_ item: OutboxItem) async -> Bool? {
        guard let store, let own else { return nil }
        let now = nowMs, fresh = Identifiers.makeClientID(nowMs: now), old = item.clientID
        let me = own.account, device = own.device
        let oldKey = CountdownBody.key(conversation: item.conversation, sender: me, clientID: old)
        let newKey = CountdownBody.key(conversation: item.conversation, sender: me, clientID: fresh)
        let done = await store.attempt("messages.renewID") { db -> Bool in
            guard let message = try item.message(in: db),
                  let row = try Row.fetchOne(
                      db, sql: "SELECT o.content, m.body, m.kind, m.edit_count, m.author_id FROM outbox o JOIN message m ON m.id = o.message_id WHERE o.id = ? AND o.client_id = ? AND o.state = 1",
                      arguments: [item.id, old.bytes]
                  ), var content = try? JSONDecoder().decode(OutboxContent.self, from: row["content"] as Data),
                  try db.int("SELECT 1 FROM conversation WHERE id = ? AND kind = 0", [item.conversationRow]) != nil,
                  try !Self.unansweredSends(in: db).contains(where: { $0.client == old.uuidString })
            else { return false }
            if (row["edit_count"] as Int64) > 0, Self.editableKinds.contains(row["kind"] as Int64), let body = row["body"] as String? {
                content.body = BodyEncoder.foldingEdit(in: content.body, text: body)
            }
            if let start = content.countdownStart { content.countdownStart = .init(key: newKey, durationS: start.durationS) }
            // A handoff record of the old id brings nothing back (R4).
            try db.execute(
                sql: "INSERT OR IGNORE INTO replay (sender_account, sender_device, client_id, sent_at) VALUES (?, ?, ?, ?)",
                arguments: [me.uuidString, device.uuidString, old.bytes, Int64(now)]
            )
            try db.execute(sql: "UPDATE message SET client_id = ?, edit_count = 0, edited_at = NULL WHERE id = ?", arguments: [fresh.bytes, message])
            try db.execute(sql: "DELETE FROM message_edit WHERE message_id = ?", arguments: [message])
            try db.execute(sql: "DELETE FROM outbox WHERE message_id = ? AND kind = ?", arguments: [message, StoredOutboxKind.edit.rawValue])
            try db.execute(
                sql: "UPDATE outbox SET client_id = ?, content = ? WHERE id = ? AND client_id = ?",
                arguments: [fresh.bytes, try JSONEncoder().encode(content), item.id, old.bytes]
            )
            var reactions = [Data: Data]()
            // What answers it waits behind it, never sent either.
            try db.execute(
                sql: "UPDATE message SET reply_to_client_id = ? WHERE conversation_id = ? AND reply_to_author_id = ? AND reply_to_client_id = ?",
                arguments: [fresh.bytes, item.conversationRow, row["author_id"] as Int64, old.bytes]
            )
            for other in try Row.fetchAll(db, sql: "SELECT id, client_id, kind, message_id, content FROM outbox WHERE conversation_id = ? AND kind IN (0, 3) AND id != ? ORDER BY id", arguments: [item.conversationRow, item.id]) {
                let isReaction = (other["kind"] as Int64) == StoredOutboxKind.reaction.rawValue
                guard var reply = try? JSONDecoder().decode(OutboxContent.self, from: other["content"] as Data),
                      isReaction ? (other["message_id"] as Int64?) == message : reply.replyClientID == old.uuidString
                else { continue }
                if !isReaction { reply.replyClientID = fresh.uuidString }
                // A reaction and a countdown's change name it in their body.
                if let text = String(data: reply.body, encoding: .utf8) {
                    reply.body = Data(text.replacing(old.uuidString, with: fresh.uuidString).replacing(old.uuidString.lowercased(), with: fresh.uuidString.lowercased()).utf8)
                }
                // The reaction can be as old.
                if isReaction {
                    if let was = reply.previousReaction?.clientID, let renewed = reactions[was] { reply.previousReaction?.clientID = renewed }
                    let renewed = Identifiers.makeClientID(nowMs: now).bytes, was = other["client_id"] as Data
                    reactions[was] = renewed
                    try db.execute(sql: "UPDATE outbox SET client_id = ? WHERE id = ?", arguments: [renewed, other["id"] as Int64])
                    try db.execute(sql: "UPDATE reaction SET client_id = ? WHERE message_id = ? AND client_id = ?", arguments: [renewed, message, was])
                }
                if let change = reply.countdownChange, change.key == oldKey {
                    reply.countdownChange = .init(key: newKey, addS: change.addS, cancel: change.cancel, unsend: change.unsend)
                }
                try db.execute(sql: "UPDATE outbox SET content = ? WHERE id = ?", arguments: [try JSONEncoder().encode(reply), other["id"] as Int64])
            }
            try db.execute(sql: "UPDATE countdown SET client_id = ? WHERE message_id = ?", arguments: [fresh.bytes, message])
            try db.execute(
                sql: "UPDATE countdown_known SET client_id = ? WHERE conversation_id = ? AND sender_account = ? AND client_id = ?",
                arguments: [fresh.bytes, item.conversationRow, me.uuidString, old.bytes]
            )
            try db.execute(
                sql: "UPDATE countdown_event SET target_client = ? WHERE conversation_id = ? AND target_sender = ? AND target_client = ?",
                arguments: [fresh.bytes, item.conversationRow, me.uuidString, old.bytes]
            )
            return true
        }
        guard done == true else { return done }
        emit(.messagesChanged(conversationID: item.conversation.uuidString))
        if item.content.countdownStart != nil { notifyCountdownDrained(keys: [oldKey, newKey]) }
        return true
    }
}
