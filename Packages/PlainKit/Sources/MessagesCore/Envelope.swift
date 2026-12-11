import CryptoKit
import Foundation

/// Envelope classes (protocol §8). The raw value is the header's `u8`; `wireName` is the JSON form.
public enum EnvelopeClass: UInt8, Sendable, CaseIterable {
    case message = 1, control = 2, selfCopy = 3, ephemeral = 4

    public var wireName: String {
        switch self {
        case .message: "message"
        case .control: "control"
        case .selfCopy: "self"
        case .ephemeral: "ephemeral"
        }
    }

    public init?(wireName: String) {
        guard let c = Self.allCases.first(where: { $0.wireName == wireName }) else { return nil }
        self = c
    }
}

/// `notify` (protocol §8): what the sender asks the server to push for one recipient.
public enum Notify: UInt8, Sendable, CaseIterable {
    case none = 0, normal = 1, quiet = 2, ping = 3, retract = 4

    public var wireName: String {
        switch self {
        case .none: "none"
        case .normal: "normal"
        case .quiet: "quiet"
        case .ping: "ping"
        case .retract: "retract"
        }
    }

    public init?(wireName: String) {
        guard let n = Self.allCases.first(where: { $0.wireName == wireName }) else { return nil }
        self = n
    }
}

public struct ReplyTarget: Equatable, Sendable {
    public let clientID: ID16
    public let senderAccount: ID16

    public init(clientID: ID16, senderAccount: ID16) {
        self.clientID = clientID
        self.senderAccount = senderAccount
    }
}

/// The envelope header `H` (protocol §8): 200 bytes, or 232 with a reply target. It travels inside
/// the sealed bytes, so a pushed envelope carries no identifier in the clear.
public struct EnvelopeHeader: Equatable, Sendable {
    public var envelopeClass: EnvelopeClass
    public var notify: Notify
    public var conversationID: ID16
    public var membershipVersion: UInt64
    public var membershipHash: Bytes32
    public var senderAccount: ID16
    public var senderDevice: ID16
    public var recipientAccount: ID16
    public var recipientDevice: ID16
    public var prekeyID: ID16
    public var clientID: ID16
    public var senderTs: UInt64
    public var reply: ReplyTarget?
    public var bodyLen: UInt32
    public var bodyHash: Bytes32

    public init(
        envelopeClass: EnvelopeClass, notify: Notify, conversationID: ID16, membershipVersion: UInt64,
        membershipHash: Bytes32, senderAccount: ID16, senderDevice: ID16, recipientAccount: ID16,
        recipientDevice: ID16, prekeyID: ID16, clientID: ID16, senderTs: UInt64, reply: ReplyTarget?, bodyLen: UInt32,
        bodyHash: Bytes32
    ) {
        self.envelopeClass = envelopeClass
        self.notify = notify
        self.conversationID = conversationID
        self.membershipVersion = membershipVersion
        self.membershipHash = membershipHash
        self.senderAccount = senderAccount
        self.senderDevice = senderDevice
        self.recipientAccount = recipientAccount
        self.recipientDevice = recipientDevice
        self.prekeyID = prekeyID
        self.clientID = clientID
        self.senderTs = senderTs
        self.reply = reply
        self.bodyLen = bodyLen
        self.bodyHash = bodyHash
    }

    public static let length = 200
    public static let lengthWithReply = 232

    public func encoded() -> Data {
        var w = ByteWriter(capacity: Self.lengthWithReply)
        w.u8(MessagesRules.protocolVersion)
        w.u8(envelopeClass.rawValue)
        w.u8(notify.rawValue)
        w.id(conversationID)
        w.u64(membershipVersion)
        w.b32(membershipHash)
        w.id(senderAccount)
        w.id(senderDevice)
        w.id(recipientAccount)
        w.id(recipientDevice)
        w.id(prekeyID)
        w.id(clientID)
        w.u64(senderTs)
        if let reply {
            w.u8(1)
            w.id(reply.clientID)
            w.id(reply.senderAccount)
        } else {
            w.u8(0)
        }
        w.u32(bodyLen)
        w.b32(bodyHash)
        return w.data
    }

