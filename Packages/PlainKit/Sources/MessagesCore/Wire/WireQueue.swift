import Foundation

/// The device queue: rows, pages and acknowledgement (wire §6).
extension Wire {
    /// Wire §6: one sealed envelope with the cleartext fields the sealed header must repeat.
    /// `notify` may be `normal` where the header says `ping` (the ping cap).
    public struct EnvelopeRow: Wire.Model {
        public let q: UInt64
        public let seq: UInt64
        public let at: UInt64
        public let conversationID: ID16
        public let senderAccount: ID16
        public let senderDevice: ID16
        public let clientID: ID16
        public let envelopeClass: EnvelopeClass
        public let notify: Notify
        @Nullable public var retractSeq: UInt64?
        public let prekeyID: B64
        public let enc: B64
        public let ct: B64

        /// Compared with the sealed header (protocol §8).
        public var fields: QueueRowFields {
            QueueRowFields(
                q: q, seq: seq, conversationID: conversationID, senderAccount: senderAccount, senderDevice: senderDevice,
                clientID: clientID, envelopeClass: envelopeClass, notify: notify, retractSeq: retractSeq
            )
        }

        public func sealed() throws -> SealedEnvelope { SealedEnvelope(enc: try enc.bytes32(), ct: ct.data) }

        public func prekey() throws -> ID16 { try prekeyID.id16() }

        enum CodingKeys: String, CodingKey {
            case q, seq, at, conversationID = "conversation_id", senderAccount = "sender_account",
                 senderDevice = "sender_device", clientID = "client_id", envelopeClass = "class", notify,
                 retractSeq = "retract_seq", prekeyID = "prekey_id", enc, ct
        }

        /// Only what names the message, with nothing left to open: it ends as `undecryptable`
        /// (protocol §11), at its place.
        init(identityOnly decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            q = try c.decode(UInt64.self, forKey: .q)
            seq = try c.decode(UInt64.self, forKey: .seq)
            at = try c.decode(UInt64.self, forKey: .at)
            conversationID = try c.decode(ID16.self, forKey: .conversationID)
            senderAccount = try c.decode(ID16.self, forKey: .senderAccount)
            senderDevice = try c.decode(ID16.self, forKey: .senderDevice)
            clientID = try c.decode(ID16.self, forKey: .clientID)
            envelopeClass = try c.decode(EnvelopeClass.self, forKey: .envelopeClass)
            notify = .none
            _retractSeq = Nullable(wrappedValue: nil)
            prekeyID = B64(Data())
            enc = B64(Data())
            ct = B64(Data())
        }
    }

    /// A `commit` row (wire §6): one membership commit of a conversation.
    public struct CommitRow: Wire.Model {
        public let q: UInt64
        public let seq: UInt64
        public let at: UInt64
        public let conversationID: ID16
        public let commit: B64
        public let sig: B64

        public func parsed() throws -> SignedCommit { try SignedCommit(c: commit.data, sig: sig.data) }

        enum CodingKeys: String, CodingKey { case q, seq, at, conversationID = "conversation_id", commit, sig }
    }

    /// A `device_list` row (wire §6): an account published a new list.
    public struct DeviceListRow: Wire.Model {
        public let q: UInt64
        public let at: UInt64
        public let accountID: ID16
        public let list: SignedList

        enum CodingKeys: String, CodingKey { case q, at, accountID = "account_id", list }
    }

    /// An `account_deleted` row (wire §6).
    public struct AccountDeletedRow: Wire.Model {
        public let q: UInt64
        public let at: UInt64
        public let accountID: ID16

        enum CodingKeys: String, CodingKey { case q, at, accountID = "account_id" }
    }

    /// This account's state changed on another device or by the server (wire §6). `generation` is
    /// set for DM requests, else null.
    public struct ConversationStateRow: Wire.Model {
        public let q: UInt64
        public let at: UInt64
        public let conversationID: ID16
        public let state: ConversationState
        @Nullable public var generation: UInt64?
        @Nullable public var mutedUntil: UInt64?

        enum CodingKeys: String, CodingKey {
            case q, at, conversationID = "conversation_id", state, generation, mutedUntil = "muted_until"
        }
    }

    /// Wire §6, §8: the sender's outbox may release held items. `proof`: the accepting device's
    /// signed statement; absent from an old build or server.
    public struct RequestAcceptedRow: Wire.Model {
        public let q: UInt64
        public let at: UInt64
        public let conversationID: ID16
        public let accountID: ID16
        public let proof: AcceptProof?

