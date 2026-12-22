import CryptoKit
import Foundation

/// The trust snapshot the app writes for its extensions (protocol §14): everything the NSE and the
/// Share extension may trust, as of one generation. The app is the only writer; an extension that
/// cannot read it whole fails closed.
public struct TrustSnapshot: Equatable, Sendable {
    public struct Contact: Equatable, Sendable {
        public var accountID: ID16
        public var handle: String
        public var name: String
        /// A file name in `Messages/avatars/`: the SHA-256 of the file's bytes, as hex.
        public var avatar: String?
        public var keyState: KeyState
        public var accountKey: Bytes32
        public var list: SignedDeviceList
        public var removed: [ID16]
        public var blocked: Bool

        public init(
            accountID: ID16, handle: String, name: String, avatar: String?, keyState: KeyState, accountKey: Bytes32,
            list: SignedDeviceList, removed: [ID16], blocked: Bool
        ) {
            self.accountID = accountID
            self.handle = handle
            self.name = name
            self.avatar = avatar
            self.keyState = keyState
            self.accountKey = accountKey
            self.list = list
            self.removed = removed
            self.blocked = blocked
        }

        /// The snapshot row of a pinned contact: its pin and accepted list, never a candidate.
        public init(_ trust: ContactTrust, handle: String, name: String, avatar: String?, blocked: Bool) {
            self.init(
                accountID: trust.accountID, handle: handle, name: name, avatar: avatar, keyState: trust.state,
                accountKey: trust.pinnedKey, list: trust.head, removed: trust.removed.keys.sorted(), blocked: blocked
            )
        }
    }

    public enum ConversationState: String, Sendable { case accepted, request }

    public struct Conversation: Equatable, Sendable {
        public var id: ID16
        public var kind: ConversationKind
        public var name: String?
        public var avatar: String?
        public var membershipVersion: UInt64
        public var membershipHash: Bytes32
        public var members: [Member]
        public var state: ConversationState
        public var mutedUntil: UInt64?
        /// Hide Media is on: notifications say the kind only and attach no picture.
        public var hidesMedia = false
        /// A message here is marked hidden: an unsend's row is removed, never rebuilt from the
        /// sender's previous message (which may be the hidden one).
        public var hasHidden = false
        /// The messages marked hidden here (their client ids): a push of one, opened before or
        /// after its Hide, says only "Hidden message".
        public var hiddenMessages: Set<ID16> = []

        public init(
            id: ID16, kind: ConversationKind, name: String?, avatar: String?, membershipVersion: UInt64,
            membershipHash: Bytes32, members: [Member], state: ConversationState, mutedUntil: UInt64?,
            hidesMedia: Bool = false, hasHidden: Bool = false, hiddenMessages: Set<ID16> = []
        ) {
            self.id = id
            self.kind = kind
            self.name = name
            self.avatar = avatar
            self.membershipVersion = membershipVersion
            self.membershipHash = membershipHash
            self.members = members
            self.state = state
            self.mutedUntil = mutedUntil
            self.hidesMedia = hidesMedia
            self.hasHidden = hasHidden || !hiddenMessages.isEmpty
            self.hiddenMessages = hiddenMessages
        }
    }

    public static let version: UInt64 = 1

    public var generation: UInt64
    public var generatedAt: UInt64
    public var accountID: ID16
    public var deviceID: ID16
    public var selfHandle: String
    /// The account's own shown name (2026-12-09, group mentions): what a mention of it covers.
    /// Optional in the file, so a snapshot written before it still reads.
    public var selfName: String?
    public var contacts: [Contact]
    /// Most recently active first: when the file would pass 1 MiB, conversations are left out
    /// from the end, which an extension treats as unknown.
    public var conversations: [Conversation]
    public var selfList: SignedDeviceList

    public init(
        generation: UInt64, generatedAt: UInt64, accountID: ID16, deviceID: ID16, selfHandle: String,
        contacts: [Contact], conversations: [Conversation], selfList: SignedDeviceList
    ) {
        self.generation = generation
        self.generatedAt = generatedAt
        self.accountID = accountID
        self.deviceID = deviceID
        self.selfHandle = selfHandle
        self.contacts = contacts
        self.conversations = conversations
        self.selfList = selfList
    }

    public func contact(_ account: ID16) -> Contact? { contacts.first { $0.accountID == account } }
    public func conversation(_ id: ID16) -> Conversation? { conversations.first { $0.id == id } }

    // MARK: encoding

    private static func list(_ l: SignedDeviceList) -> JSONValue {
        .object([.init("dl", .string(Base64URL.encode(l.dl))), .init("sig", .string(Base64URL.encode(l.sig)))])
    }

