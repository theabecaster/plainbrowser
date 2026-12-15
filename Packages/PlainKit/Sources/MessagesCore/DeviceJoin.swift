import CryptoKit
import Foundation

/// Use Another Device: the code a new device shows and the sealed account key the old device sends
/// back through the server (docs/research/key-recovery-design.md §4.4, protocol §6A).
///
/// The new device makes a join id, a 32-byte secret `S`, a one-time X25519 key `En` and its device
/// key `Dn`, and shows them as a code. Only `S` and `En` decide who can open the answer, and they
/// travel only through the camera: the server sees the join id and a commitment, never `S`, and
/// relays bytes it cannot open. The old device seals the account key's seed with HPKE in PSK mode
/// (`psk` = `S`), so only the device that showed this code opens it, and a server without `S`
/// cannot forge an answer. The sealed checkpoint (the old device's list version and hash) lets the
/// new device refuse a server that replays an older list.
public enum DeviceJoin {
    /// The kind of the new device, one byte in the code and in the commitment.
    public enum Kind: UInt8, Sendable, CaseIterable {
        case phone = 1
        case pad = 2
    }

    /// The text before the code's bytes: a version, and how a scanner tells a join code from a
    /// friend's code.
    public static let prefix = "plainjoin1:"
    static let ciphersuite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
    static let codeLength = 16 + 16 + 32 + 32 + 32 + 1

    /// What the code carries.
    public struct Code: Equatable, Sendable {
        public let account: ID16
        public let join: ID16
        public let secret: Bytes32
        public let recipient: Bytes32
        public let deviceKey: Bytes32
        public let kind: Kind

        public init(account: ID16, join: ID16, secret: Bytes32, recipient: Bytes32, deviceKey: Bytes32, kind: Kind) {
            self.account = account
            self.join = join
            self.secret = secret
            self.recipient = recipient
            self.deviceKey = deviceKey
            self.kind = kind
        }

        /// The QR code's text: the prefix, then unpadded base64url of the fixed-width fields.
        public var text: String {
            var w = ByteWriter(capacity: DeviceJoin.codeLength)
            w.id(account)
            w.id(join)
            w.b32(secret)
            w.b32(recipient)
            w.b32(deviceKey)
            w.u8(kind.rawValue)
            return DeviceJoin.prefix + Base64URL.encode(w.data)
        }

        /// Reads a scanned text; nil for anything that is not exactly a version 1 join code.
        public init?(text: String) {
            guard text.hasPrefix(DeviceJoin.prefix),
                  let raw = Base64URL.decode(String(text.dropFirst(DeviceJoin.prefix.count))),
                  raw.count == DeviceJoin.codeLength
            else { return nil }
            var r = ByteReader(raw)
            guard let account = try? r.id(), let join = try? r.id(), let secret = try? r.b32(),
                  let recipient = try? r.b32(), let deviceKey = try? r.b32(), let k = try? r.u8(),
                  let kind = Kind(rawValue: k), (try? r.finish()) != nil
            else { return nil }
            self.init(account: account, join: join, secret: secret, recipient: recipient, deviceKey: deviceKey, kind: kind)
        }

        /// What the new device registers with the server and the old device checks against the
        /// code it scanned: SHA-256(label ‖ join ‖ En ‖ Dn ‖ kind). It holds no secret.
        public var commit: Bytes32 {
            var w = ByteWriter(capacity: 128)
            w.label("plain.devicejoin.commit.v1")
            w.id(join)
            w.b32(recipient)
            w.b32(deviceKey)
            w.u8(kind.rawValue)
            return Crypto.sha256(w.data)
        }

        var info: Data {
            var w = ByteWriter(capacity: 128)
            w.label("plain.devicejoin.v1")
            w.id(account)
            w.id(join)
            w.b32(deviceKey)
            w.b32(recipient)
            return w.data
        }
    }

    /// The list the old device had accepted when it sealed.
    public struct Checkpoint: Equatable, Sendable {
        public let version: UInt64
        public let listHash: Bytes32

        public init(version: UInt64, listHash: Bytes32) {
            self.version = version
            self.listHash = listHash
        }
    }

    /// What the answer holds: the account key's private seed and the checkpoint.
    public struct Payload: Equatable, Sendable {
        public let seed: Bytes32
        public let checkpoint: Checkpoint

        public init(seed: Bytes32, checkpoint: Checkpoint) {
            self.seed = seed
            self.checkpoint = checkpoint
        }

        var encoded: Data {
            var w = ByteWriter(capacity: 72)
            w.b32(seed)
            w.u64(checkpoint.version)
            w.b32(checkpoint.listHash)
            return w.data
        }

        init?(decoding data: Data) {
            var r = ByteReader(data)
            guard let seed = try? r.b32(), let version = try? r.u64(), let hash = try? r.b32(), (try? r.finish()) != nil
            else { return nil }
            self.init(seed: seed, checkpoint: Checkpoint(version: version, listHash: hash))
        }
    }

    /// The sealed answer as it travels.
    public struct Sealed: Equatable, Sendable {
        public let enc: Bytes32
        public let blob: Data

        public init(enc: Bytes32, blob: Data) {
            self.enc = enc
            self.blob = blob
        }
    }

    public enum Failure: Error, Equatable {
        /// The code's recipient key is not a usable X25519 key, or sealing failed.
        case seal
        /// Not opened: another code's answer, a changed byte, or a forgery without `S`.
        case open
    }

    /// `label("plain.devicejoin.psk.v1")`: the length byte, then the ASCII (protocol §3).
    static let pskID: Data = {
        var w = ByteWriter(capacity: 32)
        w.label("plain.devicejoin.psk.v1")
        return w.data
    }()

    /// The old device's step: seal the payload to the code's recipient key, with `S` as the PSK.
    public static func seal(_ payload: Payload, to code: Code) throws(Failure) -> Sealed {
        do {
            let key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: code.recipient.raw)
            var sender = try HPKE.Sender(
                recipientKey: key, ciphersuite: ciphersuite, info: code.info,
                presharedKey: SymmetricKey(data: code.secret.raw), presharedKeyIdentifier: pskID
            )
            let blob = try sender.seal(payload.encoded)
            guard let enc = Bytes32(sender.encapsulatedKey) else { throw Failure.seal }
            return Sealed(enc: enc, blob: blob)
        } catch {
            throw .seal
        }
    }

    /// The new device's step: open with its one-time private key and the code it showed.
    public static func open(
        _ sealed: Sealed, code: Code, privateKey: Curve25519.KeyAgreement.PrivateKey
    ) throws(Failure) -> Payload {
        guard privateKey.publicKey.rawRepresentation == code.recipient.raw else { throw .open }
        do {
            var recipient = try HPKE.Recipient(
                privateKey: privateKey, ciphersuite: ciphersuite, info: code.info,
                encapsulatedKey: sealed.enc.raw,
                presharedKey: SymmetricKey(data: code.secret.raw), presharedKeyIdentifier: pskID
            )
            let plain = try recipient.open(sealed.blob)
            guard let payload = Payload(decoding: plain) else { throw Failure.open }
            return payload
        } catch {
            throw .open
        }
    }
}
