import BrowserCore
import Foundation
#if DEBUG
import OSLog
#endif
import MessagesCore
import PlainSQLite

// The outbox (docs/messages-storage.md §6 "Sending"; docs/messages-api.md §5, §14): every send is a
// stored item first, sealed per recipient device, posted, and retried by itself until the server's
// answer is known.
extension MessagesEngine {
    func wakeOutbox() {
        guard let wake = outboxWake else { return }
        scope?.outboxWoken = true
        wake.yield()
    }

    struct OutboxItem: Sendable {
        let id: Int64
        let clientID: ID16
        let conversation: ID16
        let conversationRow: Int64
        let messageID: Int64?
        let kind: StoredOutboxKind
        let content: OutboxContent
        let state: StoredOutboxState
        let attempts: Int
        let createdAt: UInt64
        let bundle: Data?
        /// The `countdown_action.lc` linked to this row when it is a countdown reaction.
        var countdownActionLc: Int64? = nil
        /// The client id of `messageID`'s message when the item was read.
        let messageClient: Data?
        /// `outbox.last_error` when the item was read: `prekey_wait` marks a send waiting for a
        /// member's usable prekey, which never gives up for it. In a chat of two it waits off the
        /// queue's path (`waitsForFriend`).
        var lastError: String? = nil
        /// `outbox.content` as read: a bundle sealed from it is stored only while the row still
        /// holds it (`storeBundle`).
        var contentData: Data? = nil
        static let prekeyWait = "prekey_wait"
        /// A message that waited for a friend and goes now. It can be too old for the rules that try a
        /// given-up send again, so it does not give up for want of an answer.
        static let waited = "waited"
        /// The `outbox.last_error` of a wait no answer caused: only such a wait is cut short when
        /// the server is back (`serverReturned`). A mark with another meaning stays, and its wait
        /// runs in full.
        static let noNetwork = "no_network"

        /// SQLite gives a deleted row's number to the next row inserted. An item removed while it
        /// was being sealed or posted must never touch the row that took its number, so every write
        /// names the row by its number and its client id, which is never reused.
        static let row = "id = ? AND client_id = ?"
        func rowArguments(after values: (any DatabaseValueConvertible)?...) -> StatementArguments {
            StatementArguments(values + [id, clientID.bytes])
        }

        /// `messageID` when it is still the message this item was read with.
        func message(in db: Database) throws -> Int64? {
            guard let messageID, let messageClient else { return nil }
            return try db.int("SELECT 1 FROM message WHERE id = ? AND client_id = ?", [messageID, messageClient]) == nil ? nil : messageID
        }
    }

    nonisolated static func outboxDelay(attempts: Int) -> TimeInterval {
        let ladder = FixedChoices.messagesOutboxBackoff
        return ladder[min(max(attempts, 1), ladder.count) - 1]
    }

    nonisolated static func countdownOutboxDelay(attempts: Int) -> TimeInterval {
        let ladder = CountdownChoices.countdownOutboxRetryBackoff
        return ladder[min(max(attempts, 1), ladder.count) - 1]
    }

    func runOutbox(_ signal: AsyncStream<Void>) async {
        for await _ in signal {
            if Task.isCancelled { return }
            scope?.outboxWoken = false
            await drainOutbox()
        }
    }

    /// Sends what is due now, outside the loop that runs while Plain is active: an inline reply
    /// from a notification. Returns once nothing due is left or `seconds` have passed; true when no
    /// own message is still on its way.
    func sendDueNow(within seconds: TimeInterval) async -> Bool {
        await boot()
        return await withSession(orElse: false) {
            guard store != nil, token != nil, session?.enrolled == true else { return false }
            if needsCountdownInFlightReset {
                _ = await attemptCountdownInFlightReset(
                    resetBackoff: false,
                    scheduleRetryOnFailure: true,
                    wakeOutboxOnSuccess: false
                )
            }
            let deadline = ContinuousClock.now + .seconds(seconds)
            // A background launch with a due countdown action and no server time yet: one queue
            // read samples it from the response's `Date` header, so the outbox can dispatch.
            if sampledServerNowMs == nil {
                let hasCountdownDue = await hasDueCountdownActions()
                if hasCountdownDue, ContinuousClock.now < deadline, !Task.isCancelled {
                    _ = await drainQueue()
                }
            }
            // Beside the wait, so the deadline holds even when a send is slow; an item cut off
            // mid-send stays in the outbox.
            let drain = Task { [weak self] in
                while !Task.isCancelled {
                    // A drain already running is asked to look again instead.
                    await self?.drainOutbox()
                    guard let self, await self.dueMessages() > 0 else { return }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            while ContinuousClock.now < deadline, !Task.isCancelled, await dueMessages() > 0 {
                try? await Task.sleep(for: .milliseconds(100))
            }
            drain.cancel()
            return await dueMessages() == 0
        }
    }

    /// Own messages and reactions that are due or on their way (not held for an accept or a friend's
    /// device, not failed).
    private func dueMessages() async -> Int64 {
        guard let store else { return 0 }
        return (try? await store.read { db in try db.int("SELECT count(*) FROM outbox o WHERE o.kind IN (0, 3) AND o.state IN (1, 2) AND NOT EXISTS (SELECT 1 FROM outbox m WHERE m.message_id = o.message_id AND m.kind = 0 AND \(Self.heldByFriend("m")))") } ?? 0) ?? 0
    }

    /// `outbox o` waits behind no earlier item of its conversation. A message that waits for a friend
    /// can wait for months: a reaction, edit or unsend of another message goes past it and past what
    /// stands behind it. One of a photo that still goes up waits for it in a chat of two: after a long
    /// wait the photo's id is not final before (`renewID`).
    static let firstInLine = """
        NOT EXISTS (
          SELECT 1 FROM outbox e
          WHERE e.conversation_id = o.conversation_id AND e.id < o.id
            AND e.countdown_action_lc IS NULL
            AND (e.state IN (0, 1, 2) OR (e.state = 6 AND (o.kind = 0 OR (e.message_id IS o.message_id AND EXISTS (SELECT 1 FROM conversation w WHERE w.id = e.conversation_id AND w.kind = 0)))))
            AND e.kind IN (0, 1, 2, 3) AND o.kind IN (0, 1, 2, 3)
            AND (o.kind = 0 OR e.message_id IS o.message_id OR NOT \(heldByFriend("e")))
        )
        """

    /// Whether a message, edit, unsend or reaction can still go in the background: being stored,
    /// on its way, or with its next try close. One held for an accept, far down the ladder or
    /// behind such a one cannot, nor a countdown answer that waits for the queue or the clock.
    /// Photos and files count between their tries too, until iOS cuts them short.
    func sendsGoing() async -> Bool {
        guard let s = scope, let store = s.store, s.token != nil, s.stored?.enrolled == true, s.outboxTask != nil, !s.outboxResting
        else { return false }
        if s.pendingAdmissions.count > 0 || s.actsBeingStored > 0 { return true }
        let now = nowMs, sampledNow = sampledServerNowMs
        let soon = now + UInt64(FixedChoices.messagesSendsEndNextTry * 1000)
        let tag = s.countdownHoldRetryOwed ? nil : currentSignedInCountdownAccountTag(ensureSecret: false)
        // An answer marked as on its way while nothing is sent was left so by a lost write.
        let sending = s.draining
        let waiting = try? await store.read { db -> (uploads: [Int64], next: Int64?) in
            let held = try db.serverWait(.bundles, now: now)
            let uploads = try Int64.fetchAll(
                db,
                sql: """
                    SELECT o.message_id FROM outbox o
                    WHERE o.kind = 0 AND o.state = 6 AND o.message_id IS NOT NULL AND o.last_error IS NOT '\(Self.uploadHeld)' AND NOT \(Self.waitsForFriend("o"))
                      AND NOT EXISTS (SELECT 1 FROM attachment a WHERE a.message_id = o.message_id AND a.direction = 1 AND a.state IN (10, 11) AND a.next_attempt_at > ?)
                    """,
                arguments: [Int64(soon)]
            )
            let actions = try tag.map { try CountdownActionStore.readActiveActionsForOutbox(accountTag: $0, in: db) } ?? []
            let action = (sending ? actions.first { $0.sentState == .inFlight } : nil)
                ?? CountdownOrder.nextDispatchableAction(actions: actions, sampledServerNowMs: sampledNow)
            // Never tried, with a wait: a link's card whose picture is going up.
            let next = try db.int(
                """
                SELECT min(o.next_attempt_at) FROM outbox o
                WHERE o.kind IN (0, 1, 2, 3) AND o.state IN (1, 2) AND (o.next_attempt_at <= ? OR o.attempts = 0)
                  AND (o.countdown_action_lc IS NULL OR o.countdown_action_lc = ?)
                  AND \(Self.firstInLine) AND NOT \(Self.waitsForFriend("o"))
                """,
                [Int64(soon), action?.lc]
            )
            if let held { return (uploads, held > soon ? nil : next.map { max($0, Int64(held)) }) }
            return (uploads, next)
        }
        guard let next = waiting?.next else { return waiting?.uploads.contains { !s.cutUploads.contains($0) && !s.places.isWaiting(message: $0) } ?? false }
        // The loop is asked again, never a second one started: a rest that ended in the background
        // woke nobody.
        if next <= Int64(now), s.live, !s.draining { wakeOutbox() }
        return true
    }

    private func hasDueCountdownActions() async -> Bool {
        guard let store else { return false }
        return (try? await store.read { db in
            try db.int("SELECT 1 FROM outbox WHERE countdown_action_lc IS NOT NULL AND state IN (1, 2) LIMIT 1") != nil
        }) ?? false
    }

    /// A message, edit, unsend or reaction that would go now: not one that waits for its next try, a
    /// key, an accept or a photo, nor one behind such a one.
    func isTextDue(in store: SessionStore) async -> Bool {
        let now = nowMs
        return (try? await store.read { db in
            guard try db.serverWait(.bundles, now: now) == nil else { return false }
            return try db.int(
                """
                SELECT 1 FROM outbox o WHERE o.kind IN (0, 1, 2, 3) AND o.state IN (1, 2) AND o.next_attempt_at <= ?
                  AND o.countdown_action_lc IS NULL AND \(Self.firstInLine) AND NOT \(Self.waitsForFriend("o")) LIMIT 1
                """,
                [Int64(now)]
            ) != nil
        }) ?? false
    }

    /// A text is being sent or would go now, and the outbox works.
    func isTextFirst(_ s: AccountSession, store: SessionStore) async -> Bool {
        guard s.draining || (s.outboxWoken && s.outboxTask != nil) else { return false }
        if s.isSending { return true }
        return await isTextDue(in: store)
    }

    /// Whether a history upload has to let a text go first. Only while the outbox works: a drain that
    /// stopped at an error can leave a due item, and history would wait for it for ever.
    func holdsHistory(_ s: AccountSession, store: SessionStore) async -> Bool {
        guard s.draining || (s.outboxWoken && s.outboxTask != nil) else { return false }
        // Before the read: a drain that ends meanwhile asks for the upload.
        s.historyHeld = true
        guard await isTextFirst(s, store: store) else {
            s.historyHeld = false
            return false
        }
        if s.historyHeldSince == nil {
            s.historyHeldSince = .now
            let key = Self.bound ?? current.key, limit = config.historyHoldLimit
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(limit))
                await self?.inSession(key) { [weak self] in await self?.endHistoryHold() }
            }
        }
        return true
    }

    /// Texts without a gap, or one that hangs: the pass lets one record go.
    private func endHistoryHold() async {
        guard let since = scope?.historyHeldSince, ContinuousClock.now - since >= .seconds(config.historyHoldLimit) else { return }
        await flushHistory(byItself: true)
    }

    /// The upload that waited follows, whatever ended the wait.
    private func releaseHistory() {
        guard let s = scope, s.historyHeld else { return }
        s.historyHeld = false
        scheduleHistoryFlush()
    }

    /// Sends what is due, oldest first, one item at a time: a conversation's order is its messages'
    /// order. A receipt goes after the rest: it names messages its reader has, so its place among
    /// others means nothing, and on a slow link each one holds a text up for seconds.
    ///
    /// One drain runs at a time; a call while one runs makes it look again.
    func drainOutbox() async {
        // Photos and files go up before their message can.
        kickTransfers()
        if outboxResting {
            releaseHistory()
            return
        }
        if draining {
            drainAgain = true
            return
        }
        draining = true
        defer {
            draining = false
            releaseHistory()
            tellWhenQuiet()
        }
        repeat {
            drainAgain = false
            await drainDue()
        } while drainAgain && !outboxResting && !Task.isCancelled
        // Cut off with a request waiting: the loop takes it (after the rest, if one began).
        if drainAgain, !outboxResting { wakeOutbox() }
    }

