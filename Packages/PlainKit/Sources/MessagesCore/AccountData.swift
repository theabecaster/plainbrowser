import CryptoKit
import Foundation

/// The account's settings record and history log as sealed for the server (protocol §9B, §9C;
/// docs/messages-account-data.md). Like the profile (§9A), every key is derived from the account
/// key under its own label, so only the account's devices open them and the server only stores.
public enum AccountData {
    public static let version: UInt8 = 1
    /// version, key_id, nonce, tag.
    public static let minBlobBytes = 1 + 16 + 12 + 16
    public static let settingsMaxBlobBytes = 65_536
    public static let settingsPadding = 1_024
    /// Settings plaintext header: format version (u8) + JSON byte count (u32).
    public static let settingsHeaderBytes = 1 + 4
    /// The envelope buckets, and 32,768 for the largest snapshot.
    public static let historyBuckets = MessagesRules.paddingBuckets + [32_768]
    public static var historyMaxBlobBytes: Int { minBlobBytes + historyBuckets.last! }

    /// The sealed blob size for a settings JSON payload of `jsonBytes`, matching `sealSettings`;
    /// nil when negative or too large to encode its length.
    public static func settingsSealedBytes(jsonBytes: Int) -> Int? {
        guard jsonBytes >= 0, jsonBytes <= Int(UInt32.max) else { return nil }
        let (unpadded, overflow1) = jsonBytes.addingReportingOverflow(settingsHeaderBytes)
        guard !overflow1 else { return nil }
        let (plusPad, overflow2) = unpadded.addingReportingOverflow(settingsPadding - 1)
        guard !overflow2 else { return nil }
        let padded = (plusPad / settingsPadding) * settingsPadding
        let (total, overflow3) = padded.addingReportingOverflow(minBlobBytes)
        guard !overflow3 else { return nil }
        return total
    }

    /// Whether a settings JSON payload of `jsonBytes` fits within `settingsMaxBlobBytes` once
    /// framed, padded to `settingsPadding`, and sealed.
    public static func settingsCanSeal(jsonBytes: Int) -> Bool {
        guard let total = settingsSealedBytes(jsonBytes: jsonBytes) else { return false }
        return total <= settingsMaxBlobBytes
    }

    public enum Opened: Equatable, Sendable {
        case plaintext(Data)
        /// Sealed under a key this device does not hold (the account key was replaced, §6).
        case otherKey
        /// Written by a newer Plain.
        case newerVersion
        case unreadable
    }

    /// `key_id`: the first 16 bytes of `SHA-256(label("plain.accountdatakeyid.v1") || account_key)`.
    public static func keyID(accountKey: Bytes32) -> Data {
        var w = ByteWriter(capacity: 64)
        w.label("plain.accountdatakeyid.v1")
        w.b32(accountKey)
        return Crypto.sha256(w.data).raw.prefix(16)
    }

