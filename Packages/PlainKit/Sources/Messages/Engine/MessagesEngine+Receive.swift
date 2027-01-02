import BrowserCore
import Foundation
import MessagesCore
import PerfSignposts
import PlainSQLite
import SQLite3
import Synchronization

// The queue and the event stream (docs/messages-api.md §6): fetch, open, check, store, dedupe,
// acknowledge. One row at a time, in queue order; a row is acknowledged only after its effect is
// committed (rule 1).
extension MessagesEngine {
    // MARK: Loops

    func startLoops() {
        guard let s = scope, active, s.stored?.enrolled == true, store != nil else { return }
        let key = s.key
        if outboxTask == nil {
            let (signal, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            outboxWake = wake
            outboxTask = Self.$bound.withValue(key) {
                LifecycleGateContext.$heldEngines.withValue([]) {
                    Task { [weak self] in
                        await self?.runOutbox(signal)
                    }
                }
            }
            wake.yield()
        } else {
            if s.draining, s.countdownHoldRetryOwed {
                s.drainAgain = true
            }
            wakeOutbox()
        }
        // The waits for friends from before Plain was away run again.
        startFriendLooks()
        if s.pathTask == nil, let returns = config.networkReturns {
            // The watch does not tell what changed while Plain was away.
            linkPace.forget()
            pagePace.forget()
            partPace.forget()
            uploadPace.forget()
            s.pathTask = Self.$bound.withValue(key) {
                LifecycleGateContext.$heldEngines.withValue([]) {
                    Task { [weak self] in
                        for await _ in returns() {
                            guard let self else { return }
                            self.linkPace.forget()
                            self.pagePace.forget()
                            await self.endQueueHolds()
                            self.partPace.forget()
                            self.uploadPace.forget()
                            await self.placesAskAnew()
                            await self.serverMayBeBack()
                        }
                    }
                }
            }
        }
        if streamTask == nil {
            streamRun += 1
            let run = streamRun
            streamTask = Self.$bound.withValue(key) {
                LifecycleGateContext.$heldEngines.withValue([]) {
                    Task { [weak self] in
                        await self?.resumeParked()
                        await self?.applyKeyPolicyToHeld()
                        await self?.maintainPrekeys()
                        await self?.flushReports()
                        await self?.runStream(run: run)
                    }
                }
            }
        }
    }

    nonisolated static func reconnectDelay(failures: Int, random: Double) -> TimeInterval {
        let ladder = FixedChoices.messagesReconnectBackoff
        let base = ladder[min(max(failures, 1), ladder.count) - 1]
        return base * (1 + FixedChoices.messagesReconnectJitter * (random * 2 - 1))
    }

    /// Holds one stream while the app is active, reconnecting by the client rules of wire §6.
    /// `run`: the run `startLoops` started; only the current run clears the handle and the state.
    func runStream(run: Int) async {
        // A run cancelled by a trip to the background can end after the next run started: it leaves
        // that run's handle and connection alone.
        func ended() {
            guard streamRun == run else { return }
            setConnection(.offline)
            streamTask = nil
        }
        var failures = 0
        var hasResumed = false
        // The first connect of a run follows `resume`, which already started the account data's
        // sync; later ones start it again (`didConnect`).
        var connects = 0
        while !Task.isCancelled, active, session?.enrolled == true, let token {
            setConnection(.connecting)
            // What the stream missed while it was down comes from the queue first.
            let caughtUp = await drainQueue()
            if caughtUp {
                notifyCountdownDrained()
            }
            if Task.isCancelled { break }
            // At start, and with each connection for what waited on a fetch that failed. In the
            // background: no new message waits for it.
            if caughtUp || !hasResumed { resumeWaitingChats(isConnected: caughtUp) }
            hasResumed = true
            guard caughtUp else {
                failures += 1
                setConnection(.offline)
                await config.sleep(Self.reconnectDelay(failures: failures, random: config.random()))
                continue
            }
            // The history log, behind the queue (docs/messages-account-data.md §4.4): read now, so
            // a stream the server refuses never holds it back, and again once the stream is open.
            Task { await self.readHistory() }
            let resets = queueResetCount
            let cursor = await committedQueue()
            guard !Task.isCancelled, active, let connectSession = scope,
                  connectSession.live, connectSession.streamRun == run, connectSession.token == token
            else { break }
            // Before opening the stream, so a delayed 200 clears only obligations that already
            // existed when this connect started, never a newer 401 that arrived meanwhile.
            let connectRevocationSeq = connectSession.revocationSeq
            var request: URLRequest
            do {
                request = try await api.request("GET", "/v1/events?after=\(cursor)", token: token)
            } catch {
                break
            }
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue(String(cursor), forHTTPHeaderField: "Last-Event-ID")
            var openedAt: UInt64?
            var end = StreamEnd.dropped
            var statusChecked = false
            do {
                let (response, chunks) = try await config.transport.stream(for: request)
                if config.serverTime !== ServerTime.shared {
                    config.serverTime.observe(response)
                }
                if response.statusCode == 200 {
                    guard !Task.isCancelled, let s = scope, s.live, s.streamRun == run, s.token == token else { break }
                    openedAt = nowMs
                    // A 200 from the current, uncancelled run confirms the session was live as of
                    // `connectRevocationSeq`: only obligations with seq <= that are cleared.
                    s.streamConfirmedThrough = max(s.streamConfirmedThrough, connectRevocationSeq)
                    s.revocationClearedThrough = max(s.revocationClearedThrough, connectRevocationSeq)
                    if let seq = s.revocation.seq, seq <= connectRevocationSeq {
                        s.revocation = .none
                    }
                    if let retry = s.revocationRetry, retry.seq <= connectRevocationSeq {
                        retry.task.cancel()
                        s.revocationRetry = nil
                    }
                    // Subscribed, then read again: a history upload announced after the read above
                    // and before this stream opened reached no stream of this device. `readHistory`
                    // asks a running pass for one more, so a pass always starts after the
                    // subscription.
                    Task { await self.readHistory() }
                    setConnection(.connected)
                    wakeOutbox()
                    s.reach.returned()
                    Task { await self.serverReturned() }
                    connects += 1
                    let reconnect = connects > 1
                    connectWorks += 1
                    Task {
                        await self.didConnect(reconnect: reconnect)
                        self.connectWorks -= 1
                    }
                    end = await readStream(chunks, resets: resets)
                } else {
                    // A refusal already received for the live originating session (or a 426) counts
                    // even if backgrounding cancelled this task. On a 401 any joined key is revoked
                    // synchronously before awaiting. The small error body is drained in an
                    // uncancelled task, or `AsyncThrowingStream` discards its buffered bytes.
                    if response.statusCode == 401, let s = scope, s.live, s.token == token {
                        revokeJoinedKey(reason: nil)
                    }
                    let readBody = LifecycleGateContext.$heldEngines.withValue([]) {
                        Task<Data, any Error> {
                            var data = Data()
                            for try await chunk in chunks { data.append(chunk) }
                            return data
                        }
                    }
                    let body = (try? await readBody.value) ?? Data()
                    let error = MessagesAPI.error(status: response.statusCode, data: body, response: response)
                    if let outcome = await resolveBareSessionInvalid(error, token: token) {
                        statusChecked = true
                        if !Task.isCancelled {
                            switch outcome {
                            case .ended, .confirmedActive:
                                end = .revoked
                            case .supersededActive, .unreachable:
                                end = .dropped
                            case .stale:
                                // A new session took over while this run waited: release only our
                                // own handle, without `ended()`, and start loops for the current
                                // session if it is ready.
                                if streamRun == run {
                                    streamTask = nil
                                    if active, !updateRequired, let session, !session.invalid, !session.banned,
                                       self.token != nil, session.handle != nil, session.enrolled, store != nil
                                    {
                                        startLoops()
                                    }
                                    if streamTask == nil { setConnection(.offline) }
                                }
                                return
                            }
                        }
                    } else {
                        handleSessionError(error, token: token)
                        if response.statusCode == 401 { end = .revoked }
                        // A cursor above the server's head: the device's queue started again (a
                        // restore). The store's cursor goes back so nothing is skipped.
                        if !Task.isCancelled, error.code == "ack_ahead" { await resetQueueCursor() }
                    }
                }
            } catch {
                end = .dropped
            }
            if Task.isCancelled { break }
            if end == .revoked, !statusChecked {
                // A ban, an ended session or a device that left the list: the status call says
                // which.
                let outcome = await resolveRevocation(trigger: .revokedStream)
                statusChecked = true
                if Task.isCancelled { break }
                switch outcome {
                case .ended, .confirmedActive:
                    end = .revoked
                case .supersededActive, .unreachable:
                    end = .dropped
                case .stale:
                    if streamRun == run {
                        streamTask = nil
                        if active, !updateRequired, let session, !session.invalid, !session.banned,
                           self.token != nil, session.handle != nil, session.enrolled, store != nil
                        {
                            startLoops()
                        }
                        if streamTask == nil { setConnection(.offline) }
                    }
                    return
                }
            }
            switch end {
            case .rollover:
                // Reconnect at once, no backoff (rule 2).
                failures = 0
                continue
            case .resync:
                failures = 0
                continue
            case .replaced, .revoked:
                // Rules 4 and 5: not until the app next becomes active, or never.
                ended()
                return
            case .dropped:
                let now = nowMs
                if let openedAt, Double(now - min(now, openedAt)) / 1000 >= FixedChoices.messagesStreamStableAfter {
                    failures = 1
                } else {
                    failures += 1
                }
                setConnection(.connecting)
                await config.sleep(Self.reconnectDelay(failures: failures, random: config.random()))
            }
        }
        ended()
    }

    enum StreamEnd { case rollover, resync, replaced, revoked, dropped }

    func readStream(_ chunks: AsyncThrowingStream<Data, any Error>, resets: Int) async -> StreamEnd {
        var parser = Wire.EventStreamParser()
        do {
            for try await chunk in chunks {
                for event in parser.feed(chunk) {
                    // Stopped (Plain went to the background): what came meanwhile waits for the
                    // queue, even a row that already reached the stream.
                    if Task.isCancelled { return .dropped }
                    switch event {
                    case .row(let row):
                        // It may be in a held page, whose rows show together.
                        await waitForHeldQueuePages()
                        guard await process([row], resets: resets) else { return .dropped }
                    case .meta(let meta):
                        await noteRetired(meta.retiredPrekeys)
                        await waitForHeldQueuePages()
                        if await committedQueue() < meta.expiredThrough {
                            _ = await process([.expired(through: meta.expiredThrough)], resets: resets)
                            syncBlocksAfterExpiry()
                        }
                    case .read(let read):
                        await noteAccountRead(read.conversationID, seq: read.seq)
                    case .settings:
                        Task { await self.syncSettings() }
                    case .history:
                        Task { await self.readHistory() }
                    case .profile:
                        // Renamed on another phone: this one shows and sends the new name.
                        Task { await self.syncProfile(force: true) }
                    case .rollover: return .rollover
                    case .resync: return .resync
                    case .replaced: return .replaced
                    case .revoked:
                        revokeJoinedKey(reason: nil)
                        return .revoked
                    case .typing(let typing):
                        await handleTyping(typing)
                    case .join(let join):
                        // Another device of the account shows a code: the Scan Code row.
                        noteJoinEvent(join)
                    case .joinEnded(let id, let reason):
                        noteJoinEnded(joinID: id, reason: reason)
                    case .malformed("row"):
                        // Cut off, or without its `q`: a later row would move the cursor past it.
                        // The queue has it, read again before the next stream.
                        Self.log.error("a row on the stream does not read; reading the queue")
                        return .dropped
                    case .heartbeat, .unknown, .malformed: break
                    }
                }
                if parser.failed { return .dropped }
            }
        } catch {
            return .dropped
        }
        return .dropped
    }

    func committedQueue() async -> UInt64 {
        guard let store else { return 0 }
        return await committedQueue(in: store) ?? 0
    }

    /// Nil when it cannot be read.
    private func committedQueue(in store: SessionStore) async -> UInt64? {
        do {
            return try await store.read { db in UInt64(try db.int("SELECT queue_committed FROM account WHERE id = 1") ?? 0) }
        } catch {
            noteStoreFailure(.queue, error, in: store)
            return nil
        }
    }

    private var queueResetCount: Int { scope?.queueResets ?? 0 }

    private func resetQueueCursor() async {
        guard let s = scope, let store = s.store else { return }
        s.queueResets += 1
        s.acksStopped = false
        for id in s.queueAsksEarly.keys { s.queueAsksEarly[id] = false }
        // Before the write below, so a row's transaction either ran ahead of it or is refused.
        queuePositionMoved.withLock { $0 = true }
        // An acknowledgement on its way names a place in the old numbers. Its answer is not
        // recorded either: the store takes no write of a cancelled task.
        s.telling?.cancel()
        s.telling = nil
        // Lost, the next drain does it before it asks for a page: by then the new numbers may have
        // passed the old place, and nothing would tell.
        s.queueResetOwed = true
        let done: Void? = await store.attempt("messages.resetQueueCursor") { db -> Void in try db.execute(sql: "UPDATE account SET queue_committed = 0, queue_acked = 0 WHERE id = 1") }
        if done != nil { s.queueResetOwed = false }
    }

    /// A bare 401 `session_invalid` has no reason: any joined key is revoked synchronously, then
    /// `/v1/account/status` is asked, because clean-up and the notice depend on it. Falls back to
    /// `handleSessionError` only when status applies as active for the still-latest obligation. Nil
    /// for any other error.
    func resolveBareSessionInvalid(_ error: APIError, token: String) async -> RevocationOutcome? {
        guard error.status == 401, error.code == "session_invalid", Self.endReason(error) == nil else { return nil }
        guard let s = scope, s.token == token else { return .stale }
        revokeJoinedKey(reason: nil)
        guard !Task.isCancelled else { return .unreachable }
        let resolution = await resolveRevocationWithSequence(trigger: .bare401)
        guard resolution.outcome == .confirmedActive else { return resolution.outcome }
        guard s.live, s.token == token else { return .stale }
        if s.stored?.invalid == true || s.stored?.banned == true || updateRequired {
            return .ended
        }
        guard let confirmedSeq = resolution.confirmedSeq,
              canConfirmActive(session: s, token: token, seq: confirmedSeq)
        else {
            return .supersededActive
        }
        handleSessionError(error, token: token)
        return .confirmedActive
    }

    /// Pages the queue to its head. False when the server could not be reached.
    /// `preallocatedReadLc` (a tap's bounded catch-up) is used instead of a fresh `lc`. Reaching
    /// the head raises both `read_lc` and `full_read_lc`; an incomplete read, still on the same
    /// session and store, raises `read_lc` only, so pending taps can settle without claiming a full
    /// read.
    func drainQueue(preallocatedReadLc: (accountTag: String, readLc: Int64)? = nil) async -> Bool {
        await withSession(orElse: false) {
            guard let s = scope, let token = s.token, let startStore = s.store else { return false }
            let beganBehind = !active
            let drainAccountTag: String?
            let drainReadLc: Int64?
            if let pre = preallocatedReadLc {
                drainAccountTag = pre.accountTag
                drainReadLc = pre.readLc
            } else if countdownWorkLive {
                let canTag = s.stored?.enrolled == true && s.stored?.invalid == false && s.stored?.banned == false
                let tag = canTag ? s.own.flatMap { CountdownAccountTag.make(account: $0.account, ensuringIn: config.secrets) } : nil
                drainAccountTag = tag
                if let tag, !tag.isEmpty {
                    drainReadLc = await allocateCountdownLc(for: tag, in: startStore.base)
                } else {
                    drainReadLc = nil
                }
            } else {
                drainAccountTag = nil
                drainReadLc = nil
            }
            guard s.live, s.token == token, startStore.sameLease(s.store) else { return false }
            // What fills a room may have what it waits for by now.
            s.roomsGoneThrough = []
            queueDrains += 1
            defer { queueDrains -= 1 }
            // Before its first page is asked for: what came to the queue since may not be in it.
            let readAt = nowMs, began = ContinuousClock.now
            var asked: UInt64?
            var hasWaited = false
            var next: QueuePageAsk?
            defer { next?.page.cancel() }
            var isBehind = beganBehind, isInFront = false
            defer { if isInFront { endReadingInFront(s) } }
            var asksBehind: Set<UUID> = []
            var rowsLeft: UInt64?
            defer { endAsksBehind(&asksBehind, s) }
            var aheadID: UUID?
            defer { endAskEarly(&aheadID, s) }
            if s.queueResetOwed { await resetQueueCursor() }
            while !Task.isCancelled {
                let resets = s.queueResets
                let cursor = await committedQueue()
                #if DEBUG
                await queuePlaceReadForTest?()
                #endif
                // The session changed while reading the cursor.
                guard s.live, s.token == token, startStore.sameLease(s.store) else { return false }
                // What a read in front still holds is stored before one in the background asks.
                if !active, heldQueuePages > 0 {
                    endQueueHolds()
                    await waitForHeldQueuePages()
                    continue
                }
                if !active {
                    isBehind = true
                    if isInFront { endReadingInFront(s) }
                    isInFront = false
                } else if isBehind {
                    // It stays behind: each new read in front goes first, also one that connects again.
                    // A page already asked for in front is taken first: the read in front waits for it.
                    if s.queueReadsInFront > 0, next == nil {
                        await letReadInFrontGoFirst(s)
                        continue
                    }
                } else {
                    if !isInFront {
                        isInFront = true
                        startReadingInFront(s)
                    }
                    if hasPageComing(s) {
                        // Also when Plain leaves the front meanwhile: its rows come once.
                        while s.live, hasPageComing(s), !Task.isCancelled { await letPageBehindCome(s) }
                        continue
                    }
                }
                // The last page moved nothing and was not the head: the same question would get it
                // again, so this ends as a failed read does.
                if let asked, cursor <= asked {
                    await recordQueueReadCompletion(accountTag: drainAccountTag, readLc: drainReadLc, reachedHead: false, in: startStore.base)
                    return false
                }
                asked = cursor
                var page: Wire.QueuePage
                let isSmall: Bool, isHere: ContinuousClock.Instant
                do {
                    let asking: QueuePageAsk
                    if let early = next, early.after == cursor, early.resets == resets {
                        asking = early
                    } else {
                        next?.page.cancel()
                        endAsksBehind(&asksBehind, s)
                        // In the background nobody looks, and a read may end after any page: whole ones,
                        // so what belongs together is counted together.
                        asking = askQueuePage(
                            after: cursor, resets: resets, ask: active ? pagePace.queuePage(rowsLeft: rowsLeft) : nil, size: s.queuePage, token: token
                        )
                    }
                    next = nil
                    isSmall = asking.isSmall
                    if isBehind {
                        addAskBehind(asking, s)
                        asksBehind.insert(asking.id)
                    }
                    do {
                        (page, isHere) = try await withTaskCancellationHandler { try await asking.page.value } onCancel: { asking.page.cancel() }
                    } catch APIError.transport where asking.page.isCancelled && !Task.isCancelled {
                        // Given up for a read in front, and asked again behind it.
                        endAsksBehind(&asksBehind, s)
                        asked = nil
                        continue
                    }
                } catch {
                    if let error = error as? APIError {
                        if await resolveBareSessionInvalid(error, token: token) != nil { return false }
                        handleSessionError(error, token: token)
                        // An ack_ahead for an older session never resets another account's cursor.
                        if error.code == "ack_ahead", s.live, s.token == token, startStore.sameLease(s.store) { await resetQueueCursor() }
                    }
                    if !Task.isCancelled, s.live, s.token == token, startStore.sameLease(s.store) {
                        await recordQueueReadCompletion(accountTag: drainAccountTag, readLc: drainReadLc, reachedHead: false, in: startStore.base)
                    }
                    return false
                }
                // A page fetched as one account is never written into another's store.
                guard s.live, s.token == token, startStore.sameLease(s.store) else { return false }
                // As `ack_ahead`: the queue started again below this place (a restore). Taken for
                // the end, the rows numbered up to it would be acknowledged unread.
                if page.head < cursor || s.queueResetOwed || s.queueResets != resets {
                    if page.head < cursor { await resetQueueCursor() }
                    if !Task.isCancelled, s.live, s.token == token, startStore.sameLease(s.store) {
                        await recordQueueReadCompletion(accountTag: drainAccountTag, readLc: drainReadLc, reachedHead: false, in: startStore.base)
                    }
                    return false
                }
                await noteRetired(page.retiredPrekeys)
                // The session changed while noting retired prekeys.
                guard s.live, s.token == token, startStore.sameLease(s.store) else { return false }
                var hasExpired = cursor < page.expiredThrough
                var rows = (hasExpired ? [.expired(through: page.expiredThrough)] : []) + page.rows
                // A small page can end between a message and its edit or unsend. Unless the link is slow,
                // it waits in memory for the next one and both are one batch. One cut by its rows ends
                // where any page may.
                var isHeld = false, hasBegunAgain = false
                rowsLeft = page.rows.last.map { page.head > $0.q ? page.head - $0.q : 0 }
                if active, let left = rowsLeft, left > 0 {
                    isHeld = isSmall && page.rows.count < FixedChoices.messagesQueuePage && pagePace.nextComes(within: config.queuePageHold, rowsLeft: left)
                }
                // The next page is on its way while this one is stored. Not in the background, where a read
                // may end after any page, nor when a read in front waits for this page: it asks itself.
                let isFrontNext = isBehind && s.queueReadsInFront > 0
                if active, isHeld || !isFrontNext, let end = page.rows.last?.q, let left = rowsLeft, left > 0 {
                    let ahead = askQueuePage(after: end, resets: resets, ask: pagePace.queuePage(rowsLeft: left), size: s.queuePage, token: token)
                    next = ahead
                    if isBehind {
                        addAskBehind(ahead, s)
                        asksBehind.insert(ahead.id)
                    }
                    if isHeld { heldQueuePages += 1 }
                    // A failure is met above, once this page is applied.
                    if isHeld, await holdQueuePage(for: ahead.page, until: isHere + config.queuePageHold) {
                        switch await ahead.page.result {
                        case .success(let (joined, _)) where joined.head >= end:
                            guard s.live, !s.queueResetOwed, s.queueResets == resets else { break }
                            next = nil
                            await noteRetired(joined.retiredPrekeys)
                            if end < joined.expiredThrough {
                                hasExpired = true
                                rows.append(.expired(through: joined.expiredThrough))
                            }
                            rows += joined.rows
                            page = joined
                        case .success: hasBegunAgain = true
                        case .failure(let error): hasBegunAgain = (error as? APIError)?.code == "ack_ahead"
                        }
                    }
                    // This page is still the person's, but its numbers now name other rows.
                    if hasBegunAgain, s.queueResets == resets { s.stopAcks() }
                    endAskEarly(&aheadID, s)
                    aheadID = ahead.id
                    s.queueAsksEarly[ahead.id] = false
                    if next != nil { Task { await self.stopAcksIfBegunAgain(ahead, s.key) } }
                }
                // No write is larger than for one whole page.
                var applied = true
                for start in stride(from: 0, to: max(rows.count, 1), by: FixedChoices.messagesQueuePage + 1) where applied {
                    let batch = Array(rows[start..<min(start + FixedChoices.messagesQueuePage + 1, rows.count)])
                    applied = await process(batch, resets: resets, expecting: (token: token, store: startStore))
                }
                #if DEBUG
                await queuePageAppliedForTest?()
                #endif
                if let aheadID, s.queueAsksEarly[aheadID] == true { hasBegunAgain = true }
                if hasBegunAgain {
                    next?.page.cancel()
                    next = nil
                    if s.queueResets == resets {
                        // A store lent out meanwhile comes back with its old place.
                        s.queueResetOwed = true
                        if s.live, s.token == token, startStore.sameLease(s.store) { await resetQueueCursor() }
                    }
                    s.acksStopped = false
                    applied = false
                }
                if isHeld { heldQueuePageApplied() }
                endAsksBehind(&asksBehind, keeping: next?.id, s)
                if hasExpired, s.live, s.token == token { syncBlocksAfterExpiry() }
                // In the background Plain may stop once this returns: what batches owe is tried
                // first, also when nothing new came. Once: a failed one stays owed.
                if !active {
                    if rows.isEmpty, !hasWaited, s.telling == nil { tellServer() }
                    await s.telling?.value
                    hasWaited = true
                }
                guard applied else {
                    if !Task.isCancelled, s.live, s.token == token, startStore.sameLease(s.store) {
                        await recordQueueReadCompletion(accountTag: drainAccountTag, readLc: drainReadLc, reachedHead: false, in: startStore.base)
                    }
                    return false
                }
                if page.rows.isEmpty || (page.rows.last?.q ?? 0) >= page.head { break }
            }
            guard !Task.isCancelled, s.live, s.token == token, startStore.sameLease(s.store) else { return false }
            let took = UInt64(max(0, (ContinuousClock.now - began) / .milliseconds(1)))
            await noteQueueReadToEnd(at: readAt, serverAt: sampledServerNowMs.map { $0 - min($0, took) }, s)
            guard !Task.isCancelled, s.live, s.token == token, startStore.sameLease(s.store) else { return false }
            await recordQueueReadCompletion(accountTag: drainAccountTag, readLc: drainReadLc, reachedHead: true, in: startStore.base)
            queueCaughtUpOnce = true
            s.historyRetry.first.hasQueue = true
            queueDrainsCompleted += 1
            return true
        }
    }

    /// A page already asked for in the background is waited for: a small one beside it slows both, and
    /// what came of it would be lost. Only one that cannot come whole is ended.
    private func startReadingInFront(_ s: AccountSession) {
        s.queueReadsInFront += 1
        for ask in s.queueAsksBehind.values { endIfLate(ask) }
    }

    private func addAskBehind(_ ask: QueuePageAsk, _ s: AccountSession) {
        s.queueAsksBehind[ask.id] = ask
        if s.queueReadsInFront > 0 { endIfLate(ask) }
    }

    private func endIfLate(_ ask: QueuePageAsk) { ask.start.ifLate { [page = ask.page] in page.cancel() } }

    private func hasPageComing(_ s: AccountSession) -> Bool {
        s.queueAsksBehind.values.contains { !$0.page.isCancelled }
    }

    /// Returns once it is applied, or failed: the read in front asks from there.
    private func letPageBehindCome(_ s: AccountSession) async {
        let id = UUID(), key = s.key
        await withTaskCancellationHandler {
            await withCheckedContinuation { wait in
                guard hasPageComing(s), !Task.isCancelled else { return wait.resume() }
                queueReadsForPageBehind[id] = (key, wait)
            }
        } onCancel: {
            Task { await self.endWaitForPageBehind(id) }
        }
    }

    private func endWaitForPageBehind(_ id: UUID) { queueReadsForPageBehind.removeValue(forKey: id)?.wait.resume() }

    private func endAsksBehind(_ ids: inout Set<UUID>, keeping kept: UUID? = nil, _ s: AccountSession) {
        let ended = ids.filter { $0 != kept }
        guard !ended.isEmpty else { return }
        ids.subtract(ended)
        for id in ended { s.queueAsksBehind.removeValue(forKey: id)?.start.ifLate(nil) }
        for (id, read) in queueReadsForPageBehind where read.key == s.key { endWaitForPageBehind(id) }
    }

    /// Plain left the front, where reads begun in the background need not wait.
    func endWaitsBehindFront() {
        for id in Array(queueReadsBehind.keys) { endWaitBehind(id) }
    }

    func endQueueReadWaits(of key: SessionKey) {
        for (id, read) in queueReadsBehind where read.key == key { endWaitBehind(id) }
        for (id, read) in queueReadsForPageBehind where read.key == key { endWaitForPageBehind(id) }
    }

    /// When its answer said that the queue began again and nothing was reset since, the next read does it.
    private func endAskEarly(_ id: inout UUID?, _ s: AccountSession) {
        guard let ended = id else { return }
        id = nil
        if s.queueAsksEarly.removeValue(forKey: ended) == true { (s.queueResetOwed, s.acksStopped) = (true, false) }
    }

    /// `ahead` came while the page before it is being stored. That page is still the person's, but its
    /// numbers now name other rows.
    private func stopAcksIfBegunAgain(_ ahead: QueuePageAsk, _ key: SessionKey) async {
        let hasBegunAgain = switch await ahead.page.result {
        case .success(let (page, _)): page.head < ahead.after
        case .failure(let error): (error as? APIError)?.code == "ack_ahead"
        }
        guard hasBegunAgain, let s = scope, s.key == key, s.live, s.queueResets == ahead.resets else { return }
        // Its read has ended without a look at it: the next one resets.
        guard s.queueAsksEarly[ahead.id] != nil else {
            s.queueResetOwed = true
            s.telling?.cancel()
            s.telling = nil
            return
        }
        s.queueAsksEarly[ahead.id] = true
        s.stopAcks()
    }

    private func endReadingInFront(_ s: AccountSession) {
        s.queueReadsInFront -= 1
        guard s.queueReadsInFront == 0 else { return }
        for (id, read) in queueReadsBehind where read.key == s.key { endWaitBehind(id) }
    }

    private func letReadInFrontGoFirst(_ s: AccountSession) async {
        let id = UUID(), key = s.key
        await withTaskCancellationHandler {
            await withCheckedContinuation { wait in
                guard s.queueReadsInFront > 0, !Task.isCancelled else { return wait.resume() }
                queueReadsBehind[id] = (key, wait)
            }
        } onCancel: {
            Task { await self.endWaitBehind(id) }
        }
    }

    private func endWaitBehind(_ id: UUID) { queueReadsBehind.removeValue(forKey: id)?.wait.resume() }

    /// The page after `cursor`, on its way.
    private func askQueuePage(after cursor: UInt64, resets: Int, ask: PagePace.Ask?, size: PageSize, token: String) -> QueuePageAsk {
        let start = AnswerStart()
        let page = AnswerStart.$current.withValue(start) {
            Task { [api, pagePace] in
                (try await api.page("/v1/queue?after=\(cursor)&limit=", size: size, ask: ask, pace: pagePace, token: token) as Wire.QueuePage, isHere: ContinuousClock.now)
            }
        }
        return QueuePageAsk(after: cursor, resets: resets, isSmall: ask?.bytes != nil, page: page, start: start)
    }

    /// Waits for `next`, whatever its answer. False: `deadline` passed, Plain left the front, the
    /// network changed or the read was stopped first.
    private func holdQueuePage(for next: Task<(Wire.QueuePage, isHere: ContinuousClock.Instant), any Error>, until deadline: ContinuousClock.Instant) async -> Bool {
        let id = UUID()
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            self.endQueueHold(id, isHere: false)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { hold in
                guard active, !Task.isCancelled, ContinuousClock.now < deadline else { return hold.resume(returning: false) }
                queueHolds[id] = hold
                #if DEBUG
                queueHoldsBegunForTest += 1
                #endif
                Task {
                    _ = await next.result
                    self.endQueueHold(id, isHere: true)
                }
            }
        } onCancel: {
            Task { await self.endQueueHold(id, isHere: false) }
        }
    }

