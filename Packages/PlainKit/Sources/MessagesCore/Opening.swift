import Foundation

public struct OwnIdentity: Equatable, Sendable {
    public let account: ID16
    public let device: ID16
    public let handle: String?
    public var name: String?

    public init(account: ID16, device: ID16, handle: String?, name: String? = nil) {
        self.account = account
        self.device = device
        self.handle = handle
        self.name = name
    }

    public func named(_ name: String?) -> OwnIdentity {
        var copy = self
        copy.name = name
        return copy
    }
}

/// The cleartext fields of an `envelope` queue row (wire §6) that the sealed header must repeat.
public struct QueueRowFields: Equatable, Sendable {
    public let q: UInt64
    public let seq: UInt64
    public let conversationID: ID16
    public let senderAccount: ID16
    public let senderDevice: ID16
    public let clientID: ID16
    public let envelopeClass: EnvelopeClass
    public let notify: Notify
    public let retractSeq: UInt64?

    public init(
        q: UInt64, seq: UInt64, conversationID: ID16, senderAccount: ID16, senderDevice: ID16, clientID: ID16,
        envelopeClass: EnvelopeClass, notify: Notify, retractSeq: UInt64?
    ) {
        self.q = q
        self.seq = seq
        self.conversationID = conversationID
        self.senderAccount = senderAccount
        self.senderDevice = senderDevice
        self.clientID = clientID
        self.envelopeClass = envelopeClass
        self.notify = notify
        self.retractSeq = retractSeq
    }
}

/// The one idempotency key (protocol §11, storage R1).
public struct ReplayKey: Hashable, Sendable {
    public let senderAccount: ID16
    public let senderDevice: ID16
    public let clientID: ID16

    public init(senderAccount: ID16, senderDevice: ID16, clientID: ID16) {
        self.senderAccount = senderAccount
        self.senderDevice = senderDevice
        self.clientID = clientID
    }

    /// Kept 213 days from the id's own time: an older envelope is `stale` before the record could be
    /// missed (storage I2).
    public func isExpired(nowMs: UInt64) -> Bool {
        guard let ts = Identifiers.clientIDTimestamp(clientID) else { return true }
        return nowMs > ts && nowMs - ts > MessagesRules.replayRecordTTLMs
    }
}

/// The sender's device at the envelope's place in the queue (step 5).
public enum SenderDeviceLookup: Equatable, Sendable {
    /// In the sender account's accepted list (own list for `self`), contact `tofu` or `verified`.
    case trusted(Bytes32)
    /// The contact is `changed` and the device is in the candidate list.
    case candidate(Bytes32)
    /// Not known: fetch the list and retry once; still unknown is `unverified`.
    case unknown
}

public enum MembershipVerdict: Equatable, Sendable {
    case member(isAdmin: Bool)
    case notMember
    case fork
    /// Fetch and validate the commits through the envelope's version, then check again (protocol
    /// §10 rule 4).
    case needCommits
}

/// What the opening checks read. The store answers inside the ingest transaction.
public protocol OpeningContext {
    /// `queue` nil: not from the queue, checked against the current accepted list only (protocol
    /// §5).
    func senderDevice(account: ID16, device: ID16, queue: UInt64?) -> SenderDeviceLookup
    func hasReplay(_ key: ReplayKey) -> Bool
    /// `seq` nil: an `ephemeral` envelope, checked against the receive state.
    func membership(conversation: ID16, version: UInt64, hash: Bytes32, sender: ID16, seq: UInt64?) -> MembershipVerdict
    func isGroup(conversation: ID16) -> Bool
}

/// The failures of protocol §11's table that store a failure record only, plus `duplicate`.
public enum OpenFailure: String, Equatable, Sendable {
    case malformed, forged, stale, duplicate
    case notMember = "not_member"
    case membershipFork = "membership_fork"
}

/// An envelope that passed every check of "Opening" up to step 10.
public struct OpenedEnvelope: Equatable, Sendable {
    public let plaintext: EnvelopePlaintext
    public let body: Body
    /// The header's `notify` after the `ping` rule: never higher than the sender set.
    public let notify: Notify
    public let mentionRanges: [MentionRange]

    /// For an effect parked after it passed `Opening.check`.
    public init(plaintext: EnvelopePlaintext, body: Body, notify: Notify, mentionRanges: [MentionRange]? = nil) {
        self.plaintext = plaintext
        self.body = body
        self.notify = notify
        self.mentionRanges = mentionRanges ?? MessageMentions.ranges(inBody: plaintext.body)
    }

