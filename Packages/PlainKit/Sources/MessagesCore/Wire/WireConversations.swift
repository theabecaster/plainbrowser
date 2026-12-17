import Foundation

/// Conversations, commits and bundles (wire §5), read positions and mute (wire §7), requests and
/// blocks (wire §8).
extension Wire {
    /// This account's state in a conversation (wire §6 `conversation_state`, §8).
    public enum ConversationState: String, Wire.Model { case accepted, request, deleted }

    public enum ConversationKindName: String, Wire.Model { case dm, group }

    /// One entry of `GET /v1/conversations` (wire §5).
    public struct ConversationSummary: Wire.Model {
        public let id: ID16
        public let kind: ConversationKindName
        public let membershipVersion: UInt64
        public let state: ConversationState
        @Nullable public var mutedUntil: UInt64?

        enum CodingKeys: String, CodingKey {
            case id, kind, membershipVersion = "membership_version", state, mutedUntil = "muted_until"
        }
    }

    public struct ConversationsResponse: Wire.Model {
        public let conversations: [ConversationSummary]
    }

    /// `GET /v1/conversations/{id}` (wire §5). `generation` is the current DM request generation
    /// (wire §8).
    public struct ConversationResponse: Wire.Model {
        public struct Member: Wire.Model {
            public enum Role: String, Wire.Model { case member, admin }

            public let accountID: ID16
            public let role: Role
            public let state: ConversationState
            /// The member's accept statement, when the server holds one (wire §8).
            public let proof: AcceptProof?

            enum CodingKeys: String, CodingKey { case accountID = "account_id", role, state, proof }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                accountID = try c.decode(ID16.self, forKey: .accountID)
                role = try c.decode(Role.self, forKey: .role)
                state = try c.decode(ConversationState.self, forKey: .state)
                proof = AcceptProof(lenient: c, forKey: .proof)
            }
        }

        public let id: ID16
        public let kind: ConversationKindName
        public let membershipVersion: UInt64
        public let lastSeq: UInt64
        public let members: [Member]
        @Nullable public var mutedUntil: UInt64?
        public let generation: UInt64?

