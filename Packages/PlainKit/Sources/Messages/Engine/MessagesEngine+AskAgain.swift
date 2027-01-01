import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// A message that did not open is asked for from the device that sealed it (protocol §11 "Resend
// requests"). Each device keeps what it sealed for that long (storage S13.11).

/// `sent_record.header`: what the envelopes of one bundle share, beside the record's own columns.
struct SentHeader: Equatable, Sendable {
    let version: UInt64
    let hash: Bytes32
    let reply: ReplyTarget?

    var data: Data {
        var w = ByteWriter(capacity: 72)
        w.u64(version)
        w.b32(hash)
        if let reply {
            w.id(reply.clientID)
            w.id(reply.senderAccount)
        }
        return w.data
    }

    init(version: UInt64, hash: Bytes32, reply: ReplyTarget?) {
        self.version = version
        self.hash = hash
        self.reply = reply
    }

    init?(_ data: Data) {
        var r = ByteReader(data)
        guard let version = try? r.u64(), let hash = try? r.b32() else { return nil }
        self.version = version
        self.hash = hash
        guard r.remaining > 0 else { reply = nil; return }
        guard let client = try? r.id(), let sender = try? r.id(), r.remaining == 0 else { return nil }
        reply = ReplyTarget(clientID: client, senderAccount: sender)
    }
}

extension MessagesEngine {
    // MARK: Keep

    /// What `bundle` was sealed from and the devices of other accounts it is for, in the caller's
    /// transaction. Only a bundle of class `message`: a control envelope that does not open leaves
    /// no placeholder, so nobody asks for it.
    /// - Parameter message: the row it is about; its client id is the record's target when it is not
    ///   the bundle's own (a reaction, a copy for someone left out).
    nonisolated static func keepSent(
        _ bundle: Wire.BundleRequest, of content: OutboxContent, kind: StoredOutboxKind, message: Int64?, conversationRow: Int64, in db: Database
    ) throws {
        guard content.envelopeClass == EnvelopeClass.message.rawValue, let hash = Bytes32(bundle.membershipHash.data),
              let sentAt = Identifiers.clientIDTimestamp(bundle.clientID)
        else { return }
        let client = bundle.clientID.bytes
        try db.cachedStatement(sql: "DELETE FROM sent_record WHERE client_id = ?").execute(arguments: [client])
        try db.cachedStatement(sql: """
            INSERT INTO sent_record (client_id, conversation_id, target_client_id, header, body, sent_at)
            VALUES (?1, ?2, (SELECT client_id FROM message WHERE id = ?3 AND client_id != ?1), ?4, ?5, ?6)
            """).execute(arguments: [
                client, conversationRow, message, SentHeader(version: bundle.membershipVersion, hash: hash, reply: content.reply).data,
                sealedContent(content, kind: kind, at: hash).body, Int64(clamping: sentAt),
            ])
        let device = try db.cachedStatement(sql: "INSERT INTO sent_audience (client_id, device_id, notify) VALUES (?, ?, ?)")
        for envelope in bundle.envelopes where envelope.envelopeClass == .message {
            try device.execute(arguments: [client, envelope.deviceID.uuidString, Int64(envelope.notify.rawValue)])
        }
    }

    /// Past the days in which a device may ask (storage S13.11).
    func expireSentRecords() async {
        guard let store else { return }
        let before = Int64(clamping: nowMs - min(nowMs, MessagesRules.resendRequestWindowMs))
        while let gone = await store.attempt("messages.expireSent", { db -> Int in
            try db.execute(
                sql: "DELETE FROM sent_record WHERE client_id IN (SELECT client_id FROM sent_record WHERE sent_at < ? LIMIT ?)",
                arguments: [before, FixedChoices.messagesSentRecordsAtOnce]
            )
            return db.changesCount
        }), gone == FixedChoices.messagesSentRecordsAtOnce {}
    }

    // MARK: Ask

    private struct Unopened: Sendable {
        let conversation: ID16
        let account: ID16
        let device: ID16
        let client: ID16
    }

    private struct Sender: Hashable {
        let conversation: ID16
        let account: ID16
        let device: ID16
    }

    /// After a connect, and after a message that did not open while connected: a little later, so what
    /// comes together goes in one request, and the history log may have filled it by then. Where
    /// nothing is to ask for this is one read, by an index that holds only failures with a placeholder.
    func askSoon() {
        guard let s = scope, active, connection == .connected else { return }
        s.failuresToAsk += 1
        guard s.asking == nil else { return }
        let key = s.key
        s.asking = Self.$bound.withValue(key) {
            Task { [weak self, sleep = config.sleep] in
                await self?.inSession(key) { [weak self] in await self?.endAskingForNothing() }
                guard !Task.isCancelled else { return }
                await sleep(FixedChoices.messagesAskAgainDelay)
                guard !Task.isCancelled else { return }
                await self?.inSession(key) { [weak self] in
                    await self?.noteAsking()
                    await self?.askNow()
                }
            }
        }
    }

