import Foundation

/// The JSON models of the wire contract (docs/messages-api.md): every request, response, error
/// body, queue row, stream event and push payload. Each type converts to the protocol types it
/// carries (`SignedDeviceList`, `SignedCommit`, `SealedEnvelope`, ...) through accessors that can
/// fail; decoding itself checks only the JSON rules of wire §3.
public enum Wire {
    /// What every wire model conforms to.
    public typealias Model = Codable & Equatable & Sendable

    /// Decodes under wire §3: the bytes must first pass `StrictJSON` (I-JSON: valid UTF-8, no lone
    /// surrogates, no duplicate member names), and every number must be an integer in 0 to
    /// 2^53 − 1, except `relevance-score`. Unknown members are ignored.
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try checkNumbers(try StrictJSON.parse(data), path: [])
        return try JSONDecoder().decode(type, from: data)
    }

    /// Compact JSON with sorted keys. Members the spec always sends are written as `null` when
    /// empty (`Wire.Nullable`), so a re-encoded body has the same members.
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(value)
    }

    /// Integers are 0 to 2^53 − 1 everywhere, with one exception: `aps.relevance-score`, a fraction
    /// in 0 to 1 (wire §3, §13).
    private static func checkNumbers(_ v: JSONValue, path: [String]) throws {
        switch v {
        case .object(let members): for m in members { try checkNumbers(m.value, path: path + [m.name]) }
        case .array(let items): for i in items { try checkNumbers(i, path: path + ["[]"]) }
        case .int(let score) where path == ["aps", "relevance-score"]:
            guard score <= 1 else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "relevance-score outside 0 to 1 (wire §13)"))
            }
        case .otherNumber(let text):
            if path == ["aps", "relevance-score"], let score = Double(text), (0...1).contains(score) { return }
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "number \(text) outside 0 to 2^53 - 1 (wire §3)"))
        default: break
        }
    }
}

extension Wire {
    /// A member the spec always sends, `null` when it has no value (`retract_seq`, `bundle_seq`,
    /// `generation`, `muted_until`, `list`; wire §4 to §7). It must be present when decoding and is
    /// written as an explicit `null`, never dropped.
    @propertyWrapper
    public struct Nullable<Value: Wire.Model>: Wire.Model {
        public var wrappedValue: Value?

        public init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }

        public init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            wrappedValue = try c.decodeNil() ? nil : c.decode(Value.self)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            if let wrappedValue { try c.encode(wrappedValue) } else { try c.encodeNil() }
        }
    }

    /// Binary as base64url without padding (wire §3), decoded strictly by `Base64URL`: one text
    /// form per byte string. Lengths are checked by the accessors that need them.
    public struct B64: Wire.Model, Hashable {
        public let data: Data

        public init(_ data: some DataProtocol) { self.data = Data(data) }

        public init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            guard let d = Base64URL.decode(try c.decode(String.self)) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "not base64url without padding (wire §3)")
            }
            data = d
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(Base64URL.encode(data))
        }

        /// A 16-byte value carried as base64url: prekey ids (wire §3).
        public func id16() throws -> ID16 {
            guard let id = ID16(data) else { throw CanonicalError.badLength }
            return id
        }

        /// `enc`, keys and hashes.
        public func bytes32() throws -> Bytes32 {
            guard let b = Bytes32(data) else { throw CanonicalError.badLength }
            return b
        }
    }

    /// Standard base64 with padding, only for attachment `sha256` (wire §3, §9: as S3 expects).
    /// Strict: the text must be the canonical encoding of its bytes.
    public struct StdB64: Wire.Model, Hashable {
        public let data: Data

        public init(_ data: some DataProtocol) { self.data = Data(data) }

        public init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            guard let d = Data(base64Encoded: s), d.base64EncodedString() == s else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "not standard base64 (wire §9)")
            }
            data = d
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(data.base64EncodedString())
        }
    }
}

/// Ids travel as lowercase UUID strings (wire §3); `init?(uuidString:)` refuses any other form.
extension ID16: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        guard let id = ID16(uuidString: try c.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a lowercase UUID (wire §3)")
        }
        self = id
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(uuidString)
    }
}

/// `class` by its wire name (wire §5): `message`, `control`, `self`, `ephemeral`.
extension EnvelopeClass: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        guard let v = EnvelopeClass(wireName: try c.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "unknown class (wire §5)")
        }
        self = v
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wireName)
    }
}

/// `notify` by its wire name (wire §5, §13).
extension Notify: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        guard let v = Notify(wireName: try c.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "unknown notify (wire §5)")
        }
        self = v
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wireName)
    }
}