    private func endQueueHold(_ id: UUID, isHere: Bool) { queueHolds.removeValue(forKey: id)?.resume(returning: isHere) }

    func endQueueHolds() {
        for id in Array(queueHolds.keys) { endQueueHold(id, isHere: false) }
    }

    private func heldQueuePageApplied() {
        heldQueuePages -= 1
        guard heldQueuePages == 0 else { return }
        let waiting = heldQueuePageWaiters
        heldQueuePageWaiters = []
        for waiter in waiting { waiter.resume() }
    }

    /// Returns once no page is held.
    private func waitForHeldQueuePages() async {
        // Another may be held by the time this goes on.
        while heldQueuePages > 0 { await withCheckedContinuation { heldQueuePageWaiters.append($0) } }
    }

    private func recordQueueReadCompletion(accountTag: String?, readLc: Int64?, reachedHead: Bool, in store: MessagesStore) async {
        guard let accountTag, !accountTag.isEmpty, let readLc else { return }
        _ = try? await CountdownActionStore.recordQueueReadCompletion(
            accountTag: accountTag,
            readLc: readLc,
            reachedHead: reachedHead,
            in: store
        )
    }

    /// Blocks made on another phone may have been among the expired rows: the list is read again.
    private func syncBlocksAfterExpiry() {
        // iOS may end a wake before the answer: the next connect then reads them.
        if !active { blocksSyncOwed = true }
        if let s = scope, s.live, let token = s.token { Task { await self.syncBlocks(token: token) } }
    }

    private func noteRetired(_ retired: [Wire.RetiredPrekey]) async {
        guard let store, !retired.isEmpty else { return }
        let now = nowMs
        // A hint: the server names retired prekeys again, and the prekey upkeep reads the server.
        await store.attempt("messages.noteRetired") { db -> Void in
            for r in retired {
                try db.execute(
                    sql: "UPDATE own_prekey SET state = max(state, 1), watermark = ?, retired_at = coalesce(retired_at, ?) WHERE prekey_id = ?",
                    arguments: [Int64(r.watermark), Int64(now), r.prekeyID.data]
                )
            }
        }
    }

    /// In order, then acknowledges. False: a row could not be processed now (the network was needed
    /// and missing); the cursor stays before it. `resets`: `queueResets` when the rows were asked
    /// for: rows are taken at the queue position they were asked at.
    func process(_ rows: [Wire.QueueRow], resets: Int, expecting: (token: String, store: SessionStore)? = nil) async -> Bool {
        guard let s = scope else { return false }
        let key = s.key
        // One batch at a time, in arrival order: the stream and a queue page never interleave.
        let previous = s.processGate
        let task = Self.$bound.withValue(key) {
            Task { [weak self] () -> Bool in
                _ = await previous?.value
                guard let self else { return false }
                return await self.processIfCurrent(rows, resets: resets, expecting: expecting)
            }
        }
        s.processGate = Self.$bound.withValue(key) { Task { _ = await task.value } }
        return await task.value
    }

    private func processIfCurrent(_ rows: [Wire.QueueRow], resets: Int, expecting: (token: String, store: SessionStore)?) async -> Bool {
        // A batch queued under one account never starts under another.
        guard let s = scope else { return false }
        // A page fetched as one account is never written into another's store.
        if let expecting, s.token != expecting.token || !expecting.store.sameLease(s.store) { return false }
        guard !s.queueResetOwed, s.queueResets == resets else { return false }
        queuePositionMoved.withLock { $0 = false }
        return await processNow(rows, resets: resets)
    }

