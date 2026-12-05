import Foundation

/// A JSON value read under the one set of rules every Messages parser shares (protocol §9 "JSON
/// rules", wire §3): I-JSON (RFC 7493). Valid UTF-8, no lone surrogates, no duplicate member names.
/// Two clients therefore never read one signed body two ways.
public enum JSONValue: Equatable, Sendable {
    case object([Member])
    case array([JSONValue])
    case string(String)
    /// An integer in 0 to 2^53 − 1, the only numbers the protocol uses.
    case int(UInt64)
    /// Any other number (negative, a fraction, an exponent, too large), kept as its text. Only
    /// `relevance-score` may be one; every other reader refuses it.
    case otherNumber(String)
    case bool(Bool)
    case null

    public struct Member: Equatable, Sendable {
        public let name: String
        public let value: JSONValue

        public init(_ name: String, _ value: JSONValue) {
            self.name = name
            self.value = value
        }
    }

    public static let maxInt: UInt64 = (1 << 53) - 1
    static let maxDepth = 32

    public func member(_ name: String) -> JSONValue? {
        guard case .object(let members) = self else { return nil }
        // Scalar-exact, like the duplicate check: "é" spelled two ways is two names.
        let wanted = Array(name.utf8)
        return members.first { $0.name.utf8.elementsEqual(wanted) }?.value
    }

    /// Equality that ignores the order of object members, for comparing a re-encoded fixture.
    public func sameValue(as other: JSONValue) -> Bool {
        switch (self, other) {
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            return a.allSatisfy { m in other.member(m.name).map { m.value.sameValue(as: $0) } ?? false }
        case (.array(let a), .array(let b)):
            return a.count == b.count && zip(a, b).allSatisfy { $0.sameValue(as: $1) }
        case (.otherNumber(let a), .otherNumber(let b)):
            return Double(a) == Double(b)
        default:
            return self == other
        }
    }

    /// Whether any number anywhere in the value is outside 0 to 2^53 − 1 or not an integer.
    public var hasOtherNumber: Bool {
        switch self {
        case .otherNumber: true
        case .object(let members): members.contains { $0.value.hasOtherNumber }
        case .array(let items): items.contains(where: \.hasOtherNumber)
        default: false
        }
    }

    /// Drops members whose name starts with `_` at any depth: the fixtures' notes for tests
    /// (wire §16), never sent.
    public var withoutNotes: JSONValue {
        switch self {
        case .object(let members):
            .object(members.filter { !$0.name.hasPrefix("_") }.map { Member($0.name, $0.value.withoutNotes) })
        case .array(let items): .array(items.map(\.withoutNotes))
        default: self
        }
    }
}

public enum JSONError: Error, Equatable, Sendable {
    case syntax
    case invalidUTF8
    case duplicateMember
    case tooDeep
}

/// The strict parser. Hand-written because Foundation's accepts duplicate member names and lone
/// surrogates, and reads large integers as doubles.
public struct StrictJSON {
    private let bytes: [UInt8]
    private var i = 0

    public static func parse(_ data: Data) throws -> JSONValue {
        // The whole text must be valid UTF-8, before anything is read from it.
        guard String(validating: data, as: UTF8.self) != nil else { throw JSONError.invalidUTF8 }
        var p = StrictJSON(bytes: [UInt8](data))
        p.skipSpace()
        let v = try p.value(depth: 0)
        p.skipSpace()
        guard p.i == p.bytes.count else { throw JSONError.syntax }
        return v
    }

    private init(bytes: [UInt8]) { self.bytes = bytes }

    private mutating func skipSpace() {
        while i < bytes.count, bytes[i] == 0x20 || bytes[i] == 0x09 || bytes[i] == 0x0A || bytes[i] == 0x0D { i += 1 }
    }

    private func peek() throws -> UInt8 {
        guard i < bytes.count else { throw JSONError.syntax }
        return bytes[i]
    }

    private mutating func expect(_ literal: String) throws {
        let u = Array(literal.utf8)
        guard i + u.count <= bytes.count, Array(bytes[i..<i + u.count]) == u else { throw JSONError.syntax }
        i += u.count
    }

