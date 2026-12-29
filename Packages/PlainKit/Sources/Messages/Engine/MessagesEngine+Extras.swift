import BrowserCore
import Foundation
import ImageIO
import MessagesCore
import PlainSQLite
import Synchronization
import UniformTypeIdentifiers

// Invites, the share-profile checks, reports and card pictures.
extension MessagesEngine {
    // MARK: Invites (api §11)

    func previewInvite(code: String) async throws -> InvitePreview {
        try await withSession {
            do {
                let answer: Wire.InvitePreview = try await api.call(
                    "POST", "/v1/invites/preview", token: nil, body: AuthWire.InviteCode(code: code)
                )
                switch answer.state {
                case .valid: return .valid(inviterHandle: answer.inviterHandle)
                case .used: return .used
                case .expired: return .expired
                }
            } catch { throw surfaced(error) }
        }
    }

    func invites() async throws -> InviteAllowance {
        try await withSession {
            do {
                let answer: Wire.InvitesResponse = try await authed { token throws(APIError) in
                    try await self.api.call("GET", "/v1/invites", token: token)
                }
                let valid = answer.invites.filter { $0.state == .valid }
                // Moderation §8: a member holds at most 3 active codes. The weekly mint limit is the
                // server's to say; minting over it answers `invite_limit`.
                let full = valid.count >= 3
                return InviteAllowance(
                    validCount: valid.count, canMint: !full,
                    nextAt: full ? valid.map(\.expiresAt).min().map { Date(timeIntervalSince1970: Double($0) / 1000) } : nil,
                    reason: full ? .limit : nil
                )
            } catch { throw surfaced(error) }
        }
    }

    func mintInvite() async throws -> Invite {
        try await withSession {
            let key = Identifiers.makeClientID(nowMs: nowMs).uuidString
            do {
                let answer: Wire.InviteCreateResponse = try await authed { token throws(APIError) in
                    try await self.api.call("POST", "/v1/invites", token: token, body: MessagesAPI.Empty(), idempotencyKey: key)
                }
                return Invite(
                    id: Base64URL.encode(answer.id.data), code: answer.code, url: URL(string: answer.url),
                    expiresAt: Date(timeIntervalSince1970: Double(answer.expiresAt) / 1000)
                )
            } catch { throw surfaced(error) }
        }
    }

    // MARK: Share profile (docs/research/messages-share-profile.md §3 to §5)

    struct StagedCheck: Sendable {
        let account: ID16
        let handle: String
        let list: SignedDeviceList?
        let k: String?
        let scanned: Bool
        var state: PersonCheck.State
        let verified: Bool
        /// This Add found no chat with them: the same check, tried again after a failure, still
        /// sends what a new chat sends.
        var isNew: Bool? = nil
        /// What the check matched: the pinned key for a contact, the candidate's head list for an
        /// identity change. Add acts only while it is still that one, so "verified" is the key that
        /// was scanned, never one that arrived after the scan.
        var matched: Bytes32? = nil
        /// The key the code showed, when `matched` is a list.
        var key: Bytes32? = nil
    }

    func check(handle: String, k: String?, scanned: Bool) async throws -> PersonCheck {
        try await withSession {
            try await performCheck(handle: handle, k: k, scanned: scanned)
        }
    }

    private func performCheck(handle: String, k: String?, scanned: Bool) async throws -> PersonCheck {
        let found = try await lookUp(handle: handle)
        guard let account = ID16(uuidString: found.id), let own, account != own.account else { throw MessagesError.notFound }
        let token = UUID().uuidString
        func result(_ state: PersonCheck.State, verified: Bool, list: SignedDeviceList? = nil, matched: Bytes32? = nil, key: Bytes32? = nil) -> PersonCheck {
            staged = [token: StagedCheck(
                account: account, handle: found.handle, list: list, k: k, scanned: scanned, state: state, verified: verified, matched: matched, key: key
            )]
            return PersonCheck(friend: found, verified: verified, state: state, token: token)
        }
        if found.isBlocked { return result(.blocked, verified: false) }

        guard let pinned = await pin(of: account) else {
            // Not a contact: the list is staged in memory, nothing is pinned by a check.
            let answer: Wire.DevicesResponse
            do {
                answer = try await authed { token throws(APIError) in
                    try await self.api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
                }
            } catch { throw surfaced(error) }
            if answer.deleted { throw MessagesError.notFound }
            guard let list = try? answer.list?.parsed(), list.list.accountID == account, list.isSignedByOwnKey else {
                return result(.notReady, verified: false)
            }
            noteOffered(account, answer.devices ?? [])
            let fingerprint = SafetyNumber.codeFingerprint(accountKey: list.list.accountKey)
            if let k, k != fingerprint { return result(.mismatch, verified: false) }
            return result(.new, verified: scanned && k != nil, list: list)
        }

        // A contact: the protocol's own list fetch runs first, so a new server key has already
        // made the contact `changed` with a candidate.
        _ = pinned
        do {
            let answer = try await refreshDevices(account)
            if answer.deleted { throw MessagesError.notFound }
        } catch let error as APIError { throw surfaced(error) }
        guard let t = trust[account] else { return result(.notReady, verified: false) }
        let pinFP = SafetyNumber.codeFingerprint(accountKey: t.pinnedKey)
        if t.state == .changed, let candidate = t.candidate {
            let candidateKey = candidate.head.list.accountKey
            if t.canSettleByKey {
                // Identity changed: only a code that shows the key it asks about settles it.
                guard let k, k == SafetyNumber.codeFingerprint(accountKey: candidateKey) else { return result(.mismatch, verified: false) }
                return result(.identityChanged, verified: scanned, matched: candidate.head.listHash, key: candidateKey)
            }
            // The same key with another device list: the key matches, the list choice stays
            // with the conversation's Accept.
            guard let k, k == pinFP else { return result(.mismatch, verified: false) }
            return result(.devicesChanged, verified: false)
        }
        if let k, k != pinFP { return result(.mismatch, verified: false) }
        return result(.contact, verified: t.state == .verified || (scanned && k != nil), matched: t.pinnedKey)
    }

    func add(_ check: PersonCheck, n: String?) async throws -> String {
        try await withSession {
            try await add(check, n: n, nearby: false)
        }
    }

    func addFromNearby(_ check: PersonCheck, meetCode: String) async throws -> String {
        try await withSession {
            try await add(check, n: meetCode, nearby: true)
        }
    }

