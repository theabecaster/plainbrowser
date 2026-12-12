import BrowserCore
import Foundation
import MessagesCore
import PerfSignposts
import PlainSQLite
import Synchronization

// Typing indicators (docs/decisions.md, "Messages: typing indicators"; protocol §8 class
// `ephemeral`, api §10). A typing signal is an end-to-end encrypted envelope the server only
// relays to open streams: it is never queued, never stored here, never pushed and never counted.
//
// Who gets one, and whose shows: only an accepted conversation, never a request in either
// direction, never to or from a blocked person, never to someone whose key change waits for
// Accept, and only while Read Receipts is on (off: this account neither sends nor shows typing).

/// When a typing signal goes out. Pure, so the timing is tested without an engine.
enum TypingRules {
    enum Step: Equatable, Sendable {
        case nothing
        case send(Bool)
        /// Too soon after the last signal: decide again after this long.
        case wait(TimeInterval)
        /// Nothing to send, and the other side has dropped the bubble by itself.
        case forget
    }

    /// - Parameters:
    ///   - wantsOn: the person is typing (the last thing the composer said).
    ///   - sentOn: the last signal sent said "typing".
    ///   - sinceSent: seconds since the last signal left; nil when none has.
    static func next(wantsOn: Bool, sentOn: Bool, sinceSent: TimeInterval?) -> Step {
        guard let since = sinceSent else { return wantsOn ? .send(true) : .nothing }
        if wantsOn {
            // Still shown on the other side: nothing until the refresh is due.
            if sentOn, since < FixedChoices.messagesTypingRefresh { return .nothing }
            if since < FixedChoices.messagesTypingMinGap { return .wait(FixedChoices.messagesTypingMinGap - since) }
            return .send(true)
        }
        guard sentOn else { return .nothing }
        if since >= FixedChoices.messagesTypingTimeout { return .forget }
        if since < FixedChoices.messagesTypingMinGap { return .wait(FixedChoices.messagesTypingMinGap - since) }
        return .send(false)
    }
}

/// What this device last told a conversation about its own typing.
struct TypingOut {
    var wantsOn = false
    var sentOn = false
    var sentAt: UInt64?
    /// A signal was not allowed here (a request, a block, Read Receipts off, offline): until
    /// this time a keystroke asks nothing and returns at once.
    var refusedUntil: UInt64 = 0
    /// A decision waits for the gap's end, or a signal is being sealed and posted.
    var busy = false
}

/// Someone typing in a conversation, as this device knows it.
struct TypingIn {
    /// When the first of the account's devices started: the bubble's order.
    var since: UInt64
    /// Each typing device, and when its bubble leaves without a refresh.
    var devices: [ID16: UInt64]
}

extension MessagesEngine {
    // MARK: Sending

    /// The composer's state: `typing` on every keystroke that leaves text in the field, false
    /// when the field is cleared or the conversation leaves the screen. Cheap to call often:
    /// `TypingRules` decides when a signal really goes.
    func setTyping(_ typing: Bool, conversationID: String) async {
        await withSession(orElse: ()) {
            guard let conversation = ID16(uuidString: conversationID) else { return }
            if !typing, typingOut[conversation] == nil { return }
            if typing, let refused = typingOut[conversation]?.refusedUntil, nowMs < refused { return }
            typingOut[conversation, default: TypingOut()].wantsOn = typing
            await driveTyping(conversation)
        }
    }

    /// A message of this account went into the conversation: the other side drops the bubble when
    /// the message lands, so no "stopped" is sent for it. The next keystroke starts over.
    func typingEndedBySend(_ conversation: ID16) {
        guard typingOut[conversation] != nil else { return }
        typingOut[conversation]?.wantsOn = false
        typingOut[conversation]?.sentOn = false
    }

    /// Plain left the foreground, or the conversation left the screen: a "stopped" for every
    /// conversation that shows this account typing, when one may go now; otherwise the other
    /// side's own wait ends it.
    func stopAllTyping() async {
        for conversation in typingOut.keys where typingOut[conversation]?.sentOn == true || typingOut[conversation]?.wantsOn == true {
            typingOut[conversation]?.wantsOn = false
            await driveTyping(conversation, waits: false)
        }
    }