        enum CodingKeys: String, CodingKey {
            case id, kind, membershipVersion = "membership_version", lastSeq = "last_seq", members,
                 mutedUntil = "muted_until", generation
        }
    }

    /// A commit with its conversation `seq`, as `GET …/commits` and `membership_stale` carry it
    /// (wire §5, §14).
    public struct SeqCommit: Wire.Model {
        public let seq: UInt64
        public let commit: B64
        public let sig: B64

        public func parsed() throws -> SignedCommit { try SignedCommit(c: commit.data, sig: sig.data) }
    }

    /// `GET /v1/conversations/{id}/commits` (wire §5).
    public struct CommitsResponse: Wire.Model {
        public let membershipVersion: UInt64
        public let commits: [SeqCommit]

        enum CodingKeys: String, CodingKey { case membershipVersion = "membership_version", commits }
    }

    /// `POST /v1/conversations/{id}/commits` (wire §5), with an optional `control` bundle at the
    /// commit's new version.
    public struct CommitRequest: Wire.Model {
        public let commit: B64
        public let sig: B64
        public let bundle: BundleRequest?

        public init(_ commit: SignedCommit, bundle: BundleRequest? = nil) {
            self.commit = B64(commit.c)
            sig = B64(commit.sig)
            self.bundle = bundle
        }

        public func parsed() throws -> SignedCommit { try SignedCommit(c: commit.data, sig: sig.data) }
    }

    /// `bundle_seq` is null without a bundle (wire §5).
    public struct CommitResponse: Wire.Model {
        public let seq: UInt64
        public let membershipVersion: UInt64
        @Nullable public var bundleSeq: UInt64?
        public let duplicate: Bool

        enum CodingKeys: String, CodingKey {
            case seq, membershipVersion = "membership_version", bundleSeq = "bundle_seq", duplicate
        }
    }

    /// One envelope of a bundle or a typing request (wire §5, §10).
    public struct BundleEnvelope: Wire.Model {
        public let deviceID: ID16
        public let prekeyID: B64
        public let envelopeClass: EnvelopeClass
        public let notify: Notify
        public let enc: B64
        public let ct: B64

        public init(deviceID: ID16, prekeyID: ID16, envelopeClass: EnvelopeClass, notify: Notify, sealed: SealedEnvelope) {
            self.deviceID = deviceID
            self.prekeyID = B64(prekeyID.bytes)
            self.envelopeClass = envelopeClass
            self.notify = notify
            enc = B64(sealed.enc.raw)
            ct = B64(sealed.ct)
        }

        public func sealed() throws -> SealedEnvelope { SealedEnvelope(enc: try enc.bytes32(), ct: ct.data) }

        enum CodingKeys: String, CodingKey {
            case deviceID = "device_id", prekeyID = "prekey_id", envelopeClass = "class", notify, enc, ct
        }
    }

    /// The bundle object, `POST /v1/bundles` (wire §5). `retract_seq` is null unless an envelope
    /// has `notify` `retract`.
    public struct BundleRequest: Wire.Model {
        public let clientID: ID16
        public let conversationID: ID16
        public let membershipVersion: UInt64
        public let membershipHash: B64
        public let excluded: [ID16]
        @Nullable public var retractSeq: UInt64?
        /// The bundle hash, base64url SHA-256; the server recomputes it (`hash_mismatch`).
        public let hash: B64
        public let envelopes: [BundleEnvelope]
        /// Countdowns, tier B (docs/messages-api.md "Countdowns", chat-timer-plan §5.3): what the
        /// server may know of a countdown this bundle starts or changes, outside the hash. Never
        /// the words. Absent when the bundle carries none; a server without countdowns ignores it.
        public var countdown: CountdownStart?
        public var countdownChange: CountdownChange?

        public struct CountdownStart: Wire.Model {
            public let key: String
            public let durationS: UInt64
            public init(key: String, durationS: UInt64) {
                self.key = key
                self.durationS = durationS
            }
            enum CodingKeys: String, CodingKey { case key, durationS = "duration_s" }
        }

        public struct CountdownChange: Wire.Model {
            public let key: String
            public let addS: UInt64?
            public let cancel: Bool?
            public let unsend: Bool?
            public init(key: String, addS: UInt64? = nil, cancel: Bool? = nil, unsend: Bool? = nil) {
                self.key = key
                self.addS = addS
                self.cancel = cancel
                self.unsend = unsend
            }
            enum CodingKeys: String, CodingKey { case key, addS = "add_s", cancel, unsend }
        }

        /// Builds the body and its hash from the hash input.
        public init(_ input: BundleHashInput) throws {
            clientID = input.clientID
            conversationID = input.conversationID
            membershipVersion = input.membershipVersion
            membershipHash = B64(input.membershipHash.raw)
            excluded = input.excluded.sorted()
            retractSeq = input.retractSeq
            hash = B64(try input.hash().raw)
            envelopes = input.envelopes.map {
                BundleEnvelope(
                    deviceID: $0.deviceID, prekeyID: $0.prekeyID, envelopeClass: $0.envelopeClass, notify: $0.notify,
                    sealed: SealedEnvelope(enc: $0.enc, ct: $0.ct)
                )
            }
        }

        /// The hash input, so `hash()` can be recomputed and compared with `hash`.
        public func hashInput() throws -> BundleHashInput {
            BundleHashInput(
                clientID: clientID, conversationID: conversationID, membershipVersion: membershipVersion,
                membershipHash: try membershipHash.bytes32(), retractSeq: retractSeq, excluded: excluded,
                envelopes: try envelopes.map {
                    BundleHashInput.Envelope(
                        deviceID: $0.deviceID, prekeyID: try $0.prekeyID.id16(), envelopeClass: $0.envelopeClass,
                        notify: $0.notify, enc: try $0.enc.bytes32(), ct: $0.ct.data
                    )
                }
            )
        }

        enum CodingKeys: String, CodingKey {
            case clientID = "client_id", conversationID = "conversation_id", membershipVersion = "membership_version",
                 membershipHash = "membership_hash", excluded, retractSeq = "retract_seq", hash, envelopes
            case countdown, countdownChange = "countdown_change"
        }
    }

    /// `POST /v1/bundles` answer, first time and repeated (wire §5).
    public struct BundleResponse: Wire.Model {
        public let seq: UInt64
        public let acceptedAt: UInt64
        public let duplicate: Bool

        enum CodingKeys: String, CodingKey { case seq, acceptedAt = "accepted_at", duplicate }
    }

    /// `POST /v1/conversations/{id}/typing`: `ephemeral` envelopes (wire §5, §10).
    public struct TypingRequest: Wire.Model {
        public let membershipVersion: UInt64
        public let envelopes: [BundleEnvelope]

        public init(membershipVersion: UInt64, envelopes: [BundleEnvelope]) {
            self.membershipVersion = membershipVersion
            self.envelopes = envelopes
        }

        enum CodingKeys: String, CodingKey { case membershipVersion = "membership_version", envelopes }
    }

    /// `DELETE /v1/conversations/{id}/request`: only the current generation is deleted (wire §8).
    public struct RequestDelete: Wire.Model {
        public let generation: UInt64

        public init(generation: UInt64) { self.generation = generation }
    }

    /// `POST /v1/conversations/{id}/read` body and answer: `{"seq": s}` (wire §7). The answer is
    /// the account's read position.
    public struct ReadPosition: Wire.Model {
        public let seq: UInt64

        public init(seq: UInt64) { self.seq = seq }
    }

    /// `GET /v1/unread` (wire §7): the account's counted rows above its read position, per
    /// conversation, from one snapshot. A conversation with none is left out.
    public struct UnreadSummary: Wire.Model {
        public struct Entry: Wire.Model {
            public let id: ID16
            public let unread: UInt64
            public let pings: UInt64
            public let readSeq: UInt64
            /// The highest `seq` the count covered.
            public let lastSeq: UInt64

            enum CodingKeys: String, CodingKey { case id, unread, pings, readSeq = "read_seq", lastSeq = "last_seq" }
        }

        /// The account's read position in a conversation it is a member of.
        public struct Read: Wire.Model {
            public let id: ID16
            public let seq: UInt64
        }

        public let badge: UInt64
        public let conversations: [Entry]
        /// Every read position of the account's conversations, unread or not (absent from a
        /// server before 2026-12-05).
        public let reads: [Read]?
    }

    /// `PUT /v1/conversations/{id}/mute`: `until` is always sent, null for "until unmuted" (wire §7).
    public struct MuteRequest: Wire.Model {
        @Nullable public var until: UInt64?

        public init(until: UInt64?) { self.until = until }
    }

    /// `GET /v1/friends` (wire §8 "Friends"): the account's friends, from the server's friendships.
    public struct FriendsResponse: Wire.Model {
        public struct Entry: Wire.Model {
            public let accountID: ID16
            public let handle: String

            enum CodingKeys: String, CodingKey { case accountID = "account_id", handle }
        }

        public let friends: [Entry]
    }

    /// `GET /v1/blocks` (wire §8).
    public struct BlocksResponse: Wire.Model {
        public let accounts: [ID16]
        /// How many times the server's database was restored to an earlier point (operations
        /// 7.4); nil from a server before it was sent.
        public let restores: UInt64?
    }
}