    /// Reads one header from the front of `r`. The caller decides what may follow it.
    public init(reading r: inout ByteReader) throws {
        guard try r.u8() == MessagesRules.protocolVersion else { throw CanonicalError.badValue }
        guard let c = EnvelopeClass(rawValue: try r.u8()) else { throw CanonicalError.badEnum }
        guard let n = Notify(rawValue: try r.u8()) else { throw CanonicalError.badEnum }
        envelopeClass = c
        notify = n
        conversationID = try r.id()
        membershipVersion = try r.u64()
        membershipHash = try r.b32()
        senderAccount = try r.id()
        senderDevice = try r.id()
        recipientAccount = try r.id()
        recipientDevice = try r.id()
        prekeyID = try r.id()
        clientID = try r.id()
        senderTs = try r.u64()
        switch try r.u8() {
        case 0: reply = nil
        case 1: reply = ReplyTarget(clientID: try r.id(), senderAccount: try r.id())
        default: throw CanonicalError.badEnum
        }
        bodyLen = try r.u32()
        guard (1...UInt32(MessagesRules.maxResendBodyBytes)).contains(bodyLen) else { throw CanonicalError.badCount }
        bodyHash = try r.b32()
        // "sender_ts MUST equal client_id's 48-bit timestamp": one more thing the signature fixes.
        guard Identifiers.clientIDTimestamp(clientID) == senderTs else { throw CanonicalError.badValue }
    }

    /// A header alone, as a report carries it (protocol §12): no trailing bytes.
    public init(parsing data: Data) throws {
        var r = ByteReader(data)
        try self.init(reading: &r)
        try r.finish()
    }
}

/// A sealed envelope as it travels: the HPKE encapsulated key and the ciphertext.
public struct SealedEnvelope: Equatable, Sendable {
    public let enc: Bytes32
    public let ct: Data

    public init(enc: Bytes32, ct: Data) {
        self.enc = enc
        self.ct = ct
    }
}

/// The plaintext `P` of an envelope, parsed: `H || body || sig`, then zero padding to a bucket.
public struct EnvelopePlaintext: Equatable, Sendable {
    public let header: EnvelopeHeader
    /// The header's exact bytes: the signature and a report cover these.
    public let headerBytes: Data
    public let body: Data
    public let sig: Data
    /// `len(P)`.
    public let bucket: Int

    /// For a plaintext a device stored after opening it (a held or parked envelope, storage
    /// `held_envelope`): the parts are the ones `Envelope.parse` gave.
    public init(header: EnvelopeHeader, headerBytes: Data, body: Data, sig: Data, bucket: Int) {
        self.header = header
        self.headerBytes = headerBytes
        self.body = body
        self.sig = sig
        self.bucket = bucket
    }

    /// `S` = `label("plain.envelope.v1") || H`, what the sender's device key signed.
    public var signedBytes: Data { Envelope.signedBytes(header: headerBytes) }

    public func isSigned(by deviceKey: Bytes32) -> Bool {
        Crypto.verify(signature: sig, over: signedBytes, key: deviceKey)
    }
}

public enum SealError: Error, Equatable, Sendable {
    case bodyLength
    case headerMismatch
    case crypto
}

/// Why an envelope did not open, before anything in it is authenticated (protocol §8 "Opening",
/// steps 1 to 3).
public enum DecryptFailure: Error, Equatable, Sendable {
    /// No private prekey, or HPKE did not open.
    case undecryptable
    /// It opened, but `P` is not a well-formed plaintext.
    case malformed
}

/// Sign-then-seal and its reverse (protocol §8).
public enum Envelope {
    static let ciphersuite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
    static let tagBytes = 16

    public static func signedBytes(header: Data) -> Data {
        var w = ByteWriter(capacity: 20 + header.count)
        w.label("plain.envelope.v1")
        w.bytes(header)
        return w.data
    }

    /// `info` = `label("plain.hpke.v1") || recipient_account || recipient_device || prekey_id`.
    public static func info(recipientAccount: ID16, recipientDevice: ID16, prekeyID: ID16) -> Data {
        var w = ByteWriter(capacity: 64)
        w.label("plain.hpke.v1")
        w.id(recipientAccount)
        w.id(recipientDevice)
        w.id(prekeyID)
        return w.data
    }

    /// The smallest bucket that holds `length` bytes, or nil when none does. Only a `resend` may
    /// use 32,768; an `ephemeral` envelope has the 512 bucket only.
    public static func bucket(for length: Int, resend: Bool = false, ephemeral: Bool = false) -> Int? {
        if ephemeral { return length <= MessagesRules.ephemeralBucket ? MessagesRules.ephemeralBucket : nil }
        if let b = MessagesRules.paddingBuckets.first(where: { $0 >= length }) { return b }
        return resend && length <= MessagesRules.resendBucket ? MessagesRules.resendBucket : nil
    }

    public static func isBucket(_ length: Int) -> Bool {
        MessagesRules.paddingBuckets.contains(length) || length == MessagesRules.resendBucket
    }

    /// A legal `ct` length: a bucket plus the 16-byte tag (protocol §8 "Sizes and limits").
    public static func isCiphertextLength(_ length: Int) -> Bool { isBucket(length - tagBytes) }