    /// - Parameter nearby: Add from People Nearby: `n` is the person's meet code, sent as `met`
    ///   like a scanned code's number, so their phone shows the add live.
    private func add(_ check: PersonCheck, n: String?, nearby: Bool) async throws -> String {
        guard let stagedCheck = staged[check.token], let own, let s = scope, let store = s.store, s.addsUnderWay.insert(check.token).inserted else {
            throw MessagesError.notAllowed
        }
        defer { _ = s.addsUnderWay.remove(check.token) }
        let account = stagedCheck.account
        let now = nowMs
        // The fence: blocked since the check, or a pin that changed under it, ends the attempt.
        let blocked = (try? await store.read { db in try db.int("SELECT 1 FROM block WHERE account_id = ?", [account.uuidString]) } ?? nil) != nil
        guard !blocked else { throw MessagesError.notAllowed }
        // The pin, the check's date and the account's choice in one write. One the store refused
        // changed nothing: the Add says it failed, and the same check can be added again.
        func decide(_ event: TrustEvent) async throws {
            let answer = await settleTrust([TrustItem(account: account, event: event)])[0]
            let decision: TrustDecision
            do { decision = try answer.get() } catch { throw surfaced(error) }
            // An Accept with nothing left to accept was settled meanwhile: the screen checks again.
            var isSettled = false
            if case .accept = event { isSettled = !decision.tookChange }
            guard decision.pin != nil, !decision.isStale, !isSettled else {
                staged[check.token] = nil
                throw MessagesError.notAllowed
            }
            if decision.tookChange { await afterAccept(account) }
        }
        switch stagedCheck.state {
        case .new:
            guard let list = stagedCheck.list else { throw MessagesError.notAllowed }
            // A pin that arrived since the check (their message request landed, a list refresh): Add
            // goes on only while it holds the very key that was checked, as for a contact.
            try await decide(
                stagedCheck.verified
                    ? .code(key: list.list.accountKey, list: list, shown: nil) : .add(list, evidence: .init())
            )
        case .contact:
            // The seal is for the key that was checked: a key that changed since ends the attempt,
            // and the screen checks again.
            if stagedCheck.verified {
                guard let key = stagedCheck.matched else { throw MessagesError.notAllowed }
                if stagedCheck.scanned, stagedCheck.k != nil {
                    try await decide(.code(key: key, list: nil, shown: nil))
                } else if await pin(of: account).map({ $0.state == .changed || $0.pinnedKey != key }) ?? true {
                    // Verified before, and no code was matched now: nothing new to write.
                    staged[check.token] = nil
                    throw MessagesError.notAllowed
                }
            }
        case .identityChanged:
            // Accept takes exactly the candidate the code matched, never a later one.
            guard let shown = stagedCheck.matched, let key = stagedCheck.key else { throw MessagesError.notAllowed }
            try await decide(
                stagedCheck.verified ? .code(key: key, list: nil, shown: shown) : .accept(shown: shown)
            )
            // Accepted: when what follows fails, the same check goes on as one of a contact.
            staged[check.token]?.state = .contact
            staged[check.token]?.matched = key
        case .devicesChanged:
            break
        case .mismatch, .notReady, .blocked:
            throw MessagesError.notAllowed
        }
        let hasNone = (try? await store.read { db in
            try db.conversationRowID(Identifiers.dmConversationID(own.account, account))
        } ?? nil) == nil
        let isNew = stagedCheck.isNew ?? hasNone
        staged[check.token]?.isNew = isNew
        let conversation = try await createDM(with: account, asksFirst: stagedCheck.state == .new)
        // `met`: a scan sends back the code's number (share-profile §5.4), an Add from People
        // Nearby the person's meet code. Any other Add that made the DM sends one too, with a
        // fresh number no phone shows, so the other side's request carries its one message
        // (add-friends-redesign §3.2); a `met` renders as nothing and never notifies. Only where
        // a message bundle is allowed now: a DM this Add just made, or one the other side accepted.
        let givenN = (stagedCheck.scanned || nearby) && n?.utf8.count == 22 ? n : nil
        let metN = givenN ?? (stagedCheck.state == .new && isNew ? Base64URL.encode(Crypto.random32().prefix(16)) : nil)
        if let n = metN {
            // Its failure fails the Add (a request that never left must not read as Requested).
            try await store.write { db in
                guard let row = try Row.fetchOne(db, sql: "SELECT id, outgoing_request FROM conversation WHERE server_id = ?", arguments: [conversation.uuidString]),
                      isNew || (row["outgoing_request"] as Int64) == 0
                else { return }
                let content = OutboxContent(body: BodyEncoder.met(n: n), envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone)
                try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row["id"], messageID: nil, nowMs: now, in: db)
            }
            wakeOutbox()
        }
        // Done: until here a failure leaves the check, so Try Again can go on with it.
        staged[check.token] = nil
        // Already friends both ways (they had asked, or accepted this account before): the name
        // goes now. A request still unanswered waits for their accept (`sendProfileIfNeeded`).
        await sendProfileIfNeeded(conversation)
        return conversation.uuidString
    }

    func makeCodeNonce() async -> String {
        await withSession(orElse: "") {
            let n = Base64URL.encode(Crypto.random32().prefix(16))
            let now = ContinuousClock.now
            liveCodes.removeAll { now - $0.issued > .seconds(FixedChoices.messagesCodeLife) }
            liveCodes.append((n, now))
            if liveCodes.count > FixedChoices.messagesCodesMax { liveCodes.removeFirst(liveCodes.count - FixedChoices.messagesCodesMax) }
            return n
        }
    }

    nonisolated func scans() -> AsyncStream<CodeScan> {
        AsyncStream { continuation in
            let key = UUID()
            listeners.withLock { $0.scans[key] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.listeners.withLock { $0.scans[key] = nil }
            }
        }
    }

    /// The account ids of people who accept this account's requests, as they do.
    nonisolated func accepts() -> AsyncStream<String> {
        AsyncStream { continuation in
            let key = UUID()
            listeners.withLock { $0.accepts[key] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.listeners.withLock { $0.accepts[key] = nil }
            }
        }
    }

    /// Whether the person accepted this account's DM, as the server says: true, false (their side
    /// is still a request), or nil (no DM, or no answer). A DM this account started shows as a
    /// friend here before the other side accepts; People Nearby asks so it never says "Friends" early.
    func peerAccepted(accountID: String) async -> Bool? {
        await withSession(orElse: nil) {
            guard let own, let account = ID16(uuidString: accountID) else { return nil }
            let conversation = Identifiers.dmConversationID(own.account, account)
            guard let info: Wire.ConversationResponse = try? await authed({ token throws(APIError) in
                try await self.api.call("GET", "/v1/conversations/\(conversation.uuidString)", token: token)
            }), let member = info.members.first(where: { $0.accountID == account }) else { return nil }
            guard member.state == .accepted, info.id == conversation else { return false }
            // "Accepted" is the server's word: their device's statement, their own create commit or
            // a message of theirs proves it; the bare state counts only before the cut-over.
            switch await judgeAccept(member.proof, conversation: conversation, peer: account) {
            case .proven: return true
            case .refused: return false
            case .bare:
                if await acceptProved(conversation) { return true }
                return !acceptNeedsProof()
            }
        }
    }

    func allowNearbyMeetCode(_ code: String) async {
        await withSession(orElse: ()) {
            let now = ContinuousClock.now
            nearbyCodes.removeAll { $0.n == code || now - $0.issued > .seconds(FixedChoices.nearbyCodeLife) }
            nearbyCodes.append((code, now))
            if nearbyCodes.count > FixedChoices.messagesCodesMax { nearbyCodes.removeFirst(nearbyCodes.count - FixedChoices.messagesCodesMax) }
        }
    }

    /// A `met` arrived: a live code is consumed once and the code view is told; a People Nearby
    /// meet code stays (others nearby may add this phone too) and People Nearby is told.
    func noteScan(n: String, from account: ID16, conversation: ID16) async {
        let now = ContinuousClock.now
        let via: CodeScan.Via
        if let index = liveCodes.firstIndex(where: { $0.n == n && now - $0.issued <= .seconds(FixedChoices.messagesCodeLife) }) {
            liveCodes.remove(at: index)
            via = .code
        } else if nearbyCodes.contains(where: { $0.n == n && now - $0.issued <= .seconds(FixedChoices.nearbyCodeLife) }) {
            via = .nearby
        } else {
            return
        }
        // Only in the DM between the two: Add sends `met` nowhere else, and a `met` in a group
        // must never show its sender with an Accept that would accept the group.
        guard let own, conversation == Identifiers.dmConversationID(own.account, account) else { return }
        let from = await friend(account)
        guard !from.isBlocked, let store else { return }
        var isRequest = (try? await store.read { db in
            try db.int("SELECT 1 FROM conversation WHERE server_id = ? AND state = 1", [conversation.uuidString])
        } ?? nil) != nil
        if !isRequest, via == .nearby {
            // The DM can land here before its first message made it a request at the server
            // (both members start accepted; the first bundle makes the other a request), and a
            // stored conversation never turns back into a request. The server says.
            let info: Wire.ConversationResponse? = try? await authed { token throws(APIError) in
                try await self.api.call("GET", "/v1/conversations/\(conversation.uuidString)", token: token)
            }
            isRequest = info?.members.first { $0.accountID == own.account }?.state == .request
        }
        guard scope != nil else { return }
        let scan = CodeScan(n: n, from: from, requestID: isRequest ? conversation.uuidString : nil, via: via)
        let targets = listeners.withLock { $0.scans }
        for c in targets.values { c.yield(scan) }
    }

    // MARK: Reports (protocol §12, moderation §5.1, storage `report_outbox`)

    func report(
        conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String],
        contextMessageIDs: [String], seenThroughSeq: Int64?, profile: ReportedProfile? = nil, answers: [ReportedAnswer] = []
    ) async throws -> Bool {
        try await withSession {
            try await performReport(
                conversationID: conversationID, category: category, note: note, reportedAccountIDs: reportedAccountIDs,
                chosenMessageIDs: chosenMessageIDs, contextMessageIDs: contextMessageIDs, seenThroughSeq: seenThroughSeq, profile: profile, answers: answers
            )
        }
    }

    private func performReport(
        conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String],
        contextMessageIDs: [String], seenThroughSeq: Int64?, profile: ReportedProfile?, answers: [ReportedAnswer]
    ) async throws -> Bool {
        // A person from People Nearby with no conversation is reported by their profile alone,
        // under the nil conversation id (moderation §5.1).
        let conversationID = conversationID.isEmpty && profile != nil ? "00000000-0000-0000-0000-000000000000" : conversationID
        guard let store, let own, let deviceKey, let conversation = ID16(uuidString: conversationID) else { throw MessagesError.notSignedIn }
        let now = nowMs
        typealias Evidence = ReportEvidence
        // Plain Team's answers: only in its own chat, in a report about it alone.
        var answered = [String: (position: Int64, items: [Evidence])]()
        if !answers.isEmpty {
            guard let team = config.plainTeam, reportedAccountIDs.compactMap(ID16.init(uuidString:)) == [team], await isPlainTeamDM(conversation) else {
                throw MessagesError.notAllowed
            }
            for answer in answers {
                guard let item = Self.answerEvidence(answer, team: team, conversation: conversation, own: own, key: deviceKey) else { continue }
                answered[answer.id.lowercased()] = (Int64(answer.shownAt.timeIntervalSince1970 * 1000), [item])
            }
        }
        let shownAnswers = answered
        // Each message's evidence the reporter saw: the original envelope and every edit applied
        // to it up to the snapshot, in `seq` order.
        let limit = seenThroughSeq ?? Int64.max
        let gathered = try await store.read { db -> (chosen: [(position: Int64, items: [Evidence])], context: [(position: Int64, items: [Evidence])])? in
            // A hidden message is never sent, chosen or nearby (docs/state-rules.md, "Messages:
            // hidden messages"), judged here against the store, whatever the sheet showed.
            let hidesMedia = (try db.int("SELECT hides_media FROM conversation WHERE server_id = ?", [conversation.uuidString]) ?? 0) == 1
            let marked = try String.fetchSet(db, sql: "SELECT message FROM hidden_mark WHERE conversation = ?", arguments: [conversation.uuidString])
            func evidence(_ id: String) throws -> (Int64, [Evidence])? {
                if let answer = shownAnswers[id.lowercased()] { return answer }
                // Someone's reaction: its own envelope, at its message's place.
                if let reaction = ReportedReactionID.parse(id) {
                    guard let found = try Self.reactionForReport(reaction, conversation: conversation, through: limit, nowMs: Int64(now), in: db),
                          !marked.contains(found.messageClient),
                          let (h, rest) = SignedBlob.decode(found.evidence), let (body, sig) = SignedBlob.decode(rest)
                    else { return nil }
                    return (found.position, [Evidence(header: h, body: body, sig: sig)])
                }
                guard let ref = try Self.messageRefForReport(id, conversation: conversation, in: db) else { return nil }
                if let client = ID16(uuidString: id), marked.contains(client.uuidString) { return nil }
                if hidesMedia, let kind = try db.int("SELECT kind FROM message WHERE id = ?", [ref.rowID]), Self.mediaKind(kind) { return nil }
                let rows = try Data.fetchAll(
                    db, sql: "SELECT evidence FROM message_evidence WHERE message_id = ? AND seq <= ? ORDER BY seq", arguments: [ref.rowID, limit]
                )
                let items = rows.compactMap { blob -> Evidence? in
                    guard let (h, rest) = SignedBlob.decode(blob), let (body, sig) = SignedBlob.decode(rest) else { return nil }
                    return Evidence(header: h, body: body, sig: sig)
                }
                // Beside answers, which have no place in the thread's order, a message goes by its time.
                if !shownAnswers.isEmpty, let sent = try db.int("SELECT sent_at FROM message WHERE id = ?", [ref.rowID]) { return (sent, items) }
                return (ref.position, items)
            }
            var chosen = [(position: Int64, items: [Evidence])]()
            for id in chosenMessageIDs {
                // A chosen message without evidence cannot be reported (older than 30 days).
                guard let (position, items) = try evidence(id), !items.isEmpty else { return nil }
                chosen.append((position, items))
            }
            var context = [(position: Int64, items: [Evidence])]()
            for id in contextMessageIDs where !chosenMessageIDs.contains(id) {
                if let (position, items) = try evidence(id), !items.isEmpty { context.append((position, items)) }
            }
            return (chosen, context)
        }
        // A profile is evidence of its own; anything else needs a chosen message.
        guard let gathered, !gathered.chosen.isEmpty || profile != nil else { throw MessagesError.notFound }
        // Moderation §5.1: at most 10 chosen items, 40 context, 50 in all, counted on the items
        // actually built (an edit is an item of its own).
        let chosenItems = gathered.chosen.flatMap(\.items)
        guard chosenItems.count <= 10 else { throw MessagesError.tooLong }
        let chosenPositions = gathered.chosen.map(\.position)
        // The context farthest from any chosen message goes first.
        var context = gathered.context.sorted { a, b in
            let da = chosenPositions.map { abs($0 - a.position) }.min() ?? 0
            let db = chosenPositions.map { abs($0 - b.position) }.min() ?? 0
            return da < db
        }
        let room = min(40, 50 - chosenItems.count)
        while context.reduce(0, { $0 + $1.items.count }) > room { context.removeLast() }
        context.sort { $0.position < $1.position }

        var wireItems = [Wire.ReportRequest.Item](), manifestItems = [ReportManifest.Item]()
        for (role, list) in [(ReportManifest.ItemRole.chosen, chosenItems), (.context, context.flatMap(\.items))] {
            for e in list {
                wireItems.append(.init(role: role == .chosen ? .chosen : .context, header: e.header, body: e.body, sig: e.sig))
                manifestItems.append(.init(role: role, itemHash: ReportManifest.itemHash(header: e.header, body: e.body, sig: e.sig)))
            }
        }
        let reported = reportedAccountIDs.compactMap(ID16.init(uuidString:))
        let reportID = Identifiers.makeClientID(nowMs: now)
        let manifest: ReportManifest
        let request: Wire.ReportRequest
        let bytes: Data
        do {
            manifest = try ReportManifest(
                reportID: reportID, reporterAccount: own.account, reporterDevice: own.device, conversationID: conversation,
                category: UInt8(clamping: category), note: note, reportedAccounts: reported, items: manifestItems, profile: profile,
                createdAt: now
            )
            request = Wire.ReportRequest(
                reportID: reportID, conversationID: conversation, category: manifest.category, note: manifest.note,
                reportedAccountIDs: manifest.reportedAccounts, items: wireItems, profile: profile, createdAt: now,
                manifestSig: try deviceKey.signing.sign(manifest.encoded())
            )
            bytes = try Wire.encode(request)
        } catch { throw MessagesError.notAllowed }
        // Stored before it is sent: it holds the evidence itself, so the 30-day expiry cannot empty it.
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO report_outbox (report_id, request, next_attempt_at, created_at) VALUES (?, ?, ?, ?)",
                arguments: [reportID.bytes, bytes, Int64(now), Int64(now)]
            )
        }
        return try await postReport(reportID, bytes, throwing: true)
    }

    struct ReportEvidence: Sendable {
        let header: Data
        let body: Data
        let sig: Data
    }

    /// The item of one of Plain Team's answers (protocol §12): the envelope it came in, when it is
    /// kept and holds the very words the sheet showed; otherwise a `team_shown` item, signed by
    /// this device alone, which the moderator reads as what this app showed, never as proof.
    private nonisolated static func answerEvidence(
        _ answer: ReportedAnswer, team: ID16, conversation: ID16, own: OwnIdentity, key: DeviceKey
    ) -> ReportEvidence? {
        guard !answer.text.isEmpty else { return nil }
        if let blob = answer.evidence, let (h, rest) = SignedBlob.decode(blob), let (body, sig) = SignedBlob.decode(rest) {
            var reader = ByteReader(h)
            if let header = try? EnvelopeHeader(reading: &reader), (try? reader.finish()) != nil, header.senderAccount == team,
               header.recipientAccount == own.account, header.conversationID == conversation, header.envelopeClass == .control,
               let sent = TeamAnswer.parse(body), sent.kind != TeamAnswer.consentKind, sent.text == answer.text, sent.ai == answer.ai {
                return ReportEvidence(header: h, body: body, sig: sig)
            }
        }
        let body = answer.shownBody
        let at = UInt64(max(0, answer.shownAt.timeIntervalSince1970) * 1000)
        let header = EnvelopeHeader(
            envelopeClass: .control, notify: .none, conversationID: conversation, membershipVersion: 0, membershipHash: .zero,
            senderAccount: own.account, senderDevice: own.device, recipientAccount: own.account, recipientDevice: own.device, prekeyID: .zero,
            clientID: Identifiers.makeClientID(nowMs: at), senderTs: at, reply: nil, bodyLen: UInt32(body.count), bodyHash: Crypto.sha256(body)
        ).encoded()
        guard let sig = try? key.signing.sign(ReportedAnswer.signedBytes(header: header)) else { return nil }
        return ReportEvidence(header: header, body: body, sig: sig)
    }

    /// Sends one stored report. True: the server has it (or refused it for good) and the row is gone.
    @discardableResult
    private func postReport(_ id: ID16, _ bytes: Data, throwing: Bool) async throws -> Bool {
        guard let store, let token else { return false }
        // One sender per report: a flush that read the row while the sheet's own send is out
        // leaves it to the sheet (review package 4).
        guard reportsInFlight.insert(id).inserted else { return false }
        defer { reportsInFlight.remove(id) }
        func remove() async {
            // Lost, the report goes again with the next flush (its id is the same).
            await store.attempt("messages.reportSent") { db -> Void in try db.execute(sql: "DELETE FROM report_outbox WHERE report_id = ?", arguments: [id.bytes]) }
        }
        do {
            try await api.send(api.request("POST", "/v1/reports", token: token, body: bytes))
            await remove()
            return true
        } catch {
            if error.isUnknownOutcome { return false }
            handleSessionError(error, token: token)
            switch error.code ?? "" {
            case "rate_limited" where throwing, "quota" where throwing:
                // Sent from the sheet: it says the report did not go ("You can send more reports
                // tomorrow"), so it is not kept to go later behind the reporter's back.
                await remove()
                throw error.public_
            case "rate_limited", "quota":
                // A queued report sent by itself waits in the outbox for the server's time
                // (moderation 12).
                if case .http(_, _, _, let retry) = error {
                    let at = nowMs + UInt64((retry ?? 3600) * 1000)
                    await store.attempt("messages.reportLater") { db -> Void in
                        try db.execute(sql: "UPDATE report_outbox SET next_attempt_at = ?, attempts = attempts + 1 WHERE report_id = ?", arguments: [Int64(at), id.bytes])
                    }
                }
                if throwing { throw error.public_ }
                return false
            case "report_conflict":
                await remove()
                return true
            case "account_banned", "session_invalid":
                if throwing { throw error.public_ }
                return false
            default:
                // A 400 or 413 is a bug: logged, and the row goes (storage `report_outbox`).
                Self.log.error("report refused: \(Self.publicCode(error.code), privacy: .public)")
                await remove()
                if throwing { throw error.public_ }
                return true
            }
        }
    }

    /// Reports that waited offline go out when the loops start and each time the stream
    /// connects again (a report made offline goes once the network is back, not at the next
    /// launch). One run at a time.
    func flushReports() async {
        guard let store, !flushingReports else { return }
        flushingReports = true
        defer { flushingReports = false }
        let now = nowMs
        let due = (try? await store.read { db in
            try Row.fetchAll(db, sql: "SELECT report_id, request FROM report_outbox WHERE next_attempt_at <= ? ORDER BY created_at", arguments: [Int64(now)])
                .map { ($0["report_id"] as Data, $0["request"] as Data) }
        }) ?? []
        for (id, bytes) in due {
            guard let id = ID16(id) else { continue }
            // Still waiting? The sheet's own send may have finished with it since the read
            // (sent, or refused for the day and dropped).
            let waiting = (try? await store.read { db in
                try Row.fetchOne(db, sql: "SELECT 1 FROM report_outbox WHERE report_id = ?", arguments: [id.bytes]) != nil
            }) ?? false
            guard waiting else { continue }
            _ = try? await postReport(id, bytes, throwing: false)
        }
    }

    /// The group lines (a new name or photo) of `conversationID` whose signed envelope this device
    /// keeps for a report: someone else's, under 30 days. Lines from before the envelope was kept
    /// are not among them. Ids as `MessageItem.id`.
    func reportableNoticeIDs(in conversationID: String) async -> Set<String> {
        await withSession(orElse: []) {
            guard let store, let own, let conversation = ID16(uuidString: conversationID) else { return [] }
            let now = Int64(nowMs)
            let rows = try? await store.read { db -> [Data] in
                guard let row = try db.conversationRowID(conversation) else { return [] }
                return try Data.fetchAll(
                    db,
                    sql: """
                        SELECT m.client_id FROM message m JOIN contact c ON c.id = m.author_id
                        WHERE m.conversation_id = ? AND m.kind = ? AND c.account_id != ?
                          AND EXISTS (SELECT 1 FROM message_evidence e WHERE e.message_id = m.id AND e.keep_until > ?)
                        """,
                    arguments: [row, StoredMessageKind.system.rawValue, own.account.uuidString, now]
                )
            }
            return Set((rows ?? []).compactMap { ID16(blob: $0)?.uuidString })
        }
    }

    /// When someone's current reaction on a message was sent, if a report could send it (still
    /// the emoji shown, its envelope kept, under 30 days, the message not hidden by Hide). Nil
    /// otherwise.
    func reportableReaction(_ reaction: ReportedReactionID.Parts, conversationID: String) async -> Date? {
        await withSession(orElse: nil) {
            guard let store, let conversation = ID16(uuidString: conversationID) else { return nil }
            let now = Int64(nowMs)
            let found = try? await store.read { db -> (sentAt: Int64, hidden: Bool)? in
                guard let found = try Self.reactionForReport(reaction, conversation: conversation, through: .max, nowMs: now, in: db)
                else { return nil }
                let hidden = try db.int(
                    "SELECT 1 FROM hidden_mark WHERE conversation = ? AND message = ?", [conversation.uuidString, found.messageClient]
                ) != nil
                return (found.sentAt, hidden)
            }
            guard let found = found ?? nil, !found.hidden else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(found.sentAt) / 1000)
        }
    }

    /// Someone's current reaction on a message of `conversation`, with the envelope kept for a
    /// report: still the emoji the sheet showed, not removed, not this account's own (it keeps
    /// none), inside 30 days, at or below `through` (the sheet's snapshot). The message is named
    /// by its client id and its author (client ids are unique per sender).
    nonisolated static func reactionForReport(
        _ reaction: ReportedReactionID.Parts, conversation: ID16, through: Int64, nowMs: Int64, in db: Database
    ) throws -> (evidence: Data, position: Int64, sentAt: Int64, messageClient: String)? {
        guard let client = ID16(uuidString: reaction.messageID), let author = ID16(uuidString: reaction.authorID),
              let account = ID16(uuidString: reaction.reactorID), let row = try db.conversationRowID(conversation),
              let r = try Row.fetchOne(
                db,
                sql: """
                    SELECT r.evidence, r.sent_at, m.sort_key FROM reaction r
                    JOIN message m ON m.id = r.message_id JOIN contact c ON c.id = r.reactor_id
                    JOIN contact a ON a.id = m.author_id
                    WHERE m.conversation_id = ? AND m.client_id = ? AND a.account_id = ? AND c.account_id = ? AND r.emoji = ?
                      AND r.evidence IS NOT NULL AND r.keep_until > ? AND r.seq <= ?
                    """,
                arguments: [row, client.bytes, author.uuidString, account.uuidString, reaction.emoji, nowMs, through]
              )
        else { return nil }
        return (r["evidence"], r["sort_key"], r["sent_at"], client.uuidString)
    }

    private nonisolated static func messageRefForReport(_ messageID: String, conversation: ID16, in db: Database) throws -> (rowID: Int64, position: Int64)? {
        guard let client = ID16(uuidString: messageID), let row = try db.conversationRowID(conversation),
              let r = try Row.fetchOne(db, sql: "SELECT id, sort_key FROM message WHERE conversation_id = ? AND client_id = ? ORDER BY id LIMIT 1", arguments: [row, client.bytes])
        else { return nil }
        return (r["id"], r["sort_key"])
    }

    // MARK: Card pictures (api §9, protocol §9 "Attachment encryption")

    /// The same folder as `attachmentsFolder()`, which every read joins file names to: an
    /// in-memory store (test isolation) keeps card pictures in its scratch folder too, rather
    /// than none at all.
    func attachmentsDirectory() -> URL? { attachmentsFolder() }

    nonisolated static func pixelSize(_ jpeg: Data) -> (w: Int, h: Int)? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, w > 0, h > 0
        else { return nil }
        return (w, h)
    }

    /// The inline stand-in: a tiny JPEG, at most the protocol's 2,048 bytes.
    nonisolated static func thumb(_ jpeg: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: FixedChoices.messagesCardThumbPixels,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.5] as CFDictionary)
        guard CGImageDestinationFinalize(destination), out.length <= 2048 else { return nil }
        return out as Data
    }

    /// Encrypts and uploads a card's picture, keeps the plain file for this device's own
    /// bubble, and returns the attachment ref's JSON members for the body. Nil: the card goes
    /// without its picture.
    func uploadCardImage(_ jpeg: Data, conversation: ID16, messageID: Int64, client: ID16) async -> Data? {
        guard let s = scope, let startStore = s.store, let token = s.token, let size = Self.pixelSize(jpeg) else { return nil }
        let key = s.key
        let up: Uploaded
        do {
            up = try await uploadSealed(jpeg, conversation: conversation, kind: .cardImage, replying: true)
        } catch {
            handleBestEffortSessionError(error, session: key, token: token)
            return nil
        }
        guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return nil }
        let file = saveCardImage(jpeg, id: up.id)
        let now = nowMs
        // Lost, this device's own bubble shows the card without its picture; the card that goes
        // carries the ref either way.
        let kept = await writeStore.attempt("messages.ownCardPicture") { db -> Bool in
            // Still the message it went up for: its row number may have gone to a later message
            // (an Undo Send during the upload).
            guard try db.int("SELECT 1 FROM message WHERE id = ? AND client_id = ?", [messageID, client.bytes]) != nil else { return false }
            try Self.insertCardImage(up, w: size.w, h: size.h, fileName: file, messageID: messageID, nowMs: now, in: db)
            return true
        }
        // No row names the saved file: it goes now, not at a sweep a minute later.
        if kept == false, let file, let directory = attachmentsDirectory() { try? FileManager.default.removeItem(at: directory.appending(path: file)) }
        return up.ref(w: size.w, h: size.h, thumb: Self.thumb(jpeg))
    }

    /// A card picture that is on the server, kept as a file for this device's own bubble. The
    /// file's name, or nil when there is no folder or it could not be written.
    func saveCardImage(_ jpeg: Data, id: ID16) -> String? {
        guard scope != nil, let directory = attachmentsDirectory() else { return nil }
        let file = id.uuidString + ".jpg"
        return (try? jpeg.write(to: directory.appending(path: file), options: .atomic)) != nil ? file : nil
    }

    /// The outgoing row of a card picture that is on the server (this device's upload, or the
    /// Share extension's for a card it sealed).
    nonisolated static func insertCardImage(_ up: Uploaded, w: Int, h: Int, fileName: String?, messageID: Int64, nowMs: UInt64, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO attachment (message_id, server_id, kind, direction, byte_size, sha256, key, mime, width, height, state, file_name, expires_at, updated_at)
                VALUES (?, ?, 2, 1, ?, ?, ?, 'image/jpeg', ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                messageID, up.id.uuidString, up.sealedSize, up.sha256.raw, up.key, w, h, fileName == nil ? 5 : 2, fileName,
                Int64(up.expiresAt), Int64(nowMs),
            ]
        )
    }

    /// One attachment, sealed under a fresh key and uploaded (api §9, protocol §9 "Attachment
    /// encryption"): reserve, PUT to the signed URL, finalize. Throws the server's refusal
    /// (`request_pending`, `quota`) or the transport's failure.
    struct Uploaded: Sendable {
        let id: ID16
        let key: Data
        let sha256: Bytes32
        let sealedSize: Int
        let expiresAt: UInt64

        /// The attachment ref's JSON (protocol §9 "Attachment ref") for a JPEG of `w` by `h`.
        func ref(w: Int, h: Int, thumb: Data? = nil, type: String = "image/jpeg") -> Data? {
            var ref: [String: Any] = [
                "id": id.uuidString, "key": Base64URL.encode(key), "sha256": Base64URL.encode(sha256.raw),
                "size": NSNumber(value: sealedSize), "type": type, "w": NSNumber(value: w), "h": NSNumber(value: h),
                "expires_at": NSNumber(value: expiresAt),
            ]
            if let thumb { ref["thumb"] = thumb.base64EncodedString() }
            return try? JSONSerialization.data(withJSONObject: ref, options: [.sortedKeys])
        }
    }

    /// Reserves an attachment (api §9). A request takes no attachments (403 `request_pending`),
    /// the server's own refusal while this account's membership is a request too. A reply's
    /// photos, files and card picture (`replying`) in a DM this account was asked in (the reply
    /// made it active here, `replyAccepts`; this device has not asked the other side) accept the
    /// request first, as a text reply's bundle does (api §8, OQ-55), and reserve once more. The
    /// accept is safe to repeat, so a kill anywhere before the reserve repeats it at the next try.
    /// Still `request_pending` after it: the other side has not accepted, and the caller holds.
    func reserveAttachment(_ body: Wire.AttachmentReserveRequest, token: String, replying: Bool) async throws(APIError) -> Wire.AttachmentReserveResponse {
        do {
            return try await api.call("POST", "/v1/attachments", token: token, body: body, idempotencyKey: Identifiers.makeClientID(nowMs: nowMs).uuidString)
        } catch {
            guard replying, case .http(_, "request_pending", _, _) = error, let store else { throw error }
            let conversation = body.conversationID
            let asked = (try? await store.read { db in
                try db.int("SELECT 1 FROM conversation WHERE server_id = ? AND kind = 0 AND state = 0 AND outgoing_request = 0", [conversation.uuidString]) != nil
            }) ?? false
            guard asked else { throw error }
            let answer = try await postAccept(conversation, token: token)
            await finishAccept(conversation, owed: answer.mark.map { ($0, answer.held) })
            return try await api.call("POST", "/v1/attachments", token: token, body: body, idempotencyKey: Identifiers.makeClientID(nowMs: nowMs).uuidString)
        }
    }

    /// `replying`: the object belongs to a message this account sends (a card's picture), so a
    /// DM request this account was asked in is accepted first (`reserveAttachment`). A profile
    /// photo is not a reply and never accepts.
    func uploadSealed(_ plain: Data, conversation: ID16, kind: Wire.AttachmentReserveRequest.Kind, replying: Bool = false) async throws -> Uploaded {
        guard let token else { throw APIError.noLocalToken }
        let key = Crypto.random32()
        let sealed = try AttachmentCipher.seal(plain, key: key)
        let hash = Crypto.sha256(sealed)
        let reserved = try await reserveAttachment(
            Wire.AttachmentReserveRequest(conversationID: conversation, size: UInt64(sealed.count), sha256: hash, kind: kind),
            token: token, replying: replying
        )
        guard let url = URL(string: reserved.upload.url) else { throw APIError.transport }
        var put = URLRequest(url: url)
        put.httpMethod = reserved.upload.method
        for (name, value) in reserved.upload.headers { put.setValue(value, forHTTPHeaderField: name) }
        put.httpBody = sealed
        let (_, response) = try await config.transport.data(for: put)
        guard (200..<300).contains(response.statusCode) else { throw APIError.transport }
        let final: Wire.AttachmentFinalizeResponse = try await api.call(
            "POST", "/v1/attachments/\(reserved.attachmentID.uuidString)/finalize", token: token
        )
        return Uploaded(id: reserved.attachmentID, key: key, sha256: hash, sealedSize: sealed.count, expiresAt: final.expiresAt)
    }

    /// A received card's picture, written as its pending download in the transaction that stores
    /// the message (state 0 `remote`, with the ref's id, key and hash). The queue row is
    /// acknowledged after that commit without waiting for the bytes: the row, not the queue,
    /// carries the picture until it is stored, and the object stays on the server for its 30 days
    /// whatever the acknowledgement (api §9). A quit at any point leaves the row, and the next run
    /// fetches it (`resumeCardImages`). Storage S6.4, MS-052/MS-058.
    nonisolated static func recordCardImage(_ ref: AttachmentRef, messageID: Int64, nowMs: UInt64, in db: Database) throws {
        try db.execute(sql: "DELETE FROM attachment WHERE message_id = ? AND kind = 2", arguments: [messageID])
        try db.execute(
            sql: """
                INSERT INTO attachment (message_id, server_id, kind, direction, byte_size, sha256, key, mime, width, height, state, expires_at, updated_at)
                VALUES (?, ?, 2, 0, ?, ?, ?, ?, ?, ?, 0, ?, ?)
                """,
            arguments: [
                messageID, ref.id.uuidString, Int64(clamping: ref.size), ref.sha256.raw, ref.key, ref.type.rawValue, Int64(clamping: ref.w),
                Int64(clamping: ref.h), Int64(clamping: ref.expiresAt), Int64(nowMs),
            ]
        )
    }

    /// Fetches, checks and opens a received card's picture, off the receive path: the message
    /// is already stored and shown with its stand-in, and its pending row (`recordCardImage`)
    /// names what to fetch.
    nonisolated func fetchCardImage(messageID: Int64, conversation: ID16) {
        Task { await self.downloadCardImage(messageID: messageID, conversation: conversation) }
    }

    /// Card pictures a previous run left waiting (it quit, or the network failed): one try each
    /// per run, off the launch path.
    func resumeCardImages() async {
        guard let s = scope, let store = s.store else { return }
        let key = s.key
        let waiting = (try? await store.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT a.message_id, c.server_id FROM attachment a JOIN message m ON m.id = a.message_id
                      JOIN conversation c ON c.id = m.conversation_id
                    WHERE a.kind = 2 AND a.direction = 0 AND a.state = 0 ORDER BY a.id
                    """
            ).compactMap { r -> (Int64, ID16)? in ID16(uuidString: r["server_id"] as String).map { (r["message_id"] as Int64, $0) } }
        }) ?? []
        guard s.live else { return }
        // One at a time, behind whatever this run receives: a backlog never fetches all at once.
        _ = Self.$bound.withValue(key) {
            Task { for (message, conversation) in waiting { await self.downloadCardImage(messageID: message, conversation: conversation) } }
        }
    }

    /// What one fetch of a card's picture came to.
    enum CardPictureOutcome: Equatable {
        /// Fetched, or settled for good (gone, refused, not a picture): the server id it was for.
        case settled(String)
        /// A passing failure (network, timeout, 429, 5xx) of this server id's picture: tried again
        /// (`scheduleCardImageRetry`).
        case transient(id: String, retryAfter: TimeInterval?)
        /// Nothing waited (fetched already, unsent, its session ended).
        case nothing
    }

    /// `retrying`: a retry's own wake (`scheduleCardImageRetry`); any other caller leaves a
    /// picture whose wait is running to that wait, its one owner.
    private func downloadCardImage(messageID: Int64, conversation: ID16, retrying: Bool = false) async {
        await withSession(orElse: ()) {
            guard let s = scope else { return }
            if !retrying, let entry = s.cardImageRetries[messageID], entry.task != nil {
                // Its wait owns it, unless an edit gave the message another picture since.
                guard let waiting = await waitingCardImageID(messageID), waiting != entry.serverID else { return }
                s.cardImageRetries.removeValue(forKey: messageID)?.task?.cancel()
            }
            guard cardImageLoads.insert(messageID).inserted else { return }
            let outcome = await downloadCardImageOnce(messageID: messageID, conversation: conversation)
            cardImageLoads.remove(messageID)
            guard s.live else { return }
            switch outcome {
            case .transient(let id, let retryAfter):
                scheduleCardImageRetry(messageID: messageID, conversation: conversation, serverID: id, retryAfter: retryAfter)
            case .nothing:
                s.cardImageRetries.removeValue(forKey: messageID)?.task?.cancel()
            case .settled(let fetched):
                s.cardImageRetries.removeValue(forKey: messageID)?.task?.cancel()
                // A card edit gave the message another picture while this one was on its way: it goes now.
                guard let store else { return }
                let newer = (try? await store.read { db in
                    try db.int("SELECT 1 FROM attachment WHERE message_id = ? AND kind = 2 AND direction = 0 AND state = 0 AND server_id != ?", [messageID, fetched])
                }) ?? nil
                if newer != nil { await downloadCardImage(messageID: messageID, conversation: conversation) }
            }
        }
    }

    /// A passing failure: the picture is tried again after the next of
    /// `FixedChoices.messagesCardPictureRetryDelays` (with jitter; a 429's Retry-After if longer),
    /// while Plain is in front. After the last, or in the background, it waits without a timer
    /// for the next connect (the network or Plain back: `retryWaitingCardImages`).
    private func scheduleCardImageRetry(messageID: Int64, conversation: ID16, serverID: String, retryAfter: TimeInterval?) {
        guard let s = scope, s.live else { return }
        // Another picture (an edit) starts with a fresh count.
        var entry = s.cardImageRetries[messageID].flatMap { $0.serverID == serverID ? $0 : nil }
            ?? CardImageRetry(serverID: serverID, attempts: 0, notBeforeMs: 0, task: nil)
        s.cardImageRetries[messageID]?.task?.cancel()
        entry.task = nil
        // The server's own wait is never shortened: jitter moves only Plain's.
        if let retryAfter { entry.notBeforeMs = max(entry.notBeforeMs, nowMs + UInt64(retryAfter * 1000)) }
        let delays = FixedChoices.messagesCardPictureRetryDelays
        guard active, entry.attempts < delays.count else {
            s.cardImageRetries[messageID] = entry
            return
        }
        let jitter = FixedChoices.messagesCardPictureRetryJitter
        let ownWait = delays[entry.attempts] * Double.random(in: (1 - jitter)...(1 + jitter))
        let wait = max(ownWait, retryAfter ?? 0)
        entry.attempts += 1
        let sleep = config.sleep
        let key = s.key
        entry.task = Self.$bound.withValue(key) {
            Task { [weak self] in
                await sleep(wait)
                guard !Task.isCancelled, let self else { return }
                await self.inSession(key) {
                    await self.cardImageRetryWoke(messageID: messageID, conversation: conversation)
                }
            }
        }
        s.cardImageRetries[messageID] = entry
    }

    private func cardImageRetryWoke(messageID: Int64, conversation: ID16) async {
        guard let s = scope, s.live, s.cardImageRetries[messageID] != nil else { return }
        s.cardImageRetries[messageID]?.task = nil
        // Gone to the background meanwhile: the next connect tries it.
        guard active else { return }
        await downloadCardImage(messageID: messageID, conversation: conversation, retrying: true)
    }

    /// At a connect (the network or Plain came back): each picture waiting without a timer is
    /// tried once more; a picture still failing then waits for the next connect.
    func retryWaitingCardImages() async {
        guard let s = scope, s.live, active, !s.cardImageRetries.isEmpty, let store = s.store else { return }
        // A stream's routine reconnects ask at most once a minute (the last retry's own wait).
        let now = nowMs
        let spacing = UInt64((FixedChoices.messagesCardPictureRetryDelays.last ?? 60) * 1000)
        guard now - min(now, s.cardImageConnectTryAt) >= spacing else { return }
        s.cardImageConnectTryAt = now
        let waiting = s.cardImageRetries.filter { $0.value.task == nil && $0.value.notBeforeMs <= now }.map(\.key)
        guard !waiting.isEmpty else { return }
        let rows = (try? await store.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT m.id, c.server_id FROM message m JOIN conversation c ON c.id = m.conversation_id WHERE m.id IN (\(waiting.map { _ in "?" }.joined(separator: ",")))",
                arguments: StatementArguments(waiting)
            ).compactMap { r -> (Int64, ID16)? in ID16(uuidString: r["server_id"] as String).map { (r["id"] as Int64, $0) } }
        }) ?? []
        for (message, conversation) in rows where s.live && active {
            // Claimed by a wait since (a fresh failure): that wait owns it.
            guard s.cardImageRetries[message]?.task == nil else { continue }
            await downloadCardImage(messageID: message, conversation: conversation, retrying: true)
        }
    }

    /// Plain leaves the front: the retries' waits stop (nothing held in the background); the
    /// pictures wait for the next connect.
    func pauseCardImageRetries() {
        guard let s = scope else { return }
        for (message, entry) in s.cardImageRetries where entry.task != nil {
            entry.task?.cancel()
            s.cardImageRetries[message]?.task = nil
        }
    }

    /// The server id of the picture `messageID` waits for, if one does.
    private func waitingCardImageID(_ messageID: Int64) async -> String? {
        guard let store else { return nil }
        return (try? await store.read { db in
            try String.fetchOne(db, sql: "SELECT server_id FROM attachment WHERE message_id = ? AND kind = 2 AND direction = 0 AND state = 0", arguments: [messageID])
        }) ?? nil
    }

    /// Card picture retries armed now (tests).
    var cardImageRetriesArmed: Int { scope?.cardImageRetries.values.filter { $0.task != nil }.count ?? 0 }

    /// One fetch of the waiting picture.
    private func downloadCardImageOnce(messageID: Int64, conversation: ID16) async -> CardPictureOutcome {
        guard let s = scope, let startStore = s.store, let token = s.token else { return .nothing }
        struct Pending { let id: String, key: Data, sha256: Data, size: Int64, expiresAt: Int64 }
        let read = try? await startStore.read { db -> Pending? in
            // Never for an unsent or hidden message: its picture is not fetched (again).
            guard let m = try Row.fetchOne(
                db, sql: "SELECT m.client_id, c.server_id FROM message m JOIN conversation c ON c.id = m.conversation_id WHERE m.id = ? AND m.state != ?",
                arguments: [messageID, StoredMessageState.unsent.rawValue]
            ) else { return nil }
            if let client = ID16(blob: m["client_id"] as Data), let chat = ID16(uuidString: m["server_id"] as String),
               try db.int("SELECT 1 FROM hidden_mark WHERE conversation = ? AND message = ?", [chat.uuidString, client.uuidString]) != nil {
                return nil
            }
            return try Row.fetchOne(
                db, sql: "SELECT server_id, key, sha256, byte_size, expires_at FROM attachment WHERE message_id = ? AND kind = 2 AND direction = 0 AND state = 0",
                arguments: [messageID]
            ).flatMap { r in
                guard let id: String = r["server_id"], let key: Data = r["key"], let sha: Data = r["sha256"] else { return nil }
                return Pending(id: id, key: key, sha256: sha, size: r["byte_size"], expiresAt: r["expires_at"])
            }
        }
        guard s.live, let pending = read ?? nil, let sha256 = Bytes32(pending.sha256) else { return .nothing }
        let now = nowMs
        func record(state: Int64, file: String?) async {
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
            // Lost, the picture is fetched again at the next start (`resumeCardImages`).
            await writeStore.attempt("messages.cardPicture") { db -> Void in
                // A message unsent or deleted while its picture was on its way keeps none: its
                // row is gone or no longer waiting.
                guard try db.int("SELECT 1 FROM message WHERE id = ? AND state != ?", [messageID, StoredMessageState.unsent.rawValue]) != nil else { return }
                try db.execute(
                    // This picture's row only: an edit may have put another in its place.
                    sql: "UPDATE attachment SET state = ?, file_name = ?, updated_at = ? WHERE message_id = ? AND kind = 2 AND direction = 0 AND state = 0 AND server_id = ?",
                    arguments: [state, file, Int64(now), messageID, pending.id]
                )
            }
        }
        // Only a picture of a sane size is fetched (card images are at most 25 MiB encrypted).
        guard pending.size > 0, pending.size <= 25 << 20, pending.expiresAt > Int64(now) else {
            await record(state: 4, file: nil)
            emit(.messagesChanged(conversationID: conversation.uuidString))
            return .settled(pending.id)
        }
        let key = s.key
        // Keep signed object-storage responses separate from authenticated Messages API refusals (C3/A3).
        enum BucketError: Error {
            case transient(retryAfter: TimeInterval?)
            case failed
        }
        do {
            let answer: Wire.AttachmentDownloadResponse = try await api.call("GET", "/v1/attachments/\(pending.id)", token: token)
            guard s.live else { return .nothing }
            guard let url = URL(string: answer.url) else { throw BucketError.transient(retryAfter: nil) }
            // Read no further than the sealed size the card states: a bigger object is refused as
            // it arrives, never downloaded whole first (round 2 security minor).
            let sealed = AttachmentCipher.sealedLength(plaintextLength: Int(pending.size))
            let (object, response) = try await config.transport.data(for: URLRequest(url: url), limit: sealed)
            guard s.live else { return .nothing }
            guard response.statusCode == 200 else {
                guard response.statusCode >= 500 || response.statusCode == 429 else { throw BucketError.failed }
                let wait = (response.value(forHTTPHeaderField: "Retry-After")).flatMap(Double.init).flatMap(MessagesAPI.retryAfter)
                throw BucketError.transient(retryAfter: wait)
            }
            let plain = try AttachmentCipher.open(object, key: pending.key, expectedSize: Int(pending.size), expectedSHA256: sha256)
            // Never trusted as an image until ImageIO reads its size; a picture that does not
            // decode is final (fetching it again gives the same bytes).
            guard Self.pixelSize(plain) != nil else { throw BucketError.failed }
            guard let directory = attachmentsDirectory() else { throw BucketError.transient(retryAfter: nil) }
            let file = pending.id + ".jpg"
            try plain.write(to: directory.appending(path: file), options: .atomic)
            await record(state: 2, file: file)
            await sweepAttachmentFiles()
            guard s.live, let readStore = s.store, startStore.sameLease(readStore) else { return .nothing }
            // A request's card shows its picture in the request's row too, which reads the lists.
            let inRequest = try? await readStore.read { db in
                try db.int(
                    "SELECT 1 FROM message m JOIN conversation c ON c.id = m.conversation_id WHERE m.id = ? AND c.state = ?",
                    [messageID, StoredConversationState.request.rawValue]
                )
            }
            if inRequest != nil { await publishAll() }
        } catch BucketError.transient(let retryAfter) {
            // The stand-in stays and the row keeps waiting: tried again in this run
            // (`scheduleCardImageRetry`), and at the next start (`resumeCardImages`).
            return .transient(id: pending.id, retryAfter: retryAfter)
        } catch BucketError.failed {
            await record(state: 3, file: nil)
        } catch let error as APIError where error.isUnknownOutcome {
            return .transient(id: pending.id, retryAfter: nil)
        } catch let error as APIError where error.status == 429 {
            if case .http(_, _, _, let retryAfter) = error { return .transient(id: pending.id, retryAfter: retryAfter) }
            return .transient(id: pending.id, retryAfter: nil)
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
            // Bigger than the card said: final, never fetched again.
            await record(state: 3, file: nil)
        } catch is URLError {
            // The bucket's fetch had no answer (no network, a timeout): a passing failure.
            return .transient(id: pending.id, retryAfter: nil)
        } catch {
            if handleBestEffortSessionError(error, session: key, token: token) || !s.live { return .nothing }
            await record(state: 3, file: nil)
        }
        guard s.live else { return .nothing }
        emit(.messagesChanged(conversationID: conversation.uuidString))
        return .settled(pending.id)
    }
}
