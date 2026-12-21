import Foundation

/// This device, as the opening checks need it.
public struct OwnIdentity: Equatable, Sendable {
    public let account: ID16
    public let device: ID16
    /// The account's current handle, for the `ping` rule; nil when unknown.
    public let handle: String?
    /// The account's current shown name, for the `ping` rule of mention ranges; nil when unknown.
    public var name: String?

    public init(account: ID16, device: ID16, handle: String?, name: String? = nil) {
        self.account = account
        self.device = device
        self.handle = handle
        self.name = name
    }

    /// The same identity with its current shown name.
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

/// The one idempotency key (protocol §11, storage R1): this envelope is consumed on this device.
public struct ReplayKey: Hashable, Sendable {
    public let senderAccount: ID16
    public let senderDevice: ID16
    public let clientID: ID16

    public init(senderAccount: ID16, senderDevice: ID16, clientID: ID16) {
        self.senderAccount = senderAccount
        self.senderDevice = senderDevice
        self.clientID = clientID
    }

    /// A record is kept 61 days from the id's own time; an envelope older than that is `stale`
    /// before the record could be missed (storage I2).
    public func isExpired(nowMs: UInt64) -> Bool {
        guard let ts = Identifiers.clientIDTimestamp(clientID) else { return true }
        return nowMs > ts && nowMs - ts > MessagesRules.replayRecordTTLMs
    }
}

/// What the sender's device is to this device at the envelope's place in the queue (step 5).
public enum SenderDeviceLookup: Equatable, Sendable {
    /// In the sender account's accepted list (own list for `self`), contact `tofu` or `verified`.
    case trusted(Bytes32)
    /// The contact is `changed` and the device is in the candidate list.
    case candidate(Bytes32)
    /// Not known: fetch the list and retry once; still unknown is `unverified`.
    case unknown
}

public enum MembershipVerdict: Equatable, Sendable {
    /// The version and hash are the chain's at the row's `seq`, and the sender is a member there.
    case member(isAdmin: Bool)
    case notMember
    case fork
    /// The envelope names a version above the receive state: fetch and validate the commits
    /// through it, then check again (protocol §10 rule 4).
    case needCommits
}

/// What the opening checks read from trust, replay and membership state. The storage lane backs it
/// with `messages.sqlite` inside the ingest transaction; tests back it with values.
public protocol OpeningContext {
    /// `queue` is the row's queue number, or nil for an envelope that did not come from the queue
    /// (checked against the current accepted list only, protocol §5).
    func senderDevice(account: ID16, device: ID16, queue: UInt64?) -> SenderDeviceLookup
    func hasReplay(_ key: ReplayKey) -> Bool
    /// `seq` is the row's, or nil for an `ephemeral` envelope (checked against the receive state).
    func membership(conversation: ID16, version: UInt64, hash: Bytes32, sender: ID16, seq: UInt64?) -> MembershipVerdict
    /// Whether the conversation is a group: only a group's mentions can keep `ping` (design §4.3).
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
    /// The body's accepted `mention_ranges`, cached from the single body JSON parse.
    public let mentionRanges: [MentionRange]

    /// For an effect that passed `Opening.check` earlier and was parked until its target came
    /// (storage `pending_effect`).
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
    /// Stored decrypted, marked pending, up to 7 days; re-checked from step 5 when the list arrives.
    case unverified
    /// Stored decrypted, marked held; re-checked from step 5 after Accept.
    case held
    /// Fetch the commits through the envelope's version, then check again.
    case needCommits
    case failed(OpenFailure)
}

/// Steps 4 to 10 of protocol §8 "Opening", in order; the first failure decides.
public enum Opening {
    /// Where a held or pending envelope's row stood in the queue: its re-check runs at that place
    /// (protocol §10 rule 3: "re-checked against the version that covered their own `seq`"), not
    /// against whatever is current when it runs.
    public struct Place: Equatable, Sendable {
        public let q: UInt64
        public let seq: UInt64