    private func endAskingForNothing() async {
        guard let s = scope, let store = s.store else { return }
        while !Task.isCancelled {
            let seen = s.failuresToAsk, now = nowMs
            let due = (try? await store.read { db in try Self.unopened(nowMs: now, in: db).count }) ?? 0
            guard due == 0, !Task.isCancelled else { return }
            // One more came while it read.
            guard s.failuresToAsk == seen else { continue }
            s.asking?.cancel()
            s.asking = nil
        }
    }

    /// What fails from here on has a look of its own.
    private func noteAsking() { scope?.asking = nil }

    func askNow() async {
        guard let s = scope, let store = s.store, let own = s.own else { return }
        // The next connect asks.
        guard active, connection == .connected else { return }
        let now = nowMs
        guard let due = try? await store.read({ db in try Self.unopened(nowMs: now, in: db) }), !due.isEmpty else { return }
        await loadPins(due.map(\.account))
        var asks = [Sender: [ID16]]()
        for one in due where one.account != config.plainTeam && isRepairable(one.account, one.device) {
            guard let chain = await chain(of: one.conversation), chain.sendRefusal(for: own.account) == nil,
                  chain.sendState.role(of: one.account) != nil
            else { continue }
            asks[Sender(conversation: one.conversation, account: one.account, device: one.device), default: []].append(one.client)
        }
        guard s.live, store.sameLease(s.store), !asks.isEmpty else { return }
        // Lost, the next connect asks.
        let isQueued = await store.attempt("messages.ask") { [asks] db -> Void in
            for (sender, clients) in asks {
                guard let row = try db.conversationRowID(sender.conversation) else { continue }
                let counted = try clients.filter { try Self.countRequest($0, from: sender, nowMs: now, in: db) }
                for start in stride(from: 0, to: counted.count, by: MessagesRules.resendRequestTargets) {
                    var content = OutboxContent(
                        body: BodyEncoder.resendRequest(targets: Array(counted[start..<min(start + MessagesRules.resendRequestTargets, counted.count)])),
                        envelopeClass: EnvelopeClass.control.rawValue, audience: .account, toAccount: sender.account.uuidString
                    )
                    content.toDevice = sender.device.uuidString
                    try Self.enqueue(
                        content, kind: .repair, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db
                    )
                }
            }
        }
        if isQueued != nil, s.live { wakeOutbox() }
    }

    /// False when another look counted one meanwhile.
    private nonisolated static func countRequest(_ client: ID16, from sender: Sender, nowMs: UInt64, in db: Database) throws -> Bool {
        try db.execute(
            sql: """
                UPDATE receive_failure SET resend_requests = resend_requests + 1, last_request_at = ?
                WHERE conversation_server_id = ? AND sender_account = ? AND sender_device = ? AND client_id = ?
                  AND resend_requests < ? AND coalesce(last_request_at, 0) <= ?
                """,
            arguments: [
                Int64(nowMs), sender.conversation.uuidString, sender.account.uuidString, sender.device.uuidString, client.bytes,
                MessagesRules.resendRequestsPerMessage, rested(nowMs),
            ]
        )
        return db.changesCount > 0
    }

    private nonisolated static func rested(_ nowMs: UInt64) -> Int64 { Int64(nowMs - min(nowMs, MessagesRules.resendRequestSpacingMs)) }

    /// The placeholders whose message may be asked for now (protocol §11 rule 1), newest first. The
    /// sender keeps a send for 7 days from its client id's time, which the id begins with, so a
    /// header that waited here past them is not asked for.
    nonisolated static let unopenedSQL = """
        SELECT f.conversation_server_id, f.sender_account, f.sender_device, f.client_id
        FROM receive_failure f CROSS JOIN message m ON m.id = f.message_id CROSS JOIN conversation c ON c.id = m.conversation_id
        WHERE f.result = 0 AND f.message_id IS NOT NULL AND f.at > ? AND f.client_id > ?
          AND f.resend_requests < ? AND coalesce(f.last_request_at, 0) <= ?
          AND m.kind = 4 AND m.state != 4 AND c.state = 0 AND c.outgoing_request = 0
          AND NOT EXISTS (SELECT 1 FROM block b WHERE b.account_id = f.sender_account)
        ORDER BY f.at DESC LIMIT ?
        """

