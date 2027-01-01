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
            // One that could not go for a day goes first; the next connect asks for the rest.
            guard try db.int("SELECT 1 FROM outbox WHERE kind = ? AND created_at <= ?", [StoredOutboxKind.repair.rawValue, Self.rested(now)]) == nil else { return }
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
          AND NOT EXISTS (SELECT 1 FROM contact k WHERE k.account_id = f.sender_account AND k.key_state = 2)
        ORDER BY f.at DESC LIMIT ?
        """

    private nonisolated static func unopened(nowMs: UInt64, in db: Database) throws -> [Unopened] {
        let since = asked(since: nowMs)
        let rows = try Row.fetchAll(
            db, sql: unopenedSQL,
            arguments: [
                since.at, since.client.bytes, MessagesRules.resendRequestsPerMessage, rested(nowMs),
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
            arguments: [since.at, rested(nowMs)]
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

    // MARK: Answer

    /// A send this phone sealed for `device`, as it is answered from.
    struct KeptSend: Sendable {
        let client: ID16
        let device: ID16
        let conversation: ID16
        let conversationRow: Int64
        let header: SentHeader
        let notify: Notify
        /// With the words of now, where the message was edited here.
        let body: Data
        let sentAt: UInt64
        let answers: Int
    }

    nonisolated static func kept(_ client: ID16, for device: ID16, in db: Database) throws -> KeptSend? {
        guard let r = try Row.fetchOne(
            db,
            sql: """
                SELECT r.conversation_id, r.header, r.body, r.sent_at, a.notify, a.answers, c.server_id,
                  m.kind, m.body AS words, m.mentions, m.edit_count
                FROM sent_record r JOIN sent_audience a ON a.client_id = r.client_id JOIN conversation c ON c.id = r.conversation_id
                LEFT JOIN message m ON m.conversation_id = r.conversation_id AND m.client_id = coalesce(r.target_client_id, r.client_id)
                  AND m.author_id = (SELECT self_contact_id FROM account WHERE id = 1)
                WHERE r.client_id = ? AND a.device_id = ?
                """,
            arguments: [client.bytes, device.uuidString]
        ), let conversation = ID16(uuidString: r["server_id"]), let header = SentHeader(r["header"] as Data),
            let notify = Notify(rawValue: UInt8(clamping: r["notify"] as Int64))
        else { return nil }
        var body: Data = r["body"]
        if let kind = r["kind"] as Int64?, editableKinds.contains(kind), (r["edit_count"] as Int64) > 0, let words = r["words"] as String?,
           let parsed = try? Body.parse(body), parsed.messageText != nil {
            let original = body
            let named: [ID16] = if case .text(_, let mentions) = parsed { mentions } else { [] }
            body = BodyEncoder.fitting(StoredMentions.ranges(r["mentions"], for: words), text: words) { ranges in
                BodyEncoder.foldingEdit(
                    in: original, text: words, mentions: BodyEncoder.handleIDs(ranges, in: words).filter(named.contains), ranges: ranges
                )
            }.body
        }
        return KeptSend(
            client: client, device: device, conversation: conversation, conversationRow: r["conversation_id"], header: header, notify: notify,
            body: body, sentAt: UInt64(clamping: r["sent_at"] as Int64), answers: Int(r["answers"] as Int64)
        )
    }

    /// Protocol §11 rule 2. What was unsent or deleted has no record.
    private func mayAnswer(_ kept: KeptSend, to account: ID16, isCounted: Bool = false) -> Bool {
        guard let trust = trust[account] else { return false }
        return ResendRules.mayAnswer(
            requesterDevice: kept.device, requester: trust, audience: [kept.device], sentAtMs: kept.sentAt, nowMs: nowMs,
            unsentOrDeleted: false, answersSoFar: kept.answers - (isCounted ? 1 : 0)
        )
    }

    /// Queues the answer that comes next, once nothing else is due and none is on its way: one at a
    /// time, so a message someone sends waits for one at most.
    func queueAnswer() async -> Bool {
        guard let s = scope, let store = s.store else { return false }
        while s.live, s.answersMayWait, active {
            // A request stored from here on sets it again.
            s.answersMayWait = false
            guard let look = try? await store.read({ db -> (isUnderWay: Bool, asked: KeptSend?) in
                if try db.int("SELECT 1 FROM outbox WHERE kind = ?", [StoredOutboxKind.repair.rawValue]) != nil { return (true, nil) }
                guard let r = try Row.fetchOne(
                    db, sql: "SELECT client_id, device_id FROM sent_audience WHERE asked_at IS NOT NULL ORDER BY asked_at LIMIT 1"
                ), let client = ID16(blob: r["client_id"] as Data), let device = ID16(uuidString: r["device_id"]) else { return (false, nil) }
                return (false, try Self.kept(client, for: device, in: db))
            }) else {
                s.answersMayWait = true
                return false
            }
            s.answersMayWait = s.answersMayWait || look.isUnderWay || look.asked != nil
            guard let asked = look.asked else { return false }
            let account = await asker(of: asked)
            guard s.live, store.sameLease(s.store) else { return false }
            let now = nowMs, at = max(now, s.nextAnswerAt)
            guard let isQueued = await store.attempt("messages.queueAnswer", { db in
                try Self.queueAnswer(asked, to: account, nowMs: now, at: at, in: db)
            }) else { return false }
            guard isQueued else { continue }
            s.nextAnswerAt = at + UInt64(FixedChoices.messagesAnswerGap * 1000)
            return true
        }
        return false
    }

    /// The member whose device asks, when it may be answered. Only the chat's members of now.
    private func asker(of kept: KeptSend) async -> ID16? {
        guard let own, let chain = await chain(of: kept.conversation), chain.sendRefusal(for: own.account) == nil else { return nil }
        let members = chain.sendState.members.map(\.account).filter { $0 != own.account }
        await loadPins(members)
        return members.first { isRepairable($0, kept.device) && mayAnswer(kept, to: $0) }
    }

    /// The request is over either way: who still misses the message asks another day.
    private nonisolated static func queueAnswer(_ kept: KeptSend, to account: ID16?, nowMs: UInt64, at: UInt64, in db: Database) throws -> Bool {
        let key: StatementArguments = [kept.client.bytes, kept.device.uuidString]
        try db.execute(sql: "UPDATE sent_audience SET asked_at = NULL WHERE client_id = ? AND device_id = ?", arguments: key)
        // Gone since it was read.
        guard db.changesCount > 0, let account, try !isBlocked(account, in: db) else { return false }
        let day = Int64(nowMs - min(nowMs, MessagesRules.dayMs))
        let inAll = try db.int("SELECT coalesce(sum(answers), 0) FROM sent_audience WHERE answered_at > ?", [day]) ?? 0
        let toDevice = try db.int(
            "SELECT coalesce(sum(answers), 0) FROM sent_audience WHERE answered_at > ? AND device_id = ?", [day, kept.device.uuidString]
        ) ?? 0
        guard inAll < FixedChoices.messagesAnswersInAll, toDevice < FixedChoices.messagesAnswersPerDevice else { return false }
        try db.execute(
            sql: "UPDATE sent_audience SET answers = answers + 1, answered_at = ? WHERE client_id = ? AND device_id = ?",
            arguments: [Int64(nowMs), kept.client.bytes, kept.device.uuidString]
        )
        var content = OutboxContent(body: Data(), envelopeClass: EnvelopeClass.control.rawValue, audience: .account, toAccount: account.uuidString)
        content.toDevice = kept.device.uuidString
        content.resend = kept.client.uuidString
        try enqueue(
            content, kind: .repair, clientID: Identifiers.makeClientID(nowMs: nowMs), conversationRow: kept.conversationRow, messageID: nil,
            nowMs: at, in: db
        )
        return true
    }

    /// The original as it was sealed for this device, signed again: its first signature went with
    /// the envelope. Every field is this phone's own record; the request gave only the id.
    private nonisolated static func answer(
        _ kept: KeptSend, conversation: ID16, to target: SealTarget, own: OwnIdentity, deviceKey: DeviceKey
    ) -> Data? {
        guard kept.conversation == conversation, kept.device == target.device, kept.body.count <= MessagesRules.maxBodyBytes else { return nil }
        let header = EnvelopeHeader(
            envelopeClass: .message, notify: kept.notify, conversationID: conversation, membershipVersion: kept.header.version,
            membershipHash: kept.header.hash, senderAccount: own.account, senderDevice: own.device, recipientAccount: target.account,
            recipientDevice: target.device, prekeyID: target.prekey.prekey.prekeyID, clientID: kept.client, senderTs: kept.sentAt,
            reply: kept.header.reply, bodyLen: UInt32(kept.body.count), bodyHash: Crypto.sha256(kept.body)
        )
        guard let sig = try? Envelope.sign(header: header.encoded(), with: deviceKey) else { return nil }
        return BodyEncoder.resend(kept.body, header: header, sig: sig)
    }

    // MARK: Take in

    /// The `heldID` of the original inside an answer.
    nonisolated static let recoveredID: Int64 = -2

    struct Placeholder: Sendable {
        let seq: UInt64
        let at: UInt64
    }

    /// Where a message stands that did not open, was not unsent and never came any other way.
    nonisolated static func openPlaceholder(_ f: Wire.EnvelopeFields, in db: Database) throws -> Placeholder? {
        try Row.fetchOne(
            db,
            sql: """
                SELECT m.seq, m.server_at FROM receive_failure f JOIN message m ON m.id = f.message_id
                WHERE f.conversation_server_id = ?1 AND f.sender_account = ?2 AND f.sender_device = ?3 AND f.client_id = ?4
                  AND f.result = 0 AND m.client_id = ?4 AND m.kind = 4 AND m.state != 4 AND m.seq IS NOT NULL AND m.server_at IS NOT NULL
                  AND NOT EXISTS (SELECT 1 FROM replay r WHERE r.sender_account = ?2 AND r.sender_device = ?3 AND r.client_id = ?4)
                """,
            arguments: [f.conversationID.uuidString, f.senderAccount.uuidString, f.senderDevice.uuidString, f.clientID.bytes]
        ).map { Placeholder(seq: UInt64($0["seq"] as Int64), at: UInt64($0["server_at"] as Int64)) }
    }

    /// The row of the placeholder this envelope left.
    nonisolated static func placeholder(of f: Wire.EnvelopeFields, in db: Database) throws -> Int64? {
        try db.int(
            """
            SELECT m.id FROM receive_failure f JOIN message m ON m.id = f.message_id
            WHERE f.conversation_server_id = ? AND f.sender_account = ? AND f.sender_device = ? AND f.client_id = ? AND m.kind = 4 AND m.state != 4
            """,
            [f.conversationID.uuidString, f.senderAccount.uuidString, f.senderDevice.uuidString, f.clientID.bytes]
        )
    }

    nonisolated static func dropFailure(_ f: Wire.EnvelopeFields, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM receive_failure WHERE conversation_server_id = ? AND sender_account = ? AND sender_device = ? AND client_id = ?",
            arguments: [f.conversationID.uuidString, f.senderAccount.uuidString, f.senderDevice.uuidString, f.clientID.bytes]
        )
    }

    /// The original inside an answer, when it is the message a placeholder of this phone stands for
    /// (protocol §11 rule 3); nil passes the answer over. Its header is made here: the chat, the
    /// accounts, the devices and the prekey are the answer's own, which was checked, the group's hash
    /// is this phone's chain's, the body's that of the body it got. Only the sender's device could
    /// have signed that.
    func recover(_ original: Body.ResendOriginal, from carrier: EnvelopeHeader) async throws -> Recovered? {
        guard let s = scope, let store = s.store, let own = s.own, carrier.senderAccount != own.account, original.envelopeClass == .message else { return nil }
        var header = carrier
        header.envelopeClass = .message
        header.notify = original.notify
        header.membershipVersion = original.membershipVersion
        header.clientID = original.clientID
        header.senderTs = original.senderTs
        header.reply = original.reply
        header.bodyLen = UInt32(original.body.count)
        header.bodyHash = Crypto.sha256(original.body)
        let named = Wire.EnvelopeFields(q: 0, seq: 0, at: 0, conversationID: header.conversationID, header: header)
        guard let place = try await store.read({ db in try Self.openPlaceholder(named, in: db) }),
              header.senderTs <= place.at + MessagesRules.clockSkewAheadMs, !Opening.isTooOld(header, nowMs: place.at, keeping: s.kept),
              let json = try? StrictJSON.parse(original.body), let body = try? Body.parse(json),
              EnvelopeMatrix.allows(kind: body.kind, envelopeClass: .message, notify: original.notify)
        else { return nil }
        // The group as it was at the placeholder's place.
        guard let chain = try await storedChain(of: header.conversationID), let covering = chain.receive.last(where: { $0.seq < place.seq }) else { return nil }
        header.membershipHash = covering.hash
        guard case .member = chain.check(version: header.membershipVersion, hash: covering.hash, sender: header.senderAccount, seq: place.seq) else { return nil }
        let bytes = header.encoded()
        guard let key = currentActorKey(header.senderAccount, header.senderDevice), Envelope.isSigned(header: bytes, sig: original.sig, by: key) else { return nil }
        let context = applyContext(
            own: own, keys: accountDataKeys(), countdownAccountTag: CountdownAccountTag.make(account: own.account, readingFrom: config.secrets)
        )
        let apply = Self.makePreparedApply(
            // It alerts nobody.
            OpenedEnvelope(
                plaintext: EnvelopePlaintext(header: header, headerBytes: bytes, body: original.body, sig: original.sig, bucket: MessagesRules.paddingBuckets[0]),
                body: body, notify: .none, mentionRanges: MessageMentions.ranges(inBody: json)
            ),
            fields: Wire.EnvelopeFields(q: 0, seq: place.seq, at: place.at, conversationID: header.conversationID, header: header), heldID: Self.recoveredID,
            context: context
        )
        return Recovered(apply: apply, context: context)
    }

    struct Recovered: Sendable {
        let apply: PreparedApply
        let context: ApplyContext
    }

    /// With the edits that waited for it, so none of them counts twice after a quit.
    nonisolated static func takeIn(_ recovered: Recovered, in db: Database) throws -> [(PreparedApply, ApplyResult)] {
        let apply = recovered.apply
        guard try openPlaceholder(apply.fields, in: db) != nil else { return [] }
        var result = try apply.write(db)
        let parked = result.parked
        result.parked = []
        return [(apply, result)] + (try applyParkedInTransaction(parked, conversation: apply.fields.conversationID, context: recovered.context, in: db))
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
              let device = item.content.toDevice.flatMap(ID16.init(uuidString:))
        else { return false }
        // One sealed before a start: nothing has read the person's list yet.
        await loadPins([account])
        guard let own, let chain = await chain(of: item.conversation), chain.sendRefusal(for: own.account) == nil,
              chain.sendState.role(of: account) != nil
        else { return false }
        if let client = item.content.resend.flatMap(ID16.init(uuidString:)) {
            guard let body = try? await store.read({ db in try Self.kept(client, for: device, in: db)?.body }),
                  await !waitsForProof(try? Body.parse(body), in: item.conversationRow),
                  // Last, so nothing is unsent or blocked between this and the POST.
                  let kept = try? await store.read({ db in try Self.isBlocked(account, in: db) ? nil : Self.kept(client, for: device, in: db) })
            else { return false }
            return isRepairable(account, device) && mayAnswer(kept, to: account, isCounted: true)
        }
        guard case .resendRequest(let targets)? = try? Body.parse(item.content.body) else { return false }
        let since = Self.asked(since: nowMs)
        guard targets.allSatisfy({ $0 > since.client }) else { return false }
        let isMissing = (try? await store.read { db in
            try !Self.isBlocked(account, in: db) && targets.contains { client in
                try db.int(
                    """
                    SELECT 1 FROM receive_failure f JOIN message m ON m.id = f.message_id
                    WHERE f.conversation_server_id = ? AND f.sender_account = ? AND f.sender_device = ? AND f.client_id = ?
                      AND f.at > ? AND m.kind = 4 AND m.state != 4
                    """,
                    [item.conversation.uuidString, account.uuidString, device.uuidString, client.bytes, since.at]
                ) != nil
            }
        }) ?? false
        return isMissing && isRepairable(account, device)
    }

    /// Seven days count from the failure and from the time the client id begins with.
    private nonisolated static func asked(since nowMs: UInt64) -> (at: Int64, client: ID16) {
        let since = nowMs - min(nowMs, MessagesRules.resendRequestWindowMs)
        return (Int64(since), ID16(hi: since << 16, lo: 0))
    }

    private nonisolated static func isBlocked(_ account: ID16, in db: Database) throws -> Bool {
        try db.int("SELECT 1 FROM block WHERE account_id = ?", [account.uuidString]) != nil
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
                if error.isUnknownOutcome { throw error.askedWait.map { SealRefusal.serverWaits($0) } ?? .notNow }
                throw SealRefusal.cannotSend("no_devices")
            }
        }
        guard case .success(let audience) = planAudience(members: [account], own: own.account, nowMs: now),
              let target = audience.targets.first(where: { $0.device.uuidString == item.content.toDevice })
        else { throw SealRefusal.cannotSend("no_prekey") }
        var content = item.content
        if let client = content.resend.flatMap(ID16.init(uuidString:)) {
            guard let store = self.store else { throw SealRefusal.stopped }
            let kept: KeptSend?
            do { kept = try await store.read { db in try Self.kept(client, for: target.device, in: db) } } catch { throw SealRefusal.notNow }
            guard let kept, let body = Self.answer(kept, conversation: item.conversation, to: target, own: own, deviceKey: deviceKey)
            else { throw SealRefusal.cannotSend("not_kept") }
            content.body = body
        }
        do {
            return try BundleSealer.seal(
                content, kind: item.kind, clientID: item.clientID, conversation: item.conversation, version: state.version, hash: state.hash,
                sender: .init(account: own.account, device: own.device, key: deviceKey), targets: [target], excluded: []
            )
        } catch { throw SealRefusal.cannotSend(error.reason) }
    }
}