    public var header: EnvelopeHeader { plaintext.header }
    public var replayKey: ReplayKey {
        ReplayKey(senderAccount: header.senderAccount, senderDevice: header.senderDevice, clientID: header.clientID)
    }
}

public enum OpenOutcome: Equatable, Sendable {
    /// Steps 4 to 10 passed. The caller commits the message and the replay record together (11).
    case accepted(OpenedEnvelope)
    /// Stored decrypted, marked pending; re-checked from step 5 when the list arrives.
    case unverified
    /// Stored decrypted, marked held; re-checked from step 5 after Accept.
    case held
    case needCommits
    case failed(OpenFailure)
}

/// Steps 4 to 10 of protocol §8 "Opening", in order; the first failure decides.
public enum Opening {
    /// A held or pending envelope's place in the queue: its re-check runs there (protocol §10 rule
    /// 3), not against whatever is current.
    public struct Place: Equatable, Sendable {
        public let q: UInt64
        public let seq: UInt64

        public init(q: UInt64, seq: UInt64) {
            self.q = q
            self.seq = seq
        }
    }

    /// Step 4: the sealed header names this device, its prekey, the body and a membership version
    /// within the JSON limit, and repeats the row's cleartext fields. Checked before anything is
    /// stored: a later check has no row to compare with.
    public static func bindingsHold(_ p: EnvelopePlaintext, row: QueueRowFields?, own: OwnIdentity, prekeyID: ID16) -> Bool {
        let bodyJSON = row != nil ? (try? StrictJSON.parse(p.body)) : nil
        return bindingsHold(p, row: row, own: own, prekeyID: prekeyID, bodyJSON: bodyJSON)
    }

    private static func bindingsHold(
        _ p: EnvelopePlaintext, row: QueueRowFields?, own: OwnIdentity, prekeyID: ID16, bodyJSON: JSONValue?
    ) -> Bool {
        let h = p.header
        guard h.recipientAccount == own.account, h.recipientDevice == own.device, h.prekeyID == prekeyID,
              Crypto.sha256(p.body) == h.bodyHash, h.membershipVersion <= JSONValue.maxInt
        else { return false }
        if let row {
            guard h.conversationID == row.conversationID, h.senderAccount == row.senderAccount,
                  h.senderDevice == row.senderDevice, h.clientID == row.clientID, h.envelopeClass == row.envelopeClass
            else { return false }
            // The server's ping cap may lower `ping` to `normal`; no other difference.
            guard h.notify == row.notify || (h.notify == .ping && row.notify == .normal) else { return false }
            // Read on its own, so a wrong `target_seq` is `malformed` even when another member is
            // invalid.
            if let json = bodyJSON, json.member("t") == .string("unsend") {
                guard case .int(let targetSeq)? = json.member("target_seq"), row.retractSeq == targetSeq else { return false }
            }
        }
        return true
    }

    /// Step 7's other edge, checked before an envelope is held.
    public static func isTooOld(_ header: EnvelopeHeader, nowMs: UInt64, keeping: Keeping) -> Bool {
        let maxAge = header.envelopeClass == .ephemeral ? MessagesRules.typingMaxAgeMs : keeping.recipientMaxAgeMs
        return header.senderTs < nowMs - min(nowMs, maxAge)
    }

    /// The re-check of a held envelope whose body is gone: every step that needs none. Nil: a message
    /// of a member stood there. One held without its signature had its sender checked before.
    public static func checkHeader(_ p: EnvelopePlaintext, heldAt: Place, nowMs: UInt64, context: some OpeningContext) -> OpenOutcome? {
        let h = p.header
        if !p.sig.isEmpty {
            switch context.senderDevice(account: h.senderAccount, device: h.senderDevice, queue: heldAt.q) {
            case .unknown: return .unverified
            case .candidate(let key): return p.isSigned(by: key) ? .held : .failed(.forged)
            case .trusted(let key): guard p.isSigned(by: key) else { return .failed(.forged) }
            }
        }
        guard h.senderTs <= nowMs + MessagesRules.clockSkewAheadMs else { return .failed(.stale) }
        if context.hasReplay(ReplayKey(senderAccount: h.senderAccount, senderDevice: h.senderDevice, clientID: h.clientID)) { return .failed(.duplicate) }
        return switch context.membership(
            conversation: h.conversationID, version: h.membershipVersion, hash: h.membershipHash, sender: h.senderAccount, seq: heldAt.seq
        ) {
        case .needCommits: .needCommits
        case .notMember: .failed(.notMember)
        case .fork: .failed(.membershipFork)
        case .member: nil
        }
    }