    private func drainDue() async {
        var skipCountdownActions = false
        // Sent since the last receipt: a long run of texts still lets the receipts through.
        var sendsInARow = 0
        defer {
            if let s = scope, s.live, s.countdownHoldRetryOwed, !s.drainAgain {
                armCountdownHoldRetryIfNeeded(in: s)
            }
        }
        if await serverWantsNoSend() { return }
        while !Task.isCancelled, let store, token != nil, session?.enrolled == true {
            let now = nowMs
            let sampledNow = sampledServerNowMs
            let accountTag = currentSignedInCountdownAccountTag(ensureSecret: false)
            let skipCountdown = skipCountdownActions
            let receiptsLast = sendsInARow < FixedChoices.messagesSendsBeforeReceipt
            let repairs = active
            let due = await outboxLook(in: store) { db -> (item: OutboxItem?, next: Int64?, waitingForClockSample: Bool, hasPendingCountdown: Bool) in
                let allowedCountdownLc: Int64?
                let waitingForClockSample: Bool
                let hasPendingCountdown: Bool
                if let accountTag, !accountTag.isEmpty {
                    let activeActions = try CountdownActionStore.readActiveActionsForOutbox(accountTag: accountTag, in: db)
                    if skipCountdown {
                        allowedCountdownLc = nil
                    } else {
                        allowedCountdownLc = CountdownOrder.nextDispatchableAction(
                            actions: activeActions,
                            sampledServerNowMs: sampledNow
                        )?.lc
                    }
                    waitingForClockSample = sampledNow == nil && activeActions.contains {
                        $0.sentState == .queued
                    }
                    hasPendingCountdown = activeActions.contains {
                        !$0.unread && ($0.sentState == .queued || $0.sentState == .inFlight)
                    }
                } else {
                    allowedCountdownLc = nil
                    waitingForClockSample = false
                    hasPendingCountdown = true
                }
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT o.id, o.client_id, o.conversation_id, o.message_id, o.kind, o.content, o.state, o.attempts, o.created_at, o.bundle,
                          o.countdown_action_lc, o.last_error, c.server_id, m.client_id AS message_client
                        FROM outbox o JOIN conversation c ON c.id = o.conversation_id LEFT JOIN message m ON m.id = o.message_id
                        WHERE o.state IN (1, 2) AND o.next_attempt_at <= ?
                          AND (o.countdown_action_lc IS NULL OR (? IS NOT NULL AND o.countdown_action_lc = ?))
                          AND \(Self.firstInLine) AND NOT \(Self.waitsForFriend("o")) AND (o.kind != 6 OR ?)
                        ORDER BY o.kind = 6, (o.kind = 4) = ?, o.id LIMIT 1
                        """,
                    arguments: [Int64(now), allowedCountdownLc, allowedCountdownLc, repairs, receiptsLast ? 1 : 0]
                )
                // A message whose photos are still going up (state 6) holds the messages after it;
                // a reaction, edit or unsend goes past it. Countdown actions are ordered by `lc`
                // per account behind the sampled clock gate
                // (`CountdownOrder.nextDispatchableAction`): they never block regular messages, and
                // a promoted lower-`lc` action is never deadlocked by a higher one with a smaller
                // `outbox.id`.
                let next = try db.int(
                    """
                    SELECT min(next_attempt_at) FROM outbox o
                    WHERE state IN (1, 2) AND next_attempt_at > ? AND NOT \(Self.waitsForFriend("o"))
                      AND (countdown_action_lc IS NULL OR (? IS NOT NULL AND countdown_action_lc = ?)) AND (kind != 6 OR ?)
                    """,
                    [Int64(now), allowedCountdownLc, allowedCountdownLc, repairs]
                )
                guard let row, let client = ID16(blob: row["client_id"] as Data), let conversation = ID16(uuidString: row["server_id"]),
                      let content = try? JSONDecoder().decode(OutboxContent.self, from: row["content"] as Data)
                else { return (nil, next, waitingForClockSample, hasPendingCountdown) }
                return (
                    OutboxItem(
                        id: row["id"], clientID: client, conversation: conversation, conversationRow: row["conversation_id"],
                        messageID: row["message_id"], kind: StoredOutboxKind(rawValue: row["kind"]) ?? .message, content: content,
                        state: StoredOutboxState(rawValue: row["state"]) ?? .ready, attempts: Int(row["attempts"] as Int64),
                        createdAt: UInt64(row["created_at"] as Int64), bundle: row["bundle"],
                        countdownActionLc: row["countdown_action_lc"], messageClient: row["message_client"],
                        lastError: row["last_error"], contentData: row["content"]
                    ),
                    next,
                    waitingForClockSample,
                    hasPendingCountdown
                )
            }
            guard let due, let item = due.item else {
                if due != nil, await queueAnswer() { continue }
                if due?.waitingForClockSample == true, active, outboxWake != nil {
                    armServerTimeObserverForOutbox()
                    if sampledServerNowMs != nil {
                        disarmServerTimeObserverForOutbox()
                        skipCountdownActions = false
                        continue
                    }
                } else {
                    disarmServerTimeObserverForOutbox()
                }
                if let s = scope, s.live, s.countdownHoldRetryOwed {
                    if !skipCountdownActions, let due, !due.hasPendingCountdown, !needsCountdownInFlightReset {
                        cancelCountdownHoldRetry(resetAttempts: true, clearObligation: true)
                    } else if !s.drainAgain {
                        if needsCountdownInFlightReset, countdownInFlightResetTask == nil {
                            let resetOK = await attemptCountdownInFlightReset(
                                resetBackoff: false,
                                scheduleRetryOnFailure: true,
                                wakeOutboxOnSuccess: false
                            )
                            if resetOK, !Task.isCancelled, s.live {
                                skipCountdownActions = false
                                continue
                            }
                        }
                        if s.live, s.countdownHoldRetryOwed, !s.drainAgain {
                            armCountdownHoldRetryIfNeeded(in: s)
                        }
                    }
                }
                // Nothing due now: come back when the earliest wait ends. Only the active loop is
                // woken; a background send waits in `sendDueNow`.
                if let s = scope, s.outboxWake != nil, let next = due?.next, UInt64(next) > now {
                    let key = Self.bound ?? current.key
                    let wait = Double(UInt64(next) - now) / 1000
                    _ = Task { [weak self, sleep = config.sleep] in
                        await sleep(wait)
                        guard let self else { return }
                        await self.inSession(key) { await self.wakeOutbox() }
                    }
                }
                await publishUnsent()
                return
            }
            // Nobody waits for these two: the history log may go beside them.
            let isBehind = item.kind == .receipt || item.kind == .repair
            sendsInARow = isBehind ? 0 : sendsInARow + 1
            acceptsWhileSending.remove(item.conversation)
            scope?.startTry()
            if isBehind { releaseHistory() }
            let sender = scope
            sender?.isSending = !isBehind
            endLongPictureUploads()
            // Never waited for (`tellOwnDevices`).
            scope?.ownWord?.cancel()
            let outcome = await deliver(item)
            let settled = await settle(item, outcome)
            sender?.isSending = false
            if case .stop = outcome { return }
            if settled, case .retry = outcome, await serverWantsNoSend() { return }
            if case .hold(let writeFailure) = outcome {
                if item.countdownActionLc != nil {
                    if writeFailure || scope?.countdownHoldRetryOwed == true {
                        scheduleCountdownHoldRetry()
                    }
                    skipCountdownActions = true
                    continue
                }
                return
            }
            // The answer could not be stored: the item stays as it was and the loop rests. A bundle
            // the server took answers `id_reused` on the next try, and that is stored then; the
            // message shows as still sending meanwhile, never as sent.
            guard settled else {
                if let actionLc = item.countdownActionLc {
                    let reset = await resetCountdownActionInFlight(item, actionLc: actionLc)
                    if !reset { markNeedsCountdownInFlightReset(scheduleRetry: true) }
                }
                retryOutboxAfterWriteFailure()
                return
            }
            if case .gone = outcome {} else {
                noteStoreSuccess(.outbox, in: store)
                await serverHoldEnded()
            }
        }
    }

    /// The server named a time before which no send goes, whatever its kind.
    private func serverWantsNoSend() async -> Bool {
        guard await serverWantsNone(of: .bundles) else { return false }
        await publishUnsent()
        await showLongHeld()
        return true
    }

    /// The server failed and named a time. The send never gives up for it, and never goes sooner than
    /// its ladder says: short waits would use up its tries early.
    private func serverWaits(_ asked: AskedWait, _ item: OutboxItem) async -> SendOutcome {
        guard let s = scope, let store = s.store else { return .stop }
        let now = nowMs, end = await serverAsksToWait(.bundles, asked, s, in: store)
        let ladder = item.countdownActionLc == nil ? Self.outboxDelay(attempts: item.attempts + 1) : Self.countdownOutboxDelay(attempts: item.attempts + 1)
        return .retry(after: max(ladder, Double(end - min(end, now)) / 1000))
    }

    /// The longest time the server named in answers that failed (a 5xx).
    private static func namedWait<T>(_ fetched: [(account: ID16, result: Result<T, APIError>)]) -> AskedWait? {
        fetched.compactMap { if case .failure(let error) = $0.result, error.isUnknownOutcome { error.askedWait } else { nil } }.max { $0.time < $1.time }
    }

    /// For an answer to the session of `reach`, while it is live.
    func serverReturned(for reach: ServerReach) async {
        guard current.reach === reach else { return }
        await inSession(current.key) { await self.serverReturned() }
    }

    /// At a sign other than an answer.
    func serverMayBeBack() async {
        scope?.reach.returned()
        await serverReturned()
    }

    /// The server may be reached again: sends that wait only for want of an answer go within
    /// `messagesOutboxReturnSpread`. One under way is not touched; its own end looks (`settle`).
    /// Countdown answers keep their own rules (`requeueUnanswered`). A settings pass owed for the
    /// same want goes too.
    func serverReturned() async {
        guard let s = scope, let store = s.store else { return }
        bringSettingsForward(in: s)
        let asked = Int64(nowMs)
        let waiting = (try? await store.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT id, client_id, next_attempt_at FROM outbox
                    WHERE state IN (1, 2) AND next_attempt_at > ? AND last_error IN (?, ?) AND countdown_action_lc IS NULL
                    """,
                arguments: [asked, OutboxItem.noNetwork, OutboxItem.waited]
            ).compactMap { r in ID16(blob: r["client_id"] as Data).map { (id: r["id"] as Int64, client: $0, next: r["next_attempt_at"] as Int64) } }
        }) ?? []
        guard s.live, !waiting.isEmpty else { return }
        let now = nowMs, spread = config.random()
        let gap = UInt64(FixedChoices.messagesOutboxReturnGap * 1000)
        s.broughtForward = s.broughtForward.filter { $0.value + gap > now }
        let sooner = waiting.compactMap { w in bringForward(w.client, from: UInt64(w.next), now: now, spread: spread).map { (w, Int64($0)) } }
        guard !sooner.isEmpty else { return }
        // Lost, the ladder goes on as it was.
        let done = await store.attempt("messages.bringForward") { db -> Void in
            for (w, at) in sooner {
                try db.execute(
                    sql: "UPDATE outbox SET next_attempt_at = ? WHERE id = ? AND client_id = ? AND next_attempt_at = ?",
                    arguments: [at, w.id, w.client.bytes, w.next]
                )
            }
        }
        if done != nil, s.live { wakeOutbox() }
    }

    /// The earlier time of a send whose next try is at `next`, nil when it stays. The gap counts
    /// for each send, so a link that comes and goes adds at most one try in each gap.
    private func bringForward(_ client: ID16, from next: UInt64, now: UInt64, spread: Double) -> UInt64? {
        guard let s = scope else { return nil }
        let soonest = s.broughtForward[client].map { $0 + UInt64(FixedChoices.messagesOutboxReturnGap * 1000) } ?? 0
        let at = max(now, soonest) + UInt64(spread * FixedChoices.messagesOutboxReturnSpread * 1000)
        guard at < next else { return nil }
        s.broughtForward[client] = at
        return at
    }

    func armServerTimeObserverForOutbox() {
        guard serverTimeObserverID == nil else { return }
        serverTimeObserverID = config.serverTime.addSampleObserver { [weak self] in
            Task { await self?.onServerTimeSampled() }
        }
    }

    func disarmServerTimeObserverForOutbox() {
        guard let observerID = serverTimeObserverID else { return }
        serverTimeObserverID = nil
        config.serverTime.removeSampleObserver(observerID)
    }

    private func onServerTimeSampled() async {
        guard let sampledNow = sampledServerNowMs else { return }
        disarmServerTimeObserverForOutbox()
        if countdownWorkLive {
            _ = await runCountdownRetentionMaintenance(sampledNowMs: sampledNow)
        }
        guard active, outboxWake != nil else { return }
        wakeOutbox()
    }

    /// Rests for `messagesWriteRetryDelay` (`outboxResting`), then looks again once.
    func retryOutboxAfterWriteFailure() {
        guard let s = scope, !s.outboxResting else { return }
        let key = Self.bound ?? current.key
        s.outboxResting = true
        _ = Task { [weak self, sleep = config.sleep] in
            await sleep(FixedChoices.messagesWriteRetryDelay)
            guard let self else { return }
            await self.inSession(key) { await self.endOutboxRest() }
        }
    }

    private func endOutboxRest() {
        outboxResting = false
        let key = Self.bound ?? current.key
        if needsCountdownInFlightReset {
            MessagesEngine.$bound.withValue(nil) {
                _ = Task { [weak self] in
                    guard let self else { return }
                    let ok = await self.attemptCountdownInFlightReset(
                        resetBackoff: true,
                        scheduleRetryOnFailure: true,
                        wakeOutboxOnSuccess: false
                    )
                    await self.inSession(key) {
                        if ok {
                            await self.wakeOutboxIfActive()
                        } else {
                            await self.armCountdownHoldRetryIfOwed()
                        }
                    }
                }
            }
            return
        }
        // Only the active loop is woken; a background send looks again in `sendDueNow`.
        if active, outboxWake != nil { wakeOutbox() }
    }

    private func wakeOutboxIfActive() {
        if active, outboxWake != nil { wakeOutbox() }
    }

    #if DEBUG
    var hasCountdownHoldRetryTask: Bool { scope?.countdownHoldRetryTask != nil }
    var countdownHoldRetryOwed: Bool { scope?.countdownHoldRetryOwed ?? false }

    func cancelCountdownHoldRetryTaskDirectlyForTest() {
        scope?.countdownHoldRetryTask?.cancel()
    }

    func setOnCountdownInFlightResetAttempt(_ hook: (@Sendable (Bool) -> Void)?) {
        onCountdownInFlightResetAttempt = hook
    }

    func setCountdownMarkInFlightFailuresRemaining(_ count: Int) {
        countdownMarkInFlightFailuresRemaining = max(0, count)
    }
    #endif

    /// Stale `.inFlight` countdown actions are owed a reset to `.queued`.
    func markNeedsCountdownInFlightReset(scheduleRetry: Bool = true) {
        needsCountdownInFlightReset = true
        if scheduleRetry {
            scheduleCountdownInFlightResetRetry()
        }
    }

    /// Clears `needsCountdownInFlightReset` ONLY after a successful write; on failure the reset
    /// stays owed and retries within `CountdownChoices.inFlightResetRetryBackoff`.
    @discardableResult
    func attemptCountdownInFlightReset(
        resetBackoff: Bool = false,
        scheduleRetryOnFailure: Bool = true,
        wakeOutboxOnSuccess: Bool = true
    ) async -> Bool {
        guard needsCountdownInFlightReset else { return true }
        if resetBackoff {
            countdownInFlightResetAttempts = 0
            countdownInFlightResetTask?.cancel()
            countdownInFlightResetTask = nil
        }
        guard let store, let tag = currentSignedInCountdownAccountTag(ensureSecret: false), !tag.isEmpty else {
            return false
        }
        let epoch = sessionEpoch
        do {
            try await store.write { db in
                try CountdownActionStore.resetInFlightToQueued(accountTag: tag, in: db)
            }
            guard sessionEpoch == epoch else { return false }
            needsCountdownInFlightReset = false
            countdownInFlightResetAttempts = 0
            countdownInFlightResetTask?.cancel()
            countdownInFlightResetTask = nil
            #if DEBUG
            onCountdownInFlightResetAttempt?(true)
            #endif
            if wakeOutboxOnSuccess, active, outboxWake != nil {
                wakeOutbox()
            }
            return true
        } catch {
            guard sessionEpoch == epoch else { return false }
            #if DEBUG
            onCountdownInFlightResetAttempt?(false)
            #endif
            if scheduleRetryOnFailure {
                scheduleCountdownInFlightResetRetry()
            }
            return false
        }
    }

    func scheduleCountdownInFlightResetRetry() {
        guard needsCountdownInFlightReset, countdownInFlightResetTask == nil else { return }
        let ladder = CountdownChoices.inFlightResetRetryBackoff
        guard countdownInFlightResetAttempts < ladder.count else { return }
        let delay = ladder[countdownInFlightResetAttempts]
        countdownInFlightResetAttempts += 1
        let epoch = sessionEpoch
        let sleep = config.sleep
        countdownInFlightResetTask = MessagesEngine.$bound.withValue(nil) {
            Task { [weak self] in
                await sleep(delay)
                guard !Task.isCancelled, let self else { return }
                await self.runScheduledCountdownInFlightResetRetry(epoch: epoch)
            }
        }
    }

    private func runScheduledCountdownInFlightResetRetry(epoch: Int) async {
        countdownInFlightResetTask = nil
        guard sessionEpoch == epoch, needsCountdownInFlightReset else { return }
        _ = await attemptCountdownInFlightReset(
            resetBackoff: false,
            scheduleRetryOnFailure: true,
            wakeOutboxOnSuccess: true
        )
    }

    func cancelCountdownInFlightResetRetry(clearObligation: Bool = false) {
        countdownInFlightResetTask?.cancel()
        countdownInFlightResetTask = nil
        countdownInFlightResetAttempts = 0
        if clearObligation {
            needsCountdownInFlightReset = false
        }
    }

    /// A store write failure held a countdown action: one wake is owed, on
    /// `CountdownChoices.countdownOutboxRetryBackoff`.
    func scheduleCountdownHoldRetry() {
        guard let s = scope, s.live else { return }
        s.countdownHoldRetryOwed = true
        armCountdownHoldRetryIfNeeded(in: s)
    }

    func armCountdownHoldRetryIfOwed() {
        guard let s = scope, s.live, s.countdownHoldRetryOwed else { return }
        armCountdownHoldRetryIfNeeded(in: s)
    }

    /// One timer, only while the active loop can receive wakes.
    func armCountdownHoldRetryIfNeeded(in s: AccountSession) {
        guard s.live, s.countdownHoldRetryOwed, active, s.outboxWake != nil, !s.outboxResting,
              s.countdownHoldRetryTask == nil
        else { return }
        let ladder = CountdownChoices.countdownOutboxRetryBackoff
        let nextAttempt = min(s.countdownHoldRetryAttempts + 1, ladder.count)
        let delay = Self.countdownOutboxDelay(attempts: nextAttempt)
        s.countdownHoldRetryAttempts = nextAttempt
        s.countdownHoldRetryRun &+= 1
        let run = s.countdownHoldRetryRun
        let key = s.key
        let sleep = config.sleep
        s.countdownHoldRetryTask = MessagesEngine.$bound.withValue(nil) {
            LifecycleGateContext.$heldEngines.withValue([]) {
                Task { [weak self] in
                    await sleep(delay)
                    guard let self else { return }
                    await self.finishScheduledCountdownHoldRetry(key: key, run: run, cancelled: Task.isCancelled)
                }
            }
        }
    }

    private func finishScheduledCountdownHoldRetry(key: SessionKey, run: Int, cancelled: Bool) {
        // Always cleared for the matching live `(key, run)`, on cancellation or quarantine too, so
        // a finished task never blocks later retries. A stale run leaves its successor's task
        // alone.
        guard current.key == key, current.live, current.countdownHoldRetryRun == run else { return }
        current.countdownHoldRetryTask = nil
        guard !refusesAuthenticatedRequest() else { return }
        if cancelled || Task.isCancelled {
            if current.countdownHoldRetryOwed {
                Self.$bound.withValue(key) {
                    self.armCountdownHoldRetryIfNeeded(in: self.current)
                }
            }
            return
        }
        Self.$bound.withValue(key) {
            self.runScheduledCountdownHoldRetry(run: run)
        }
    }

    private func runScheduledCountdownHoldRetry(run: Int) {
        guard let s = scope, s.live, s.countdownHoldRetryRun == run else { return }
        guard s.countdownHoldRetryOwed else { return }
        guard active, s.outboxWake != nil, !s.outboxResting else {
            // `countdownHoldRetryOwed` stays true, so `startLoops`, `endOutboxRest` or the next
            // active drain re-arms it.
            return
        }
        if s.draining {
            // A drain is already running: ask it for a fresh pass. A buffered wake would bypass the
            // next backoff delay on repeated failure.
            s.drainAgain = true
        } else {
            wakeOutbox()
        }
    }

    func cancelCountdownHoldRetry(resetAttempts: Bool = true, clearObligation: Bool? = nil) {
        scope?.countdownHoldRetryRun &+= 1
        scope?.countdownHoldRetryTask?.cancel()
        scope?.countdownHoldRetryTask = nil
        if resetAttempts {
            scope?.countdownHoldRetryAttempts = 0
        }
        if clearObligation ?? resetAttempts {
            scope?.countdownHoldRetryOwed = false
        }
    }

    enum SendOutcome: Sendable {
        /// `excluded`: the member accounts the bundle left out ("Not delivered to Ana").
        case sent(seq: UInt64, at: UInt64, excluded: [ID16])
        /// A DM whose other side waits for an Accept of its identity change: the message waits
        /// whole, under its own id, and goes when the change is accepted.
        case waitForKey([ID16])
        /// The other person of a chat of two has no device to take it now: the message waits whole
        /// until a look finds one (`lookForFriends`).
        case waitForFriend(ID16)
        /// The copy of a group message for someone with no device to take it now: nothing was
        /// posted, it stays "Not delivered", and it goes when they have one (`resendUnreached`).
        case reachesNobody
        /// The server failed (a 5xx) or asked for a wait, or this device could not go on.
        case retry(after: TimeInterval?)
        /// No answer at all.
        case noAnswer
        case waitForAccept
        case failed(String)
        /// The session ended or the app must update: the loop stops, the item stays.
        case stop
        /// The item left the outbox while it was being sealed: nothing was posted.
        case gone
        /// A message unsent on its way that the server does not have: it goes (`dropUnsent`).
        case unsent
        /// The sealed bundle could not be stored: nothing was posted, the item stays as it was.
        case notStored
        /// A countdown action waits for sampled server time, an earlier barrier, or a retry after a
        /// failed write (`writeFailure`).
        case hold(writeFailure: Bool = false)
    }

    /// Follows wire §14's actions. The only place an outbox item is posted from, and `mayPost` is
    /// asked before every post.
    private func deliver(_ item: OutboxItem) async -> SendOutcome {
        guard let s = scope, let token = s.token else { return .stop }
        // An item with no answer yet resends the identical stored bundle (the reseal rule).
        var bundle: Wire.BundleRequest? = item.state == .sealed ? item.bundle.flatMap { try? Wire.decode(Wire.BundleRequest.self, from: $0) } : nil
        // Plain Team takes no messages, on any try: a message, an edit or a reaction queued before
        // this app knew the DM as Plain Team's never goes to it. Only its control bodies go; an
        // unsend carries ids alone. A store that cannot be read is tried again later.
        if [.message, .edit, .reaction].contains(item.kind), let team = config.plainTeam {
            let row = item.conversationRow
            guard let isTeam = try? await store?.read({ db in try Self.isTeamChat(row, team: team, in: db) }) else {
                return .retry(after: nil)
            }
            if isTeam { return .failed("plain_team") }
        }
        // A question for Plain Team's cloud that waited past its expiry never goes, sealed or not:
        // the chat showed the phone's answer long ago, and Plain Team refuses a late one too.
        if item.kind == .control, let team = config.plainTeam, item.content.toAccount == team.uuidString,
           Self.isExpiredTeamQuestion(item.content.body, nowSeconds: nowMs / 1000) {
            // Removed as a refused control body is, and marked not sent.
            return .failed("team_q_expired")
        }
        // Queued by a build that told its account's devices from here: it would stand before a text, and is
        // said anew beside the queue (`tellOwnDevices`).
        if item.kind == .control, item.content.audience == .own, case .sync(.can)? = try? Body.parse(item.content.body) { return .failed("can") }
        if let actionLc = item.countdownActionLc {
            // Never dispatch a countdown action without a server time sample.
            guard sampledServerNowMs != nil else { return .hold() }
            // A countdown action that never left before its countdown stopped is `.dropped` and
            // never sent. One already sealed may have reached the server: it retries identically
            // (wire §14).
            if bundle == nil {
                switch await checkCountdownDispatch(item, actionLc: actionLc) {
                case .proceed: break
                case .dropped:
                    cancelCountdownHoldRetry(resetAttempts: true)
                    return .gone
                case .hold: return .hold()
                case .writeFailed: return .hold(writeFailure: true)
                }
            }
            switch await markCountdownActionInFlight(item, actionLc: actionLc) {
            case .marked:
                cancelCountdownHoldRetry(resetAttempts: true)
            case .notReady:
                return .hold()
            case .writeFailed:
                return .hold(writeFailure: true)
            }
        }
        // Accounts this send leaves out after the server showed a list this device refuses or a key
        // change (wire §14 `devices_changed`).
        var leftOut = Set<ID16>()
        for _ in 0..<4 {
            guard s.live, s.token == token else { return .stop }
            if bundle == nil {
                // The loop reads it again under its new id.
                if needsFreshID(item) {
                    guard let isRenewed = await renewID(item) else { return .retry(after: nil) }
                    if isRenewed { return .gone }
                }
                do { bundle = try await seal(item, leaving: leftOut) } catch let refusal as SealRefusal {
                    switch refusal {
                    case .notNow: return .retry(after: nil)
                    case .serverWaits(let asked): return await serverWaits(asked, item)
                    case .noAnswer: return .noAnswer
                    case .cannotSend(let why): return .failed(why)
                    case .waitForKey(let accounts): return .waitForKey(accounts)
                    case .waitForFriend(let account): return .waitForFriend(account)
                    case .reachesNobody: return .reachesNobody
                    // The item keeps its "Sending" and never gives up for it.
                    case .waitForPrekey: return .retry(after: Self.outboxDelay(attempts: item.attempts + 1))
                    case .stopped: return .stop
                    }
                } catch { return .failed("seal") }
                // The countdown's metadata rides beside the envelopes, outside the hash.
                bundle?.countdown = item.content.countdownStart
                bundle?.countdownChange = item.content.countdownChange
                guard s.live, s.token == token else { return .stop }
                // Marked sealed before anything is posted; an item removed meanwhile is not sent.
                guard let bundle, let data = try? Wire.encode(bundle) else { return .gone }
                switch await storeBundle(item, bundle, data) {
                case .stored: break
                // Changed while sealed (a card's picture ref arrived): nothing was posted, and the
                // loop reads it again at once.
                case .gone, .changed: return .gone
                case .unsent: return .unsent
                case .failed: return .notStored
                }
            }
            guard s.live, s.token == token else { return .stop }
            guard let request = bundle else { return .failed("seal") }
            // This account's name and photo go to a DM only once its accept counts (protocol §10A):
            // decided as the last thing before the post, for a stored bundle too.
            guard await mayPost(item) else { return .waitForAccept }
            guard s.live, s.token == token else { return .stop }
            s.startTry()
            let asked = askForDevices()
            do {
                let answer: Wire.BundleResponse = try await api.waitingForTheBody.call("POST", "/v1/bundles", token: token, body: request)
                return .sent(seq: answer.seq, at: answer.acceptedAt, excluded: request.excluded)
            } catch {
                guard s.live, s.token == token else { return .stop }
                if case .noLocalToken = error { return .stop }
                if case .transport = error { return .noAnswer }
                if error.isUnknownOutcome {
                    if let asked = error.askedWait { return await serverWaits(asked, item) }
                    return .retry(after: nil)
                }
                if Self.untakenCodes.contains(error.code ?? ""), await dropUnsentElseReady(item) { return .unsent }
                let wire = error.wire
                switch error.code ?? "" {
                case "membership_stale":
                    // Kept below for the queue too, so never one built in part: the send waits.
                    let stored: MembershipChain?
                    do { stored = try await storedChain(of: item.conversation) } catch {
                        return s.live && s.token == token ? .retry(after: nil) : .stop
                    }
                    guard var chain = stored, let wire else { return .failed("membership_stale") }
                    let commits = (wire.commits ?? []).compactMap { try? $0.parsed() }
                    // Commits outside the queue move the send state only when each actor device is
                    // in its account's current list. Any other is left to the queue, which judges
                    // each at its own place: a device removed after it signed passes there, a
                    // revoked key the server shows only here never does, and a pending identity
                    // change waits for its Accept.
                    let head = wire.membershipVersion ?? 0
                    let newer = commits.filter { $0.commit.newVersion > chain.sendState.version }
                    let ready = (try? await prepareOutOfBandActors(newer)) == true
                    guard s.live, s.token == token else { return .stop }
                    if !ready || newer.contains(where: { currentActorKey($0.commit.actorAccount, $0.commit.actorDevice) == nil }) {
                        _ = await drainQueue()
                        guard s.live, s.token == token else { return .stop }
                        guard let caughtUp = await self.chain(of: item.conversation), caughtUp.sendState.version >= head else { return .retry(after: nil) }
                        bundle = nil
                        break
                    }
                    let decision = chain.handleStale(
                        headVersion: head, commits: commits, actorKey: { [trust] a, d in trust[a]?.currentDeviceKey(d) }
                    )
                    s.chains[item.conversation] = chain
                    guard decision == .reseal else { return .failed("cannot_verify") }
                    bundle = nil
                case "devices_changed":
                    for account in wire?.accounts ?? [] {
                        var outcome = ListOutcome.unchanged
                        if let list = try? account.list.parsed() {
                            // Not stored: the same send would get the same answer again at once.
                            do { outcome = try await offerList(list, of: account.accountID, source: .outOfBand(nowMs: nowMs)) } catch {
                                return s.live && s.token == token ? .retry(after: nil) : .stop
                            }
                        }
                        guard s.live, s.token == token else { return .stop }
                        noteOffered(account.accountID, account.devices, asked: asked)
                        // A list this device refuses, or a key change: the account is left out and
                        // shown "Not delivered to Ana", or the loop would end in "Not Delivered"
                        // for everyone.
                        var refused = false
                        if case .refused = outcome { refused = true }
                        if refused || s.trust[account.accountID]?.state == .changed, account.accountID != s.own?.account {
                            leftOut.insert(account.accountID)
                        }
                    }
                    bundle = nil
                case "prekey_stale":
                    // The answer names devices, not accounts: every member's prekeys are read
                    // again.
                    if let chain = await chain(of: item.conversation), s.live {
                        for m in chain.sendState.members { s.offered[m.account] = nil }
                    }
                    bundle = nil
                case "not_found":
                    // A DM the server lost (a restore): made again, then resent (protocol §10 rule
                    // 9).
                    guard var chain = await chain(of: item.conversation), chain.handleNotFound() == .recreateDM,
                          let peer = chain.sendState.members.map(\.account).first(where: { $0 != own?.account }),
                          (try? await createDM(with: peer, replacing: true)) != nil
                    else { return .failed("not_found") }
                    bundle = nil
                case "request_pending": return .waitForAccept
                case "id_reused":
                    // A bundle with this id is committed: the item is sent (wire §14). Its server
                    // time is not in this answer: 0 says unknown, and the message's own copy brings
                    // it (a countdown never counts from a guessed time).
                    return .sent(seq: wire?.seq ?? 0, at: 0, excluded: request.excluded)
                case "rate_limited", "quota":
                    if case .http(_, _, _, let retry) = error { return .retry(after: retry ?? 5) }
                    return .retry(after: 5)
                case "clock_ahead": return .retry(after: 60)
                case "idempotency_in_progress": return .retry(after: 1)
                case "session_invalid", "account_banned", "upgrade_required", "device_required":
                    handleSessionError(error, token: token)
                    return .stop
                case "not_member":
                    _ = await drainQueue()
                    return .failed("not_member")
                default:
                    return .failed(error.code ?? "refused")
                }
            }
        }
        return .retry(after: nil)
    }

    /// Refusals the outbox would send again after, and that prove the server never took this client
    /// id: it looks for an earlier send first (messages-api.md §5), and one ahead of its clock now
    /// was so at every try before, as that clock only runs forward.
    private static let untakenCodes: Set<String> = [
        "membership_stale", "devices_changed", "prekey_stale", "not_found", "request_pending", "rate_limited", "clock_ahead",
    ]

    /// Whether the refused message was unsent, and is gone now. One that was not is ready again,
    /// without its bundle: an unsend from now on finds a message that never left, and removes it.
    private func dropUnsentElseReady(_ item: OutboxItem) async -> Bool {
        guard item.kind == .message, let store else { return false }
        let now = nowMs
        return await outboxWrite("messages.refused", in: store) { db -> Bool in
            let unsent = try Self.isUnsent(item, in: db)
            try Self.dropUnsent(item, nowMs: now, in: db)
            if unsent { return true }
            try db.execute(sql: "UPDATE outbox SET state = 1, bundle = NULL WHERE state = 2 AND \(OutboxItem.row)", arguments: item.rowArguments())
            return false
        } ?? false
    }

    private nonisolated static func isUnsent(_ item: OutboxItem, in db: Database) throws -> Bool {
        guard item.kind == .message, let message = item.messageID, let client = item.messageClient else { return false }
        return try db.int(
            "SELECT 1 FROM message WHERE id = ? AND client_id = ? AND state = ?", [message, client, StoredMessageState.unsent.rawValue]
        ) != nil
    }

    /// A message unsent on its way that the server does not have: its words never go. Its client id
    /// stays in `replay`, as `performUnsend` keeps it. A message with its `seq` stays: `item` is
    /// then a copy for someone it left out. After a try without an answer its own copy still
    /// settles it, unsent now or later (`noteUnanswered`).
    private nonisolated static func dropUnsent(_ item: OutboxItem, nowMs: UInt64, in db: Database) throws {
        try noteUnanswered(item, nowMs: nowMs, in: db)
        guard let message = item.messageID, try isUnsent(item, in: db) else { return }
        try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
        guard try db.int("SELECT 1 FROM message WHERE id = ? AND seq IS NULL", [message]) != nil else { return }
        try keepReplayKey(of: item, in: db)
        try markUnansweredUnsent(item.clientID, in: db)
        try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [message])
        try relist(item.conversationRow, in: db)
    }

    /// A message row that goes before its self copy came leaves its key, so a handoff record cannot
    /// bring it back (storage R4).
    private nonisolated static func keepReplayKey(of item: OutboxItem, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO replay (sender_account, sender_device, client_id, sent_at)
                SELECT account_id, device_id, ?, ? FROM account WHERE id = 1
                """,
            arguments: [item.clientID.bytes, Int64(item.createdAt)]
        )
    }

    /// What is due, part of the write that follows: a page it cannot read holds every send as surely.
    private func outboxLook<T: Sendable>(in store: SessionStore, _ body: @escaping @Sendable (Database) throws -> T) async -> T? {
        do { return try await store.read(body) } catch {
            noteStoreFailure(.outbox, error, in: store)
            return nil
        }
    }

    private func outboxWrite<T: Sendable>(
        _ site: StaticString, in store: SessionStore, _ body: @escaping @Sendable (Database) throws -> T
    ) async -> T? {
        switch await store.attemptReporting(site, body) {
        case .success(let value): return value
        case .failure(let error):
            noteStoreFailure(.outbox, error, in: store)
            return nil
        }
    }

    enum StoredBundle: Sendable { case stored, gone, changed, unsent, failed }

    /// `.gone` when the item is no longer in the outbox, `.changed` when it is still ready but
    /// holds other content than it was sealed from, `.unsent` when its message was unsent meanwhile.
    private func storeBundle(_ item: OutboxItem, _ bundle: Wire.BundleRequest, _ data: Data) async -> StoredBundle {
        guard let store else { return .gone }
        let stored = await outboxWrite("messages.storeBundle", in: store) { db -> StoredBundle in
            if try Self.isUnsent(item, in: db) { return .unsent }
            // Content that changed during the seal is never sealed from the old: it is read again.
            // `membership_version` stays when the bundle goes: the server may have what was sealed once.
            try db.execute(
                sql: "UPDATE outbox SET bundle = ?, state = 2, membership_version = ? WHERE (state = 2 OR (state = 1 AND (? IS NULL OR content = ?))) AND \(OutboxItem.row)",
                arguments: item.rowArguments(after: data, Int64(bundle.membershipVersion), item.contentData, item.contentData)
            )
            if try db.int("SELECT 1 FROM outbox WHERE \(OutboxItem.row) AND state = 2", item.rowArguments()) != nil {
                try Self.keepSent(bundle, of: item.content, kind: item.kind, message: item.message(in: db), conversationRow: item.conversationRow, in: db)
                return .stored
            }
            return try db.int("SELECT 1 FROM outbox WHERE \(OutboxItem.row) AND state = 1", item.rowArguments()) != nil ? .changed : .gone
        }
        return stored ?? .failed
    }

    /// False when the write failed: the item is left as it was (sealed items keep their bundle),
    /// for the next try.
    @discardableResult
    func settle(_ item: OutboxItem, _ outcome: SendOutcome) async -> Bool {
        guard let store else { return true }
        if item.kind == .repair { return await settleRepair(item, outcome, in: store) }
        let now = nowMs
        // How a body to Plain Team ended, for the help chat's "Sent".
        let toPlainTeam = item.kind == .control && item.content.audience == .account
            && config.plainTeam.map { item.content.toAccount == $0.uuidString } == true
        // This phone is blocking Plain Team: what the server answers meanwhile may be dropped.
        let teamBlocking = (scope?.teamBlocksInFlight ?? 0) > 0
        var changed = true
        let needsProof = acceptNeedsProof()
        let ownAccount = own?.account
        let accountTag = currentSignedInCountdownAccountTag(ensureSecret: false)
        var cleared = [ForgetTarget]()
        switch outcome {
        case .sent(let seq, let serverAt, let excluded):
            // 0: an `id_reused` answer, which does not say when the server took it.
            let known = serverAt != 0
            let at = known ? serverAt : now
            let keys = item.kind == .message ? accountDataKeys() : nil
            // Marked sent only with everything that follows from the answer, in one transaction.
            guard let settled = await outboxWrite("messages.settleSent", in: store, { db -> (removedEdit: ID16?, cleared: [ForgetTarget], chatGone: Bool) in
                var removedLinkClient: ID16?
                // Set when another device deleted the chat with this message in it.
                var clearedThrough: UInt64?
                let message = try item.message(in: db)
                if let message, item.kind == .message {
                    if item.content.audience == .account, let to = item.content.toAccount.flatMap(ID16.init(uuidString:)) {
                        // The account has its copy now, unless it was left out again (its key
                        // changed once more): the next Accept makes another. The copy's id stays,
                        // so its self copy here is still known.
                        let reached = !excluded.contains(to)
                        try db.execute(
                            sql: """
                                UPDATE message_exclusion SET delivered = ?, copy_seq = CASE WHEN ? THEN ? END,
                                  content = CASE WHEN ? THEN NULL ELSE content END
                                WHERE message_id = ? AND copy_client_id = ? AND contact_id = (SELECT id FROM contact WHERE account_id = ?)
                                """,
                            arguments: [reached, reached, Int64(seq), reached, message, item.clientID.bytes, to.uuidString]
                        )
                        // Edited while the copy was on its way: the copy gets the edit too.
                        if reached, seq > 0, let edited = try Row.fetchOne(
                            db, sql: "SELECT body, mentions FROM message WHERE id = ? AND kind IN (0, 1, 6) AND state != ? AND edited_at > ?",
                            arguments: [message, StoredMessageState.unsent.rawValue, Int64(item.createdAt)]
                        ), let body: String = edited["body"] {
                            let content = OutboxContent(
                                body: BodyEncoder.editText(target: item.clientID, text: body, ranges: StoredMentions.ranges(edited["mentions"], for: body)),
                                envelopeClass: EnvelopeClass.control.rawValue,
                                audience: .account, toAccount: to.uuidString
                            )
                            try Self.enqueue(
                                content, kind: .edit, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: item.conversationRow,
                                messageID: message, nowMs: now, in: db
                            )
                        }
                    } else {
                        try Self.noteExclusions(message: message, excluded: excluded, content: item.content, nowMs: now, in: db)
                    }
                }
                // An own edit the server took has its place: an older snapshot from another device
                // can no longer set the words back. An edit from another phone of the account that
                // came in meanwhile with a lower place set its words: this one is newer, and its
                // words come back.
                if let message, item.kind == .edit, seq > 0 {
                    let existing = try Row.fetchOne(
                        db, sql: "SELECT last_effect_seq, body, client_id FROM message WHERE id = ? AND state != ?",
                        arguments: [message, StoredMessageState.unsent.rawValue]
                    )
                    let effect: Int64? = existing?["last_effect_seq"]
                    if let effect, item.content.audience != .account, Int64(seq) > effect, try !Self.laterOwnEdit(message: message, after: item.createdAt, row: item.id, in: db),
                       case .editText(_, let text)? = try? Body.parse(item.content.body) {
                        let oldBody: String? = existing?["body"]
                        // The ranges keep the version they were checked at when the edit was made
                        // (a remote edit since may have replaced the row's); an edit queued without
                        // one uses the row's.
                        let checkedAt = try item.content.mentionVersion
                            ?? StoredMentions.version(String.fetchOne(db, sql: "SELECT mentions FROM message WHERE id = ?", arguments: [message]))
                        try db.execute(
                            sql: "UPDATE message SET body = ?, last_effect_seq = ?, mentions = ? WHERE id = ?",
                            arguments: [
                                text, Int64(seq),
                                StoredMentions.bind(
                                    MessageMentions.ranges(inBody: item.content.body).map { StoredMention(range: $0, named: true) }, to: text, version: checkedAt
                                ),
                                message,
                            ]
                        )
                        if Self.editRemovedLink(from: oldBody, to: text), let client = ID16(blob: existing?["client_id"] as Data?) {
                            removedLinkClient = client
                        }
                    } else {
                        try db.execute(sql: "UPDATE message SET last_effect_seq = max(last_effect_seq, ?) WHERE id = ?", arguments: [Int64(seq), message])
                    }
                }
                // An own reaction the server took has its place: one from another phone of the
                // account below it no longer replaces it. On a countdown, a 200 only records
                // `.sent(seq)`: the action stays pending until the self-copy lands in
                // `countdown_event`.
                if item.kind == .reaction {
                    if seq > 0 {
                        try db.execute(sql: "UPDATE reaction SET seq = max(seq, ?) WHERE client_id = ?", arguments: [Int64(seq), item.clientID.bytes])
                    }
                    if item.countdownActionLc != nil {
                        try CountdownActionStore.updateSentStateByClientID(
                            accountTag: accountTag,
                            clientID: item.clientID,
                            sentState: .sent(seq: seq),
                            in: db
                        )
                    }
                }
                // An own unsend the server took gives any countdown row its retract `seq` right
                // away, before the self-copy arrives.
                if let message, item.kind == .unsend, item.content.audience != .account, seq > 0 {
                    try db.execute(
                        sql: """
                            UPDATE countdown SET unsent_seq = CASE WHEN unsent_seq IS NULL OR unsent_seq > ? THEN ? ELSE unsent_seq END
                            WHERE message_id = ?
                            """,
                        arguments: [Int64(seq), Int64(seq), message]
                    )
                }
                if item.kind == .message, seq > 0, let own = ownAccount {
                    try Self.settleCountdownEvent(client: item.clientID, account: own, seq: seq, at: known ? serverAt : nil, in: db)
                }
                if let message, item.kind == .message, seq > 0 {
                    // Its own copy came first: the unsend is queued already, with that `seq`. A copy
                    // for someone the message left out has another client id, and its own unsend.
                    let placed = try db.int("SELECT 1 FROM message WHERE id = ? AND client_id = ? AND seq IS NOT NULL", [message, item.clientID.bytes]) != nil
                    try db.execute(
                        sql: "UPDATE message SET seq = coalesce(seq, ?), sort_key = CASE WHEN seq IS NULL THEN ? ELSE sort_key END, server_at = coalesce(server_at, ?), state = CASE WHEN state IN (0, 2) THEN 1 ELSE state END WHERE id = ?",
                        arguments: [Int64(seq), Int64(seq), known ? Int64(serverAt) : nil, message]
                    )
                    try Self.bumpConversation(item.conversationRow, seq: seq, unread: false, in: db)
                    try Self.keepSentAttachments(message: message, in: db)
                    if let through = try db.int("SELECT cleared_seq FROM conversation WHERE id = ?", [item.conversationRow]), Int64(seq) <= through {
                        clearedThrough = UInt64(through)
                    }
                    // Unsent while it was on its way: the unsend follows it now.
                    if !placed, try db.int("SELECT 1 FROM message WHERE id = ? AND state = ?", [message, StoredMessageState.unsent.rawValue]) != nil {
                        var content = OutboxContent(
                            body: BodyEncoder.unsend(target: item.clientID, targetSeq: seq), envelopeClass: EnvelopeClass.control.rawValue,
                            audience: .members, retractSeq: seq
                        )
                        // A countdown unsent on its way ends its Lock Screen cards too.
                        content.countdownChange = item.content.countdownStart.map { .init(key: $0.key, unsend: true) }
                        try Self.enqueue(
                            content, kind: .unsend, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: item.conversationRow,
                            messageID: message, nowMs: now, in: db
                        )
                    }
                }
                // A send that was held for an accept went: the accept came, even if its row never
                // reached this phone. (A request the other side deleted takes this send as its new
                // one; the next send held marks it again.) Past the cut-over the server taking a
                // send ends no wait: the connect's recheck asks for the accept's proof instead
                // (protocol §10A).
                if !needsProof {
                    try db.execute(
                        sql: """
                            UPDATE conversation SET outgoing_request = 0 WHERE id = ?
                              AND EXISTS (SELECT 1 FROM outbox WHERE \(OutboxItem.row) AND last_error = 'request_pending')
                            """,
                        arguments: item.rowArguments(after: item.conversationRow)
                    )
                }
                try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                if item.kind == .message, db.changesCount > 0 { try Self.dropUnanswered(item.clientID, answered: true, in: db) }
                // A body a block withdrew while it was on its way (`withdrawTeamBodies`) stays
                // refused, and so does one answered while Plain Team is blocked, or being blocked
                // here: the server drops it and may still say it took it.
                if toPlainTeam {
                    let removed = db.changesCount > 0
                    let blockedNow = try db.int("SELECT 1 FROM block WHERE account_id = ?", [item.content.toAccount ?? ""]) != nil
                    let state: Int64 = teamBlocking || blockedNow ? 2 : 1
                    let verb = removed ? "INSERT OR REPLACE" : "INSERT OR IGNORE"
                    try db.execute(
                        sql: "\(verb) INTO team_send (client_id, state, at, server_at) VALUES (?, ?, ?, ?)",
                        arguments: [item.clientID.bytes, state, Int64(now), known ? Int64(serverAt) : nil]
                    )
                }
                guard let clearedThrough else { return (removedLinkClient, [], false) }
                try Self.keepReplayKey(of: item, in: db)
                let cleared = try Self.applyClear(item.conversationRow, server: item.conversation, through: clearedThrough, late: true, in: db)
                try Self.noteForget(cleared, keys: keys, in: db)
                let state = try db.int("SELECT state FROM conversation WHERE id = ?", [item.conversationRow])
                return (removedLinkClient, cleared, state == StoredConversationState.deleted.rawValue)
            }) else { return false }
            if item.kind == .message, item.content.audience == .account, let to = item.content.toAccount.flatMap(ID16.init(uuidString:)), !excluded.contains(to) {
                // One reached them, so what a rest held back goes now.
                let isOwed = scope?.copyRests[to]?.isOwed == true
                endCopyRest(to)
                if isOwed { resendUnreached(to: to, isAsked: true) }
            }
            cleared = settled.cleared
            if settled.chatGone { dropUnsavedDraft(conversationID: item.conversation.uuidString, through: .max) }
            if let removed = settled.removedEdit {
                emit(.messagesCommitted(
                    conversationIDs: [item.conversation.uuidString],
                    removedMessages: Self.removedMessageUUIDs([item.conversation: [removed]])
                ))
            }
            // The first message of a new DM is the request the other side sees.
        case .retry, .noAnswer:
            let after: TimeInterval? = if case .retry(let asked) = outcome { asked } else { nil }
            var isNetwork = false
            var isBack = false
            let reach = scope?.reach, seen = reach?.mark
            if case .noAnswer = outcome {
                isNetwork = item.countdownActionLc == nil
                if let reach, let start = scope?.tryStart { isBack = reach.noAnswer(since: start) }
            }
            let age = Double(now - min(now, item.createdAt)) / 1000
            // "Not Delivered" only after a run of real tries: an item that waited while Plain was
            // closed gets its tries first. Countdown actions never end in outbox state 3 while
            // queued, which would strand every later one: they keep their identical sealed bundle
            // and retry until settled or dropped at the end.
            let tried = item.attempts + 1 >= FixedChoices.messagesOutboxBackoff.count
            if item.countdownActionLc == nil, after == nil, age >= FixedChoices.messagesOutboxGiveUpAfter, tried, item.kind != .receipt,
               item.lastError != OutboxItem.prekeyWait, item.lastError != OutboxItem.waited {
                guard await markFailed(item, error: "no_answer") else { return false }
            } else if item.kind == .receipt, age >= FixedChoices.messagesOutboxGiveUpAfter, tried {
                guard await outboxWrite("messages.dropOldReceipt", in: store, { db -> Void in
                    try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                }) != nil else { return false }
            } else {
                let wait: TimeInterval
                if let after {
                    wait = after
                } else if item.countdownActionLc != nil {
                    wait = Self.countdownOutboxDelay(attempts: item.attempts + 1)
                } else {
                    wait = Self.outboxDelay(attempts: item.attempts + 1)
                }
                var next = now + UInt64(wait * 1000)
                // The server came back while this try was still lost on the old connection.
                if isNetwork, isBack, item.lastError == nil || item.lastError == OutboxItem.noNetwork {
                    next = bringForward(item.clientID, from: next, now: now, spread: config.random()) ?? next
                }
                guard await outboxWrite("messages.outboxBackoff", in: store, { [next, isNetwork] db -> Void in
                    try db.execute(
                        sql: "UPDATE outbox SET attempts = attempts + 1, next_attempt_at = ?, last_error = iif(?, coalesce(last_error, ?), nullif(last_error, ?)) WHERE \(OutboxItem.row)",
                        arguments: item.rowArguments(after: Int64(next), isNetwork, OutboxItem.noNetwork, OutboxItem.noNetwork)
                    )
                    if let actionLc = item.countdownActionLc {
                        try CountdownActionStore.resetActionInFlightToQueued(
                            accountTag: accountTag,
                            lc: actionLc,
                            clientID: item.clientID,
                            in: db
                        )
                    }
                }) != nil else { return false }
                // It came back while the wait was being stored, and found nothing to bring forward.
                if isNetwork, let reach, let seen, reach.hasReturned(since: seen) { await serverReturned() }
                changed = false
            }
        case .waitForKey(let excluded):
            guard await outboxWrite("messages.waitForKey", in: store, { db -> Void in
                try Self.dropUnsent(item, nowMs: now, in: db)
                try db.execute(sql: "UPDATE outbox SET state = 0, bundle = NULL WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                if let actionLc = item.countdownActionLc {
                    try CountdownActionStore.resetActionInFlightToQueued(
                        accountTag: accountTag,
                        lc: actionLc,
                        clientID: item.clientID,
                        in: db
                    )
                }
                if let message = try item.message(in: db) {
                    try Self.noteExclusions(message: message, excluded: excluded, content: item.content, nowMs: now, in: db)
                }
            }) != nil else { return false }
        case .waitForFriend(let account):
            guard await outboxWrite("messages.waitForFriend", in: store, { db -> Void in
                try Self.dropUnsent(item, nowMs: now, in: db)
                try db.execute(
                    sql: "UPDATE outbox SET state = 1, bundle = NULL, attempts = 1, next_attempt_at = ?, last_error = ? WHERE \(OutboxItem.row)",
                    arguments: item.rowArguments(after: Int64(now + Self.awayLookDelay(1)), OutboxItem.prekeyWait)
                )
            }) != nil else { return false }
            friendWaitBegan(account)
        case .reachesNobody:
            // Only its place in the queue goes: a row that waited would hold the whole chat. Their later
            // copies of the chat go with it: one of them could find them back, and go before it.
            let to = item.content.toAccount
            guard await outboxWrite("messages.copyReachesNobody", in: store, { db -> Void in
                try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                try db.execute(
                    sql: """
                        DELETE FROM outbox WHERE id IN (
                          SELECT o.id FROM message_exclusion x JOIN message m ON m.id = x.message_id JOIN outbox o ON o.client_id = x.copy_client_id
                          WHERE x.contact_id = (SELECT id FROM contact WHERE account_id = ?) AND m.conversation_id = ?
                            AND m.sort_key > (SELECT sort_key FROM message WHERE id = ?) AND \(Self.neverSealed("o")))
                        """,
                    arguments: [to, item.conversationRow, item.messageID]
                )
            }) != nil else { return false }
            scope?.unreached = nil
            scope?.unreachedTries += 1
        case .waitForAccept:
            // The accept came while this was on its way: the refusal is older than it, so the item
            // goes again now.
            let acceptedMeanwhile = acceptsWhileSending.remove(item.conversation) != nil
            guard await outboxWrite("messages.waitForAccept", in: store, { db -> Void in
                // Held here before a new try of a bundle with no answer yet: others may have the
                // message, so the same bytes wait, and the unsend follows their `seq`.
                if item.state == .sealed, try Self.isUnsent(item, in: db) {
                    try db.execute(
                        sql: "UPDATE outbox SET attempts = attempts + 1, next_attempt_at = ?, last_error = nullif(last_error, '\(OutboxItem.noNetwork)') WHERE \(OutboxItem.row)",
                        arguments: item.rowArguments(after: Int64(now + UInt64(Self.outboxDelay(attempts: item.attempts + 1) * 1000)))
                    )
                    return
                }
                // Held, it would go when the accept comes.
                try Self.dropUnsent(item, nowMs: now, in: db)
                if let actionLc = item.countdownActionLc {
                    try CountdownActionStore.resetActionInFlightToQueued(
                        accountTag: accountTag,
                        lc: actionLc,
                        clientID: item.clientID,
                        in: db
                    )
                }
                if acceptedMeanwhile {
                    try db.execute(
                        sql: "UPDATE outbox SET state = 1, bundle = NULL, attempts = attempts + 1, next_attempt_at = ? WHERE \(OutboxItem.row)",
                        arguments: item.rowArguments(after: Int64(now))
                    )
                    return
                }
                // `last_error` marks it held for an accept, so each connect asks again
                // (`requeueUnanswered`).
                try db.execute(
                    sql: "UPDATE outbox SET state = 0, bundle = NULL, last_error = 'request_pending' WHERE \(OutboxItem.row)", arguments: item.rowArguments()
                )
                try db.execute(sql: "UPDATE conversation SET outgoing_request = 1 WHERE id = ?", arguments: [item.conversationRow])
            }) != nil else {
                // The accept that came meanwhile is still to be taken on the next try.
                if acceptedMeanwhile { acceptsWhileSending.insert(item.conversation) }
                return false
            }
        case .failed(let why):
            #if DEBUG
            // `-PlainTouchLog`: why the server refused a body to Plain Team.
            if toPlainTeam, ProcessInfo.processInfo.arguments.contains("-PlainTouchLog") {
                Logger(subsystem: "plain.touchlog", category: "outbox").notice("team body refused: \(String(describing: why), privacy: .public)")
            }
            #endif
            if item.kind == .receipt || item.kind == .control {
                guard await outboxWrite("messages.dropRefusedControl", in: store, { db -> Void in
                    try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                    if toPlainTeam {
                        try db.execute(sql: "INSERT OR REPLACE INTO team_send (client_id, state, at) VALUES (?, 2, ?)", arguments: [item.clientID.bytes, Int64(now)])
                    }
                }) != nil else { return false }
                // A refused change to a group's photo or name: whoever waits hears, and nothing of
                // the photo stays.
                if item.kind == .control { groupChangeRefused(item) }
                changed = false
            } else {
                guard await markFailed(item, error: why) else { return false }
            }
        case .unsent:
            guard await outboxWrite("messages.dropUnsent", in: store, { db -> Void in try Self.dropUnsent(item, nowMs: now, in: db) }) != nil else { return false }
        case .notStored:
            if let actionLc = item.countdownActionLc {
                let reset = await resetCountdownActionInFlight(item, actionLc: actionLc)
                if !reset { markNeedsCountdownInFlightReset(scheduleRetry: true) }
            }
            return false
        case .stop, .gone, .hold:
            if let actionLc = item.countdownActionLc {
                if case .hold(let writeFailure) = outcome, writeFailure {
                    // A write failure before the send left the row `.queued`, never `.inFlight`.
                } else {
                    let reset = await resetCountdownActionInFlight(item, actionLc: actionLc)
                    if !reset { markNeedsCountdownInFlightReset(scheduleRetry: true) }
                }
            }
            changed = false
        }
        if !cleared.isEmpty { await finishLateClear(cleared, conversation: item.conversation) }
        if changed {
            await publishAll()
            emit(.messagesChanged(conversationID: item.conversation.uuidString))
            // Its upload's progress stood until the message itself said how it ended.
            if item.kind == .message { emitTransfer(conversation: item.conversation.uuidString, message: item.clientID.uuidString, nil) }
            notifyCountdownDrained()
        }
        return true
    }

    /// Taken, refused or too old, it goes without a word: who still misses the message asks again.
    private func settleRepair(_ item: OutboxItem, _ outcome: SendOutcome, in store: SessionStore) async -> Bool {
        let now = nowMs
        var asked: TimeInterval?, isNetwork = false
        switch outcome {
        case .stop, .gone, .hold: return true
        case .notStored: return false
        case .retry(let after): asked = after
        case .noAnswer: isNetwork = true
        default:
            return await outboxWrite("messages.repairDone", in: store) { db -> Void in
                try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
            } != nil
        }
        let isOld = Double(now - min(now, item.createdAt)) / 1000 >= FixedChoices.messagesOutboxGiveUpAfter
            && item.attempts + 1 >= FixedChoices.messagesOutboxBackoff.count
        let next = Int64(now) + Int64((asked ?? Self.outboxDelay(attempts: item.attempts + 1)) * 1000)
        return await outboxWrite("messages.repairWaits", in: store) { [isNetwork] db -> Void in
            if isOld {
                try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                return
            }
            try db.execute(
                sql: "UPDATE outbox SET attempts = attempts + 1, next_attempt_at = ?, last_error = iif(?, ?, NULL) WHERE \(OutboxItem.row)",
                arguments: item.rowArguments(after: next, isNetwork, OutboxItem.noNetwork)
            )
        } != nil
    }

    /// What follows the transaction that removed a message with its deleted chat.
    private func finishLateClear(_ cleared: [ForgetTarget], conversation: ID16) async {
        emit(.messagesCommitted(
            conversationIDs: [conversation.uuidString], removedMessages: Self.removedMessageUUIDs([conversation: cleared.map(\.client)])
        ))
        notifyCountdownDeleteConversation()
        Task { await self.flushHistory() }
        await sweepAttachmentFiles()
        // The App Group holds only what the store names now.
        await writeTrustSnapshotIfNeeded(force: true)
    }

    /// A failure the next connect tries again by itself (`requeueUnanswered`): not final.
    nonisolated static func isRequeuedFailure(_ error: String) -> Bool {
        error == "no_answer" || error == "no_conversation"
    }

    /// Takes back an edit Plain Team's chat refused, and every later edit of the same message,
    /// which would be refused the same way. The edit is found by its tap (its client id's time is
    /// the `edited_at` its history row was written with), so a refusal never undoes another edit.
    /// The text, count and time of the edit before come back.
    nonisolated static func takeBackRefusedEdit(row: Int64, client: ID16, message: Int64?, in db: Database) throws {
        try db.execute(sql: "DELETE FROM outbox WHERE id = ? AND client_id = ?", arguments: [row, client.bytes])
        guard let message, let tapped = Identifiers.clientIDTimestamp(client) else { return }
        guard let edit = try Row.fetchOne(
            db,
            sql: "SELECT edit_index, body FROM message_edit WHERE message_id = ? AND edited_at = ? AND seq = 0 ORDER BY edit_index LIMIT 1",
            arguments: [message, Int64(clamping: tapped)]
        ) else { return }
        let index: Int64 = edit["edit_index"]
        let before: String? = edit["body"]
        // The edit before it, if any, is when the text last changed.
        let editedAt = try Int64.fetchOne(
            db, sql: "SELECT edited_at FROM message_edit WHERE message_id = ? AND edit_index = ?", arguments: [message, index - 1]
        )
        try db.execute(sql: "DELETE FROM message_edit WHERE message_id = ? AND edit_index >= ?", arguments: [message, index])
        try db.execute(sql: "DELETE FROM outbox WHERE message_id = ? AND kind = ?", arguments: [message, StoredOutboxKind.edit.rawValue])
        // The edit's mentions went with its text; the text before it shows without any (only a DM
        // refuses this way, and it has none).
        try db.execute(
            sql: "UPDATE message SET body = ?, edit_count = ?, edited_at = ?, mentions = NULL WHERE id = ?",
            arguments: [before, index, editedAt, message]
        )
    }

    /// A reaction refused for good leaves the chain of taps on its message: the row, if it still
    /// holds it, goes back to the reaction it replaced, and a later tap still on its way that would
    /// have put this one back puts that one back instead.
    nonisolated static func takeBackRefusedReaction(_ client: ID16, previous: OutboxContent.PreviousReaction?, message: Int64?, in db: Database) throws {
        if let previous {
            try db.execute(
                sql: "UPDATE reaction SET emoji = ?, client_id = ?, seq = ?, sent_at = ? WHERE client_id = ?",
                arguments: [previous.emoji, previous.clientID, previous.seq, previous.sentAt, client.bytes]
            )
        } else {
            try db.execute(sql: "DELETE FROM reaction WHERE client_id = ?", arguments: [client.bytes])
        }
        guard let message else { return }
        for row in try Row.fetchAll(
            db, sql: "SELECT id, content FROM outbox WHERE message_id = ? AND kind = ?", arguments: [message, StoredOutboxKind.reaction.rawValue]
        ) {
            guard var content = try? JSONDecoder().decode(OutboxContent.self, from: row["content"] as Data),
                  content.previousReaction?.clientID == client.bytes
            else { continue }
            content.previousReaction = previous
            guard let data = try? JSONEncoder().encode(content) else { continue }
            try db.execute(sql: "UPDATE outbox SET content = ? WHERE id = ?", arguments: [data, row["id"] as Int64])
        }
    }

    /// "Not Delivered". False when that could not be stored: the item stays as it was.
    private func markFailed(_ item: OutboxItem, error: String) async -> Bool {
        guard let store else { return true }
        let accountTag = currentSignedInCountdownAccountTag(ensureSecret: false)
        Self.log.error("outbox item failed: \(Self.publicCode(error), privacy: .public)")
        let now = nowMs
        return await outboxWrite("messages.markFailed", in: store) { db -> Void in
            if item.countdownActionLc != nil, error != "no_answer" {
                try CountdownActionStore.updateSentStateByClientID(
                    accountTag: accountTag,
                    clientID: item.clientID,
                    sentState: .refused,
                    in: db
                )
                try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                try db.execute(sql: "DELETE FROM reaction WHERE client_id = ?", arguments: [item.clientID.bytes])
                return
            }
            // A reaction refused for good has no Retry: it would stay on screen as if sent. It
            // goes, row and outbox item, only while the row still holds this tap. The reaction it
            // replaced, as the server had it, comes back.
            if item.kind == .reaction, !Self.isRequeuedFailure(error) {
                try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                try Self.takeBackRefusedReaction(item.clientID, previous: item.content.previousReaction, message: item.messageID, in: db)
                return
            }
            // An unsend whose message has no row here has nothing to show or to try again.
            if item.kind == .unsend, item.messageID == nil, !Self.isRequeuedFailure(error) {
                try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                return
            }
            // An edit Plain Team's chat refused can only fail again: it goes, and the text it
            // changed comes back.
            if item.kind == .edit, error == "plain_team" {
                try Self.takeBackRefusedEdit(row: item.id, client: item.clientID, message: item.message(in: db), in: db)
                return
            }
            // No answer is not a refusal: the identical bundle is what a retry resends (wire §14).
            try db.execute(
                sql: "UPDATE outbox SET state = 3, last_error = ?, bundle = CASE WHEN ? THEN bundle ELSE NULL END WHERE \(OutboxItem.row)",
                arguments: item.rowArguments(after: error, error == "no_answer")
            )
            if let actionLc = item.countdownActionLc {
                // `no_answer` leaves the action `.queued`, never `.refused`.
                try CountdownActionStore.resetActionInFlightToQueued(
                    accountTag: accountTag,
                    lc: actionLc,
                    clientID: item.clientID,
                    in: db
                )
            }
            if let message = try item.message(in: db), item.kind == .message {
                try db.execute(sql: "UPDATE message SET state = 2 WHERE id = ? AND state = 0", arguments: [message])
                // Unsent while it was on its way, and refused: nothing is left to keep. With no
                // answer the server may hold it: the bundle stays, goes again on the next connect
                // (`requeueUnanswered`), and the unsend follows its `seq`.
                if error != "no_answer" { try Self.dropUnsent(item, nowMs: now, in: db) }
            }
        } != nil
    }

    // MARK: Sealing (protocol §8 "Signing and sealing")

    /// `waitForPrekey`: a member none of whose devices has a usable prekey yet; tried again with
    /// fresh bundles, never failed for it.
    /// `noAnswer`: the network alone stopped it; `notNow`: the server failed or this device's store
    /// did.
    enum SealRefusal: Error { case notNow, serverWaits(AskedWait), noAnswer, cannotSend(String), waitForKey([ID16]), waitForPrekey, waitForFriend(ID16), reachesNobody, stopped }

    /// Who may get a group's `read` (`.others`): the members when it was queued, not blocked now. A
    /// store that cannot be read is tried again later.
    private func readAudience(_ content: OutboxContent) async throws -> Set<ID16> {
        let queued = Set((content.toAccounts ?? []).compactMap(ID16.init(uuidString:)))
        guard let blocked = try? await store?.read({ db in Set(try String.fetchAll(db, sql: "SELECT account_id FROM block")) }) else {
            throw SealRefusal.notNow
        }
        return queued.filter { !blocked.contains($0.uuidString) }
    }

    private func seal(_ item: OutboxItem, leaving: Set<ID16> = []) async throws -> Wire.BundleRequest {
        guard let own, let deviceKey else { throw SealRefusal.cannotSend("no_device") }
        guard let chain = await chain(of: item.conversation) else { throw SealRefusal.cannotSend("no_conversation") }
        if let refusal = chain.sendRefusal(for: own.account) {
            throw SealRefusal.cannotSend(refusal == .notMember ? "not_member" : "cannot_verify")
        }
        let state = chain.sendState
        if item.kind == .repair { return try await sealRepair(item, at: state, leaving: leaving, own: own, deviceKey: deviceKey) }
        let content = Self.sealedContent(item.content, kind: item.kind, at: state.hash)
        // A copy for an account a message left out (`resendExcluded`) goes to that account and to
        // this account's own devices, and names every other member excluded: the server takes
        // exactly every required device (wire §5 check 7).
        let copyTo = item.kind == .message && content.audience == .account ? content.toAccount.flatMap(ID16.init(uuidString:)) : nil
        // `.others`: the members it was queued for who still are, so one added after never learns
        // how far anyone read before they came, and nobody this account blocked.
        let allowed: Set<ID16>? = content.audience == .others ? try await readAudience(content) : nil
        let members: [ID16] = switch content.audience {
        case .everyone, .members: state.members.map(\.account)
        case .account: copyTo.map { [own.account, $0] } ?? [content.toAccount.flatMap(ID16.init(uuidString:))].compactMap { $0 }
        case .own: [own.account]
        case .others:
            // Unread: nobody (the item is dropped as cannot-send).
            allowed.map { allowed in state.members.map(\.account).filter { $0 != own.account && allowed.contains($0) } } ?? []
        }
        // A word about a group's photo or name for one account goes only to a member at the state
        // it is sealed at: someone removed since gets nothing (a photo's ref carries its key).
        if item.kind == .control, content.audience == .account, case .groupMeta? = try? Body.parse(content.body),
           !members.allSatisfy({ state.role(of: $0) != nil }) {
            throw SealRefusal.cannotSend("not_member")
        }
        let others = copyTo.map { to in state.members.map(\.account).filter { $0 != to && $0 != own.account } } ?? []
        // Fetched when unknown or older than an hour (a prekey window is a week): together,
        // bounded, and applied in member order.
        let now = nowMs
        var toRefresh: [ID16] = []
        for account in members {
            let fresh = offered[account].map { now - min(now, $0.at) < MessagesRules.hourMs } ?? false
            if trust[account] == nil { _ = await pin(of: account) }
            if trust[account] == nil || !fresh {
                toRefresh.append(account)
            }
        }
        if !toRefresh.isEmpty {
            let fetched = await fetchDevicesBatch(toRefresh) { scope?.startTry() }
            guard scope != nil else { throw SealRefusal.stopped }
            let isStored = await applyDevicesResponses(Self.answered(fetched)).isEmpty
            guard scope != nil else { throw SealRefusal.stopped }
            let serverFailed = !isStored || fetched.contains { if case .failure(.http) = $0.result { true } else { false } }
            for (account, result) in fetched {
                if case .failure(let error) = isStored ? result : result.flatMap({ _ in .failure(.notStored) }) {
                    if case .noLocalToken = error { throw SealRefusal.stopped }
                    if error.isUnknownOutcome {
                        if let asked = Self.namedWait(fetched) { throw SealRefusal.serverWaits(asked) }
                        throw item.lastError == OutboxItem.prekeyWait ? SealRefusal.waitForPrekey : serverFailed ? SealRefusal.notNow : SealRefusal.noAnswer
                    }
                    if account == own.account { throw SealRefusal.cannotSend(error.code ?? "own_list") }
                }
            }
        }
        // Plain Team only under the key the app ships: a body queued before its key changed never
        // goes to the new one, on any try.
        if let team = config.plainTeam, members.contains(team) {
            guard let anchor = config.plainTeamKey, trust[team]?.pinnedKey.raw == anchor else { throw SealRefusal.cannotSend("plain_team_key") }
        }
        func planned() -> Result<Audience, AudienceFailure> { planAudience(members: members, own: own.account, nowMs: now) }
        var plan = planned()
        if case .failure(let failure) = plan {
            let account: ID16 = switch failure { case .needList(let a), .needNewerList(let a): a }
            scope?.startTry()
            do { try await refreshDevices(account) } catch {
                if case .noLocalToken = error { throw SealRefusal.stopped }
                if case .transport = error { throw SealRefusal.noAnswer }
                if error.isUnknownOutcome { throw error.askedWait.map { SealRefusal.serverWaits($0) } ?? .notNow }
            }
            plan = planned()
        }
        guard case .success(var reach) = plan else { throw SealRefusal.cannotSend("no_keys") }
        if chain.kind == .dm, item.kind == .message, content.audience == .everyone, let peer = members.first(where: { $0 != own.account }) {
            // Nobody is left to take it: this account's own devices alone never make it look sent.
            if trust[peer]?.deleted == true { throw SealRefusal.cannotSend("account_deleted") }
            // No device of theirs can take it: their devices are read once more, unless this try
            // did, and then it waits for them, off the queue's path.
            func isHeld(_ a: Audience) -> Bool { a.away.contains(peer) || a.waiting.contains(peer) }
            if isHeld(reach), !toRefresh.contains(peer) {
                let fetched = await fetchDevicesBatch([peer])
                let isStored = await applyDevicesResponses(Self.answered(fetched)).isEmpty
                guard scope != nil else { throw SealRefusal.stopped }
                if case .failure(let error)? = fetched.first?.result {
                    if case .noLocalToken = error { throw SealRefusal.stopped }
                    if error.isUnknownOutcome { throw error.askedWait.map { SealRefusal.serverWaits($0) } ?? .waitForFriend(peer) }
                }
                guard isStored, case .success(let again) = planned() else { throw SealRefusal.waitForFriend(peer) }
                reach = again
                if trust[peer]?.deleted == true { throw SealRefusal.cannotSend("account_deleted") }
            }
            if isHeld(reach) { throw SealRefusal.waitForFriend(peer) }
        }
        // A member with no usable prekey: its bundles are fetched fresh once, then planned again;
        // still none, the send waits rather than leave that member out.
        if !reach.waiting.isEmpty {
            if item.lastError != OutboxItem.prekeyWait {
                // Kept with the row, so a relaunch or an offline try never ends the wait.
                _ = await store?.attempt("messages.prekeyWait") { db -> Void in
                    try db.execute(sql: "UPDATE outbox SET last_error = ? WHERE \(OutboxItem.row)", arguments: item.rowArguments(after: OutboxItem.prekeyWait))
                }
            }
            // Together (bounded), as the members' lists above.
            let fetched = await fetchDevicesBatch(reach.waiting)
            let isStored = await applyDevicesResponses(Self.answered(fetched)).isEmpty
            for (_, result) in fetched {
                guard case .failure(let error) = result else { continue }
                if case .noLocalToken = error { throw SealRefusal.stopped }
                // Offline while waiting: the wait's own backoff, never the give-up.
                if error.isUnknownOutcome { throw Self.namedWait(fetched).map { SealRefusal.serverWaits($0) } ?? .waitForPrekey }
            }
            guard isStored else { throw SealRefusal.waitForPrekey }
            guard scope != nil else { throw SealRefusal.stopped }
            guard case .success(let again) = planned() else { throw SealRefusal.cannotSend("no_keys") }
            reach = again
            // A copy never waits here: what waits holds the whole chat.
            if chain.kind == .group, let copyTo, reach.waiting.contains(copyTo) { throw SealRefusal.reachesNobody }
            if !reach.waiting.isEmpty { throw SealRefusal.waitForPrekey }
            if item.lastError == OutboxItem.prekeyWait {
                _ = await store?.attempt("messages.prekeyWaitEnds") { db -> Void in
                    try db.execute(sql: "UPDATE outbox SET last_error = NULL WHERE \(OutboxItem.row) AND last_error = ?", arguments: [item.id, item.clientID.bytes, OutboxItem.prekeyWait])
                }
            }
        }
        let leftOut = leaving.intersection(members).subtracting([own.account])
        let audience = Audience(
            targets: reach.targets.filter { !leftOut.contains($0.account) }, excluded: Array(Set(reach.excluded).union(leftOut)).sorted()
        )
        // A DM's message to someone whose identity change waits for Accept waits whole: nothing is
        // sent to only this account's own devices, and Accept sends it as it is.
        if chain.kind == .dm, content.audience == .everyone, !reach.excluded.isEmpty {
            throw SealRefusal.waitForKey(reach.excluded)
        }
        // Not a member any more, or this account's own devices alone would take the copy, and it
        // would count as delivered.
        if chain.kind == .group, let copyTo, !audience.excluded.contains(copyTo),
           state.role(of: copyTo) == nil || !audience.targets.contains(where: { $0.account == copyTo }) {
            throw SealRefusal.reachesNobody
        }
        guard !audience.targets.isEmpty else { throw SealRefusal.cannotSend("no_devices") }

        do {
            return try BundleSealer.seal(
                content, kind: item.kind, clientID: item.clientID, conversation: item.conversation, version: state.version, hash: state.hash,
                sender: .init(account: own.account, device: own.device, key: deviceKey), targets: audience.targets,
                excluded: content.audience == .everyone ? audience.excluded : copyTo != nil ? Array(Set(others + audience.excluded)).sorted() : []
            )
        } catch { throw SealRefusal.cannotSend(error.reason) }
    }

    /// A group name or photo describes the commit its envelope is sealed at (protocol §9
    /// `group_meta`): one queued before a membership change, or resealed after a 409, names the
    /// state it is sealed at now, or every recipient refuses it.
    ///
    /// An album's previews fit its body here too: a longer caption came since, or an older build
    /// left it too large to send.
    nonisolated static func sealedContent(_ content: OutboxContent, kind: StoredOutboxKind, at hash: Bytes32) -> OutboxContent {
        if kind == .message, content.body.count > MessagesRules.maxBodyBytes {
            var fitted = content
            fitted.body = BodyEncoder.fittingPreviews(content.body)
            return fitted
        }
        guard kind == .control, case .groupMeta(let commit, _)? = try? Body.parse(content.body), commit != hash,
              // The same body with the new commit: a name, or a photo with its ref.
              var object = (try? JSONSerialization.jsonObject(with: content.body)) as? [String: Any]
        else { return content }
        object["commit"] = Base64URL.encode(hash.raw)
        var rebound = content
        rebound.body = BodyEncoder.json(object)
        return rebound
    }

    // MARK: Enqueue

    /// The client id is not time-ordered (UUIDv7, `Identifiers`): the sealer refuses it
    /// (`bad_item`), so the item could never be sent.
    struct BadClientID: Error, Equatable { let clientID: String }

    /// In the caller's transaction. Throws `BadClientID`, with nothing written, for an id the
    /// sealer would refuse.
    nonisolated static func enqueue(
        _ content: OutboxContent, kind: StoredOutboxKind, clientID: ID16, conversationRow: Int64, messageID: Int64?, nowMs: UInt64,
        countdownActionLc: Int64? = nil, in db: Database
    ) throws {
        guard Identifiers.clientIDTimestamp(clientID) != nil else {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-PlainTouchLog") {
                Logger(subsystem: "plain.touchlog", category: "outbox").notice(
                    "outbox refused \(String(describing: kind), privacy: .public) \(clientID.uuidString, privacy: .public): client id not time-ordered"
                )
            }
            #endif
            throw BadClientID(clientID: clientID.uuidString)
        }
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO outbox (client_id, conversation_id, message_id, kind, content, state, next_attempt_at, created_at, countdown_action_lc)
                VALUES (?, ?, ?, ?, ?, 1, ?, ?, ?)
                """,
            arguments: [
                clientID.bytes, conversationRow, messageID, kind.rawValue, try JSONEncoder().encode(content),
                Int64(nowMs), Int64(nowMs), countdownActionLc,
            ]
        )
    }

    /// The connection is back: items that gave up for want of an answer try again with their stored
    /// bundle (the reseal rule), within a day of their send. So do items that failed because this
    /// device could not build the conversation's chain (`no_conversation`).
    func requeueUnanswered() async {
        guard let s = scope, let startStore = s.store else { return }
        let now = nowMs
        let since = Int64(now) - Int64(FixedChoices.messagesOutboxAutoRetryWithin * 1000)
        // Lost, the next connect moves them again.
        let (moved, cleared) = (await startStore.attempt("messages.requeueUnanswered") { db -> (Int, Set<String>) in
            // The day counts from the item's own tap. A message's is its `sent_at`; an edit, unsend
            // or reaction names another message, so its day is its client id's time (UUIDv7), which
            // a requeue never moves.
            let ids = try Row.fetchAll(
                db,
                sql: """
                    SELECT o.id, o.kind, o.client_id, o.countdown_action_lc, coalesce(m.sent_at, o.created_at) AS at FROM outbox o LEFT JOIN message m ON m.id = o.message_id
                    WHERE o.state = 3 AND o.last_error IN ('no_answer', 'no_conversation') AND o.kind != 4
                    """
            ).compactMap { r -> Int64? in
                let kind = StoredOutboxKind(rawValue: r["kind"])
                // A reaction a later tap replaced never goes again: it could win over that tap at
                // the server.
                if kind == .reaction, (r["countdown_action_lc"] as Int64?) == nil,
                   try db.int("SELECT 1 FROM reaction WHERE client_id = ?", [r["client_id"] as Data]) == nil {
                    try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [r["id"] as Int64])
                    return nil
                }
                let at: Int64
                if [.edit, .unsend, .reaction].contains(kind), let client = ID16(blob: r["client_id"] as Data),
                   let tapped = Identifiers.clientIDTimestamp(client) {
                    at = Int64(clamping: tapped)
                } else {
                    at = r["at"]
                }
                return at >= since ? r["id"] : nil
            }
            for id in ids {
                try db.execute(
                    sql: """
                        UPDATE outbox SET state = CASE WHEN bundle IS NULL THEN 1 ELSE 2 END, attempts = 0, next_attempt_at = ?, created_at = ?,
                          last_error = NULL WHERE id = ?
                        """,
                    arguments: [Int64(now), Int64(now), id]
                )
                try db.execute(sql: "UPDATE message SET state = 0 WHERE state = 2 AND id = (SELECT message_id FROM outbox WHERE id = ? AND kind = 0)", arguments: [id])
            }
            // Photos and files that stopped for want of a network go on from where they stopped,
            // and every transfer waiting on its ladder tries now. A failed item with
            // `request_pending` waits for the accept (`holdUpload`).
            var count = ids.count
            // Reactions an older build kept as refused for good: they go, as in `markFailed`.
            var cleared = Set<String>()
            for r in try Row.fetchAll(
                db,
                sql: """
                    SELECT o.id, o.client_id, c.server_id FROM outbox o JOIN conversation c ON c.id = o.conversation_id
                    WHERE o.state = 3 AND o.kind = ? AND o.countdown_action_lc IS NULL
                      AND coalesce(o.last_error, '') NOT IN ('no_answer', 'no_conversation')
                    """,
                arguments: [StoredOutboxKind.reaction.rawValue]
            ) {
                try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [r["id"] as Int64])
                try db.execute(sql: "DELETE FROM reaction WHERE client_id = ?", arguments: [r["client_id"] as Data])
                cleared.insert(r["server_id"])
            }
            // Edits Plain Team's chat refused that an older build only marked: taken back, as in
            // `markFailed`.
            for r in try Row.fetchAll(
                db,
                sql: """
                    SELECT o.id, o.client_id, o.message_id, c.server_id FROM outbox o JOIN conversation c ON c.id = o.conversation_id
                    WHERE o.state = 3 AND o.kind = ? AND o.last_error = 'plain_team' ORDER BY o.id
                    """,
                arguments: [StoredOutboxKind.edit.rawValue]
            ) {
                guard let client = ID16(blob: r["client_id"] as Data) else { continue }
                try Self.takeBackRefusedEdit(row: r["id"], client: client, message: r["message_id"], in: db)
                cleared.insert(r["server_id"])
            }
            for message in try Int64.fetchAll(
                db,
                sql: """
                    SELECT m.id FROM outbox o JOIN message m ON m.id = o.message_id
                    WHERE o.state = 3 AND o.kind = 0 AND o.last_error IN ('upload_no_answer', 'request_pending') AND m.sent_at >= ?
                    """,
                arguments: [since]
            ) {
                guard try Self.requeueUploads(message: message, byPerson: false, nowMs: now, in: db) else { continue }
                try db.execute(sql: "UPDATE message SET state = 0 WHERE id = ? AND state = 2", arguments: [message])
                count += 1
            }
            try db.execute(
                sql: "UPDATE attachment SET next_attempt_at = 0 WHERE next_attempt_at > 0 AND ((direction = 1 AND state IN (10, 11)) OR (auto = 1 AND state = 0))"
            )
            // Held for an accept: the server decides again at each connect. An accept this device
            // missed, or a request the other side deleted (the next message starts a new one, wire
            // §8), would otherwise hold the conversation's sends for good. Items without the mark
            // are the conversation's own while it waits for an accept. Each item let go carries the
            // mark, so its send ends the wait (`settle`). Countdown actions waiting on backoff (or
            // a state-3 `no_answer` row) retry at once, keeping any sealed bundle.
            try db.execute(
                sql: """
                    UPDATE outbox
                    SET state = CASE WHEN bundle IS NULL THEN 1 ELSE 2 END,
                        attempts = 0,
                        next_attempt_at = ?,
                        last_error = NULL
                    WHERE countdown_action_lc IS NOT NULL
                      AND (
                        (state IN (1, 2) AND next_attempt_at > ?)
                        OR (state = 3 AND last_error = 'no_answer')
                      )
                    """,
                arguments: [Int64(now), Int64(now)]
            )
            count += db.changesCount
            try db.execute(
                sql: """
                    UPDATE outbox SET state = 1, next_attempt_at = ?, last_error = 'request_pending' WHERE state = 0
                      AND (last_error = 'request_pending' OR conversation_id IN (SELECT id FROM conversation WHERE outgoing_request = 1))
                    """,
                arguments: [Int64(now)]
            )
            return (count + db.changesCount, cleared)
        }) ?? (0, [])
        guard s.live else { return }
        for conversation in cleared { emit(.messagesChanged(conversationID: conversation)) }
        kickTransfers()
        // Photos and files held the same way, and requests whose accept this device missed: off
        // this call, so the connect does not wait. Then the statements this device owes for accepts
        // made on it (protocol §10A).
        let key = s.key
        _ = Self.$bound.withValue(key) {
            Task {
                await self.recheckRequests()
                await self.sendOwedAccepts()
            }
        }
        let hadHoldRetry = s.countdownHoldRetryTask != nil || s.countdownHoldRetryOwed
        if hadHoldRetry {
            cancelCountdownHoldRetry(resetAttempts: true, clearObligation: false)
        }
        guard moved > 0 || hadHoldRetry else { return }
        if moved > 0 {
            await publishAll()
            guard s.live, let readStore = s.store, startStore.sameLease(readStore) else { return }
            for conversation in (try? await readStore.read({ db in try String.fetchAll(db, sql: "SELECT DISTINCT c.server_id FROM outbox o JOIN conversation c ON c.id = o.conversation_id WHERE o.state IN (1, 2)") })) ?? [] {
                emit(.messagesChanged(conversationID: conversation))
            }
        }
        if hadHoldRetry, s.draining {
            s.drainAgain = true
        }
        wakeOutbox()
    }

    func publishUnsent() async {
        guard let store else { return }
        let count = (try? await store.read { db in try db.int("SELECT count(*) FROM outbox WHERE kind = 0 AND state IN (0, 1, 2, 6)") } ?? 0) ?? 0
        emit(.unsentCount(Int(count)))
    }

    // MARK: Left out ("Not delivered to Ana", protocol §6 rule 2)

    /// Who a message send left out, with what was sent, in the send's transaction. The accounts it
    /// reached are delivered; a copy already made for an account stays as it is.
    nonisolated static func noteExclusions(message: Int64, excluded: [ID16], content: OutboxContent, nowMs: UInt64, in db: Database) throws {
        let contacts = try excluded.map { try db.contactID($0, nowMs: nowMs) }
        let marks = contacts.map { _ in "?" }.joined(separator: ",")
        try db.execute(
            sql: "UPDATE message_exclusion SET delivered = 1, content = NULL WHERE message_id = ? AND copy_client_id IS NULL"
                + (contacts.isEmpty ? "" : " AND contact_id NOT IN (\(marks))"),
            arguments: StatementArguments([message] + contacts)
        )
        let stored = try JSONEncoder().encode(content)
        for contact in contacts {
            try db.execute(
                sql: "INSERT OR IGNORE INTO message_exclusion (message_id, contact_id, content) VALUES (?, ?, ?)",
                arguments: [message, contact, stored]
            )
        }
    }

    /// At connect: copies still owed to accounts whose key this device took, made now. Idempotent.
    /// One that already found no device is not made again here: it waits for `resendUnreached`. What a
    /// rest held back (`mayTryAfterLook`) goes at once.
    func resendOwedExclusions() async {
        guard let store else { return }
        for (account, rest) in scope?.copyRests ?? [:] where rest.isOwed {
            endCopyRest(account)
            await retryUnreached(account, seen: nil, isAsked: true)
        }
        let accounts = (try? await store.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT c.account_id FROM message_exclusion x JOIN contact c ON c.id = x.contact_id
                    WHERE x.delivered = 0 AND x.content IS NOT NULL AND x.copy_client_id IS NULL AND c.state NOT IN (2, 3)
                      AND c.account_id NOT IN (SELECT account_id FROM block)
                    """
            )
        }) ?? []
        for account in accounts.compactMap(ID16.init(uuidString:)) {
            guard let t = await pin(of: account), t.state != .changed else { continue }
            await resendExcluded(to: account)
        }
    }

    /// Someone whom copies could not reach shows a device again: the copies are made anew. `seenAt`:
    /// when the server took what shows it, which counts only after the last try. One sign makes one
    /// try, so nothing repeats while they stay away.
    /// `isAsked`: their devices were just read, by a copy's own try too (`mayTryAfterLook`).
    func resendUnreached(to account: ID16, seenAt: UInt64? = nil, isAsked: Bool = false) {
        friendMayBeBack(account, isAsked ? .devices : .ask)
        guard let s = scope, account != s.own?.account, s.unreached.map({ $0[account] != nil }) ?? true else { return }
        let key = Self.bound ?? current.key
        // The try has this device's time, the sign the server's.
        let own = nowMs, server = sampledServerNowMs ?? own
        let seen = seenAt.map { $0 + own - min(server, $0 + own) }
        Task { [weak self] in
            guard let self else { return }
            await self.inSession(key) { await self.retryUnreached(account, seen: seen, isAsked: isAsked) }
        }
    }

    private func retryUnreached(_ account: ID16, seen: UInt64?, isAsked: Bool) async {
        guard let tried = await unreachedAccounts()[account], let s = scope, s.live, s.unreached?[account] != nil,
              seen.map({ $0 > tried }) ?? true
        else { return }
        if isAsked {
            guard await mayTryAfterLook(account, in: s), s.unreached?[account] != nil else { return }
        } else {
            endCopyRest(account)
        }
        s.unreached?[account] = nil
        // Their devices as known here say there is none.
        if seen != nil { s.offered[account] = nil }
        // An identity change that waits for Accept: the Accept makes them.
        guard await pin(of: account)?.state != .changed else { return }
        await resendExcluded(to: account)
    }

    /// A look at their devices is a sign only when it shows one that can take a copy, as known here. Each
    /// try looks again, so the next one from a look waits for its rest, whatever phone and server make of
    /// those devices: the rests between looks for a friend (`FixedChoices.messagesAwayLooks`).
    private func mayTryAfterLook(_ account: ID16, in s: AccountSession) async -> Bool {
        guard await isAway(account) == false, s.live else { return false }
        let now = nowMs
        // A clock set back never shortens a rest.
        if let rest = s.copyRests[account], now < rest.at { s.copyRests[account]?.at = now }
        if let rest = s.copyRests[account], now - rest.at < Self.awayLookDelay(rest.tries) {
            s.copyRests[account]?.isOwed = true
            if rest.end == nil { armCopyRest(account, for: Self.awayLookDelay(rest.tries) - (now - rest.at), in: s) }
            return false
        }
        let tries = s.copyRests[account]?.tries ?? 0
        endCopyRest(account)
        s.copyRests[account] = .init(tries: tries + 1, at: now)
        return true
    }

    private func armCopyRest(_ account: ID16, for wait: UInt64, in s: AccountSession) {
        // In the background nothing is sent: the next connect takes it (`resendOwedExclusions`).
        guard s.outboxTask != nil, active else { return }
        let key = s.key, sleep = config.sleep
        s.copyRests[account]?.end = Task { [weak self] in
            await sleep(Double(wait) / 1000)
            guard !Task.isCancelled, let self else { return }
            await self.inSession(key) { await self.copyRestEnded(account) }
        }
    }

    private func copyRestEnded(_ account: ID16) async {
        scope?.copyRests[account]?.end = nil
        await retryUnreached(account, seen: nil, isAsked: true)
    }

    private func endCopyRest(_ account: ID16) {
        scope?.copyRests.removeValue(forKey: account)?.end?.cancel()
    }

    private func unreachedAccounts() async -> [ID16: UInt64] {
        guard let s = scope, let store = s.store else { return [:] }
        while s.live, s.unreached == nil {
            let tries = s.unreachedTries
            guard let rows = try? await store.read({ db in
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT c.account_id, max(x.copy_client_id) AS copy FROM message_exclusion x JOIN contact c ON c.id = x.contact_id
                        WHERE x.delivered = 0 AND x.content IS NOT NULL AND x.copy_client_id IS NOT NULL AND x.copy_seq IS NULL
                          AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.client_id = x.copy_client_id)
                        GROUP BY c.account_id
                        """
                ).map { r in (account: ID16(uuidString: r["account_id"] as String), copy: ID16(r["copy"] as Data)) }
            }) else { return [:] }
            // A copy that failed to go during the read may be missing from it.
            guard s.unreachedTries == tries else { continue }
            var found = [ID16: UInt64]()
            for row in rows { if let account = row.account { found[account] = row.copy.flatMap(Identifiers.clientIDTimestamp) ?? 0 } }
            s.unreached = found
        }
        return s.unreached ?? [:]
    }

    /// The server cannot have what the `outbox` row `o` holds.
    private nonisolated static func neverSealed(_ o: String) -> String {
        """
        (\(o).state = 1 AND \(o).bundle IS NULL AND \(o).membership_version IS NULL
          AND NOT EXISTS (SELECT 1 FROM sent_record q WHERE q.client_id = \(o).client_id))
        """
    }

    /// Every copy `account` is owed and that is not in the outbox, in the chat's order. Later ones of the
    /// same chat that wait there and were never sealed are taken back and made again behind it. One that
    /// was sealed keeps its id and its place: the server may have it. A row taken back while the drain
    /// seals it is never posted: `storeBundle` no longer finds it.
    func resendExcluded(to account: ID16) async {
        guard let s = scope, let store = s.store else { return }
        let now = nowMs
        // Not stored: tried again after a rest, and at every connect (`resendOwedExclusions`).
        let done = await store.attempt("messages.resendExcluded") { db -> Void in
            // Past the resend window nothing more is copied: what was kept to copy goes.
            try db.execute(
                sql: "UPDATE message_exclusion SET content = NULL WHERE content IS NOT NULL AND message_id IN (SELECT id FROM message WHERE sent_at < ?)",
                arguments: [Int64(now - min(now, MessagesRules.resendRequestWindowMs))]
            )
            guard let contact = try db.int("SELECT id FROM contact WHERE account_id = ?", [account.uuidString]) else { return }
            try db.execute(
                sql: """
                    UPDATE outbox SET state = 1, next_attempt_at = ? WHERE state = 0 AND kind = 0
                      AND message_id IN (SELECT message_id FROM message_exclusion WHERE contact_id = ? AND delivered = 0)
                    """,
                arguments: [Int64(now), contact]
            )
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT x.message_id, x.content, m.conversation_id, m.state, m.kind, m.body, m.mentions, m.edit_count, m.sent_at, o.id AS waiting
                    FROM message_exclusion x JOIN message m ON m.id = x.message_id JOIN conversation v ON v.id = m.conversation_id
                      LEFT JOIN outbox o ON o.client_id = x.copy_client_id
                    WHERE x.contact_id = ?1 AND x.delivered = 0 AND m.seq IS NOT NULL
                      AND (v.kind = 0 OR EXISTS (
                        SELECT 1 FROM member g WHERE g.conversation_id = v.id AND g.contact_id = ?1 AND g.left_version IS NULL
                          AND NOT EXISTS (SELECT 1 FROM membership_change h
                            WHERE h.conversation_id = v.id AND h.version = g.joined_version AND h.received = 1 AND h.seq > m.seq)))
                      AND (x.copy_client_id IS NULL OR (x.copy_seq IS NULL AND (o.id IS NULL OR \(Self.neverSealed("o")))))
                    ORDER BY m.sort_key
                    """,
                arguments: [contact]
            )
            var chats = Set<Int64>()
            for r in rows {
                let chat: Int64 = r["conversation_id"], waiting: Int64? = r["waiting"]
                // Nothing before it is made again: it keeps its place.
                if waiting != nil, !chats.contains(chat) { continue }
                let sentAt = UInt64(r["sent_at"] as Int64)
                guard (r["state"] as Int64) != StoredMessageState.unsent.rawValue, now - min(now, sentAt) <= MessagesRules.resendRequestWindowMs,
                      let data = r["content"] as Data?, var copy = try? JSONDecoder().decode(OutboxContent.self, from: data)
                else { continue }
                copy.audience = .account
                copy.toAccount = account.uuidString
                copy.pingAccounts = copy.pingAccounts.filter { $0 == account.uuidString }
                // A copy under a new id is no countdown the server knows.
                copy.countdownStart = nil
                copy.countdownChange = nil
                // An edit made meanwhile: the copy carries the text as it is now.
                if Self.editableKinds.contains(r["kind"] as Int64), (r["edit_count"] as Int64) > 0, let body = r["body"] as String? {
                    let original = copy.body
                    let pinged = copy.pingAccounts
                    let fitted = BodyEncoder.fitting(StoredMentions.ranges(r["mentions"], for: body), text: body) { ranges in
                        BodyEncoder.replacingText(
                            in: original, with: body, mentions: BodyEncoder.handleIDs(ranges, in: body).filter { pinged.contains($0.uuidString) },
                            ranges: ranges
                        )
                    }
                    copy.body = fitted.body
                    // A mention edited away pings nobody.
                    let still = Set(BodyEncoder.ids(fitted.ranges).map(\.uuidString))
                    copy.pingAccounts = copy.pingAccounts.filter(still.contains)
                }
                if let waiting { try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [waiting]) }
                chats.insert(chat)
                let client = Identifiers.makeClientID(nowMs: now)
                let message: Int64 = r["message_id"]
                try Self.enqueue(copy, kind: .message, clientID: client, conversationRow: chat, messageID: message, nowMs: now, in: db)
                try db.execute(
                    sql: "UPDATE message_exclusion SET copy_client_id = ? WHERE message_id = ? AND contact_id = ?",
                    arguments: [client.bytes, message, contact]
                )
            }
        }
        if done == nil, s.live {
            let key = Self.bound ?? current.key
            Task { [weak self, sleep = config.sleep] in
                await sleep(FixedChoices.messagesWriteRetryDelay)
                guard let self else { return }
                await self.inSession(key) { await self.resendExcluded(to: account) }
            }
        }
        if s.live { wakeOutbox() }
    }

    /// An unsend or an edit also reaches the copies made for accounts the message left out: each
    /// copy is its own message on that account's devices.
    nonisolated static func followCopies(
        of message: Int64, conversationRow: Int64, kind: StoredOutboxKind, editedText: String? = nil, editedRanges: [MentionRange] = [],
        nowMs: UInt64, in db: Database,
        body: (_ copy: ID16, _ copySeq: UInt64) -> (body: Data, retractSeq: UInt64?)
    ) throws {
        // A copy not sealed yet: an unsend takes it back; an edit sends the copy with the new text.
        if kind == .unsend {
            try db.execute(sql: "DELETE FROM outbox WHERE message_id = ? AND kind = 0 AND state IN (0, 1, 3)", arguments: [message])
            try db.execute(sql: "UPDATE message_exclusion SET delivered = 1 WHERE message_id = ?", arguments: [message])
        } else if let editedText {
            for r in try Row.fetchAll(db, sql: "SELECT id, content FROM outbox WHERE message_id = ? AND kind = 0 AND state IN (0, 1)", arguments: [message]) {
                guard var copy = try? JSONDecoder().decode(OutboxContent.self, from: r["content"] as Data), copy.audience == .account else { continue }
                let original = copy.body
                let pinged = copy.pingAccounts
                let fitted = BodyEncoder.fitting(editedRanges, text: editedText) { ranges in
                    BodyEncoder.replacingText(
                        in: original, with: editedText,
                        mentions: BodyEncoder.handleIDs(ranges, in: editedText).filter { pinged.contains($0.uuidString) }, ranges: ranges
                    )
                }
                copy.body = fitted.body
                let still = Set(BodyEncoder.ids(fitted.ranges).map(\.uuidString))
                copy.pingAccounts = copy.pingAccounts.filter(still.contains)
                try db.execute(sql: "UPDATE outbox SET content = ? WHERE id = ?", arguments: [try JSONEncoder().encode(copy), r["id"] as Int64])
            }
        }
        let copies = try Row.fetchAll(
            db,
            sql: """
                SELECT x.copy_client_id, x.copy_seq, c.account_id FROM message_exclusion x JOIN contact c ON c.id = x.contact_id
                WHERE x.message_id = ? AND x.delivered = 1 AND x.copy_client_id IS NOT NULL AND x.copy_seq IS NOT NULL
                """,
            arguments: [message]
        )
        for r in copies {
            guard let copy = ID16(blob: r["copy_client_id"] as Data) else { continue }
            let made = body(copy, UInt64(r["copy_seq"] as Int64))
            let content = OutboxContent(
                body: made.body, envelopeClass: EnvelopeClass.control.rawValue, audience: .account, toAccount: r["account_id"],
                retractSeq: made.retractSeq
            )
            try enqueue(content, kind: kind, clientID: Identifiers.makeClientID(nowMs: nowMs), conversationRow: conversationRow, messageID: message, nowMs: nowMs, in: db)
        }
    }

    // MARK: Conversations

    /// On the server (a signed create commit, protocol §10) and locally. An existing one on the
    /// server is adopted after its commit verifies.
    @discardableResult
    /// - Parameter asksFirst: an Add: a DM this call creates fresh is one the other side has never
    ///   accepted, so it lists at once as a request this account sent ("Requested"), until their
    ///   `request_accepted` row. The caller sends the request's one message.
    func createDM(with peer: ID16, replacing: Bool = false, asksFirst: Bool = false) async throws -> ID16 {
        guard let s = scope, let own = s.own, let deviceKey = s.deviceKey, let startStore = s.store else { throw MessagesError.notSignedIn }
        let conversation = Identifiers.dmConversationID(own.account, peer)
        if !replacing, let row = try await startStore.read({ db in try db.conversationRowID(conversation) }), await chain(of: conversation) != nil {
            // A DM deleted here and started again comes back, empty of what was deleted: kept
            // deleted, it would never list and the chat never open.
            let revived: Bool
            do {
                revived = try await startStore.write("messages.reopenDM") { db -> Bool in
                    try db.execute(sql: "UPDATE conversation SET state = 0 WHERE id = ? AND state = 3", arguments: [row])
                    return db.changesCount > 0
                }
            } catch { throw surfaced(error) }
            if revived { await publishAll() }
            return conversation
        }
        // The other side must have keys before anything can be sealed to it.
        if await pin(of: peer) == nil {
            do { try await refreshDevices(peer) } catch { throw surfaced(error) }
            try s.checkLive()
            guard s.trust[peer] != nil else { throw MessagesError.notFound }
        }
        try s.checkLive()
        let now = nowMs
        let commit = try Commit(
            conversationID: conversation, kind: .dm, predVersion: 0, predHash: .zero, op: .create, actorAccount: own.account,
            actorDevice: own.device, issuedAt: now, targets: [],
            members: [Member(account: own.account, role: .admin), Member(account: peer, role: .admin)]
        )
        let mine = try SignedCommit(signing: commit, with: deviceKey)
        var signed = mine
        var actorKey = deviceKey.publicKey
        var fresh = true
        do {
            try await authed { token throws(APIError) in
                try await self.api.run("POST", "/v1/conversations/\(conversation.uuidString)/commits", token: token, body: Wire.CommitRequest(mine))
            }
        } catch let error as APIError {
            // The DM exists: its version 1 commit comes back and becomes the base (wire §5).
            guard error.code == "exists", let existing = try? error.wire?.existingCommit() else { throw surfaced(error) }
            fresh = false
            await loadPins([existing.commit.actorAccount])
            try s.checkLive()
            guard let key = historicalKey(existing.commit.actorAccount, existing.commit.actorDevice) else { throw MessagesError.notAllowed }
            signed = existing
            actorKey = key
        }
        try s.checkLive()
        guard let writeStore = s.store, startStore.sameLease(writeStore) else { throw MessagesError.notSignedIn }
        guard let chain = MembershipChain(created: signed, actorKey: actorKey) else { throw MessagesError.notAllowed }
        let account = own.account
        let sessionKey = s.key
        // A DM this account made waits from its first row here, until what the server says of it is
        // judged below (protocol §10A): nothing is told to its other member meanwhile, and a quit
        // in between leaves it waiting, for the connect's recheck.
        let judged = !replacing && signed.commit.actorAccount == account
        // The chain counts once it is stored; a failed write leaves the DM to be made again (the
        // server answers `exists` and its commit is adopted).
        do { try await writeStore.write("messages.createDM") { db -> Void in
            try self.insertConversation(chain, state: .active, mutedUntil: nil, generation: nil, in: db, nowMs: now, own: account, sessionKey: sessionKey)
            // One the account deleted on another phone starts past the delete, as it would there.
            try Self.startPastDeletes(conversation, in: db)
            // Creating a DM accepts the other side (wire §8).
            try db.execute(sql: "UPDATE contact SET state = 1 WHERE account_id = ? AND state = 0", arguments: [peer.uuidString])
            try db.execute(sql: "UPDATE conversation SET state = 0 WHERE server_id = ? AND state IN (1, 3)", arguments: [conversation.uuidString])
            if judged {
                try db.execute(
                    sql: "UPDATE conversation AS c SET outgoing_request = 1 WHERE c.server_id = ? AND c.accept_proven = 0 AND NOT \(Self.peerWroteSQL)",
                    arguments: [conversation.uuidString]
                )
            }
        } } catch { throw surfaced(error) }
        try s.checkLive()
        s.chains[conversation] = chain
        // A DM made here is a request this account sent until the other side accepts (wire §8): the
        // server's member state says so. An older server answers "accepted" with no generation: an
        // Add then knows it asked. A DM adopted from the server asks too, and this account's name
        // waits for their accept (`sendProfileIfNeeded`).
        s.acceptsWhileCreating.remove(conversation)
        let info: Wire.ConversationResponse? = try? await authed { token throws(APIError) in
            try await self.api.call("GET", "/v1/conversations/\(conversation.uuidString)", token: token)
        }
        try s.checkLive()
        let them = info?.members.first { $0.accountID == peer }
        let theirs = them?.state
        var asked = theirs == .request || (fresh && asksFirst && theirs == .accepted && info?.generation == nil)
        // It ends only when the other member's device proves the accept (protocol §10A): "accepted"
        // here is the server's word. A statement that does not hold is never an accept; none at all
        // ends the wait set above only before the cut-over.
        var proved = false
        if !asked, judged {
            switch await judgeAccept(them?.proof, conversation: conversation, peer: peer) {
            case .proven: proved = true
            case .refused: asked = true
            case .bare: asked = acceptNeedsProof()
            }
        }
        try s.checkLive()
        guard let judgeStore = s.store, startStore.sameLease(judgeStore) else { throw MessagesError.notSignedIn }
        // Their accept may have landed while this waited: it wins (it was judged where it came).
        let waits = asked && !s.acceptsWhileCreating.contains(conversation)
        let kept = proved, ends = judged && !asked
        // Lost, the DM keeps waiting as stored above, and the connect's recheck asks again.
        await judgeStore.attempt("messages.judgeDM") { db -> Void in
            // The statement that held is kept.
            if kept { try db.execute(sql: "UPDATE conversation SET accept_proven = 1 WHERE server_id = ?", arguments: [conversation.uuidString]) }
            if waits {
                try db.execute(sql: "UPDATE conversation SET outgoing_request = 1 WHERE server_id = ?", arguments: [conversation.uuidString])
            } else if ends {
                // Proved, or the server's word while that still counts: the wait ends, unless
                // something of this account's was held meanwhile (the server refused it: a request
                // after all).
                try db.execute(
                    sql: """
                        UPDATE conversation SET outgoing_request = 0 WHERE server_id = ? AND NOT EXISTS (
                            SELECT 1 FROM outbox o WHERE o.conversation_id = conversation.id AND o.last_error IN ('request_pending', ?))
                        """,
                    arguments: [conversation.uuidString, Self.uploadHeld]
                )
            }
        }
        s.acceptsWhileCreating.remove(conversation)
        await publishAll()
        return conversation
    }
}
