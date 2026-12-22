import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite
import Synchronization

// Writes the disk refused (full, an I/O error, a lock held too long) and that may not be lost:
// pins and trust choices, drafts, receipts and the announcement of a new name or photo. Each is
// kept in memory by the write that failed; one retry for all of them tries again, waiting longer
// each time (`FixedChoices.messagesOwedWriteBackoff`). A write that lands costs nothing here.
extension MessagesEngine {
    /// A pin the store does not have yet, with what its write settles beside it.
    struct OwedTrust: Sendable {
        var pin: ContactTrust
        /// The store still holds a change this pin ended: its rows and held commits wait.
        var wasChanged: Bool
        /// The pin moved: history records parked for the sender are tried again.
        var moved: Bool
        var notice: KeyNotice?
        /// Its write (`AccountSession.trustWrites`); under way until `failed`.
        var write: Int
        var failed = false
    }

    /// A choice as it was made: a change that comes before it is stored does not undo it.
    struct OwedTrustChoice: Sendable, Equatable {
        var key: Bytes32
        var verified: Bool
        var automatic: Bool
        /// Its place in `AccountSession.trustWrites`.
        var write: Int

        func op(_ account: ID16) -> SettingsOp {
            let key = Base64URL.encode(key.raw)
            return automatic && !verified ? .trustAuto(account.uuidString, key: key) : .trust(account.uuidString, key: key, verified: verified)
        }
    }

    struct UnsavedDraft: Sendable {
        var text: String
        var mentions: [MentionRange]
        /// Its place in `AccountSession.draftWrites`.
        var write: Int
    }

    /// Asks for a retry of everything owed; one waits at a time.
    func retryOwedWritesLater() {
        guard let s = scope, s.owedWritesRetry == nil else { return }
        let key = s.key, sleep = config.sleep
        let waits = FixedChoices.messagesOwedWriteBackoff
        let wait = waits[min(s.owedWriteTries, waits.count - 1)]
        s.owedWriteTries += 1
        s.owedWritesRetry = LifecycleGateContext.$heldEngines.withValue([]) {
            // Asked for by a Sign Out's own flush, it does not work under that one's pass.
            Self.$signOutRetry.withValue(false) {
                Self.$signOutRetryFlushID.withValue(nil) {
                    Task { [weak self] in
                        await sleep(wait)
                        guard !Task.isCancelled, let self else { return }
                        await self.retryOwedWrites(key)
                    }
                }
            }
        }
    }

    /// At a connect: what an earlier run or a refused retry left owed.
    func retryOwedWritesIfAny() {
        guard let s = scope, owesWrites(s) else { return }
        retryOwedWritesLater()
    }

    private func owesWrites(_ s: AccountSession) -> Bool {
        s.trustOwed.values.contains(where: \.failed) || !s.trustChoicesOwed.isEmpty || !s.unsavedDrafts.isEmpty || s.stored?.profileAnnounceOwed != nil
            || !s.pendingDelivered.isEmpty || !s.pendingRead.isEmpty
    }

    private func retryOwedWrites(_ key: SessionKey) async {
        guard current.key == key else { return }
        // First, so a session that may not work now (a remembered Sign Out) can ask again later.
        current.owedWritesRetry = nil
        await inSession(key) {
            // Each keeps what still fails, and asks for the next try itself.
            await self.retryOwedTrust()
            await self.retryReceipts()
            await self.retryUnsavedDrafts()
            await self.resumeProfileAnnounce()
            await self.endOwedWritesPass()
        }
    }

    /// No queue batch publishes the list after this flush: the unread counts it moved show now.
    private func retryReceipts() async {
        let read = !pendingRead.isEmpty
        await flushReceipts()
        if read, pendingRead.isEmpty { await publishAll() }
    }

    private func endOwedWritesPass() {
        guard let s = scope, s.owedWritesRetry == nil else { return }
        // Something still waits for work under way (an announcement): looked at once more.
        if owesWrites(s) { retryOwedWritesLater() } else { s.owedWriteTries = 0 }
    }

    // MARK: Trust