    private func json(conversations count: Int) -> JSONValue {
        func optional(_ name: String, _ v: String?) -> [JSONValue.Member] { v.map { [.init(name, .string($0))] } ?? [] }
        let contacts: [JSONValue] = contacts.map { c in
            .object(
                [
                    .init("account_id", .string(c.accountID.uuidString)), .init("handle", .string(c.handle)),
                    .init("name", .string(c.name)),
                ] + optional("avatar", c.avatar) + [
                    .init("key_state", .string(c.keyState.rawValue)),
                    .init("account_key", .string(Base64URL.encode(c.accountKey.raw))), .init("list", Self.list(c.list)),
                    .init("list_version", .int(c.list.list.version)),
                    .init("removed", .array(c.removed.map { .string($0.uuidString) })), .init("blocked", .bool(c.blocked)),
                ]
            )
        }
        let conversations: [JSONValue] = conversations.prefix(count).map { c in
            .object(
                [.init("id", .string(c.id.uuidString)), .init("kind", .string(c.kind == .dm ? "dm" : "group"))]
                    + optional("name", c.name) + optional("avatar", c.avatar) + [
                        .init("membership_version", .int(c.membershipVersion)),
                        .init("membership_hash", .string(Base64URL.encode(c.membershipHash.raw))),
                        .init("members", .array(c.members.map {
                            .object([
                                .init("account_id", .string($0.account.uuidString)),
                                .init("role", .string($0.role == .admin ? "admin" : "member")),
                            ])
                        })),
                        .init("state", .string(c.state.rawValue)),
                    ] + (c.mutedUntil.map { [.init("muted_until", .int($0))] } ?? [])
                    + (c.hidesMedia ? [.init("hides_media", .bool(true))] : [])
                    + (c.hasHidden ? [.init("has_hidden", .bool(true))] : [])
                    + (c.hiddenMessages.isEmpty ? [] : [
                        .init("hidden_messages", .array(c.hiddenMessages.map(\.uuidString).sorted().map { .string($0) })),
                    ])
            )
        }
        return .object([
            .init("v", .int(Self.version)), .init("generation", .int(generation)), .init("generated_at", .int(generatedAt)),
            .init("account_id", .string(accountID.uuidString)), .init("device_id", .string(deviceID.uuidString)),
            .init("self_handle", .string(selfHandle)),
        ] + (selfName.map { [.init("self_name", .string($0))] } ?? []) + [
            .init("contacts", .array(contacts)),
            .init("conversations", .array(conversations)), .init("self_list", Self.list(selfList)),
        ])
    }

    /// The file's bytes: 32 bytes of MAC, then the JSON. At most 1 MiB; past that the least
    /// recently active conversations are left out. Nil when even the contacts alone do not fit.
    public func file(key: Data, maxBytes: Int = MessagesRules.snapshotMaxBytes) -> Data? {
        var count = conversations.count
        while true {
            let json = json(conversations: count).serialized()
            if json.count + 32 <= maxBytes { return TrustSnapshotFile.mac(key: key, json: json).raw + json }
            guard count > 0 else { return nil }
            // Drop a tenth at a time: the file is rebuilt at most a few dozen times.
            count -= max(1, count / 10)
        }
    }

    // MARK: decoding

    /// Reads a snapshot file, failing closed (protocol §14 "Fail-closed rules"): nil when the MAC
    /// is wrong, `v` is unknown, any required member is missing or of the wrong type, the file is
    /// over 1 MiB, or its account or device differ from the Keychain's.
    public static func read(file: Data, key: Data, account: ID16, device: ID16) -> TrustSnapshot? {
        let file = Data(file)
        guard key.count == 32, file.count > 32, file.count <= MessagesRules.snapshotMaxBytes else { return nil }
        let json = file.dropFirst(32)
        var labelled = ByteWriter(capacity: 32 + json.count)
        labelled.label("plain.snapshot.v1")
        labelled.bytes(json)
        // Constant-time comparison of the MAC.
        guard HMAC<SHA256>.isValidAuthenticationCode(file.prefix(32), authenticating: labelled.data, using: SymmetricKey(data: key)),
              let snapshot = try? parse(Data(json)), snapshot.accountID == account, snapshot.deviceID == device
        else { return nil }
        return snapshot
    }

    private static func list(_ o: JSONObjectReader, _ name: String) throws -> SignedDeviceList {
        let l = try o.object(name)
        return try SignedDeviceList(dl: try l.data("dl"), sig: try l.data("sig"))
    }

