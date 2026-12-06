import Foundation
import MessagesCore
import PlainSQLite

// Pins, device lists, prekeys and membership chains: MessagesCore's pure values, cached here and
// persisted in the store (docs/messages-protocol.md §5, §7, §10; storage "Protocol state").
extension MessagesEngine {
    // MARK: Trust

    /// Writes a contact's pin: the whole pin as one record (read back as it is), and beside it the
    /// accepted chain, its devices and the key state that the snapshot and the lists read.
    func saveTrust(_ t: ContactTrust) async {
        trust[t.accountID] = t
        guard let store else { return }
        let now = nowMs
        let account = t.accountID
        let head = t.head
        let chain = t.chain
        let keyState: Int64 = switch t.state { case .tofu: 0; case .verified: 1; case .changed: 2 }
        let candidate = t.candidate.map { SignedBlob.encode($0.head.dl, $0.head.sig) }
        let deleted = t.deleted
        let devices = t.knownDevices
        let removed = t.removed
        let record = t.record()
        let live = Set(head.list.devices.map(\.deviceID))
        _ = try? await store.write { db in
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
        }
    }

    /// The pin of an account: from the cache, else read back from its stored record exactly as it
    /// was saved. Nothing is replayed through the list rules, so an accepted key change stays
    /// accepted across a relaunch (review B4). A pin saved before the record existed is rebuilt
    /// from its stored chain, taken as accepted.
    func pin(of account: ID16) async -> ContactTrust? {
        if let t = trust[account] { return t }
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
            return answer
        }
        guard let list = try? answer.list?.parsed(), list.list.accountID == account else { return answer }
        await offerList(list, of: account, source: source ?? .outOfBand(nowMs: nowMs))
        noteOffered(account, answer.devices ?? [])
        return answer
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
            await saveTrust(first)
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
        guard let token else { return nil }
        var out = [SignedDeviceList]()
        var cursor = after
        // Pages of 100 (api §4); a chain longer than 50 pages is not a real account's.
        for _ in 0..<50 {
            guard let page: Wire.ListHistoryResponse = try? await api.call(
                "GET", "/v1/accounts/\(account.uuidString)/devices/history?after=\(cursor)&limit=100", token: token
            ) else { return nil }
            let lists = page.lists.compactMap { try? $0.parsed() }
            out += lists
            guard lists.count == 100, let last = lists.last else { break }
            cursor = last.list.version
        }
        return out
    }

    func noteHandle(_ handle: String?, of account: ID16) async {
        guard let store, let handle else { return }
        let now = nowMs
        _ = try? await store.write { db in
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
        offered[account] = nil
        await resumeHeld(from: account)
        await resendExcluded(to: account)
        // The account's other devices accept the same key; the friend hears this account's name
        // and group names again (docs/messages-account-data.md §3, §6).
        await noteTrustChoice(account)
        await resendAccountData(to: account)
        await publishAll()
        wakeOutbox()
    }

    // MARK: Membership

    /// The key of a commit's actor device from any list of its account's chain (bootstrap, a
    /// 409, a gap). The actors' pins must be loaded first: `loadPins`.
    func historicalKey(_ account: ID16, _ device: ID16) -> Bytes32? { trust[account]?.historicalDeviceKey(device) }

    /// Makes sure a pin exists for each account, fetching the list of the ones never seen.
    func loadPins(_ accounts: some Sequence<ID16>) async {
        for account in Set(accounts) where await pin(of: account) == nil {
            _ = try? await refreshDevices(account)
        }
    }

    /// `loadPins` for a row that must not be decided without them (a new conversation's
    /// bootstrap): a fetch that failed for want of the network throws, so the row waits and is
    /// tried again (review M6). An account the server refuses stays without a pin.
    func requirePins(_ accounts: some Sequence<ID16>) async throws(APIError) {
        for account in Set(accounts) where await pin(of: account) == nil {
            do { try await refreshDevices(account) } catch {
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

    /// Persists the chain's receive state after a commit was applied: the commit, the members,
    /// the version.
    nonisolated func saveChain(_ chain: MembershipChain, in db: Database, nowMs: UInt64, own: ID16) throws {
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
        for r in open {
            guard let account = ID16(uuidString: r["account_id"]) else { continue }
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
            try db.execute(
                sql: "UPDATE conversation SET state = ? WHERE id = ? AND state IN (0, 1)", arguments: [StoredConversationState.left.rawValue, row]
            )
        } else {
            // Added back to a group this account was removed from.
            try db.execute(sql: "UPDATE conversation SET state = 0 WHERE id = ? AND state = 2", arguments: [row])
        }
    }

    /// Creates the local row of a conversation whose chain was just verified.
    nonisolated func insertConversation(
        _ chain: MembershipChain, state: StoredConversationState, mutedUntil: UInt64?, generation: UInt64?, in db: Database, nowMs: UInt64,
        own: ID16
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
        try saveChain(chain, in: db, nowMs: nowMs, own: own)
    }
}