        enum CodingKeys: String, CodingKey { case q, at, conversationID = "conversation_id", accountID = "account_id", proof }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            q = try c.decode(UInt64.self, forKey: .q)
            at = try c.decode(UInt64.self, forKey: .at)
            conversationID = try c.decode(ID16.self, forKey: .conversationID)
            accountID = try c.decode(ID16.self, forKey: .accountID)
            proof = AcceptProof(lenient: c, forKey: .proof)
        }
    }

    /// An accept statement as it travels (wire §8). A member that is there but does not read as one
    /// is `unreadable`: never an accept, and never the same as no proof.
    public enum AcceptProof: Wire.Model {
        case signed(SignedAccept)
        case unreadable

        private struct Raw: Codable {
            let ap: B64
            let sig: B64
        }

        public init(_ signed: SignedAccept) { self = .signed(signed) }

        /// Nil only when the member is absent or null.
        init?<K: CodingKey>(lenient c: KeyedDecodingContainer<K>, forKey key: K) {
            guard c.contains(key), (try? c.decodeNil(forKey: key)) != true else { return nil }
            self = (try? c.decode(AcceptProof.self, forKey: key)) ?? .unreadable
        }

        public init(from decoder: Decoder) throws {
            guard let raw = try? Raw(from: decoder), let signed = try? SignedAccept(ap: raw.ap.data, sig: raw.sig.data) else {
                self = .unreadable
                return
            }
            self = .signed(signed)
        }

        public func encode(to encoder: Encoder) throws {
            switch self {
            case .signed(let s): try Raw(ap: B64(s.ap), sig: B64(s.sig)).encode(to: encoder)
            case .unreadable: try [String: String]().encode(to: encoder)
            }
        }
    }

    /// `POST /v1/conversations/{id}/accept` with the device's statement (wire §8).
    public struct AcceptRequest: Wire.Model {
        public let proof: AcceptProof
        public init(_ signed: SignedAccept) { proof = .signed(signed) }
    }

    /// An old server answers 204 with no body.
    public struct AcceptResponse: Wire.Model {
        public let proof: Bool
    }

    /// A `block` row (wire §6, §8): this account blocked or unblocked someone on another device.
    public struct BlockRow: Wire.Model {
        public let q: UInt64
        public let at: UInt64
        public let accountID: ID16
        public let blocked: Bool

        enum CodingKeys: String, CodingKey { case q, at, accountID = "account_id", blocked }
    }

    /// A `void` row (wire §6): withdrawn after it was queued. Processed by ignoring it.
    public struct VoidRow: Wire.Model {
        public let q: UInt64
        public let at: UInt64

        public init(q: UInt64, at: UInt64) {
            self.q = q
            self.at = at
        }
    }

    /// By `kind` (wire §6). A kind this client does not know decodes as `unknown` as long as it has
    /// `q`: it is acknowledged and ignored. So does a known kind whose members do not read, or one
    /// such row would fail its whole page each time; an envelope keeps what names its message.
    public enum QueueRow: Wire.Model {
        case envelope(EnvelopeRow)
        case commit(CommitRow)
        case deviceList(DeviceListRow)
        case accountDeleted(AccountDeletedRow)
        case conversationState(ConversationStateRow)
        case requestAccepted(RequestAcceptedRow)
        case block(BlockRow)
        case void(VoidRow)
        case unknown(kind: String, q: UInt64)

        private enum Keys: String, CodingKey { case kind, q }

        public var q: UInt64 {
            switch self {
            case .envelope(let r): r.q
            case .commit(let r): r.q
            case .deviceList(let r): r.q
            case .accountDeleted(let r): r.q
            case .conversationState(let r): r.q
            case .requestAccepted(let r): r.q
            case .block(let r): r.q
            case .void(let r): r.q
            case .unknown(_, let q): q
            }
        }

        public var kind: String {
            switch self {
            case .envelope: "envelope"
            case .commit: "commit"
            case .deviceList: "device_list"
            case .accountDeleted: "account_deleted"
            case .conversationState: "conversation_state"
            case .requestAccepted: "request_accepted"
            case .block: "block"
            case .void: "void"
            case .unknown(let kind, _): kind
            }
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            let kind = try c.decode(String.self, forKey: .kind)
            do {
                switch kind {
                case "envelope": self = .envelope(try EnvelopeRow(from: decoder))
                case "commit": self = .commit(try CommitRow(from: decoder))
                case "device_list": self = .deviceList(try DeviceListRow(from: decoder))
                case "account_deleted": self = .accountDeleted(try AccountDeletedRow(from: decoder))
                case "conversation_state": self = .conversationState(try ConversationStateRow(from: decoder))
                case "request_accepted": self = .requestAccepted(try RequestAcceptedRow(from: decoder))
                case "block": self = .block(try BlockRow(from: decoder))
                case "void": self = .void(try VoidRow(from: decoder))
                default: self = .unknown(kind: kind, q: try c.decode(UInt64.self, forKey: .q))
                }
            } catch {
                if kind == "envelope", let row = try? EnvelopeRow(identityOnly: decoder) {
                    self = .envelope(row)
                } else {
                    self = .unknown(kind: kind, q: try c.decode(UInt64.self, forKey: .q))
                }
            }
        }

        public func encode(to encoder: Encoder) throws {
            switch self {
            case .envelope(let r): try r.encode(to: encoder)
            case .commit(let r): try r.encode(to: encoder)
            case .deviceList(let r): try r.encode(to: encoder)
            case .accountDeleted(let r): try r.encode(to: encoder)
            case .conversationState(let r): try r.encode(to: encoder)
            case .requestAccepted(let r): try r.encode(to: encoder)
            case .block(let r): try r.encode(to: encoder)
            case .void(let r): try r.encode(to: encoder)
            case .unknown(_, let q):
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(q, forKey: .q)
            }
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(kind, forKey: .kind)
        }
    }

    /// Rows below the queue number may still use the prekey (wire §6).
    public struct RetiredPrekey: Wire.Model {
        public let prekeyID: B64
        public let watermark: UInt64

        enum CodingKeys: String, CodingKey { case prekeyID = "prekey_id", watermark }
    }

    /// `GET /v1/queue` (wire §6): one snapshot of rows, `head`, `expired_through` and retired
    /// prekeys.
    public struct QueuePage: Wire.Model {
        public let rows: [QueueRow]
        public let head: UInt64
        public let expiredThrough: UInt64
        public let retiredPrekeys: [RetiredPrekey]

        enum CodingKeys: String, CodingKey {
            case rows, head, expiredThrough = "expired_through", retiredPrekeys = "retired_prekeys"
        }
    }

    /// `POST /v1/queue/ack` (wire §6).
    public struct AckRequest: Wire.Model {
        public let through: UInt64

        public init(through: UInt64) { self.through = through }
    }

    public struct AckResponse: Wire.Model {
        public let ackedThrough: UInt64

        enum CodingKeys: String, CodingKey { case ackedThrough = "acked_through" }
    }
}
