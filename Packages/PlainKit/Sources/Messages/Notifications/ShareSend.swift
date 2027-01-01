import BrowserCore
import Foundation
import MessagesCore

/// The Share extension's own send (docs/messages-protocol.md §14; docs/decisions.md, "Share sheet:
/// Send sends"): it seals one handoff record against the trust snapshot and posts it, without the
/// app, the database or the account key.
///
/// It writes only the record's own folder, and never trust: a newer device list that passes the
/// pin's rules is used for this one send and forgotten. Anything it cannot verify sends nothing and
/// leaves the record to the app.
///
/// One sender at a time, by the record's lock (`OpenHandoff`). Exactly once, by the stored bundle:
/// it is durable before the first post, and whoever posts next posts those bytes, which the
/// server's dedup key answers.
struct ShareSender: Sendable {
    let files: MessagesSharedFiles
    let secrets: any SecretStore
    let api: MessagesAPI
    var now: @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }
    var heard = SessionEndLatch()

    /// Why nothing was sealed.
    private enum Refusal: Error {
        case failed(ShareFailure)
        /// The server refused the session itself: `session_invalid` or `account_banned`.
        case ended(MessagesSessionFile.Ended)
    }

    /// The codes that refuse the session, not the send.
    static func ended(by code: String?) -> MessagesSessionFile.Ended? {
        switch code {
        case "session_invalid": .signInAgain
        case "account_banned": .banned
        default: nil
        }
    }

    /// Tells this sheet and Plain (`MessagesSessionEndMark`) that the server refused the session.
    private func refused(_ ended: MessagesSessionFile.Ended, session: MessagesSessionFile, token: Data, open: OpenHandoff) -> ShareFailure {
        open.removeBundle()
        let mark = MessagesSessionEndMark(generation: session.generation, token: token, ended: ended)
        heard.set(mark)
        mark.publish(in: files)
        return ended == .banned ? .banned : .signedOut
    }

    /// Before each request under the session: the session file unchanged, and no refusal of this
    /// session heard meanwhile. When `session-ended` is unreadable, asks `/v1/account/status`, so a
    /// real end is still surfaced, and otherwise fails closed (`.needsPlain`).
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

    /// Seals and posts one record. On `.offline` the stored bundle stays in the record (the answer
    /// is unknown); on every other failure nothing was accepted and no bundle is left, so the app
    /// seals it afresh.
    func deliver(_ open: OpenHandoff, session: MessagesSessionFile) async -> Result<HandoffRecord.Sent, ShareFailure> {
        // An earlier attempt with no answer: the identical bytes (api §14 "Reseal rule"). Never
        // reseal or replace a bundle that cannot be read: its server outcome is unknown.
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
                // The card's picture goes up first: its ref is durable in the record before the
                // bundle that carries it, so the app knows what that bundle's card holds. A picture
                // that did not go up leaves the card without one.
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
                    // Every 4xx here proves nothing was accepted, and the app's outbox knows what
                    // each one needs.
                    open.removeBundle()
                    return .failure(.needsPlain)
                }
            }
        }
        open.removeBundle()
        return .failure(.needsPlain)
    }

    /// The audience is the conversation's members as the snapshot has them, each account's devices
    /// from the server's current list, checked against the pin.
    private func seal(
        _ record: HandoffRecord, picture: HandoffRecord.Picture?, session: MessagesSessionFile, token: Data
    ) async throws -> (bundle: Wire.BundleRequest, generation: UInt64) {
        let chat = try self.chat(record.conversationID, session: session)
        guard let body = Self.body(record.content, picture: picture) else { throw Refusal.failed(.needsPlain) }
        return try await seal(
            OutboxContent(body: body, envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone), kind: .message,
            clientID: record.clientID, to: chat.conversation.members.map(\.account), in: chat, session: session, token: token
        )
    }

    /// An accepted chat this account is in, and what this device may seal with.
    private struct Chat {
        let snapshot: TrustSnapshot
        let conversation: TrustSnapshot.Conversation
        let key: DeviceKey
    }

    private func chat(_ id: ID16, session: MessagesSessionFile) throws -> Chat {
        // No snapshot to judge by (missing, unreadable, or full and this chat left out) is not
        // "gone": the record stays for the app (protocol §14).
        guard let snapshot = files.snapshot(secrets: secrets, session: session), let conversation = snapshot.conversation(id)
        else { throw Refusal.failed(.needsPlain) }
        guard conversation.state == .accepted, conversation.members.contains(where: { $0.account == snapshot.accountID })
        else { throw Refusal.failed(.conversationGone) }
        // This device's key is the one the account's accepted list names for it.
        guard let key = try? secrets.deviceKey(), snapshot.selfList.list.device(snapshot.deviceID)?.deviceKey == key.publicKey
        else { throw Refusal.failed(.needsPlain) }
        return Chat(snapshot: snapshot, conversation: conversation, key: key)
    }

    /// Seals `content` to the current devices of `accounts`, all of them members.
    private func seal(
        _ content: OutboxContent, kind: StoredOutboxKind, clientID: ID16, to accounts: [ID16], in chat: Chat, session: MessagesSessionFile,
        token: Data
    ) async throws -> (bundle: Wire.BundleRequest, generation: UInt64) {
        let snapshot = chat.snapshot, conversation = chat.conversation
        let nowMs = now()
        // Everything the snapshot alone decides comes first: nothing is asked of the server for a
        // send that cannot go.
        var pins = [ID16: ContactTrust]()
        for member in accounts {
            if member == snapshot.accountID {
                // The snapshot keeps no removal history for the own list: a list that changes it
                // needs the account key's signature, which only the app holds.
                guard let mine = try? ContactTrust(snapshotHead: snapshot.selfList, state: .tofu, removed: []) else { throw Refusal.failed(.needsPlain) }
                pins[member] = mine
            } else {
                // A member the snapshot does not vouch for sends nothing.
                guard let contact = snapshot.contact(member) else { throw Refusal.failed(.needsPlain) }
                guard contact.keyState != .changed else { throw Refusal.failed(.keyChanged) }
                // A DM with a blocked person is not a target any more; a group they are in is the
                // app's to send (the extension seals to no one it blocked).
                if contact.blocked { throw Refusal.failed(conversation.kind == .dm ? .conversationGone : .needsPlain) }
                guard let theirs = try? ContactTrust(snapshotHead: contact.list, state: contact.keyState, removed: Set(contact.removed))
                else { throw Refusal.failed(.needsPlain) }
                pins[member] = theirs
            }
        }
        var trust = [ID16: ContactTrust]()
        var offered = [ID16: [ID16: AudiencePlanner.Offered]]()
        let bearer = Base64URL.encode(token)
        // The first member alone, then the rest at once (at most
        // `FixedChoices.messagesDeviceFetchConcurrency`): a session end heard on the first request
        // stops before any other member is fetched.
        var answers = Array<Wire.DevicesResponse?>(repeating: nil, count: accounts.count)
        if let first = accounts.first {
            try await stillCurrent(session, token: token)
            answers[0] = try await get("/v1/accounts/\(first.uuidString)/devices", bearer)
        }
        if accounts.count > 1 {
            try await stillCurrent(session, token: token)
            let remaining = Array(accounts.dropFirst())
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
            // A session-ending answer comes before ordinary per-member errors, so it is always
            // handled.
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
        for (idx, member) in accounts.enumerated() {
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
                // The pin must end at the very list the server showed: a short or empty page of
                // history would leave the old devices in use.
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
            members: accounts, ownAccount: snapshot.accountID, trust: { trust[$0] },
            offered: { offered[$0]?[$1] }, nowMs: nowMs, aheadAllowanceMs: MessagesRules.prekeyClockAllowanceMs
        )
        guard case .success(let audience) = plan, !audience.targets.isEmpty else { throw Refusal.failed(.needsPlain) }
        // Someone with no usable prekey yet, or the friend of a chat of two with no device to take
        // it: the app waits for them and sends then (protocol §7 rule 3); the extension never sends
        // without them.
        guard audience.waiting.isEmpty, conversation.kind == .group || audience.away.isEmpty else { throw Refusal.failed(.needsPlain) }
        // Someone would be left out: the app keeps who missed what and sends it after an Accept.
        guard audience.excluded.isEmpty else { throw Refusal.failed(.keyChanged) }
        do {
            let bundle = try BundleSealer.seal(
                content, kind: kind, clientID: clientID, conversation: conversation.id, version: conversation.membershipVersion,
                hash: conversation.membershipHash, sender: .init(account: snapshot.accountID, device: snapshot.deviceID, key: chat.key),
                targets: audience.targets, excluded: []
            )
            return (bundle, snapshot.generation)
        } catch { throw Refusal.failed(.needsPlain) }
    }

    /// One `delivered` receipt for messages of one sender, to that sender's devices only (protocol
    /// §14 "The notification extension's receipt"). Any doubt sends nothing and keeps nothing: the
    /// app tells the sender when it runs. True when the server took it.
    @discardableResult
    func sendDelivered(_ messages: [ID16], for shown: ShownMessage) async -> Bool {
        let session = shown.session
        // The same push can come twice, and a receipt that names a message twice is refused whole.
        var named = Set<ID16>()
        let messages = messages.filter { named.insert($0).inserted }.suffix(100)
        let reader = NotificationProcessor(secrets: secrets, files: files, fetch: { _ in nil })
        guard let token = reader.validatedSessionToken(for: session) else { return false }
        do {
            let chat = try self.chat(shown.conversation, session: session)
            guard shown.sender != chat.snapshot.accountID, chat.conversation.members.contains(where: { $0.account == shown.sender })
            else { return false }
            let content = OutboxContent(
                body: BodyEncoder.receipt(.delivered, targets: Array(messages)), envelopeClass: EnvelopeClass.control.rawValue,
                audience: .account, toAccount: shown.sender.uuidString
            )
            let sealed = try await seal(
                content, kind: .receipt, clientID: Identifiers.makeClientID(nowMs: now()), to: [shown.sender], in: chat, session: session, token: token
            )
            try await stillCurrent(session, token: token)
            // A block, a removed device or a chat that went while it was sealed. A block alone
            // leaves the generation as it was.
            guard let latest = files.snapshot(secrets: secrets, session: session), latest.generation == sealed.generation,
                  latest.contact(shown.sender)?.blocked == false, !Task.isCancelled
            else { return false }
            let request = try await api.request("POST", "/v1/bundles", token: Base64URL.encode(token), body: Wire.encode(sealed.bundle))
            try await api.send(request)
            return true
        } catch { return false }
    }

    private func get<Response: Decodable>(_ path: String, _ bearer: String) async throws -> Response {
        do { return try await api.call("GET", path, token: bearer) } catch {
            if error.isUnknownOutcome { throw Refusal.failed(.offline) }
            if let ended = Self.ended(by: error.code) { throw Refusal.ended(ended) }
            throw Refusal.failed(.needsPlain)
        }
    }

    /// The body of a shared link or text, as the app's composer path makes it
    /// (`MessagesEngine.store`): a link that is not https goes as text, and the text is cleaned and
    /// cut to the protocol's limit. `picture` nil sends the card's words.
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

    /// The record's card picture on the server: the one an earlier seal uploaded, else uploaded now
    /// under a fresh key and stored in the record. Nil: the card goes without it. Throws a
    /// `Refusal` when the session is no longer this one or the server refused it: nothing more is
    /// asked under it.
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

enum ShareSendChoices {
    /// One seal, and up to two more after an answer that proves nothing was accepted (prekeys or
    /// lists that moved): past that the app's outbox takes the record.
    static let attempts = 3
    /// Seconds. Shorter than the app's own 20 s: the sheet is open and someone waits on it.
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
