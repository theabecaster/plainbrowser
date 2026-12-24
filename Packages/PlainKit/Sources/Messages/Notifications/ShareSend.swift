import BrowserCore
import Foundation
import MessagesCore

/// The Share extension's own send (docs/messages-protocol.md §14; docs/decisions.md, "Share sheet:
/// Send sends"): it seals one handoff record against the trust snapshot and posts it, without the
/// app, the database or the account key.
///
/// What it reads: the session file and the trust snapshot (public keys and names, MAC'd), and
/// from the shared Keychain group the snapshot key, the session token and this device's key, all
/// of which the extensions could already read. What it writes: only the record's own folder. It
/// never writes trust: a newer device list that passes the pin's rules is used for this one send
/// and forgotten, and anything it cannot verify sends nothing and leaves the record to the app.
///
/// One sender at a time, by the record's lock (`OpenHandoff`): the app imports a record only once
/// the extension let it go or died. Exactly once, by the stored bundle: it is durable before the
/// first post, and whoever posts next posts those bytes, which the server's dedup key answers.
struct ShareSender: Sendable {
    let files: MessagesSharedFiles
    let secrets: any SecretStore
    let api: MessagesAPI
    var now: @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }
    /// The refusal this sheet heard, kept in memory whatever became of the shared mark.
    var heard = SessionEndLatch()

    /// Why nothing was sealed.
    private enum Refusal: Error {
        case failed(ShareFailure)
        /// The server refused the session itself: `session_invalid` or `account_banned`.
        case ended(MessagesSessionFile.Ended)
    }

    /// The session's end in a server's answer: the codes that refuse the session, not the send.
    static func ended(by code: String?) -> MessagesSessionFile.Ended? {
        switch code {
        case "session_invalid": .signInAgain
        case "account_banned": .banned
        default: nil
        }
    }

    /// The server refused the session: the mark says so to this sheet and to Plain
    /// (`MessagesSessionEndMark`), and the pick fails as the sheet's ended state.
    private func refused(_ ended: MessagesSessionFile.Ended, session: MessagesSessionFile, token: Data, open: OpenHandoff) -> ShareFailure {
        open.removeBundle()
        let mark = MessagesSessionEndMark(generation: session.generation, token: token, ended: ended)
        heard.set(mark)
        mark.publish(in: files)
        return ended == .banned ? .banned : .signedOut
    }

    /// Before each request under the session: the session file unchanged, and no refusal of
    /// this session another sheet heard meanwhile. When `session-ended` is unreadable (and no end
    /// is latched in memory), asks `/v1/account/status` so a real ban/end is still surfaced and
    /// latched, and otherwise fails closed (`.needsPlain`) without proceeding.
    private func stillCurrent(_ session: MessagesSessionFile, token: Data) async throws {
        switch MessagesSessionFile.readThreeWay(files.session) {
        case .present(let current):
            guard current == session else { throw Refusal.failed(.signedOut) }
            if current.isGenerationExhausted {
                if case .present(let mark) = MessagesSignOutMark.readThreeWay(files.signOutMark),
                   mark.applies(to: current, token: token)
                {
                    throw Refusal.failed(.signedOut)
                }
                throw Refusal.failed(.needsPlain)
            }
        case .absent:
            throw Refusal.failed(.signedOut)
        case .unreadable:
            throw Refusal.failed(.needsPlain)
        }
        switch MessagesSignOutMark.readThreeWay(files.signOutMark) {
        case .present(let mark):
            guard let id = AccountLifecycle.tokenID(of: token) else {
                throw Refusal.failed(.signedOut)
            }
            if mark.applies(to: session, tokenID: id) { throw Refusal.failed(.signedOut) }
        case .absent:
            break
        case .unreadable:
            throw Refusal.failed(.needsPlain)
        }
        if let ended = heard.ended(for: session, token: token) { throw Refusal.ended(ended) }
        switch MessagesSessionEndMark.readThreeWay(files.sessionEndMark) {
        case .present(let mark):
            if mark.applies(to: session, token: token) { throw Refusal.ended(mark.ended) }
        case .absent:
            break
        case .unreadable:
            let ended: MessagesSessionFile.Ended?
            do {
                let status: AuthWire.Status = try await api.call("GET", "/v1/account/status", token: Base64URL.encode(token))
                ended = status.state == "banned" ? .banned : nil
            } catch {
                ended = Self.ended(by: error.code)
            }
            if let ended { throw Refusal.ended(ended) }
            throw Refusal.failed(.needsPlain)
        }
    }

    /// Seals and posts one record. On `.offline` the stored bundle stays in the record (the
    /// answer is unknown); on every other failure nothing of this record was accepted and no
    /// bundle is left, so the app seals it afresh if the record is handed to it.
    func deliver(_ open: OpenHandoff, session: MessagesSessionFile) async -> Result<HandoffRecord.Sent, ShareFailure> {
        // An earlier attempt with no answer: the identical bytes (api §14 "Reseal rule").
        // Unreadable bundle -> `.needsPlain` with original files untouched; never reseal or replace
        // a bundle whose server outcome is unknown (round 6, Q6).
        var stored: Data?
        switch open.readBundleThreeWay() {
        case .present(let data):
            stored = data
        case .absent:
            stored = nil
        case .unreadable:
            return .failure(.needsPlain)
        }
        for _ in 0..<ShareSendChoices.attempts {
            // Before sealing and before sending (protocol §14 "Generations and invalidation").
            switch MessagesSessionFile.readThreeWay(files.session) {
            case .present(let current):
                guard current == session, session.signedIn, session.ended == nil else {
                    open.removeBundle()
                    return .failure(.signedOut)
                }
                if current.isGenerationExhausted {
                    return .failure(.needsPlain)
                }
            case .absent:
                open.removeBundle()
                return .failure(.signedOut)
            case .unreadable:
                return .failure(.needsPlain)
            }
            let token: Data
            switch secrets.readThreeWay(.session) {
            case .present(let raw):
                token = raw
            case .absent:
                open.removeBundle()
                return .failure(.signedOut)
            case .unreadable:
                return .failure(.needsPlain)
            }
            if stored == nil {
                // The card's picture goes up first, once: its ref is durable in the record before
                // the bundle that carries it, so the app knows what that bundle's card holds. A
                // picture that did not go up leaves the card without one (as the app's send does).
                let sealed: (bundle: Wire.BundleRequest, generation: UInt64)
                do {
                    try await stillCurrent(session, token: token)
                    let picture = try await uploadedPicture(for: open, session: session, token: token)
                    sealed = try await seal(open.record, picture: picture, session: session, token: token)
                } catch Refusal.failed(let why) {
                    if why == .signedOut { open.removeBundle() }
                    return .failure(why)
                } catch Refusal.ended(let ended) {
                    return .failure(refused(ended, session: session, token: token, open: open))
                } catch { return .failure(.needsPlain) }
                // The trust state moved while this sealed (a block, a removed device): seal again on it.
                guard files.snapshot(secrets: secrets, session: session)?.generation == sealed.generation else { continue }
                guard let data = try? Wire.encode(sealed.bundle), (try? open.publishBundle(data)) != nil else { return .failure(.notSaved) }
                stored = data
            }
            guard let body = stored else { continue }
            switch MessagesSessionFile.readThreeWay(files.session) {
            case .present(let current) where current == session:
                break
            case .present, .absent:
                continue
            case .unreadable:
                return .failure(.needsPlain)
            }
            do { try await stillCurrent(session, token: token) } catch Refusal.ended(let ended) {
                return .failure(refused(ended, session: session, token: token, open: open))
            } catch Refusal.failed(.signedOut) {
                open.removeBundle()
                return .failure(.signedOut)
            } catch Refusal.failed(.needsPlain) {
                return .failure(.needsPlain)
            } catch { continue }
            do {
                let request = try await api.request("POST", "/v1/bundles", token: Base64URL.encode(token), body: body)
                let (data, _) = try await api.send(request)
                guard let answer = try? Wire.decode(Wire.BundleResponse.self, from: data) else { return .failure(.offline) }
                return .success(.init(seq: answer.seq, acceptedAt: answer.acceptedAt))
            } catch {
                // No answer, or a 5xx: the bundle may be in. It stays, and goes again as it is.
                if error.isUnknownOutcome { return .failure(.offline) }
                if let ended = Self.ended(by: error.code) { return .failure(refused(ended, session: session, token: token, open: open)) }
                switch error.code ?? "" {
                case "id_reused":
                    // A bundle of this device with this id is committed: it is sent (api §14).
                    return .success(.init(seq: error.wire?.seq ?? 0, acceptedAt: now()))
                case "prekey_stale", "devices_changed":
                    // Nothing was accepted: the lists and prekeys are read again, once more.
                    open.removeBundle()
                    stored = nil
                case "device_required":
                    open.removeBundle()
                    return .failure(.signedOut)
                case "request_pending":
                    open.removeBundle()
                    return .failure(.waitingForAccept)
                default:
                    // Membership this snapshot is behind on, a limit, a refusal: every 4xx here
                    // proves nothing was accepted, and the app's outbox knows what each one needs.
                    open.removeBundle()
                    return .failure(.needsPlain)
                }
            }
        }
        open.removeBundle()
        return .failure(.needsPlain)
    }

    /// The bundle for one record: the audience is the conversation's members as the snapshot has
    /// them, each account's devices from the server's current list, checked against the pin.
    private func seal(
        _ record: HandoffRecord, picture: HandoffRecord.Picture?, session: MessagesSessionFile, token: Data
    ) async throws -> (bundle: Wire.BundleRequest, generation: UInt64) {
        // No snapshot to judge by (missing, unreadable, or full and this chat left out): that is
        // not "gone". Nothing is sealed and the record stays for the app (protocol §14).
        guard let snapshot = files.snapshot(secrets: secrets, session: session), let conversation = snapshot.conversation(record.conversationID)
        else { throw Refusal.failed(.needsPlain) }
        guard conversation.state == .accepted, conversation.members.contains(where: { $0.account == snapshot.accountID })
        else { throw Refusal.failed(.conversationGone) }
        // This device's key is the one the account's accepted list names for it.
        guard let key = try? secrets.deviceKey(), snapshot.selfList.list.device(snapshot.deviceID)?.deviceKey == key.publicKey
        else { throw Refusal.failed(.needsPlain) }
        guard let body = Self.body(record.content, picture: picture) else { throw Refusal.failed(.needsPlain) }

        let nowMs = now()
        // Everything the snapshot alone decides comes first: nothing is asked of the server for a
        // send that cannot go (fail closed, protocol §14).
        var pins = [ID16: ContactTrust]()
        for member in conversation.members.map(\.account) {
            if member == snapshot.accountID {
                // The snapshot keeps no removal history for the own list: a list that changes it
                // needs the account key's signature, which only the app holds.
                guard let mine = try? ContactTrust(snapshotHead: snapshot.selfList, state: .tofu, removed: []) else { throw Refusal.failed(.needsPlain) }
                pins[member] = mine
            } else {
                // A member the snapshot does not vouch for sends nothing.
                guard let contact = snapshot.contact(member) else { throw Refusal.failed(.needsPlain) }
                guard contact.keyState != .changed else { throw Refusal.failed(.keyChanged) }
                // A blocked person: a DM with them is not a target any more; a group they are in
                // is the app's to send (the extension seals to no one it blocked).
                if contact.blocked { throw Refusal.failed(conversation.kind == .dm ? .conversationGone : .needsPlain) }
                guard let theirs = try? ContactTrust(snapshotHead: contact.list, state: contact.keyState, removed: Set(contact.removed))
                else { throw Refusal.failed(.needsPlain) }
                pins[member] = theirs
            }
        }
        var trust = [ID16: ContactTrust]()
        var offered = [ID16: [ID16: AudiencePlanner.Offered]]()
        let bearer = Base64URL.encode(token)
        let memberAccounts = conversation.members.map(\.account)
        // Fetch the first member after checking `stillCurrent`, then fan out remaining members
        // concurrently (bounded to `FixedChoices.messagesDeviceFetchConcurrency`) so a session end
        // mark published during the first request stops before any subsequent member is fetched,
        // while large groups avoid N sequential RTTs.
        var answers = Array<Wire.DevicesResponse?>(repeating: nil, count: memberAccounts.count)
        if let first = memberAccounts.first {
            try await stillCurrent(session, token: token)
            answers[0] = try await get("/v1/accounts/\(first.uuidString)/devices", bearer)
        }
        if memberAccounts.count > 1 {
            try await stillCurrent(session, token: token)
            let remaining = Array(memberAccounts.dropFirst())
            let fetched: [Result<Wire.DevicesResponse, any Error>?] = await withTaskGroup(
                of: (Int, Result<Wire.DevicesResponse, any Error>).self
            ) { group in
                let maxConcurrent = FixedChoices.messagesDeviceFetchConcurrency
                var next = 0
                var results = Array<Result<Wire.DevicesResponse, any Error>?>(repeating: nil, count: remaining.count)
                var stopped = false
                let initial = min(maxConcurrent, remaining.count)
                while next < initial {
                    let idx = next
                    let member = remaining[idx]
                    next += 1
                    group.addTask {
                        do {
                            let answer: Wire.DevicesResponse = try await self.get("/v1/accounts/\(member.uuidString)/devices", bearer)
                            return (idx, .success(answer))
                        } catch {
                            return (idx, .failure(error))
                        }
                    }
                }
                while let (idx, res) = await group.next() {
                    results[idx] = res
                    if case .failure(let error) = res, case Refusal.ended = error { stopped = true }
                    if !stopped, next < remaining.count {
                        do {
                            try await self.stillCurrent(session, token: token)
                            let launchIdx = next
                            let member = remaining[launchIdx]
                            next += 1
                            group.addTask {
                                do {
                                    let answer: Wire.DevicesResponse = try await self.get("/v1/accounts/\(member.uuidString)/devices", bearer)
                                    return (launchIdx, .success(answer))
                                } catch {
                                    return (launchIdx, .failure(error))
                                }
                            }
                        } catch {
                            stopped = true
                            results[next] = .failure(error)
                        }
                    }
                }
                return results
            }
            // Scan all completed results for a session-ending outcome before throwing ordinary
            // per-member errors (such as `.offline`), so session-end handling always runs.
            for case .failure(let error)? in fetched {
                if case Refusal.ended(let ended) = error {
                    throw Refusal.ended(ended)
                }
            }
            for case .failure(let error)? in fetched {
                if case Refusal.failed(.signedOut) = error {
                    throw Refusal.failed(.signedOut)
                }
            }
            for (offset, res) in fetched.enumerated() {
                guard let res else {
                    try await stillCurrent(session, token: token)
                    throw Refusal.failed(.needsPlain)
                }
                answers[offset + 1] = try res.get()
            }
        }
        // Apply lists and trust rules sequentially in deterministic member order.
        for (idx, member) in memberAccounts.enumerated() {
            let own = member == snapshot.accountID
            guard var pin = pins[member], let answer = answers[idx] else { throw Refusal.failed(.needsPlain) }
            if answer.deleted, !own {
                // A deleted account is never sealed to (protocol §10 "Deleted accounts").
                pin.markDeleted()
                trust[member] = pin
                continue
            }
            guard let list = try? answer.list?.parsed(), list.list.accountID == member else { throw Refusal.failed(.needsPlain) }
            var outcome = pin.offer([list], source: .outOfBand(nowMs: nowMs))
            if case .refused(.missingVersions(let after)) = outcome {
                // The lists between the pinned one and the server's: one page, each one checked.
                try await stillCurrent(session, token: token)
                let page: Wire.ListHistoryResponse = try await get("/v1/accounts/\(member.uuidString)/devices/history?after=\(after)&limit=100", bearer)
                outcome = pin.offer(page.lists.compactMap { try? $0.parsed() }, source: .outOfBand(nowMs: nowMs))
            }
            switch outcome {
            case .unchanged, .accepted:
                // The pin now ends at the very list the server showed: a short or empty page of
                // history (which would leave the old devices in use) is not taken for an answer.
                guard pin.head.listHash == list.listHash, pin.state != .changed else { throw Refusal.failed(.needsPlain) }
            // A new key or a list that needs the person's say: the app asks, the extension never.
            case .changed: throw Refusal.failed(own ? .needsPlain : .keyChanged)
            // Another key, an older or forked list, a removed device back: nothing is sent on it.
            case .refused: throw Refusal.failed(.needsPlain)
            }
            trust[member] = pin
            offered[member] = Dictionary(
                (answer.devices ?? []).map { ($0.deviceID, AudiencePlanner.Offered(dormant: $0.dormant, prekeys: $0.prekeys.compactMap { try? $0.parsed() })) },
                uniquingKeysWith: { first, _ in first }
            )
        }
        let plan = AudiencePlanner.plan(
            members: conversation.members.map(\.account), ownAccount: snapshot.accountID, trust: { trust[$0] },
            offered: { offered[$0]?[$1] }, nowMs: nowMs, aheadAllowanceMs: MessagesRules.prekeyClockAllowanceMs
        )
        guard case .success(let audience) = plan, !audience.targets.isEmpty else { throw Refusal.failed(.needsPlain) }
        // Someone with no usable prekey yet: the app waits for it and sends then (protocol §7
        // rule 3); the extension never sends without them.
        guard audience.waiting.isEmpty else { throw Refusal.failed(.needsPlain) }
        // Someone would be left out: the app keeps who missed what and sends it after an Accept.
        guard audience.excluded.isEmpty else { throw Refusal.failed(.keyChanged) }
        let content = OutboxContent(body: body, envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone)
        do {
            let bundle = try BundleSealer.seal(
                content, kind: .message, clientID: record.clientID, conversation: conversation.id, version: conversation.membershipVersion,
                hash: conversation.membershipHash, sender: .init(account: snapshot.accountID, device: snapshot.deviceID, key: key),
                targets: audience.targets, excluded: []
            )
            return (bundle, snapshot.generation)
        } catch { throw Refusal.failed(.needsPlain) }
    }

    private func get<Response: Decodable>(_ path: String, _ bearer: String) async throws -> Response {
        do { return try await api.call("GET", path, token: bearer) } catch {
            if error.isUnknownOutcome { throw Refusal.failed(.offline) }
            if let ended = Self.ended(by: error.code) { throw Refusal.ended(ended) }
            throw Refusal.failed(.needsPlain)
        }
    }

    /// The body of a shared link or text, as the app's composer path makes it
    /// (`MessagesEngine.store`): a link that is not https goes as text, the text is cleaned and
    /// cut to the protocol's limit.
    /// `picture`: the card's picture as this extension uploaded it; nil sends the card's words.
    static func body(_ content: HandoffRecord.Content, picture: HandoffRecord.Picture? = nil) -> Data? {
        let message = MessagesEngine.linkAsTextUnlessHTTPS(content.message)
        let text = String(String.UnicodeScalarView(BodyEncoder.clean(message.text).unicodeScalars.prefix(MessagesRules.maxTextScalars)))
        if let card = message.card {
            return BodyEncoder.card(BodyEncoder.Card(
                url: card.url.absoluteString, title: card.title, caption: card.caption, author: card.authorName, handle: card.handle,
                video: card.isVideo ? true : nil, durationMs: card.durationSeconds.map { UInt64($0) * 1000 },
                imageRef: message.cardImage == nil ? nil : picture?.ref
            ), text: text)
        }
        return text.isEmpty ? nil : BodyEncoder.text(text)
    }

    /// The record's card picture on the server: the one an earlier seal of this record uploaded,
    /// else uploaded now (sealed under a fresh key; reserve, PUT, finalize: api §9) and stored in
    /// the record. Nil: the card has no picture, or it did not go up; the card goes without it.
    /// Throws a `Refusal` when the session is no longer this one or the server refused it: nothing
    /// more is asked under it.
    private func uploadedPicture(for open: OpenHandoff, session: MessagesSessionFile, token: Data) async throws -> HandoffRecord.Picture? {
        let message = MessagesEngine.linkAsTextUnlessHTTPS(open.record.content.message)
        guard message.card != nil, let jpeg = message.cardImage else { return nil }
        switch open.readPictureRefThreeWay() {
        case .present(let earlier):
            return earlier
        case .absent:
            break
        case .unreadable:
            throw Refusal.failed(.needsPlain)
        }
        guard let size = MessagesEngine.pixelSize(jpeg) else { return nil }
        let key = Crypto.random32()
        guard let sealed = try? AttachmentCipher.seal(jpeg, key: key) else { return nil }
        let hash = Crypto.sha256(sealed)
        let bearer = Base64URL.encode(token)
        try await stillCurrent(session, token: token)
        do {
            let reserved: Wire.AttachmentReserveResponse = try await api.call(
                "POST", "/v1/attachments", token: bearer,
                body: Wire.AttachmentReserveRequest(conversationID: open.record.conversationID, size: UInt64(sealed.count), sha256: hash, kind: .cardImage),
                idempotencyKey: Identifiers.makeClientID(nowMs: now()).uuidString
            )
            guard let url = URL(string: reserved.upload.url) else { return nil }
            try await stillCurrent(session, token: token)
            var put = URLRequest(url: url, timeoutInterval: ShareSendChoices.requestTimeout)
            put.httpMethod = reserved.upload.method
            for (name, value) in reserved.upload.headers { put.setValue(value, forHTTPHeaderField: name) }
            put.httpBody = sealed
            guard let (_, response) = try? await api.transport.data(for: put), (200..<300).contains(response.statusCode) else { return nil }
            try await stillCurrent(session, token: token)
            let final: Wire.AttachmentFinalizeResponse = try await api.call(
                "POST", "/v1/attachments/\(reserved.attachmentID.uuidString)/finalize", token: bearer
            )
            let picture = HandoffRecord.Picture(
                id: reserved.attachmentID.uuidString, key: key, sha256: hash.raw, sealedSize: sealed.count, expiresAt: final.expiresAt,
                width: size.w, height: size.h, thumb: MessagesEngine.thumb(jpeg)
            )
            // Not in the record: the bundle must not carry a picture the app cannot know of.
            return open.publishPictureRef(picture) ? picture : nil
        } catch let refusal as Refusal {
            throw refusal
        } catch let error as APIError {
            if let ended = Self.ended(by: error.code) { throw Refusal.ended(ended) }
            return nil
        } catch { return nil }
    }
}

/// The values the Share extension's send fixes.
enum ShareSendChoices {
    /// One seal, and up to two more after an answer that proves nothing was accepted (prekeys or
    /// lists that moved): past that the app's outbox, which can ask and wait, takes the record.
    static let attempts = 3
    /// A request with no answer for this long has failed: the sheet is open and someone waits
    /// on it (the app's own 20 s suits a queue nobody watches).
    static let requestTimeout: TimeInterval = 10
}

/// The refusal one sheet heard from the server, in memory: the sheet stops asking under that
/// session even when the shared mark could not be written.
final class SessionEndLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var mark: MessagesSessionEndMark?

    func set(_ mark: MessagesSessionEndMark) { lock.withLock { self.mark = mark } }

    func ended(for session: MessagesSessionFile, token: Data?) -> MessagesSessionFile.Ended? {
        lock.withLock { mark.flatMap { $0.applies(to: session, token: token) ? $0.ended : nil } }
    }
}