    /// HKDF-SHA256 over the account key's seed, salt the account id, info the purpose's label.
    public static func derive(_ accountKey: AccountKey, account: ID16, label: String) -> SymmetricKey {
        var info = ByteWriter(capacity: 32)
        info.label(label)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: accountKey.signing.seed), salt: account.bytes, info: info.data, outputByteCount: 32
        )
    }

    /// The keys one account's data needs, derived once.
    public struct Keys: Sendable {
        public let account: ID16
        public let keyID: Data
        let settings: SymmetricKey
        let history: SymmetricKey
        let historyID: SymmetricKey

        public init(_ accountKey: AccountKey, account: ID16) {
            self.account = account
            keyID = AccountData.keyID(accountKey: accountKey.publicKey)
            settings = AccountData.derive(accountKey, account: account, label: "plain.settingskey.v1")
            history = AccountData.derive(accountKey, account: account, label: "plain.historykey.v1")
            historyID = AccountData.derive(accountKey, account: account, label: "plain.historyidkey.v1")
        }

        // MARK: Settings (§9B)

        public func sealSettings(_ json: Data) throws -> Data {
            guard AccountData.settingsCanSeal(jsonBytes: json.count) else { throw SealError.tooLarge }
            var w = ByteWriter(capacity: json.count + 8)
            w.u8(1)
            w.u32(UInt32(json.count))
            w.bytes(json)
            var plain = w.data
            let padded = (plain.count + settingsPadding - 1) / settingsPadding * settingsPadding
            plain.append(Data(count: padded - plain.count))
            guard minBlobBytes + plain.count <= settingsMaxBlobBytes else { throw SealError.tooLarge }
            return try seal(plain, key: settings, aad: aad("plain.settings.v1", id: nil))
        }

        public func openSettings(_ blob: Data) -> Opened {
            let opened = open(blob, key: settings, aad: aad("plain.settings.v1", id: nil), max: settingsMaxBlobBytes)
            guard case .plaintext(let plain) = opened else { return opened }
            var r = ByteReader(plain)
            guard (try? r.u8()) == 1, let n = try? r.u32(), let json = try? r.bytes(Int(n)), let rest = try? r.bytes(r.remaining),
                  rest.allSatisfy({ $0 == 0 }), plain.count % settingsPadding == 0
            else { return .unreadable }
            return .plaintext(json)
        }

        // MARK: History (§9C)

        /// The record id of an envelope every own device that accepted it computes alike.
        public func envelopeRecordID(conversation: ID16, seq: UInt64, sender: ID16, senderDevice: ID16, client: ID16) -> Data {
            var w = ByteWriter(capacity: 96)
            w.label("plain.historyid.v1")
            w.id(conversation)
            w.u64(seq)
            w.id(sender)
            w.id(senderDevice)
            w.id(client)
            return Data(HMAC<SHA256>.authenticationCode(for: w.data, using: historyID)).prefix(16)
        }

        /// The record id of a stored message's snapshot.
        public func snapshotRecordID(conversation: ID16, author: ID16, client: ID16) -> Data {
            var w = ByteWriter(capacity: 80)
            w.label("plain.historysnap.v1")
            w.id(conversation)
            w.id(author)
            w.id(client)
            return Data(HMAC<SHA256>.authenticationCode(for: w.data, using: historyID)).prefix(16)
        }

        public func recordID(of record: HistoryRecord) -> Data {
            switch record {
            case .envelope(let e):
                envelopeRecordID(conversation: e.conversation, seq: e.seq, sender: e.header.senderAccount, senderDevice: e.header.senderDevice, client: e.header.clientID)
            case .snapshot(let s):
                snapshotRecordID(conversation: s.conversation, author: s.author, client: s.client)
            case .unsent(let u):
                unsentRecordID(conversation: u.conversation, author: u.author, client: u.client)
            case .deleted(let d):
                deletedRecordID(conversation: d.conversation, author: d.author, client: d.client)
            }
        }

        /// The record id of a message deleted for me: one per message, whichever device deletes it.
        public func deletedRecordID(conversation: ID16, author: ID16, client: ID16) -> Data {
            var w = ByteWriter(capacity: 80)
            w.label("plain.historydeleted.v1")
            w.id(conversation)
            w.id(author)
            w.id(client)
            return Data(HMAC<SHA256>.authenticationCode(for: w.data, using: historyID)).prefix(16)
        }

        /// The record id of an unsent message's place.
        public func unsentRecordID(conversation: ID16, author: ID16, client: ID16) -> Data {
            var w = ByteWriter(capacity: 80)
            w.label("plain.historyunsent.v1")
            w.id(conversation)
            w.id(author)
            w.id(client)
            return Data(HMAC<SHA256>.authenticationCode(for: w.data, using: historyID)).prefix(16)
        }

        public func sealRecord(_ record: HistoryRecord) throws -> (id: Data, blob: Data) {
            let id = recordID(of: record)
            return (id, try seal(record.plaintext(), key: history, aad: aad("plain.history.v1", id: id)))
        }

        /// Opens one record and checks it is what its id says (§9C "Reading").
        public func openRecord(id: Data, blob: Data) -> HistoryOpened {
            switch open(blob, key: history, aad: aad("plain.history.v1", id: id), max: historyMaxBlobBytes) {
            case .otherKey: return .otherKey
            case .newerVersion: return .newerVersion
            case .unreadable: return .unreadable
            case .plaintext(let plain):
                guard let record = HistoryRecord.parse(plain), recordID(of: record) == id else { return .unreadable }
                if case .envelope(let e) = record {
                    guard e.header.recipientAccount == account, e.header.conversationID == e.conversation,
                          Crypto.sha256(e.body) == e.header.bodyHash, Int(e.header.bodyLen) == e.body.count,
                          Identifiers.clientIDTimestamp(e.header.clientID) == e.header.senderTs
                    else { return .unreadable }
                }
                return .record(record)
            }
        }

        // MARK: Sealing

        private func aad(_ label: String, id: Data?) -> Data {
            var w = ByteWriter(capacity: 64)
            w.label(label)
            w.id(account)
            if let id { w.bytes(id) }
            w.bytes(keyID)
            w.u8(version)
            return w.data
        }

        private func seal(_ plain: Data, key: SymmetricKey, aad: Data) throws -> Data {
            // A fresh random nonce from CryptoKit for every seal.
            let box = try ChaChaPoly.seal(plain, using: key, authenticating: aad)
            var w = ByteWriter(capacity: minBlobBytes + plain.count)
            w.u8(version)
            w.bytes(keyID)
            w.bytes(box.combined)
            return w.data
        }

        private func open(_ blob: Data, key: SymmetricKey, aad: Data, max: Int) -> Opened {
            var r = ByteReader(blob)
            guard let v = try? r.u8() else { return .unreadable }
            guard v == version else { return v > version ? .newerVersion : .unreadable }
            guard blob.count >= minBlobBytes, blob.count <= max, let id = try? r.bytes(16) else { return .unreadable }
            guard id == keyID else { return .otherKey }
            guard let combined = try? r.bytes(r.remaining), let box = try? ChaChaPoly.SealedBox(combined: combined),
                  let plain = try? ChaChaPoly.open(box, using: key, authenticating: aad)
            else { return .unreadable }
            return .plaintext(plain)
        }
    }

    public enum SealError: Error, Equatable, Sendable { case tooLarge }
}