    private mutating func value(depth: Int) throws -> JSONValue {
        guard depth < JSONValue.maxDepth else { throw JSONError.tooDeep }
        switch try peek() {
        case UInt8(ascii: "{"):
            i += 1
            var members = [JSONValue.Member]()
            var names = Set<[UInt8]>()
            skipSpace()
            if try peek() == UInt8(ascii: "}") {
                i += 1
                return .object([])
            }
            while true {
                skipSpace()
                guard try peek() == UInt8(ascii: "\"") else { throw JSONError.syntax }
                let name = try string()
                // Names are compared as Unicode scalar sequences, not canonical equivalence: "é"
                // spelled two ways is two names, as in every other JSON parser.
                guard names.insert(Array(name.utf8)).inserted else {
                    throw JSONError.duplicateMember
                }
                skipSpace()
                guard try peek() == UInt8(ascii: ":") else { throw JSONError.syntax }
                i += 1
                skipSpace()
                members.append(.init(name, try value(depth: depth + 1)))
                skipSpace()
                let c = try peek()
                i += 1
                if c == UInt8(ascii: "}") { return .object(members) }
                guard c == UInt8(ascii: ",") else { throw JSONError.syntax }
            }
        case UInt8(ascii: "["):
            i += 1
            var items = [JSONValue]()
            skipSpace()
            if try peek() == UInt8(ascii: "]") {
                i += 1
                return .array([])
            }
            while true {
                skipSpace()
                items.append(try value(depth: depth + 1))
                skipSpace()
                let c = try peek()
                i += 1
                if c == UInt8(ascii: "]") { return .array(items) }
                guard c == UInt8(ascii: ",") else { throw JSONError.syntax }
            }
        case UInt8(ascii: "\""): return .string(try string())
        case UInt8(ascii: "t"):
            try expect("true")
            return .bool(true)
        case UInt8(ascii: "f"):
            try expect("false")
            return .bool(false)
        case UInt8(ascii: "n"):
            try expect("null")
            return .null
        default: return try number()
        }
    }

    private mutating func number() throws -> JSONValue {
        let start = i
        var plain = true
        if i < bytes.count, bytes[i] == UInt8(ascii: "-") {
            plain = false
            i += 1
        }
        let digitsStart = i
        while i < bytes.count, bytes[i] >= 0x30, bytes[i] <= 0x39 { i += 1 }
        guard i > digitsStart else { throw JSONError.syntax }
        // No leading zeros: "0" alone or a number that starts with 1 to 9.
        if bytes[digitsStart] == 0x30, i - digitsStart > 1 { throw JSONError.syntax }
        let intEnd = i
        if i < bytes.count, bytes[i] == UInt8(ascii: ".") {
            plain = false
            i += 1
            let f = i
            while i < bytes.count, bytes[i] >= 0x30, bytes[i] <= 0x39 { i += 1 }
            guard i > f else { throw JSONError.syntax }
        }
        if i < bytes.count, bytes[i] == UInt8(ascii: "e") || bytes[i] == UInt8(ascii: "E") {
            plain = false
            i += 1
            if i < bytes.count, bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-") { i += 1 }
            let e = i
            while i < bytes.count, bytes[i] >= 0x30, bytes[i] <= 0x39 { i += 1 }
            guard i > e else { throw JSONError.syntax }
        }
        let text = String(decoding: bytes[start..<i], as: UTF8.self)
        if plain, intEnd - digitsStart <= 16, let v = UInt64(text), v <= JSONValue.maxInt { return .int(v) }
        return .otherNumber(text)
    }

    private mutating func hex4() throws -> UInt32 {
        guard i + 4 <= bytes.count else { throw JSONError.syntax }
        var v: UInt32 = 0
        for k in 0..<4 {
            guard let n = Hex.nibble(bytes[i + k]) else { throw JSONError.syntax }
            v = v << 4 | UInt32(n)
        }
        i += 4
        return v
    }

    private mutating func string() throws -> String {
        i += 1  // the opening quote
        var out = [UInt8]()
        while true {
            guard i < bytes.count else { throw JSONError.syntax }
            let c = bytes[i]
            i += 1
            switch c {
            case UInt8(ascii: "\""):
                // The input was valid UTF-8 and escapes add only whole scalars, so this cannot fail.
                guard let s = String(validating: out, as: UTF8.self) else { throw JSONError.invalidUTF8 }
                // I-JSON (RFC 7493 §2.1): no noncharacters, escaped or literal, in names or values.
                for u in s.unicodeScalars where u.value & 0xFFFE == 0xFFFE || (0xFDD0...0xFDEF).contains(u.value) {
                    throw JSONError.invalidUTF8
                }
                return s
            case 0x00...0x1F: throw JSONError.syntax
            case UInt8(ascii: "\\"):
                guard i < bytes.count else { throw JSONError.syntax }
                let e = bytes[i]
                i += 1
                switch e {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(e)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "u"):
                    var scalar = try hex4()
                    if (0xD800...0xDBFF).contains(scalar) {
                        // A high surrogate must be followed by an escaped low one (no lone surrogates).
                        guard i + 2 <= bytes.count, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") else {
                            throw JSONError.invalidUTF8
                        }
                        i += 2
                        let low = try hex4()
                        guard (0xDC00...0xDFFF).contains(low) else { throw JSONError.invalidUTF8 }
                        scalar = 0x10000 + (scalar - 0xD800) << 10 + (low - 0xDC00)
                    } else if (0xDC00...0xDFFF).contains(scalar) {
                        throw JSONError.invalidUTF8
                    }
                    guard let u = Unicode.Scalar(scalar) else { throw JSONError.invalidUTF8 }
                    out.append(contentsOf: Array(String(Character(u)).utf8))
                default: throw JSONError.syntax
                }
            default: out.append(c)
            }
        }
    }
}

