import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// What a new connection repairs (wire §6, §7; storage S6.11, S6.12).
extension MessagesEngine {
    /// Everything that waited for the network goes now. `reconnect`: not the run's first connect,
    /// whose account data `resume` already started.
    func didConnect(reconnect: Bool = true) async {
        if reconnect { syncAccountData() }
        // A code another device showed before the stream was up: its `join` event is gone (never
        // stored, wire §6).
        Task { await self.refreshLiveJoins() }
        // One that could not finish goes again, off the connect's path.
        if blocksSyncOwed, let token { Task { await self.syncBlocks(token: token) } }
        // If the last batch's answer was lost, no new row would repeat it.
        tellServer()
        await requeueUnanswered()
        friendMayBeBack(nil, .ask)
        // A notice owed to Plain Team for a deleted chat, whatever its age.
        await flushTeamForget()
        // Copies owed to people left out of a message whose key was taken since: the connect waits
        // for none of it.
        connectWorks += 1
        Task {
            await self.resendOwedExclusions()
            self.connectWorks -= 1
        }
        connectWorks += 1
        Task {
            await self.expireSentRecords()
            self.connectWorks -= 1
        }
        askSoon()
        // Keys for the weeks after the next five: nothing waits for them either.
        connectWorks += 1
        Task {
            await self.keepPrekeysLong()
            self.connectWorks -= 1
        }
        if let pushToken, pushSentKey != pushKey(pushToken.token, sandbox: pushToken.sandbox) {
            await registerPushToken(pushToken.token, sandbox: pushToken.sandbox)
        }
        await resendReadPositions()
        await refreshUnread()
        await flushReports()
        // Notification replies that waited for their conversation become its draft.
        await adoptWaitingReplies()
        retryOwedWritesIfAny()
        // Profile photos owed or about to expire go again; friends' photos still to fetch come.
        await checkProfilePhotos()
        // Card pictures a passing failure left waiting go once more (the network or Plain is back).
        await retryWaitingCardImages()
        // Off the connect's path.
        Task { await self.tellOwnDevices() }
        Task { await self.settleLoss() }
        Task { await self.commentMentionsUpkeep() }
    }

    /// Sends what batches owe the server, in rounds: the acknowledgement of the highest committed
    /// place, the read positions due, then receipts and history. Returns at once: the next batch
    /// waits for none of it. Asked while a round runs, one more follows, so many batches share an
    /// acknowledgement. The order holds in a round, not for a batch: a round may carry the read
    /// position of a batch that the next one acknowledges.
    func tellServer(afterBatch: Bool = false) {
        guard let s = scope else { return }
        s.tellAsked = true
        if afterBatch { s.tellsBatch = true }
        guard s.telling == nil else { return }
        s.telling = Self.$bound.withValue(s.key) {
            LifecycleGateContext.$heldEngines.withValue([]) {
                Task { [weak self] in await self?.tellNow() }
            }
        }
    }

    /// Cancelled, whoever did so has let go of the handle already.
    private func tellNow() async {
        guard let s = scope else { return }
        while !Task.isCancelled, s.live, s.tellAsked {
            s.tellAsked = false
            await ackCommitted()
            guard !Task.isCancelled, s.live else { return }
            await sendReadPositionsNow()
            guard !Task.isCancelled, s.live else { return }
            guard s.tellsBatch else { continue }
            s.tellsBatch = false
            // What the batches accepted goes to the account's history log.
            s.historyForgetAsked = true
            scheduleHistoryFlush()
            wakeOutbox()
        }
        if !Task.isCancelled { s.telling = nil }
    }

    /// The account's data, read again, and written where a write failed or an event was missed
    /// while away.
    func syncAccountData() {
        guard let s = scope else { return }
        let key = s.key
        s.accountDataSyncs += 1
        _ = Self.$bound.withValue(key) {
            Task {
                await self.syncSettings()
                // A friend whose chat was deleted, here or on another phone, is still one (wire §8
                // "Friends").
                await self.syncFriends()
                await self.syncProfile()
                await self.flushHistory()
                await self.endAccountDataSync()
            }
        }
    }