    private static func parse(_ json: Data) throws -> TrustSnapshot {
        let value = try StrictJSON.parse(json)
        guard !value.hasOtherNumber else { throw BodyError.malformed }
        let o = try JSONObjectReader(value)
        guard try o.int("v") == version else { throw BodyError.malformed }
        let contacts = try o.array("contacts").map { item -> Contact in
            let c = try JSONObjectReader(item)
            guard let state = KeyState(rawValue: try c.string("key_state")) else { throw BodyError.malformed }
            let contact = Contact(
                accountID: try c.id("account_id"), handle: try c.string("handle"), name: try c.string("name"),
                avatar: try c.optional("avatar", nullIsAbsent: true, c.string), keyState: state,
                accountKey: try c.bytes32("account_key"), list: try list(c, "list"), removed: try c.ids("removed"),
                blocked: try c.bool("blocked")
            )
            // The row must agree with itself: the list is this account's, under the pinned key.
            guard contact.list.list.accountID == contact.accountID, contact.list.list.accountKey == contact.accountKey,
                  try c.int("list_version") == contact.list.list.version
            else { throw BodyError.malformed }
            return contact
        }
        let conversations = try o.array("conversations").map { item -> Conversation in
            let c = try JSONObjectReader(item)
            let kind: ConversationKind
            switch try c.string("kind") {
            case "dm": kind = .dm
            case "group": kind = .group
            default: throw BodyError.malformed
            }
            guard let state = ConversationState(rawValue: try c.string("state")) else { throw BodyError.malformed }
            let members = try c.array("members").map { m -> Member in
                let r = try JSONObjectReader(m)
                switch try r.string("role") {
                case "admin": return Member(account: try r.id("account_id"), role: .admin)
                case "member": return Member(account: try r.id("account_id"), role: .member)
                default: throw BodyError.malformed
                }
            }
            return Conversation(
                id: try c.id("id"), kind: kind, name: try c.optional("name", nullIsAbsent: true, c.string),
                avatar: try c.optional("avatar", nullIsAbsent: true, c.string), membershipVersion: try c.int("membership_version"),
                membershipHash: try c.bytes32("membership_hash"), members: members, state: state,
                mutedUntil: try c.optional("muted_until", nullIsAbsent: true, c.int),
                hidesMedia: try c.optional("hides_media", nullIsAbsent: true, c.bool) ?? false,
                hasHidden: try c.optional("has_hidden", nullIsAbsent: true, c.bool) ?? false,
                hiddenMessages: Set(try c.optional("hidden_messages", nullIsAbsent: true, c.ids) ?? [])
            )
        }
        let selfList = try list(o, "self_list")
        let snapshot = TrustSnapshot(
            generation: try o.int("generation"), generatedAt: try o.int("generated_at"), accountID: try o.id("account_id"),
            deviceID: try o.id("device_id"), selfHandle: try o.string("self_handle"), contacts: contacts,
            conversations: conversations, selfList: selfList
        )
        guard selfList.list.accountID == snapshot.accountID else { throw BodyError.malformed }
        var named = snapshot
        named.selfName = try o.optional("self_name", nullIsAbsent: true, o.string)
        return named
    }

    // MARK: avatars

    /// An avatar file is named by the SHA-256 of its bytes and is at most 64 KiB; a reader checks
    /// the name against the bytes.
    public static func avatarFileName(_ bytes: Data) -> String { Crypto.sha256(bytes).hex }

    public static func isValidAvatar(name: String, bytes: Data) -> Bool {
        bytes.count <= MessagesRules.snapshotAvatarMaxBytes && avatarFileName(bytes) == name
    }
}

/// What the NSE does with one push (protocol §8 "Opening in the NSE").
public enum NSEOutcome: Equatable, Sendable {
    /// Every step passed: show the content, with the header's `notify` after the `ping` rule.
    case show(OpenedEnvelope)
    /// Any failure of a message push: the passive generic "New message" with no sound.
    case generic
    /// A filtered unsend push: remove the conversation's rows that show the unsent message, and
    /// rebuild the row from `previous` only when it is given here. `targetSeq` is the sender's
    /// signed word for the message's place, never the push's plain `s`, which the server chose.
    case unsend(conversation: ID16, target: ID16, targetSeq: UInt64, rebuild: Body.UnsendPrevious?)
    /// A clear or unsend push that fails a step changes nothing.
    case nothing
}

/// The NSE's reduced procedure: no history, no fetch of lists, no writes, no replay record. It
/// shows content only if every step passes against the trust snapshot.
public enum NSEOpening {
    public enum PushKind: Sendable { case messages, mentions, unsend }

    /// The conversation a clear push names: the one whose push ref, recomputed from the snapshot's
    /// conversation ids and this device's push secret, equals `r`. Nil: change nothing.
    public static func conversation(forRef r: String, snapshot: TrustSnapshot, pushSecret: Data) -> ID16? {
        snapshot.conversations.first { PushRef.ref(pushSecret: pushSecret, conversation: $0.id) == r }?.id
    }

