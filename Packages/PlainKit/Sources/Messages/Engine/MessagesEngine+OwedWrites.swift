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
    /// A pin whose write failed, with what that write would have settled beside it.
    struct OwedTrust: Sendable {
        var pin: ContactTrust
        /// The store still holds a change this pin ended: its rows and held commits wait.
        var wasChanged: Bool
        /// The pin moved: history records parked for the sender are tried again.
        var moved: Bool
        var notice: KeyNotice?
    }

    struct OwedTrustChoice: Sendable, Equatable {
        /// The key the choice was about.
        var key: Bytes32
        var automatic: Bool
    }

    struct UnsavedDraft: Sendable {
        var text: String
        var mentions: [MentionRange]
        /// Its place in `AccountSession.draftWrites`.
        var write: Int
        /// The draft the store held when the write failed (what changed it since came later);
        /// nil when that could not be read.
        var over: StoredDraft??
    }

    struct StoredDraft: Sendable, Equatable {
        var body: String
        var updatedAt: Int64
    }

    /// Asks for a retry of everything owed; one waits at a time.
    func retryOwedWritesLater() {
        guard let s = scope, s.owedWritesRetry == nil else { return }
        let key = s.key, sleep = config.sleep
        let waits = FixedChoices.messagesOwedWriteBackoff
        let wait = waits[min(s.owedWriteTries, waits.count - 1)]
        s.owedWriteTries += 1
        s.owedWritesRetry = LifecycleGateContext.$heldEngines.withValue([]) {
            Task { [weak self] in
                await sleep(wait)
                guard !Task.isCancelled, let self else { return }
                await self.retryOwedWrites(key)
            }
        }
    }

    /// At a connect: what an earlier run or a refused retry left owed.
    func retryOwedWritesIfAny() {
        guard let s = scope, owesWrites(s) else { return }
        retryOwedWritesLater()
    }

    private func owesWrites(_ s: AccountSession) -> Bool {
        !s.trustOwed.isEmpty || !s.trustChoicesOwed.isEmpty || !s.unsavedDrafts.isEmpty || s.stored?.profileAnnounceOwed != nil
    }

    private func retryOwedWrites(_ key: SessionKey) async {
        guard current.key == key else { return }
        // First, so a session that may not work now (a remembered Sign Out) can ask again later.
        current.owedWritesRetry = nil
        await inSession(key) {
            // Each keeps what still fails, and asks for the next try itself.
            await self.retryOwedTrust()
            await self.flushReceipts()
            await self.retryUnsavedDrafts()
            await self.resumeProfileAnnounce()
            await self.endOwedWritesPass()
        }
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
            while s.live, let owed = s.trustOwed[account] {
                let pin = s.trust[account] ?? owed.pin
                await saveTrust(pin)
                guard s.live, s.trustOwed[account] == nil else { break }
                stored = true
                guard let now = s.trust[account], now != pin else { break }
                s.trustOwed[account] = OwedTrust(pin: now, wasChanged: false, moved: false, notice: nil)
            }
        }
        for (account, choice) in s.trustChoicesOwed where s.live && s.trustChoicesOwed[account] == choice {
            // Another key since: that change noted its own choice.
            if await pin(of: account)?.pinnedKey == choice.key {
                await noteTrustChoice(account, automatic: choice.automatic)
            } else {
                s.trustChoicesOwed[account] = nil
            }
        }
        if stored, s.live { await publishAll() }
    }

    // MARK: Drafts

    /// A draft write failed: kept for the next try unless a newer draft, a send or a delete came
    /// meanwhile.
    func keepUnsavedDraft(_ text: String, mentions: [MentionRange], write: Int, conversationID: String) async {
        guard let s = scope, let store = s.store else { return }
        let over: StoredDraft??
        do { over = .some(try await store.read { db in try Self.storedDraft(in: conversationID, db) }) } catch { over = .none }
        guard s.live, s.newestDraftWrite[conversationID] == write else { return }
        s.unsavedDrafts[conversationID] = UnsavedDraft(text: text, mentions: mentions, write: write, over: over)
        retryOwedWritesLater()
    }

    /// A send or a delete took the conversation's draft: no draft written up to `write` comes back.
    func dropUnsavedDraft(conversationID: String, through write: Int) {
        guard let s = scope, let newest = s.newestDraftWrite[conversationID], newest <= write else { return }
        s.newestDraftWrite[conversationID] = nil
        s.unsavedDrafts[conversationID] = nil
    }

    private func retryUnsavedDrafts() async {
        guard let s = scope, let store = s.store else { return }
        var stored = false
        for (conversation, draft) in s.unsavedDrafts {
            guard s.live else { return }
            // Replaced since this pass began.
            guard s.unsavedDrafts[conversation]?.write == draft.write else { continue }
            let now = nowMs, newest = s.newestDraftWrite
            let done = await store.attempt("messages.draftAgain") { db -> Bool in
                // A newer one given since this was asked for, which may be stored already.
                guard newest[conversation] == draft.write else { return false }
                guard try db.int("SELECT 1 FROM conversation WHERE server_id = ? AND state != ?", [conversation, StoredConversationState.deleted.rawValue]) != nil
                else { return false }
                let held = try Self.storedDraft(in: conversation, db)
                var text = draft.text
                if let over = draft.over, held != over {
                    // Gone: sent or deleted since. Longer: a notification's reply was kept after
                    // it (`appendDraft`), and joins this one the same way.
                    guard let held else { return false }
                    let before = over?.body ?? ""
                    let lead = before.isEmpty ? "" : before + "\n"
                    guard held.body.hasPrefix(lead) else { return false }
                    let added = String(held.body.dropFirst(lead.count))
                    text = text.isEmpty ? added : text + "\n" + added
                }
                try Self.writeDraft(text, mentions: draft.mentions, conversationID: conversation, nowMs: now, in: db)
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

    private nonisolated static func storedDraft(in conversationID: String, _ db: Database) throws -> StoredDraft? {
        try Row.fetchOne(
            db, sql: "SELECT d.body, d.updated_at FROM draft d JOIN conversation c ON c.id = d.conversation_id WHERE c.server_id = ?",
            arguments: [conversationID]
        ).map { StoredDraft(body: $0["body"], updatedAt: $0["updated_at"]) }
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

/// The newest draft write of each conversation, readable inside a write: a retry that lands after
/// a newer draft leaves it alone.
final class NewestDraftWrites: Sendable {
    private let writes = Mutex<[String: Int]>([:])

    subscript(conversation: String) -> Int? {
        get { writes.withLock { $0[conversation] } }
        set { writes.withLock { $0[conversation] = newValue } }
    }
}