        public init(q: UInt64, seq: UInt64) {
            self.q = q
            self.seq = seq
        }
    }

    /// Step 4: the sealed header names this device and its prekey, the body is the one it
    /// hashes, and it repeats the queue row's cleartext fields. Checked when the row comes, before
    /// anything is stored to be checked later (a later check has no row to compare with).
    public static func bindingsHold(_ p: EnvelopePlaintext, row: QueueRowFields?, own: OwnIdentity, prekeyID: ID16) -> Bool {
        let bodyJSON = row != nil ? (try? StrictJSON.parse(p.body)) : nil
        return bindingsHold(p, row: row, own: own, prekeyID: prekeyID, bodyJSON: bodyJSON)
    }

    private static func bindingsHold(
        _ p: EnvelopePlaintext, row: QueueRowFields?, own: OwnIdentity, prekeyID: ID16, bodyJSON: JSONValue?
    ) -> Bool {
        let h = p.header
        guard h.recipientAccount == own.account, h.recipientDevice == own.device, h.prekeyID == prekeyID,
              Crypto.sha256(p.body) == h.bodyHash
        else { return false }
        if let row {
            guard h.conversationID == row.conversationID, h.senderAccount == row.senderAccount,
                  h.senderDevice == row.senderDevice, h.clientID == row.clientID, h.envelopeClass == row.envelopeClass
            else { return false }
            // A row may carry `normal` where the header says `ping` (the server's ping cap lowers,
            // never raises); no other difference.
            guard h.notify == row.notify || (h.notify == .ping && row.notify == .normal) else { return false }
            // Read on its own, so an unsend with a wrong `target_seq` is `malformed` here even when
            // another member of its body is invalid.
            if let json = bodyJSON, json.member("t") == .string("unsend") {
                guard case .int(let targetSeq)? = json.member("target_seq"), row.retractSeq == targetSeq else { return false }
            }
        }
        return true
    }

    /// `row` is the queue row on first processing. A re-check passes `row` nil and `heldAt`, the
    /// row's stored place; both nil is an envelope that never came from the queue.
    public static func check(
        _ p: EnvelopePlaintext, row: QueueRowFields?, heldAt: Place? = nil, own: OwnIdentity, prekeyID: ID16, nowMs: UInt64,
        context: some OpeningContext
    ) -> OpenOutcome {
        let h = p.header
        let place = row.map { Place(q: $0.q, seq: $0.seq) } ?? heldAt
        // Parse the body JSON at most once: up front only when `row != nil` (step 4 checks
        // `unsend.target_seq`), otherwise deferred until step 9 after cheap checks succeed.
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

        // 7. Time. `typing` has its own, shorter window (§9).
        let ahead = nowMs + MessagesRules.clockSkewAheadMs
        let maxAge = h.envelopeClass == .ephemeral ? MessagesRules.typingMaxAgeMs : MessagesRules.recipientMaxAgeMs
        guard h.senderTs <= ahead, h.senderTs >= nowMs - min(nowMs, maxAge) else { return .failed(.stale) }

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
            // Any member names the group and sets its photo (§9 `group_meta`, 2026-12-09; before,
            // admins only): being a member at the version that covers the row's `seq` is the
            // whole check, so someone removed changes nothing after their removal.
            break
        }
        // A held envelope re-checked later has lost its queue row, and with it the server's
        // lowered value (the ping cap): it never counts as a mention or a reply to this account
        // (lower, never raise).
        let ceiling: Notify = row?.notify ?? (heldAt != nil && h.notify == .ping ? .normal : h.notify)
        let mentionRanges = MessageMentions.ranges(inBody: bodyJSON)
        let notify = EnvelopeMatrix.effectiveNotify(
            ceiling, header: h, body: body, ownAccount: own.account, ownHandle: own.handle, ownName: own.name,
            mentionRanges: mentionRanges, isGroup: context.isGroup(conversation: h.conversationID)
        )
        return .accepted(OpenedEnvelope(plaintext: p, body: body, notify: notify, mentionRanges: mentionRanges))
    }
}
