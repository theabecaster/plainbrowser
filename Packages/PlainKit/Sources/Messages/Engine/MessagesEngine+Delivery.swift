import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// What a new connection repairs (docs/messages-api.md §6, §7; storage S6.11, S6.12): messages that
// gave up for want of an answer, the push token, the read positions this device could not send,
// and the account's read state from the unread summary.
extension MessagesEngine {
    /// The stream is up: everything that waited for the network goes now. `reconnect`: not the
    /// run's first connect, whose account data `resume` already started.
    func didConnect(reconnect: Bool = true) async {
        if reconnect { syncAccountData() }
        // A code another device showed before the stream was up (a first connect too) or while it
        // was down: its `join` event is gone (never stored, api §6).
        Task { await self.refreshLiveJoins() }
        // A block list sync that could not finish (offline, a failed read or write) goes again,
        // off the connect's path.
        if blocksSyncOwed, let token { Task { await self.syncBlocks(token: token) } }
        // The last batch's acknowledgement, if its answer was lost: no new row would repeat it.
        await ackCommitted()
        await requeueUnanswered()
        // A notice owed to Plain Team for a deleted chat, whatever its age.
        await flushTeamForget()
        // Copies owed to people left out of a message whose key was taken since: off the
        // connect's path, which waits for none of it.
        connectWorks += 1
        Task {
            await self.resendOwedExclusions()
            self.connectWorks -= 1
        }
        if let pushToken, pushSentKey != pushKey(pushToken.token, sandbox: pushToken.sandbox) {
            await registerPushToken(pushToken.token, sandbox: pushToken.sandbox)
        }
        await resendReadPositions()
        await refreshUnread()
        // Reports that waited for the network go now (review package 4).
        await flushReports()
        // Notification replies that waited for their conversation become its draft (review N3).
        await adoptWaitingReplies()
        // Writes the disk refused, a new name's announcement from an earlier run among them.
        retryOwedWritesIfAny()
        // Profile photos owed or about to expire go again; friends' photos still to fetch come.
        await checkProfilePhotos()
        // Card pictures a passing failure left waiting go once more (the network or Plain is back).
        await retryWaitingCardImages()
        // Comment mentions waiting for a lost answer, and Deletes waiting for a definite one:
        // off the connect's path.
        Task { await self.commentMentionsUpkeep() }
    }

    /// The account's data, read again and written where a write failed: the settings record (a
    /// change made offline, a write that failed, a `settings` event missed while away), the
    /// friends list, the profile (a rename on another phone, N9), and the history log's uploads.
    func syncAccountData() {
        guard let s = scope else { return }
        let key = s.key
        s.accountDataSyncs += 1
        _ = Self.$bound.withValue(key) {
            Task {
                await self.syncSettings()
                // The account's friends (api §8 "Friends"): a friend whose chat was deleted, here
                // or on another phone, is still one.
                await self.syncFriends()
                await self.syncProfile()
                await self.flushHistory()
                await self.endAccountDataSync()
            }
        }
    }

    private func endAccountDataSync() { accountDataSyncs -= 1 }

    /// What `pushSentKey` holds for a token: the account, device, token, environment, activity
    /// token, and account tag. Read-only (never creates `.countdownTagKey`); fails closed if the
    /// tag secret is missing or unreadable so `didConnect` retries once it is available.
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

    /// Read positions the server has not confirmed (a read while offline, a failed send) go again.
    func resendReadPositions() async {
        guard let store else { return }
        let pending = (try? await store.read { db in
            try String.fetchAll(
                db, sql: "SELECT server_id FROM conversation WHERE read_seq > read_seq_sent AND state = 0"
            )
        }) ?? []
        for id in pending.compactMap(ID16.init(uuidString:)) { await sendReadPosition(id) }
    }

    /// Reads `GET /v1/unread` and moves this device's read positions up to the account's
    /// (storage S6.12): the listed conversations' `read_seq`, and the account's read position in
    /// every conversation (`reads`), so what another device read while this one was away is read
    /// here too. Positions only grow, so an older summary never brings back what was read.
    /// Conversations the history log filled (`history.recount`) are counted here, once the
    /// positions are known (docs/messages-account-data.md §4.4 step 6).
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

    /// Recounts a conversation's unread messages; true when the count changed.
    private nonisolated static func recountIfMoved(_ id: Int64, in db: Database) throws -> Bool {
        let old = try db.int("SELECT unread_count FROM conversation WHERE id = ?", [id])
        try recountUnread(id, in: db)
        return try db.int("SELECT unread_count FROM conversation WHERE id = ?", [id]) != old
    }
}