    private func processNow(_ rows: [Wire.QueueRow], resets: Int) async -> Bool {
        guard !rows.isEmpty else { return true }
        // The session these rows are read under: a late error never ends a newer one.
        guard let s = scope, let startStore = s.store, let used = s.token else { return false }
        // Unread, the rows wait: one already taken would count as new, and one that may be this old
        // as too old.
        guard await loadKeeping(s), var cursor = await committedQueue(in: startStore) else { return false }
        let before = cursor
        // The session changed while reading the cursor.
        guard s.live, s.token == used, startStore.sameLease(s.store) else { return false }
        var touched = Set<ID16>()
        var unnotifiedCommitted = Set<ID16>()
        var ok = true
        let canBatch = rows.count > 1 && queueRowBeforeHandle == nil && applyAfterCommit == nil && applyAfterWrite == nil
        var isRefused = false
        if canBatch {
            let pendingRows = rows.filter { $0.q > cursor }
            let envelopeRows = pendingRows.compactMap { row -> Wire.EnvelopeRow? in
                if case .envelope(let e) = row { return e }
                return nil
            }
            struct SenderDevice: Hashable, Sendable {
                let account: ID16
                let device: ID16
            }
            var keysBySender: [SenderDevice: [ID16]] = [:]
            for e in envelopeRows {
                keysBySender[SenderDevice(account: e.senderAccount, device: e.senderDevice), default: []].append(e.clientID)
            }
            let groupedKeys = keysBySender
            let conversations = Set(envelopeRows.map(\.conversationID))
            let preloaded: (held: Set<String>, replayed: Set<ReplayKey>, waiting: [ID16: UInt64])
            do {
                preloaded = try await startStore.read { db -> (held: Set<String>, replayed: Set<ReplayKey>, waiting: [ID16: UInt64]) in
                    let held = try String.fetchSet(db, sql: "SELECT DISTINCT conversation_server_id FROM held_commit")
                    var seen = Set<ReplayKey>()
                    // As in `isReplayed`.
                    let waited = Set(try Self.unansweredSends(in: db).filter(\.unsent).map(\.client))
                    for (sender, clientIDs) in groupedKeys {
                        let uniqueIDs = Array(Set(clientIDs))
                        for start in stride(from: 0, to: uniqueIDs.count, by: 200) {
                            let chunk = uniqueIDs[start..<min(start + 200, uniqueIDs.count)]
                            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                            var args = StatementArguments([sender.account.uuidString, sender.device.uuidString])
                            args += StatementArguments(chunk.map(\.bytes))
                            let found = try Data.fetchAll(
                                db,
                                sql: "SELECT client_id FROM replay WHERE sender_account = ? AND sender_device = ? AND client_id IN (\(placeholders))",
                                arguments: args
                            )
                            for raw in found {
                                if let cid = ID16(raw), !waited.contains(cid.uuidString) {
                                    seen.insert(ReplayKey(senderAccount: sender.account, senderDevice: sender.device, clientID: cid))
                                }
                            }
                        }
                    }
                    var waiting = [ID16: UInt64]()
                    for id in try String.fetchAll(db, sql: "SELECT DISTINCT conversation_server_id FROM held_envelope").compactMap(ID16.init(uuidString:))
                    where conversations.contains(id) { waiting[id] = try Self.waitingVersion(id, in: db) }
                    return (held, seen, waiting)
                }
            } catch {
                let e = error as NSError
                Self.log.error("queue preload waits: \(e.domain, privacy: .public) \(e.code, privacy: .public)")
                // The look is part of the write: a page it cannot read holds the queue as surely.
                noteStoreFailure(.queue, error, in: startStore)
                return false
            }
            guard s.live, s.token == used, startStore.sameLease(s.store) else { return false }
            let senders = Array(Set(envelopeRows.map(\.senderAccount)))
            if !senders.isEmpty { await loadPins(senders) }
            guard s.live, s.token == used, startStore.sameLease(s.store) else { return false }

            enum QueueBatchOp: Sendable {
                case commitOnly(q: UInt64)
                case void(Wire.VoidRow)
                case duplicate(conversation: ID16, seq: UInt64, q: UInt64)
                case envelope(PreparedApply, conversation: ID16, sender: ID16, endTyping: Bool, q: UInt64)

                var q: UInt64 {
                    switch self {
                    case .commitOnly(let q), .duplicate(_, _, let q), .envelope(_, _, _, _, let q): q
                    case .void(let r): r.q
                    }
                }
            }

            var heldCommits = preloaded.held
            // The version waiting envelopes name: a row it matters to goes to `handle`.
            var waiting = preloaded.waiting
            var batchReplays = preloaded.replayed
            var batch: [QueueBatchOp] = []
            // Staged chains stay local until the write commits, so a rollback leaves concurrent
            // updates to `s.chains` intact.
            var stagedChains: [ID16: MembershipChain] = [:]
            let batchKeys = accountDataKeys()
            let batchCountdownAccountTag = s.own.flatMap { CountdownAccountTag.make(account: $0.account, readingFrom: config.secrets) }
            var stagedThrough = cursor

            func flushBatch(
                _ ops: [QueueBatchOp], chains: [ID16: MembershipChain]
            ) async throws -> (lastQ: UInt64, touched: Set<ID16>, notified: Set<ID16>) {
                guard let lastQ = ops.last?.q else { return (0, [], []) }
                guard s.live, s.token == used, s.queueResets == resets, let writeStore = s.store, startStore.sameLease(writeStore) else {
                    throw StoreRetired()
                }
                let parkedOwn = s.own
                let parkedShownName = ownShownName
                let parkedNow = nowMs
                let parkedWaits = waitsSQL()
                let parkedTeam = config.plainTeam
                let parkedTeamKey = config.plainTeamKey
                let parkedGate = teamLogGate
                #if DEBUG
                let beforeCommitHook = queueBatchBeforeCommitForTest
                #endif
                let results = try await writeStore.write { db -> [(PreparedApply, ApplyResult, ID16, ID16, Bool)] in
                    try self.checkQueuePosition()
                    var applied: [(PreparedApply, ApplyResult, ID16, ID16, Bool)] = []
                    for op in ops {
                        switch op {
                        case .commitOnly(let q):
                            try Self.commitQueue(q, in: db)
                        case .void(let r):
                            try Self.passVoid(r, beganAgain: resets > 0, in: db)
                        case .duplicate(let conversation, let seq, let q):
                            try Self.noteIngest(conversation, seq: seq, in: db)
                            try Self.commitQueue(q, in: db)
                        case .envelope(let prepared, let conversation, let sender, let endTyping, _):
                            var result = try prepared.write(db)
                            let parked = result.parked
                            result.parked = []
                            applied.append((prepared, result, conversation, sender, endTyping))
                            if !parked.isEmpty, let own = parkedOwn {
                                let ctx = ApplyContext(
                                    own: own, ownShownName: parkedShownName, now: parkedNow,
                                    waits: parkedWaits, keys: batchKeys,
                                    countdownAccountTag: batchCountdownAccountTag,
                                    plainTeam: parkedTeam, plainTeamKey: parkedTeamKey, teamLogGate: parkedGate
                                )
                                for (parkedPrepared, parkedResult) in try Self.applyParkedInTransaction(parked, conversation: conversation, context: ctx, in: db) {
                                    applied.append((parkedPrepared, parkedResult, conversation, parkedPrepared.fields.senderAccount, false))
                                }
                            }
                        }
                    }
                    #if DEBUG
                    if let beforeCommitHook { try beforeCommitHook() }
                    #endif
                    return applied
                }
                if s.live, s.token == used, startStore.sameLease(s.store) {
                    // Only the committed receive watermark goes into the current chain: membership
                    // updates made during the write (`ahead`, `unverifiable`) stay.
                    for (cid, updatedChain) in chains {
                        if var current = s.chains[cid] {
                            _ = current.admit(rowSeq: updatedChain.lastRowSeq)
                            s.chains[cid] = current
                        }
                    }
                }
                var batchTouched = Set<ID16>()
                var notified = Set<ID16>()
                if !results.isEmpty {
                    var committed = Set<String>()
                    var removed: [ID16: [ID16]] = [:]
                    for (prepared, result, conversation, _, _) in results {
                        notified.insert(conversation)
                        committed.insert(conversation.uuidString)
                        if case .sync(.deleteConversation(let target, _, _)) = prepared.body {
                            notified.insert(target)
                            committed.insert(target.uuidString)
                        }
                        for (cid, ids) in result.removed {
                            removed[cid, default: []].append(contentsOf: ids)
                        }
                    }
                    emit(.messagesCommitted(conversationIDs: Array(committed), removedMessages: Self.removedMessageUUIDs(removed)))
                }
                for (prepared, result, conversation, sender, endTyping) in results {
                    batchTouched.insert(conversation)
                    await finishApplyBody(prepared, result: result, emitCommitted: false)
                    if s.live { resendUnreached(to: sender, seenAt: prepared.fields.at) }
                    if s.live, endTyping, s.typingIn[conversation]?[sender] != nil {
                        s.typingEndedInBatch.append((conversation, sender))
                    }
                }
                return (lastQ, batchTouched, notified)
            }

            for row in pendingRows {
                guard row.q > stagedThrough else { continue }
                guard s.live, s.token == used, startStore.sameLease(s.store) else {
                    ok = false
                    break
                }
                var staged = false
                var namedHere: UInt64 = 0
                switch row {
                case .void(let r):
                    batch.append(.void(r))
                    staged = true
                case .unknown(let kind, let q):
                    Self.log.error("queue row \(q) (\(kind, privacy: .public)) does not read here; passed over")
                    batch.append(.commitOnly(q: q))
                    staged = true
                case .envelope(let e):
                    if !heldCommits.contains(e.conversationID.uuidString), let own = s.own {
                        let now = nowMs
                        let prekey = (try? e.prekey()).flatMap { cachedPrekey($0) }
                        let sealed = try? e.sealed()
                        let plaintext: EnvelopePlaintext? = if let prekey, let sealed {
                            try? Envelope.open(sealed, prekey: prekey, recipientAccount: own.account, recipientDevice: own.device)
                        } else { nil }
                        namedHere = plaintext?.header.membershipVersion ?? 0
                        var candidateChain: MembershipChain?
                        if let existing = stagedChains[e.conversationID] {
                            candidateChain = existing
                        } else {
                            // One that cannot be read now leaves the row to `handle`, which waits.
                            candidateChain = try? await storedChain(of: e.conversationID)
                        }
                        guard s.live, s.token == used, startStore.sameLease(s.store) else {
                            ok = false
                            break
                        }
                        var admitted = true
                        if var c = candidateChain {
                            if c.admit(rowSeq: e.seq) {
                                candidateChain = c
                            } else {
                                admitted = false
                            }
                        }
                        if !admitted {
                            batch.append(.commitOnly(q: e.q))
                            staged = true
                        } else if let plaintext, let prekeyID = prekey?.prekeyID,
                                  !hasCommitsAhead(candidateChain, through: waiting[e.conversationID] ?? 0, before: e.seq) {
                            let rk = ReplayKey(senderAccount: e.senderAccount, senderDevice: e.senderDevice, clientID: e.clientID)
                            let outcome = Opening.check(
                                plaintext, row: e.fields, own: own.named(ownShownName), prekeyID: prekeyID, nowMs: now, keeping: s.kept,
                                context: OpeningState(
                                    pin: s.trust[e.senderAccount], replayed: batchReplays.contains(rk), chain: candidateChain, removalClockMs: s.removalClockMs(now)
                                )
                            )
                            switch outcome {
                            case .accepted(let opened):
                                let deferToSingle: Bool = switch opened.body {
                                case .unsend, .sync(.deleteConversation), .unknown(kind: "met"), .resend: true
                                default: false
                                }
                                if !deferToSingle,
                                   let prepared = prepareApplyBody(
                                       opened, fields: Wire.EnvelopeFields(e), heldID: nil, keys: batchKeys,
                                       countdownAccountTag: batchCountdownAccountTag
                                   ) {
                                    if let candidateChain {
                                        stagedChains[e.conversationID] = candidateChain
                                    }
                                    if e.envelopeClass != .ephemeral { batchReplays.insert(rk) }
                                    let endTyping = opened.header.envelopeClass == .message && opened.body.kind != .reaction
                                    batch.append(.envelope(prepared, conversation: e.conversationID, sender: e.senderAccount, endTyping: endTyping, q: e.q))
                                    staged = true
                                }
                            case .failed(.duplicate):
                                if let candidateChain {
                                    stagedChains[e.conversationID] = candidateChain
                                }
                                batch.append(.duplicate(conversation: e.conversationID, seq: e.seq, q: e.q))
                                staged = true
                            default:
                                break
                            }
                        }
                    }
                default:
                    break
                }
                if !ok { break }
                if staged {
                    stagedThrough = row.q
                    #if DEBUG
                    if let hook = queueBatchAfterStageForTest { await hook(batch.count) }
                    #endif
                    continue
                }
                do {
                    if !batch.isEmpty {
                        let ops = batch
                        let chains = stagedChains
                        batch = []
                        stagedChains = [:]
                        let flushed = try await flushBatch(ops, chains: chains)
                        cursor = flushed.lastQ
                        touched.formUnion(flushed.touched)
                        unnotifiedCommitted.subtract(flushed.notified)
                    }
                    guard s.live, s.token == used, s.queueResets == resets, startStore.sameLease(s.store) else {
                        ok = false
                        break
                    }
                    if let conversation = try await handle(row) {
                        touched.insert(conversation)
                        // A single envelope already emitted `.messagesCommitted` inside
                        // `applyBody`.
                        if case .envelope = row {} else {
                            unnotifiedCommitted.insert(conversation)
                        }
                    }
                    cursor = row.q
                    stagedThrough = row.q
                    switch row {
                    case .commit, .deviceList:
                        guard s.live, s.token == used, let readStore = s.store, startStore.sameLease(readStore) else {
                            ok = false
                            break
                        }
                        heldCommits = try await readStore.read { db in
                            try String.fetchSet(db, sql: "SELECT DISTINCT conversation_server_id FROM held_commit")
                        }
                    // It may wait now itself.
                    case .envelope(let e) where namedHere <= JSONValue.maxInt: waiting[e.conversationID] = max(waiting[e.conversationID] ?? 0, namedHere)
                    default: break
                    }
                    if !ok { break }
                } catch where Self.isFinalForRow(error) {
                    isRefused = true
                    break
                } catch {
                    handleSessionError(error, token: used)
                    let e = error as NSError
                    Self.log.error("queue row \(row.q) (\(row.kind, privacy: .public)) waits: \(e.domain, privacy: .public) \(e.code, privacy: .public)")
                    noteStoreFailure(.queue, error, in: startStore)
                    ok = false
                    break
                }
            }
            if ok, !batch.isEmpty {
                do {
                    let ops = batch
                    let chains = stagedChains
                    batch = []
                    stagedChains = [:]
                    let flushed = try await flushBatch(ops, chains: chains)
                    cursor = flushed.lastQ
                    touched.formUnion(flushed.touched)
                    unnotifiedCommitted.subtract(flushed.notified)
                } catch where Self.isFinalForRow(error) {
                    isRefused = true
                } catch {
                    handleSessionError(error, token: used)
                    let e = error as NSError
                    Self.log.error("queue batch waits: \(e.domain, privacy: .public) \(e.code, privacy: .public)")
                    noteStoreFailure(.queue, error, in: startStore)
                    ok = false
                }
            }
        }
        // One at a time finds the row a batch was refused for, and leaves the others alone.
        if !canBatch || isRefused {
            for row in rows {
                // A repeated `q` is skipped (rule 7).
                guard row.q > cursor else { continue }
                guard s.live, s.token == used, startStore.sameLease(s.store) else {
                    ok = false
                    break
                }
                if let hook = queueRowBeforeHandle { await hook() }
                // Right before `handle`, with no suspension in between, so a session switch
                // mid-batch never writes a row into another account's store.
                guard s.live, s.token == used, s.queueResets == resets, startStore.sameLease(s.store) else {
                    ok = false
                    break
                }
                do {
                    if let conversation = try await handleOrFile(row) {
                        touched.insert(conversation)
                        // A single envelope already emitted `.messagesCommitted` inside
                        // `applyBody`.
                        if case .envelope = row {} else {
                            unnotifiedCommitted.insert(conversation)
                        }
                    }
                } catch {
                    handleSessionError(error, token: used)
                    let e = error as NSError
                    Self.log.error("queue row \(row.q) (\(row.kind, privacy: .public)) waits: \(e.domain, privacy: .public) \(e.code, privacy: .public)")
                    noteStoreFailure(.queue, error, in: startStore)
                    ok = false
                    break
                }
                cursor = row.q
            }
        }
        if ok, cursor > before { noteStoreSuccess(.queue, in: startStore) }
        if !unnotifiedCommitted.isEmpty {
            // As soon as the rows commit, before the network acknowledgement. Conversations
            // `flushBatch` already told of are left out.
            emit(.messagesCommitted(conversationIDs: unnotifiedCommitted.map(\.uuidString)))
        }
        if !touched.isEmpty {
            // Right after the commit, before the acknowledgement and receipts, so a committed
            // cancel, extend or answer acts even when the network stalls.
            notifyCountdownDrained()
        }
        // A batch whose session changed leaves everything after the loop to the new account's own
        // work.
        guard s.live, s.token == used, startStore.sameLease(s.store) else { return false }
        // What is committed is shown before any request of this batch: a stalled link holds only the
        // requests. The read state and the late cards settle first, so nothing is shown and then
        // taken back.
        let reads = !s.pendingRead.isEmpty
        let hasReceipts = await storeReceipts()
        guard s.live, s.token == used, startStore.sameLease(s.store) else { return false }
        if !touched.isEmpty {
            // A mention card of a comment deleted within its window, arriving late as a copy from
            // another of the account's phones, is taken back now.
            await takeBackLateMentionCards(untilCovered: true)
            guard s.live, s.token == used, startStore.sameLease(s.store) else { return false }
            await publishAll()
            guard s.live, s.token == used, startStore.sameLease(s.store) else { return false }
            for conversation in touched { emit(.messagesChanged(conversationID: conversation.uuidString)) }
            notifyCountdownDrained()
        } else if hasReceipts, reads {
            // Owed reads, stored with this batch: the unread counts they moved show now.
            await publishAll()
            guard s.live, s.token == used, startStore.sameLease(s.store) else { return false }
        } else {
            // A device list or a deleted account changes what the extensions trust, with no
            // conversation to publish: their copy is written now.
            await writeTrustSnapshotIfNeeded()
            guard s.live, s.token == used, startStore.sameLease(s.store) else { return false }
        }
        // After the messages are told: a typing bubble leaves as its person's message arrives.
        let ended = s.typingEndedInBatch
        s.typingEndedInBatch = []
        for (conversation, account) in ended {
            guard s.live, s.token == used, startStore.sameLease(s.store) else { return false }
            await typingEnded(by: account, in: conversation)
        }
        guard s.live, s.token == used, startStore.sameLease(s.store) else { return false }
        tellServer(afterBatch: true)
        return ok
    }

    /// Acknowledges what is committed (rule 1). A failed acknowledgement repeats with the next
    /// batch, and on the next connect. An acknowledgement and its answer belong to the same queue
    /// position. Only `tellServer` calls it, so there is one at a time.
    func ackCommitted() async {
        guard let s = scope, let startStore = s.store, let token = s.token, !s.queueResetOwed, !s.acksStopped else { return }
        let resets = s.queueResets
        let marks = try? await startStore.read { db in
            try Row.fetchOne(db, sql: "SELECT queue_committed, queue_acked FROM account WHERE id = 1")
                .map { (committed: UInt64($0["queue_committed"] as Int64), acked: UInt64($0["queue_acked"] as Int64)) }
        }
        guard s.live, s.token == token, startStore.sameLease(s.store), !s.queueResetOwed, !s.acksStopped, s.queueResets == resets else { return }
        guard let marks = marks ?? nil else { return }
        // Never past what is committed: a row whose effect did not commit is still the server's to
        // send again.
        let target = marks.committed
        guard target > marks.acked else { return }
        if await serverWantsNone(of: .acks) { return }
        guard s.live, s.token == token, startStore.sameLease(s.store), !s.queueResetOwed, !s.acksStopped, s.queueResets == resets else { return }
        let answer: Wire.AckResponse
        do {
            answer = try await api.call("POST", "/v1/queue/ack", token: token, body: Wire.AckRequest(through: target))
        } catch {
            handleBestEffortSessionError(error, session: s.key, token: token)
            guard s.live, s.token == token, startStore.sameLease(s.store) else { return }
            if error.code == "ack_ahead", s.queueResets == resets { return queueBeganAgain(s) }
            if let asked = error.askedWait { _ = await serverAsksToWait(.acks, asked, s, in: startStore) }
            return
        }
        guard s.live, s.token == token, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
        s.hasReadAgain = false
        // Lost, the next batch or connect acknowledges again (the server takes a repeat).
        await writeStore.attempt("messages.ackMark") { db -> Void in
            try db.execute(
                sql: "UPDATE account SET queue_acked = max(queue_acked, ?) WHERE id = 1 AND queue_committed >= ?",
                arguments: [Int64(answer.ackedThrough), Int64(target)]
            )
        }
    }

    /// The queue began again below this phone's place. The open stream goes on at the old place, on the
    /// server too, and tells nothing below it: a new one reads the queue from its start first. Once
    /// until the server takes an acknowledgement: one that refuses every place is not asked in a circle.
    private func queueBeganAgain(_ s: AccountSession) {
        s.queueResetOwed = true
        guard !s.hasReadAgain else { return }
        s.hasReadAgain = true
        // In the background there is no stream, and the next read does it.
        guard active, s.streamTask != nil else { return }
        s.streamTask?.cancel()
        s.streamTask = nil
        startLoops()
    }

    /// Inside the transaction that holds the row's effect.
    nonisolated func commitQueue(_ q: UInt64, in db: Database) throws {
        try checkQueuePosition()
        try Self.commitQueue(q, in: db)
    }

    private struct QueuePositionMoved: Error {}

    /// Inside a row's transaction: a row is stored at the queue position it was read at.
    nonisolated func checkQueuePosition() throws {
        if queuePositionMoved.withLock({ $0 }) { throw QueuePositionMoved() }
    }

    nonisolated static func commitQueue(_ q: UInt64, in db: Database) throws {
        try db.execute(sql: "UPDATE account SET queue_committed = max(queue_committed, ?) WHERE id = 1", arguments: [Int64(q)])
    }

    /// The error is about the row itself, and a retry meets it again: the server says what the row
    /// needs is not there, or the store refuses its values. Anything else (no network, a full or
    /// locked store, a session to renew) may pass, and the row waits.
    nonisolated static func isFinalForRow(_ error: any Error) -> Bool {
        if let error = error as? APIError { return error.status == 404 && error.code == "not_found" }
        guard let error = error as? DatabaseError else { return false }
        return [SQLITE_CONSTRAINT, SQLITE_MISMATCH, SQLITE_TOOBIG].contains(error.resultCode)
    }

    /// `handle`; a row refused for good is filed as processed, so the rows behind it go on
    /// (protocol §11). A message then leaves the placeholder of one that could not be opened.
    private func handleOrFile(_ row: Wire.QueueRow) async throws -> ID16? {
        do { return try await handle(row) } catch where Self.isFinalForRow(error) {
            let e = error as NSError
            Self.log.error("queue row \(row.q) (\(row.kind, privacy: .public)) refused: \(e.domain, privacy: .public) \(e.code, privacy: .public)")
        }
        guard let s = scope, s.live, let store = s.store, let own = s.own else { throw StoreRetired() }
        if case .envelope(let e) = row {
            do {
                try await recordFailure(e, result: 0, placeholder: e.envelopeClass == .message && e.senderAccount != own.account)
                return e.conversationID
            } catch where Self.isFinalForRow(error) {}
        }
        try await store.write { db in try self.commitQueue(row.q, in: db) }
        return nil
    }

