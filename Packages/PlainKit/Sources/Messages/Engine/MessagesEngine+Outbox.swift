import BrowserCore
import Foundation
#if DEBUG
import OSLog
#endif
import MessagesCore
import PlainSQLite

// The outbox (docs/messages-storage.md §6 "Sending"; docs/messages-api.md §5, §14): every send
// is a stored item first, sealed per recipient device, posted, and retried by itself until the
// server's answer is known.
extension MessagesEngine {
    func wakeOutbox() { outboxWake?.yield() }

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
        /// The `countdown_action.lc` linked to this outbox row when it is a countdown reaction.
        var countdownActionLc: Int64? = nil
        /// The client id of `messageID`'s message when the item was read (see `stillHeld`).
        let messageClient: Data?
        /// `outbox.last_error` when the item was read: `prekey_wait` marks a send waiting for a
        /// member's usable prekey, which never gives up for it (kept across a relaunch).
        var lastError: String? = nil
        /// `outbox.content` as read: a bundle sealed from it is stored only while the row still
        /// holds it (a card's picture ref written during the seal wins, `storeBundle`).
        var contentData: Data? = nil
        static let prekeyWait = "prekey_wait"

        /// SQLite gives a deleted row's number to the next row inserted. An item removed while it
        /// was being sealed or posted (an unsend before it left, a deleted chat) must never touch
        /// the outbox row or message that took its number, so every write names the row by its
        /// number and its client id, which is never reused.
        static let row = "id = ? AND client_id = ?"
        /// `values`, then the row's number and client id for `row`.
        func rowArguments(after values: (any DatabaseValueConvertible)?...) -> StatementArguments {
            StatementArguments(values + [id, clientID.bytes])
        }