    /// Runs `TypingRules` for a conversation until nothing is left to do. One at a time per
    /// conversation: a keystroke during a send or a wait only moves `wantsOn`, read after it.
    private func driveTyping(_ conversation: ID16, waits: Bool = true) async {
        guard var out = typingOut[conversation], !out.busy else { return }
        // A drive ends: one wait for the gap and one signal is all any state needs. The limit
        // is a backstop against a clock that does not move (a test's), never the way out.
        let deadline = ContinuousClock.now + .seconds(FixedChoices.messagesTypingMinGap + FixedChoices.messagesTypingTimeout)
        while ContinuousClock.now < deadline {
            let now = nowMs
            let since = out.sentAt.map { Double(now - min(now, $0)) / 1000 }
            switch TypingRules.next(wantsOn: out.wantsOn, sentOn: out.sentOn, sinceSent: since) {
            case .nothing:
                return
            case .forget:
                typingOut[conversation]?.sentOn = false
                return
            case .wait(let seconds):
                guard waits else { return }
                typingOut[conversation]?.busy = true
                await config.typingWait(seconds)
                typingOut[conversation]?.busy = false
            case .send(let on):
                // Marked before the post: a second keystroke meanwhile sends nothing more.
                let before = out.sentAt
                typingOut[conversation]?.busy = true
                typingOut[conversation]?.sentOn = on
                typingOut[conversation]?.sentAt = now
                let sent = await postTyping(on, to: conversation)
                typingOut[conversation]?.busy = false
                // Not allowed here (a request, a block, Read Receipts off, offline): nothing is
                // owed and nothing is tried again by itself. The drive ends here, at once; the
                // next keystroke asks again, after the gap.
                if !sent {
                    typingOut[conversation]?.sentOn = false
                    typingOut[conversation]?.sentAt = before
                    typingOut[conversation]?.wantsOn = false
                    typingOut[conversation]?.refusedUntil = now + UInt64(FixedChoices.messagesTypingMinGap * 1000)
                    return
                }
                // One signal per drive. What changed meanwhile is decided once more, without a
                // second signal's wait: a keystroke starts the next drive.
                guard let after = typingOut[conversation], after.wantsOn != on else { return }
            }
            guard let again = typingOut[conversation] else { return }
            out = again
        }
    }

    /// Whether typing may be sent to, or shown from, `account` (nil: anyone) in a conversation.
    private struct TypingGate: Sendable {
        var allowed = false
        var blocked: Set<String> = []
    }