    /// A room is full, and what fills it was not gone through since the queue was last asked for:
    /// what it waits for may be there by now.
    enum FullRoom: Error, Hashable {
        /// For what waits behind this conversation's commits.
        case behindCommits(ID16)
        /// For what waits for a list, an Accept or a group that is not here.
        case ofAccounts
    }

    private func handle(_ row: Wire.QueueRow) async throws -> ID16? {
        var tried = Set<FullRoom>()
        while true {
            do {
                let taken = try await handleOnce(row)
                // It had room after all: the next full one has tries of its own.
                if let s = scope { for room in tried where !s.roomsGoneThrough.contains(room) { s.roomTries[room] = nil } }
                return taken
            } catch let room as FullRoom {
                // Still full, and not everything got an answer: the row waits, as with any
                // connection that went.
                guard let s = scope, let startStore = s.store, tried.insert(room).inserted else { throw APIError.transport }
                await goThrough(room, s)
                guard s.live, startStore.sameLease(s.store) else { throw StoreRetired() }
            }
        }
    }

    private func goThrough(_ room: FullRoom, _ s: AccountSession) async {
        let isAnswered: Bool
        switch room {
        case .behindCommits(let conversation):
            let areTried = await resumeHeldCommits(of: conversation).unanswered?.isEmpty == true
            isAnswered = await recheckHeld(.conversation(conversation)) && areTried
        case .ofAccounts:
            let areTried = await resumeHeldCommits().unanswered?.isEmpty == true
            isAnswered = await recheckHeld(.all) && areTried
        }
        let tries = isAnswered ? 0 : (s.roomTries[room] ?? 0) + 1
        s.roomTries[room] = isAnswered ? nil : tries
        if isAnswered || tries >= FixedChoices.messagesFullRoomTries { s.roomsGoneThrough.insert(room) }
    }

