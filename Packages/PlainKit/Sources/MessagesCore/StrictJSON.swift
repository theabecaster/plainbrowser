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
        return members.first { $0.name.utf8.elementsEqual(name.utf8) }?.value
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
    private static let apsKey: [UInt8] = [0x61, 0x70, 0x73]
    private static let relevanceScoreKey: [UInt8] = Array("relevance-score".utf8)

    public static func parse(_ data: Data) throws -> JSONValue {
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            // The whole text must be valid UTF-8, before anything is read from it.
            guard isValidUTF8(bytes) else { throw JSONError.invalidUTF8 }
            var p = Parser(bytes: bytes)
            p.skipSpace()
            let v = try p.value(depth: 0)
            p.skipSpace()
            guard p.i == bytes.count else { throw JSONError.syntax }
            return v
        }
    }

    /// Streaming zero-AST validator under wire §3 / I-JSON (RFC 7493). Enforces valid UTF-8,
    /// no lone surrogates or noncharacters, no duplicate member names, nesting depth limit,
    /// no trailing garbage, and every number an integer in 0 to 2^53 − 1 (or a fraction in 0 to 1
    /// at `aps.relevance-score` when `allowRelevanceScore` is true).
    public static func validate(_ data: Data, allowRelevanceScore: Bool = false) throws {
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard isValidUTF8(bytes) else { throw JSONError.invalidUTF8 }
            var v = Validator(bytes: bytes, allowRelevanceScore: allowRelevanceScore)
            v.skipSpace()
            try v.value(depth: 0, inAPS: false, isRelevanceScore: false)
            v.skipSpace()
            guard v.i == bytes.count else { throw JSONError.syntax }
            if let numberError = v.numberError { throw numberError }
        }
    }

    @inline(__always)
    private static func isNoncharacter(_ scalar: UInt32) -> Bool {
        (scalar & 0xFFFE) == 0xFFFE || (scalar >= 0xFDD0 && scalar <= 0xFDEF)
    }

    /// RFC 3629 UTF-8 validation over raw bytes without allocating a `String`.
    private static func isValidUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var i = 0
        let count = bytes.count
        while i < count {
            let b0 = bytes[i]
            if b0 < 0x80 {
                i += 1
                continue
            }
            if b0 >= 0xC2 && b0 <= 0xDF {
                guard i + 1 < count, (bytes[i + 1] & 0xC0) == 0x80 else { return false }
                i += 2
            } else if b0 >= 0xE0 && b0 <= 0xEF {
                guard i + 2 < count else { return false }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                guard (b2 & 0xC0) == 0x80 else { return false }
                if b0 == 0xE0 {
                    guard b1 >= 0xA0 && b1 <= 0xBF else { return false }
                } else if b0 == 0xED {
                    guard b1 >= 0x80 && b1 <= 0x9F else { return false }
                } else {
                    guard (b1 & 0xC0) == 0x80 else { return false }
                }
                i += 3
            } else if b0 >= 0xF0 && b0 <= 0xF4 {
                guard i + 3 < count else { return false }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                let b3 = bytes[i + 3]
                guard (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
                if b0 == 0xF0 {
                    guard b1 >= 0x90 && b1 <= 0xBF else { return false }
                } else if b0 == 0xF4 {
                    guard b1 >= 0x80 && b1 <= 0x8F else { return false }
                } else {
                    guard (b1 & 0xC0) == 0x80 else { return false }
                }
                i += 4
            } else {
                return false
            }
        }
        return true
    }

    /// Advances past one valid multi-byte UTF-8 sequence starting at `i` (where `bytes[i] >= 0x80`),
    /// setting `hasNoncharacter` if the scalar is a Unicode noncharacter.
    @inline(__always)
    private static func advanceNonASCII(
        in bytes: UnsafeBufferPointer<UInt8>, from i: Int, hasNoncharacter: inout Bool
    ) -> Int {
        let b0 = bytes[i]
        if b0 < 0xE0 {
            return i + 2
        } else if b0 < 0xF0 {
            if b0 == 0xEF {
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                if (b1 == 0xB7 && b2 >= 0x90 && b2 <= 0xAF) || (b1 == 0xBF && (b2 == 0xBE || b2 == 0xBF)) {
                    hasNoncharacter = true
                }
            }
            return i + 3
        } else {
            if (bytes[i + 1] & 0x0F) == 0x0F && bytes[i + 2] == 0xBF && (bytes[i + 3] == 0xBE || bytes[i + 3] == 0xBF) {
                hasNoncharacter = true
            }
            return i + 4
        }
    }

    @inline(__always)
    private static func hex4(in bytes: UnsafeBufferPointer<UInt8>, at i: inout Int) throws -> UInt32 {
        guard i + 4 <= bytes.count else { throw JSONError.syntax }
        guard let n0 = Hex.nibble(bytes[i]), let n1 = Hex.nibble(bytes[i + 1]),
              let n2 = Hex.nibble(bytes[i + 2]), let n3 = Hex.nibble(bytes[i + 3])
        else { throw JSONError.syntax }
        i += 4
        return (UInt32(n0) << 12) | (UInt32(n1) << 8) | (UInt32(n2) << 4) | UInt32(n3)
    }

    private static func decodeUnicodeEscape(
        in bytes: UnsafeBufferPointer<UInt8>, at i: inout Int, hasNoncharacter: inout Bool
    ) throws -> Unicode.Scalar {
        var scalar = try hex4(in: bytes, at: &i)
        if (0xD800...0xDBFF).contains(scalar) {
            // A high surrogate must be followed by an escaped low one (no lone surrogates).
            guard i + 2 <= bytes.count, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") else {
                throw JSONError.invalidUTF8
            }
            i += 2
            let low = try hex4(in: bytes, at: &i)
            guard (0xDC00...0xDFFF).contains(low) else { throw JSONError.invalidUTF8 }
            scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
        } else if (0xDC00...0xDFFF).contains(scalar) {
            throw JSONError.invalidUTF8
        }
        guard let u = Unicode.Scalar(scalar) else { throw JSONError.invalidUTF8 }
        if isNoncharacter(scalar) { hasNoncharacter = true }
        return u
    }

    private static func appendEscape(
        in bytes: UnsafeBufferPointer<UInt8>, at i: inout Int, into out: inout [UInt8], hasNoncharacter: inout Bool
    ) throws {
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
            let u = try decodeUnicodeEscape(in: bytes, at: &i, hasNoncharacter: &hasNoncharacter)
            for b in u.utf8 { out.append(b) }
        default: throw JSONError.syntax
        }
    }

    /// Raw UTF-8 key bytes: zero-copy slice into the input buffer for unescaped keys, owned bytes
    /// only when escapes were present. Valid only within the enclosing `withUnsafeBytes` call.
    private enum KeyBytes: Hashable {
        case slice(UnsafeBufferPointer<UInt8>)
        case owned([UInt8])

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.slice(let a), .slice(let b)):
                return a.count == b.count && (a.count == 0 || memcmp(a.baseAddress!, b.baseAddress!, a.count) == 0)
            case (.owned(let a), .owned(let b)):
                return a == b
            case (.slice(let a), .owned(let b)), (.owned(let b), .slice(let a)):
                return a.count == b.count && b.withUnsafeBufferPointer { bp in
                    a.count == 0 || memcmp(a.baseAddress!, bp.baseAddress!, a.count) == 0
                }
            }
        }

        func hash(into hasher: inout Hasher) {
            switch self {
            case .slice(let s):
                hasher.combine(s.count)
                if s.count > 0 { hasher.combine(bytes: UnsafeRawBufferPointer(s)) }
            case .owned(let a):
                hasher.combine(a.count)
                if !a.isEmpty { a.withUnsafeBytes { hasher.combine(bytes: $0) } }
            }
        }

        func equals(_ utf8: [UInt8]) -> Bool {
            switch self {
            case .slice(let s):
                return s.count == utf8.count && utf8.withUnsafeBufferPointer { bp in
                    s.count == 0 || memcmp(s.baseAddress!, bp.baseAddress!, s.count) == 0
                }
            case .owned(let a):
                return a == utf8
            }
        }
    }

    // MARK: - Streaming zero-AST validator

    private struct Validator {
        let bytes: UnsafeBufferPointer<UInt8>
        let allowRelevanceScore: Bool
        var i = 0
        var numberError: DecodingError?
        var keyStack: [KeyBytes] = []

        @inline(__always)
        mutating func skipSpace() {
            while i < bytes.count {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
            }
        }

        @inline(__always)
        func peek() throws -> UInt8 {
            guard i < bytes.count else { throw JSONError.syntax }
            return bytes[i]
        }

        mutating func value(depth: Int, inAPS: Bool, isRelevanceScore: Bool) throws {
            guard depth < JSONValue.maxDepth else { throw JSONError.tooDeep }
            switch try peek() {
            case UInt8(ascii: "{"):
                i += 1
                skipSpace()
                if try peek() == UInt8(ascii: "}") {
                    i += 1
                    return
                }
                let keyBase = keyStack.count
                defer { keyStack.removeLast(keyStack.count - keyBase) }
                var keySet: Set<KeyBytes>?
                let checkAPS = allowRelevanceScore && depth == 0
                let checkRel = allowRelevanceScore && depth == 1 && inAPS
                while true {
                    skipSpace()
                    guard try peek() == UInt8(ascii: "\"") else { throw JSONError.syntax }
                    let key = try readKey()
                    if keySet != nil {
                        guard keySet!.insert(key).inserted else { throw JSONError.duplicateMember }
                    } else {
                        for idx in keyBase..<keyStack.count where keyStack[idx] == key {
                            throw JSONError.duplicateMember
                        }
                        keyStack.append(key)
                        if keyStack.count - keyBase == 12 {
                            keySet = Set(keyStack[keyBase...])
                        }
                    }
                    skipSpace()
                    guard try peek() == UInt8(ascii: ":") else { throw JSONError.syntax }
                    i += 1
                    skipSpace()
                    let childInAPS = checkAPS && key.equals(StrictJSON.apsKey)
                    let childIsRel = checkRel && key.equals(StrictJSON.relevanceScoreKey)
                    try value(depth: depth + 1, inAPS: childInAPS, isRelevanceScore: childIsRel)
                    skipSpace()
                    let c = try peek()
                    i += 1
                    if c == UInt8(ascii: "}") { return }
                    guard c == UInt8(ascii: ",") else { throw JSONError.syntax }
                }
            case UInt8(ascii: "["):
                i += 1
                skipSpace()
                if try peek() == UInt8(ascii: "]") {
                    i += 1
                    return
                }
                while true {
                    skipSpace()
                    try value(depth: depth + 1, inAPS: false, isRelevanceScore: false)
                    skipSpace()
                    let c = try peek()
                    i += 1
                    if c == UInt8(ascii: "]") { return }
                    guard c == UInt8(ascii: ",") else { throw JSONError.syntax }
                }
            case UInt8(ascii: "\""):
                try skipString()
            case UInt8(ascii: "t"):
                guard i + 4 <= bytes.count, bytes[i + 1] == 0x72, bytes[i + 2] == 0x75, bytes[i + 3] == 0x65 else {
                    throw JSONError.syntax
                }
                i += 4
            case UInt8(ascii: "f"):
                guard i + 5 <= bytes.count, bytes[i + 1] == 0x61, bytes[i + 2] == 0x6C, bytes[i + 3] == 0x73, bytes[i + 4] == 0x65 else {
                    throw JSONError.syntax
                }
                i += 5
            case UInt8(ascii: "n"):
                guard i + 4 <= bytes.count, bytes[i + 1] == 0x75, bytes[i + 2] == 0x6C, bytes[i + 3] == 0x6C else {
                    throw JSONError.syntax
                }
                i += 4
            default:
                try number(isRelevanceScore: isRelevanceScore)
            }
        }

        mutating func number(isRelevanceScore: Bool) throws {
            let start = i
            var plain = true
            if i < bytes.count, bytes[i] == UInt8(ascii: "-") {
                plain = false
                i += 1
            }
            let digitsStart = i
            while i < bytes.count, bytes[i] >= 0x30, bytes[i] <= 0x39 { i += 1 }
            guard i > digitsStart else { throw JSONError.syntax }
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
            if plain, intEnd - digitsStart <= 16 {
                var v: UInt64 = 0
                var k = digitsStart
                while k < intEnd {
                    v = v &* 10 &+ UInt64(bytes[k] - 0x30)
                    k += 1
                }
                if v <= JSONValue.maxInt {
                    if isRelevanceScore, v > 1, numberError == nil {
                        numberError = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "relevance-score outside 0 to 1 (wire §13)"))
                    }
                    return
                }
            }
            if isRelevanceScore {
                let text = String(decoding: bytes[start..<i], as: UTF8.self)
                if let score = Double(text), (0...1).contains(score) { return }
                if numberError == nil {
                    numberError = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "number \(text) outside 0 to 2^53 - 1 (wire §3)"))
                }
                return
            }
            if numberError == nil {
                let text = String(decoding: bytes[start..<i], as: UTF8.self)
                numberError = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "number \(text) outside 0 to 2^53 - 1 (wire §3)"))
            }
        }

        mutating func skipString() throws {
            i += 1  // opening quote
            var hasNoncharacter = false
            let count = bytes.count
            while i < count {
                let c = bytes[i]
                if c == UInt8(ascii: "\"") {
                    i += 1
                    if hasNoncharacter { throw JSONError.invalidUTF8 }
                    return
                }
                if c < 0x80 {
                    if c == UInt8(ascii: "\\") {
                        i += 1
                        guard i < count else { throw JSONError.syntax }
                        let e = bytes[i]
                        i += 1
                        switch e {
                        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"),
                             UInt8(ascii: "b"), UInt8(ascii: "f"), UInt8(ascii: "n"), UInt8(ascii: "r"), UInt8(ascii: "t"):
                            break
                        case UInt8(ascii: "u"):
                            _ = try StrictJSON.decodeUnicodeEscape(in: bytes, at: &i, hasNoncharacter: &hasNoncharacter)
                        default:
                            throw JSONError.syntax
                        }
                    } else if c < 0x20 {
                        throw JSONError.syntax
                    } else {
                        i += 1
                    }
                } else {
                    i = StrictJSON.advanceNonASCII(in: bytes, from: i, hasNoncharacter: &hasNoncharacter)
                }
            }
            throw JSONError.syntax
        }

        mutating func readKey() throws -> KeyBytes {
            i += 1  // opening quote
            let start = i
            var hasNoncharacter = false
            let count = bytes.count
            while i < count {
                let c = bytes[i]
                if c == UInt8(ascii: "\"") {
                    let end = i
                    i += 1
                    if hasNoncharacter { throw JSONError.invalidUTF8 }
                    return .slice(UnsafeBufferPointer(rebasing: bytes[start..<end]))
                }
                if c < 0x80 {
                    if c == UInt8(ascii: "\\") {
                        var out = Array(bytes[start..<i])
                        i += 1
                        try StrictJSON.appendEscape(in: bytes, at: &i, into: &out, hasNoncharacter: &hasNoncharacter)
                        while i < count {
                            let b = bytes[i]
                            if b == UInt8(ascii: "\"") {
                                i += 1
                                if hasNoncharacter { throw JSONError.invalidUTF8 }
                                return .owned(out)
                            }
                            if b < 0x80 {
                                if b == UInt8(ascii: "\\") {
                                    i += 1
                                    try StrictJSON.appendEscape(in: bytes, at: &i, into: &out, hasNoncharacter: &hasNoncharacter)
                                } else if b < 0x20 {
                                    throw JSONError.syntax
                                } else {
                                    out.append(b)
                                    i += 1
                                }
                            } else {
                                let next = StrictJSON.advanceNonASCII(in: bytes, from: i, hasNoncharacter: &hasNoncharacter)
                                out.append(contentsOf: bytes[i..<next])
                                i = next
                            }
                        }
                        throw JSONError.syntax
                    } else if c < 0x20 {
                        throw JSONError.syntax
                    } else {
                        i += 1
                    }
                } else {
                    i = StrictJSON.advanceNonASCII(in: bytes, from: i, hasNoncharacter: &hasNoncharacter)
                }
            }
            throw JSONError.syntax
        }
    }

    // MARK: - AST parser

    private struct Parser {
        let bytes: UnsafeBufferPointer<UInt8>
        var i = 0
        var keyStack: [KeyBytes] = []

        @inline(__always)
        mutating func skipSpace() {
            while i < bytes.count {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
            }
        }

        @inline(__always)
        func peek() throws -> UInt8 {
            guard i < bytes.count else { throw JSONError.syntax }
            return bytes[i]
        }

        mutating func value(depth: Int) throws -> JSONValue {
            guard depth < JSONValue.maxDepth else { throw JSONError.tooDeep }
            switch try peek() {
            case UInt8(ascii: "{"):
                i += 1
                skipSpace()
                if try peek() == UInt8(ascii: "}") {
                    i += 1
                    return .object([])
                }
                var members = [JSONValue.Member]()
                let keyBase = keyStack.count
                defer { keyStack.removeLast(keyStack.count - keyBase) }
                var keySet: Set<KeyBytes>?
                while true {
                    skipSpace()
                    guard try peek() == UInt8(ascii: "\"") else { throw JSONError.syntax }
                    let (name, key) = try stringWithKey()
                    // Names are compared as Unicode scalar sequences, not canonical equivalence: "é"
                    // spelled two ways is two names, as in every other JSON parser.
                    if keySet != nil {
                        guard keySet!.insert(key).inserted else { throw JSONError.duplicateMember }
                    } else {
                        for idx in keyBase..<keyStack.count where keyStack[idx] == key {
                            throw JSONError.duplicateMember
                        }
                        keyStack.append(key)
                        if keyStack.count - keyBase == 12 {
                            keySet = Set(keyStack[keyBase...])
                        }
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
                guard i + 4 <= bytes.count, bytes[i + 1] == 0x72, bytes[i + 2] == 0x75, bytes[i + 3] == 0x65 else {
                    throw JSONError.syntax
                }
                i += 4
                return .bool(true)
            case UInt8(ascii: "f"):
                guard i + 5 <= bytes.count, bytes[i + 1] == 0x61, bytes[i + 2] == 0x6C, bytes[i + 3] == 0x73, bytes[i + 4] == 0x65 else {
                    throw JSONError.syntax
                }
                i += 5
                return .bool(false)
            case UInt8(ascii: "n"):
                guard i + 4 <= bytes.count, bytes[i + 1] == 0x75, bytes[i + 2] == 0x6C, bytes[i + 3] == 0x6C else {
                    throw JSONError.syntax
                }
                i += 4
                return .null
            default: return try number()
            }
        }

        mutating func number() throws -> JSONValue {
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
            if plain, intEnd - digitsStart <= 16 {
                var v: UInt64 = 0
                var k = digitsStart
                while k < intEnd {
                    v = v &* 10 &+ UInt64(bytes[k] - 0x30)
                    k += 1
                }
                if v <= JSONValue.maxInt { return .int(v) }
            }
            return .otherNumber(String(decoding: bytes[start..<i], as: UTF8.self))
        }

        mutating func string() throws -> String {
            try stringWithKey().0
        }

        mutating func stringWithKey() throws -> (String, KeyBytes) {
            i += 1  // the opening quote
            let start = i
            var hasNoncharacter = false
            let count = bytes.count
            while i < count {
                let c = bytes[i]
                if c == UInt8(ascii: "\"") {
                    let end = i
                    i += 1
                    if hasNoncharacter { throw JSONError.invalidUTF8 }
                    let slice = UnsafeBufferPointer(rebasing: bytes[start..<end])
                    return (String(decoding: slice, as: UTF8.self), .slice(slice))
                }
                if c < 0x80 {
                    if c == UInt8(ascii: "\\") {
                        var out = Array(bytes[start..<i])
                        i += 1
                        try StrictJSON.appendEscape(in: bytes, at: &i, into: &out, hasNoncharacter: &hasNoncharacter)
                        while i < count {
                            let b = bytes[i]
                            if b == UInt8(ascii: "\"") {
                                i += 1
                                if hasNoncharacter { throw JSONError.invalidUTF8 }
                                return (String(decoding: out, as: UTF8.self), .owned(out))
                            }
                            if b < 0x80 {
                                if b == UInt8(ascii: "\\") {
                                    i += 1
                                    try StrictJSON.appendEscape(in: bytes, at: &i, into: &out, hasNoncharacter: &hasNoncharacter)
                                } else if b < 0x20 {
                                    throw JSONError.syntax
                                } else {
                                    out.append(b)
                                    i += 1
                                }
                            } else {
                                let next = StrictJSON.advanceNonASCII(in: bytes, from: i, hasNoncharacter: &hasNoncharacter)
                                out.append(contentsOf: bytes[i..<next])
                                i = next
                            }
                        }
                        throw JSONError.syntax
                    } else if c < 0x20 {
                        throw JSONError.syntax
                    } else {
                        i += 1
                    }
                } else {
                    i = StrictJSON.advanceNonASCII(in: bytes, from: i, hasNoncharacter: &hasNoncharacter)
                }
            }
            throw JSONError.syntax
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
