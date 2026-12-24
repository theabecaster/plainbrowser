import Foundation

/// Why a canonical byte string was refused (protocol §3: "A parser MUST reject trailing bytes,
/// out-of-range enum values, unsorted or duplicate list items ... and counts outside the stated
/// range").
public enum CanonicalError: Error, Equatable, Sendable {
    case truncated
    case trailingBytes
    case badLabel
    case badEnum
    case badCount
    case unsorted
    case badLength
    case badValue
}

/// `id` (protocol §3): 16 raw bytes. Account, device, conversation, client and prekey ids.
/// Ordered bytewise, which is how every "sorted" list in the protocol is ordered.
public struct ID16: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let hi: UInt64
    public let lo: UInt64

    public init(hi: UInt64, lo: UInt64) {
        self.hi = hi
        self.lo = lo
    }

    public init?(_ bytes: some DataProtocol) {
        guard bytes.count == 16 else { return nil }
        var hi: UInt64 = 0, lo: UInt64 = 0
        for (i, b) in bytes.enumerated() {
            if i < 8 { hi = hi << 8 | UInt64(b) } else { lo = lo << 8 | UInt64(b) }
        }
        self.init(hi: hi, lo: lo)
    }

    /// Lowercase UUID text, the only JSON form of an id (wire §3, protocol §9). Uppercase, braces
    /// and missing hyphens are refused.
    public init?(uuidString s: String) {
        let u = Array(s.utf8)
        guard u.count == 36 else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(16)
        var i = 0
        while i < 36 {
            if i == 8 || i == 13 || i == 18 || i == 23 {
                guard u[i] == UInt8(ascii: "-") else { return nil }
                i += 1
                continue
            }
            guard let h = Hex.nibble(u[i], lowercaseOnly: true), let l = Hex.nibble(u[i + 1], lowercaseOnly: true)
            else { return nil }
            out.append(h << 4 | l)
            i += 2
        }
        self.init(out)
    }

    public static func random() -> ID16 {
        var g = SystemRandomNumberGenerator()
        return ID16(hi: g.next(), lo: g.next())
    }

    public var bytes: Data {
        var d = Data(capacity: 16)
        for shift in stride(from: 56, through: 0, by: -8) { d.append(UInt8(truncatingIfNeeded: hi >> UInt64(shift))) }
        for shift in stride(from: 56, through: 0, by: -8) { d.append(UInt8(truncatingIfNeeded: lo >> UInt64(shift))) }
        return d
    }

    public var hex: String { Hex.encode(bytes) }

    public var uuidString: String {
        let h = Array(hex)
        return String(h[0..<8]) + "-" + String(h[8..<12]) + "-" + String(h[12..<16]) + "-" + String(h[16..<20]) + "-"
            + String(h[20..<32])
    }

    public var description: String { uuidString }

    public static func < (a: ID16, b: ID16) -> Bool { a.hi != b.hi ? a.hi < b.hi : a.lo < b.lo }

    public static let zero = ID16(hi: 0, lo: 0)
}

/// `key` and `hash` (protocol §3): 32 raw bytes. An Ed25519 or X25519 public key, or SHA-256 output.
public struct Bytes32: Hashable, Sendable, CustomStringConvertible {
    public let raw: Data

    public init?(_ bytes: some DataProtocol) {
        guard bytes.count == 32 else { return nil }
        raw = Data(bytes)
    }

    public static let zero = Bytes32(Data(count: 32))!
    public var hex: String { Hex.encode(raw) }
    public var description: String { hex }
    public var isZero: Bool { raw.allSatisfy { $0 == 0 } }
}

public enum Hex {
    static func nibble(_ c: UInt8, lowercaseOnly: Bool = false) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): lowercaseOnly ? nil : c - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    public static func encode(_ data: some DataProtocol) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(data.count * 2)
        for b in data {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 15)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func decode(_ s: String) -> Data? {
        let u = Array(s.utf8)
        guard u.count % 2 == 0 else { return nil }
        var out = Data(capacity: u.count / 2)
        for i in stride(from: 0, to: u.count, by: 2) {
            guard let h = nibble(u[i]), let l = nibble(u[i + 1]) else { return nil }
            out.append(h << 4 | l)
        }
        return out
    }
}

