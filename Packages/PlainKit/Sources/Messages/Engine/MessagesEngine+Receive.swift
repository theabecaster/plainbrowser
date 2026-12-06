import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// The queue and the event stream (docs/messages-api.md §6): fetch, open, check, store, dedupe,
// acknowledge. One row at a time, in queue order; a row is acknowledged only after its effect is
// committed (rule 1).
extension MessagesEngine {
    // MARK: Loops

    func startLoops() {
        guard active, session?.enrolled == true, store != nil else { return }
        if outboxTask == nil {
            let (signal, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            outboxWake = wake
            outboxTask = Task { [weak self] in
                await self?.runOutbox(signal)
            }
            wake.yield()
        }
        if streamTask == nil {
            streamTask = Task { [weak self] in
                await self?.resumeParked()
                await self?.maintainPrekeys()
                await self?.flushReports()
                await self?.runStream()
            }
        }
    }

    /// The reconnect wait for the nth failure in a row (api §6 client rule 6).
    nonisolated static func reconnectDelay(failures: Int, random: Double) -> TimeInterval {
        let ladder = FixedChoices.messagesReconnectBackoff
        let base = ladder[min(max(failures, 1), ladder.count) - 1]
        return base * (1 + FixedChoices.messagesReconnectJitter * (random * 2 - 1))
    }

    /// Holds one stream while the app is active, reconnecting by the client rules of api §6.
    func runStream() async {
        var failures = 0
        while !Task.isCancelled, active, session?.enrolled == true, let token {
            setConnection(.connecting)
            // What the stream missed while it was down comes from the queue first.
            let caughtUp = await drainQueue()
            if Task.isCancelled { break }
            guard caughtUp else {
                failures += 1
                setConnection(.offline)
                await config.sleep(Self.reconnectDelay(failures: failures, random: config.random()))
                continue
            }
            // Behind the queue, what the account's other devices accepted and this one missed
            // (the history log, docs/messages-account-data.md §4.4).
            Task { await self.readHistory() }
            let cursor = await committedQueue()
            var request = api.request("GET", "/v1/events?after=\(cursor)", token: token)
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue(String(cursor), forHTTPHeaderField: "Last-Event-ID")
            let started = nowMs
            var end = StreamEnd.dropped
            do {
                let (response, chunks) = try await config.transport.stream(for: request)
                if response.statusCode == 200 {
                    setConnection(.connected)
                    wakeOutbox()
                    end = await readStream(chunks)
                } else {
                    var body = Data()
                    for try await chunk in chunks { body.append(chunk) }
                    let error = MessagesAPI.error(status: response.statusCode, data: body, response: response)
                    handleSessionError(error)
                    if response.statusCode == 401 { end = .revoked }
                    // A cursor above the server's head: the device's queue started again (a
                    // restore). The store's cursor goes back so nothing is skipped.
                    if error.code == "ack_ahead" { await resetQueueCursor() }
                }
            } catch {
                end = .dropped
            }
            if Task.isCancelled { break }
            switch end {
            case .rollover:
                // Reconnect at once, no backoff (rule 2).
                failures = 0
                continue
            case .resync:
                failures = 0
                continue
            case .replaced, .revoked:
                // Rule 4 and 5: not until the app next becomes active, or never.
                setConnection(.offline)
                if end == .revoked { handleSessionError(APIError.http(status: 401, code: "session_invalid", body: Data(), retryAfter: nil)) }
                streamTask = nil
                return
            case .dropped:
                let stayedUp = Double(nowMs - min(nowMs, started)) / 1000
                failures = stayedUp >= FixedChoices.messagesStreamStableAfter ? 1 : failures + 1
                setConnection(.connecting)
                await config.sleep(Self.reconnectDelay(failures: failures, random: config.random()))
            }
        }
        setConnection(.offline)
        streamTask = nil
    }

    enum StreamEnd { case rollover, resync, replaced, revoked, dropped }

    private func readStream(_ chunks: AsyncThrowingStream<Data, any Error>) async -> StreamEnd {
        var parser = Wire.EventStreamParser()
        do {
            for try await chunk in chunks {
                for event in parser.feed(chunk) {
                    switch event {
                    case .row(let row):
                        guard await process([row]) else { return .dropped }
                    case .meta(let meta):
                        await noteRetired(meta.retiredPrekeys)
                        if await committedQueue() < meta.expiredThrough { await skipExpired(through: meta.expiredThrough) }
                    case .read(let read):
                        await noteAccountRead(read.conversationID, seq: read.seq)
                    case .settings:
                        Task { await self.syncSettings() }
                    case .history:
                        Task { await self.readHistory() }
                    case .rollover: return .rollover
                    case .resync: return .resync
                    case .replaced: return .replaced
                    case .revoked: return .revoked
                    case .heartbeat, .typing, .unknown, .malformed: break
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
        return UInt64((try? await store.read { db in try db.int("SELECT queue_committed FROM account WHERE id = 1") } ?? 0) ?? 0)
    }

    private func resetQueueCursor() async {
        guard let store else { return }
        _ = try? await store.write { db in try db.execute(sql: "UPDATE account SET queue_committed = 0, queue_acked = 0 WHERE id = 1") }
    }

    /// Pages the queue to its head. False when the server could not be reached.
    func drainQueue() async -> Bool {
        guard let token else { return false }
        while !Task.isCancelled {
            let cursor = await committedQueue()
            let page: Wire.QueuePage
            do {
                page = try await api.call("GET", "/v1/queue?after=\(cursor)&limit=\(FixedChoices.messagesQueuePage)", token: token)
            } catch {
                handleSessionError(error)
                if error.code == "ack_ahead" { await resetQueueCursor() }
                return false
            }
            await noteRetired(page.retiredPrekeys)
            if cursor < page.expiredThrough { await skipExpired(through: page.expiredThrough) }
            guard await process(page.rows) else { return false }
            if page.rows.isEmpty || (page.rows.last?.q ?? 0) >= page.head { break }
        }
        return true
    }

    /// Rows up to `expiredThrough` are gone (api §6 rule 3): the cursor moves past them.
    private func skipExpired(through: UInt64) async {
        guard let store else { return }
        _ = try? await store.write { db in
            try db.execute(sql: "UPDATE account SET queue_committed = max(queue_committed, ?) WHERE id = 1", arguments: [Int64(through)])
        }
    }

    private func noteRetired(_ retired: [Wire.RetiredPrekey]) async {
        guard let store, !retired.isEmpty else { return }
        let now = nowMs
        _ = try? await store.write { db in
            for r in retired {
                try db.execute(
                    sql: "UPDATE own_prekey SET state = max(state, 1), watermark = ?, retired_at = coalesce(retired_at, ?) WHERE prekey_id = ?",
                    arguments: [Int64(r.watermark), Int64(now), r.prekeyID.data]
                )
            }
        }
    }

    /// Processes rows in order, then acknowledges. False: a row could not be processed now (the
    /// network was needed and missing); the cursor stays before it.
    func process(_ rows: [Wire.QueueRow]) async -> Bool {
        // One batch at a time, in arrival order: the stream and a queue page never interleave.
        let previous = processGate
        let task = Task { [weak self] () -> Bool in
            _ = await previous?.value
            return await self?.processNow(rows) ?? false
        }
        processGate = Task { _ = await task.value }
        return await task.value
    }

    private func processNow(_ rows: [Wire.QueueRow]) async -> Bool {
        guard let store, !rows.isEmpty else { return true }
        var cursor = await committedQueue()
        var touched = Set<ID16>()
        var ok = true
        for row in rows {
            // A repeated `q` is skipped (rule 7).
            guard row.q > cursor else { continue }
            do {
                if let conversation = try await handle(row) { touched.insert(conversation) }
            } catch {
                handleSessionError(error)
                Self.log.error("queue row \(row.q) (\(row.kind, privacy: .public)) waits: \(String(describing: error), privacy: .public)")
                ok = false
                break
            }
            cursor = row.q
        }
        let through = cursor
        // Acknowledge what is committed (rule 1). A failed acknowledgement repeats with the next.
        let acked = UInt64((try? await store.read { db in try db.int("SELECT queue_acked FROM account WHERE id = 1") } ?? 0) ?? 0)
        if through > acked, let token {
            if let answer: Wire.AckResponse = try? await api.call("POST", "/v1/queue/ack", token: token, body: Wire.AckRequest(through: through)) {
                _ = try? await store.write { db in
                    try db.execute(sql: "UPDATE account SET queue_acked = ? WHERE id = 1", arguments: [Int64(answer.ackedThrough)])
                }
            }
        }
        await flushDeliveredReceipts()
        // What this batch accepted goes to the account's history log.
        Task { await self.flushHistory() }
        if !touched.isEmpty {
            await publishAll()
            for conversation in touched { emit(.messagesChanged(conversationID: conversation.uuidString)) }
            wakeOutbox()
        }
        return ok
    }

    /// Marks `q` committed inside the transaction that holds the row's effect.
    nonisolated func commitQueue(_ q: UInt64, in db: Database) throws {
        try db.execute(sql: "UPDATE account SET queue_committed = max(queue_committed, ?) WHERE id = 1", arguments: [Int64(q)])
    }

    /// One row. Returns the conversation whose messages changed, if any. Throws only when the
    /// row must wait (a needed fetch failed); every other outcome commits the row.
    private func handle(_ row: Wire.QueueRow) async throws -> ID16? {
        guard let store, let own else { return nil }
        let now = nowMs
        switch row {
        case .envelope(let e):
            do { return try await handleEnvelope(e) } catch {
                // The row waits: the chain it advanced in memory is read again from the store,
                // so the retry is not taken for a repeat.
                chains[e.conversationID] = nil
                throw error
            }
        case .commit(let c):
            return try await handleCommit(c)
        case .deviceList(let r):
            let before = Set(trust[r.accountID]?.head.list.devices.map(\.deviceID) ?? [])
            if let list = try? r.list.parsed(), list.list.accountID == r.accountID {
                await offerList(list, of: r.accountID, source: .queueRow(q: r.q))
                offered[r.accountID] = nil
            }
            try await store.write { db in try self.commitQueue(r.q, in: db) }
            await recheckHeld(from: r.accountID)
            // A friend's new device learns this account's name and its groups' names (M25).
            let after = Set(trust[r.accountID]?.head.list.devices.map(\.deviceID) ?? [])
            if r.accountID != own.account, !before.isEmpty, !after.subtracting(before).isEmpty { await resendAccountData(to: r.accountID) }
            return nil
        case .accountDeleted(let r):
            if var t = await pin(of: r.accountID) {
                t.markDeleted()
                await saveTrust(t)
            }
            try await store.write { db in
                try db.execute(sql: "UPDATE contact SET state = 3 WHERE account_id = ?", arguments: [r.accountID.uuidString])
                try self.commitQueue(r.q, in: db)
            }
            return r.accountID
        case .conversationState(let r):
            let state: StoredConversationState = switch r.state { case .accepted: .active; case .request: .request; case .deleted: .deleted }
            let muted = r.mutedUntil, generation = r.generation
            let forget = try await store.write { db -> [ForgetTarget] in
                var forget = [ForgetTarget]()
                if let id = try db.conversationRowID(r.conversationID) {
                    try db.execute(
                        sql: "UPDATE conversation SET state = CASE WHEN state IN (0, 1, 3) THEN ? ELSE state END, muted_until = ?, request_generation = coalesce(?, request_generation) WHERE id = ?",
                        arguments: [state.rawValue, muted.map { Int64($0) }, generation.map { Int64($0) }, id]
                    )
                    if state == .deleted {
                        forget = try Self.forgetTargets(id, server: r.conversationID, through: nil, in: db)
                        try Self.clearConversation(id, in: db)
                    }
                }
                try self.commitQueue(r.q, in: db)
                return forget
            }
            await self.forget(forget)
            return r.conversationID
        case .requestAccepted(let r):
            // The other side accepted: held items go (api §14 `request_pending`).
            try await store.write { db in
                if let id = try db.conversationRowID(r.conversationID) {
                    try db.execute(sql: "UPDATE conversation SET outgoing_request = 0 WHERE id = ?", arguments: [id])
                    try db.execute(
                        sql: "UPDATE outbox SET state = 1, next_attempt_at = ? WHERE conversation_id = ? AND state = 0", arguments: [Int64(now), id]
                    )
                }
                try db.execute(sql: "UPDATE contact SET state = 1 WHERE account_id = ? AND state = 0", arguments: [r.accountID.uuidString])
                try self.commitQueue(r.q, in: db)
            }
            return r.conversationID
        case .block(let r):
            try await store.write { db in
                if r.blocked {
                    try db.execute(sql: "INSERT OR IGNORE INTO block (account_id, blocked_at) VALUES (?, ?)", arguments: [r.accountID.uuidString, Int64(now)])
                } else {
                    try db.execute(sql: "DELETE FROM block WHERE account_id = ?", arguments: [r.accountID.uuidString])
                }
                try self.commitQueue(r.q, in: db)
            }
            return own.account
        case .void(let r):
            try await store.write { db in try self.commitQueue(r.q, in: db) }
            return nil
        case .unknown(_, let q):
            try await store.write { db in try self.commitQueue(q, in: db) }
            return nil
        }
    }

    // MARK: Commit rows (protocol §10 "Recipient rules")

    private func fetchCommits(_ conversation: ID16, after: UInt64, through: UInt64?) async throws(APIError) -> [MembershipChain.Fetched] {
        var out = [MembershipChain.Fetched]()
        var cursor = after
        for _ in 0..<50 {
            let path = "/v1/conversations/\(conversation.uuidString)/commits?after=\(cursor)&limit=100" + (through.map { "&through=\($0)" } ?? "")
            let page: Wire.CommitsResponse = try await authed { token throws(APIError) in try await self.api.call("GET", path, token: token) }
            let parsed = page.commits.compactMap { c in (try? c.parsed()).map { MembershipChain.Fetched(seq: c.seq, commit: $0) } }
            out += parsed
            guard page.commits.count == 100, let last = parsed.last else { break }
            cursor = last.commit.commit.newVersion
        }
        return out
    }

    private func handleCommit(_ row: Wire.CommitRow) async throws -> ID16? {
        guard let store, let own else { return nil }
        let now = nowMs
        guard let commit = try? row.parsed(), commit.commit.conversationID == row.conversationID else {
            try await store.write { db in try self.commitQueue(row.q, in: db) }
            return nil
        }
        let conversation = row.conversationID
        if var chain = await chain(of: conversation) {
            await loadPins([commit.commit.actorAccount])
            var actorKey = trust[commit.commit.actorAccount]?.commitActorKey(commit.commit.actorDevice, queue: row.q, nowMs: now)
            var outcome = chain.applyCommitRow(commit, seq: row.seq, actorKey: actorKey)
            if case .needActorList(let account) = outcome {
                try await refreshDevices(account)
                actorKey = trust[account]?.commitActorKey(commit.commit.actorDevice, queue: row.q, nowMs: now)
                    ?? trust[account]?.historicalDeviceKey(commit.commit.actorDevice)
                outcome = chain.applyCommitRow(commit, seq: row.seq, actorKey: actorKey)
            }
            if case .gap(let after, let through) = outcome {
                let missing = try await fetchCommits(conversation, after: after, through: through)
                await loadPins(missing.map(\.commit.commit.actorAccount))
                if chain.fillGap(missing, before: row.seq, actorKey: { [trust] a, d in trust[a]?.historicalDeviceKey(d) }) {
                    outcome = chain.applyCommitRow(commit, seq: row.seq, actorKey: actorKey)
                } else {
                    outcome = .invalid
                }
            }
            let applied = chain
            let unverifiable = chain.unverifiable
            chains[conversation] = unverifiable ? nil : applied
            let account = own.account
            try await store.write { db in
                if let id = try db.conversationRowID(conversation) {
                    if unverifiable {
                        try db.execute(sql: "UPDATE conversation SET state = ? WHERE id = ?", arguments: [StoredConversationState.unverifiable.rawValue, id])
                    } else {
                        try self.saveChain(applied, in: db, nowMs: now, own: account)
                        try db.execute(sql: "UPDATE conversation SET ingest_seq = max(ingest_seq, ?) WHERE id = ?", arguments: [Int64(row.seq), id])
                    }
                }
                try self.commitQueue(row.q, in: db)
            }
            return conversation
        }

        // The first row of a conversation this device does not hold: bootstrap (rule 1).
        let fetched = try await fetchCommits(conversation, after: 0, through: commit.commit.newVersion)
        let actors = fetched.map(\.commit.commit.actorAccount) + [commit.commit.actorAccount]
        await loadPins(actors)
        // An actor's old device may be in a list before the first one this device saw.
        for account in Set(actors) {
            guard var t = trust[account], fetched.contains(where: { $0.commit.commit.actorAccount == account && t.historicalDeviceKey($0.commit.commit.actorDevice) == nil }) else { continue }
            if let token, let page: Wire.ListHistoryResponse = try? await api.call(
                "GET", "/v1/accounts/\(account.uuidString)/devices/history?after=0&limit=100", token: token
            ) {
                if t.addHistory(page.lists.compactMap { try? $0.parsed() }) { trust[account] = t }
            }
        }
        var chainToBuild = fetched
        // A DM holds only its create commits; the row is the one that counts.
        if commit.commit.kind == .dm { chainToBuild = fetched.filter { $0.commit.commitHash == commit.commitHash } }
        guard let chain = MembershipChain(
            bootstrap: chainToBuild, row: commit, rowSeq: row.seq, actorKey: { [trust] a, d in trust[a]?.historicalDeviceKey(d) }
        ) else {
            Self.log.error("conversation chain did not verify; row dropped")
            try await store.write { db in try self.commitQueue(row.q, in: db) }
            return nil
        }
        // This account's own state there: accepted, or a request (api §8).
        let info: Wire.ConversationResponse = try await authed { token throws(APIError) in
            try await self.api.call("GET", "/v1/conversations/\(conversation.uuidString)", token: token)
        }
        let mine = info.members.first { $0.accountID == own.account }?.state ?? .accepted
        let state: StoredConversationState = switch mine { case .accepted: .active; case .request: .request; case .deleted: .deleted }
        // A DM whose other member has not accepted yet is a request this account sent (on a new
        // phone too), not a friend.
        let outgoing = commit.commit.kind == .dm && mine == .accepted
            && info.members.contains { $0.accountID != own.account && $0.state == .request }
        chains[conversation] = chain
        let account = own.account
        // Every member's handle and keys, so a group shows who is in it and can be answered.
        await loadPins(chain.receiveState.members.map(\.account))
        // The person who put this account in: the creator, or the actor of the commit that added it.
        let adder = chain.receive.last { e in
            (e.commit.commit.op == .create || e.commit.commit.targets.contains(account)) && e.commit.commit.actorAccount != account
        }?.commit.commit.actorAccount
        try await store.write { db in
            try self.insertConversation(
                chain, state: chain.receiveState.role(of: account) == nil ? .left : state, mutedUntil: info.mutedUntil,
                generation: info.generation, in: db, nowMs: now, own: account
            )
            if let id = try db.conversationRowID(conversation) {
                try db.execute(sql: "UPDATE conversation SET ingest_seq = max(ingest_seq, ?) WHERE id = ?", arguments: [Int64(row.seq), id])
                if let adder {
                    try db.execute(
                        sql: "UPDATE conversation SET added_by_contact_id = ? WHERE id = ?", arguments: [try db.contactID(adder, nowMs: now), id]
                    )
                }
                if outgoing { try db.execute(sql: "UPDATE conversation SET outgoing_request = 1 WHERE id = ?", arguments: [id]) }
            }
            try self.commitQueue(row.q, in: db)
        }
        // The account's pins, marks and deletions for it, and history records that waited for it.
        Task {
            await self.reapplySettings()
            await self.readHistory()
        }
        return conversation
    }

    // MARK: Envelope rows (protocol §8 "Opening")

    private struct Context: OpeningContext {
        let pin: ContactTrust?
        let replayed: Bool
        let chain: MembershipChain?
        let nowMs: UInt64

        func senderDevice(account: ID16, device: ID16, queue: UInt64?) -> SenderDeviceLookup {
            pin?.senderDevice(device, queue: queue, nowMs: nowMs) ?? .unknown
        }

        func hasReplay(_ key: ReplayKey) -> Bool { replayed }

        func membership(conversation: ID16, version: UInt64, hash: Bytes32, sender: ID16, seq: UInt64?) -> MembershipVerdict {
            chain?.check(version: version, hash: hash, sender: sender, seq: seq) ?? .notMember
        }
    }

    private func handleEnvelope(_ row: Wire.EnvelopeRow) async throws -> ID16? {
        guard let store, let own else { return nil }
        let now = nowMs
        let conversation = row.conversationID
        let sender = row.senderAccount, senderDevice = row.senderDevice, clientID = row.clientID

        // Steps 1 to 3: the prekey, HPKE, the plaintext's shape.
        var prekey: PrekeyPrivate?
        if let id = try? row.prekey(), let found = try? config.secrets.prekey(id) { prekey = found }
        let sealed = try? row.sealed()
        var plaintext: EnvelopePlaintext?
        if let prekey, let sealed {
            plaintext = try? Envelope.open(sealed, prekey: prekey, recipientAccount: own.account, recipientDevice: own.device)
        }

        // Rule 3: `seq` strictly increases per conversation, whatever the outcome.
        var chain = await chain(of: conversation)
        if var c = chain {
            guard c.admit(rowSeq: row.seq) else {
                try await store.write { db in try self.commitQueue(row.q, in: db) }
                return nil
            }
            chain = c
            chains[conversation] = c
        }

        guard let plaintext, let prekeyID = prekey?.prekeyID else {
            try await recordFailure(row, result: 0, placeholder: row.envelopeClass == .message && sender != own.account)
            return conversation
        }

        await loadPins([sender])
        let replayed = (try? await store.read { db in
            try db.int(
                "SELECT 1 FROM replay WHERE sender_account = ? AND sender_device = ? AND client_id = ?",
                [sender.uuidString, senderDevice.uuidString, clientID.bytes]
            )
        } ?? nil) != nil

        func check() -> OpenOutcome {
            Opening.check(
                plaintext, row: row.fields, own: own, prekeyID: prekeyID, nowMs: now,
                context: Context(pin: trust[sender], replayed: replayed, chain: chain, nowMs: now)
            )
        }
        var outcome = check()
        if outcome == .unverified {
            // Fetch the list and try once more (step 5).
            try await refreshDevices(sender)
            outcome = check()
        }
        if outcome == .needCommits, var c = chain {
            let missing = try await fetchCommits(conversation, after: c.receiveState.version, through: plaintext.header.membershipVersion)
            await loadPins(missing.map(\.commit.commit.actorAccount))
            if c.fillGap(missing, before: row.seq, actorKey: { [trust] a, d in trust[a]?.historicalDeviceKey(d) }) {
                chain = c
                chains[conversation] = c
                outcome = check()
            }
        }

        switch outcome {
        case .accepted(let opened):
            try await apply(opened, row: row)
            return conversation
        case .unverified, .held:
            let reason: Int64 = outcome == .held ? 1 : 0
            let bytes = SignedBlob.encode(plaintext.headerBytes, SignedBlob.encode(plaintext.body, plaintext.sig))
            try await store.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO held_envelope (queue_number, seq, conversation_server_id, sender_account, sender_device, client_id, reason, plaintext, received_at)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        Int64(row.q), Int64(row.seq), conversation.uuidString, sender.uuidString, senderDevice.uuidString, clientID.bytes,
                        reason, bytes, Int64(now),
                    ]
                )
                try Self.noteIngest(conversation, seq: row.seq, in: db)
                try self.commitQueue(row.q, in: db)
            }
            return nil
        case .needCommits:
            try await recordFailure(row, result: 5, placeholder: false)
            return nil
        case .failed(.duplicate):
            try await store.write { db in
                try Self.noteIngest(conversation, seq: row.seq, in: db)
                try self.commitQueue(row.q, in: db)
            }
            return nil
        case .failed(let failure):
            let result: Int64 = switch failure {
            case .malformed: 1
            case .forged: 2
            case .stale: 3
            case .notMember: 4
            case .membershipFork: 5
            case .duplicate: 1
            }
            try await recordFailure(row, result: result, placeholder: false)
            return nil
        }
    }

    nonisolated static func noteIngest(_ conversation: ID16, seq: UInt64, in db: Database) throws {
        try db.execute(
            sql: "UPDATE conversation SET ingest_seq = max(ingest_seq, ?) WHERE server_id = ?", arguments: [Int64(seq), conversation.uuidString]
        )
    }

    /// A failure record (protocol §11), and for a message that could not be opened a placeholder
    /// bubble at its place in the conversation.
    private func recordFailure(_ row: Wire.EnvelopeRow, result: Int64, placeholder: Bool) async throws {
        guard let store else { return }
        let now = nowMs
        try await store.write { db in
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
            ) != nil
            if placeholder, !suppressed, let conversation = try db.conversationRowID(row.conversationID) {
                let author = try db.contactID(row.senderAccount, nowMs: now)
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state)
                        VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?)
                        """,
                    arguments: [
                        conversation, author, row.clientID.bytes, Int64(row.seq), Int64(row.seq), Int64(row.at), Int64(row.at),
                        StoredMessageKind.undecryptable.rawValue, StoredMessageState.received.rawValue,
                    ]
                )
                if db.changesCount > 0 {
                    messageID = db.lastInsertedRowID
                    try Self.bumpConversation(conversation, seq: row.seq, at: row.at, unread: true, in: db)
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
            try Self.noteIngest(row.conversationID, seq: row.seq, in: db)
            try self.commitQueue(row.q, in: db)
        }
    }

    /// Held envelopes of an account are checked again when its list arrives or its key is
    /// accepted (protocol §8 step 5).
    func recheckHeld(from account: ID16) async {
        guard let store, let own else { return }
        let now = nowMs
        let rows = (try? await store.read { db in
            try Row.fetchAll(
                db, sql: "SELECT id, queue_number, seq, conversation_server_id, sender_device, client_id, plaintext FROM held_envelope WHERE sender_account = ? ORDER BY queue_number",
                arguments: [account.uuidString]
            ).map { r in
                (id: r["id"] as Int64, q: UInt64(r["queue_number"] as Int64), seq: UInt64(r["seq"] as Int64),
                 conversation: r["conversation_server_id"] as String, device: r["sender_device"] as String, client: r["client_id"] as Data,
                 plaintext: r["plaintext"] as Data)
            }
        }) ?? []
        var touched = Set<ID16>()
        for held in rows {
            guard let conversation = ID16(uuidString: held.conversation), let (header, rest) = SignedBlob.decode(held.plaintext),
                  let (body, sig) = SignedBlob.decode(rest), let h = try? EnvelopeHeader(parsing: header)
            else { continue }
            let p = EnvelopePlaintext(header: h, headerBytes: header, body: body, sig: sig, bucket: MessagesRules.paddingBuckets[0])
            let chain = await chain(of: conversation)
            let device = held.device, client = held.client
            let replayed = (try? await store.read { db in
                try db.int(
                    "SELECT 1 FROM replay WHERE sender_account = ? AND sender_device = ? AND client_id = ?", [account.uuidString, device, client]
                )
            } ?? nil) != nil
            // Bindings were checked when the row came; the re-check starts at step 5.
            let outcome = Opening.check(
                p, row: nil, own: own, prekeyID: h.prekeyID, nowMs: now,
                context: Context(pin: trust[account], replayed: replayed, chain: chain, nowMs: now)
            )
            guard case .accepted(let opened) = outcome else {
                if case .failed = outcome {
                    _ = try? await store.write { db in try db.execute(sql: "DELETE FROM held_envelope WHERE id = ?", arguments: [held.id]) }
                }
                continue
            }
            let fields = Wire.EnvelopeFields(q: held.q, seq: held.seq, at: h.senderTs, conversationID: conversation, header: h)
            try? await applyBody(opened, fields: fields, heldID: held.id)
            touched.insert(conversation)
        }
        if !touched.isEmpty {
            await publishAll()
            for c in touched { emit(.messagesChanged(conversationID: c.uuidString)) }
        }
    }
}

extension Wire {
    /// What applying an opened envelope needs from its queue row.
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