public enum HistoryOpened: Equatable, Sendable {
    case record(HistoryRecord)
    case otherKey
    case newerVersion
    case unreadable
}

/// One record of the history log (protocol §9C).
public enum HistoryRecord: Equatable, Sendable {
    /// An envelope the account accepted, as it was opened, with its row's place.
    public struct Envelope: Equatable, Sendable {
        public let conversation: ID16
        public let seq: UInt64
        public let at: UInt64
        public let header: EnvelopeHeader
        public let headerBytes: Data
        public let body: Data
        public let sig: Data

        public init(conversation: ID16, seq: UInt64, at: UInt64, header: EnvelopeHeader, headerBytes: Data, body: Data, sig: Data) {
            self.conversation = conversation
            self.seq = seq
            self.at = at
            self.header = header
            self.headerBytes = headerBytes
            self.body = body
            self.sig = sig
        }
    }

    /// A message as a device stored it, for history from before the log (§9C "Snapshots").
    public struct Snapshot: Equatable, Sendable {
        public let conversation: ID16
        public let seq: UInt64
        public let at: UInt64
        public let author: ID16
        public let client: ID16
        /// Strict JSON: the message's fields (the app's own format, `HistorySnapshot`).
        public let json: Data

        public init(conversation: ID16, seq: UInt64, at: UInt64, author: ID16, client: ID16, json: Data) {
            self.conversation = conversation
            self.seq = seq
            self.at = at
            self.author = author
            self.client = client
            self.json = json
        }
    }

    /// An unsent message's place, without its words (§9C "Unsent places"): a phone that never
    /// saw the message nor its unsend (a log restored to before them) still shows "Message
    /// unsent" where it stood. Its own id, never the snapshot's: the unsend forgot that one.
    public struct Unsent: Equatable, Sendable {
        public let conversation: ID16
        public let seq: UInt64
        public let at: UInt64
        public let author: ID16
        public let client: ID16

