import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// A background wake collects what waits in the queue (protocol §7 rule 1).
extension MessagesEngine {
    /// Read, stored and acknowledged as in front (`drainQueue`), then told as delivered. Nobody
    /// looks: nothing counts as read, no connection shows, and pictures wait (`picturesWait`). Ends
    /// by itself, at its limit from `start`, or soon after iOS cancels the wake; the next read goes
    /// on from what is stored. At the limit with Plain in front, only the wake ends: the read there
    /// waits for this one's page.
    func collectAway(since start: ContinuousClock.Instant) async {
        guard let s = scope, s.live, !active, !Task.isCancelled, !s.collectsAway, !updateRequired, !hasUnreadableBootState else { return }
        s.collectsAway = true
        s.picturesWait = true
        let (ended, end) = AsyncStream<Void>.makeStream()
        let limit = start + .seconds(config.awayCollectLimit), settle = config.awayCollectSettle
        let work = Task {
            await self.collectAwayNow()
            s.collectsAway = false
            s.collectsInFront = false
            s.collecting = nil
            end.finish()
        }
        s.collecting = work
        // A batch being stored does not hear the cancel. It is waited for only so long: what is not
        // committed by then comes again.
        let stop: @Sendable () -> Void = {
            work.cancel()
            Task {
                try? await Task.sleep(for: .seconds(settle))
                end.finish()
            }
        }
        let timer = Task {
            #if DEBUG
            if let wait = self.awayLimitForTest { await wait() } else { try? await Task.sleep(until: limit, clock: .continuous) }
            #else
            try? await Task.sleep(until: limit, clock: .continuous)
            #endif
            guard !Task.isCancelled else { return }
            if self.active, s.live, s.collectsAway {
                s.collectsInFront = true
                end.finish()
            } else {
                stop()
            }
        }
        // Its own task: a cancelled one would not wait.
        let waiting = Task { for await _ in ended {} }
        await withTaskCancellationHandler { await waiting.value } onCancel: { stop() }
        timer.cancel()
    }

    private func collectAwayNow() async {
        // The countdown cards' pass of the same wake may be reading it.
        while queueDrains > 0, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
        guard !Task.isCancelled, !active else { return }
        let before = await committedQueue()
        let isAtEnd = await drainQueue()
        if isAtEnd {
            await noteContact()
            notifyCountdownDrained()
            if await hasAnyHeldCommits() { await resumeHeld(from: nil) }
        }
        // A pass under way is waited for: the wake ends with what it stored told.
        while draining, !Task.isCancelled, !active { try? await Task.sleep(for: .milliseconds(100)) }
        // Opened meanwhile, Plain's own loop goes on.
        if !Task.isCancelled, !active { await drainOutbox() }
        // The account's other devices read from the log what this one acknowledged.
        guard !Task.isCancelled, !active, await committedQueue() > before else { return }
        await flushHistory(byItself: true)
    }

    // MARK: What is gone for good

    /// `engine_value` "away.loss": one row, so the same loss is told once.
    private static let lossKey = "away.loss"
    private static let contactKey = "away.contact"
    private static let lossNoted = Data([1]), lossShown = Data([2])

    nonisolated static func showsLoss(in db: Database) throws -> Bool { try db.engineValue(lossKey) == lossShown }

    private nonisolated static func noteLoss(in db: Database) throws {
        if try db.engineValue(lossKey) == nil { try db.setEngineValue(lossKey, lossNoted) }
    }

    /// Passes a place without a row. Of an expiry (`at` 0), every row above this device's place went
    /// unread. `beganAgain`: the queue's numbers started over in this run, so place 0 says nothing of
    /// what was read.
    nonisolated static func passVoid(_ row: Wire.VoidRow, beganAgain: Bool, in db: Database) throws {
        if row.at == 0 {
            let place = try db.int("SELECT queue_committed FROM account WHERE id = 1") ?? 0
            if Int64(row.q) > place, place > 0 || !beganAgain { try noteLoss(in: db) }
        }
        try commitQueue(row.q, in: db)
    }

    /// The queue was read to its end now. Written at most once an hour.
    private func noteContact() async {
        let now = Int64(nowMs)
        await store?.attempt("messages.contact") { db -> Void in
            if let last = try Self.lastContact(in: db), now >= last, now - last < 3_600_000 { return }
            try db.setEngineValue(Self.contactKey, Data(String(now).utf8))
        }
    }

    private nonisolated static func lastContact(in db: Database) throws -> Int64? {
        try db.engineValue(contactKey).flatMap { Int64(String(decoding: $0, as: UTF8.self)) }
    }

    /// In the transaction that binds a returning device, before its old prekeys go. The server ended
    /// its session, and its queue with it: a loss after a time without contact
    /// (`FixedChoices.messagesLossAway`). A store from before the contact was written tells by its
    /// last prekey, of which an upkeep leaves four whole windows ahead.
    nonisolated static func noteEndedQueue(nowMs: UInt64, in db: Database) throws {
        let byPrekey = try db.int("SELECT max(not_after) FROM own_prekey WHERE state != ?", [prekeyPending])
            .map { Int64($0) - 4 * Int64(MessagesRules.prekeyWindowMs) }
        guard let last = try lastContact(in: db) ?? byPrekey else { return }
        if last < Int64(nowMs) - Int64(FixedChoices.messagesLossAway * 1000) { try noteLoss(in: db) }
    }

    /// At a connect, once the queue is read: a noted loss is told, unless another device of the
    /// account was there. What that one received comes from the history log. No answer: the next
    /// connect asks again.
    func settleLoss() async {
        await noteContact()
        guard let s = scope, let startStore = s.store, let own = s.own, let token = s.token,
              ((try? await startStore.read { db in try db.engineValue(Self.lossKey) }) ?? nil) == Self.lossNoted
        else { return }
        let answer: Wire.DevicesResponse
        do { answer = try await api.call("GET", "/v1/accounts/\(own.account.uuidString)/devices", token: token) } catch {
            handleSessionError(error, token: token)
            return
        }
        guard s.live, s.token == token, startStore.sameLease(s.store), let devices = answer.devices else { return }
        // Nothing changes when another connect told it meanwhile, or it was read.
        let isCovered = devices.contains { $0.deviceID != own.device && !$0.dormant && $0.signedOut != true }
        let done: Void? = await startStore.attempt("messages.settleLoss") { db -> Void in
            guard try db.engineValue(Self.lossKey) == Self.lossNoted else { return }
            try db.setEngineValue(Self.lossKey, isCovered ? nil : Self.lossShown)
        }
        if done != nil, !isCovered, s.live { await publishAll() }
    }

    /// The list's line was read.
    func lossSeen() async {
        await withSession(orElse: ()) {
            guard let store else { return }
            let done: Void? = await store.attempt("messages.lossSeen") { db -> Void in
                if try Self.showsLoss(in: db) { try db.setEngineValue(Self.lossKey, nil) }
            }
            if done != nil { await publishAll() }
        }
    }
}
