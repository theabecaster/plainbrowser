import Foundation

/// The event stream, `GET /v1/events` (wire §6).
extension Wire {
    /// `meta`: the first event, and again after paging catches up.
    public struct MetaEvent: Wire.Model {
        public let head: UInt64
        public let expiredThrough: UInt64
        public let retiredPrekeys: [RetiredPrekey]
        /// This stream's generation; a newer one closes it with `replaced`.
        public let generation: UInt64

        enum CodingKeys: String, CodingKey {
            case head, expiredThrough = "expired_through", retiredPrekeys = "retired_prekeys", generation
        }
    }

    /// `typing`: one `ephemeral` envelope, never stored or replayed.
    public struct TypingEvent: Wire.Model {
        public let conversationID: ID16
        public let senderAccount: ID16
        public let senderDevice: ID16
        public let prekeyID: B64
        public let enc: B64
        public let ct: B64

        public func sealed() throws -> SealedEnvelope { SealedEnvelope(enc: try enc.bytes32(), ct: ct.data) }

        enum CodingKeys: String, CodingKey {
            case conversationID = "conversation_id", senderAccount = "sender_account", senderDevice = "sender_device",
                 prekeyID = "prekey_id", enc, ct
        }
    }

    /// `join`: a new device of the account registered a code (wire §4D).
    public struct JoinEvent: Equatable, Sendable, Decodable {
        public let joinID: Data
        public let kind: Int
        public let expiresInS: Int

        enum CodingKeys: String, CodingKey { case joinID = "join_id", kind, expiresInS = "expires_in_s" }

        public init(joinID: Data, kind: Int, expiresInS: Int) {
            self.joinID = joinID
            self.kind = kind
            self.expiresInS = expiresInS
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            guard let id = Base64URL.decode(try c.decode(String.self, forKey: .joinID)), id.count == 16 else {
                throw DecodingError.dataCorruptedError(forKey: .joinID, in: c, debugDescription: "join_id")
            }
            joinID = id
            kind = try c.decode(Int.self, forKey: .kind)
            expiresInS = try c.decode(Int.self, forKey: .expiresInS)
        }
    }

    /// `read`: this account's read position moved.
    public struct ReadEvent: Wire.Model {
        public let conversationID: ID16
        public let seq: UInt64

        enum CodingKeys: String, CodingKey { case conversationID = "conversation_id", seq }
    }

    /// One stream event (wire §6). `unknown` is an event type this client ignores; `malformed` is a
    /// known type whose data did not decode, which the client treats as a broken stream.
    public enum Event: Equatable, Sendable {
        case meta(MetaEvent)
        case row(QueueRow)
        case typing(TypingEvent)
        case read(ReadEvent)
        /// Another device of the account wrote the settings record (wire §4B).
        case settings(revision: UInt64)
        /// Another device of the account added history records (wire §4C).
        case history(head: UInt64)
        /// Another device of the account wrote the account's profile (wire §4A).
        case profile(revision: UInt64)
        /// A new device of the account shows a code to scan (wire §4D, Use Another Device).
        case join(JoinEvent)
        /// That code is gone: `cancelled`, `failed`, `replaced`, `sent` or `used` (wire §4D).
        case joinEnded(joinID: Data, reason: String)
        /// The `: hb` comment, every 25 s without other bytes.
        case heartbeat
        case rollover
        case resync(head: UInt64)
        case replaced(generation: UInt64)
        case revoked
        case unknown(String)
        case malformed(String)

        private struct Head: Decodable { let head: UInt64 }
        private struct Generation: Decodable { let generation: UInt64 }
        private struct Revision: Decodable { let revision: UInt64 }
        private struct JoinEnded: Decodable {
            let join_id: String
            let reason: String
        }
        private struct Empty: Decodable {}