        public init(conversation: ID16, seq: UInt64, at: UInt64, author: ID16, client: ID16) {
            self.conversation = conversation
            self.seq = seq
            self.at = at
            self.author = author
            self.client = client
        }
    }

    /// A message deleted for me on a phone of this account (kind 4, MS-212): no words, only which
    /// message, so every phone, one that signs in later too, deletes it and never shows it again.
    /// `at` is when it was deleted; `seq` the message's, or 0 if it had none.
    public typealias Deleted = Unsent

    case envelope(Envelope)
    case snapshot(Snapshot)
    case unsent(Unsent)
    case deleted(Deleted)

    public var conversation: ID16 {
        switch self {
        case .envelope(let e): e.conversation
        case .snapshot(let s): s.conversation
        case .unsent(let u): u.conversation
        case .deleted(let d): d.conversation
        }
    }

    public var seq: UInt64 {
        switch self {
        case .envelope(let e): e.seq
        case .snapshot(let s): s.seq
        case .unsent(let u): u.seq
        case .deleted(let d): d.seq
        }
    }

    static let format: UInt8 = 1

    public func plaintext() throws -> Data {
        var w = ByteWriter(capacity: 512)
        w.u8(Self.format)
        switch self {
        case .envelope(let e):
            w.u8(1)
            w.id(e.conversation)
            w.u64(e.seq)
            w.u64(e.at)
            w.u32(UInt32(e.headerBytes.count))
            w.bytes(e.headerBytes)
            w.u32(UInt32(e.body.count))
            w.bytes(e.body)
            w.bytes(e.sig)
        case .snapshot(let s):
            w.u8(2)
            w.id(s.conversation)
            w.u64(s.seq)
            w.u64(s.at)
            w.id(s.author)
            w.id(s.client)
            w.u32(UInt32(s.json.count))
            w.bytes(s.json)
        case .unsent(let u), .deleted(let u):
            if case .deleted = self { w.u8(4) } else { w.u8(3) }
            w.id(u.conversation)
            w.u64(u.seq)
            w.u64(u.at)
            w.id(u.author)
            w.id(u.client)
        }
        var data = w.data
        guard let bucket = AccountData.historyBuckets.first(where: { $0 >= data.count }) else { throw AccountData.SealError.tooLarge }
        data.append(Data(count: bucket - data.count))
        return data
    }

    public static func parse(_ plain: Data) -> HistoryRecord? {
        guard AccountData.historyBuckets.contains(plain.count) else { return nil }
        var r = ByteReader(plain)
        guard (try? r.u8()) == format, let kind = try? r.u8(), let conversation = try? r.id(), let seq = try? r.u64(),
              let at = try? r.u64()
        else { return nil }
        let record: HistoryRecord
        switch kind {
        case 1:
            guard let n = try? r.u32(), let headerBytes = try? r.bytes(Int(n)), let header = try? EnvelopeHeader(parsing: headerBytes),
                  let m = try? r.u32(), let body = try? r.bytes(Int(m)), let sig = try? r.bytes(64)
            else { return nil }
            record = .envelope(Envelope(conversation: conversation, seq: seq, at: at, header: header, headerBytes: headerBytes, body: body, sig: sig))
        case 2:
            guard let author = try? r.id(), let client = try? r.id(), let n = try? r.u32(), let json = try? r.bytes(Int(n)) else { return nil }
            record = .snapshot(Snapshot(conversation: conversation, seq: seq, at: at, author: author, client: client, json: json))
        case 3, 4:
            guard let author = try? r.id(), let client = try? r.id() else { return nil }
            let place = Unsent(conversation: conversation, seq: seq, at: at, author: author, client: client)
            record = kind == 3 ? .unsent(place) : .deleted(place)
        default:
            return nil
        }
        guard let rest = try? r.bytes(r.remaining), rest.allSatisfy({ $0 == 0 }) else { return nil }
        return record
    }
}
