import Foundation

/// Safety numbers and the Passport code fingerprint (protocol §13).
public enum SafetyNumber {
    /// One side's 30 digits: `SHA-512(label("plain.safety.v1") || account_id || account_key)`, the
    /// first 30 bytes as 6 chunks of 5, each a big-endian integer mod 100,000, 5 digits.
    public static func fingerprint(account: ID16, accountKey: Bytes32) -> String {
        var w = ByteWriter()
        w.label("plain.safety.v1")
        w.id(account)
        w.b32(accountKey)
        let digest = Array(Crypto.sha512(w.data).prefix(30))
        var out = ""
        for chunk in 0..<6 {
            var v: UInt64 = 0
            for b in digest[chunk * 5..<chunk * 5 + 5] { v = v << 8 | UInt64(b) }
            let digits = String(v % 100_000)
            out += String(repeating: "0", count: 5 - digits.count) + digits
        }
        return out
    }

    /// 60 digits: the two fingerprints ordered by account id, so both people see the same number.
    public static func number(_ a: (account: ID16, key: Bytes32), _ b: (account: ID16, key: Bytes32)) -> String {
        let (first, second) = a.account < b.account ? (a, b) : (b, a)
        return fingerprint(account: first.account, accountKey: first.key)
            + fingerprint(account: second.account, accountKey: second.key)
    }

    /// The `#k=` value of a Passport link: base64url of
    /// `SHA-256(label("plain.keyfp.v1") || account_key)[0:16]`.
    public static func codeFingerprint(accountKey: Bytes32) -> String {
        var w = ByteWriter()
        w.label("plain.keyfp.v1")
        w.b32(accountKey)
        return Base64URL.encode(Crypto.sha256(w.data).raw.prefix(16))
    }
}

public enum PushRef {
    /// base64url(`HMAC-SHA256(push_secret, label("plain.pushref.v1") || conversation_id)`[0:16])
    /// (wire §13). The server and the NSE both compute it; it names a conversation to nobody else.
    public static func ref(pushSecret: Data, conversation: ID16) -> String {
        var w = ByteWriter()
        w.label("plain.pushref.v1")
        w.id(conversation)
        return Base64URL.encode(Crypto.hmacSHA256(key: pushSecret, w.data).raw.prefix(16))
    }
}

/// The bundle hash of wire §5, which the server recomputes (`hash_mismatch`).
public struct BundleHashInput: Sendable {
    public struct Envelope: Sendable {
        public let deviceID: ID16
        public let prekeyID: ID16
        public let envelopeClass: EnvelopeClass
        public let notify: Notify
        public let enc: Bytes32
        public let ct: Data

        public init(deviceID: ID16, prekeyID: ID16, envelopeClass: EnvelopeClass, notify: Notify, enc: Bytes32, ct: Data) {
            self.deviceID = deviceID
            self.prekeyID = prekeyID
            self.envelopeClass = envelopeClass
            self.notify = notify
            self.enc = enc
            self.ct = ct
        }
    }

    public let clientID: ID16
    public let conversationID: ID16
    public let membershipVersion: UInt64
    public let membershipHash: Bytes32
    public let retractSeq: UInt64?
    public let excluded: [ID16]
    public let envelopes: [Envelope]

    public init(
        clientID: ID16, conversationID: ID16, membershipVersion: UInt64, membershipHash: Bytes32, retractSeq: UInt64?,
        excluded: [ID16], envelopes: [Envelope]
    ) {
        self.clientID = clientID
        self.conversationID = conversationID
        self.membershipVersion = membershipVersion
        self.membershipHash = membershipHash
        self.retractSeq = retractSeq
        self.excluded = excluded
        self.envelopes = envelopes
    }

    /// Throws when the bundle cannot be hashed: no envelope, more than 160, two for one device, a
    /// repeated exclusion, or more exclusions than a `u8` counts.
    public func hash() throws -> Bytes32 {
        let excluded = excluded.sorted()
        let envelopes = envelopes.sorted { $0.deviceID < $1.deviceID }
        guard excluded.count <= 255, (1...MessagesRules.maxEnvelopesPerBundle).contains(envelopes.count) else {
            throw CanonicalError.badCount
        }
        for (a, b) in zip(excluded, excluded.dropFirst()) where a == b { throw CanonicalError.unsorted }
        for (a, b) in zip(envelopes, envelopes.dropFirst()) where a.deviceID == b.deviceID {
            throw CanonicalError.unsorted
        }
        var w = ByteWriter(capacity: 128 + envelopes.reduce(0) { $0 + 70 + $1.ct.count })
        w.label("plain.bundle.v1")
        w.id(clientID)
        w.id(conversationID)
        w.u64(membershipVersion)
        w.b32(membershipHash)
        w.u64(retractSeq ?? 0)
        w.u8(UInt8(excluded.count))
        for e in excluded { w.id(e) }
        w.u16(UInt16(envelopes.count))
        for e in envelopes {
            w.id(e.deviceID)
            w.id(e.prekeyID)
            w.u8(e.envelopeClass.rawValue)
            w.u8(e.notify.rawValue)
            w.b32(e.enc)
            w.u32(UInt32(e.ct.count))
            w.bytes(e.ct)
        }
        return Crypto.sha256(w.data)
    }
}

