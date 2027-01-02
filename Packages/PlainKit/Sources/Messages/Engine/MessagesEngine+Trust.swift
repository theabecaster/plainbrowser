import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// MessagesCore's pure values, cached here and persisted in the store (docs/messages-protocol.md §5,
// §7, §10; storage "Protocol state").
extension MessagesEngine {
    // MARK: Trust

    /// The row a key change leaves when no one has to accept it: `quiet` for an unverified friend's
    /// new key taken by itself, else the settled line of a choice made on another of the account's
    /// devices.
    struct KeyNotice: Sendable, Equatable {
        var quiet: Bool
        var devicesOnly: Bool
    }

    /// "Ana's identity changed.": one row in each conversation shared with the account, where this
    /// device stands in it now. Idempotent: a waiting row stays, its words following the candidate.
    /// Returns the conversations whose rows were added or changed.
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
    /// it, one that became active since included.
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

    /// At a delete through `through`: settled rows go with the messages; one still waiting moves to
    /// where the history now starts, so Accept is still there when the conversation comes back.
    nonisolated static func clearKeyNotices(_ conversation: Int64, through: Int64, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM key_notice WHERE conversation_id = ? AND accepted_at IS NOT NULL AND sort_key <= ?", arguments: [conversation, through]
        )
        try db.execute(
            sql: "UPDATE key_notice SET sort_key = ? WHERE conversation_id = ? AND accepted_at IS NULL AND sort_key < ?",
            arguments: [through, conversation, through]
        )
    }

    /// One already settled row in each active conversation shared with the account, where this
    /// device stands in it now. Returns the conversations.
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

    /// The change was accepted here or on another of the account's devices. Returns the
    /// conversations of the rows that waited on it.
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
    /// (protocol §5). Throws `.notStored` when the store did not take what the list says: as a
    /// fetch that failed.
    @discardableResult
    func refreshDevices(_ account: ID16) async throws(APIError) -> Wire.DevicesResponse {
        let look = try await authed { token throws(APIError) in try await self.lookAtDevices(account, token: token) }
        guard await applyDevicesResponses([(account, look)]).isEmpty else { throw .notStored }
        return look.answer
    }

    struct DevicesLook: Sendable {
        /// `askForDevices`.
        let asked: Int
        let answer: Wire.DevicesResponse
    }

    nonisolated func lookAtDevices(_ account: ID16, token: String) async throws(APIError) -> DevicesLook {
        let request = try await api.request("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
        // After the last wait before it goes: another ask could overtake this one there.
        let asked = askForDevices()
        let (data, _) = try await api.send(request)
        do { return DevicesLook(asked: asked, answer: try Wire.decode(Wire.DevicesResponse.self, from: data)) } catch {
            throw .http(status: 0, code: "decode", body: data, retryAfter: nil)
        }
    }

    /// In one write. Returns the accounts whose pin could not be brought up to the answers: nothing
    /// may be taken as final from these.
    func applyDevicesResponses(_ looks: [(account: ID16, look: DevicesLook)]) async -> Set<ID16> {
        let s = scope
        var items = [TrustItem]()
        for (account, look) in looks {
            let answer = look.answer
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
        guard let s, scope === s else { return Set(looks.map(\.account)) }
        for (account, look) in looks where !look.answer.deleted && !failed.contains(account) {
            if (try? look.answer.list?.parsed())?.list.accountID == account { noteOffered(account, look.answer.devices ?? [], asked: look.asked) }
        }
        return failed
    }

    /// At most `FixedChoices.messagesDeviceFetchConcurrency` at once. Answers come in the caller's
    /// order, so the lists are applied in a fixed one.
    /// `willAsk` runs right before each request.
    func fetchDevicesBatch(
        _ accounts: [ID16], willAsk: () -> Void = {}
    ) async -> [(account: ID16, result: Result<DevicesLook, APIError>)] {
        var seen = Set<ID16>()
        let ordered = accounts.filter { seen.insert($0).inserted }
        guard !ordered.isEmpty else { return [] }
        guard let s = scope, let token = s.token else {
            return ordered.map { ($0, .failure(.noLocalToken)) }
        }
        if ordered.count == 1 {
            let account = ordered[0]
            willAsk()
            do {
                let look = try await authed { tok throws(APIError) in try await self.lookAtDevices(account, token: tok) }
                return [(account, .success(look))]
            } catch {
                return [(account, .failure(error))]
            }
        }
        let limit = FixedChoices.messagesDeviceFetchConcurrency
        let fetched = await withTaskGroup(of: (Int, Result<DevicesLook, APIError>).self) { group in
            var next = 0
            var results = Array<Result<DevicesLook, APIError>?>(repeating: nil, count: ordered.count)
            let initial = min(limit, ordered.count)
            while next < initial {
                let idx = next
                let account = ordered[idx]
                next += 1
                willAsk()
                group.addTask {
                    do {
                        return (idx, .success(try await self.lookAtDevices(account, token: token)))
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
                    willAsk()
                    group.addTask {
                        do {
                            return (launchIdx, .success(try await self.lookAtDevices(account, token: token)))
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
        var out: [(account: ID16, result: Result<DevicesLook, APIError>)] = []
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

    /// The one place where devices and prekeys are taken, each answer by its place among the asks: an
    /// older one that comes last would stand as fresh for an hour. Once what the newer one said is
    /// forgotten, the older one is all its caller has to go on: it counts, and the next use asks again.
    func noteOffered(_ account: ID16, _ devices: [Wire.DeviceEntry], asked: Int) {
        guard let s = scope else { return }
        let isNewest = asked > s.devicesTaken[account] ?? 0
        guard isNewest || s.offered[account] == nil else { return }
        if isNewest { s.devicesTaken[account] = asked }
        var map = offered[account]?.devices ?? [:]
        for d in devices {
            map[d.deviceID] = AudiencePlanner.Offered(dormant: d.dormant, prekeys: d.prekeys.compactMap { try? $0.parsed() })
        }
        offered[account] = (isNewest ? nowMs : 0, map)
        if devices.contains(where: { !$0.dormant && !$0.prekeys.isEmpty }) { resendUnreached(to: account, isAsked: true) }
    }

    /// Fetches what the pin says is missing. A `device_list` row for a list first learned out of
    /// band settles its removals at the row's place in the queue. `also` lands in the same
    /// transaction (the row's commit); it never runs when this throws, so the row comes again.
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

    /// Page by page (wire §4). Throws what the server answered, so a caller can tell no answer
    /// (wait) from a refusal (final).
    func fetchListHistory(_ account: ID16, after: UInt64) async throws(APIError) -> [SignedDeviceList] {
        var out = [SignedDeviceList]()
        var cursor = after
        // Pages of 100; a chain longer than 50 pages is not a real account's.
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
    /// later one. What waited on it follows at once.
    @discardableResult
    func acceptChange(_ account: ID16, shown: Bytes32) async -> TrustAnswer {
        let answer = await settleTrust([TrustItem(account: account, event: .accept(shown: shown))])[0]
        if case .decided(let decision) = answer, decision.tookChange { await afterAccept(account) }
        return answer
    }

    /// Held messages and commits, what the account was left out of, and this account's name to the
    /// friend's new devices.
    func afterAccept(_ account: ID16) async {
        offered[account] = nil
        await resumeHeld(from: account)
        await resendExcluded(to: account)
        // The friend hears this account's name and group names again (docs/messages-account-data.md
        // §3, §6).
        await resendAccountData(to: account)
        await publishAll()
        wakeOutbox()
    }

    /// `afterAccept` for a change taken by itself, maybe inside queue processing: the pin is
    /// already saved, and what waited follows once the queue is done (`resumeHeld` waits for it).
    func followAccept(_ account: ID16) {
        offered[account] = nil
        Task { await self.afterAccept(account) }
    }

    // MARK: Key-change policy

    /// At start: a held change is looked at again with what the account's record says now. One
    /// write for all of them, and none when nothing would change.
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

    /// A key the person verified or accepted on another device is taken here, and a key this device
    /// holds that the account never accepted is looked at. `entries` only say which pins are worth
    /// a look: each decision reads the record again in its own write.
    func compareWithRecord(_ entries: [ID16: TrustEntry]) async {
        var items = [TrustItem]()
        for (account, entry) in entries.sorted(by: { $0.key < $1.key }) where account != own?.account {
            if await needsComparison(account, entry) { items.append(TrustItem(account: account, event: .record(evidence: .init()))) }
        }
        guard !items.isEmpty else { return }
        await followTrust(settleTrust(items), of: items.map(\.account))
    }

    /// The row's Accept: the plain, unverified Accept of protocol §6, of the change the row showed.
    /// One that settled meanwhile is left alone, and so is a later one: its row asks again. Throws
    /// when it was not stored: the change still waits.
    func acceptKeyChange(accountID: String, changeID: String) async throws {
        try await withSession {
            guard let account = ID16(uuidString: accountID), account != own?.account,
                  let shown = Base64URL.decode(changeID).flatMap(Bytes32.init)
            else { return }
            do { _ = try await acceptChange(account, shown: shown).get() } catch { throw surfaced(error) }
        }
    }

    // MARK: Membership

    /// From any list of its account's chain (bootstrap, a 409, a gap). Call `loadPins` for the
    /// actors first.
    func historicalKey(_ account: ID16, _ device: ID16) -> Bytes32? { trust[account]?.historicalDeviceKey(device) }

    /// For commits fetched outside the queue that move a chain this device already holds (a 409, a
    /// gap): the current accepted list only. Such a commit has no place in the queue to judge a
    /// removal at, so a removed (revoked, maybe stolen) device never signs one, and nothing is
    /// taken from a pending identity change.
    func currentActorKey(_ account: ID16, _ device: ID16) -> Bytes32? { trust[account]?.currentDeviceKey(device) }

    /// Before `currentActorKey`: the actors' pins are read, and a device that no list here has ever
    /// shown is looked up once. False: an actor waits on an identity change the user has not
    /// accepted, and whatever needs these commits waits with it. Throws when a list could not be read
    /// or stored now: its device is not "unknown", and the caller asks again.
    func prepareOutOfBandActors(_ commits: [SignedCommit]) async throws(APIError) -> Bool {
        try await requirePins(commits.map(\.commit.actorAccount))
        var looked = Set<ID16>()
        var toRefresh: [ID16] = []
        for c in commits {
            let account = c.commit.actorAccount, device = c.commit.actorDevice
            guard let t = trust[account], t.state != .changed, t.currentDeviceKey(device) == nil, !t.knowsDevice(device),
                  looked.insert(account).inserted
            else { continue }
            toRefresh.append(account)
        }
        try await readLists(of: toRefresh)
        return !commits.contains { trust[$0.commit.actorAccount]?.state == .changed }
    }

    /// An account the server refuses for good stays as it is known here.
    private func readLists(of accounts: [ID16]) async throws(APIError) {
        guard !accounts.isEmpty else { return }
        let fetched = await fetchDevicesBatch(accounts)
        guard scope != nil else { throw .transport }
        let isStored = await applyDevicesResponses(Self.answered(fetched)).isEmpty
        for (_, result) in fetched {
            if case .failure(let error) = result, !error.isFinalRefusal { throw error }
        }
        guard isStored else { throw .notStored }
    }

    /// Fetches the lists of accounts never seen. False when the store did not take one, or the
    /// session ended.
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
        _ fetched: [(account: ID16, result: Result<DevicesLook, APIError>)]
    ) -> [(account: ID16, look: DevicesLook)] {
        fetched.compactMap { account, result in (try? result.get()).map { (account, $0) } }
    }

    /// For a row that must not be decided without the pins: a fetch that failed for a reason that
    /// may pass, or a stored pin that cannot be read now, throws, so the row is tried again. An
    /// account the server refuses stays without a pin.
    func requirePins(_ accounts: some Sequence<ID16>) async throws(APIError) {
        var missing: [ID16] = []
        for account in Set(accounts).sorted() {
            do { if try await storedPin(of: account) == nil { missing.append(account) } } catch { throw .notStored }
        }
        try await readLists(of: missing)
    }

    /// Cached, else rebuilt from the stored commits. For showing and sending: offline, it is built
    /// from the keys known here.
    func chain(of conversation: ID16) async -> MembershipChain? { try? await buildChain(of: conversation, isForRow: false) }

    /// Nil too when a key it needs is not here: nobody is asked, and nobody waits for an answer.
    func localChain(of conversation: ID16) async -> MembershipChain? {
        try? await buildChain(of: conversation, isForRow: false, isLocal: true)
    }

    /// Throws when the store, or an actor's lists, could not be read: a queue row then waits, and is
    /// never judged as one of a conversation this device does not hold.
    func storedChain(of conversation: ID16) async throws -> MembershipChain? { try await buildChain(of: conversation, isForRow: true) }

    /// The members a conversation that can't be verified had until then, for what came before. Never
    /// kept: it takes nothing more.
    func closedChain(of conversation: ID16) async throws -> MembershipChain? { try await buildChain(of: conversation, isForRow: true, isClosed: true) }

    private func buildChain(of conversation: ID16, isForRow: Bool, isClosed: Bool = false, isLocal: Bool = false) async throws -> MembershipChain? {
        if !isClosed, let c = chains[conversation] { return c }
        guard let store else { return nil }
        let loaded = try await store.read { db -> (rows: [(seq: UInt64, change: Data, received: Bool)], ingest: UInt64, state: Int64)? in
            guard let row = try Row.fetchOne(db, sql: "SELECT id, ingest_seq, state FROM conversation WHERE server_id = ?", arguments: [conversation.uuidString])
            else { return nil }
            let rows = try Row.fetchAll(
                db, sql: "SELECT seq, change, received FROM membership_change WHERE conversation_id = ? ORDER BY version, seq",
                arguments: [row["id"] as Int64]
            ).map { (seq: UInt64($0["seq"] as Int64), change: $0["change"] as Data, received: ($0["received"] as Int64) == 1) }
            return (rows, UInt64(row["ingest_seq"] as Int64), row["state"])
        }
        guard let loaded, (loaded.state == StoredConversationState.unverifiable.rawValue) == isClosed else { return nil }
        let commits = loaded.rows.compactMap { row -> (seq: UInt64, commit: SignedCommit, received: Bool)? in
            guard let (c, sig) = SignedBlob.decode(row.change), let commit = try? SignedCommit(c: c, sig: sig) else { return nil }
            return (row.seq, commit, row.received)
        }
        guard let first = commits.first else { return nil }
        let actors = commits.map { (account: $0.commit.commit.actorAccount, device: $0.commit.commit.actorDevice) }
        if isLocal {
            for account in Set(actors.map(\.account)) { _ = await pin(of: account) }
            guard actors.allSatisfy({ historicalKey($0.account, $0.device) != nil }) else { return nil }
        } else if isForRow { try await requirePins(actors.map(\.account)) } else { await loadPins(actors.map(\.account)) }
        // Only where a chain can be built without them: with none, a send fails for good.
        let canRest = !isForRow && first.commit.commit.kind == .dm && historicalKey(actors[0].account, actors[0].device) != nil
        let isAnswered = await learnEarlierDevices(actors, restsAfterFailure: canRest)
        if isForRow, !isAnswered { throw APIError.transport }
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
        if isClosed { return chain }
        // One built without a key it needs is never kept for the queue.
        if isForRow || actors.allSatisfy({ historicalKey($0.account, $0.device) != nil }) { chains[conversation] = chain }
        return chain
    }

    /// A commit signed by a device no list here holds (a phone since replaced): the account's
    /// earlier lists are fetched once a run and stored, so the chain can be built again after a
    /// relaunch too. A fetch that did not answer is tried again at the next need, or with
    /// `restsAfterFailure` after a short rest. False: one did not answer.
    @discardableResult
    func learnEarlierDevices(_ actors: [(account: ID16, device: ID16)], restsAfterFailure: Bool = false) async -> Bool {
        await withSession(orElse: false) {
            var isAnswered = true
            let missing = Set(actors.filter { historicalKey($0.account, $0.device) == nil }.map(\.account))
            for account in missing where trust[account] != nil && !listHistoryDone.contains(account) {
                guard let s = scope else { return false }
                let now = nowMs, rest = UInt64(FixedChoices.messagesListHistoryRetryDelay * 1000)
                // A clock set back ends the rest.
                if restsAfterFailure, let failed = s.listHistoryFailed[account], now >= failed, now - failed < rest {
                    isAnswered = false
                    continue
                }
                let key = s.key
                let fetch = s.listHistoryFetches[account] ?? Self.$bound.withValue(key) {
                    Task { await self.keepEarlierLists(of: account) }
                }
                s.listHistoryFetches[account] = fetch
                let done = await fetch.value
                guard let s = scope else { return false }
                if s.listHistoryFetches[account] == fetch { s.listHistoryFetches[account] = nil }
                s.listHistoryFailed[account] = done ? nil : nowMs
                if done { s.listHistoryDone.insert(account) } else { isAnswered = false }
            }
            return isAnswered
        }
    }

    /// False when the server did not answer, or the store did not take the lists.
    private func keepEarlierLists(of account: ID16) async -> Bool {
        let lists: [SignedDeviceList]
        do { lists = try await fetchListHistory(account, after: 0) } catch { return error.isFinalRefusal }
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

    /// This account was added to a group again.
    struct Readmission: Sendable {
        let state: StoredConversationState
        let adder: ID16
        /// Its place in the chat: only one after a deletion brings the chat back.
        let seq: UInt64
    }

    /// Nil unless a commit after `version` added this account and it is still in the group. The
    /// server decides as at a first add: a request, when the account has not accepted the one who
    /// added it (wire §8). With nothing found there it is a request too: nothing is sent into one.
    func readmission(after version: UInt64, in chain: MembershipChain) async throws(APIError) -> Readmission? {
        guard let account = own?.account, chain.kind == .group, !chain.unverifiable, chain.receiveState.role(of: account) != nil,
              let add = chain.receive.last(where: { $0.state.version > version && $0.commit.commit.op == .add && $0.commit.commit.targets.contains(account) })
        else { return nil }
        var isAccepted = false
        do {
            let info: Wire.ConversationResponse = try await authed { token throws(APIError) in
                try await self.api.call("GET", "/v1/conversations/\(chain.conversationID.uuidString)", token: token)
            }
            isAccepted = info.members.first { $0.accountID == account }?.state == .accepted
        } catch { guard Self.isFinalForRow(error) else { throw error } }
        return Readmission(state: isAccepted ? .active : .request, adder: add.commit.commit.actorAccount, seq: add.seq)
    }

    /// After a commit was applied. `keys`: the account's data keys, for forgetting a group's
    /// records when this account is no longer in it; nil forgets nothing. `readmitted`: from
    /// `readmission`, asked before the write.
    nonisolated func saveChain(
        _ chain: MembershipChain, in db: Database, nowMs: UInt64, own: ID16, keys: AccountData.Keys? = nil, readmitted: Readmission? = nil,
        sessionKey: SessionKey
    ) throws {
        guard let row = try db.conversationRowID(chain.conversationID) else { return }
        let before = UInt64(max(0, try db.int("SELECT membership_version FROM conversation WHERE id = ?", [row]) ?? 0))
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
        // Commits that come together count one by one: one that took this account out does, though a
        // later one put it in again. A group that begins has its present members only.
        let earlier = before == 0 ? [] : chain.receive.filter { $0.state.version > before && $0.state.version < state.version }
        var leaves = false
        for e in earlier where try saveMembers(e.state, of: chain, row: row, wordsThrough: e.seq, in: db, nowMs: nowMs, own: own, keys: keys) { leaves = true }
        if try saveMembers(state, of: chain, row: row, wordsThrough: nil, in: db, nowMs: nowMs, own: own, keys: keys) { leaves = true }
        if leaves {
            Task { [weak self] in
                guard let self else { return }
                await self.inSession(sessionKey) { await self.sweepAfterLeaving() }
            }
        }
        if state.role(of: own) != nil, let readmitted {
            // A phone that left the group itself holds it as deleted. One deleted since that add stays
            // so.
            try db.execute(
                sql: """
                    UPDATE conversation SET added_by_contact_id = ?1,
                      state = CASE WHEN cleared_seq < ?2 THEN ?3 WHEN state = 2 THEN 3 ELSE state END
                    WHERE id = ?4 AND state IN (0, 1, 2, 3)
                    """,
                arguments: [try db.contactID(readmitted.adder, nowMs: nowMs), Int64(readmitted.seq), readmitted.state.rawValue, row]
            )
            if try db.int("SELECT state FROM conversation WHERE id = ?", [row]) == StoredConversationState.deleted.rawValue {
                try Self.settleDeletes(row, in: db)
            }
        }
    }

    /// The members after one commit replace the open rows. `wordsThrough`: when the commit left this
    /// account out, the group's words up to there go; nil for all. True when it did.
    private nonisolated func saveMembers(
        _ state: MembershipState, of chain: MembershipChain, row: Int64, wordsThrough: UInt64?, in db: Database, nowMs: UInt64, own: ID16,
        keys: AccountData.Keys?
    ) throws -> Bool {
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
        guard !current.contains(own) else { return false }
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
        // This account is no longer in the group, however that was learned: with the state go
        // the group's photo (its row holds the key of the server's copy), its name, the lines
        // that say them, and their records in the account's history log.
        if chain.kind == .group { try Self.forgetGroupWords(row, server: chain.conversationID, through: wordsThrough, keys: keys, in: db) }
        return true
    }

    /// A commit after `seq` left this account out of the group.
    nonisolated static func wasOut(after seq: UInt64, of conversation: Int64, own: ID16, in db: Database) throws -> Bool {
        try Data.fetchAll(
            db, sql: "SELECT change FROM membership_change WHERE conversation_id = ? AND received = 1 AND seq > ?", arguments: [conversation, Int64(clamping: seq)]
        ).contains { change in
            guard let (c, sig) = SignedBlob.decode(change), let commit = try? SignedCommit(c: c, sig: sig) else { return false }
            return commit.commit.role(of: own) == nil
        }
    }

    /// The photo's file goes, the App Group holds only what the store names, and the forgotten
    /// records leave the history log. Behind the write that made the change (an empty write waits
    /// for it).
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
                ON CONFLICT(server_id) DO UPDATE SET state = CASE WHEN conversation.state IN (2, 3) THEN excluded.state ELSE conversation.state END,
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
