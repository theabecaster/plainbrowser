import Foundation

/// APNs payloads (wire §13). The headers travel apart and are not modelled here.
extension Wire {
    public struct PushPayload: Wire.Model {
        public struct Alert: Wire.Model {
            /// `NEW_MESSAGE` on message pushes; the NSE writes the text. A request push (`r`)
            /// carries a plain `body` instead, which a build without kind `r` shows as sent.
            public let locKey: String?
            public let body: String?

            enum CodingKeys: String, CodingKey { case locKey = "loc-key", body }
        }

        public struct APS: Wire.Model {
            public let alert: Alert
            public let mutableContent: UInt64
            public let category: String
            public let threadID: String
            /// `default`, or absent for a silent alert.
            public let sound: String?
            /// `active` or `passive`.
            public let interruptionLevel: String
            /// 0 to 1, the only fraction on the wire; omitted on `c` and `x`.
            public let relevanceScore: Double?
            /// Absent on a request push.
            public let targetContentID: String?
            public let badge: UInt64

            enum CodingKeys: String, CodingKey {
                case alert, mutableContent = "mutable-content", category, threadID = "thread-id", sound,
                     interruptionLevel = "interruption-level", relevanceScore = "relevance-score",
                     targetContentID = "target-content-id", badge
            }
        }

        /// The push kind `k`.
        public enum Kind: String, Wire.Model {
            case messages = "m", mentions = "p", clear = "c", unsend = "x"
            /// A friend request (docs/decisions.md, "Friend-request notifications"): one quiet row
            /// per request, naming who asks and never the request's message.
            case request = "r"
        }

        /// `p`: what the NSE needs to open or fetch the envelope (wire §13).
        public struct Info: Wire.Model {
            public let k: Kind
            /// The conversation's push ref (`PushRef`).
            public let r: String
            /// The newest `seq`; for `x`, the retracted seq.
            public let s: UInt64
            /// The account's read position.
            public let rs: UInt64
            /// Row count, on `m` and `p`.
            public let n: UInt64?
            /// Other senders, on `m` and `p`.
            public let w: UInt64?
            /// `prekey_id || enc || ct`, when it fits.
            public let e: B64?
            /// The envelope's queue number, for `GET /v1/queue/rows/{q}`, when `e` does not fit.
            public let f: UInt64?
            /// `r` only: who asks, sealed to this device (`RequestPushSeal`).
            public let h: B64?

            enum CodingKeys: String, CodingKey { case k, r, s, rs, n, w, e, f, h }

            /// The members each kind carries (wire §13): `m` and `p` have `n`, `w` and one of `e`
            /// or `f`; `x` has one of `e` or `f`; `c` has neither; `r` has `h` and nothing else.
            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                k = try c.decode(Kind.self, forKey: .k)
                r = try c.decode(String.self, forKey: .r)
                s = try c.decode(UInt64.self, forKey: .s)
                rs = try c.decode(UInt64.self, forKey: .rs)
                n = try c.decodeIfPresent(UInt64.self, forKey: .n)
                w = try c.decodeIfPresent(UInt64.self, forKey: .w)
                e = try c.decodeIfPresent(B64.self, forKey: .e)
                f = try c.decodeIfPresent(UInt64.self, forKey: .f)
                h = try c.decodeIfPresent(B64.self, forKey: .h)
                let sources = (e == nil ? 0 : 1) + (f == nil ? 0 : 1)
                let valid: Bool = switch k {
                case .messages, .mentions: n != nil && w != nil && sources == 1 && h == nil
                case .unsend: sources == 1 && h == nil
                case .clear: sources == 0 && h == nil
                case .request: sources == 0 && n == nil && w == nil && h != nil
                }
                guard valid else {
                    throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "push members do not fit kind \(k.rawValue) (wire §13)"))
                }
            }

            /// Splits `e` into its prekey id (16 bytes), `enc` (32) and `ct` (the rest); nil without `e`.
            public func envelope() throws -> (prekeyID: ID16, sealed: SealedEnvelope)? {
                guard let d = e?.data else { return nil }
                guard d.count > 48, let id = ID16(d.prefix(16)), let enc = Bytes32(d.dropFirst(16).prefix(32)) else {
                    throw CanonicalError.badLength
                }
                return (id, SealedEnvelope(enc: enc, ct: Data(d.dropFirst(48))))
            }
        }

        public let aps: APS
        public let p: Info
    }
}