    private nonisolated static func unopened(nowMs: UInt64, in db: Database) throws -> [Unopened] {
        let since = nowMs - min(nowMs, MessagesRules.resendRequestWindowMs)
        let rows = try Row.fetchAll(
            db, sql: unopenedSQL,
            arguments: [
                Int64(since), ID16(hi: since << 16, lo: 0).bytes, MessagesRules.resendRequestsPerMessage, rested(nowMs),
                FixedChoices.messagesAskAgainAtOnce,
            ]
        )
        guard !rows.isEmpty else { return [] }
        // Asked for in the last day, by the device asked.
        var open = [String: Int64]()
        for r in try Row.fetchAll(
            db,
            sql: """
                SELECT sender_device, count(*) AS n FROM receive_failure
                WHERE result = 0 AND message_id IS NOT NULL AND at > ? AND last_request_at > ? GROUP BY sender_device
                """,
            arguments: [Int64(since), rested(nowMs)]
        ) { open[r["sender_device"]] = r["n"] }
        return rows.compactMap { r in
            let name: String = r["sender_device"]
            guard open[name, default: 0] < FixedChoices.messagesAskAgainOpen,
                  let conversation = ID16(uuidString: r["conversation_server_id"]), let account = ID16(uuidString: r["sender_account"]),
                  let device = ID16(uuidString: name), let client = ID16(blob: r["client_id"] as Data)
            else { return nil }
            open[name, default: 0] += 1
            return Unopened(conversation: conversation, account: account, device: device, client: client)
        }
    }

    // MARK: Both ways

    /// A device this phone trusts now, of an account with nothing to accept.
    private func isRepairable(_ account: ID16, _ device: ID16) -> Bool {
        guard let trust = trust[account] else { return false }
        return trust.state != .changed && !trust.deleted && trust.head.list.device(device) != nil
    }

    /// Asked before each POST: what changed since it was queued ends it.
    func mayRepair(_ item: OutboxItem) async -> Bool {
        guard let store, let account = item.content.toAccount.flatMap(ID16.init(uuidString:)),
              let device = item.content.toDevice.flatMap(ID16.init(uuidString:)), isRepairable(account, device),
              case .resendRequest(let targets)? = try? Body.parse(item.content.body)
        else { return false }
        return (try? await store.read { db in
            guard try db.int("SELECT 1 FROM block WHERE account_id = ?", [account.uuidString]) == nil else { return false }
            return try targets.contains { client in
                try db.int(
                    """
                    SELECT 1 FROM receive_failure f JOIN message m ON m.id = f.message_id
                    WHERE f.conversation_server_id = ? AND f.sender_account = ? AND f.sender_device = ? AND f.client_id = ?
                      AND m.kind = 4 AND m.state != 4
                    """,
                    [item.conversation.uuidString, account.uuidString, device.uuidString, client.bytes]
                ) != nil
            }
        }) ?? false
    }

    /// One envelope for one device. It never waits for a prekey: whoever needs it asks again.
    func sealRepair(
        _ item: OutboxItem, at state: MembershipState, leaving: Set<ID16>, own: OwnIdentity, deviceKey: DeviceKey
    ) async throws -> Wire.BundleRequest {
        guard let account = item.content.toAccount.flatMap(ID16.init(uuidString:)), !leaving.contains(account), state.role(of: account) != nil
        else { throw SealRefusal.cannotSend("not_member") }
        if trust[account] == nil { _ = await pin(of: account) }
        let now = nowMs
        if trust[account] == nil || offered[account].map({ now - min(now, $0.at) >= MessagesRules.hourMs }) ?? true {
            scope?.startTry()
            do { try await refreshDevices(account) } catch {
                if case .noLocalToken = error { throw SealRefusal.stopped }
                if case .transport = error { throw SealRefusal.noAnswer }
                throw error.isUnknownOutcome ? SealRefusal.notNow : SealRefusal.cannotSend("no_devices")
            }
        }
        guard case .success(let audience) = planAudience(members: [account], own: own.account, nowMs: now),
              let target = audience.targets.first(where: { $0.device.uuidString == item.content.toDevice })
        else { throw SealRefusal.cannotSend("no_prekey") }
        do {
            return try BundleSealer.seal(
                item.content, kind: item.kind, clientID: item.clientID, conversation: item.conversation, version: state.version, hash: state.hash,
                sender: .init(account: own.account, device: own.device, key: deviceKey), targets: [target], excluded: []
            )
        } catch { throw SealRefusal.cannotSend(error.reason) }
    }
}