    /// The rules above, from the store: an accepted conversation that is not a request either
    /// way, with Read Receipts on. `blocked` holds every account this one blocked.
    private func typingGate(_ conversation: ID16) async -> TypingGate {
        guard let store else { return TypingGate() }
        let waits = waitsSQL()
        return (try? await store.read { db -> TypingGate in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT c.state, \(waits) AS outgoing_request FROM conversation c WHERE c.server_id = ?", arguments: [conversation.uuidString]
            ) else { return TypingGate() }
            let active = (row["state"] as Int64) == StoredConversationState.active.rawValue && (row["outgoing_request"] as Int64) == 0
            let receipts = try Self.readReceiptsOn(db)
            let blocked = try String.fetchSet(db, sql: "SELECT account_id FROM block")
            return TypingGate(allowed: active && receipts, blocked: blocked)
        }) ?? TypingGate()
    }

    /// Seals one `typing` envelope per device of the other members and posts them. False when
    /// nothing went. Never retried: the next keystroke, or the other side's wait, covers a loss.
    private func postTyping(_ on: Bool, to conversation: ID16) async -> Bool {
        // `connection`, not `active`: the "stopped" of a trip to the background goes while the
        // stream is still up.
        guard let s = scope, connection == .connected, let token = s.token, let own = s.own, let deviceKey = s.deviceKey else { return false }
        let gate = await typingGate(conversation)
        guard s.live, gate.allowed, let chain = await chain(of: conversation), chain.sendRefusal(for: own.account) == nil else { return false }
        let state = chain.sendState
        let members = state.members.map(\.account).filter { $0 != own.account && !gate.blocked.contains($0.uuidString) }
        // Nobody left: a DM with a blocked person, or a group of blocked people only.
        guard !members.isEmpty else { return false }
        let now = nowMs
        for account in members {
            guard s.live else { return false }
            if s.trust[account] == nil { _ = await pin(of: account) }
            guard s.live else { return false }
            let fresh = s.offered[account].map { now - min(now, $0.at) < MessagesRules.hourMs } ?? false
            // Prekeys this device has not read for an hour are read once; a failure only leaves
            // that person out of this signal.
            if s.trust[account] == nil || !fresh { _ = try? await refreshDevices(account) }
        }
        guard s.live else { return false }
        // An account whose key change waits for Accept is left out, as a message would leave it.
        guard case .success(let audience) = AudiencePlanner.plan(
            members: members, ownAccount: own.account, trust: { [trust] in trust[$0] },
            offered: { [offered] account, device in offered[account]?.devices[device] }, nowMs: now
        ), !audience.targets.isEmpty else { return false }

        let interval = Signposts.signposter.beginInterval(Signposts.messagesTypingSend)
        defer { Signposts.signposter.endInterval(Signposts.messagesTypingSend, interval) }
        let body = BodyEncoder.typing(on: on)
        let bodyHash = Crypto.sha256(body)
        let clientID = Identifiers.makeClientID(nowMs: now)
        guard let senderTs = Identifiers.clientIDTimestamp(clientID) else { return false }
        var envelopes = [Wire.BundleEnvelope]()
        for target in audience.targets {
            let header = EnvelopeHeader(
                envelopeClass: .ephemeral, notify: .none, conversationID: conversation, membershipVersion: state.version,
                membershipHash: state.hash, senderAccount: own.account, senderDevice: own.device, recipientAccount: target.account,
                recipientDevice: target.device, prekeyID: target.prekey.prekey.prekeyID, clientID: clientID, senderTs: senderTs,
                reply: nil, bodyLen: UInt32(body.count), bodyHash: bodyHash
            )
            guard let sealed = try? Envelope.seal(header: header, body: body, deviceKey: deviceKey, recipientPrekey: target.prekey.prekey.prekeyPub)
            else { continue }
            envelopes.append(Wire.BundleEnvelope(
                deviceID: target.device, prekeyID: target.prekey.prekey.prekeyID, envelopeClass: .ephemeral, notify: .none, sealed: sealed
            ))
        }
        guard !envelopes.isEmpty else { return false }
        // The reads above suspend: Read Receipts, a block, a request or the session may have
        // changed meanwhile, and what was allowed then is asked once more before anything goes.
        let latest = await typingGate(conversation)
        guard s.live, connection == .connected, s.token == token, latest.allowed,
              audience.targets.allSatisfy({ !latest.blocked.contains($0.account.uuidString) })
        else { return false }
        do {
            try await api.run(
                "POST", "/v1/conversations/\(conversation.uuidString)/typing", token: token,
                body: Wire.TypingRequest(membershipVersion: state.version, envelopes: envelopes)
            )
            return true
        } catch {
            // A membership this device has not caught up with, a prekey that moved, the limit:
            // nothing to repair for a signal that is stale in seconds. A session that ended is
            // handled as everywhere.
            if ["session_invalid", "account_banned", "upgrade_required", "device_required"].contains(error.code ?? "") {
                handleSessionError(error, token: token)
            }
            return false
        }
    }

    // MARK: Receiving

    /// One `typing` event of the stream. Every failure drops it silently: nothing is stored,
    /// fetched or answered for a signal (protocol §8, §9 `typing`).
    func handleTyping(_ event: Wire.TypingEvent) async {
        guard let own, event.senderAccount != own.account,
              let prekeyID = try? event.prekeyID.id16(), let prekey = try? config.secrets.prekey(prekeyID),
              let sealed = try? event.sealed(),
              let plaintext = try? Envelope.open(sealed, prekey: prekey, recipientAccount: own.account, recipientDevice: own.device)
        else { return }
        let h = plaintext.header
        // What the server said about the envelope is what its sender signed.
        guard h.envelopeClass == .ephemeral, h.conversationID == event.conversationID, h.senderAccount == event.senderAccount,
              h.senderDevice == event.senderDevice
        else { return }
        let conversation = h.conversationID, sender = h.senderAccount
        // Not allowed here (a request, a blocked person, Read Receipts off): dropped before
        // anything is read for it.
        let first = await typingGate(conversation)
        guard first.allowed, !first.blocked.contains(sender.uuidString) else { return }
        var now = nowMs
        // Every read of a sender's devices for typing goes through one limit: once an hour per
        // person, never once per signal.
        func mayReadList() -> Bool { typingListReads[sender].map { now - min(now, $0) >= MessagesRules.hourMs } ?? true }
        if await pin(of: sender) == nil {
            guard mayReadList() else { return }
            typingListReads[sender] = now
            _ = try? await refreshDevices(sender)
        }
        let chain = await chain(of: conversation)
        now = nowMs
        // The full opening (protocol §8, steps 4 to 10) against the current list and the receive
        // state: a device not in the accepted list, a key change that waits, a wrong version or
        // a signal older than 30 s is not shown.
        func check() -> OpenOutcome {
            Opening.check(
                plaintext, row: nil, own: own, prekeyID: prekey.prekeyID, nowMs: now,
                context: OpeningState(pin: trust[sender], replayed: false, chain: chain, nowMs: now)
            )
        }
        var outcome = check()
        // A group member this device never heard from, or a device added since: the list is read
        // once (step 5), at most once an hour per person, never once per signal.
        if outcome == .unverified, mayReadList() {
            typingListReads[sender] = now
            _ = try? await refreshDevices(sender)
            now = nowMs
            outcome = check()
        }
        guard case .accepted(let opened) = outcome, case .typing(let on) = opened.body else { return }
        // Typing is never recorded against replay, so a signal no newer than the last one from
        // that device is dropped: a replayed "typing" never brings a bubble back.
        let source = TypingSource(conversation: conversation, device: h.senderDevice)
        guard h.senderTs > (typingSeen[source] ?? 0) else { return }
        // Asked again after the reads above, with the stream: a bubble never comes back after
        // the stream went down or the person was blocked meanwhile.
        let gate = await typingGate(conversation)
        guard connection == .connected, gate.allowed, !gate.blocked.contains(sender.uuidString) else { return }
        now = nowMs
        forgetOldTyping(now)
        typingSeen[source] = h.senderTs
        Signposts.signposter.emitEvent(Signposts.messagesTypingReceive)

        var people = typingIn[conversation] ?? [:]
        var entry = people[sender] ?? TypingIn(since: now, devices: [:])
        if on {
            entry.devices[h.senderDevice] = now + UInt64(FixedChoices.messagesTypingTimeout * 1000)
        } else {
            entry.devices[h.senderDevice] = nil
        }
        people[sender] = entry.devices.isEmpty ? nil : entry
        await setTypingIn(people, in: conversation)
        if on { scheduleTypingExpiry() }
    }

    /// A message from `account` landed in the conversation: its bubble is the message now.
    func typingEnded(by account: ID16, in conversation: ID16) async {
        guard var people = typingIn[conversation], people[account] != nil else { return }
        people[account] = nil
        await setTypingIn(people, in: conversation)
    }

    /// Nobody shows as typing any more: the stream is down (a "stopped" would be missed), Read
    /// Receipts went off, or the session ended.
    func clearTypingIn() {
        let shown = typingIn.keys
        typingIn = [:]
        typingExpiry?.cancel()
        typingExpiry = nil
        for conversation in shown { emit(.typing(conversationID: conversation.uuidString, people: [])) }
    }

    /// The account on this device changed or left: nothing about typing outlives it.
    func resetTyping() {
        clearTypingIn()
        typingExpiryRun += 1
        typingOut = [:]
        typingSeen = [:]
        typingListReads = [:]
        typingEndedInBatch = []
    }

    /// Keeps the two records of typing small. A signal older than the opening's 30 s is refused
    /// by its time alone, so its replay record can go after a minute; a list read's limit is an
    /// hour long.
    private func forgetOldTyping(_ now: UInt64) {
        guard typingSeen.count > 256 || typingListReads.count > 256 else { return }
        typingSeen = typingSeen.filter { now - min(now, $0.value) < 60_000 }
        typingListReads = typingListReads.filter { now - min(now, $0.value) < MessagesRules.hourMs }
    }

    /// A person was blocked: their bubble leaves everywhere.
    func typingEnded(byBlocked account: ID16) async {
        for conversation in typingIn.keys where typingIn[conversation]?[account] != nil {
            await typingEnded(by: account, in: conversation)
        }
    }

    private func setTypingIn(_ people: [ID16: TypingIn], in conversation: ID16) async {
        let before = typingIn[conversation].map { Set($0.keys) } ?? []
        typingIn[conversation] = people.isEmpty ? nil : people
        // A refresh changes no one: nothing is published for it.
        guard Set(people.keys) != before else { return }
        var friends = [Friend]()
        for account in people.sorted(by: { ($0.value.since, $0.key.uuidString) < ($1.value.since, $1.key.uuidString) }).map(\.key) {
            friends.append(await friend(account))
        }
        // The reads above suspend: only the newest state is told.
        guard typingIn[conversation].map({ Set($0.keys) }) ?? [] == Set(people.keys) else { return }
        emit(.typing(conversationID: conversation.uuidString, people: friends))
    }

    /// One task ends the bubbles whose refresh never came. Every wait is the same length, so the
    /// earliest end is always the next to pass.
    private func scheduleTypingExpiry() {
        guard let s = scope, s.typingExpiry == nil else { return }
        let key = Self.bound ?? current.key
        s.typingExpiryRun += 1
        let run = s.typingExpiryRun
        s.typingExpiry = Task { [weak self, typingWait = config.typingWait] in
            while !Task.isCancelled {
                guard let self else { break }
                let next = Mutex<TimeInterval?>(nil)
                await self.inSession(key) {
                    let wait = await self.nextTypingExpiry()
                    next.withLock { $0 = wait }
                }
                guard let wait = next.withLock({ $0 }) else { break }
                if wait > 0 { await typingWait(wait) }
                guard !Task.isCancelled else { break }
                await self.inSession(key) { await self.expireTyping() }
            }
            guard let self else { return }
            await self.inSession(key) { await self.typingExpiryEnded(run) }
        }
    }

    private func typingExpiryEnded(_ run: Int) {
        // A cancelled task that ends late is not the current one: it leaves its successor alone.
        guard run == typingExpiryRun else { return }
        typingExpiry = nil
        // One that came between the last look and the task's end.
        if !typingIn.isEmpty { scheduleTypingExpiry() }
    }

    /// Seconds until the next bubble's end; nil when none shows.
    private func nextTypingExpiry() -> TimeInterval? {
        let ends = typingIn.values.flatMap { $0.values.flatMap(\.devices.values) }
        guard let first = ends.min() else { return nil }
        let now = nowMs
        return first > now ? Double(first - now) / 1000 : 0
    }

    private func expireTyping() async {
        for conversation in Array(typingIn.keys) {
            // Read at each turn: a signal may have come while the last one was published.
            guard let people = typingIn[conversation] else { continue }
            let now = nowMs
            var kept = people
            for (account, var entry) in people {
                entry.devices = entry.devices.filter { $0.value > now }
                kept[account] = entry.devices.isEmpty ? nil : entry
            }
            await setTypingIn(kept, in: conversation)
        }
    }
}

/// One device's signals in one conversation.
struct TypingSource: Hashable, Sendable {
    var conversation: ID16
    var device: ID16
}