    /// A re-check passes `row` nil and `heldAt`; both nil is an envelope that never came from the
    /// queue. `keeping`: how long a row may have waited for this device.
    public static func check(
        _ p: EnvelopePlaintext, row: QueueRowFields?, heldAt: Place? = nil, own: OwnIdentity, prekeyID: ID16, nowMs: UInt64,
        keeping: Keeping = .standard, context: some OpeningContext
    ) -> OpenOutcome {
        let h = p.header
        let place = row.map { Place(q: $0.q, seq: $0.seq) } ?? heldAt
        // Parsed at most once: here for a queue row (step 4 needs it), otherwise at step 9, after
        // the cheap checks.
        var bodyJSON: JSONValue? = row != nil ? (try? StrictJSON.parse(p.body)) : nil

        // 4. Bindings.
        guard bindingsHold(p, row: row, own: own, prekeyID: prekeyID, bodyJSON: bodyJSON) else { return .failed(.malformed) }

        // 5. Sender device. 6. Signature.
        switch context.senderDevice(account: h.senderAccount, device: h.senderDevice, queue: place?.q) {
        case .unknown:
            return .unverified
        case .candidate(let key):
            // Held only if it verifies against the candidate list (protocol §6 rule 2).
            return p.isSigned(by: key) ? .held : .failed(.forged)
        case .trusted(let key):
            guard p.isSigned(by: key) else { return .failed(.forged) }
        }

        // 7. Time. `typing` has its own, shorter window (§9). A held envelope's age was judged when
        // it came (`isTooOld`): what it waited for since may take any time.
        let ahead = nowMs + MessagesRules.clockSkewAheadMs
        let waited = heldAt != nil && h.envelopeClass != .ephemeral
        guard h.senderTs <= ahead, waited || !isTooOld(h, nowMs: nowMs, keeping: keeping) else { return .failed(.stale) }

        // 8. Replay. `typing` is never recorded.
        if h.envelopeClass != .ephemeral,
           context.hasReplay(ReplayKey(senderAccount: h.senderAccount, senderDevice: h.senderDevice, clientID: h.clientID))
        {
            return .failed(.duplicate)
        }

        // 9. Body, the matrix, `self` only from the own account, and the sizes only a resend may use.
        if row == nil { bodyJSON = try? StrictJSON.parse(p.body) }
        guard let bodyJSON, let body = try? Body.parse(bodyJSON), EnvelopeMatrix.allows(kind: body.kind, envelopeClass: h.envelopeClass, notify: h.notify)
        else { return .failed(.malformed) }
        if h.envelopeClass == .selfCopy, h.senderAccount != own.account { return .failed(.malformed) }
        if body.kind != .resend, p.body.count > MessagesRules.maxBodyBytes || p.bucket == MessagesRules.resendBucket {
            return .failed(.malformed)
        }
        if case .groupMeta(let commit, _) = body, commit != h.membershipHash { return .failed(.malformed) }
        // `ephemeral` envelopes are never queued.
        if place != nil, h.envelopeClass == .ephemeral { return .failed(.malformed) }

        // 10. Membership, at the chain version that covers the row's `seq`.
        switch context.membership(
            conversation: h.conversationID, version: h.membershipVersion, hash: h.membershipHash, sender: h.senderAccount,
            seq: place?.seq
        ) {
        case .needCommits: return .needCommits
        case .notMember: return .failed(.notMember)
        case .fork: return .failed(.membershipFork)
        case .member:
            // Any member may (§9 `group_meta`). Membership at the row's `seq` is the whole check,
            // so someone removed changes nothing after their removal.
            break
        }
        // A held envelope has lost its queue row, and with it the server's lowered value (the ping
        // cap): it never alerts.
        let ceiling: Notify = row?.notify ?? (heldAt != nil && h.notify == .ping ? .normal : h.notify)
        let mentionRanges = MessageMentions.ranges(inBody: bodyJSON)
        let notify = EnvelopeMatrix.effectiveNotify(
            ceiling, header: h, body: body, ownAccount: own.account, ownHandle: own.handle, ownName: own.name,
            mentionRanges: mentionRanges, isGroup: context.isGroup(conversation: h.conversationID)
        )
        return .accepted(OpenedEnvelope(plaintext: p, body: body, notify: notify, mentionRanges: mentionRanges))
    }
}