    private func retryOwedTrust() async {
        guard let s = scope else { return }
        var stored = false
        for account in Array(s.trustOwed.keys) {
            // The pin as it is now. One that moves while this write runs has a write of its own,
            // which may land first: then the newest goes once more.
            while s.live, let owed = s.trustOwed[account], owed.failed {
                let pin = s.trust[account] ?? owed.pin
                await saveTrust(pin)
                guard s.live, s.trustOwed[account] == nil else { break }
                stored = true
                guard let now = s.trust[account], now != pin else { break }
                s.trustWrites += 1
                s.trustOwed[account] = OwedTrust(pin: now, wasChanged: false, moved: false, notice: nil, write: s.trustWrites, failed: true)
            }
        }
        for (account, choice) in s.trustChoicesOwed where s.live { await writeTrustChoice(choice, of: account) }
        if stored, s.live { await publishAll() }
    }

    // MARK: Drafts

    /// A send, a delete or a notification reply took the conversation's draft: none written up to
    /// `write` comes back.
    func dropUnsavedDraft(conversationID: String, through write: Int) {
        guard let s = scope, let newest = s.newestDraftWrite[conversationID], newest <= write else { return }
        s.newestDraftWrite[conversationID] = nil
        s.unsavedDrafts[conversationID] = nil
    }

    /// A write that takes a conversation's draft starts (`by` 1) or ends (-1): a retry of the draft
    /// landing just after it would bring the draft back.
    func holdDraftRetry(_ conversationID: String, by change: Int) {
        guard let s = scope else { return }
        let count = (s.draftsTaken[conversationID] ?? 0) + change
        s.draftsTaken[conversationID] = count > 0 ? count : nil
    }

    private func retryUnsavedDrafts() async {
        guard let s = scope, let store = s.store else { return }
        var stored = false
        for (conversation, draft) in s.unsavedDrafts {
            guard s.live else { return }
            // Replaced since this pass began, or something is taking it now: if that fails, the
            // next pass writes it.
            guard s.unsavedDrafts[conversation]?.write == draft.write, s.draftsTaken[conversation] == nil else { continue }
            let now = nowMs, newest = s.newestDraftWrite
            let done = await store.attempt("messages.draftAgain") { db -> Bool in
                // A newer one given since this was asked for, which may be stored already.
                guard newest[conversation] == draft.write,
                      try db.int("SELECT 1 FROM conversation WHERE server_id = ? AND state != ?", [conversation, StoredConversationState.deleted.rawValue]) != nil
                else { return false }
                try Self.writeDraft(draft.text, mentions: draft.mentions, conversationID: conversation, nowMs: now, in: db)
                return true
            }
            guard s.live else { return }
            guard let done else {
                retryOwedWritesLater()
                continue
            }
            if done { stored = true }
            if s.unsavedDrafts[conversation]?.write == draft.write { s.unsavedDrafts[conversation] = nil }
        }
        if stored { await publishAll() }
    }

    /// Makes `text` the conversation's draft; none for no text.
    nonisolated static func writeDraft(_ text: String, mentions: [MentionRange], conversationID: String, nowMs: UInt64, in db: Database) throws {
        guard let id = try db.int("SELECT id FROM conversation WHERE server_id = ?", [conversationID]) else { return }
        if text.isEmpty {
            try db.execute(sql: "DELETE FROM draft WHERE conversation_id = ?", arguments: [id])
        } else {
            try db.execute(
                sql: """
                    INSERT INTO draft (conversation_id, body, updated_at, mentions) VALUES (?, ?, ?, ?)
                    ON CONFLICT(conversation_id) DO UPDATE SET body = excluded.body, updated_at = max(excluded.updated_at, draft.updated_at + 1), mentions = excluded.mentions
                    """,
                arguments: [id, text, Int64(nowMs), StoredMentions.bind(mentions, to: text)]
            )
        }
    }
}

/// The newest write of each kind of thing, readable inside a write: a retry that lands after a
/// newer one leaves it alone.
final class NewestWrites<Key: Hashable & Sendable>: Sendable {
    private let writes = Mutex<[Key: Int]>([:])

    subscript(key: Key) -> Int? {
        get { writes.withLock { $0[key] } }
        set { writes.withLock { $0[key] = newValue } }
    }
}