extension JSONValue {
    /// Compact JSON text, members in the order held. What it writes, `StrictJSON` reads back equal.
    public func serialized() -> Data {
        var out = [UInt8]()
        write(into: &out)
        return Data(out)
    }

    private func write(into out: inout [UInt8]) {
        switch self {
        case .object(let members):
            out.append(UInt8(ascii: "{"))
            for (n, m) in members.enumerated() {
                if n > 0 { out.append(UInt8(ascii: ",")) }
                Self.write(string: m.name, into: &out)
                out.append(UInt8(ascii: ":"))
                m.value.write(into: &out)
            }
            out.append(UInt8(ascii: "}"))
        case .array(let items):
            out.append(UInt8(ascii: "["))
            for (n, v) in items.enumerated() {
                if n > 0 { out.append(UInt8(ascii: ",")) }
                v.write(into: &out)
            }
            out.append(UInt8(ascii: "]"))
        case .string(let s): Self.write(string: s, into: &out)
        case .int(let v): out.append(contentsOf: Array(String(v).utf8))
        case .otherNumber(let t): out.append(contentsOf: Array(t.utf8))
        case .bool(let b): out.append(contentsOf: Array((b ? "true" : "false").utf8))
        case .null: out.append(contentsOf: Array("null".utf8))
        }
    }

    private static func write(string s: String, into out: inout [UInt8]) {
        let digits = Array("0123456789abcdef".utf8)
        out.append(UInt8(ascii: "\""))
        for b in s.utf8 {
            switch b {
            case UInt8(ascii: "\""): out.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "\"")])
            case UInt8(ascii: "\\"): out.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "\\")])
            case 0x0A: out.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "n")])
            case 0x00...0x1F:
                out.append(contentsOf: Array("\\u00".utf8))
                out.append(digits[Int(b >> 4)])
                out.append(digits[Int(b & 15)])
            default: out.append(b)
            }
        }
        out.append(UInt8(ascii: "\""))
    }
}

/// Typed reads of an object's members, for the body and snapshot parsers. Every miss throws: a
/// wrong type or length is `malformed`, never a default (protocol §9).
public struct JSONObjectReader: Sendable {
    public struct Failure: Error, Equatable, Sendable {
        public let member: String
    }

    public let value: JSONValue

    public init(_ value: JSONValue) throws {
        guard case .object = value else { throw Failure(member: "") }
        self.value = value
    }

    public func has(_ name: String) -> Bool { value.member(name) != nil }

    private func required(_ name: String) throws -> JSONValue {
        guard let v = value.member(name) else { throw Failure(member: name) }
        return v
    }

    public func string(_ name: String) throws -> String {
        guard case .string(let s) = try required(name) else { throw Failure(member: name) }
        return s
    }

    public func int(_ name: String) throws -> UInt64 {
        guard case .int(let v) = try required(name) else { throw Failure(member: name) }
        return v
    }

    public func bool(_ name: String) throws -> Bool {
        guard case .bool(let b) = try required(name) else { throw Failure(member: name) }
        return b
    }

    public func id(_ name: String) throws -> ID16 {
        guard let id = ID16(uuidString: try string(name)) else { throw Failure(member: name) }
        return id
    }

    public func data(_ name: String) throws -> Data {
        guard let d = Base64URL.decode(try string(name)) else { throw Failure(member: name) }
        return d
    }

    public func bytes32(_ name: String) throws -> Bytes32 {
        guard let b = Bytes32(try data(name)) else { throw Failure(member: name) }
        return b
    }

    public func array(_ name: String) throws -> [JSONValue] {
        guard case .array(let a) = try required(name) else { throw Failure(member: name) }
        return a
    }

    public func ids(_ name: String) throws -> [ID16] {
        try array(name).map {
            guard case .string(let s) = $0, let id = ID16(uuidString: s) else { throw Failure(member: name) }
            return id
        }
    }

    public func object(_ name: String) throws -> JSONObjectReader {
        do { return try JSONObjectReader(try required(name)) } catch { throw Failure(member: name) }
    }

    /// An optional member: absent is nil; present with the wrong type still throws. JSON `null`
    /// counts as absent only where the caller says so.
    public func optional<T>(_ name: String, nullIsAbsent: Bool = false, _ read: (String) throws -> T) throws -> T? {
        guard let v = value.member(name) else { return nil }
        if nullIsAbsent, v == .null { return nil }
        return try read(name)
    }
}