    /// `P` = `H || body || sig`, zero-padded to its bucket.
    public static func plaintext(header: Data, body: Data, sig: Data, resend: Bool, ephemeral: Bool) throws -> Data {
        let length = header.count + body.count + sig.count
        guard let bucket = bucket(for: length, resend: resend, ephemeral: ephemeral) else { throw SealError.bodyLength }
        var p = Data(capacity: bucket)
        p.append(header)
        p.append(body)
        p.append(sig)
        p.append(Data(count: bucket - length))
        return p
    }

    /// Signs the header with the sender's device key, pads, and seals to one recipient device's
    /// prekey with a fresh HPKE context (steps 1 to 4 of "Signing and sealing"). `header` names the
    /// recipient and the prekey; this checks that it agrees with `body` and `recipientPrekey`.
    public static func seal(
        header: EnvelopeHeader, body: Data, deviceKey: DeviceKey, recipientPrekey: Bytes32, resend: Bool = false
    ) throws -> SealedEnvelope {
        let limit = resend ? MessagesRules.maxResendBodyBytes : MessagesRules.maxBodyBytes
        guard (1...limit).contains(body.count) else { throw SealError.bodyLength }
        guard header.bodyLen == UInt32(body.count), header.bodyHash == Crypto.sha256(body),
              header.prekeyID == Identifiers.prekeyID(recipientPrekey),
              Identifiers.clientIDTimestamp(header.clientID) == header.senderTs
        else { throw SealError.headerMismatch }
        let h = header.encoded()
        let sig: Data
        do { sig = try deviceKey.signing.sign(signedBytes(header: h)) } catch { throw SealError.crypto }
        let p = try plaintext(
            header: h, body: body, sig: sig, resend: resend, ephemeral: header.envelopeClass == .ephemeral
        )
        do {
            let key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipientPrekey.raw)
            var sender = try HPKE.Sender(
                recipientKey: key, ciphersuite: ciphersuite,
                info: info(
                    recipientAccount: header.recipientAccount, recipientDevice: header.recipientDevice,
                    prekeyID: header.prekeyID
                )
            )
            let ct = try sender.seal(p)
            guard let enc = Bytes32(sender.encapsulatedKey) else { throw SealError.crypto }
            return SealedEnvelope(enc: enc, ct: ct)
        } catch let error as SealError {
            throw error
        } catch {
            throw SealError.crypto
        }
    }

    /// Step 2 of "Opening": HPKE open with this device's ids in `info`. A wrong recipient, a
    /// changed byte or a low-order `enc` all fail here.
    public static func decrypt(
        _ sealed: SealedEnvelope, prekey: PrekeyPrivate, recipientAccount: ID16, recipientDevice: ID16
    ) throws(DecryptFailure) -> Data {
        do {
            let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: prekey.raw)
            var recipient = try HPKE.Recipient(
                privateKey: key, ciphersuite: ciphersuite,
                info: info(recipientAccount: recipientAccount, recipientDevice: recipientDevice, prekeyID: prekey.prekeyID),
                encapsulatedKey: sealed.enc.raw
            )
            return try recipient.open(sealed.ct)
        } catch {
            throw .undecryptable
        }
    }

    /// Step 3 of "Opening": `P` is a bucket long, starts with a version 1 header, holds `body_len`
    /// bytes of body and 64 of signature, and every remaining byte is zero.
    public static func parse(plaintext p: Data) throws(DecryptFailure) -> EnvelopePlaintext {
        guard isBucket(p.count) else { throw .malformed }
        do {
            var r = ByteReader(p)
            let header = try EnvelopeHeader(reading: &r)
            let headerLength = r.offset
            let body = try r.bytes(Int(header.bodyLen))
            let sig = try r.bytes(64)
            let padding = try r.bytes(r.remaining)
            guard padding.allSatisfy({ $0 == 0 }) else { throw CanonicalError.trailingBytes }
            // Only an `ephemeral` envelope is held to one bucket here; the 32,768 bucket and the
            // larger body are a `resend`'s alone, which the body check decides (step 9).
            if header.envelopeClass == .ephemeral, p.count != MessagesRules.ephemeralBucket {
                throw CanonicalError.badLength
            }
            return EnvelopePlaintext(
                header: header, headerBytes: Data(p.prefix(headerLength)), body: body, sig: sig, bucket: p.count
            )
        } catch {
            throw .malformed
        }
    }

    /// Steps 1 to 3 together, for a caller that already found the prekey.
    public static func open(
        _ sealed: SealedEnvelope, prekey: PrekeyPrivate, recipientAccount: ID16, recipientDevice: ID16
    ) throws(DecryptFailure) -> EnvelopePlaintext {
        try parse(plaintext: try decrypt(sealed, prekey: prekey, recipientAccount: recipientAccount, recipientDevice: recipientDevice))
    }
}