        init(name: String, data: Data) {
            do {
                switch name {
                case "meta": self = .meta(try Wire.decode(MetaEvent.self, from: data))
                case "row": self = .row(try Wire.decode(QueueRow.self, from: data))
                case "typing": self = .typing(try Wire.decode(TypingEvent.self, from: data))
                case "read": self = .read(try Wire.decode(ReadEvent.self, from: data))
                case "settings": self = .settings(revision: try Wire.decode(Revision.self, from: data).revision)
                case "history": self = .history(head: try Wire.decode(Head.self, from: data).head)
                case "profile": self = .profile(revision: try Wire.decode(Revision.self, from: data).revision)
                case "join": self = .join(try Wire.decode(JoinEvent.self, from: data))
                case "join_ended":
                    let ended = try Wire.decode(JoinEnded.self, from: data)
                    guard let id = Base64URL.decode(ended.join_id), id.count == 16 else {
                        self = .malformed(name)
                        return
                    }
                    self = .joinEnded(joinID: id, reason: ended.reason)
                case "rollover":
                    _ = try Wire.decode(Empty.self, from: data)
                    self = .rollover
                case "resync": self = .resync(head: try Wire.decode(Head.self, from: data).head)
                case "replaced": self = .replaced(generation: try Wire.decode(Generation.self, from: data).generation)
                case "revoked":
                    _ = try Wire.decode(Empty.self, from: data)
                    self = .revoked
                default: self = .unknown(name)
                }
            } catch {
                self = .malformed(name)
            }
        }
    }

    /// An incremental `text/event-stream` parser (wire §6; the WHATWG event stream format): feed it
    /// bytes in any chunks, get the complete events out. Lines end with LF or CRLF; `event:`,
    /// `data:` and `id:` fields build an event, a blank line dispatches it, other fields are
    /// ignored, and a comment is ignored except the `: hb` heartbeat.
    public struct EventStreamParser: Sendable {
        private var line: [UInt8] = []
        private var name: String?
        private var data: [UInt8] = []
        private var hasData = false
        /// The last `id:` seen. The client resumes from its last processed `q`, not from this.
        public private(set) var lastEventID: String?

        public init() {}

        /// No line and no event's data is longer than this (the largest row is under 64 KiB). A
        /// stream that passes it is not ours: the parser stops, and the client reconnects.
        public static let maxBufferedBytes = 1 << 20
        /// True once the stream broke the limits. Nothing more is parsed.
        public private(set) var failed = false
        private var skipLF = false

        public mutating func feed(_ bytes: some Sequence<UInt8>) -> [Event] {
            var events = [Event]()
            for b in bytes {
                if failed { break }
                if skipLF {
                    skipLF = false
                    if b == 0x0A { continue }
                }
                // A line ends with LF, CRLF or a bare CR.
                guard b == 0x0A || b == 0x0D else {
                    line.append(b)
                    if line.count > Self.maxBufferedBytes { fail(&events) }
                    continue
                }
                skipLF = b == 0x0D
                if let e = process(line[...]) { events.append(e) }
                line.removeAll(keepingCapacity: true)
                if data.count > Self.maxBufferedBytes { fail(&events) }
            }
            return events
        }

        private mutating func fail(_ events: inout [Event]) {
            failed = true
            line = []
            data = []
            events.append(.malformed("stream"))
        }

        private mutating func process(_ line: ArraySlice<UInt8>) -> Event? {
            if line.isEmpty { return dispatch() }
            let colon = line.firstIndex(of: UInt8(ascii: ":")) ?? line.endIndex
            var value = colon < line.endIndex ? line[(colon + 1)...] : []
            if value.first == 0x20 { value = value.dropFirst() }
            if colon == line.startIndex { return value.elementsEqual("hb".utf8) ? .heartbeat : nil }
            switch String(decoding: line[..<colon], as: UTF8.self) {
            case "event": name = String(decoding: value, as: UTF8.self)
            case "data":
                if hasData { data.append(0x0A) }
                data.append(contentsOf: value)
                hasData = true
            case "id": if !value.contains(0) { lastEventID = String(decoding: value, as: UTF8.self) }
            default: break
            }
            return nil
        }

        private mutating func dispatch() -> Event? {
            defer {
                name = nil
                data.removeAll(keepingCapacity: true)
                hasData = false
            }
            guard hasData else { return nil }
            return Event(name: name ?? "message", data: Data(data))
        }
    }
}
