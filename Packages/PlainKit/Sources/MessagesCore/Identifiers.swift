import Foundation

/// The derived ids of protocol §4.
public enum Identifiers {
    /// A DM's conversation id: `SHA-256(label("plain.dm.v1") || min(a, b) || max(a, b))[0:16]`
    /// with the UUID version nibble 8 and the variant bits `10`. Two people opening a DM at once
    /// get the same id.
    public static func dmConversationID(_ a: ID16, _ b: ID16) -> ID16 {
        var w = ByteWriter()
        w.label("plain.dm.v1")
        w.id(min(a, b))
        w.id(max(a, b))
        var bytes = Array(Crypto.sha256(w.data).raw.prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x80
        bytes[8] = bytes[8] & 0x3F | 0x80
        return ID16(bytes)!
    }

    /// `SHA-256(label("plain.prekeyid.v1") || prekey_pub)[0:16]`.
    public static func prekeyID(_ prekeyPub: Bytes32) -> ID16 {
        var w = ByteWriter()
        w.label("plain.prekeyid.v1")
        w.b32(prekeyPub)
        return ID16(Crypto.sha256(w.data).raw.prefix(16))!
    }

    /// A UUIDv7 (RFC 9562) client id: 48 bits of Unix milliseconds, version 7, variant `10`, the
    /// rest random.
    public static func makeClientID(nowMs: UInt64) -> ID16 {
        var g = SystemRandomNumberGenerator()
        return clientID(timestampMs: nowMs, randomA: UInt16(truncatingIfNeeded: g.next() as UInt64), randomB: g.next())
    }

    public static func clientID(timestampMs: UInt64, randomA: UInt16, randomB: UInt64) -> ID16 {
        let hi = (timestampMs & 0xFFFF_FFFF_FFFF) << 16 | 0x7000 | UInt64(randomA & 0x0FFF)
        let lo = randomB & 0x3FFF_FFFF_FFFF_FFFF | 0x8000_0000_0000_0000
        return ID16(hi: hi, lo: lo)
    }

    /// The 48-bit timestamp of a UUIDv7, or nil when the id is not one (wrong version or variant).
    public static func clientIDTimestamp(_ id: ID16) -> UInt64? {
        guard id.hi >> 12 & 0xF == 7, id.lo >> 62 == 0b10 else { return nil }
        return id.hi >> 16
    }
}