/// A report's signed manifest (protocol §12).
public struct ReportManifest: Equatable, Sendable {
    public enum ItemRole: UInt8, Sendable { case chosen = 1, context = 2 }

    public struct Item: Equatable, Sendable {
        public let role: ItemRole
        public let itemHash: Bytes32

        public init(role: ItemRole, itemHash: Bytes32) {
            self.role = role
            self.itemHash = itemHash
        }
    }

    public let reportID: ID16
    public let reporterAccount: ID16
    public let reporterDevice: ID16
    public let conversationID: ID16
    public let category: UInt8
    public let noteHash: Bytes32
    /// Sorted, unique, 1 to 5.
    public let reportedAccounts: [ID16]
    /// In the order sent, 1 to 50.
    public let items: [Item]
    public let createdAt: UInt64

    /// The note as sent and hashed: normalized (moderation §5.1).
    public let note: String

    /// A note, normalized (moderation §5.1): no C0 or C1 control, bidi control or U+FEFF (the
    /// characters the owner's tool would print escaped), no white space at either end, and no
    /// other change (no Unicode normalization form).
    public static func normalizedNote(_ note: String) -> String {
        var scalars = String.UnicodeScalarView()
        for u in note.unicodeScalars {
            switch u.value {
            case 0x00...0x1F, 0x80...0x9F, 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF: continue
            default: scalars.append(u)
            }
        }
        var kept = Array(scalars)
        while let last = kept.last, last.properties.isWhitespace { kept.removeLast() }
        while let first = kept.first, first.properties.isWhitespace { kept.removeFirst() }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: kept)
        return String(out)
    }

    /// Throws for anything the server would refuse: a report id that is not a UUIDv7, a category
    /// outside 1 to 5 (moderation §3), a note over 280 scalars or 1,120 bytes after
    /// normalization, 0 or more than 5 reported accounts, 0 or more than 50 items.
    public init(
        reportID: ID16, reporterAccount: ID16, reporterDevice: ID16, conversationID: ID16, category: UInt8,
        note: String, reportedAccounts: [ID16], items: [Item], createdAt: UInt64
    ) throws {
        let reported = reportedAccounts.sorted()
        guard (1...5).contains(reported.count), (1...50).contains(items.count) else { throw CanonicalError.badCount }
        for (a, b) in zip(reported, reported.dropFirst()) where a == b { throw CanonicalError.unsorted }
        let note = Self.normalizedNote(note)
        guard Identifiers.clientIDTimestamp(reportID) != nil, (1...5).contains(category) else { throw CanonicalError.badValue }
        guard note.unicodeScalars.count <= 280, note.utf8.count <= 1120 else { throw CanonicalError.badLength }
        self.reportID = reportID
        self.reporterAccount = reporterAccount
        self.reporterDevice = reporterDevice
        self.conversationID = conversationID
        self.category = category
        self.note = note
        noteHash = Crypto.sha256(Data(note.utf8))
        self.reportedAccounts = reported
        self.items = items
        self.createdAt = createdAt
    }

    public func encoded() -> Data {
        var w = ByteWriter(capacity: 160 + reportedAccounts.count * 16 + items.count * 33)
        w.label("plain.report.v1")
        w.id(reportID)
        w.id(reporterAccount)
        w.id(reporterDevice)
        w.id(conversationID)
        w.u8(category)
        w.b32(noteHash)
        w.u8(UInt8(reportedAccounts.count))
        for a in reportedAccounts { w.id(a) }
        w.u8(UInt8(items.count))
        for i in items {
            w.u8(i.role.rawValue)
            w.b32(i.itemHash)
        }
        w.u64(createdAt)
        return w.data
    }

    /// `item_hash` = `SHA-256(label("plain.reportitem.v1") || u32 len(H) || H || u32 len(body) ||
    /// body || sig)`.
    public static func itemHash(header: Data, body: Data, sig: Data) -> Bytes32 {
        var w = ByteWriter(capacity: 96 + header.count + body.count)
        w.label("plain.reportitem.v1")
        w.u32(UInt32(header.count))
        w.bytes(header)
        w.u32(UInt32(body.count))
        w.bytes(body)
        w.bytes(sig)
        return Crypto.sha256(w.data)
    }
}

/// The trust snapshot's file framing (protocol §14): 32 bytes of MAC, then UTF-8 JSON.
public enum TrustSnapshotFile {
    /// MAC = `HMAC-SHA256(snapshot key, label("plain.snapshot.v1") || json bytes)`.
    public static func mac(key: Data, json: Data) -> Bytes32 {
        var w = ByteWriter(capacity: 32 + json.count)
        w.label("plain.snapshot.v1")
        w.bytes(json)
        return Crypto.hmacSHA256(key: key, w.data)
    }
}