    private func handleOnce(_ row: Wire.QueueRow) async throws -> ID16? {
        guard let s = scope, let startStore = s.store, let own = s.own else { return nil }
        let now = nowMs
        switch row {
        case .envelope(let e):
            do { return try await handleEnvelope(e) } catch {
                // The row waits: the chain it advanced in memory is read again from the store, so
                // the retry is not taken for a repeat.
                if s.live { s.chains[e.conversationID] = nil }
                throw error
            }
        case .commit(let c):
            do { return try await handleCommit(c) } catch {
                // The row waits: a chain moved in memory before its write failed is read again from
                // the store, so the retry applies the commit and saves it.
                if s.live { s.chains[c.conversationID] = nil }
                throw error
            }
        case .deviceList(let r):
            let before = Set(s.trust[r.accountID]?.head.list.devices.map(\.deviceID) ?? [])
            if let list = try? r.list.parsed(), list.list.accountID == r.accountID {
                let count = try await startStore.read { db in try db.queueCount() }
                // The row is done in the same write as what it decided, or it comes again.
                try await offerList(list, of: r.accountID, source: .queueRow(QueuePlace(count: UInt64(count), number: r.q))) { db in try self.commitQueue(r.q, in: db) }
                if s.live { s.offered[r.accountID] = nil }
            } else {
                try await startStore.write { db in try self.commitQueue(r.q, in: db) }
            }
            guard s.live, startStore.sameLease(s.store) else { return nil }
            await resumeHeldNow(from: r.accountID)
            guard s.live else { return nil }
            friendMayBeBack(r.accountID, .devices)
            // A friend's new device learns this account's name and its groups' names.
            let after = Set(s.trust[r.accountID]?.head.list.devices.map(\.deviceID) ?? [])
            if r.accountID != own.account, !before.isEmpty, !after.subtracting(before).isEmpty { await resendAccountData(to: r.accountID) }
            if !after.subtracting(before).isEmpty { resendUnreached(to: r.accountID) }
            // This account's own new phone gets its groups' photos from this one: its history may
            // name a copy the server no longer has. The queue does not wait for the upload. A
            // friend's new phone has them with the next fresh copy.
            if s.live, r.accountID == own.account, !before.isEmpty, !after.subtracting(before).isEmpty {
                Task { await self.repeatGroupPhotosToOwnPhones() }
                Task { await self.tellOwnDevices() }
            }
            return nil
        case .accountDeleted(let r):
            _ = try await settleTrust([TrustItem(account: r.accountID, event: .deleted(nil))]) { db in try self.commitQueue(r.q, in: db) }[0].get()
            guard s.live, startStore.sameLease(s.store) else { return nil }
            // What waited for them says that it will not go.
            friendMayBeBack(r.accountID, .devices)
            return r.accountID
        case .conversationState(let r):
            let state: StoredConversationState = switch r.state { case .accepted: .active; case .request: .request; case .deleted: .deleted }
            let muted = r.mutedUntil, generation = r.generation
            let ownAccount: ID16? = own.account
            let keys = accountDataKeys()
            let forget = try await startStore.write { db -> [ForgetTarget] in
                var forget = [ForgetTarget]()
                if let id = try db.conversationRowID(r.conversationID) {
                    // The row is the server's and unsigned. `deleted` clears only a request this
                    // account deleted on another device, never an accepted conversation's history
                    // (wire §8); deleting a whole conversation travels signed, as a `sync`. Nor
                    // does it make an accepted conversation a request again, so no pair of rows can
                    // erase one.
                    let current = try db.int("SELECT state FROM conversation WHERE id = ?", [id]).flatMap(StoredConversationState.init(rawValue:))
                    let pendingOrGone = current == .request || current == .deleted
                    let moves = switch state {
                    case .active: pendingOrGone
                    case .request: try pendingOrGone || (current == .active && Self.neverAnswered(id, own: ownAccount, in: db))
                    case .deleted: pendingOrGone
                    default: false
                    }
                    let clears = state == .deleted && moves
                    if moves {
                        try db.execute(sql: "UPDATE conversation SET state = ? WHERE id = ?", arguments: [state.rawValue, id])
                        // A new request: an Accept tapped here for the earlier one is owed no
                        // statement (protocol §10A). Deleted on another device of the account:
                        // refused here too.
                        if state == .request, current != .request { try db.execute(sql: "UPDATE conversation SET accept_owed = 0 WHERE id = ?", arguments: [id]) }
                        if state == .deleted { try db.execute(sql: "UPDATE conversation SET \(Self.refusedSQL) WHERE id = ?", arguments: [id]) }
                    }
                    try db.execute(
                        sql: "UPDATE conversation SET muted_until = ?, request_generation = coalesce(?, request_generation) WHERE id = ?",
                        arguments: [muted.map { Int64($0) }, generation.map { Int64($0) }, id]
                    )
                    if clears {
                        forget = try Self.forgetTargets(id, server: r.conversationID, through: nil, in: db)
                        try Self.clearConversation(id, in: db)
                        try Self.noteForget(forget, keys: keys, in: db)
                    }
                }
                try self.commitQueue(r.q, in: db)
                return forget
            }
            if !forget.isEmpty {
                emit(.messagesCommitted(
                    conversationIDs: [r.conversationID.uuidString],
                    removedMessages: Self.removedMessageUUIDs([r.conversationID: forget.map(\.client)])
                ))
            }
            guard s.live else { return nil }
            if !forget.isEmpty { Task { await self.flushHistory() } }
            if state == .deleted {
                notifyCountdownDeleteConversation()
                // Deleted on another phone: its photo's file goes here now, not at some later
                // sweep.
                await sweepAttachmentFiles()
            } else if state == .active {
                // Accepted on another phone: its photo is fetched from now on.
                Task { await self.fetchPendingGroupPhotos() }
            }
            return r.conversationID
        case .requestAccepted(let r):
            try await takeAcceptRow(r, nowMs: now)
            return r.conversationID
        case .block(let r):
            s.blockChanges += 1
            let team = config.plainTeam
            let preparedCut: PreparedBlockCut?
            if r.blocked {
                preparedCut = await prepareBlockCut(for: r.accountID.uuidString)
            } else {
                preparedCut = nil
            }
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return nil }
            let sampledNow = sampledServerNowMs
            let (affectedDMs, appliedCutLc) = try await writeStore.write { db -> ([String], Int64?) in
                var cutLc: Int64? = nil
                if r.blocked {
                    try db.execute(sql: "INSERT OR IGNORE INTO block (account_id, blocked_at) VALUES (?, ?)", arguments: [r.accountID.uuidString, Int64(now)])
                    try Self.dropOwedAccepts(of: r.accountID.uuidString, in: db)
                    if r.accountID == team, let team {
                        try Self.teamForgetBlocked(nowMs: now, in: db)
                        try Self.withdrawTeamBodies(team: team, serverSince: r.at, nowMs: now, in: db)
                    }
                    if let preparedCut {
                        cutLc = try Self.applyBlockCutInTransaction(
                            accountTag: preparedCut.accountTag,
                            senderAccountID: r.accountID.uuidString,
                            preallocatedCutLc: preparedCut.cutLc,
                            nowMs: now,
                            sampledNowMs: sampledNow,
                            in: db
                        )
                    }
                } else {
                    try db.execute(sql: "DELETE FROM block WHERE account_id = ?", arguments: [r.accountID.uuidString])
                }
                let dms = try String.fetchAll(
                    db,
                    sql: """
                        SELECT c.server_id FROM conversation c JOIN contact p ON p.id = c.peer_contact_id
                        WHERE c.kind = 0 AND p.account_id = ?
                        """,
                    arguments: [r.accountID.uuidString]
                )
                try self.commitQueue(r.q, in: db)
                return (dms, cutLc)
            }
            if let preparedCut, let appliedCutLc {
                finishBlockCutJournalSync(accountTag: preparedCut.accountTag, cutLc: appliedCutLc)
            }
            if !affectedDMs.isEmpty {
                // Right after the block commits, before any suspension, so a waiting mention tap
                // cannot open the blocked sender's page.
                emit(.messagesCommitted(conversationIDs: affectedDMs))
                if let hook = applyAfterCommit { await hook() }
            }
            guard s.live else { return nil }
            // Blocked on another of the account's devices: their bubble leaves here too.
            if r.blocked {
                await typingEnded(byBlocked: r.accountID)
                if let preparedCut, let appliedCutLc {
                    await appendJournalBlockCutIfNeeded(
                        accountTag: preparedCut.accountTag,
                        senderAccountID: r.accountID.uuidString,
                        cutLc: appliedCutLc,
                        nowMs: now
                    )
                }
                notifyCountdownBlock()
            } else {
                notifyCountdownDrained()
                friendMayBeBack(r.accountID, .ask)
            }
            // Plain Team blocked or unblocked on another phone: a notice owed here waits or goes.
            if r.accountID == config.plainTeam { Task { await self.flushTeamForget() } }
            return own.account
        case .void(let r):
            let beganAgain = s.queueResets > 0
            try await startStore.write { db in
                try self.checkQueuePosition()
                try Self.passVoid(r, beganAgain: beganAgain, in: db)
            }
            return nil
        case .unknown(let kind, let q):
            Self.log.error("queue row \(q) (\(kind, privacy: .public)) does not read here; passed over")
            try await startStore.write { db in try self.commitQueue(q, in: db) }
            return nil
        }
    }

    // MARK: Commit rows (protocol §10 "Recipient rules")

    private func fetchCommits(_ conversation: ID16, after: UInt64, through: UInt64?) async throws(APIError) -> [MembershipChain.Fetched] {
        try await fetchReadableCommits(conversation, after: after, through: through).commits
    }

    /// `isWhole`: false when the server's answer had one that does not read.
    private func fetchReadableCommits(
        _ conversation: ID16, after: UInt64, through: UInt64?
    ) async throws(APIError) -> (commits: [MembershipChain.Fetched], isWhole: Bool) {
        var out = [MembershipChain.Fetched]()
        var isWhole = true
        var cursor = after
        // Every page: with one left out, the row that asked would be filed and never applied.
        while true {
            let path = "/v1/conversations/\(conversation.uuidString)/commits?after=\(cursor)&limit=100" + (through.map { "&through=\($0)" } ?? "")
            let page: Wire.CommitsResponse = try await authed { token throws(APIError) in try await self.api.call("GET", path, token: token) }
            let parsed = page.commits.compactMap { c in (try? c.parsed()).map { MembershipChain.Fetched(seq: c.seq, commit: $0) } }
            out += parsed
            if parsed.count < page.commits.count { isWhole = false }
            guard page.commits.count == 100, let last = parsed.last?.commit.commit.newVersion, last > cursor, last < through ?? .max else { break }
            cursor = last
        }
        return (out, isWhole)
    }

    /// One commit row at its place in the queue (rule 2). The actor device's key is only ever the
    /// queue-relative one (`commitActorKey`): a device that was removed, is unknown, or belongs to
    /// an identity change the user has not accepted never moves the chain. Nil: no such key yet,
    /// and the row waits. Throws when a needed fetch failed for want of the network.
    private func applyCommit(
        _ commit: SignedCommit, seq: UInt64, at place: QueuePlace, to chain: inout MembershipChain, admitted: Bool
    ) async throws(APIError) -> CommitRowOutcome? {
        let now = nowMs
        let actor = commit.commit.actorAccount, device = commit.commit.actorDevice
        _ = await pin(of: actor)
        // The key of the moment, each time: an identity change can arrive during any fetch below.
        func actorKey() -> Bytes32? { trust[actor]?.commitActorKey(device, queue: place, nowMs: scope?.removalClockMs(now) ?? now) }
        func apply() -> CommitRowOutcome { chain.applyCommitRow(commit, seq: seq, actorKey: actorKey(), admitted: admitted) }
        func askForActorsList() async throws(APIError) {
            do { try await refreshDevices(actor) } catch { guard error.isFinalRefusal else { throw error } }
        }
        var outcome = apply()
        if case .gap(let after, let through) = outcome {
            let missing = try await fetchCommits(chain.conversationID, after: after, through: through)
            if actorKey() == nil { try await askForActorsList() }
            // Commits fetched outside the queue: their actors by the current lists only. One whose
            // actor waits on an identity change waits with it, and so does this row. Checked last:
            // nothing is awaited from here until the row is applied.
            let version = chain.receiveState.version
            guard try await prepareOutOfBandActors(missing.map(\.commit).filter { $0.commit.newVersion > version }) else { return nil }
            if chain.fillGap(missing, before: seq, actorKey: { [trust] a, d in trust[a]?.currentDeviceKey(d) }) {
                outcome = apply()
            } else {
                outcome = .invalid
            }
        } else if case .needActorList = outcome {
            try await askForActorsList()
            outcome = apply()
        }
        if case .needActorList = outcome {
            let t = trust[actor]
            let old = t?.historicalDeviceKey(device)
            let keys = [t?.candidate?.head.list.device(device)?.deviceKey, old].compactMap { $0 }
            // A signature none of the device's known keys verifies: forged, refused.
            if !keys.isEmpty, !keys.contains(where: { commit.isSigned(by: $0) }) { return chain.refuseActor() }
            // Signed by a device this account removed before the row's place: a revoked key never
            // moves the chain.
            if let t, t.state != .changed, let old, commit.isSigned(by: old) { return chain.refuseActor() }
            // An identity change that waits for Accept, or a device no list shows yet: it waits.
            return nil
        }
        return outcome
    }

    /// A conversation that can't be verified from here on. What came before `closing`, or else before
    /// the first commit that waited, is still judged by the last good members. Where a commit before
    /// that one is not to be had, only what came before the last that verified: nobody knows who was
    /// in it later. The account's own delete counts whenever it came.
    private nonisolated static func close(
        _ conversation: String, by closing: (commit: SignedCommit, seq: UInt64)? = nil, own: OwnIdentity, in db: Database
    ) throws {
        var first = closing
        if first == nil, let held = try Row.fetchOne(
            db, sql: "SELECT seq, change FROM held_commit WHERE conversation_server_id = ? ORDER BY queue_count, queue_number LIMIT 1", arguments: [conversation]
        ), let (c, sig) = SignedBlob.decode(held["change"]), let commit = try? SignedCommit(c: c, sig: sig) {
            first = (commit, UInt64(held["seq"] as Int64))
        }
        try db.execute(sql: "DELETE FROM held_commit WHERE conversation_server_id = ?", arguments: [conversation])
        guard let row = try Row.fetchOne(db, sql: "SELECT id, membership_version FROM conversation WHERE server_id = ?", arguments: [conversation]) else { return }
        let last: Int64 = if let first, first.commit.commit.predVersion <= UInt64(max(0, row["membership_version"] as Int64)) { Int64(first.seq) } else {
            try db.int("SELECT max(seq) FROM membership_change WHERE conversation_id = ? AND received = 1", [row["id"] as Int64]) ?? 0
        }
        try db.execute(
            sql: "DELETE FROM held_envelope WHERE conversation_server_id = ? AND seq > ? AND sender_account != ?", arguments: [conversation, last, own.account.uuidString]
        )
        for id in try Int64.fetchAll(db, sql: "SELECT id FROM held_envelope WHERE conversation_server_id = ? AND seq > ?", arguments: [conversation, last]) {
            if let plaintext = try Data.fetchOne(db, sql: "SELECT plaintext FROM held_envelope WHERE id = ?", arguments: [id]),
               let (header, rest) = SignedBlob.decode(plaintext), let (body, _) = SignedBlob.decode(rest), let h = try? EnvelopeHeader(parsing: header),
               isOwnDelete(h, body, own: own) { continue }
            try db.execute(sql: "DELETE FROM held_envelope WHERE id = ?", arguments: [id])
        }
        try db.execute(sql: "UPDATE conversation SET state = ? WHERE id = ?", arguments: [StoredConversationState.unverifiable.rawValue, row["id"] as Int64])
    }

    /// A conversation that can't be verified (or is gone) applies nothing more: what waited behind
    /// its commits goes. What waits for one that has not begun goes by its own age.
    nonisolated static func dropHeld(_ conversation: String, in db: Database) throws {
        try db.execute(sql: "DELETE FROM held_commit WHERE conversation_server_id = ?", arguments: [conversation])
        try db.execute(sql: "DELETE FROM held_envelope WHERE conversation_server_id = ?1 AND reason IN (2, 3) AND EXISTS (SELECT 1 FROM conversation WHERE server_id = ?1)", arguments: [conversation])
    }

    func hasAnyHeldCommits() async -> Bool {
        guard let store else { return false }
        return ((try? await store.read { db in try db.int("SELECT 1 FROM held_commit LIMIT 1") }) ?? nil) != nil
    }

    private func hasHeldCommits(_ conversation: ID16) async throws -> Bool {
        guard let store else { return false }
        return try await store.read { db in
            try db.int("SELECT 1 FROM held_commit WHERE conversation_server_id = ? LIMIT 1", [conversation.uuidString])
        } != nil
    }

    /// A commit row that waits for its actor's key, or for its group's commits to read: kept at its place in the queue and
    /// acknowledged, so the rest of the queue goes on. Later rows of the same conversation wait
    /// behind it. It is applied when the actor's list arrives or its key is accepted.
    private func holdCommit(_ row: Wire.CommitRow, _ commit: SignedCommit, after lastRowSeq: UInt64) async throws {
        guard let store, let me = own else { return }
        let now = nowMs, own = me.account
        let actor = commit.commit.actorAccount
        let blob = SignedBlob.encode(commit.c, commit.sig)
        let limit = scope?.heldCommitsRoom ?? FixedChoices.messagesHeldCommitsPerConversation, goneThrough = scope?.roomsGoneThrough ?? []
        try await store.write { db in
            let conversation = row.conversationID.uuidString
            // Rule 3 first: a row at or below a `seq` already taken is refused, as if applied now.
            // A commit already waiting is not stored twice.
            guard row.seq > lastRowSeq,
                  try db.int("SELECT 1 FROM held_commit WHERE conversation_server_id = ? AND change = ?", [conversation, blob]) == nil
            else {
                try self.commitQueue(row.q, in: db)
                return
            }
            let isFull = try db.int("SELECT count(*) FROM held_commit WHERE conversation_server_id = ?", [conversation]) ?? 0 >= Int64(limit)
            if isFull, !goneThrough.contains(.behindCommits(row.conversationID)) { throw FullRoom.behindCommits(row.conversationID) }
            // Of a group that is not here the first row begins it: none goes for a later one, which
            // the server still lists.
            if try db.conversationRowID(row.conversationID) == nil, try isFull || !Self.hasCommitRoom(for: actor, own: own, in: db) {
                guard isFull || goneThrough.contains(.ofAccounts) else { throw FullRoom.ofAccounts }
                try self.commitQueue(row.q, in: db)
                return
            }
            // A server that keeps sending rows that cannot be applied fills nothing: past the limit
            // the conversation can't be verified, and what waited goes.
            if isFull {
                try Self.close(conversation, own: me, in: db)
                try self.commitQueue(row.q, in: db)
                return
            }
            try db.execute(
                sql: """
                    INSERT INTO held_commit (queue_number, seq, conversation_server_id, actor_account, change, received_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [Int64(row.q), Int64(row.seq), conversation, actor.uuidString, blob, Int64(now)]
            )
            // Its `seq` is taken in queue order now: a later row below it is refused (rule 3).
            try Self.noteIngest(row.conversationID, seq: row.seq, in: db)
            try self.commitQueue(row.q, in: db)
        }
        // Read again from the store: its `seq` is taken, or it can't be verified now.
        chains[row.conversationID] = nil
        Self.log.info("commit row \(row.q) waits")
    }

    private func handleCommit(_ row: Wire.CommitRow) async throws -> ID16? {
        guard let s = scope, let startStore = s.store, let own = s.own else { return nil }
        let now = nowMs
        guard let commit = try? row.parsed(), commit.commit.conversationID == row.conversationID else {
            try await startStore.write { db in try self.commitQueue(row.q, in: db) }
            return nil
        }
        let conversation = row.conversationID
        if var chain = try await storedChain(of: conversation) {
            let floor = chain.lastRowSeq, version = chain.receiveState.version
            // Rows behind a commit that waits, wait with it, in order.
            if try await hasHeldCommits(conversation) {
                try await holdCommit(row, commit, after: floor)
                return nil
            }
            guard try await applyCommit(commit, seq: row.seq, at: .arriving(row.q), to: &chain, admitted: false) != nil else {
                try await holdCommit(row, commit, after: floor)
                return nil
            }
            let readmitted = chain.unverifiable ? nil : try await readmission(after: version, in: chain)
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return nil }
            let applied = chain
            let unverifiable = chain.unverifiable
            s.chains[conversation] = unverifiable ? nil : applied
            let account = own.account
            let leavingKeys = accountDataKeys()
            let sessionKey = s.key
            try await writeStore.write { db in
                if let id = try db.conversationRowID(conversation) {
                    // Of one that ends, the commits that verified: what came before is judged by them.
                    try self.saveChain(applied, in: db, nowMs: now, own: account, keys: leavingKeys, readmitted: readmitted, sessionKey: sessionKey)
                    if unverifiable {
                        try Self.close(conversation.uuidString, by: (commit, row.seq), own: own, in: db)
                    } else {
                        try db.execute(sql: "UPDATE conversation SET ingest_seq = max(ingest_seq, ?) WHERE id = ?", arguments: [Int64(row.seq), id])
                    }
                }
                try self.commitQueue(row.q, in: db)
            }
            guard s.live else { return nil }
            // People just added hear this account's name and photo: the profile goes to the group
            // again, the photo under the ref already sent while the server keeps it.
            if !unverifiable, commit.commit.op == .add, !commit.commit.targets.contains(own.account), commit.commit.actorDevice != own.device {
                await resendProfile(to: conversation)
            }
            // The people added get the group's photo from the phone that added them, and from
            // whoever changed it last. Here, where the add comes back in the queue: every change
            // made before the add has been applied by now, so the photo sent is never one that was
            // replaced before they came. If its picture is still coming, the send is owed and goes
            // when it lands.
            if s.live, !unverifiable, commit.commit.op == .add, !commit.commit.targets.contains(own.account) {
                let added = commit.commit.actorDevice == own.device
                let changedIt = commit.commit.actorAccount != own.account ? await setGroupPhotoHere(conversation) : false
                // Not awaited: a fresh copy may have to go up first.
                if s.live, added || changedIt {
                    Task {
                        await self.repeatGroupPhoto(conversation)
                        // The name the same way, from the phone that added them.
                        if added, let now = await self.chain(of: conversation) {
                            await self.sendGroupName(conversation: conversation, hash: now.sendState.hash)
                            self.wakeOutbox()
                        }
                    }
                }
            }
            return conversation
        }

        guard s.live, let readStore = s.store, startStore.sameLease(readStore) else { return nil }
        // A conversation that can't be verified stays so: a later row never builds it again.
        let isUnverifiable = try await readStore.read({ db in
            try db.int("SELECT 1 FROM conversation WHERE server_id = ? AND state = ?", [conversation.uuidString, StoredConversationState.unverifiable.rawValue])
        }) != nil
        guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return nil }
        if isUnverifiable {
            try await writeStore.write { db in try self.commitQueue(row.q, in: db) }
            return nil
        }
        // Behind the commit the group could not begin with: in order, and that one is tried again.
        if try await hasHeldCommits(conversation) {
            try await holdCommit(row, commit, after: 0)
            for moved in await resumeHeldCommits(of: conversation).moved { await recheckHeld(.conversation(moved)) }
            return nil
        }
        switch try await begin(commit, seq: row.seq, settle: { db in try self.commitQueue(row.q, in: db) }) {
        case .began(let isAwaited):
            if isAwaited { await recheckHeld(.conversation(conversation)) }
            return conversation
        case .waits: try await holdCommit(row, commit, after: 0)
        case .refused:
            guard s.live, let dropStore = s.store, startStore.sameLease(dropStore) else { return nil }
            try await dropStore.write { db in try self.commitQueue(row.q, in: db) }
        case nil: break
        }
        return nil
    }

    private enum Beginning {
        /// `isAwaited`: envelopes wait for it.
        case began(isAwaited: Bool)
        /// The server's answer has a commit that does not read, or one of its actors is not there
        /// or waits for an Accept.
        case waits
        case refused
    }

    /// Makes a conversation this device does not hold from a commit row, or one that waited (rule
    /// 1). `settle` ends the row in the same write. A fetch that failed for want of the network
    /// throws, so the row waits and comes again, never drops the new chat or request. Nil: the
    /// session ended.
    private func begin(_ commit: SignedCommit, seq: UInt64, settle: @escaping @Sendable (Database) throws -> Void) async throws -> Beginning? {
        guard let s = scope, let startStore = s.store, let own = s.own else { return nil }
        let now = nowMs, conversation = commit.commit.conversationID
        let (fetched, isWhole) = try await fetchReadableCommits(conversation, after: 0, through: commit.commit.newVersion)
        guard isWhole || commit.commit.kind == .dm else { return .waits }
        let actors = fetched.map(\.commit.commit.actorAccount) + [commit.commit.actorAccount]
        try await requirePins(actors)
        guard s.live else { return nil }
        // An actor's old device may be in a list before the first one this device saw.
        var historyIncomplete = false
        for account in Set(actors) {
            guard s.live else { return nil }
            guard let t = s.trust[account], fetched.contains(where: { $0.commit.commit.actorAccount == account && t.historicalDeviceKey($0.commit.commit.actorDevice) == nil }) else { continue }
            // Every page: a list from page two on is linked to the pin through the lists before it,
            // so one page alone would add nothing and drop a valid chain.
            let lists: [SignedDeviceList]
            do {
                lists = try await fetchListHistory(account, after: 0)
            } catch {
                guard error.isFinalRefusal else { throw error }
                historyIncomplete = true
                continue
            }
            guard s.live else { return nil }
            // Kept: the chain is rebuilt from these after Plain starts again. A history that does
            // not link to the pin (out of order, a gap) adds nothing.
            if try await !addEarlierLists(lists, to: account) { historyIncomplete = true }
            // The device may be in a list after the pin instead (no row tells of it where no chat is
            // shared): decided like any other newer list.
            if let newest = lists.last, newest.list.version > t.head.list.version {
                try await offerList(newest, of: account, source: .outOfBand(nowMs: nowMs))
            }
        }
        guard s.live else { return nil }
        var chainToBuild = fetched
        // A DM holds only its create commits; the row is the one that counts.
        if commit.commit.kind == .dm { chainToBuild = fetched.filter { $0.commit.commitHash == commit.commitHash } }
        guard let chain = MembershipChain(
            bootstrap: chainToBuild, row: commit, rowSeq: seq, actorKey: { [trust] a, d in trust[a]?.bootstrapDeviceKey(d) }
        ) else {
            // The key that signed it may be one the server has no list of now, or the one that waits
            // for the Accept: the row waits, as its envelopes do.
            if actors.contains(where: { s.trust[$0].map { $0.state == .changed } ?? true }) { return .waits }
            // Everything it needed answered: the chain itself does not verify. Or an actor's
            // earlier lists were refused for good or do not link to the pin: told apart in the log,
            // dropped the same way.
            if historyIncomplete {
                Self.log.error("conversation chain incomplete: device history refused or unlinked; row dropped")
            } else {
                Self.log.error("conversation chain did not verify; row dropped")
            }
            return .refused
        }
        // This account's own state there: accepted, or a request (wire §8).
        let info: Wire.ConversationResponse = try await authed { token throws(APIError) in
            try await self.api.call("GET", "/v1/conversations/\(conversation.uuidString)", token: token)
        }
        guard s.live else { return nil }
        let mine = info.members.first { $0.accountID == own.account }?.state ?? .accepted
        let state: StoredConversationState = switch mine { case .accepted: .active; case .request: .request; case .deleted: .deleted }
        let listed = state
        // A DM whose other member has not accepted yet is a request this account sent, not a
        // friend.
        var outgoing = commit.commit.kind == .dm && mine == .accepted
            && info.members.contains { $0.accountID != own.account && $0.state == .request }
        s.chains[conversation] = chain
        let account = own.account
        // "Accepted" is the server's word (protocol §10A). In a DM this account made, the other
        // member's statement decides: one that holds is the accept and is kept, one that does not
        // never is. With none, past the cut-over the DM waits by having no proof (`waitsSQL`); a
        // message of theirs is proof later (`applyBody`). Who the other member is comes from the
        // commit: a server list without them, or with someone else, is a DM that waits.
        var proven = false
        let ownMade = commit.commit.kind == .dm && commit.commit.actorAccount == account
        if ownMade {
            let peer = chain.receiveState.members.map(\.account).first { $0 != account }
            let them = peer.flatMap { p in info.members.first { $0.accountID == p } }
            if let peer, Identifiers.dmConversationID(account, peer) == conversation {
                switch await judgeAccept(them?.proof, conversation: conversation, peer: peer) {
                case .proven:
                    proven = true
                    outgoing = false
                case .refused: outgoing = true
                case .bare: outgoing = them == nil || them?.state == .request
                }
            } else {
                outgoing = true
            }
        }
        let acceptProven = proven, asked = outgoing
        // Every member's handle and keys, so a group shows who is in it and can be answered.
        await loadPins(chain.receiveState.members.map(\.account))
        guard s.live, let insertStore = s.store, startStore.sameLease(insertStore) else { return nil }
        // The person who put this account in: the creator, or the actor of the commit that added
        // it.
        let adder = chain.receive.last { e in
            (e.commit.commit.op == .create || e.commit.commit.targets.contains(account)) && e.commit.commit.actorAccount != account
        }?.commit.commit.actorAccount
        let addedAt = chain.receive.last { e in
            e.commit.commit.op == .create || (e.commit.commit.op == .add && e.commit.commit.targets.contains(account))
        }?.seq ?? seq
        let sessionKey = s.key
        let awaited = try await insertStore.write { db -> Int64? in
            // The places of what waits for it are taken, as when it waits for a list.
            let awaited = try db.int("SELECT max(seq) FROM held_envelope WHERE conversation_server_id = ?", [conversation.uuidString])
            let place = max(Int64(seq), awaited ?? 0, try db.int("SELECT max(seq) FROM held_commit WHERE conversation_server_id = ?", [conversation.uuidString]) ?? 0)
            try self.insertConversation(
                chain, state: chain.receiveState.role(of: account) == nil ? .left : listed, mutedUntil: info.mutedUntil,
                generation: info.generation, in: db, nowMs: now, own: account, sessionKey: sessionKey
            )
            if let id = try db.conversationRowID(conversation) {
                try db.execute(sql: "UPDATE conversation SET ingest_seq = max(ingest_seq, ?) WHERE id = ?", arguments: [place, id])
                // A group the account deleted begins behind that place. Put in at or before it, it
                // stays hidden until something later.
                if chain.kind == .group {
                    try Self.startPastDeletes(conversation, in: db)
                    try db.execute(sql: "UPDATE conversation SET state = 3 WHERE id = ? AND cleared_seq >= ?", arguments: [id, Int64(addedAt)])
                }
                if let adder {
                    try db.execute(
                        sql: "UPDATE conversation SET added_by_contact_id = ? WHERE id = ?", arguments: [try db.contactID(adder, nowMs: now), id]
                    )
                }
                if asked { try db.execute(sql: "UPDATE conversation SET outgoing_request = 1 WHERE id = ?", arguments: [id]) }
                if acceptProven { try db.execute(sql: "UPDATE conversation SET accept_proven = 1 WHERE id = ?", arguments: [id]) }
            }
            try settle(db)
            return place > Int64(seq) || awaited != nil ? place : nil
        }
        guard s.live else { return nil }
        if let awaited, var c = s.chains[conversation], c.admit(rowSeq: UInt64(awaited)) { s.chains[conversation] = c }
        // A DM someone made with this account, shown with no request: this device signs for it only
        // on its own group record (`autoAccept`, protocol §10A). Off this row.
        if commit.commit.kind == .dm, !ownMade { Task { await self.autoAccept(conversation) } }
        // A group someone else put this account in, as a member: the others hear its name and photo
        // now. A group request waits for Accept; a DM waits for a message or Accept, so a DM the
        // server still lists as accepted before its first message (wire §8) never tells the one who
        // asked.
        if commit.commit.kind == .group, adder != nil { await sendProfileIfNeeded(conversation) }
        guard s.live else { return nil }
        // The account's pins, marks and deletions for it, and history records that waited for it.
        Task {
            await self.reapplySettings()
            await self.readHistory()
        }
        return .began(isAwaited: awaited != nil)
    }

    /// A DM listed as accepted only because the server reports a member as accepted until the first
    /// message (wire §8): the other side made it, this account never accepted them, and nothing is
    /// in it yet. Only then may a request row make it a request: an empty conversation has no
    /// history a server could hide.
    nonisolated static func neverAnswered(_ conversation: Int64, own: ID16?, in db: Database) throws -> Bool {
        guard own != nil,
              let kind = try db.int("SELECT kind FROM conversation WHERE id = ?", [conversation]), kind == 0,
              let peerState = try db.int(
                  "SELECT p.state FROM conversation c JOIN contact p ON p.id = c.peer_contact_id WHERE c.id = ?", [conversation]
              ),
              peerState != 1
        else { return false }
        return try db.int("SELECT 1 FROM message WHERE conversation_id = ? LIMIT 1", [conversation]) == nil
    }

    // MARK: Envelope rows (protocol §8 "Opening")

    struct OpeningState: OpeningContext {
        let pin: ContactTrust?
        let replayed: Bool
        let chain: MembershipChain?
        let removalClockMs: UInt64
        /// Of a held envelope; nil for a row taken now.
        var heldAt: QueuePlace?
        /// From another phone of this account: it counts whatever this phone knows of the chat.
        var isOwnDelete = false

        func senderDevice(account: ID16, device: ID16, queue: UInt64?) -> SenderDeviceLookup {
            pin?.senderDevice(device, queue: heldAt ?? queue.map(QueuePlace.arriving), nowMs: removalClockMs) ?? .unknown
        }

        func hasReplay(_ key: ReplayKey) -> Bool { replayed }

        func membership(conversation: ID16, version: UInt64, hash: Bytes32, sender: ID16, seq: UInt64?) -> MembershipVerdict {
            if isOwnDelete { return .member(isAdmin: false) }
            return chain?.check(version: version, hash: hash, sender: sender, seq: seq) ?? .notMember
        }

        func isGroup(conversation: ID16) -> Bool { chain?.kind == .group }
    }

    /// Another phone of this account deleted a chat.
    nonisolated static func isOwnDelete(_ header: EnvelopeHeader, _ body: Data, own: OwnIdentity) -> Bool {
        guard header.envelopeClass == .selfCopy, header.senderAccount == own.account, header.senderDevice != own.device,
              case .sync(.deleteConversation)? = try? Body.parse(body)
        else { return false }
        return true
    }

    private func handleEnvelope(_ row: Wire.EnvelopeRow) async throws -> ID16? {
        guard let s = scope, let startStore = s.store, let own = s.own else { return nil }
        let now = nowMs
        let conversation = row.conversationID
        let sender = row.senderAccount, senderDevice = row.senderDevice, clientID = row.clientID

        // Steps 1 to 3: the prekey, HPKE, the plaintext's shape.
        var prekey: PrekeyPrivate?
        if let id = try? row.prekey(), let found = cachedPrekey(id) { prekey = found }
        let sealed = try? row.sealed()
        var plaintext: EnvelopePlaintext?
        if let prekey, let sealed {
            plaintext = try? Envelope.open(sealed, prekey: prekey, recipientAccount: own.account, recipientDevice: own.device)
        }

        // Rule 3: `seq` strictly increases per conversation, whatever the outcome.
        var chain = try await storedChain(of: conversation)
        guard s.live else { return nil }
        if var c = chain {
            guard c.admit(rowSeq: row.seq) else {
                guard let writeStore = s.store, startStore.sameLease(writeStore) else { return nil }
                try await writeStore.write { db in try self.commitQueue(row.q, in: db) }
                return nil
            }
            chain = c
            s.chains[conversation] = c
        }

        guard let plaintext, let prekeyID = prekey?.prekeyID else {
            try await recordFailure(row, result: 0, placeholder: row.envelopeClass == .message && sender != own.account)
            return conversation
        }

        let isOwnDelete = Self.isOwnDelete(plaintext.header, plaintext.body, own: own)
        if !isOwnDelete, try await hasHeldCommits(conversation) {
            guard s.live, startStore.sameLease(s.store) else { return nil }
            // A commit of this conversation waits for its actor's key: whatever came after it waits
            // behind it at its own place, whatever version it names, and is checked once the commit
            // is applied. Its bindings to the row are checked now: the later check has no row.
            guard Opening.bindingsHold(plaintext, row: row.fields, own: own, prekeyID: prekeyID) else {
                try await recordFailure(row, result: 1, placeholder: false)
                return nil
            }
            return try await holdEnvelope(row, plaintext, reason: 2) ? nil : conversation
        }
        await loadPins([sender])
        guard s.live, let readStore = s.store, startStore.sameLease(readStore) else { return nil }
        let replayed = (try? await readStore.read { db in
            try Self.isReplayed(account: sender.uuidString, device: senderDevice.uuidString, client: clientID.bytes, in: db)
        }) ?? false
        guard s.live else { return nil }
        if !isOwnDelete, let here = chain, here.kind == .group {
            let named = try await readStore.read { db in try Self.waitingVersion(conversation, in: db) }
            guard s.live else { return nil }
            // One that names that version itself asks for its commits below.
            if named > plaintext.header.membershipVersion, hasCommitsAhead(here, through: named, before: row.seq) {
                let ahead = try await chainAhead(here, through: named, before: row.seq)
                guard s.live, startStore.sameLease(s.store) else { return nil }
                guard let ahead else {
                    // Its bindings to the row are checked now, as above.
                    guard Opening.bindingsHold(plaintext, row: row.fields, own: own, prekeyID: prekeyID) else {
                        try await recordFailure(row, result: 1, placeholder: false)
                        return nil
                    }
                    return try await holdEnvelope(row, plaintext, reason: 2) ? nil : conversation
                }
                chain = ahead
            }
        }

        func check() -> OpenOutcome {
            Opening.check(
                plaintext, row: row.fields, own: own.named(ownShownName), prekeyID: prekeyID, nowMs: now, keeping: s.kept,
                context: OpeningState(pin: s.trust[sender], replayed: replayed, chain: chain, removalClockMs: s.removalClockMs(now), isOwnDelete: isOwnDelete)
            )
        }
        var outcome = check()
        if outcome == .unverified {
            // Fetch the list and try once more (step 5).
            // An account the server does not have leaves it `unverified` (storage S6.1).
            do { try await refreshDevices(sender) } catch { guard Self.isFinalForRow(error) else { throw error } }
            guard s.live else { return nil }
            outcome = check()
        }
        if outcome == .needCommits, var c = chain {
            let missing: [MembershipChain.Fetched]
            do {
                missing = try await fetchCommits(conversation, after: c.receiveState.version, through: plaintext.header.membershipVersion)
            } catch {
                guard error.isFinalRefusal else { throw error }
                try await recordFailure(row, result: 0, placeholder: row.envelopeClass == .message && sender != own.account)
                return conversation
            }
            // Their actors by the current lists only. An actor that waits on an identity change
            // keeps the envelope waiting with it, re-checked after the Accept.
            let version = c.receiveState.version
            guard try await prepareOutOfBandActors(missing.map(\.commit).filter { $0.commit.newVersion > version }) else {
                return try await holdEnvelope(row, plaintext, reason: 2) ? nil : conversation
            }
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return nil }
            if c.fillGap(missing, before: row.seq, actorKey: { [trust] a, d in trust[a]?.currentDeviceKey(d) }) {
                // Stored, as a gap filled for a held envelope is: a commit that took this account
                // out of the group is acted on now, not only when its own row comes.
                let moved = c, account = own.account, leavingKeys = accountDataKeys(), at = nowMs, sessionKey = s.key
                let readmitted = try await readmission(after: version, in: moved)
                guard s.live, startStore.sameLease(s.store) else { return nil }
                // Not stored, the message waits: it would move the queue past them.
                try await writeStore.write("messages.saveFilledChain") { db in
                    try self.saveChain(moved, in: db, nowMs: at, own: account, keys: leavingKeys, readmitted: readmitted, sessionKey: sessionKey)
                }
                guard s.live else { return nil }
                chain = c
                s.chains[conversation] = c
                // The message itself may still wait: the chat's new place shows now.
                if readmitted != nil { await publishAll() }
                guard s.live else { return nil }
                outcome = check()
            }
        }

        switch outcome {
        case .accepted(let opened):
            try await apply(opened, row: row)
            if s.live { resendUnreached(to: sender, seenAt: row.at) }
            // Someone's message: their typing bubble is done (a reaction or an edit is not one).
            if s.live, opened.header.envelopeClass == .message, opened.body.kind != .reaction, s.typingIn[conversation]?[sender] != nil {
                s.typingEndedInBatch.append((conversation, sender))
            }
            return conversation
        case .unverified, .held:
            try await holdEnvelope(row, plaintext, reason: outcome == .held ? 1 : 0)
            return nil
        case .needCommits:
            try await recordFailure(row, result: 5, placeholder: false)
            return nil
        case .failed(.duplicate):
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return nil }
            try await writeStore.write { db in
                try Self.noteIngest(conversation, seq: row.seq, in: db)
                try self.commitQueue(row.q, in: db)
            }
            return nil
        case .failed(let failure):
            // Nothing of its conversation is here: whoever says it, it is judged once that begins.
            if failure == .notMember, chain == nil, try await isAbsent(conversation) {
                try await holdEnvelope(row, plaintext, reason: 3)
                return nil
            }
            try await recordFailure(row, result: Self.failureResult(failure), placeholder: false)
            return nil
        }
    }

    /// The highest membership version that an envelope waiting in this conversation names. Rows from
    /// before `m32.held-room` have it in the header alone, which is far shorter than 1,024 bytes.
    private nonisolated static func waitingVersion(_ conversation: ID16, in db: Database) throws -> UInt64 {
        let named = try db.int("SELECT max(membership_version) FROM held_envelope WHERE conversation_server_id = ?", [conversation.uuidString]) ?? 0
        return try Data.fetchAll(
            db, sql: "SELECT substr(plaintext, 1, 1024) FROM held_envelope WHERE conversation_server_id = ? AND membership_version IS NULL",
            arguments: [conversation.uuidString]
        ).compactMap { SignedBlob.decode($0).flatMap { try? EnvelopeHeader(parsing: $0.0) }.map { namedVersion($0) } }.max().map { max($0, UInt64(named)) } ?? UInt64(named)
    }

    /// One past what the wire's numbers hold names nothing.
    private nonisolated static func namedVersion(_ header: EnvelopeHeader) -> UInt64 {
        header.membershipVersion <= JSONValue.maxInt ? header.membershipVersion : 0
    }

    /// Whether `chainAhead` has something to ask for or to apply. False once the server's answer
    /// for that version is known and used.
    private func hasCommitsAhead(_ chain: MembershipChain?, through version: UInt64, before seq: UInt64) -> Bool {
        guard let chain, chain.kind == .group, version > chain.receiveState.version else { return false }
        guard let known = scope?.commitsAhead[chain.conversationID], known.through >= version else { return true }
        return known.commits.first { $0.commit.commit.newVersion > chain.receiveState.version }.map { $0.seq < seq } ?? false
    }

    /// The chain an envelope at `seq` is judged by when one that waits names a later version than
    /// the chain here (protocol §10 rule 3): with the commits before `seq` up to that version. What
    /// the server refuses or does not have leaves the chain as it is, so nothing waits for it. Nil:
    /// a commit's actor waits for Accept. Throws what may pass.
    private func chainAhead(_ chain: MembershipChain, through version: UInt64, before seq: UInt64) async throws -> MembershipChain? {
        guard let s = scope, let startStore = s.store, let own = s.own else { return chain }
        let conversation = chain.conversationID, here = chain.receiveState.version
        do {
            if s.commitsAhead[conversation].map({ $0.through < version }) ?? true {
                var fetched = [MembershipChain.Fetched]()
                do { fetched = try await fetchCommits(conversation, after: here, through: version) } catch {
                    guard error.isFinalRefusal else { throw error }
                }
                s.commitsAhead[conversation] = (version, fetched)
            }
            let next = Array((s.commitsAhead[conversation]?.commits ?? []).filter { $0.commit.commit.newVersion > here }.prefix { $0.seq < seq })
            guard !next.isEmpty else { return chain }
            guard try await prepareOutOfBandActors(next.map(\.commit)) else { return nil }
            guard s.live, startStore.sameLease(s.store) else { return chain }
            // The chain of this moment: others may have moved it while the lists were read.
            var moved = s.chains[conversation] ?? chain
            // Not stored: a chain that does not verify refuses this envelope as a fork, no more.
            guard moved.fillGap(next, before: seq, actorKey: { [trust] a, d in trust[a]?.currentDeviceKey(d) }) else { return moved }
            let filled = moved, leavingKeys = accountDataKeys(), at = nowMs, sessionKey = s.key
            let readmitted = try await readmission(after: here, in: filled)
            guard s.live, let store = s.store, startStore.sameLease(store) else { return chain }
            try await store.write("messages.saveFilledChain") { db in
                try self.saveChain(filled, in: db, nowMs: at, own: own.account, keys: leavingKeys, readmitted: readmitted, sessionKey: sessionKey)
            }
            guard s.live else { return chain }
            s.chains[conversation] = filled
            if readmitted != nil { await publishAll() }
            return filled
        } catch {
            guard Self.isFinalForRow(error) else { throw error }
            return chain
        }
    }

    private func isAbsent(_ conversation: ID16) async throws -> Bool {
        guard let store else { return false }
        return try await store.read { db in try db.conversationRowID(conversation) } == nil
    }

    /// `receive_failure.result`.
    private nonisolated static func failureResult(_ failure: OpenFailure) -> Int64 {
        switch failure {
        case .malformed: 1
        case .forged: 2
        case .stale: 3
        case .notMember: 4
        case .membershipFork: 5
        case .duplicate: 1
        }
    }

    private enum Room { case whole, header, none }

    /// `held_envelope.reason` of a message whose header alone is kept.
    private nonisolated static let heldHeader: Int64 = 4

    /// The accounts this person accepted here or on another phone, by the server's list, without the
    /// blocked ones. What waits of them and of the own account has rooms of its own.
    private nonisolated static let friends = "SELECT account_id FROM friend UNION SELECT account_id FROM contact WHERE state = 1 EXCEPT SELECT account_id FROM block"

    private nonisolated static func isFriend(_ account: ID16, own: ID16, in db: Database) throws -> Bool {
        try account == own || db.int("SELECT ? IN (\(friends))", [account.uuidString]) == 1
    }

    /// Room for one more envelope of a conversation that is not here or, in one that `isHere`, whose
    /// sender's device is not known yet or whose change waits for Accept.
    private nonisolated static func room(for row: Wire.EnvelopeRow, leavesPlace: Bool, isHere: Bool, _ limits: HeldRoom, own: ID16, in db: Database) throws -> Room {
        // The usual case: fewer wait in all than the least that fills anything.
        let least = min(limits.perConversation, limits.perAccount, limits.whole)
        if try db.int("SELECT count(*) FROM (SELECT 1 FROM held_envelope LIMIT \(least))") ?? 0 < Int64(least) { return .whole }
        let isFriend = try isFriend(row.senderAccount, own: own, in: db)
        // One pass over an index: this runs for every envelope of a flood. Conversations and
        // accounts are looked up once for each group of rows. No account counts for more than its
        // share, also where rows that moved here from behind a commit are more.
        guard let used = try Row.fetchOne(
            db,
            sql: """
                WITH g AS (
                  SELECT conversation_server_id AS chat, reason = \(heldHeader) AS header, sender_account AS sender, count(*) AS n FROM held_envelope
                  \(isHere ? "WHERE reason != 2" : "") GROUP BY conversation_server_id, reason, sender_account),
                mine AS (
                  SELECT * FROM g WHERE EXISTS (SELECT 1 FROM conversation c WHERE c.server_id = g.chat) = ? AND (sender = ? OR sender IN (\(friends))) = ?),
                each AS (SELECT sum(n) AS n FROM mine WHERE NOT header GROUP BY sender)
                SELECT (SELECT coalesce(sum(min(n, \(limits.perAccount))), 0) FROM each) AS whole, coalesce(sum(n) FILTER (WHERE header), 0) AS headers,
                  coalesce(sum(n) FILTER (WHERE NOT header AND chat = ?), 0) AS chat, coalesce(sum(n) FILTER (WHERE NOT header AND sender = ?), 0) AS theirs
                FROM mine
                """,
            arguments: [isHere ? 1 : 0, own.uuidString, isFriend ? 1 : 0, row.conversationID.uuidString, row.senderAccount.uuidString]
        ) else { return .none }
        if (used["chat"] as Int64) < Int64(limits.perConversation), (used["theirs"] as Int64) < Int64(limits.perAccount),
           (used["whole"] as Int64) < Int64(limits.whole) { return .whole }
        // In a chat that is not here only a friend's message keeps its place.
        guard isHere || isFriend, leavesPlace, (used["headers"] as Int64) < Int64(limits.headers)
        else { return .none }
        return .header
    }

    /// Room for one more commit row of a group that is not here. No actor counts for more than its
    /// share, as above.
    private nonisolated static func hasCommitRoom(for actor: ID16, own: ID16, in db: Database) throws -> Bool {
        guard let used = try Row.fetchOne(
            db,
            sql: """
                WITH each AS (
                  SELECT actor_account AS actor, count(*) AS n FROM held_commit h
                  WHERE NOT EXISTS (SELECT 1 FROM conversation c WHERE c.server_id = h.conversation_server_id)
                    AND (actor_account = ? OR actor_account IN (\(friends))) = ?
                  GROUP BY actor_account)
                SELECT coalesce(sum(min(n, \(FixedChoices.messagesHeldCommitsPerActor))), 0) AS n, coalesce(sum(n) FILTER (WHERE actor = ?), 0) AS theirs
                FROM each
                """,
            arguments: [own.uuidString, try isFriend(actor, own: own, in: db) ? 1 : 0, actor.uuidString]
        ) else { return false }
        return (used["n"] as Int64) < Int64(FixedChoices.messagesHeldCommitsOfAbsentGroups)
            && (used["theirs"] as Int64) < Int64(FixedChoices.messagesHeldCommitsPerActor)
    }

    /// Stores a decrypted envelope to check again later, at its own place in the queue. `reason`: 0
    /// its sender's device is not known yet, 1 its sender's identity change waits for Accept, 2 a
    /// commit of its conversation waits, 3 its conversation is not here, 4 no room was left for the
    /// message: its header and signature wait, and the chat shows that one is missing. With no room
    /// for that either it ends: as one this account is not in, or that could not be opened in a
    /// conversation that is here. False: it ended.
    @discardableResult
    private func holdEnvelope(_ row: Wire.EnvelopeRow, _ plaintext: EnvelopePlaintext, reason: Int64) async throws -> Bool {
        guard let s = scope, let store = s.store, let own = s.own?.account else { return false }
        let now = nowMs, hereRoom = s.heldForSenderRoom, behindRoom = Int64(s.heldEnvelopesRoom), goneThrough = s.roomsGoneThrough
        // Not checked again: it may wait for a person, however long that takes.
        guard !Opening.isTooOld(plaintext.header, nowMs: now, keeping: s.kept) else {
            try await recordFailure(row, result: Self.failureResult(.stale), placeholder: false)
            return false
        }
        let bytes = SignedBlob.encode(plaintext.headerBytes, SignedBlob.encode(plaintext.body, plaintext.sig))
        // A reaction shows on its message, never in a place of its own.
        let leavesPlace = row.envelopeClass == .message && row.senderAccount != own && (try? Body.parse(plaintext.body))?.kind != .reaction
        let isOwnDelete = s.own.map { Self.isOwnDelete(plaintext.header, plaintext.body, own: $0) } ?? false
        let end = try await store.write { db -> (result: Int64, leavesPlace: Bool)? in
            // Said up to the account's delete of the chat: nothing of it is kept.
            if try row.seq <= Self.deletedThrough(row.conversationID, in: db) {
                try Self.noteIngest(row.conversationID, seq: row.seq, in: db)
                try self.commitQueue(row.q, in: db)
                return nil
            }
            // The same envelope again (a repeat at another place) waits once.
            let repeated = try db.int(
                "SELECT 1 FROM held_envelope WHERE sender_account = ? AND sender_device = ? AND client_id = ?",
                [row.senderAccount.uuidString, row.senderDevice.uuidString, row.clientID.bytes]
            ) != nil
            var kept = bytes, why = reason
            let state = try db.int("SELECT state FROM conversation WHERE server_id = ?", [row.conversationID.uuidString])
            // One that can't be verified takes nothing more, but for the own account's deletes.
            if state == StoredConversationState.unverifiable.rawValue, !isOwnDelete { return (Self.failureResult(.notMember), false) }
            if !repeated, state != nil, reason == 2 {
                let behind = try db.int("SELECT count(*) FROM held_envelope WHERE conversation_server_id = ? AND reason = 2", [row.conversationID.uuidString]) ?? 0
                if behind >= behindRoom {
                    guard goneThrough.contains(.behindCommits(row.conversationID)) else { throw FullRoom.behindCommits(row.conversationID) }
                    return (0, leavesPlace)
                }
            } else if !repeated {
                let room = try Self.room(for: row, leavesPlace: leavesPlace, isHere: state != nil, state == nil ? .absentGroups : hereRoom, own: own, in: db)
                guard room == .whole || goneThrough.contains(.ofAccounts) else { throw FullRoom.ofAccounts }
                switch room {
                case .whole: break
                case .header: (kept, why) = (SignedBlob.encode(plaintext.headerBytes, SignedBlob.encode(Data(), plaintext.sig)), Self.heldHeader)
                case .none: return (state == nil ? Self.failureResult(.notMember) : 0, false)
                }
            }
            if !repeated { try db.execute(
                sql: """
                    INSERT INTO held_envelope (queue_number, seq, conversation_server_id, sender_account, sender_device, client_id, reason, plaintext, received_at, server_at, membership_version)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    Int64(row.q), Int64(row.seq), row.conversationID.uuidString, row.senderAccount.uuidString, row.senderDevice.uuidString,
                    row.clientID.bytes, why, kept, Int64(now), Int64(row.at), Int64(Self.namedVersion(plaintext.header)),
                ]
            ) }
            try Self.noteIngest(row.conversationID, seq: row.seq, in: db)
            try self.commitQueue(row.q, in: db)
            return nil
        }
        if let end { try await recordFailure(row, result: end.result, placeholder: end.leavesPlace) }
        return end == nil
    }

    /// What a held envelope waits for now: it is counted, and tried again, as that. It stays, also
    /// where that room is full. A header alone keeps its own mark. False: not stored now.
    private func noteWaits(_ id: Int64, for reason: Int64, before: Int64, in store: SessionStore) async -> Bool {
        guard reason != before, before != Self.heldHeader else { return true }
        return await store.attempt("messages.noteHeldReason") { db -> Void in
            try db.execute(sql: "UPDATE held_envelope SET reason = ? WHERE id = ?", arguments: [reason, id])
        } != nil
    }

    nonisolated static func noteIngest(_ conversation: ID16, seq: UInt64, in db: Database) throws {
        try db.execute(
            sql: "UPDATE conversation SET ingest_seq = max(ingest_seq, ?) WHERE server_id = ?", arguments: [Int64(seq), conversation.uuidString]
        )
    }

    private func recordFailure(_ row: Wire.EnvelopeRow, result: Int64, placeholder: Bool) async throws {
        try await recordFailure(Wire.EnvelopeFields(row), result: result, placeholder: placeholder, heldID: nil)
    }

    /// Ends an envelope that waited as its row would have ended. One whose failure line the store
    /// refuses too goes all the same; after a failure of the moment (false) it waits on.
    private func fileHeld(_ id: Int64, _ fields: Wire.EnvelopeFields, result: Int64, placeholder: Bool) async -> Bool {
        do { try await recordFailure(fields, result: result, placeholder: placeholder, heldID: id) } catch {
            WriteFailures.note("messages.fileHeldEnvelope", error)
            return Self.isFinalForRow(error) ? await dropHeldEnvelope(id) : false
        }
        return true
    }

    /// Lost, the next re-check ends it again and tries once more.
    private func dropHeldEnvelope(_ id: Int64) async -> Bool {
        await store?.attempt("messages.dropHeldEnvelope") { db -> Void in try db.execute(sql: "DELETE FROM held_envelope WHERE id = ?", arguments: [id]) } != nil
    }

    /// Protocol §11; a message that could not be opened also leaves a placeholder bubble at its
    /// place. `heldID`: nil for a queue row, or the held envelope that goes with it.
    private func recordFailure(_ row: Wire.EnvelopeFields, result: Int64, placeholder: Bool, heldID: Int64?) async throws {
        guard let store else { return }
        let now = nowMs
        let mayAsk = try await store.write { db -> Bool in
            var messageID: Int64?
            // S6.5: no placeholder for what was deleted, already consumed or already recorded.
            let suppressed = try db.int(
                "SELECT 1 FROM conversation WHERE server_id = ? AND (cleared_seq >= ? OR state = 3)", [row.conversationID.uuidString, Int64(row.seq)]
            ) != nil || db.int(
                "SELECT 1 FROM replay WHERE sender_account = ? AND sender_device = ? AND client_id = ?",
                [row.senderAccount.uuidString, row.senderDevice.uuidString, row.clientID.bytes]
            ) != nil || db.int(
                "SELECT 1 FROM receive_failure WHERE sender_account = ? AND sender_device = ? AND client_id = ?",
                [row.senderAccount.uuidString, row.senderDevice.uuidString, row.clientID.bytes]
            ) != nil || Self.isDeletedForMe(row.conversationID, row.senderAccount, row.clientID, in: db)
            if placeholder, !suppressed, let conversation = try db.conversationRowID(row.conversationID) {
                let author = try db.contactID(row.senderAccount, nowMs: now)
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, counted,
                          author_device)
                        VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?, 1, ?)
                        """,
                    arguments: [
                        conversation, author, row.clientID.bytes, Int64(row.seq), Int64(row.seq), Int64(row.at), Int64(row.at),
                        StoredMessageKind.undecryptable.rawValue, StoredMessageState.received.rawValue, row.senderDevice.uuidString,
                    ]
                )
                if db.changesCount > 0 {
                    messageID = db.lastInsertedRowID
                    try Self.bumpConversation(conversation, seq: row.seq, unread: true, in: db)
                }
            }
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO receive_failure (conversation_server_id, sender_account, sender_device, client_id, result, message_id, at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    row.conversationID.uuidString, row.senderAccount.uuidString, row.senderDevice.uuidString, row.clientID.bytes, result,
                    messageID, Int64(now),
                ]
            )
            if let heldID {
                try db.execute(sql: "DELETE FROM held_envelope WHERE id = ?", arguments: [heldID])
            } else {
                try Self.noteIngest(row.conversationID, seq: row.seq, in: db)
                try self.commitQueue(row.q, in: db)
            }
            return result == 0 && messageID != nil
        }
        if mayAsk { askSoon() }
    }

    /// What waited on an account goes on when its list arrives or its key is accepted: commits
    /// first, then the held envelopes, each checked at its own place. Nil: at start, everything
    /// that waits.
    func resumeHeld(from account: ID16?) async {
        // The chains are not moved by two hands at once.
        await inLine {
            await $0.resumeHeldNow(from: account)
            await $0.sendDueReadPositions()
        }
    }

    /// Everything that waits, a conversation at a time: what arrives meanwhile goes in between, and
    /// stands behind one conversation's requests at most. Nothing ends for its age before it was
    /// tried with a connection.
    func resumeWaitingChats(isConnected: Bool) {
        guard let s = scope else { return }
        if let running = s.waitingPass {
            guard isConnected else { return }
            // What it asked for may have got no answer before this connect.
            guard !s.isWaitingPassConnected else {
                s.isWaitingPassDue = true
                return
            }
            // One that began without a connection tried what it could not get.
            running.cancel()
        }
        s.isWaitingPassConnected = isConnected
        s.isWaitingPassDue = false
        s.waitingPass = Self.$bound.withValue(s.key) {
            Task { [weak self] in await self?.goThroughWaitingChats(isConnected: isConnected) }
        }
    }

    private func goThroughWaitingChats(isConnected: Bool) async {
        guard let s = scope else { return }
        await tryWaitingChats(isConnected: isConnected)
        // Cancelled, the place is another pass's.
        guard !Task.isCancelled else { return }
        s.waitingPass = nil
        // However many connects came meanwhile, one pass serves them.
        if s.isWaitingPassDue, s.live, scope === s { resumeWaitingChats(isConnected: true) }
    }

    private func tryWaitingChats(isConnected: Bool) async {
        guard let s = scope, s.live, let store = s.store, await loadKeeping(s) else { return }
        // Not read, nothing was tried. Envelopes of a chat that is not here wait for a commit row.
        guard let waiting = try? await store.read({ db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT conversation_server_id FROM held_commit
                    UNION SELECT server_id FROM conversation c WHERE EXISTS (SELECT 1 FROM held_envelope h WHERE h.conversation_server_id = c.server_id)
                    """
            )
        }) else { return }
        // The store may be lent out meanwhile: the list says nothing of another one.
        func isOurs() -> Bool { s.live && scope === s && store.sameLease(s.store) && !Task.isCancelled }
        var unanswered = Set<String>()
        for conversation in waiting.compactMap(ID16.init(uuidString:)) {
            guard isOurs() else { return }
            if await !resumeHeldInLine(conversation, in: store) { unanswered.insert(conversation.uuidString) }
        }
        guard isOurs() else { return }
        await inLine { [unanswered] in
            guard store.sameLease($0.store) else { return }
            // The account's own deletes count for chats that are not here too.
            if let own = $0.own?.account { await $0.recheckHeld(.sender(own)) }
            if isConnected { await $0.dropLateHeld(but: unanswered, in: store) }
            // Once for all of them: what opened was published, and that writes it at once.
            await $0.writeTrustSnapshotIfNeeded()
        }
    }

    /// One conversation's commits that wait, then its envelopes, in line with the queue. False: a
    /// commit's try got no answer.
    private func resumeHeldInLine(_ conversation: ID16, in store: SessionStore) async -> Bool {
        await inLine {
            guard store.sameLease($0.store) else { return false }
            let unanswered = await $0.resumeHeldCommits(of: conversation).unanswered
            await $0.recheckHeld(.conversation(conversation))
            await $0.sendDueReadPositions()
            return unanswered?.isEmpty == true
        } ?? false
    }

    /// Nil: no session.
    private func inLine<T: Sendable>(_ work: @escaping @Sendable (isolated MessagesEngine) async -> T) async -> T? {
        guard let s = scope else { return nil }
        let key = s.key
        let previous = s.processGate
        let task = Self.$bound.withValue(key) {
            Task { [weak self] () -> T? in
                _ = await previous?.value
                guard let self else { return nil }
                return await work(self)
            }
        }
        s.processGate = Self.$bound.withValue(key) { Task { _ = await task.value } }
        return await task.value
    }

    /// When a row came that is stored without its version, so its age was not judged then; nil for
    /// the others, and for a header, which was checked whole. An Accept puts `received_at` later where the chat is not here: there the server's
    /// time stands, since nothing of that chat was opened before, and so nothing opens twice.
    private nonisolated static func unjudgedArrival(_ r: Row) -> UInt64? {
        guard (r["membership_version"] as Int64?) == nil, (r["reason"] as Int64) != heldHeader else { return nil }
        let received = r["received_at"] as Int64
        if let began = r["began_at"] as Int64?, received > began { return UInt64(max(0, received)) }
        return UInt64(max(0, min(received, (r["server_at"] as Int64?) ?? 0)))
    }

    /// From outside queue processing, in line with it: a re-check never races the queue's own, so
    /// no envelope is applied twice.
    func recheckHeldInLine(_ scope: HeldScope) async {
        await inLine {
            await $0.recheckHeld(scope)
            await $0.sendDueReadPositions()
        }
    }

    /// `resumeHeld` from inside queue processing.
    func resumeHeldNow(from account: ID16?) async {
        guard let s = scope, await loadKeeping(s), let startStore = s.store else { return }
        let (moved, unanswered) = await resumeHeldCommits()
        // In the middle of the queue, what it waits for may be a few rows on.
        if account == nil, let unanswered { await dropLateHeld(but: unanswered, in: startStore) }
        if let account {
            await recheckHeld(.sender(account))
            for conversation in moved { await recheckHeld(.conversation(conversation)) }
            // Envelopes that waited on commits whose actor was this account.
            await recheckHeld(.behindCommits)
        } else {
            await recheckHeld(.all)
        }
        await writeTrustSnapshotIfNeeded()
    }

    /// What waited for a commit or a group past its limit. `unanswered`: conversations whose commit
    /// was tried just now and got no answer; that says nothing, so they wait for the next try.
    private func dropLateHeld(but unanswered: Set<String>, in startStore: SessionStore) async {
        guard let s = scope, let own = s.own, startStore.sameLease(s.store) else { return }
        // A commit that waited past the limit will not be applied: its conversation can't be
        // verified (and says so) rather than waiting without end. One whose conversation waits on a
        // person's identity change waits for that choice, however long it takes; the Accept starts
        // its clock again. Who is in a group that is not here is not known, so any such choice
        // counts.
        let now = nowMs, oldest = now - min(now, UInt64(FixedChoices.messagesHeldCommitMaxAge * 1000))
        // Lost, the same commits are found stale again on the next resume.
        let stale = (await startStore.attempt("messages.dropStaleHeld") { db -> [String] in
            let stale = try String.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT h.conversation_server_id FROM held_commit h WHERE h.received_at < ? AND NOT EXISTS (
                      SELECT 1 FROM held_commit w JOIN contact p ON p.account_id = w.actor_account
                      WHERE w.conversation_server_id = h.conversation_server_id AND p.key_state = 2)
                    AND NOT EXISTS (
                      SELECT 1 FROM conversation c JOIN member m ON m.conversation_id = c.id JOIN contact p ON p.id = m.contact_id
                      WHERE c.server_id = h.conversation_server_id AND m.left_version IS NULL AND p.key_state = 2)
                    AND NOT (EXISTS (SELECT 1 FROM contact WHERE key_state = 2 AND state != 3)
                      AND NOT EXISTS (SELECT 1 FROM conversation c WHERE c.server_id = h.conversation_server_id))
                    """,
                arguments: [Int64(oldest)]
            ).filter { !unanswered.contains($0) }
            for conversation in stale { try Self.close(conversation, own: own, in: db) }
            // What waited as long for a conversation that never began ends as one this account is not
            // in, unless a commit row that may begin it still waits.
            let late = """
                received_at < ? AND NOT EXISTS (SELECT 1 FROM conversation c WHERE c.server_id = held_envelope.conversation_server_id)
                AND NOT EXISTS (SELECT 1 FROM held_commit w WHERE w.conversation_server_id = held_envelope.conversation_server_id)
                AND NOT EXISTS (SELECT 1 FROM contact WHERE key_state = 2 AND state != 3)
                """
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO receive_failure (conversation_server_id, sender_account, sender_device, client_id, result, at)
                    SELECT conversation_server_id, sender_account, sender_device, client_id, ?, ? FROM held_envelope WHERE \(late)
                    """,
                arguments: [Self.failureResult(.notMember), Int64(now), Int64(oldest)]
            )
            try db.execute(sql: "DELETE FROM held_envelope WHERE \(late)", arguments: [Int64(oldest)])
            return stale
        }) ?? []
        guard s.live, startStore.sameLease(s.store) else { return }
        for c in stale.compactMap(ID16.init(uuidString:)) { s.chains[c] = nil }
    }

    /// In queue order, each conversation up to the first commit whose actor's key is still unknown
    /// at its place. Returns the conversations whose chain moved, and those whose try was not
    /// answered, by the server or by the store; nil where not all were tried. `only`: nil for all.
    private func resumeHeldCommits(of only: ID16? = nil) async -> (moved: Set<ID16>, unanswered: Set<String>?) {
        guard let s = scope, let startStore = s.store, let own = s.own else { return ([], nil) }
        struct Held: Sendable {
            let id: Int64
            let place: QueuePlace
            let seq: UInt64
            let conversation: String
            let change: Data
        }
        guard let rows = try? await startStore.read({ db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT id, queue_count, queue_number, seq, conversation_server_id, change FROM held_commit
                    \(only == nil ? "" : "WHERE conversation_server_id = ?") ORDER BY conversation_server_id, queue_count, queue_number
                    """,
                arguments: only.map { [$0.uuidString] } ?? []
            ).map { Held(id: $0["id"], place: Self.heldPlace($0), seq: UInt64($0["seq"] as Int64), conversation: $0["conversation_server_id"], change: $0["change"]) }
        }) else { return ([], nil) }
        var moved = Set<ID16>()
        var stopped = Set<String>(), unanswered = Set<String>()
        // Nothing that is not read, answered or stored now was tried: all of it waits for the next
        // resume.
        func leave(_ conversation: String) {
            stopped.insert(conversation)
            unanswered.insert(conversation)
        }
        for held in rows where !stopped.contains(held.conversation) {
            guard s.live, startStore.sameLease(s.store) else { return (moved, nil) }
            let named = ID16(uuidString: held.conversation)
            let stored: MembershipChain?, begins: Bool
            do {
                stored = if let named { try await storedChain(of: named) } else { nil }
                begins = if stored == nil, let named { try await isAbsent(named) } else { false }
            } catch {
                // Not read now, which is not gone.
                leave(held.conversation)
                continue
            }
            if begins, let conversation = named {
                guard let (c, sig) = SignedBlob.decode(held.change), let commit = try? SignedCommit(c: c, sig: sig) else {
                    if await !dropHeldCommit(held.id, of: held.conversation, in: startStore) { leave(held.conversation) }
                    continue
                }
                // Signed by the key that waits for an Accept: nothing to ask the server meanwhile.
                if await pin(of: commit.commit.actorAccount)?.state == .changed,
                   trust[commit.commit.actorAccount]?.bootstrapDeviceKey(commit.commit.actorDevice) == nil {
                    stopped.insert(held.conversation)
                    continue
                }
                do {
                    switch try await begin(commit, seq: held.seq, settle: { db in
                        try db.execute(sql: "DELETE FROM held_commit WHERE id = ?", arguments: [held.id])
                    }) {
                    case .began: moved.insert(conversation)
                    case .refused: if await !dropHeldCommit(held.id, of: held.conversation, in: startStore) { leave(held.conversation) }
                    case .waits, nil: stopped.insert(held.conversation)
                    }
                } catch where Self.isFinalForRow(error) {
                    if await !dropHeldCommit(held.id, of: held.conversation, in: startStore) { leave(held.conversation) }
                } catch {
                    s.chains[conversation] = nil
                    leave(held.conversation)
                }
                continue
            }
            guard let conversation = named, var chain = stored else {
                guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return (moved, nil) }
                // A conversation that is gone or can't be verified applies nothing more.
                stopped.insert(held.conversation)
                let isStored = await writeStore.attempt("messages.dropHeld") { db -> Void in
                    guard try db.int(
                        "SELECT 1 FROM conversation WHERE server_id = ? AND state NOT IN (?, ?)",
                        [held.conversation, StoredConversationState.unverifiable.rawValue, StoredConversationState.deleted.rawValue]
                    ) == nil else { return }
                    try Self.dropHeld(held.conversation, in: db)
                } != nil
                if !isStored { leave(held.conversation) }
                continue
            }
            guard s.live else { return (moved, nil) }
            guard let (c, sig) = SignedBlob.decode(held.change), let commit = try? SignedCommit(c: c, sig: sig) else {
                if await !dropHeldCommit(held.id, of: held.conversation, in: startStore) { leave(held.conversation) }
                continue
            }
            if await pin(of: commit.commit.actorAccount)?.state == .changed {
                stopped.insert(held.conversation)
                continue
            }
            let outcome: CommitRowOutcome?, readmitted: Readmission?
            let version = chain.receiveState.version
            do {
                outcome = try await applyCommit(commit, seq: held.seq, at: held.place, to: &chain, admitted: true)
                readmitted = outcome == nil || chain.unverifiable ? nil : try await readmission(after: version, in: chain)
            } catch where Self.isFinalForRow(error) {
                if await !dropHeldCommit(held.id, of: held.conversation, in: startStore) { leave(held.conversation) }
                continue
            } catch {
                // No network: it waits for the next list or Accept, or the next start.
                leave(held.conversation)
                continue
            }
            guard outcome != nil else {
                stopped.insert(held.conversation)
                continue
            }
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return (moved, nil) }
            let applied = chain
            let unverifiable = chain.unverifiable
            let account = own.account
            let leavingKeys = accountDataKeys()
            let sessionKey = s.key, now = nowMs
            // The chain moves in memory only once its move is stored with the held row's removal: a
            // failed write leaves both as they were, and the commit is applied on the next resume.
            let saved = await writeStore.attemptReporting("messages.applyHeldCommit") { db -> Void in
                try db.execute(sql: "DELETE FROM held_commit WHERE id = ?", arguments: [held.id])
                guard try db.conversationRowID(conversation) != nil else { return }
                try self.saveChain(applied, in: db, nowMs: now, own: account, keys: leavingKeys, readmitted: readmitted, sessionKey: sessionKey)
                // "Can't verify this group.": nothing more is applied; what waited goes.
                if unverifiable { try Self.close(held.conversation, by: (commit, held.seq), own: own, in: db) }
            }
            guard s.live else { return (moved, nil) }
            if case .failure(let error) = saved {
                s.chains[conversation] = nil
                let goes = if Self.isFinalForRow(error) { await dropHeldCommit(held.id, of: held.conversation, in: startStore) } else { false }
                if !goes { leave(held.conversation) }
                continue
            }
            s.chains[conversation] = unverifiable ? nil : applied
            if unverifiable { stopped.insert(held.conversation) }
            moved.insert(conversation)
        }
        if !moved.isEmpty, s.live {
            await publishAll()
            if s.live {
                for c in moved { emit(.messagesChanged(conversationID: c.uuidString)) }
                notifyCountdownDrained()
            }
        }
        return (moved, unanswered)
    }

    /// One refused for good goes, and the next is tried. False: it could not go now.
    private func dropHeldCommit(_ id: Int64, of conversation: String, in store: SessionStore) async -> Bool {
        if let conversation = ID16(uuidString: conversation) { chains[conversation] = nil }
        return await store.attempt("messages.dropRefusedHeld") { db -> Void in
            try db.execute(sql: "DELETE FROM held_commit WHERE id = ?", arguments: [id])
        } != nil
    }

    private nonisolated static func heldPlace(_ row: Row) -> QueuePlace {
        QueuePlace(count: UInt64(row["queue_count"] as Int64), number: UInt64(row["queue_number"] as Int64))
    }

    enum HeldScope: Sendable {
        case sender(ID16)
        case conversation(ID16)
        case behindCommits
        case all
    }

    /// Checked again from step 5, each at its own place in the queue (its queue number for the
    /// sender's device, its `seq` for the membership version), never against whatever is current
    /// when the check runs (protocol §10 rule 3). It ends as its row would have ended, with the same
    /// failure line; one whose conversation cannot be read now, or that still waits, stays.
    /// False: not everything was looked at, for want of an answer from the server or the store.
    @discardableResult
    func recheckHeld(_ scope: HeldScope) async -> Bool {
        guard let s = self.scope, await loadKeeping(s), let startStore = s.store, let own = s.own else { return false }
        let now = nowMs
        // The store may be lent out during any wait below.
        func isOurs() -> Bool { s.live && startStore.sameLease(s.store) }
        let (filter, arguments): (String, [String]) = switch scope {
        case .sender(let account): ("sender_account = ?", [account.uuidString])
        case .conversation(let conversation): ("conversation_server_id = ?", [conversation.uuidString])
        // A header keeps its reason, whatever it waits for.
        case .behindCommits: ("reason IN (2, \(Self.heldHeader))", [])
        case .all: ("1", [])
        }
        // What waits for its sender. A header without a version has no signature: its sender was
        // checked when it came.
        let waitsForSender = "(reason IN (0, 1) OR reason = \(Self.heldHeader) AND membership_version IS NOT NULL)"
        // The senders still in doubt, by the pins: what waits for one is not even read.
        guard let senders = try? await startStore.read({ db in
            try Row.fetchAll(
                db, sql: "SELECT DISTINCT sender_account, sender_device FROM held_envelope WHERE \(waitsForSender) AND \(filter)",
                arguments: StatementArguments(arguments)
            ).map { ($0["sender_account"] as String, $0["sender_device"] as String) }
        }) else { return false }
        var isAnswered = true
        var inDoubt = [String]()
        for (account, device) in senders {
            guard let id = ID16(uuidString: account), let deviceID = ID16(uuidString: device) else { continue }
            let pinned: ContactTrust?
            do { pinned = try await storedPin(of: id) } catch {
                isAnswered = false
                pinned = nil
            }
            if pinned?.state == .changed || pinned?.historicalDeviceKey(deviceID) == nil { inDoubt.append(account + device) }
        }
        guard isOurs() else { return false }
        let doubted = String(decoding: (try? JSONEncoder().encode(inDoubt)) ?? Data("[]".utf8), as: UTF8.self)
        guard let rows = try? await startStore.read({ db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT id, queue_count, queue_number, seq, conversation_server_id, sender_account, sender_device, client_id,
                      server_at, reason, membership_version, received_at,
                      (SELECT created_at FROM conversation c WHERE c.server_id = held_envelope.conversation_server_id) AS began_at
                    FROM held_envelope WHERE \(filter) AND NOT (\(waitsForSender) AND sender_account || sender_device IN (SELECT value FROM json_each(?)))
                    ORDER BY queue_count, queue_number
                    """,
                arguments: StatementArguments(arguments + [doubted])
            ).map { r in
                (id: r["id"] as Int64, place: Self.heldPlace(r), seq: UInt64(r["seq"] as Int64),
                 conversation: r["conversation_server_id"] as String, sender: r["sender_account"] as String, device: r["sender_device"] as String,
                 client: r["client_id"] as Data, serverAt: (r["server_at"] as Int64?).map { UInt64($0) },
                 isHeader: (r["reason"] as Int64) == Self.heldHeader, reason: r["reason"] as Int64, unjudgedAt: Self.unjudgedArrival(r))
            }
        }) else { return false }
        var touched = Set<ID16>()
        // Each asked for once a pass, not once for each envelope.
        var unread = Set<ID16>()
        // Chats that are not here or wait for a commit, those that do not, and the last members of
        // those that can't be verified.
        var waiting = Set<ID16>(), moving = Set<ID16>()
        var closed = [ID16: MembershipChain]()
        var named = [ID16: UInt64]()
        var aheadNotHad = Set<ID16>()
        // The lowest version whose commits could not be had now, and the lowest behind an Accept.
        var notHad = [ID16: UInt64](), behind = [ID16: UInt64]()
        // The senders whose list was asked for, and those of them without an answer.
        var asked = Set<ID16>(), silent = Set<ID16>()
        for held in rows {
            guard isOurs() else { return false }
            guard let conversation = ID16(uuidString: held.conversation), !unread.contains(conversation), let account = ID16(uuidString: held.sender),
                  account == own.account || !waiting.contains(conversation)
            else { continue }
            // One in memory at a time: a full room is many megabytes.
            let plaintext: Data?
            do {
                plaintext = try await startStore.read { db in try Data.fetchOne(db, sql: "SELECT plaintext FROM held_envelope WHERE id = ?", arguments: [held.id]) }
            } catch {
                isAnswered = false
                continue
            }
            guard let plaintext, let (header, rest) = SignedBlob.decode(plaintext), let (body, sig) = SignedBlob.decode(rest),
                  let h = try? EnvelopeHeader(parsing: header)
            else { continue }
            let isOwnDelete = Self.isOwnDelete(h, body, own: own)
            // A conversation that can't be verified holds only what came before that.
            var stored = closed[conversation]
            var isClosed = stored != nil
            do {
                if !isClosed {
                    stored = try await storedChain(of: conversation)
                    isClosed = stored == nil
                }
                if !isOwnDelete {
                    if stored == nil {
                        stored = try await closedChain(of: conversation)
                        closed[conversation] = stored
                    }
                    // Not here, or still behind a commit that waits: it stays.
                    if stored != nil, !moving.contains(conversation), try await !hasHeldCommits(conversation) { moving.insert(conversation) }
                    guard moving.contains(conversation) else {
                        waiting.insert(conversation)
                        continue
                    }
                }
            } catch {
                // Not readable now: it stays.
                unread.insert(conversation)
                isAnswered = false
                continue
            }
            guard isOurs() else { return false }
            // The server's time when it took it (a countdown counts from it); older held rows have
            // only the sender's.
            let fields = Wire.EnvelopeFields(q: held.place.number, seq: held.seq, at: held.serverAt ?? h.senderTs, conversationID: conversation, header: h)
            if let came = held.unjudgedAt, Opening.isTooOld(h, nowMs: came, keeping: s.kept) {
                if await !fileHeld(held.id, fields, result: Self.failureResult(.stale), placeholder: false) { isAnswered = false }
                continue
            }
            let p = EnvelopePlaintext(header: h, headerBytes: header, body: body, sig: sig, bucket: MessagesRules.paddingBuckets[0])
            let device = held.device, client = held.client
            let replayed = (try? await startStore.read { db in
                try Self.isReplayed(account: held.sender, device: device, client: client, in: db)
            }) ?? false
            do { _ = try await storedPin(of: account) } catch {
                isAnswered = false
                continue
            }
            if !isOwnDelete, !isClosed {
                do {
                    if named[conversation] == nil { named[conversation] = try await startStore.read { db in try Self.waitingVersion(conversation, in: db) } }
                    // Read again: the queue may have moved the chain during the reads above.
                    stored = try await storedChain(of: conversation)
                } catch {
                    unread.insert(conversation)
                    isAnswered = false
                    continue
                }
            }
            guard isOurs() else { return false }
            if !isOwnDelete, !isClosed, let here = stored, let latest = named[conversation], latest > h.membershipVersion,
               hasCommitsAhead(here, through: latest, before: held.seq) {
                guard !aheadNotHad.contains(conversation) else { continue }
                // Its commits cannot be read now, or one waits for an Accept: it stays.
                let ahead: MembershipChain?
                do { ahead = try await chainAhead(here, through: latest, before: held.seq) } catch {
                    aheadNotHad.insert(conversation)
                    isAnswered = false
                    continue
                }
                guard isOurs() else { return false }
                guard let ahead else {
                    if await !noteWaits(held.id, for: 2, before: held.reason, in: startStore) { isAnswered = false }
                    continue
                }
                stored = ahead
            }
            // Bindings were checked when the row came; the re-check starts at step 5, with the pin
            // of this moment: an identity change can arrive while its commits are fetched.
            func check(_ chain: MembershipChain?) -> OpenOutcome? {
                let place = Opening.Place(q: held.place.number, seq: held.seq)
                let context = OpeningState(
                    pin: s.trust[account], replayed: replayed, chain: chain, removalClockMs: s.removalClockMs(now), heldAt: held.place, isOwnDelete: isOwnDelete
                )
                if held.isHeader { return Opening.checkHeader(p, heldAt: place, nowMs: now, context: context) }
                return Opening.check(
                    p, row: nil, heldAt: place, own: own.named(ownShownName), prekeyID: h.prekeyID, nowMs: now, keeping: s.kept, context: context
                )
            }
            let leavesPlace = h.envelopeClass == .message && account != own.account
            var outcome = check(stored)
            if outcome == .unverified, held.reason == 2, s.trust[account]?.historicalDeviceKey(h.senderDevice) == nil {
                // Behind a commit nobody asked for its sender's list. It waits for that only once
                // the server answered.
                if asked.insert(account).inserted {
                    do { try await refreshDevices(account) } catch { if !error.isFinalRefusal { silent.insert(account) } }
                    guard isOurs() else { return false }
                }
                guard !silent.contains(account) else {
                    isAnswered = false
                    continue
                }
                outcome = check(stored)
            }
            if outcome == .needCommits, !isClosed, var c = stored {
                if let version = behind[conversation], h.membershipVersion >= version {
                    if await !noteWaits(held.id, for: 2, before: held.reason, in: startStore) { isAnswered = false }
                    continue
                }
                if let version = notHad[conversation], h.membershipVersion >= version { continue }
                let missing: [MembershipChain.Fetched]
                do { missing = try await fetchCommits(conversation, after: c.receiveState.version, through: h.membershipVersion) } catch {
                    guard isOurs() else { return false }
                    guard error.isFinalRefusal else {
                        notHad[conversation] = h.membershipVersion
                        isAnswered = false
                        continue
                    }
                    if await !fileHeld(held.id, fields, result: 0, placeholder: leavesPlace) { isAnswered = false }
                    touched.insert(conversation)
                    continue
                }
                // Its commits expired from the queue (rule 4): fetched and checked, their actors by
                // the current lists only, then it is. Behind a pending identity change, or a list
                // that cannot be read now, it stays.
                let version = c.receiveState.version
                let areReady: Bool
                do { areReady = try await prepareOutOfBandActors(missing.map(\.commit).filter { $0.commit.newVersion > version }) } catch {
                    notHad[conversation] = h.membershipVersion
                    isAnswered = false
                    continue
                }
                guard isOurs() else { return false }
                guard areReady else {
                    behind[conversation] = h.membershipVersion
                    if await !noteWaits(held.id, for: 2, before: held.reason, in: startStore) { isAnswered = false }
                    continue
                }
                c = s.chains[conversation] ?? c
                if c.fillGap(missing, before: held.seq, actorKey: { [trust] a, d in trust[a]?.currentDeviceKey(d) }) {
                    let moved = c, account = own.account
                    let leavingKeys = accountDataKeys()
                    let sessionKey = s.key
                    let readmitted: Readmission?
                    do { readmitted = try await readmission(after: version, in: moved) } catch {
                        isAnswered = false
                        continue
                    }
                    guard isOurs() else { return false }
                    // Stored before it counts: a failed write leaves the chain and the envelope as
                    // they were, for the next re-check.
                    let saved = await startStore.attemptReporting("messages.saveFilledChain") { db -> Void in
                        try self.saveChain(moved, in: db, nowMs: now, own: account, keys: leavingKeys, readmitted: readmitted, sessionKey: sessionKey)
                    }
                    guard isOurs() else { return false }
                    if case .failure(let error) = saved {
                        s.chains[conversation] = nil
                        if Self.isFinalForRow(error) {
                            if await !fileHeld(held.id, fields, result: 0, placeholder: leavesPlace) { isAnswered = false }
                            touched.insert(conversation)
                        } else {
                            isAnswered = false
                        }
                        continue
                    }
                    s.chains[conversation] = c
                    if readmitted != nil { await publishAll() }
                    guard isOurs() else { return false }
                    outcome = check(c)
                }
            }
            guard isOurs() else { return false }
            switch outcome {
            case .accepted(let opened):
                // Its removal commits with its effect: a failed write keeps it held for the next
                // re-check.
                do { try await applyBody(opened, fields: fields, heldID: held.id) } catch {
                    WriteFailures.note("messages.applyHeldEnvelope", error)
                    guard isOurs() else { return false }
                    guard Self.isFinalForRow(error) else {
                        isAnswered = false
                        continue
                    }
                    if await !fileHeld(held.id, fields, result: 0, placeholder: leavesPlace) { isAnswered = false }
                }
                touched.insert(conversation)
            case nil:
                if await !fileHeld(held.id, fields, result: 0, placeholder: leavesPlace) { isAnswered = false }
                touched.insert(conversation)
            // Its device was listed and is removed at this place, for good: only its age is left.
            case .unverified where s.trust[account]?.state != .changed && s.trust[account]?.historicalDeviceKey(h.senderDevice) != nil
                && Opening.isTooOld(h, nowMs: now, keeping: s.kept):
                if await !fileHeld(held.id, fields, result: Self.failureResult(.stale), placeholder: false) { isAnswered = false }
            case .unverified, .held: if await !noteWaits(held.id, for: outcome == .held ? 1 : 0, before: held.reason, in: startStore) { isAnswered = false }
            case .needCommits: if await !fileHeld(held.id, fields, result: Self.failureResult(.membershipFork), placeholder: false) { isAnswered = false }
            case .failed(.duplicate): if await !dropHeldEnvelope(held.id) { isAnswered = false }
            case .failed(let failure): if await !fileHeld(held.id, fields, result: Self.failureResult(failure), placeholder: false) { isAnswered = false }
            }
        }
        if !touched.isEmpty, s.live {
            await publishAll()
            if s.live {
                for c in touched { emit(.messagesChanged(conversationID: c.uuidString)) }
                notifyCountdownDrained()
            }
        }
        return isAnswered
    }
}