    private func endAccountDataSync() { accountDataSyncs -= 1 }

    /// What `pushSentKey` holds for a token. Read-only (never creates `.countdownTagKey`); nil if
    /// the tag secret is missing or unreadable, so `didConnect` retries once it is available.
    func pushKey(_ token: Data, sandbox: Bool) -> String? {
        let activity = resolvedActivityRegistration(ensureSecret: false)
        return pushKey(token, sandbox: sandbox, activityToken: activity.token, activityTag: activity.tag)
    }

    func pushKey(
        _ token: Data, sandbox: Bool,
        activityToken: Wire.PushRegistration.ActivityToken?,
        activityTag: Wire.PushRegistration.ActivityToken?
    ) -> String? {
        guard let own else { return nil }
        let activity: String = switch activityToken {
        case nil: "-"
        case .clear: "off"
        case .set(let hex): hex
        }
        let tag: String = switch activityTag {
        case nil: "-"
        case .clear: "off"
        case .set(let value): value
        }
        return "\(own.account.uuidString):\(own.device.uuidString):\(Hex.encode(token)):\(sandbox):\(activity):\(tag)"
    }

    /// Read positions the server has not confirmed go again.
    func resendReadPositions() async {
        guard let store else { return }
        let pending = (try? await store.read { db in
            try String.fetchAll(
                db, sql: "SELECT server_id FROM conversation WHERE read_seq > read_seq_sent AND state = 0"
            )
        }) ?? []
        for id in pending.compactMap(ID16.init(uuidString:)) { await sendReadPosition(id) }
    }

    /// Moves this device's read positions up to the account's (storage S6.12), from `GET
    /// /v1/unread`. Positions only grow, so an older summary never brings back what was read.
    /// Conversations the history log filled are counted here, once the positions are known
    /// (docs/messages-account-data.md §4.4 step 6).
    func refreshUnread() async {
        guard let s = scope, let startStore = s.store, let token = s.token else { return }
        let summary: Wire.UnreadSummary
        do { summary = try await api.call("GET", "/v1/unread", token: token) } catch {
            handleSessionError(error, token: token)
            return
        }
        guard s.live, s.token == token, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
        let positions = summary.conversations.map { ($0.id, $0.readSeq) } + (summary.reads ?? []).map { ($0.id, $0.seq) }
        // Lost, the next connect's summary brings the positions again.
        let changed = (await writeStore.attempt("messages.refreshUnread") { db -> Bool in
            var changed = false
            for (conversation, seq) in positions {
                guard seq > 0, let id = try db.conversationRowID(conversation) else { continue }
                let read = Int64(min(seq, UInt64(Int64.max)))
                try db.execute(
                    sql: "UPDATE conversation SET read_seq = max(read_seq, ?), read_seq_sent = max(read_seq_sent, ?) WHERE id = ?",
                    arguments: [read, read, id]
                )
                changed = try Self.recountIfMoved(id, in: db) || changed
            }
            for conversation in try Self.restoredToRecount(db) {
                if let id = try db.conversationRowID(conversation) { changed = try Self.recountIfMoved(id, in: db) || changed }
            }
            try db.setEngineValue("history.recount", nil)
            return changed
        }) ?? false
        if changed, s.live { await publishAll() }
    }

    /// Conversations the history log filled whose unread count waits for the account's read
    /// positions.
    nonisolated static func restoredToRecount(_ db: Database) throws -> [ID16] {
        guard let data = try db.engineValue("history.recount"), let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return ids.compactMap(ID16.init(uuidString:))
    }

    /// True when the count changed.
    private nonisolated static func recountIfMoved(_ id: Int64, in db: Database) throws -> Bool {
        let old = try db.int("SELECT unread_count FROM conversation WHERE id = ?", [id])
        try recountUnread(id, in: db)
        return try db.int("SELECT unread_count FROM conversation WHERE id = ?", [id]) != old
    }
}
