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

    /// Fetches an account's current list and prekeys, and runs the list through the pin's rules
    /// (first contact pins it `tofu`; a later list must extend the accepted one, protocol §5).
    /// Returns the server's answer; the pin and the offered prekeys are updated. Throws
    /// `.notStored` when the store did not take what the list says: as a fetch that failed.
    @discardableResult
    func refreshDevices(_ account: ID16) async throws(APIError) -> Wire.DevicesResponse {
        let answer: Wire.DevicesResponse = try await authed { token throws(APIError) in
            try await self.api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
        }
        guard await applyDevicesResponses([(account, answer)]).isEmpty else { throw .notStored }
        return answer
    }

    /// Applies fetched `/v1/accounts/{id}/devices` answers to the pins, in one write, and to the
    /// prekey cache. Returns the accounts whose pin could not be brought up to them (a store that
    /// refused, a chain the server did not answer for): nothing may be taken as final from these.
    func applyDevicesResponses(_ answers: [(account: ID16, answer: Wire.DevicesResponse)]) async -> Set<ID16> {
        let s = scope
        var items = [TrustItem]()
        for (account, answer) in answers {
            await noteHandle(answer.handle, of: account)
            let list = (try? answer.list?.parsed()).flatMap { $0.list.accountID == account ? $0 : nil }
            if answer.deleted {
                // A deleted account's last list stays readable (protocol §10): a conversation that
                // still holds its commits can verify them.
                let pinned = await pin(of: account)
                if pinned.map({ !$0.deleted }) ?? (list != nil || scope?.trust.isMarkedDeleted(account) == false) { items.append(TrustItem(account: account, event: .deleted(list))) }
            } else if let list, !holdsList(list, of: account) {
                items.append(TrustItem(account: account, event: .list(list, source: .outOfBand(nowMs: nowMs), evidence: .init())))
            }
        }
        var failed = Set<ID16>()
        if !items.isEmpty {
            let settled = await settleTrust(items)
            await followTrust(settled, of: items.map(\.account))
            for (item, answer) in zip(items, settled) { if case .decided = answer {} else { failed.insert(item.account) } }
        }
        // The session ended meanwhile: nothing here says a pin is there.
        guard let s, scope === s else { return Set(answers.map(\.account)) }
        for (account, answer) in answers where !answer.deleted && !failed.contains(account) {
            if (try? answer.list?.parsed())?.list.accountID == account { noteOffered(account, answer.devices ?? []) }
        }
        return failed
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

    /// One list offered to an account's pin, fetching what the pin says is missing. A `device_list`
    /// row for a list first learned out of band settles its removals at the row's place in the
    /// queue. `also`: what lands in the same transaction (the row's commit); it never runs when this
    /// throws, so the row comes again.
    @discardableResult
    func offerList(
        _ list: SignedDeviceList, of account: ID16, source: ListSource, also: (@Sendable (Database) throws -> Void)? = nil
    ) async throws(APIError) -> ListOutcome {
        if also == nil, case .outOfBand = source, holdsList(list, of: account) { return .unchanged }
        let answers = await settleTrust([TrustItem(account: account, event: .list(list, source: source, evidence: .init()))], also: also)
        let decision = try answers[0].get()
        if case .refused(let refusal) = decision.outcome {
            Self.log.error("device list refused: \(String(describing: refusal), privacy: .public)")
        }
        await followTrust(answers, of: [account])
        return decision.outcome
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

    /// The Accept of protocol §6: the change whose newest list is `shown` becomes the pin, never a
    /// later one. What waited on it follows at once: held messages are checked again at their own
    /// place in the queue, commits that waited for the actor's key are applied, and messages sent
    /// while the account was left out go to it now (review M1, M2, M3).
    @discardableResult
    func acceptChange(_ account: ID16, shown: Bytes32) async -> TrustAnswer {
        let answer = await settleTrust([TrustItem(account: account, event: .accept(shown: shown))])[0]
        if case .decided(let decision) = answer, decision.tookChange { await afterAccept(account) }
        return answer
    }

    /// What follows an Accept: held messages and commits, what the account was left out of, and
    /// this account's name to the friend's new devices. (The account's trust choice landed with it.)
    func afterAccept(_ account: ID16) async {
        offered[account] = nil
        await resumeHeld(from: account)
        await resendExcluded(to: account)
        // The friend hears this account's name and group names again
        // (docs/messages-account-data.md §3, §6).
        await resendAccountData(to: account)
        await publishAll()
        wakeOutbox()
    }

    /// `afterAccept` for a change taken by itself, which may happen inside queue processing:
    /// the pin is already saved, so the rest of the queue is checked against it, and what waited
    /// follows in line once the queue is done (`resumeHeld` waits for it).
    func followAccept(_ account: ID16) {
        offered[account] = nil
        Task { await self.afterAccept(account) }
    }

    // MARK: Key-change policy

    /// At start: a change held before "hold only verified friends" existed, or held while the
    /// account's record said the friend was verified, is looked at again with what the record says
    /// now. One write for all of them, and none when nothing would change.
    func applyKeyPolicyToHeld() async {
        guard let store, let own else { return }
        let accounts = (try? await store.read { db in
            try String.fetchAll(db, sql: "SELECT account_id FROM contact WHERE key_state = 2 AND account_id != ?", arguments: [own.account.uuidString])
        }) ?? []
        guard !accounts.isEmpty, let entries = try? await trustEntries() else { return }
        var items = [TrustItem]()
        for account in accounts.compactMap(ID16.init(uuidString:)) {
            guard let t = await pin(of: account), t.state == .changed else { continue }
            let look = try? TrustRule.decide(pin: t, event: .look, context: TrustContext(nowMs: nowMs, entry: { entries[account] }))
            if look?.tookChange == true { items.append(TrustItem(account: account, event: .look)) }
        }
        guard !items.isEmpty else { return }
        await followTrust(settleTrust(items), of: items.map(\.account))
    }

    /// The account's record against this device's pins: a key the person verified or accepted on
    /// another device is taken here, and a key this device holds that the account never accepted is
    /// looked at (review N13). `entries` only say which pins are worth a look: each decision reads
    /// the record again in its own write.
    func compareWithRecord(_ entries: [ID16: TrustEntry]) async {
        var items = [TrustItem]()
        for (account, entry) in entries.sorted(by: { $0.key < $1.key }) where account != own?.account {
            if await needsComparison(account, entry) { items.append(TrustItem(account: account, event: .record(evidence: .init()))) }
        }
        guard !items.isEmpty else { return }
        await followTrust(settleTrust(items), of: items.map(\.account))
    }

    /// The row's Accept (`MessagesBackend`). Throws when it was not stored: the change still waits, and
    /// nothing of the Accept is kept. The plain Accept of protocol §6, unverified, of the
    /// change the row showed. One that settled meanwhile (another device accepted, a code was
    /// checked) is left alone, and so is a later one: its row is there and asks again.
    func acceptKeyChange(accountID: String, changeID: String) async throws {
        try await withSession {
            guard let account = ID16(uuidString: accountID), account != own?.account,
                  let shown = Base64URL.decode(changeID).flatMap(Bytes32.init)
            else { return }
            do { _ = try await acceptChange(account, shown: shown).get() } catch { throw surfaced(error) }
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
        // A pin the store did not take: its device is not "unknown", so what needs these commits waits.
        guard await loadPins(commits.map(\.commit.actorAccount)) else { return false }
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
            guard await applyDevicesResponses(Self.answered(fetched)).isEmpty else { return false }
        }
        return !commits.contains { trust[$0.commit.actorAccount]?.state == .changed }
    }

    /// Makes sure a pin exists for each account, fetching the list of the ones never seen. False
    /// when the store did not take one, or the session ended.
    @discardableResult
    func loadPins(_ accounts: some Sequence<ID16>) async -> Bool {
        var missing: [ID16] = []
        for account in Set(accounts).sorted() where await pin(of: account) == nil {
            missing.append(account)
        }
        guard !missing.isEmpty else { return true }
        let fetched = await fetchDevicesBatch(missing)
        guard scope != nil else { return false }
        return await applyDevicesResponses(Self.answered(fetched)).isEmpty
    }

    nonisolated static func answered(
        _ fetched: [(account: ID16, result: Result<Wire.DevicesResponse, APIError>)]
    ) -> [(account: ID16, answer: Wire.DevicesResponse)] {
        fetched.compactMap { account, result in (try? result.get()).map { (account, $0) } }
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
        guard scope != nil else { throw .transport }
        let isStored = await applyDevicesResponses(Self.answered(fetched)).isEmpty
        for (_, result) in fetched {
            // No answer, a server error, a rate limit or a session to renew: wait. A refusal
            // about the account itself is final.
            if case .failure(let error) = result, error.mustWait { throw error }
        }
        guard isStored else { throw .notStored }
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
        return (try? await addEarlierLists(lists, to: account)) != nil
    }

    /// Lists before the first one the pin holds. False when they do not link to it. Throws when the
    /// store did not take them: never "no such device".
    func addEarlierLists(_ lists: [SignedDeviceList], to account: ID16) async throws(APIError) -> Bool {
        guard let t = await pin(of: account) else { return false }
        let first = (t.history.first ?? t.chain[0]).list.version
        guard lists.contains(where: { $0.list.version < first }) else { return true }
        return try await !settleTrust([TrustItem(account: account, event: .earlierLists(lists))])[0].get().isStale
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