extension Wire {
    struct EnvelopeFields: Sendable {
        let q: UInt64
        let seq: UInt64
        let at: UInt64
        let conversationID: ID16
        let senderAccount: ID16
        let senderDevice: ID16
        let clientID: ID16

        init(_ row: EnvelopeRow) {
            q = row.q
            seq = row.seq
            at = row.at
            conversationID = row.conversationID
            senderAccount = row.senderAccount
            senderDevice = row.senderDevice
            clientID = row.clientID
        }

        init(q: UInt64, seq: UInt64, at: UInt64, conversationID: ID16, header: EnvelopeHeader) {
            self.q = q
            self.seq = seq
            self.at = at
            self.conversationID = conversationID
            senderAccount = header.senderAccount
            senderDevice = header.senderDevice
            clientID = header.clientID
        }
    }
}

// An accept of this account's DM request: from its `request_accepted` row, or from the server's
// answer at a connect when the row never came (`recheckRequests`).
extension MessagesEngine {
    /// Before the accept is stored: a send or reserve refused `request_pending` meanwhile asks
    /// again at once.
    func noteAccept(_ conversation: ID16) {
        acceptsWhileCreating.insert(conversation)
        acceptsWhileSending.insert(conversation)
        acceptCounts[conversation, default: 0] += 1
    }