    /// `rs` is the push's read position, for the unsend rebuild rule.
    public static func open(
        _ sealed: SealedEnvelope, kind: PushKind, ref r: String, rs: UInt64, prekey: PrekeyPrivate?, snapshot: TrustSnapshot,
        pushSecret: Data, nowMs: UInt64
    ) -> NSEOutcome {
        let failure: NSEOutcome = kind == .unsend ? .nothing : .generic
        // 1. Steps 1 to 3 of "Opening", with the prekey from the shared Keychain.
        guard let prekey,
              let p = try? Envelope.open(sealed, prekey: prekey, recipientAccount: snapshot.accountID, recipientDevice: snapshot.deviceID)
        else { return failure }
        let h = p.header
        // 2. Step 4 for the fields it knows.
        guard h.recipientAccount == snapshot.accountID, h.recipientDevice == snapshot.deviceID, h.prekeyID == prekey.prekeyID,
              Crypto.sha256(p.body) == h.bodyHash
        else { return failure }
        // 3. The sender: a snapshot contact in `tofu` or `verified`, not blocked; its device in the
        // snapshot's list (the snapshot's own list for the own account); the signature verifies.
        let list: SignedDeviceList
        if h.senderAccount == snapshot.accountID {
            list = snapshot.selfList
        } else {
            guard let c = snapshot.contact(h.senderAccount), c.keyState == .tofu || c.keyState == .verified, !c.blocked,
                  !c.removed.contains(h.senderDevice)
            else { return failure }
            list = c.list
        }
        guard let device = list.list.device(h.senderDevice), p.isSigned(by: device.deviceKey) else { return failure }
        // 4. Step 7 (time).
        guard h.senderTs <= nowMs + MessagesRules.clockSkewAheadMs, h.senderTs >= nowMs - min(nowMs, MessagesRules.recipientMaxAgeMs)
        else { return failure }
        // 5. The conversation is in the snapshot, `accepted`; version and hash equal; a member.
        guard let conversation = snapshot.conversation(h.conversationID), conversation.state == .accepted,
              conversation.membershipVersion == h.membershipVersion, conversation.membershipHash == h.membershipHash,
              conversation.members.contains(where: { $0.account == h.senderAccount })
        else { return failure }
        // 6. The push's `r` is the ref of the decrypted conversation.
        guard PushRef.ref(pushSecret: pushSecret, conversation: h.conversationID) == r else { return failure }
        // 7. At most 7 days old.
        guard h.senderTs >= nowMs - min(nowMs, MessagesRules.nseMaxAgeMs) else { return failure }
        // 8. The kind and the matrix.
        guard let bodyJSON = try? StrictJSON.parse(p.body), let body = try? Body.parse(bodyJSON), body.kind != .resend,
              p.body.count <= MessagesRules.maxBodyBytes,
              p.bucket != MessagesRules.resendBucket,
              EnvelopeMatrix.allows(kind: body.kind, envelopeClass: h.envelopeClass, notify: h.notify)
        else { return failure }
        switch (kind, body) {
        case (.unsend, .unsend(let target, let targetSeq, let previous)):
            guard h.envelopeClass == .control, h.notify == .retract else { return .nothing }
            // 9. Rebuild only from the unsender's own previous message (a sender can vouch only
            // for its own words), and only when it is above the push's `rs`.
            let rebuild = previous.flatMap { $0.sender == h.senderAccount && $0.seq > rs ? $0 : nil }
            return .unsend(conversation: h.conversationID, target: target, targetSeq: targetSeq, rebuild: rebuild)
        case (.messages, .text), (.messages, .card), (.messages, .media), (.messages, .file), (.messages, .reaction),
             (.mentions, .text), (.mentions, .card), (.mentions, .media), (.mentions, .file), (.mentions, .reaction):
            guard h.envelopeClass == .message else { return .generic }
            // Lower, never raise: `ping` stands only by the rule, with the snapshot's handle.
            // The server chose the push's row: a Messages row (`m`) is its `normal`, also when the
            // header says `ping` (the ping cap), so `ping` can stand only on a Mentions row (`p`).
            let ceiling: Notify = kind == .mentions || h.notify != .ping ? h.notify : .normal
            let mentionRanges = MessageMentions.ranges(inBody: bodyJSON)
            let notify = EnvelopeMatrix.effectiveNotify(
                ceiling, header: h, body: body, ownAccount: snapshot.accountID, ownHandle: snapshot.selfHandle, ownName: snapshot.selfName,
                mentionRanges: mentionRanges, isGroup: conversation.kind == .group
            )
            return .show(OpenedEnvelope(plaintext: p, body: body, notify: notify, mentionRanges: mentionRanges))
        default:
            return failure
        }
    }
}
