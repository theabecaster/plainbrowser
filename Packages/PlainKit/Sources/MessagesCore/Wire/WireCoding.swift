import Foundation

/// The JSON models of the wire contract (docs/messages-api.md). Decoding checks only the JSON rules
/// of wire §3; the accessors that convert to protocol types can fail.
public enum Wire {
    public typealias Model = Codable & Equatable & Sendable

    /// The bytes must first pass `StrictJSON`, and every number must be an integer in 0 to 2^53 −
    /// 1, except `relevance-score`. Unknown members are ignored.
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try StrictJSON.validate(data, allowRelevanceScore: true)
        return try JSONDecoder().decode(type, from: data)
    }

    /// Sorted keys. Members the spec always sends are written as `null` when empty
    /// (`Wire.Nullable`).
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(value)
    }
}

extension Wire {
    /// A member the spec always sends, `null` when it has no value. It must be present when
    /// decoding.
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

    /// base64url without padding (wire §3): one text form per byte string. Lengths are checked by
    /// the accessors that need them.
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

        /// Prekey ids (wire §3).
        public func id16() throws -> ID16 {
            guard let id = ID16(data) else { throw CanonicalError.badLength }
            return id
        }

        public func bytes32() throws -> Bytes32 {
            guard let b = Bytes32(data) else { throw CanonicalError.badLength }
            return b
        }
    }

    /// Standard base64 with padding, only for attachment `sha256` (wire §9: as S3 expects). The
    /// text must be the canonical encoding of its bytes.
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

/// Lowercase UUID strings only (wire §3).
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