    /// In the caller's transaction: held items go (wire §14 `request_pending`), and the one who
    /// accepted is a friend.
    nonisolated static func applyAccept(conversation: ID16, by account: ID16, nowMs: UInt64, in db: Database) throws {
        guard let id = try db.conversationRowID(conversation) else { return }
        try applyAccept(conversationRow: id, by: account, nowMs: nowMs, in: db)
    }

    nonisolated static func applyAccept(conversationRow id: Int64, by account: ID16, nowMs: UInt64, in db: Database) throws {
        try db.execute(sql: "UPDATE conversation SET outgoing_request = 0 WHERE id = ?", arguments: [id])
        try db.execute(
            sql: "UPDATE outbox SET state = 1, next_attempt_at = ? WHERE conversation_id = ? AND state = 0", arguments: [Int64(nowMs), id]
        )
        // Photos and files that waited go up now.
        try Self.releaseHeldUploads(conversationRow: id, in: db)
        try db.execute(sql: "UPDATE contact SET state = 1 WHERE account_id = ? AND state = 0", arguments: [account.uuidString])
    }

    /// A `request_accepted` row (wire §8): an accept only where the other member's device proves
    /// it, or, before the cut-over, on the server's word. The row names this account's DM with the
    /// account it says accepted; anything else is no accept. Applied once: a row for a DM that no
    /// longer waits changes nothing but the proof kept with it.
    private func takeAcceptRow(_ r: Wire.RequestAcceptedRow, nowMs now: UInt64) async throws {
        guard let s = scope, let startStore = s.store, let own = s.own else { return }
        var verdict = AcceptVerdict.refused
        if r.accountID != own.account, Identifiers.dmConversationID(own.account, r.accountID) == r.conversationID {
            verdict = await judgeAccept(r.proof, conversation: r.conversationID, peer: r.accountID)
        }
        guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
        // The server's word alone: not past the cut-over.
        let proven = verdict == .proven
        guard proven || (verdict == .bare && !acceptNeedsProof()) else {
            Self.log.error("request_accepted without a proof that holds; ignored")
            try await writeStore.write { db in try self.commitQueue(r.q, in: db) }
            return
        }
        noteAccept(r.conversationID)
        let waits = waitsSQL()
        let ended = try await writeStore.write { db -> Bool in
            try self.commitQueue(r.q, in: db)
            guard let id = try db.conversationRowID(r.conversationID) else { return false }
            if proven { return try Self.noteProvenAccept(conversationRow: id, waits: waits, nowMs: now, in: db) }
            // Never for a DM that holds no request of this account's.
            guard try db.int(
                "SELECT 1 FROM conversation c JOIN contact p ON p.id = c.peer_contact_id WHERE c.id = ? AND c.kind = 0 AND c.outgoing_request = 1 AND p.state != ?",
                [id, StoredContactState.deleted.rawValue]
            ) != nil else { return false }
            try Self.applyAccept(conversationRow: id, by: r.accountID, nowMs: now, in: db)
            return true
        }
        if ended, s.live { didAccept(r.conversationID, by: r.accountID) }
    }

    func didAccept(_ conversation: ID16, by account: ID16) {
        guard scope != nil else { return }
        // Friends now: this account's name and photo go back, again even where a message request
        // carried them (a request deleted before it was read lost them, wire §8 `void`). Off this
        // row's processing: the queue does not wait for an upload. Never to someone this account
        // blocked since it asked (`sendProfileIfNeeded`).
        Task { await self.resendProfile(to: conversation) }
        // People Nearby shows the match live.
        let accepted = account.uuidString.lowercased()
        let targets = listeners.withLock { $0.accepts }
        for c in targets.values { c.yield(accepted) }
    }
}

private extension Wire.QueueRow {
    /// Rows up to `place` are gone (wire §6 rule 3): the cursor moves past them in line with the
    /// batches, at the queue position the server spoke of.
    static func expired(through place: UInt64) -> Wire.QueueRow { .void(Wire.VoidRow(q: place, at: 0)) }
}
