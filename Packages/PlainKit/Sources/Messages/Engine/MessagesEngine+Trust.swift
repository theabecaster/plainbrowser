import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// Pins, device lists, prekeys and membership chains: MessagesCore's pure values, cached here and
// persisted in the store (docs/messages-protocol.md §5, §7, §10; storage "Protocol state").
extension MessagesEngine {
    // MARK: Trust

    /// The row a key change leaves when no one has to accept it: `quiet` for an unverified
    /// friend's new key taken by itself ("Leo's key changed." with Check Code), else the settled
    /// line ("You accepted Leo's new key.") of a choice made on another of the account's devices.
    struct KeyNotice: Sendable, Equatable {
        var quiet: Bool
        var devicesOnly: Bool
    }

    /// Writes a contact's pin: the whole pin as one record (read back as it is), and beside it the
    /// accepted chain, its devices and the key state that the snapshot and the lists read.
    /// `notice`: the row of a change settled without waiting (`KeyNotice`).
    ///
    /// A failed write is logged (`WriteFailures`) and owed (`trustOwed`): the pin counts in memory
    /// at once, and is written again until it is stored (`retryOwedWrites`). Dropping it there
    /// would also drop a hold the store does not have yet.
    func saveTrust(_ t: ContactTrust, notice: KeyNotice? = nil) async {
        guard let s = scope else { return }
        // What an earlier failed write of this account left to settle goes with this one.
        // (One still under way writes its own notice; the rest may be settled twice.)
        let owed = s.trustOwed[t.accountID]
        let notice = notice ?? (owed?.failed == true ? owed?.notice : nil)
        let wasChanged = s.trust[t.accountID]?.state == .changed || owed?.wasChanged == true
        // History records parked for this sender (a device not learned yet, a key change not
        // accepted yet) are tried again once its pin moves (review N7).
        let moved = s.trust[t.accountID] != t || owed?.moved == true
        s.trust[t.accountID] = t
        if t.accountID == s.own?.account,
           let cached = s.cachedAccountKey, cached.key.publicKey != t.head.list.accountKey {
            s.cachedAccountKey = nil
            s.dataKeys = nil
        }
        guard let store = s.store else { return }
        let now = nowMs
        let account = t.accountID
        // Owed until the write is known to have landed, so a session that ends meanwhile hands it on.
        s.trustWrites += 1
        let write = s.trustWrites
        s.trustOwed[account] = OwedTrust(pin: t, wasChanged: wasChanged, moved: moved, notice: notice, write: write)
        // A change that starts or ends here is a line in every conversation shared with the
        // account ("Ana's identity changed." / "You accepted Ana's new key.").
        let isChanged = t.state == .changed
        let devicesOnly = t.candidate?.prompt == .devicesChanged
        let head = t.head
        let chain = t.chain
        let keyState: Int64 = switch t.state { case .tofu: 0; case .verified: 1; case .changed: 2 }
        let candidate = t.candidate.map { SignedBlob.encode($0.head.dl, $0.head.sig) }
        let deleted = t.deleted
        let devices = t.knownDevices
        let removed = t.removed
        let record = t.record()
        let live = Set(head.list.devices.map(\.deviceID))
        let saved = await store.attempt("messages.saveTrust") { db -> (noted: [String], retry: Bool) in
            let contact = try db.contactID(account, nowMs: now)
            try db.execute(
                sql: """
                    UPDATE contact SET account_key = ?, key_state = ?, device_list_version = ?, device_list = ?, candidate_list = ?,
                      trust_record = ?, state = CASE WHEN ? THEN 3 ELSE state END, updated_at = ?,
                      verified_at = CASE WHEN ? = 1 THEN verified_at END, verified_method = CASE WHEN ? = 1 THEN verified_method END
                    WHERE id = ?
                    """,
                arguments: [
                    t.pinnedKey.raw, keyState, Int64(head.list.version), SignedBlob.encode(head.dl, head.sig), candidate, record, deleted,
                    Int64(now), keyState, keyState, contact,
                ]
            )
            try db.execute(sql: "DELETE FROM contact_list WHERE contact_id = ?", arguments: [contact])
            for list in chain {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO contact_list (contact_id, list_hash, version, list, current_chain) VALUES (?, ?, ?, ?, 1)",
                    arguments: [contact, list.listHash.raw, Int64(list.list.version), SignedBlob.encode(list.dl, list.sig)]
                )
            }
            for (device, key) in devices {
                var removedAt: Int64?, learnedAt: Int64?
                switch removed[device] {
                case .atQueue(let q): removedAt = Int64(q)
                case .pending(let at): learnedAt = Int64(at)
                case nil: break
                }
                try db.execute(
                    sql: """
                        INSERT INTO contact_device (contact_id, device_id, signing_key, added_in, removed, removed_at_q, removal_learned_at)
                        VALUES (?, ?, ?, 0, ?, ?, ?)
                        ON CONFLICT(contact_id, device_id) DO UPDATE SET signing_key = excluded.signing_key, removed = excluded.removed,
                          removed_at_q = excluded.removed_at_q, removal_learned_at = excluded.removal_learned_at
                        """,
                    arguments: [contact, device.uuidString, key.raw, live.contains(device) ? 0 : 2, removedAt, learnedAt]
                )
            }
            var retry = false
            if moved {
                try db.execute(sql: "UPDATE history_wait SET ready = 1 WHERE sender_account = ? AND ready = 0", arguments: [account.uuidString])
                retry = db.changesCount > 0
            }
            if isChanged {
                return (try Self.noteKeyChange(contact: contact, devicesOnly: devicesOnly, nowMs: now, in: db), retry)
            } else if wasChanged, !isChanged {
                // Commits that waited on this change wait no longer than any other from now on
                // (review N12): their age counts from the Accept, not from their arrival.
                // Every held change of a conversation that waited on it, whoever made it (one
                // waits behind another), counts from now.
                try db.execute(
                    sql: """
                        UPDATE held_commit SET received_at = ? WHERE actor_account = ? OR conversation_server_id IN (
                          SELECT c.server_id FROM conversation c JOIN member m ON m.conversation_id = c.id WHERE m.contact_id = ?)
                        """,
                    arguments: [Int64(now), account.uuidString, contact]
                )
                return (try Self.settleKeyChange(contact: contact, quiet: notice?.quiet ?? false, nowMs: now, in: db), retry)
            } else if let notice {
                return (try Self.noteSettledKeyChange(contact: contact, notice: notice, nowMs: now, in: db), retry)
            }
            return ([], retry)
        }
        guard s.live else { return }
        guard let saved else {
            // With the part of a newer write of this account; its own number, so that one landing
            // does not end this debt.
            let other = s.trustOwed[account]
            s.trustWrites += 1
            s.trustOwed[account] = OwedTrust(
                pin: s.trust[account] ?? t, wasChanged: wasChanged || other?.wasChanged == true, moved: moved || other?.moved == true,
                notice: notice ?? other?.notice, write: s.trustWrites, failed: true
            )
            retryOwedWritesLater()
            return
        }
        if s.trustOwed[account]?.write == write { s.trustOwed[account] = nil }
        for conversation in saved.noted { emit(.messagesChanged(conversationID: conversation)) }
        if saved.retry { Task { await self.readHistory() } }
    }

    /// "Ana's identity changed.": one row in each conversation shared with the account, where
    /// this device stands in it now (after the last message it has, before its own that wait).
    /// Idempotent: a conversation that already has a waiting row keeps it, its words following
    /// the candidate (a device change that became a new key says so). Returns the conversations
    /// whose rows were added or changed.
    nonisolated static func noteKeyChange(contact: Int64, devicesOnly: Bool, nowMs: UInt64, in db: Database) throws -> [String] {
        let reworded = try String.fetchAll(
            db,
            sql: """
                SELECT DISTINCT c.server_id FROM key_notice k JOIN conversation c ON c.id = k.conversation_id
                WHERE k.contact_id = ? AND k.accepted_at IS NULL AND k.devices != ?
                """,
            arguments: [contact, devicesOnly]
        )
        if !reworded.isEmpty {
            try db.execute(
                sql: "UPDATE key_notice SET devices = ? WHERE contact_id = ? AND accepted_at IS NULL", arguments: [devicesOnly, contact]
            )
        }
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT c.id, c.server_id, max(c.ingest_seq, c.last_seq) AS ingest_seq FROM conversation c
                WHERE c.state = ? AND (c.peer_contact_id = ?
                  OR EXISTS (SELECT 1 FROM member m WHERE m.conversation_id = c.id AND m.contact_id = ? AND m.left_version IS NULL))
                  AND NOT EXISTS (SELECT 1 FROM key_notice k WHERE k.conversation_id = c.id AND k.contact_id = ? AND k.accepted_at IS NULL)
                """,
            arguments: [StoredConversationState.active.rawValue, contact, contact, contact]
        )
        for r in rows {
            try db.execute(
                sql: "INSERT INTO key_notice (conversation_id, contact_id, sort_key, at, devices) VALUES (?, ?, ?, ?, ?)",
                arguments: [r["id"] as Int64, contact, r["ingest_seq"] as Int64, Int64(nowMs), devicesOnly]
            )
        }
        return reworded + rows.map { $0["server_id"] }
    }

    /// Every contact still `changed` has its waiting row in each active conversation shared with
    /// it: one that became active since (a request accepted, a chat opened again), or one stored
    /// before rows existed. `publishAll` calls it with the accounts it found missing a row.
    func reconcileKeyNotices(_ accounts: Set<String>) async {
        guard let store, !accounts.isEmpty else { return }
        var changed: [(account: ID16, devicesOnly: Bool)] = []
        for account in accounts {
            guard let id = ID16(uuidString: account), let t = await pin(of: id), t.state == .changed else { continue }
            changed.append((id, t.candidate?.prompt == .devicesChanged))
        }
        guard !changed.isEmpty else { return }
        let now = nowMs
        let found = changed
        // Lost, the next publish finds the rows still missing and asks again.
        let noted = (await store.attempt("messages.reconcileKeyNotices") { db -> [String] in
            var out: [String] = []
            for c in found {
                guard let contact = try db.int("SELECT id FROM contact WHERE account_id = ?", [c.account.uuidString]) else { continue }
                out += try Self.noteKeyChange(contact: contact, devicesOnly: c.devicesOnly, nowMs: now, in: db)
            }
            return out
        }) ?? []
        for conversation in Set(noted) { emit(.messagesChanged(conversationID: conversation)) }
    }

    /// A conversation cleared through `through` (Delete, here or on another device): settled
    /// rows go with its messages; one still waiting stays, moved to where the history now
    /// starts, so Accept is still there when the conversation comes back.
    nonisolated static func clearKeyNotices(_ conversation: Int64, through: Int64, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM key_notice WHERE conversation_id = ? AND accepted_at IS NOT NULL AND sort_key <= ?", arguments: [conversation, through]
        )
        try db.execute(
            sql: "UPDATE key_notice SET sort_key = ? WHERE conversation_id = ? AND accepted_at IS NULL AND sort_key < ?",
            arguments: [through, conversation, through]
        )
    }

    /// A change that settled without waiting: one row in each active conversation shared with the
    /// account, already settled, where this device stands in it now. Returns the conversations.
    nonisolated static func noteSettledKeyChange(contact: Int64, notice: KeyNotice, nowMs: UInt64, in db: Database) throws -> [String] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT c.id, c.server_id, c.ingest_seq FROM conversation c
                WHERE c.state = ? AND (c.peer_contact_id = ?
                  OR EXISTS (SELECT 1 FROM member m WHERE m.conversation_id = c.id AND m.contact_id = ? AND m.left_version IS NULL))
                """,
            arguments: [StoredConversationState.active.rawValue, contact, contact]
        )
        for r in rows {
            try db.execute(
                sql: "INSERT INTO key_notice (conversation_id, contact_id, sort_key, at, devices, accepted_at, quiet) VALUES (?, ?, ?, ?, ?, ?, ?)",
                arguments: [r["id"] as Int64, contact, r["ingest_seq"] as Int64, Int64(nowMs), notice.devicesOnly, Int64(nowMs), notice.quiet]
            )
        }
        return rows.map { $0["server_id"] }
    }

    /// The change was accepted (here, or on another of the account's devices through the trust
    /// choice): every row still waiting on it says so, as the quiet notice when it was taken by
    /// itself. Returns their conversations.
    nonisolated static func settleKeyChange(contact: Int64, quiet: Bool = false, nowMs: UInt64, in db: Database) throws -> [String] {
        let conversations = try String.fetchAll(
            db,
            sql: """
                SELECT DISTINCT c.server_id FROM key_notice k JOIN conversation c ON c.id = k.conversation_id
                WHERE k.contact_id = ? AND k.accepted_at IS NULL
                """,
            arguments: [contact]
        )
        try db.execute(
            sql: "UPDATE key_notice SET accepted_at = ?, quiet = ? WHERE contact_id = ? AND accepted_at IS NULL", arguments: [Int64(nowMs), quiet, contact]
        )
        return conversations
    }

    /// The pin of an account: from the cache, else read back from its stored record exactly as it
    /// was saved. Nothing is replayed through the list rules, so an accepted key change stays
    /// accepted across a relaunch (review B4). A pin saved before the record existed is rebuilt
    /// from its stored chain, taken as accepted.
    func pin(of account: ID16) async -> ContactTrust? {
        if let t = trust[account] { return t }
        // A pin the store does not have yet comes before the store's (`saveTrust`).
        if let owed = scope?.trustOwed[account] {
            trust[account] = owed.pin
            return owed.pin
        }
        guard let store else { return nil }
        struct Loaded: Sendable {
            var record: Data?
            var lists: [Data]
            var keyState: Int64
            var deleted: Bool
            var candidate: Data?
            var removed: Set<String>
        }
        let loaded = try? await store.read { db -> Loaded? in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT id, key_state, state, candidate_list, trust_record FROM contact WHERE account_id = ?", arguments: [account.uuidString]
            )
            else { return nil }
            let id: Int64 = row["id"]
            let lists = try Data.fetchAll(db, sql: "SELECT list FROM contact_list WHERE contact_id = ? AND current_chain = 1 ORDER BY version", arguments: [id])
            let removed = try String.fetchSet(db, sql: "SELECT device_id FROM contact_device WHERE contact_id = ? AND removed != 0", arguments: [id])
            return Loaded(record: row["trust_record"], lists: lists, keyState: row["key_state"], deleted: (row["state"] as Int64) == 3,
                          candidate: row["candidate_list"], removed: removed)
        }
        guard let loaded = loaded ?? nil else { return nil }
        if let record = loaded.record, let t = try? ContactTrust(record: record), t.accountID == account {
            trust[account] = t
            return t
        }
        let chain = loaded.lists.compactMap { blob -> SignedDeviceList? in
            guard let (dl, sig) = SignedBlob.decode(blob) else { return nil }
            return try? SignedDeviceList(dl: dl, sig: sig)
        }
        let state: KeyState = switch loaded.keyState { case 1: .verified; case 2: .changed; default: .tofu }
        guard chain.first?.list.accountID == account,
              var t = try? ContactTrust(storedChain: chain, state: state == .changed ? .tofu : state, removed: Set(loaded.removed.compactMap(ID16.init(uuidString:))))
        else { return nil }
        if state == .changed {
            // An identity change the user has not accepted stays a change across a relaunch:
            // the candidate is offered again, and without it the pin is held until a list is.
            if let blob = loaded.candidate, let (dl, sig) = SignedBlob.decode(blob), let list = try? SignedDeviceList(dl: dl, sig: sig) {
                _ = t.offer([list], source: .outOfBand(nowMs: 0))
            }
            if t.state != .changed { t.holdAsChanged() }
        }
        if loaded.deleted { t.markDeleted() }
        trust[account] = t
        return t
    }

    /// Fetches an account's current list and prekeys, and runs the list through the pin's rules
    /// (first contact pins it `tofu`; a later list must extend the accepted one, protocol §5).
    /// Returns the server's answer; the pin and the offered prekeys are updated.
    @discardableResult
    func refreshDevices(_ account: ID16, source: ListSource? = nil) async throws(APIError) -> Wire.DevicesResponse {
        let answer: Wire.DevicesResponse = try await authed { token throws(APIError) in
            try await self.api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
        }
        await applyDevicesResponse(answer, of: account, source: source)
        return answer
    }

    /// Applies one fetched `/v1/accounts/{id}/devices` response sequentially to trust and prekey caches.
    func applyDevicesResponse(_ answer: Wire.DevicesResponse, of account: ID16, source: ListSource? = nil) async {
        await noteHandle(answer.handle, of: account)
        if answer.deleted {
            var pinned = await pin(of: account)
            // A deleted account's last list stays readable (protocol §10): a conversation that
            // still holds its commits can verify them.
            if pinned == nil, let list = try? answer.list?.parsed(), list.list.accountID == account {
                pinned = try? ContactTrust(firstContact: list)
            }
            if var t = pinned {
                t.markDeleted()
                await saveTrust(t)
            }
            return
        }
        guard let list = try? answer.list?.parsed(), list.list.accountID == account else { return }
        await offerList(list, of: account, source: source ?? .outOfBand(nowMs: nowMs))
        noteOffered(account, answer.devices ?? [])
    }

    /// Fetches `/v1/accounts/{id}/devices` for each unique account in `accounts` concurrently
    /// (bounded to `FixedChoices.messagesDeviceFetchConcurrency`), returning answers in deterministic caller order
    /// so the caller applies `offerList` sequentially without non-deterministic trust interleaving.
    func fetchDevicesBatch(_ accounts: [ID16]) async -> [(account: ID16, result: Result<Wire.DevicesResponse, APIError>)] {
        var seen = Set<ID16>()
        let ordered = accounts.filter { seen.insert($0).inserted }
        guard !ordered.isEmpty else { return [] }
        guard let s = scope, let token = s.token else {
            return ordered.map { ($0, .failure(.noLocalToken)) }
        }
        if ordered.count == 1 {
            let account = ordered[0]
            do {
                let answer: Wire.DevicesResponse = try await authed { tok throws(APIError) in
                    try await self.api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: tok)
                }
                return [(account, .success(answer))]
            } catch {
                return [(account, .failure(error))]
            }
        }
        let api = self.api
        let limit = FixedChoices.messagesDeviceFetchConcurrency
        let fetched = await withTaskGroup(of: (Int, Result<Wire.DevicesResponse, APIError>).self) { group in
            var next = 0
            var results = Array<Result<Wire.DevicesResponse, APIError>?>(repeating: nil, count: ordered.count)
            let initial = min(limit, ordered.count)
            while next < initial {
                let idx = next
                let account = ordered[idx]
                next += 1
                group.addTask {
                    do {
                        let answer: Wire.DevicesResponse = try await api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
                        return (idx, .success(answer))
                    } catch let error as APIError {
                        return (idx, .failure(error))
                    } catch {
                        return (idx, .failure(.transport))
                    }
                }
            }
            while let (idx, res) = await group.next() {
                results[idx] = res
                if next < ordered.count {
                    let launchIdx = next
                    let account = ordered[launchIdx]
                    next += 1
                    group.addTask {
                        do {
                            let answer: Wire.DevicesResponse = try await api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
                            return (launchIdx, .success(answer))
                        } catch let error as APIError {
                            return (launchIdx, .failure(error))
                        } catch {
                            return (launchIdx, .failure(.transport))
                        }
                    }
                }
            }
            return results
        }
        let stillSameSession = s.live && s.token == token
        var out: [(account: ID16, result: Result<Wire.DevicesResponse, APIError>)] = []
        out.reserveCapacity(ordered.count)
        for (idx, account) in ordered.enumerated() {
            let raw = fetched[idx] ?? .failure(.transport)
            if case .failure(let error) = raw {
                if stillSameSession {
                    handleSessionError(error, token: token)
                    out.append((account, .failure(error)))
                } else {
                    out.append((account, .failure(.transport)))
                }
            } else {
                out.append((account, raw))
            }
        }
        return out
    }

    func noteOffered(_ account: ID16, _ devices: [Wire.DeviceEntry]) {
        var map = offered[account]?.devices ?? [:]
        for d in devices {
            map[d.deviceID] = AudiencePlanner.Offered(dormant: d.dormant, prekeys: d.prekeys.compactMap { try? $0.parsed() })
        }
        offered[account] = (nowMs, map)
    }

    /// One list offered to an account's pin, fetching what the pin says is missing. Any change to
    /// the pin is saved, also when the outcome is `unchanged`: a `device_list` row for a list first
    /// learned out of band settles its removals at the row's place in the queue.
    @discardableResult
    func offerList(_ list: SignedDeviceList, of account: ID16, source: ListSource) async -> ListOutcome {
        guard var t = await pin(of: account) else {
            guard let first = try? ContactTrust(firstContact: list) else { return .refused(.badSignature) }
            // A new phone or a reinstall: the account may have verified or accepted another key
            // for them (review N13). Where someone verified another key, the pin is decided
            // before it is saved: this key is never usable, not even for a moment.
            let entry = account == own?.account ? nil : await accountTrust(account)
            if let entry, entry.verified, entry.key != Base64URL.encode(first.pinnedKey.raw), let key = Base64URL.decode(entry.key).flatMap(Bytes32.init) {
                if trust[account] == nil {
                    let held = await heldForVerified(account, pin: first, key: key)
                    trustReconciled.insert(Self.reconcilePair(account, key: entry.key, pinned: first.pinnedKey, verified: true))
                    await saveTrust(held)
                    await publishAll()
                }
                return .changed(trust[account]?.candidate?.prompt ?? .identityChanged)
            }
            guard trust[account] == nil else { return .unchanged }
            await saveTrust(first)
            if let entry, entry.key != Base64URL.encode(first.pinnedKey.raw) {
                await reconcileTrust(account, key: entry.key, verified: entry.verified, auto: entry.auto)
            }
            return .accepted(added: first.head.list.devices.map(\.deviceID), removed: [])
        }
        let before = t
        var outcome = t.offer([list], source: source)
        if case .refused(.missingVersions(let after)) = outcome, let history = await listHistory(account, after: after) {
            outcome = t.offer(history, source: source)
        }
        if case .refused(.fork) = outcome, let full = await listHistory(account, after: 0) {
            outcome = t.offerServerChain(full, source: source)
        }
        if case .refused(let refusal) = outcome {
            Self.log.error("device list refused: \(String(describing: refusal), privacy: .public)")
        }
        // "Hold only verified friends": a new key or device list of a friend nobody on the
        // account verified is taken at once, with a quiet notice; a verified friend's waits.
        if case .changed = outcome, before.state != .changed, account != own?.account, let candidate = t.candidate,
           let take = await keyPolicy(account, before: before, candidate: candidate) {
            let old = Set(before.head.list.devices.map(\.deviceID))
            t.accept(verified: take.verified)
            let new = Set(t.head.list.devices.map(\.deviceID))
            await saveTrust(t, notice: take.notice)
            followAccept(account, automatic: take.notice.quiet)
            return .accepted(added: new.subtracting(old).sorted(), removed: old.subtracting(new).sorted())
        }
        if t != before { await saveTrust(t) }
        switch outcome {
        case .changed: await publishAll()
        case .accepted:
            // An account left out of sends while the server showed an older list published again.
            if t.state != .changed { await resendExcluded(to: account) }
        default: break
        }
        return outcome
    }

    private func listHistory(_ account: ID16, after: UInt64) async -> [SignedDeviceList]? {
        try? await fetchListHistory(account, after: after)
    }

    /// Every list of an account above `after`, page by page (api §4). Throws what the server
    /// answered, so a caller can tell no answer (wait) from a refusal (final).
    func fetchListHistory(_ account: ID16, after: UInt64) async throws(APIError) -> [SignedDeviceList] {
        var out = [SignedDeviceList]()
        var cursor = after
        // Pages of 100 (api §4); a chain longer than 50 pages is not a real account's.
        for _ in 0..<50 {
            let path = "/v1/accounts/\(account.uuidString)/devices/history?after=\(cursor)&limit=100"
            let page: Wire.ListHistoryResponse = try await authed { token throws(APIError) in try await self.api.call("GET", path, token: token) }
            let lists = page.lists.compactMap { try? $0.parsed() }
            out += lists
            guard page.lists.count == 100, let last = lists.last else { break }
            cursor = last.list.version
        }
        return out
    }

    func noteHandle(_ handle: String?, of account: ID16) async {
        guard let store, let handle else { return }
        let now = nowMs
        // A hint: the handle comes again with the next list or lookup.
        await store.attempt("messages.noteHandle") { db -> Void in
            let contact = try db.contactID(account, nowMs: now)
            try db.execute(sql: "UPDATE contact SET handle = ? WHERE id = ? AND handle IS NOT ?", arguments: [handle, contact, handle])
        }
    }

    /// The Accept of protocol §6: the candidate key or list becomes the pin. What waited on the
    /// change follows at once: held messages are checked again at their own place in the queue,
    /// commits that waited for the actor's key are applied, and messages sent while the account was
    /// left out go to it now (review M1, M2, M3).
    func acceptCandidate(_ account: ID16, verified: Bool) async {
        guard var t = await pin(of: account), t.candidate != nil else { return }
        t.accept(verified: verified)
        await saveTrust(t)
        await afterAccept(account, automatic: false)
    }

    /// What follows an Accept: held messages and commits, what the account was left out of, the
    /// account's trust choice, and this account's name to the friend's new devices.
    private func afterAccept(_ account: ID16, automatic: Bool) async {
        offered[account] = nil
        await resumeHeld(from: account)
        await resendExcluded(to: account)
        // The account's other devices accept the same key; the friend hears this account's name
        // and group names again (docs/messages-account-data.md §3, §6).
        await noteTrustChoice(account, automatic: automatic)
        await resendAccountData(to: account)
        await publishAll()
        wakeOutbox()
    }

    /// `afterAccept` for a change the policy took, which may happen inside queue processing:
    /// the pin is already saved, so the rest of the queue is checked against it, and what waited
    /// follows in line once the queue is done (`resumeHeld` waits for it).
    private func followAccept(_ account: ID16, automatic: Bool) {
        offered[account] = nil
        Task { await self.afterAccept(account, automatic: automatic) }
    }

    // MARK: Key-change policy

    private func sharesActiveConversation(_ account: ID16) async -> Bool {
        ((try? await store?.read { db in
            try db.int(
                """
                SELECT 1 FROM conversation c JOIN contact p ON p.account_id = ?
                WHERE c.state = ? AND (c.peer_contact_id = p.id
                  OR EXISTS (SELECT 1 FROM member m WHERE m.conversation_id = c.id AND m.contact_id = p.id AND m.left_version IS NULL))
                LIMIT 1
                """,
                [account.uuidString, StoredConversationState.active.rawValue]
            )
        }) ?? nil) != nil
    }

    /// "Hold only verified friends" (owner, 2026-12-06; docs/decisions.md "Messages: key
    /// changes"). Nil: the change waits for Accept or Check Code, as protocol §6 has it. Else it
    /// is taken now: a key the account already accepted on another device, with that choice;
    /// otherwise, for a friend nobody on the account verified, unverified, with the quiet
    /// notice. The verified mark is this device's (`verified`) or the account's settings record
    /// (any key of theirs: a mark for an earlier key still counts, so a device that missed a
    /// step never lets a later key through).
    func keyPolicy(_ account: ID16, before: ContactTrust, candidate: ContactTrust.Candidate) async -> (verified: Bool, notice: KeyNotice)? {
        let entry = await accountTrust(account)
        let devicesOnly = candidate.prompt == .devicesChanged
        if let entry, !devicesOnly, entry.key == Base64URL.encode(candidate.head.list.accountKey.raw) {
            return (entry.verified, KeyNotice(quiet: entry.auto, devicesOnly: false))
        }
        if before.state == .verified || before.candidate?.wasVerified == true || entry?.verified == true { return nil }
        return (false, KeyNotice(quiet: true, devicesOnly: devicesOnly))
    }

    /// At start: a change held before this policy existed, or held while the account's record
    /// said the friend was verified, is looked at again with what the record says now. The state
    /// before a held change is not kept, so the record is the verified mark here.
    func applyKeyPolicyToHeld() async {
        guard let store, let own else { return }
        let accounts = (try? await store.read { db in
            try String.fetchAll(db, sql: "SELECT account_id FROM contact WHERE key_state = 2 AND account_id != ?", arguments: [own.account.uuidString])
        }) ?? []
        for account in accounts.compactMap(ID16.init(uuidString:)) {
            guard var t = await pin(of: account), t.state == .changed, let candidate = t.candidate,
                  let take = await keyPolicy(account, before: t, candidate: candidate)
            else { continue }
            t.accept(verified: take.verified)
            await saveTrust(t, notice: take.notice)
            followAccept(account, automatic: take.notice.quiet)
        }
    }

    /// A contact's entry in the account's settings record against this device's pin: a key the
    /// person verified or accepted on another device is taken here, and a key this device holds
    /// that the account never accepted is looked at (review N13). Where someone on the account
    /// verified an earlier key, the later one waits here too, for Accept or Check Code; for an
    /// unverified friend it goes on, with the quiet notice.
    func reconcileTrust(_ account: ID16, key: String, verified: Bool, auto: Bool) async {
        guard account != own?.account, var t = await pin(of: account) else { return }
        let pinned = Base64URL.encode(t.pinnedKey.raw)
        // The person chose this key here and the record could not take it yet: it is older. Except
        // a later key they accepted on another device, unless it was taken by itself there while
        // this one is verified.
        if let owed = scope?.trustChoicesOwed[account], owed.key == t.pinnedKey, !owed.automatic || !verified,
           t.state != .changed || (auto && owed.verified) { return }
        if t.state == .changed {
            // Only a new key the account accepted elsewhere is accepted here; a device change on
            // the same key (a fork, protocol §5) stays this device's own question.
            // (A pin held for review, `holdForReview`, asks about its own key as an identity.)
            guard let candidate = t.candidate, candidate.prompt == .identityChanged,
                  Base64URL.encode(candidate.head.list.accountKey.raw) == key
            else { return }
            t.accept(verified: verified)
            await saveTrust(t, notice: auto ? KeyNotice(quiet: true, devicesOnly: false) : nil)
            followAccept(account, automatic: auto)
            return
        }
        if key == pinned {
            if verified, t.state == .tofu {
                t.markVerified()
                await saveTrust(t)
            }
            return
        }
        // The pin holds a key the record does not name. Each comparison is made once, so a
        // record read again does not fetch again; a change in the verified mark is a new one.
        let pair = Self.reconcilePair(account, key: key, pinned: t.pinnedKey, verified: verified)
        guard !trustReconciled.contains(pair), let keyBytes = Base64URL.decode(key).flatMap(Bytes32.init) else { return }
        trustReconciled.insert(pair)
        let source = ListSource.outOfBand(nowMs: nowMs)
        let local = t.history + t.chain
        if local.dropLast().contains(where: { $0.list.accountKey == keyBytes }) {
            // This device took a later key by itself while someone on the account verified this
            // one (the mark had not reached it yet): the later key waits here too.
            guard verified else { return }
            await holdVerified(ContactTrust.held(at: keyBytes, chain: local, source: source), else: t, source: source)
            return
        }
        // Not in this device's lists (a new phone, a reinstall): the server's chain, checked
        // link by link from version 1, shows where the account's key stands against this pin.
        let full = await verifiedServerChain(account)
        let here = full?.firstIndex { $0.listHash == t.head.listHash }
        let later = full.flatMap { f in here.map { f[($0 + 1)...].contains { $0.list.accountKey == keyBytes } } } ?? false
        if verified {
            if later {
                // The account verified a key this device has not seen yet: the list brings it,
                // and the record's choice takes it (`keyPolicy`). If it does not come, nothing
                // from them is trusted meanwhile.
                _ = try? await refreshDevices(account)
                if let now = trust[account], now.pinnedKey != keyBytes, now.state != .changed {
                    await holdVerified(nil, else: now, source: source)
                }
            } else {
                // An earlier key someone verified (a new phone, review N13), a key none of their
                // lists holds, or no chain to read: the pin waits for the person, never taken on
                // the server's word.
                await saveTrust(await heldForVerified(account, pin: t, key: keyBytes, chain: full))
                await publishAll()
            }
            return
        }
        guard let full, let here else {
            trustReconciled.remove(pair)
            return
        }
        if full[..<here].contains(where: { $0.list.accountKey == keyBytes }) {
            // Changed since the account last took their key, and nobody verified it: it goes
            // on, and the conversations say so quietly. On a new phone the conversation may not
            // be here yet: this waits for it (the record is applied again when one comes).
            guard await sharesActiveConversation(account) else {
                trustReconciled.remove(pair)
                return
            }
            await saveTrust(t, notice: KeyNotice(quiet: true, devicesOnly: false))
            await noteTrustChoice(account, automatic: true)
        } else if later {
            // The account took a key this device has not seen yet: the list brings it.
            _ = try? await refreshDevices(account)
        }
    }

    nonisolated static func reconcilePair(_ account: ID16, key: String, pinned: Bytes32, verified: Bool) -> String {
        "\(account.uuidString) \(key) \(Base64URL.encode(pinned.raw)) \(verified)"
    }

    /// The server's chain of an account from version 1, only when it verifies link by link.
    private func verifiedServerChain(_ account: ID16) async -> [SignedDeviceList]? {
        guard let full = await listHistory(account, after: 0), ContactTrust.verifiesFromFirst(full, account: account) else { return nil }
        return full
    }

    /// `pin` as it must stand when someone on the account verified `key` and the pin holds
    /// another: back at the last list `key` signed with the rest waiting (when the verified
    /// chain shows `key` before this pin), else the pin itself held for review.
    private func heldForVerified(_ account: ID16, pin: ContactTrust, key: Bytes32, chain: [SignedDeviceList]?? = nil) async -> ContactTrust {
        let source = ListSource.outOfBand(nowMs: nowMs)
        let full: [SignedDeviceList]? = if let chain { chain } else { await verifiedServerChain(account) }
        var out: ContactTrust
        if let full, let here = full.firstIndex(where: { $0.listHash == pin.head.listHash }),
           full[..<here].contains(where: { $0.list.accountKey == key }),
           let held = ContactTrust.held(at: key, chain: Array(full[...here]), source: source) {
            out = held
        } else {
            out = pin
            out.holdForReview(source: source)
        }
        if pin.deleted { out.markDeleted() }
        return out
    }

    /// A verified friend's later key waits: from the last list of the verified key when `held`
    /// could be built, else the whole pin as it stands. Never left trusted for want of a chain.
    private func holdVerified(_ held: ContactTrust?, else pin: ContactTrust, source: ListSource) async {
        var out: ContactTrust
        if let held {
            out = held
        } else {
            out = pin
            out.holdForReview(source: source)
        }
        if pin.deleted { out.markDeleted() }
        await saveTrust(out)
        await publishAll()
    }

    /// The row's Accept (`MessagesBackend`): the plain Accept of protocol §6, unverified. A
    /// change that settled meanwhile (another device accepted, a code was checked) is left alone,
    /// and so is one whose kind moved since the row was shown (a device change that became a
    /// new key): its row is reworded and asks again.
    func acceptKeyChange(accountID: String, devicesOnly: Bool) async {
        await withSession(orElse: ()) {
            guard let account = ID16(uuidString: accountID), account != own?.account, let t = await pin(of: account),
                  let candidate = t.candidate, (candidate.prompt == .devicesChanged) == devicesOnly
            else { return }
            await acceptCandidate(account, verified: false)
        }
    }

    // MARK: Membership

    /// The key of a commit's actor device from any list of its account's chain (bootstrap, a
    /// 409, a gap). The actors' pins must be loaded first: `loadPins`.
    func historicalKey(_ account: ID16, _ device: ID16) -> Bytes32? { trust[account]?.historicalDeviceKey(device) }

    /// The key of a commit's actor device for commits fetched outside the queue that move a
    /// chain this device already holds (a 409, a gap; review N14): the current accepted list only.
    /// Such a commit has no place in the queue to judge a removal at, so a removed (revoked,
    /// maybe stolen) device never signs one, and nothing is taken from a pending identity change.
    func currentActorKey(_ account: ID16, _ device: ID16) -> Bytes32? { trust[account]?.currentDeviceKey(device) }

    /// Readies the actors of commits fetched outside the queue (`currentActorKey`): their pins
    /// are read, and a device that no list here has ever shown is looked up once (a list this
    /// device has not seen yet). False: an actor waits on an identity change the user has not
    /// accepted, and whatever needs these commits waits with it.
    func prepareOutOfBandActors(_ commits: [SignedCommit]) async -> Bool {
        await loadPins(commits.map(\.commit.actorAccount))
        var looked = Set<ID16>()
        var toRefresh: [ID16] = []
        for c in commits {
            let account = c.commit.actorAccount, device = c.commit.actorDevice
            guard let t = trust[account], t.state != .changed, t.currentDeviceKey(device) == nil, !t.knowsDevice(device),
                  looked.insert(account).inserted
            else { continue }
            toRefresh.append(account)
        }
        if !toRefresh.isEmpty {
            let fetched = await fetchDevicesBatch(toRefresh)
            guard scope != nil else { return false }
            for (account, result) in fetched {
                if case .success(let answer) = result {
                    await applyDevicesResponse(answer, of: account, source: nil)
                }
            }
        }
        return !commits.contains { trust[$0.commit.actorAccount]?.state == .changed }
    }

    /// Makes sure a pin exists for each account, fetching the list of the ones never seen.
    func loadPins(_ accounts: some Sequence<ID16>) async {
        var missing: [ID16] = []
        for account in Set(accounts).sorted() where await pin(of: account) == nil {
            missing.append(account)
        }
        guard !missing.isEmpty else { return }
        let fetched = await fetchDevicesBatch(missing)
        guard scope != nil else { return }
        for (account, result) in fetched {
            if case .success(let answer) = result {
                await applyDevicesResponse(answer, of: account, source: nil)
            }
        }
    }

    /// `loadPins` for a row that must not be decided without them (a new conversation's
    /// bootstrap): a fetch that failed for want of the network throws, so the row waits and is
    /// tried again (review M6). An account the server refuses stays without a pin.
    func requirePins(_ accounts: some Sequence<ID16>) async throws(APIError) {
        var missing: [ID16] = []
        for account in Set(accounts).sorted() where await pin(of: account) == nil {
            missing.append(account)
        }
        guard !missing.isEmpty else { return }
        let fetched = await fetchDevicesBatch(missing)
        guard scope != nil else { return }
        for (account, result) in fetched {
            switch result {
            case .success(let answer):
                await applyDevicesResponse(answer, of: account, source: nil)
            case .failure(let error):
                // No answer, a server error, a rate limit or a session to renew: wait. A refusal
                // about the account itself is final.
                if error.isUnknownOutcome || error.status == 401 || error.status == 429 { throw error }
            }
        }
    }

    /// The conversation's chain: cached, else rebuilt from the stored commits.
    func chain(of conversation: ID16) async -> MembershipChain? {
        if let c = chains[conversation] { return c }
        guard let store else { return nil }
        let loaded = try? await store.read { db -> (rows: [(seq: UInt64, change: Data, received: Bool)], ingest: UInt64, state: Int64)? in
            guard let row = try Row.fetchOne(db, sql: "SELECT id, ingest_seq, state FROM conversation WHERE server_id = ?", arguments: [conversation.uuidString])
            else { return nil }
            let rows = try Row.fetchAll(
                db, sql: "SELECT seq, change, received FROM membership_change WHERE conversation_id = ? ORDER BY version, seq",
                arguments: [row["id"] as Int64]
            ).map { (seq: UInt64($0["seq"] as Int64), change: $0["change"] as Data, received: ($0["received"] as Int64) == 1) }
            return (rows, UInt64(row["ingest_seq"] as Int64), row["state"])
        }
        guard let loaded = loaded ?? nil, loaded.state != StoredConversationState.unverifiable.rawValue else { return nil }
        let commits = loaded.rows.compactMap { row -> (seq: UInt64, commit: SignedCommit, received: Bool)? in
            guard let (c, sig) = SignedBlob.decode(row.change), let commit = try? SignedCommit(c: c, sig: sig) else { return nil }
            return (row.seq, commit, row.received)
        }
        guard let first = commits.first else { return nil }
        await loadPins(commits.map(\.commit.commit.actorAccount))
        await learnEarlierDevices(commits.map { ($0.commit.commit.actorAccount, $0.commit.commit.actorDevice) })
        var chain: MembershipChain?
        if first.commit.commit.kind == .dm {
            guard let key = historicalKey(first.commit.commit.actorAccount, first.commit.commit.actorDevice) else { return nil }
            chain = MembershipChain(created: first.commit, actorKey: key)
            for c in commits where c.received {
                _ = chain?.applyCommitRow(c.commit, seq: c.seq, actorKey: historicalKey(c.commit.commit.actorAccount, c.commit.commit.actorDevice))
            }
        } else {
            let received = commits.filter(\.received)
            if let last = received.last {
                chain = MembershipChain(
                    bootstrap: received.map { .init(seq: $0.seq, commit: $0.commit) }, row: last.commit, rowSeq: last.seq,
                    actorKey: { [trust] account, device in trust[account]?.historicalDeviceKey(device) }
                )
            } else if let key = historicalKey(first.commit.commit.actorAccount, first.commit.commit.actorDevice) {
                // A group this device created whose own commit row has not arrived yet.
                chain = MembershipChain(created: first.commit, actorKey: key)
            }
        }
        guard var chain else { return nil }
        if loaded.ingest > chain.lastRowSeq { _ = chain.admit(rowSeq: loaded.ingest) }
        chains[conversation] = chain
        return chain
    }

    /// A commit signed by a device no list here holds (the phone a reinstall replaced, which made
    /// the DM): the account's earlier lists are fetched once a run and kept, so the chain can be
    /// built again. Before this, a build that bootstrapped such a DM kept those lists in memory
    /// only, and after a relaunch every send there failed without reaching the server (owner
    /// 2026-12-07). A fetch that did not answer is tried again at the next need.
    func learnEarlierDevices(_ actors: [(account: ID16, device: ID16)]) async {
        await withSession(orElse: ()) {
            let missing = Set(actors.filter { historicalKey($0.account, $0.device) == nil }.map(\.account))
            for account in missing where trust[account] != nil && !listHistoryDone.contains(account) {
                guard let s = scope else { return }
                let key = s.key
                let fetch = s.listHistoryFetches[account] ?? Self.$bound.withValue(key) {
                    Task { await self.keepEarlierLists(of: account) }
                }
                s.listHistoryFetches[account] = fetch
                let done = await fetch.value
                guard let s = scope else { return }
                if s.listHistoryFetches[account] == fetch { s.listHistoryFetches[account] = nil }
                if done { s.listHistoryDone.insert(account) }
            }
        }
    }

    /// False when the server did not answer.
    private func keepEarlierLists(of account: ID16) async -> Bool {
        guard let lists = try? await fetchListHistory(account, after: 0) else { return false }
        // The pin as it is after the fetch: it may have moved meanwhile.
        if var t = trust[account], t.addHistory(lists) { await saveTrust(t) }
        return true
    }

    /// Persists the chain's receive state after a commit was applied: the commit, the members,
    /// the version.
    /// `keys`: the account's data keys, for forgetting a group's records when this account is no
    /// longer in it (below). Nil forgets nothing (a caller that cannot have them).
    nonisolated func saveChain(_ chain: MembershipChain, in db: Database, nowMs: UInt64, own: ID16, keys: AccountData.Keys? = nil, sessionKey: SessionKey) throws {
        guard let row = try db.conversationRowID(chain.conversationID) else { return }
        try db.execute(sql: "DELETE FROM membership_change WHERE conversation_id = ?", arguments: [row])
        for (entries, received) in [(chain.receive, true), (chain.ahead, false)] {
            for e in entries {
                let actor = try db.contactID(e.commit.commit.actorAccount, nowMs: nowMs)
                // The creator's own commit, before its row arrives, is the send state's base.
                let isReceived = received && e.seq > 0
                try db.execute(
                    sql: """
                        INSERT OR REPLACE INTO membership_change (conversation_id, version, seq, received, actor_id, commit_hash, change)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        row, Int64(e.state.version), Int64(e.seq), isReceived, actor, e.hash.raw, SignedBlob.encode(e.commit.c, e.commit.sig),
                    ]
                )
            }
        }
        let state = chain.receiveState
        try db.execute(
            sql: "UPDATE conversation SET membership_version = ?, send_version = ? WHERE id = ?",
            arguments: [Int64(state.version), Int64(chain.sendState.version), row]
        )
        // Members: the current list replaces the open rows.
        let current = Set(state.members.map(\.account))
        let open = try Row.fetchAll(
            db, sql: "SELECT m.contact_id, c.account_id FROM member m JOIN contact c ON c.id = m.contact_id WHERE m.conversation_id = ? AND m.left_version IS NULL",
            arguments: [row]
        )
        var present = Set<ID16>()
        var wasMember = false
        for r in open {
            guard let account = ID16(uuidString: r["account_id"]) else { continue }
            if account == own { wasMember = true }
            if current.contains(account) {
                present.insert(account)
            } else {
                try db.execute(
                    sql: "UPDATE member SET left_version = ? WHERE conversation_id = ? AND contact_id = ? AND left_version IS NULL",
                    arguments: [Int64(state.version), row, r["contact_id"] as Int64]
                )
            }
        }
        for m in state.members {
            let contact = try db.contactID(m.account, nowMs: nowMs)
            if present.contains(m.account) {
                try db.execute(
                    sql: "UPDATE member SET role = ? WHERE conversation_id = ? AND contact_id = ? AND left_version IS NULL",
                    arguments: [m.role == .admin ? 1 : 0, row, contact]
                )
            } else {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO member (conversation_id, contact_id, joined_version, role) VALUES (?, ?, ?, ?)",
                    arguments: [row, contact, Int64(state.version), m.role == .admin ? 1 : 0]
                )
            }
        }
        if !current.contains(own) {
            if wasMember,
               let accountTag = CountdownAccountTag.make(account: own, ensuringIn: config.secrets),
               !accountTag.isEmpty
            {
                try CountdownActionStore.recordChatLeaveSeen(
                    accountTag: accountTag,
                    conversationServerID: chain.conversationID.uuidString,
                    in: db
                )
            }
            try db.execute(
                sql: "UPDATE conversation SET state = ? WHERE id = ? AND state IN (0, 1)", arguments: [StoredConversationState.left.rawValue, row]
            )
            // This account is no longer in the group, however that was learned (its own leave
            // on another phone, a removal; from the queue, a commit that waited, a gap filled):
            // here, with the state, the group's photo goes (its row holds the key of the
            // server's copy; the file at the sweep that follows), and its name, the lines that
            // say them, and their records in the account's history log.
            if chain.kind == .group { try Self.forgetGroupWords(row, server: chain.conversationID, through: nil, keys: keys, in: db) }
            Task { [weak self] in
                guard let self else { return }
                await self.inSession(sessionKey) { await self.sweepAfterLeaving() }
            }
        } else {
            // Added back to a group this account was removed from.
            try db.execute(sql: "UPDATE conversation SET state = 0 WHERE id = ? AND state = 2", arguments: [row])
        }
    }

    /// After `saveChain` took this account out of a group: the photo's file goes, the App Group
    /// holds only what the store names, the lists follow, and the forgotten records leave the
    /// history log. Behind the write that made the change (an empty write waits for it).
    func sweepAfterLeaving() async {
        guard let store else { return }
        await store.attempt("messages.afterLeaving") { _ -> Void in }
        notifyCountdownLeave()
        await pruneGroupPhotoUploads()
        await sweepAttachmentFiles()
        await writeTrustSnapshotIfNeeded(force: true)
        await publishAll()
        await flushHistory()
    }

    /// Creates the local row of a conversation whose chain was just verified.
    nonisolated func insertConversation(
        _ chain: MembershipChain, state: StoredConversationState, mutedUntil: UInt64?, generation: UInt64?, in db: Database, nowMs: UInt64,
        own: ID16, sessionKey: SessionKey
    ) throws {
        let kind: Int64 = chain.kind == .dm ? 0 : 1
        let peer = chain.kind == .dm ? chain.receiveState.members.map(\.account).first { $0 != own } : nil
        let peerContact = try peer.map { try db.contactID($0, nowMs: nowMs) }
        try db.execute(
            sql: """
                INSERT INTO conversation (server_id, kind, state, muted_until, request_generation, last_activity_at, created_at, peer_contact_id)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(server_id) DO UPDATE SET state = CASE WHEN conversation.state = 3 THEN excluded.state ELSE conversation.state END,
                  peer_contact_id = excluded.peer_contact_id
                """,
            arguments: [
                chain.conversationID.uuidString, kind, state.rawValue, mutedUntil.map { Int64($0) }, generation.map { Int64($0) },
                Int64(nowMs), Int64(nowMs), peerContact,
            ]
        )
        try saveChain(chain, in: db, nowMs: nowMs, own: own, sessionKey: sessionKey)
    }
}