/// base64url without padding (wire §3). Decoding is strict: no padding, no `+` or `/`, and only
/// the one spelling of each byte string, so a value has exactly one text form.
public enum Base64URL {
    public static func encode(_ data: some DataProtocol) -> String {
        var s = Data(data).base64EncodedString()
        s = s.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        while s.hasSuffix("=") { s.removeLast() }
        return s
    }

    public static func decode(_ s: String) -> Data? {
        let u = s.utf8
        guard u.count % 4 != 1 else { return nil }
        for c in u {
            switch c {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"):
                continue
            default: return nil
            }
        }
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        t += String(repeating: "=", count: (4 - t.utf8.count % 4) % 4)
        guard let d = Data(base64Encoded: t), encode(d) == s else { return nil }
        return d
    }
}

/// Writes the encoding primitives of protocol §3: fixed-width big-endian integers, raw ids, keys,
/// signatures and hashes, and `label(s)` (a `u8` length, then ASCII).
public struct ByteWriter: Sendable {
    public private(set) var data: Data

    public init(capacity: Int = 256) { data = Data(capacity: capacity) }

    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func u16(_ v: UInt16) { be(UInt64(v), 2) }
    public mutating func u32(_ v: UInt32) { be(UInt64(v), 4) }
    public mutating func u64(_ v: UInt64) { be(v, 8) }
    public mutating func id(_ v: ID16) { u64(v.hi); u64(v.lo) }
    public mutating func b32(_ v: Bytes32) { data.append(v.raw) }
    public mutating func bytes(_ v: some DataProtocol) { data.append(contentsOf: v) }

    public mutating func label(_ s: String) {
        let u = Array(s.utf8)
        precondition(u.count < 256 && u.allSatisfy { $0 < 0x80 }, "labels are short ASCII")
        u8(UInt8(u.count))
        data.append(contentsOf: u)
    }

    private mutating func be(_ v: UInt64, _ width: Int) {
        for i in stride(from: width - 1, through: 0, by: -1) { data.append(UInt8(truncatingIfNeeded: v >> UInt64(i * 8))) }
    }
}

/// Reads the same primitives, strictly: every read checks the remaining length, and `finish()`
/// refuses trailing bytes.
public struct ByteReader: Sendable {
    private let data: Data
    public private(set) var offset: Int

    public init(_ data: Data) {
        self.data = data.startIndex == 0 ? data : Data(data)
        offset = 0
    }

    public var remaining: Int { data.count - offset }

    public mutating func u8() throws -> UInt8 { UInt8(try be(1)) }
    public mutating func u16() throws -> UInt16 { UInt16(try be(2)) }
    public mutating func u32() throws -> UInt32 { UInt32(try be(4)) }
    public mutating func u64() throws -> UInt64 { try be(8) }
    public mutating func id() throws -> ID16 { ID16(hi: try u64(), lo: try u64()) }
    public mutating func b32() throws -> Bytes32 { Bytes32(try bytes(32))! }

    public mutating func bytes(_ n: Int) throws -> Data {
        guard n >= 0, remaining >= n else { throw CanonicalError.truncated }
        defer { offset += n }
        return data.subdata(in: offset..<offset + n)
    }

    public mutating func label(_ s: String) throws {
        let n = Int(try u8())
        guard try bytes(n) == Data(s.utf8) else { throw CanonicalError.badLabel }
    }

    public func finish() throws {
        guard remaining == 0 else { throw CanonicalError.trailingBytes }
    }

    private mutating func be(_ width: Int) throws -> UInt64 {
        guard remaining >= width else { throw CanonicalError.truncated }
        var v: UInt64 = 0
        for i in 0..<width { v = v << 8 | UInt64(data[offset + i]) }
        offset += width
        return v
    }
}