        /// `messageID` when it is still the message this item was read with.
        func message(in db: Database) throws -> Int64? {
            guard let messageID, let messageClient else { return nil }
            return try db.int("SELECT 1 FROM message WHERE id = ? AND client_id = ?", [messageID, messageClient]) == nil ? nil : messageID
        }
    }

    /// The outbox wait for the nth attempt without an answer.
    nonisolated static func outboxDelay(attempts: Int) -> TimeInterval {
        let ladder = FixedChoices.messagesOutboxBackoff
        return ladder[min(max(attempts, 1), ladder.count) - 1]
    }

    /// Bounded backoff wait for the nth unknown-outcome retry of a countdown action outbox item (F2).
    nonisolated static func countdownOutboxDelay(attempts: Int) -> TimeInterval {
        let ladder = CountdownChoices.countdownOutboxRetryBackoff
        return ladder[min(max(attempts, 1), ladder.count) - 1]
    }

    func runOutbox(_ signal: AsyncStream<Void>) async {
        for await _ in signal {
            if Task.isCancelled { return }
            await drainOutbox()
        }
    }

    /// Sends what is due now, outside the loop that runs while Plain is active: an inline reply
    /// from a notification, with Plain in the background or not running (notifications §5).
    /// Returns once nothing due is left or `seconds` have passed; true when no own message is
    /// still on its way.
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
            // Cold background launch with a due countdown action and no ServerTime sample yet (G2, F3):
            // one bounded queue read samples `ServerTime` from the response's `Date` header so the
            // outbox can dispatch on an engine that was never active.
            if sampledServerNowMs == nil {
                let hasCountdownDue = await hasDueCountdownActions()
                if hasCountdownDue, ContinuousClock.now < deadline, !Task.isCancelled {
                    _ = await drainQueue()
                }
            }
            // The drain runs beside the wait, so the deadline bounds the wait even when a send is
            // slow; at the deadline it is cancelled (an item cut off mid-send stays in the outbox).
            let drain = Task { [weak self] in
                while !Task.isCancelled {
                    // A drain already running (the active loop's) is asked to look again instead.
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

    /// Own messages and reactions (a countdown answer from a notification) that are due or on
    /// their way (not held for an accept, not failed).
    private func dueMessages() async -> Int64 {
        guard let store else { return 0 }
        return (try? await store.read { db in try db.int("SELECT count(*) FROM outbox WHERE kind IN (0, 3) AND state IN (1, 2)") } ?? 0) ?? 0
    }

    private func hasDueCountdownActions() async -> Bool {
        guard let store else { return false }
        return (try? await store.read { db in
            try db.int("SELECT 1 FROM outbox WHERE countdown_action_lc IS NOT NULL AND state IN (1, 2) LIMIT 1") != nil
        }) ?? false
    }

    /// Sends what is due, oldest first. One item at a time: a conversation's order is its
    /// messages' order. One drain runs at a time; a call while one runs makes it look again.
    private func drainOutbox() async {
        // Photos and files go up before their message can (state 0 waits for them).
        kickTransfers()
        if outboxResting { return }
        if draining {
            drainAgain = true
            return
        }
        draining = true
        defer { draining = false }
        repeat {
            drainAgain = false
            await drainDue()
        } while drainAgain && !outboxResting && !Task.isCancelled
        // Cut off with a request waiting: the loop takes it (after the rest, if one began).
        if drainAgain, !outboxResting { wakeOutbox() }
    }

    private func drainDue() async {
        var skipCountdownActions = false
        defer {
            if let s = scope, s.live, s.countdownHoldRetryOwed, !s.drainAgain {
                armCountdownHoldRetryIfNeeded(in: s)
            }
        }
        while !Task.isCancelled, let store, token != nil, session?.enrolled == true {
            let now = nowMs
            let sampledNow = sampledServerNowMs
            let accountTag = currentSignedInCountdownAccountTag(ensureSecret: false)
            let skipCountdown = skipCountdownActions
            let due = try? await store.read { db -> (item: OutboxItem?, next: Int64?, waitingForClockSample: Bool, hasPendingCountdown: Bool) in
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
                          AND NOT EXISTS (
                            SELECT 1 FROM outbox e
                            WHERE e.conversation_id = o.conversation_id AND e.id < o.id
                              AND e.countdown_action_lc IS NULL
                              AND (e.state IN (0, 1, 2) OR (e.state = 6 AND o.kind = 0))
                              AND e.kind IN (0, 1, 2, 3) AND o.kind IN (0, 1, 2, 3)
                          )
                        ORDER BY o.id LIMIT 1
                        """,
                    arguments: [Int64(now), allowedCountdownLc, allowedCountdownLc]
                )
                // A message whose photos are still going up (state 6) holds the messages after it,
                // so the conversation keeps its order; a reaction, edit or unsend goes past it.
                // Countdown action rows are ordered strictly by `lc` per account behind the sampled
                // clock gate (`CountdownOrder.nextDispatchableAction`), so they never block regular
                // messages and a promoted lower-`lc` action is never deadlocked by a higher-`lc`
                // action with a smaller `outbox.id`.
                let next = try db.int(
                    """
                    SELECT min(next_attempt_at) FROM outbox
                    WHERE state IN (1, 2) AND next_attempt_at > ?
                      AND (countdown_action_lc IS NULL OR (? IS NOT NULL AND countdown_action_lc = ?))
                    """,
                    [Int64(now), allowedCountdownLc, allowedCountdownLc]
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
                // Nothing due now: come back when the earliest wait ends.
                // Only the active loop is woken; a background send waits in `sendDueNow`.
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
            acceptsWhileSending.remove(item.conversation)
            let outcome = await deliver(item)
            let settled = await settle(item, outcome)
            if case .stop = outcome { return }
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
            // The answer could not be stored (a full disk, an I/O error): the item stays as it was
            // and the loop rests instead of sending it again at once. A bundle the server took
            // answers `id_reused` on the next try, and that answer is stored then; the message
            // shows as still sending meanwhile, never as sent.
            guard settled else {
                if let actionLc = item.countdownActionLc {
                    let reset = await resetCountdownActionInFlight(item, actionLc: actionLc)
                    if !reset { markNeedsCountdownInFlightReset(scheduleRetry: true) }
                }
                retryOutboxAfterWriteFailure()
                return
            }
        }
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

    /// The outbox rests for `messagesWriteRetryDelay` (`outboxResting`), then looks again once.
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

    /// Marks the obligation to reset stale `.inFlight` countdown actions to `.queued` and schedules
    /// a bounded-backoff retry (F16).
    func markNeedsCountdownInFlightReset(scheduleRetry: Bool = true) {
        needsCountdownInFlightReset = true
        if scheduleRetry {
            scheduleCountdownInFlightResetRetry()
        }
    }

    /// Attempts to clear `needsCountdownInFlightReset` by running `resetInFlightToQueued`.
    /// Clears the flag ONLY after a successful write (F16); on failure, keeps the obligation and
    /// schedules bounded-backoff retries while within `CountdownChoices.inFlightResetRetryBackoff`.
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

    /// Marks a write-failure hold retry as owed and schedules one bounded-backoff outbox wake
    /// after a transient store write failure held a countdown action (`checkCountdownDispatch` /
    /// `markCountdownActionInFlight`), using `CountdownChoices.countdownOutboxRetryBackoff` and
    /// `config.sleep`.
    func scheduleCountdownHoldRetry() {
        guard let s = scope, s.live else { return }
        s.countdownHoldRetryOwed = true
        armCountdownHoldRetryIfNeeded(in: s)
    }

    func armCountdownHoldRetryIfOwed() {
        guard let s = scope, s.live, s.countdownHoldRetryOwed else { return }
        armCountdownHoldRetryIfNeeded(in: s)
    }

    /// Schedules the single backoff timer for an owed countdown hold retry when the active outbox
    /// loop can receive wakes (not inactive, `outboxWake != nil`, not resting, no task running).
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
        // Always clear the task handle for the matching live `(key, run)` — including on
        // cancellation or sign-out quarantine — so a finished or cancelled task can never leave a
        // stale non-nil `countdownHoldRetryTask` blocking future retries. A stale run or retired
        // session leaves any successor task untouched.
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
            // Keep `countdownHoldRetryOwed == true` so `startLoops`, `endOutboxRest`, or the next
            // active drain wakes or re-arms instead of dropping the retry.
            return
        }
        if s.draining {
            // A drain is already running (e.g. inside `drainDue` with `skipCountdownActions == true`
            // or driven by `sendDueNow`): request a fresh drain pass without buffering a duplicate
            // outbox wake that would bypass the next backoff delay on repeated failure.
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
        /// whole, under its own id, and goes when the change is accepted (review M3).
        case waitForKey([ID16])
        /// No answer, or the server asked for a wait: try again after it.
        case retry(after: TimeInterval?)
        /// The other side has not accepted the request: hold until it does.
        case waitForAccept
        /// "Not Delivered".
        case failed(String)
        /// The session ended or the app must update: the loop stops, the item stays.
        case stop
        /// The item left the outbox while it was being sealed: nothing was posted.
        case gone
        /// The sealed bundle could not be stored: nothing was posted, the item stays as it was.
        case notStored
        /// A countdown action is held until server time is sampled, an earlier barrier clears, or
        /// a transient store write failure (`writeFailure == true`) retries after bounded backoff.
        case hold(writeFailure: Bool = false)
    }

    /// Seals (or takes the stored bundle) and posts one item, following api §14's actions.
    /// The only place an outbox item is posted from, and `mayPost` is asked before every post.
    private func deliver(_ item: OutboxItem) async -> SendOutcome {
        guard let s = scope, let token = s.token else { return .stop }
        // An item with no answer yet resends the identical stored bundle (the reseal rule).
        var bundle: Wire.BundleRequest? = item.state == .sealed ? item.bundle.flatMap { try? Wire.decode(Wire.BundleRequest.self, from: $0) } : nil
        // Plain Team takes no messages, on any try (Codex r37, r38): a message (text, photo, video
        // or file), an edit or a reaction queued in its DM before this app knew the DM as Plain
        // Team's, sealed or not, or sent again with Retry, never goes to it. Only its control
        // bodies go (design §2.1, §18); an unsend carries ids alone. A store that cannot be read
        // is tried again later, as when offline.
        if [.message, .edit, .reaction].contains(item.kind), let team = config.plainTeam {
            let row = item.conversationRow
            guard let isTeam = try? await store?.read({ db in try Self.isTeamChat(row, team: team, in: db) }) else {
                return .retry(after: nil)
            }
            if isTeam { return .failed("plain_team") }
        }
        // A question for Plain Team's cloud that waited past its expiry (no network meanwhile)
        // never goes: the chat showed the phone's answer long ago, and an answer now is of no use
        // (lead, 2026-12-16). Sealed or not: one that reached the server late is dropped there too
        // (Plain Team refuses a question past its expiry), so nothing is lost by dropping it here.
        if item.kind == .control, let team = config.plainTeam, item.content.toAccount == team.uuidString,
           Self.isExpiredTeamQuestion(item.content.body, nowSeconds: nowMs / 1000) {
            // Removed as a refused control body is, and marked not sent.
            return .failed("team_q_expired")
        }
        if let actionLc = item.countdownActionLc {
            // Sampled-clock gate (G2): never dispatch a countdown action without a server time sample.
            guard sampledServerNowMs != nil else { return .hold() }
            // A countdown action that never left before its countdown stopped is marked `.dropped`
            // and never sent (§14 T24, R11). One already sealed may have reached the server: it
            // retries identically (api §14).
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
        // Accounts this send leaves out after the server showed a list this device refuses (a
        // server that is behind, a fork) or a key change: api §14 `devices_changed`.
        var leftOut = Set<ID16>()
        for _ in 0..<4 {
            guard s.live, s.token == token else { return .stop }
            if bundle == nil {
                do { bundle = try await seal(item, leaving: leftOut) } catch let refusal as SealRefusal {
                    switch refusal {
                    case .offline: return .retry(after: nil)
                    case .cannotSend(let why): return .failed(why)
                    case .waitForKey(let accounts): return .waitForKey(accounts)
                    // An explicit wait: the item keeps its "Sending" and never gives up for it.
                    case .waitForPrekey: return .retry(after: Self.outboxDelay(attempts: item.attempts + 1))
                    case .stopped: return .stop
                    }
                } catch { return .failed("seal") }
                // Countdowns tier B: the metadata rides beside the envelopes, outside the hash.
                bundle?.countdown = item.content.countdownStart
                bundle?.countdownChange = item.content.countdownChange
                guard s.live, s.token == token else { return .stop }
                // The item is marked sealed before anything is posted; one removed meanwhile
                // (an unsend before it left) is not sent.
                guard let bundle, let data = try? Wire.encode(bundle) else { return .gone }
                switch await storeBundle(item, data) {
                case .stored: break
                // Changed while sealed (a card's picture ref arrived): nothing was posted, and the
                // loop reads it again at once, as it is now.
                case .gone, .changed: return .gone
                case .failed: return .notStored
                }
            }
            guard s.live, s.token == token else { return .stop }
            guard let request = bundle else { return .failed("seal") }
            // This account's name and photo go to a DM only once its accept counts (protocol
            // §10A): decided here, as the last thing before the post, for a stored bundle too.
            guard await mayPost(item) else { return .waitForAccept }
            guard s.live, s.token == token else { return .stop }
            do {
                let answer: Wire.BundleResponse = try await api.call("POST", "/v1/bundles", token: token, body: request)
                return .sent(seq: answer.seq, at: answer.acceptedAt, excluded: request.excluded)
            } catch {
                guard s.live, s.token == token else { return .stop }
                if case .noLocalToken = error { return .stop }
                if error.isUnknownOutcome { return .retry(after: nil) }
                let wire = error.wire
                switch error.code ?? "" {
                case "membership_stale":
                    guard var chain = await chain(of: item.conversation), let wire else { return .failed("membership_stale") }
                    let commits = (wire.commits ?? []).compactMap { try? $0.parsed() }
                    // Commits outside the queue move the send state only when each actor device
                    // is in its account's current list (review N14). Any other is left to the
                    // queue, which judges each at its own place: a device removed after it
                    // signed passes there, a revoked key the server shows only here never does,
                    // and a pending identity change waits for its Accept. The send waits for it.
                    let head = wire.membershipVersion ?? 0
                    let newer = commits.filter { $0.commit.newVersion > chain.sendState.version }
                    let ready = await prepareOutOfBandActors(newer)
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
                        noteOffered(account.accountID, account.devices)
                        // A list this device refuses, or a key change: the account is left out and
                        // shown "Not delivered to Ana", never sealed to again and again (the loop
                        // that otherwise ends in "Not Delivered" for everyone).
                        var refused = false
                        if case .refused = outcome { refused = true }
                        if refused || s.trust[account.accountID]?.state == .changed, account.accountID != s.own?.account {
                            leftOut.insert(account.accountID)
                        }
                    }
                    bundle = nil
                case "prekey_stale":
                    // The answer names devices, not accounts: every member's prekeys are read again.
                    if let chain = await chain(of: item.conversation), s.live {
                        for m in chain.sendState.members { s.offered[m.account] = nil }
                    }
                    bundle = nil
                case "not_found":
                    // A DM the server lost (a restore): made again, then resent (protocol §10 rule 9).
                    guard var chain = await chain(of: item.conversation), chain.handleNotFound() == .recreateDM,
                          let peer = chain.sendState.members.map(\.account).first(where: { $0 != own?.account }),
                          (try? await createDM(with: peer, replacing: true)) != nil
                    else { return .failed("not_found") }
                    bundle = nil
                case "request_pending": return .waitForAccept
                case "id_reused":
                    // A bundle with this id is committed: the item is sent (api §14). Its server
                    // time is not in this answer: 0 says unknown, and the message's own copy brings
                    // it (a countdown never counts from a guessed time, code review B2 #2).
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

    enum StoredBundle: Sendable { case stored, gone, changed, failed }

    /// `.gone` when the item is no longer in the outbox, `.changed` when it is still ready but
    /// holds other content than it was sealed from, `.failed` when the write failed.
    private func storeBundle(_ item: OutboxItem, _ data: Data) async -> StoredBundle {
        guard let store else { return .gone }
        let stored = await store.attempt("messages.storeBundle") { db -> StoredBundle in
            // A ready row whose content changed during the seal (a card's picture ref arrived) is
            // not sealed from the old content: it is read again and goes as it is now.
            try db.execute(
                sql: "UPDATE outbox SET bundle = ?, state = 2 WHERE (state = 2 OR (state = 1 AND (? IS NULL OR content = ?))) AND \(OutboxItem.row)",
                arguments: item.rowArguments(after: data, item.contentData, item.contentData)
            )
            if try db.int("SELECT 1 FROM outbox WHERE \(OutboxItem.row) AND state = 2", item.rowArguments()) != nil { return .stored }
            return try db.int("SELECT 1 FROM outbox WHERE \(OutboxItem.row) AND state = 1", item.rowArguments()) != nil ? .changed : .gone
        }
        return stored ?? .failed
    }

    /// Stores what the server answered for an item. False when that write failed: the item is
    /// left as it was (sealed items keep their bundle), for the next try.
    @discardableResult
    func settle(_ item: OutboxItem, _ outcome: SendOutcome) async -> Bool {
        guard let store else { return true }
        let now = nowMs
        // A body to Plain Team (design §18): how it ended, for the help chat's "Sent".
        let toPlainTeam = item.kind == .control && item.content.audience == .account
            && config.plainTeam.map { item.content.toAccount == $0.uuidString } == true
        // This phone is blocking Plain Team: what the server answers meanwhile may be dropped.
        let teamBlocking = (scope?.teamBlocksInFlight ?? 0) > 0
        var changed = true
        let needsProof = acceptNeedsProof()
        let ownAccount = own?.account
        let accountTag = currentSignedInCountdownAccountTag(ensureSecret: false)
        switch outcome {
        case .sent(let seq, let serverAt, let excluded):
            // 0: an `id_reused` answer, which does not say when the server took it.
            let known = serverAt != 0
            let at = known ? serverAt : now
            // Marked sent only with everything that follows from the answer, in one transaction.
            guard let removedEdit = await store.attempt("messages.settleSent", { db -> ID16? in
                var removedLinkClient: ID16?
                let message = try item.message(in: db)
                if let message, item.kind == .message {
                    if item.content.audience == .account, let to = item.content.toAccount.flatMap(ID16.init(uuidString:)) {
                        // A copy for an account the message left out: it has it now, unless that
                        // account was left out again (its key changed once more): the next
                        // Accept makes another copy. The copy's id stays, so its self copy here
                        // is still known.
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
                // An own edit the server took has its place: a snapshot from another device that
                // is older than it can no longer set the words back (the echo only confirms it).
                // An edit from another phone of the account that came in meanwhile with a lower
                // place set its words: this one is newer, and its words come back (sync minors).
                if let message, item.kind == .edit, seq > 0 {
                    let existing = try Row.fetchOne(
                        db, sql: "SELECT last_effect_seq, body, client_id FROM message WHERE id = ? AND state != ?",
                        arguments: [message, StoredMessageState.unsent.rawValue]
                    )
                    let effect: Int64? = existing?["last_effect_seq"]
                    if let effect, item.content.audience != .account, Int64(seq) > effect, try !Self.laterOwnEdit(message: message, after: item.createdAt, row: item.id, in: db),
                       case .editText(_, let text)? = try? Body.parse(item.content.body) {
                        let oldBody: String? = existing?["body"]
                        // The ranges keep the version they were checked at when the edit was made: the
                        // edit's own (a remote edit since may have replaced the row's). Without it (an
                        // edit queued before the field existed: only unreleased builds of this branch
                        // queued edits with ranges), the row's.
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
                // account below it no longer replaces it (sync minors). On a countdown, HTTP 200
                // only records `.sent(seq)` and leaves the action pending until the self-copy
                // arrives via the queue and lands in `countdown_event` (lead ruling Q3, §13.2).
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
                // An own conversation-wide unsend the server took gives any countdown row its
                // retract `seq` right away, before the self-copy arrives (same settle rule as
                // edits and `countdown_event`).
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
                    try db.execute(
                        sql: "UPDATE message SET seq = coalesce(seq, ?), sort_key = CASE WHEN seq IS NULL THEN ? ELSE sort_key END, server_at = coalesce(server_at, ?), state = CASE WHEN state IN (0, 2) THEN 1 ELSE state END WHERE id = ?",
                        arguments: [Int64(seq), Int64(seq), known ? Int64(serverAt) : nil, message]
                    )
                    try Self.bumpConversation(item.conversationRow, seq: seq, unread: false, in: db)
                    try Self.keepSentAttachments(message: message, in: db)
                    // Unsent while it was on its way: the unsend follows it now.
                    if try db.int("SELECT 1 FROM message WHERE id = ? AND state = ?", [message, StoredMessageState.unsent.rawValue]) != nil {
                        var content = OutboxContent(
                            body: BodyEncoder.unsend(target: item.clientID, targetSeq: seq), envelopeClass: EnvelopeClass.control.rawValue,
                            audience: .members, retractSeq: seq
                        )
                        // Tier B: a countdown unsent on its way ends its Lock Screen cards too.
                        content.countdownChange = item.content.countdownStart.map { .init(key: $0.key, unsend: true) }
                        try Self.enqueue(
                            content, kind: .unsend, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: item.conversationRow,
                            messageID: message, nowMs: now, in: db
                        )
                    }
                }
                // A send that was held for an accept went: the accept came, even if its row never
                // reached this phone, and the conversation no longer waits. (A request the other
                // side deleted takes this send as its new one; the next send held marks it again.)
                // The server's word: past the cut-over a send it takes ends no wait, and the
                // connect's recheck asks for the accept's proof instead (protocol §10A).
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
                // A body a block withdrew while it was on its way (`withdrawTeamBodies`) stays
                // refused: the server drops it between blocked accounts, whatever it answered.
                // So is one answered while Plain Team is blocked, or being blocked here: the server
                // drops it and may still say it took it (Codex, 2026-12-17).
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
                return removedLinkClient
            }) else { return false }
            if let removed = removedEdit {
                emit(.messagesCommitted(
                    conversationIDs: [item.conversation.uuidString],
                    removedMessages: Self.removedMessageUUIDs([item.conversation: [removed]])
                ))
            }
            // The first message of a new DM is the request the other side sees.
        case .retry(let after):
            let age = Double(now - min(now, item.createdAt)) / 1000
            // "Not Delivered" only after a run of real tries: an item that waited while Plain was
            // closed gets its tries before it gives up (and comes back on the next connect).
            // Countdown actions never strand in outbox state 3 (`no_answer` give-up) while queued
            // (F2, `Reducer.swift:322-325`): they keep their identical sealed bundle and retry on a
            // bounded-backoff ladder until settled or dropped at end.
            let tried = item.attempts + 1 >= FixedChoices.messagesOutboxBackoff.count
            if item.countdownActionLc == nil, after == nil, age >= FixedChoices.messagesOutboxGiveUpAfter, tried, item.kind != .receipt,
               item.lastError != OutboxItem.prekeyWait {
                guard await markFailed(item, error: "no_answer") else { return false }
            } else if item.kind == .receipt, age >= FixedChoices.messagesOutboxGiveUpAfter {
                guard await store.attempt("messages.dropOldReceipt", { db -> Void in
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
                guard await store.attempt("messages.outboxBackoff", { db -> Void in
                    try db.execute(
                        sql: "UPDATE outbox SET attempts = attempts + 1, next_attempt_at = ? WHERE \(OutboxItem.row)",
                        arguments: item.rowArguments(after: Int64(now + UInt64(wait * 1000)))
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
                changed = false
            }
        case .waitForKey(let excluded):
            guard await store.attempt("messages.waitForKey", { db -> Void in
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
        case .waitForAccept:
            // The accept came while this was on its way: the refusal is older than it, so the
            // item goes again now rather than wait for an accept that already came.
            let acceptedMeanwhile = acceptsWhileSending.remove(item.conversation) != nil
            guard await store.attempt("messages.waitForAccept", { db -> Void in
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
            // The Plain Team live run's touch log (`-PlainTouchLog`): why the server refused a body.
            if toPlainTeam, ProcessInfo.processInfo.arguments.contains("-PlainTouchLog") {
                Logger(subsystem: "plain.touchlog", category: "outbox").notice("team body refused: \(String(describing: why), privacy: .public)")
            }
            #endif
            if item.kind == .receipt || item.kind == .control {
                guard await store.attempt("messages.dropRefusedControl", { db -> Void in
                    try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                    if toPlainTeam {
                        try db.execute(sql: "INSERT OR REPLACE INTO team_send (client_id, state, at) VALUES (?, 2, ?)", arguments: [item.clientID.bytes, Int64(now)])
                    }
                }) != nil else { return false }
                // A refused change to a group's photo or name: whoever waits hears, and
                // nothing of the photo stays.
                if item.kind == .control { groupChangeRefused(item) }
                changed = false
            } else {
                guard await markFailed(item, error: why) else { return false }
            }
        case .notStored:
            if let actionLc = item.countdownActionLc {
                let reset = await resetCountdownActionInFlight(item, actionLc: actionLc)
                if !reset { markNeedsCountdownInFlightReset(scheduleRetry: true) }
            }
            return false
        case .stop, .gone, .hold:
            if let actionLc = item.countdownActionLc {
                if case .hold(let writeFailure) = outcome, writeFailure {
                    // A pre-send write failure left the row `.queued` (never `.inFlight`).
                } else {
                    let reset = await resetCountdownActionInFlight(item, actionLc: actionLc)
                    if !reset { markNeedsCountdownInFlightReset(scheduleRetry: true) }
                }
            }
            changed = false
        }
        if changed {
            await publishAll()
            emit(.messagesChanged(conversationID: item.conversation.uuidString))
            // Its upload's progress stood until the message itself said how it ended.
            if item.kind == .message { emitTransfer(conversation: item.conversation.uuidString, message: item.clientID.uuidString, nil) }
            notifyCountdownDrained()
        }
        return true
    }

    /// A failure the next connect tries again by itself (`requeueUnanswered`): not final.
    nonisolated static func isRequeuedFailure(_ error: String) -> Bool {
        error == "no_answer" || error == "no_conversation"
    }

    /// Takes back an edit Plain Team's chat refused, and every later edit of the same message:
    /// each goes to the same chat and would be refused the same way. The edit is found by its tap
    /// (its client id's time is the `edited_at` its history row was written with,
    /// `performEdit`), so a refusal never undoes another edit. The text before it comes back,
    /// with the count and the time of the edit before; the later edits' outbox items go too.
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
        // The edit's mentions went with its text; the text before it shows without any (an edit
        // is refused this way only in a DM, which has none).
        try db.execute(
            sql: "UPDATE message SET body = ?, edit_count = ?, edited_at = ?, mentions = NULL WHERE id = ?",
            arguments: [before, index, editedAt, message]
        )
    }

    /// A reaction refused for good leaves the chain of taps on its message: the row it holds (if
    /// it still holds it) goes back to the reaction it replaced, and a later tap still on its way
    /// that would have put this one back puts that one back instead (bug audit W9 follow-up).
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
        return await store.attempt("messages.markFailed") { db -> Void in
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
            // A reaction refused for good (not a member any more, Plain Team's chat, a list that
            // does not verify) has no Retry: it would stay on screen as if sent. It goes, row
            // and outbox item, as a refused countdown answer does. Only while the row still holds
            // this tap: a later tap stands. The reaction it replaced, as the server had it, comes
            // back (bug audit W9, feedback r39 e).
            if item.kind == .reaction, !Self.isRequeuedFailure(error) {
                try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                try Self.takeBackRefusedReaction(item.clientID, previous: item.content.previousReaction, message: item.messageID, in: db)
                return
            }
            // An edit Plain Team's chat refused (queued before this phone knew the chat as Plain
            // Team's) can only fail again: it goes, and the text it changed comes back
            // (feedback r39 e).
            if item.kind == .edit, error == "plain_team" {
                try Self.takeBackRefusedEdit(row: item.id, client: item.clientID, message: item.message(in: db), in: db)
                return
            }
            // No answer is not a refusal: the identical bundle is what a retry resends (api §14).
            try db.execute(
                sql: "UPDATE outbox SET state = 3, last_error = ?, bundle = CASE WHEN ? THEN bundle ELSE NULL END WHERE \(OutboxItem.row)",
                arguments: item.rowArguments(after: error, error == "no_answer")
            )
            if let actionLc = item.countdownActionLc {
                // Retryable `no_answer` leaves the action `.queued` (never `.refused`).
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
                // (`requeueUnanswered`), and the unsend follows its `seq` (review N5).
                if error != "no_answer",
                   try db.int("SELECT 1 FROM message WHERE id = ? AND state = ? AND seq IS NULL", [message, StoredMessageState.unsent.rawValue]) != nil {
                    try db.execute(sql: "DELETE FROM outbox WHERE \(OutboxItem.row)", arguments: item.rowArguments())
                    try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [message])
                    try Self.relist(item.conversationRow, in: db)
                }
            }
        } != nil
    }

    // MARK: Sealing (protocol §8 "Signing and sealing")

    /// `waitForPrekey`: a member none of whose devices has a usable prekey yet; tried again with
    /// fresh bundles, never failed for it (lead ruling, 2026-12-16).
    enum SealRefusal: Error { case offline, cannotSend(String), waitForKey([ID16]), waitForPrekey, stopped }

    /// Builds the bundle of an item: the audience at the conversation's send state, one envelope
    /// per device, each signed by this device and sealed to that device's current prekey.
    /// `leaving`: accounts left out of this send whatever their pin says (a refused list).
    /// Who may get a group's `read` (`.others`): the members when it was queued, not blocked
    /// now. A store that cannot be read is tried again later, as when offline.
    private func readAudience(_ content: OutboxContent) async throws -> Set<ID16> {
        let queued = Set((content.toAccounts ?? []).compactMap(ID16.init(uuidString:)))
        guard let blocked = try? await store?.read({ db in Set(try String.fetchAll(db, sql: "SELECT account_id FROM block")) }) else {
            throw SealRefusal.offline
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
        let content = Self.sealedContent(item.content, kind: item.kind, at: state.hash)
        // A copy for an account a message left out (`resendExcluded`) is a `message` bundle: the
        // server takes exactly every required device, so it goes to that account and to this
        // account's own devices, and names every other member excluded (api §5 check 7).
        let copyTo = item.kind == .message && content.audience == .account ? content.toAccount.flatMap(ID16.init(uuidString:)) : nil
        // `.others` (a group's `read`): the members it was queued for who still are, so one
        // added after never learns how far anyone read before they came, and nobody this account
        // blocked (the server drops content between blocked accounts; nothing is sealed to them
        // in the first place).
        let allowed: Set<ID16>? = content.audience == .others ? try await readAudience(content) : nil
        let members: [ID16] = switch content.audience {
        case .everyone, .members: state.members.map(\.account)
        case .account: copyTo.map { [own.account, $0] } ?? [content.toAccount.flatMap(ID16.init(uuidString:))].compactMap { $0 }
        case .own: [own.account]
        case .others:
            // Unread: nobody (the item is dropped as cannot-send).
            allowed.map { allowed in state.members.map(\.account).filter { $0 != own.account && allowed.contains($0) } } ?? []
        }
        // A word about a group's photo or name for one account (an answer to its ask) goes only
        // to a member at the state it is sealed at: someone removed since it was queued gets
        // nothing (a photo's ref carries its key).
        if item.kind == .control, content.audience == .account, case .groupMeta? = try? Body.parse(content.body),
           !members.allSatisfy({ state.role(of: $0) != nil }) {
            throw SealRefusal.cannotSend("not_member")
        }
        let others = copyTo.map { to in state.members.map(\.account).filter { $0 != to && $0 != own.account } } ?? []
        // Lists and prekeys: fetched when unknown or older than an hour (a prekey window is a week).
        // Uncached/stale member fetches run concurrently (bounded) and apply sequentially in member order.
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
            let fetched = await fetchDevicesBatch(toRefresh)
            guard scope != nil else { throw SealRefusal.stopped }
            let isStored = await applyDevicesResponses(Self.answered(fetched)).isEmpty
            guard scope != nil else { throw SealRefusal.stopped }
            for (account, result) in fetched {
                if case .failure(let error) = isStored ? result : result.flatMap({ _ in .failure(.notStored) }) {
                    if case .noLocalToken = error { throw SealRefusal.stopped }
                    if error.isUnknownOutcome {
                        throw item.lastError == OutboxItem.prekeyWait ? SealRefusal.waitForPrekey : SealRefusal.offline
                    }
                    if account == own.account { throw SealRefusal.cannotSend(error.code ?? "own_list") }
                }
            }
        }
        // Plain Team only under the key the app ships (design §6.2): a body queued before its key
        // changed never goes to the new one, on any try.
        if let team = config.plainTeam, members.contains(team) {
            guard let anchor = config.plainTeamKey, trust[team]?.pinnedKey.raw == anchor else { throw SealRefusal.cannotSend("plain_team_key") }
        }
        // A prekey window is judged on the own clock first, as it always was. Only where that finds
        // none for someone does the server's time, when the engine has measured it (else the own
        // clock), get a say, with a small allowance ahead (`MessagesRules.prekeyClockAllowanceMs`,
        // the 10 minutes the server's own bundle check allows, protocol §7 rule 4): a recipient's
        // first window starts at its own clock, which can be ahead of the server's too. So the
        // server's time and the allowance only ever add a window, never take one away.
        let serverNow = sampledServerNowMs
        func planAudience() -> Result<Audience, AudienceFailure> {
            let byOwnClock = AudiencePlanner.plan(
                members: members, ownAccount: own.account, trust: { [trust] in trust[$0] },
                offered: { [offered] account, device in offered[account]?.devices[device] }, nowMs: now
            )
            guard case .success(let first) = byOwnClock, !first.waiting.isEmpty else { return byOwnClock }
            let second = AudiencePlanner.plan(
                members: members, ownAccount: own.account, trust: { [trust] in trust[$0] },
                offered: { [offered] account, device in offered[account]?.devices[device] },
                nowMs: serverNow ?? now, aheadAllowanceMs: MessagesRules.prekeyClockAllowanceMs
            )
            if case .success(let better) = second, better.waiting.count < first.waiting.count { return second }
            return byOwnClock
        }
        var plan = planAudience()
        if case .failure(let failure) = plan {
            let account: ID16 = switch failure { case .needList(let a), .needNewerList(let a): a }
            do { try await refreshDevices(account) } catch {
                if case .noLocalToken = error { throw SealRefusal.stopped }
                if error.isUnknownOutcome { throw SealRefusal.offline }
            }
            plan = planAudience()
        }
        guard case .success(var planned) = plan else { throw SealRefusal.cannotSend("no_keys") }
        // A member with no usable prekey now: its bundles fetched fresh once, then planned again;
        // still none, the send waits and tries later rather than leave that member out.
        if !planned.waiting.isEmpty {
            if item.lastError != OutboxItem.prekeyWait {
                // Kept with the row, so a relaunch or an offline try never ends the wait.
                _ = await store?.attempt("messages.prekeyWait") { db -> Void in
                    try db.execute(sql: "UPDATE outbox SET last_error = ? WHERE \(OutboxItem.row)", arguments: item.rowArguments(after: OutboxItem.prekeyWait))
                }
            }
            // Fetched together (bounded), as the members' lists are above.
            let fetched = await fetchDevicesBatch(planned.waiting)
            let isStored = await applyDevicesResponses(Self.answered(fetched)).isEmpty
            for (_, result) in fetched {
                guard case .failure(let error) = result else { continue }
                if case .noLocalToken = error { throw SealRefusal.stopped }
                // Offline while waiting: the wait's own backoff, never the give-up.
                if error.isUnknownOutcome { throw SealRefusal.waitForPrekey }
            }
            guard isStored else { throw SealRefusal.waitForPrekey }
            guard scope != nil else { throw SealRefusal.stopped }
            guard case .success(let again) = planAudience() else { throw SealRefusal.cannotSend("no_keys") }
            planned = again
            if !planned.waiting.isEmpty { throw SealRefusal.waitForPrekey }
            if item.lastError == OutboxItem.prekeyWait {
                _ = await store?.attempt("messages.prekeyWaitEnds") { db -> Void in
                    try db.execute(sql: "UPDATE outbox SET last_error = NULL WHERE \(OutboxItem.row) AND last_error = ?", arguments: [item.id, item.clientID.bytes, OutboxItem.prekeyWait])
                }
            }
        }
        let leftOut = leaving.intersection(members).subtracting([own.account])
        let audience = Audience(
            targets: planned.targets.filter { !leftOut.contains($0.account) }, excluded: Array(Set(planned.excluded).union(leftOut)).sorted()
        )
        // A DM's message to someone whose identity change waits for Accept waits whole: nothing
        // is sent to only this account's own devices, and Accept sends it as it is.
        if chain.kind == .dm, content.audience == .everyone, !planned.excluded.isEmpty {
            throw SealRefusal.waitForKey(planned.excluded)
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

    /// What an item seals at a membership state. A group name or photo describes the commit its envelope
    /// is sealed at (protocol §9 `group_meta`): one queued before a membership change, or resealed
    /// after a 409, names the state it is sealed at now, or every recipient refuses it.
    nonisolated static func sealedContent(_ content: OutboxContent, kind: StoredOutboxKind, at hash: Bytes32) -> OutboxContent {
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

    /// An item the outbox can never send: its client id is not time-ordered (UUIDv7, `Identifiers`),
    /// which the sealer refuses (`bad_item`), so it would only sit there and fail.
    struct BadClientID: Error, Equatable { let clientID: String }

    /// Adds an item in the caller's transaction. Refuses (throws `BadClientID`, nothing written)
    /// an id the sealer would refuse: a report once came with a random UUID and never left the
    /// phone (Plain Team dry pass 2, 2026-12-16).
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

    /// The connection is back: items that gave up for want of an answer try again by themselves,
    /// with their stored bundle (the reseal rule), within a day of their send. So do items that
    /// failed because this device could not build the conversation's chain (`no_conversation`:
    /// a DM a replaced phone made, before its earlier lists were kept; it may build now).
    func requeueUnanswered() async {
        guard let s = scope, let startStore = s.store else { return }
        let now = nowMs
        let since = Int64(now) - Int64(FixedChoices.messagesOutboxAutoRetryWithin * 1000)
        // Lost, the next connect moves them again.
        let (moved, cleared) = (await startStore.attempt("messages.requeueUnanswered") { db -> (Int, Set<String>) in
            // The day counts from the item's own tap. A message's is its own `sent_at`; an edit,
            // unsend or reaction names another message (`message_id` is its target), so its day
            // is its client id's time (UUIDv7), which a requeue never moves: a reaction to a
            // week-old message made offline still goes (bug audit D3, 2026-12-20).
            let ids = try Row.fetchAll(
                db,
                sql: """
                    SELECT o.id, o.kind, o.client_id, o.countdown_action_lc, coalesce(m.sent_at, o.created_at) AS at FROM outbox o LEFT JOIN message m ON m.id = o.message_id
                    WHERE o.state = 3 AND o.last_error IN ('no_answer', 'no_conversation') AND o.kind != 4
                    """
            ).compactMap { r -> Int64? in
                let kind = StoredOutboxKind(rawValue: r["kind"])
                // A reaction a later tap replaced never goes again: it could win over that tap at
                // the server. The later tap holds the row; this one only leaves the outbox.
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
            // Photos and files that stopped for want of a network go up again from where they
            // stopped, and every transfer waiting on its ladder tries now. So do those an
            // earlier build failed because the request was not accepted yet (`request_pending`
            // on a failed item): they wait for the accept now (`holdUpload`).
            var count = ids.count
            // Reactions an earlier build kept as refused for good (bug audit W9): they go, as
            // `markFailed` lets them go now. Nothing is left to find on the next connect.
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
            // Edits Plain Team's chat refused while an earlier build only marked them: taken back
            // now, as `markFailed` takes them back.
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
                guard try Self.requeueUploads(message: message, nowMs: now, in: db) else { continue }
                try db.execute(sql: "UPDATE message SET state = 0 WHERE id = ? AND state = 2", arguments: [message])
                count += 1
            }
            try db.execute(
                sql: "UPDATE attachment SET next_attempt_at = 0 WHERE next_attempt_at > 0 AND ((direction = 1 AND state IN (10, 11)) OR (auto = 1 AND state = 0))"
            )
            // Held for an accept: the server decides again at each connect. An accept this device
            // missed, or a request the other side deleted (the next message starts a new one,
            // api §8), would otherwise hold the conversation's sends for good; one still pending
            // answers `request_pending` again and waits as before. Items held by a build without
            // the mark are the conversation's own while it waits for an accept (2026-12-07 fix).
            // Every kind: a control with a message envelope (`met`) is held the same way. Each
            // item let go carries the mark, so its send ends the wait (`settle`).
            // Countdown actions waiting on bounded backoff (or any legacy state-3 `no_answer` row)
            // retry immediately when connectivity returns, preserving any sealed bundle (F2).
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
        // this call, the connect does not wait for it.
        // Then the statements this device owes for accepts made on it (protocol §10A).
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

    // MARK: Left out ("Not delivered to Ana", protocol §6 rule 2; review M3)

    /// Records who a message send left out, with what was sent, in the send's transaction. The
    /// accounts it reached are delivered; a copy already made for an account stays as it is.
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

    /// After Accept, or when a left-out account publishes a list again: what it was left out of
    /// goes to it. A DM's waiting message is sent as it is. A message that went to everyone else
    /// gets a copy to this account alone, for messages inside the resend window still there.
    /// At connect: copies still owed to accounts whose key this device took (one that failed to
    /// be made, a run that ended first), made now. Idempotent, like `resendExcluded`.
    func resendOwedExclusions() async {
        guard let store else { return }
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
                    SELECT x.message_id, x.content, m.conversation_id, m.state, m.kind, m.body, m.mentions, m.edit_count, m.sent_at FROM message_exclusion x
                    JOIN message m ON m.id = x.message_id
                    WHERE x.contact_id = ? AND x.delivered = 0 AND m.seq IS NOT NULL
                      AND (x.copy_client_id IS NULL OR (x.copy_seq IS NULL AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.client_id = x.copy_client_id)))
                    ORDER BY m.sort_key
                    """,
                arguments: [contact]
            )
            for r in rows {
                let sentAt = UInt64(r["sent_at"] as Int64)
                guard (r["state"] as Int64) != StoredMessageState.unsent.rawValue, now - min(now, sentAt) <= MessagesRules.resendRequestWindowMs,
                      let data = r["content"] as Data?, var copy = try? JSONDecoder().decode(OutboxContent.self, from: data)
                else { continue }
                copy.audience = .account
                copy.toAccount = account.uuidString
                copy.pingAccounts = copy.pingAccounts.filter { $0 == account.uuidString }
                // A copy under a new id is no countdown the server knows (Neon review C #10).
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
                let client = Identifiers.makeClientID(nowMs: now)
                let message: Int64 = r["message_id"]
                try Self.enqueue(copy, kind: .message, clientID: client, conversationRow: r["conversation_id"], messageID: message, nowMs: now, in: db)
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

    /// An unsend or an edit of a message also reaches the copies made for accounts it left out:
    /// each copy is its own message on that account's devices.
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

    /// Creates the DM with `peer` on the server (a signed create commit, protocol §10) and
    /// locally. An existing one on the server is adopted after its commit verifies.
    @discardableResult
    /// - Parameter asksFirst: an Add (Add Friends): a DM this call creates fresh is one the other
    ///   side has never accepted (every way to accept needs the DM, whose id is fixed), so it
    ///   lists at once as a request this account sent ("Requested"), until their
    ///   `request_accepted` row. The caller sends the request's one message.
    func createDM(with peer: ID16, replacing: Bool = false, asksFirst: Bool = false) async throws -> ID16 {
        guard let s = scope, let own = s.own, let deviceKey = s.deviceKey, let startStore = s.store else { throw MessagesError.notSignedIn }
        let conversation = Identifiers.dmConversationID(own.account, peer)
        if !replacing, let row = try await startStore.read({ db in try db.conversationRowID(conversation) }), await chain(of: conversation) != nil {
            // A DM deleted here and started again (New Message, a friend's or Plain Team's) comes
            // back, empty of what was deleted, as the full path below brings it back: kept deleted,
            // it never listed and the chat never opened (Plain Team live run, 2026-12-16).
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
            // The DM exists: its version 1 commit comes back and becomes the base (api §5).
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
        // A DM this account made waits from its first row here, until what the server says of
        // it is judged below (protocol §10A): nothing is told to its other member meanwhile, and
        // a quit in between leaves it waiting, for the connect's recheck.
        let judged = !replacing && signed.commit.actorAccount == account
        // The chain counts once it is stored; a failed write leaves the DM to be made again
        // (the server answers `exists` and its commit is adopted).
        do { try await writeStore.write("messages.createDM") { db -> Void in
            try self.insertConversation(chain, state: .active, mutedUntil: nil, generation: nil, in: db, nowMs: now, own: account, sessionKey: sessionKey)
            // One the account deleted (on another phone, before this one held it) starts past
            // the delete, as it would there: the record read again keeps the chat just started.
            try Self.startPastDeletes(conversation, in: db)
            // Creating a DM accepts the other side (api §8).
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
        // A DM made here is a request this account sent until the other side accepts (api §8):
        // the server's member state says so (a group co-member's too). A server from before
        // requests at creation answers "accepted" with no generation: an Add then knows it asked.
        // A DM adopted from the server (another phone of this account made it, or the other side
        // did) asks too: while the other side has not accepted, it is a request this account sent,
        // and this account's name waits for their accept (`sendProfileIfNeeded`).
        s.acceptsWhileCreating.remove(conversation)
        let info: Wire.ConversationResponse? = try? await authed { token throws(APIError) in
            try await self.api.call("GET", "/v1/conversations/\(conversation.uuidString)", token: token)
        }
        try s.checkLive()
        let them = info?.members.first { $0.accountID == peer }
        let theirs = them?.state
        var asked = theirs == .request || (fresh && asksFirst && theirs == .accepted && info?.generation == nil)
        // A DM this account made is a request it sent until the other member's device proves the
        // accept (protocol §10A): "accepted" here is the server's word. A statement that does not
        // hold is never an accept; none at all ends the wait set above only before the cut-over.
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
                // Proved, or the server's word while that still counts: the wait set above ends,
                // unless something of this account's was held meanwhile (the server refused it:
                // a request after all).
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
