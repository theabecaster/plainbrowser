import BrowserCore
import Foundation

/// The wire contract's JSON (docs/research/site-chat-api.md) read into BrowserCore's chat values.
///
/// Two rules, kept apart:
/// - **Unknown fields are ignored**, and a missing optional field is nil (the contract's rules).
///   So are unknown enum values, each read as its safe fallback: they are a newer server's
///   vocabulary, not corruption (an unknown thread `state` is `.locked`, an unknown room `state`
///   is `.blocked`, an unknown live frame `type` is skipped).
/// - **Corrupt known data is `ChatError.badResponse`**, the whole answer: a missing required field
///   (a missing list is not an empty list), a value of the wrong type or out of range, an id that
///   isn't the contract's, a room for another site or with a thread of another site or kind,
///   repeated or conflicting entries, a page that is not one run of adjacent `seq`s or not the
///   thread asked for, a body outside the contract's length, a reply not below its message. Nothing
///   is repaired silently, since a repaired answer could hide content or show another's.
///
/// No wire value reaches an operation that can trap: every number is range-checked with
/// comparisons before any arithmetic, range or `Date` is made from it.
///
/// Every function here is nonisolated and synchronous; callers run them off the main thread.
enum ChatWire {
    /// The largest `seq` accepted: the largest integer a JavaScript server holds exactly. Anything
    /// above it is not a real position in a thread.
    static let maxSeq = 9_007_199_254_740_991
    /// Times the contract can carry: from 1970 to JavaScript's last `Date` (year 275760), in ms.
    static let maxMilliseconds: Int64 = 8_640_000_000_000_000

    static func siteRoom(from data: Data, requestedSite: String) throws(ChatError) -> ChatSiteRoom {
        let wire: SiteRoomWire
        do { wire = try JSONDecoder().decode(SiteRoomWire.self, from: data) } catch { throw .badResponse }
        guard wire.site == requestedSite else { throw .badResponse }
        switch wire.state {
        case "open":
            break
        case "blocked":
            // "Everything else is empty": a blocked room with content is not the contract's.
            guard wire.siteThread == nil, wire.threads.isEmpty, wire.pageHashes.isEmpty else { throw .badResponse }
            return ChatSiteRoom(site: requestedSite, state: .blocked)
        default:
            // A newer state: shown as blocked, the safe fallback, whatever came with it.
            return ChatSiteRoom(site: requestedSite, state: .blocked)
        }
        guard wire.threads.count <= FixedChoices.chatMaxListedThreads, wire.pageHashes.count <= FixedChoices.chatMaxPageHashes else {
            throw .badResponse
        }
        func member(_ summary: ThreadSummaryWire, kind: ChatThreadSummary.Kind) throws(ChatError) -> ChatThreadSummary {
            guard let summary = summary.summary, summary.kind == kind, summary.site == requestedSite else { throw .badResponse }
            return summary
        }
        let siteThread = try wire.siteThread.map { (summary) throws(ChatError) in try member(summary, kind: .site) }
        var threads: [ChatThreadSummary] = []
        var ids = Set<String>()
        for summary in wire.threads {
            let thread = try member(summary, kind: .page)
            guard ids.insert(thread.id).inserted else { throw .badResponse }
            threads.append(thread)
        }
        var hashes: [String: String] = [:]
        for entry in wire.pageHashes {
            guard isURLHash(entry.h), isThreadID(entry.id) else { throw .badResponse }
            if let known = hashes[entry.h] {
                guard known == entry.id else { throw .badResponse }
                continue
            }
            hashes[entry.h] = entry.id
        }
        return ChatSiteRoom(site: requestedSite, state: .open, siteThread: siteThread, threads: threads, pageHashes: hashes)
    }

    /// A page of thread `id` asked for with `before` and `limit`; checked against all three.
    static func threadPage(
        from data: Data, id: String, before: Int? = nil, limit: Int = FixedChoices.chatPageSize
    ) throws(ChatError) -> ChatThreadPage {
        let wire: ThreadPageWire
        do { wire = try JSONDecoder().decode(ThreadPageWire.self, from: data) } catch { throw .badResponse }
        guard let thread = wire.thread.thread, thread.id == id,
              wire.messages.count <= min(limit, FixedChoices.chatPageSize), wire.here >= 0
        else { throw .badResponse }
        var messages: [ChatMessage] = []
        messages.reserveCapacity(wire.messages.count)
        for element in wire.messages {
            guard let message = element.message else { throw .badResponse }
            // One run: each seq one above the last (both are at most `maxSeq`, so no overflow).
            if let last = messages.last, message.seq != last.seq + 1 { throw .badResponse }
            if let before, message.seq >= before { throw .badResponse }
            messages.append(message)
        }
        // With no holes in a thread, older messages exist exactly when the first isn't seq 1.
        let hasOlder = messages.first.map { $0.seq > 1 } ?? false
        guard wire.hasMore == hasOlder || (messages.isEmpty && before != nil) else { throw .badResponse }
        return ChatThreadPage(thread: thread, messages: messages, hasMore: wire.hasMore, here: wire.here)
    }

    /// What one live frame says.
    enum Frame: Equatable {
        case event(ChatLiveEvent)
        /// A type this app doesn't know (a later version's): skip it.
        case unknown
        /// Not JSON, no type, or a known type that can't be read: something may be missing.
        case malformed
    }

    static func frame(from data: Data) -> Frame {
        guard let frame = try? JSONDecoder().decode(LiveFrameWire.self, from: data) else { return .malformed }
        switch frame.type {
        case "message":
            guard let message = frame.message?.value?.message else { return .malformed }
            return .event(.message(message))
        case "deleted":
            guard let seq = frame.seq, isSeq(seq) else { return .malformed }
            return .event(.deleted(seq: seq))
        case "hidden":
            guard let seq = frame.seq, isSeq(seq), let hidden = frame.hidden else { return .malformed }
            return .event(.hidden(seq: seq, isHidden: hidden))
        case "here":
            guard let count = frame.count, count >= 0 else { return .malformed }
            return .event(.here(count: count))
        case "state":
            guard let state = frame.state else { return .malformed }
            return .event(.state(threadState(state)))
        case "resync":
            return .event(.resync)
        default:
            return .unknown
        }
    }

    static func frame(from text: String) -> Frame {
        frame(from: Data(text.utf8))
    }

    /// The contract's error code in an error body, if the body is one.
    static func errorCode(from data: Data) -> String? {
        (try? JSONDecoder().decode(ErrorWire.self, from: data))?.error.code
    }

    /// An unknown state is a newer server's: `.locked`, the safest value that still shows the
    /// messages (never `.live`, which would offer posting to a thread the server may have closed,
    /// never `.removed`, which would hide a readable thread).
    static func threadState(_ raw: String) -> ChatThread.State {
        switch raw {
        case "live": .live
        case "removed": .removed
        default: .locked
        }
    }

    static func isSeq(_ seq: Int) -> Bool {
        seq >= 1 && seq <= maxSeq
    }

    static func isTime(_ milliseconds: Int64) -> Bool {
        milliseconds >= 0 && milliseconds <= maxMilliseconds
    }

    static func isCount(_ count: Int) -> Bool {
        count >= 0
    }

    /// The contract's thread id: exactly 10 characters of `[0-9A-Za-z]`.
    static func isThreadID(_ id: String) -> Bool {
        id.utf8.count == 10 && id.utf8.allSatisfy { byte in
            (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
        }
    }

    /// A lowercase hex SHA-256: 64 characters of `[0-9a-f]`.
    static func isURLHash(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { byte in
            (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f"))
        }
    }

    /// The contract's site key: `^[a-z0-9-]{1,63}(\.[a-z0-9-]{1,63}){1,10}$`, at most 253
    /// characters. A registrable domain only: no path, port, scheme, upper case or other character
    /// can pass, so nothing but the site ever leaves the device.
    static func isSite(_ site: String) -> Bool {
        let bytes = Array(site.utf8)
        guard bytes.count <= 253 else { return false }
        var labels = 0
        var labelLength = 0
        for byte in bytes {
            if byte == UInt8(ascii: ".") {
                guard labelLength >= 1 else { return false }
                labels += 1
                labelLength = 0
                continue
            }
            let allowed = (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) || byte == UInt8(ascii: "-")
            guard allowed, labelLength < 63 else { return false }
            labelLength += 1
        }
        guard labelLength >= 1 else { return false }
        labels += 1
        return labels >= 2 && labels <= 11
    }

    /// Whether `message` is one the contract allows. The scripted stand-in is held to this too.
    static func isValid(_ message: ChatMessage) -> Bool {
        guard isSeq(message.seq) else { return false }
        if let reply = message.replyTo, !(reply >= 1 && reply < message.seq) { return false }
        if message.isDeleted { return message.body == nil && message.author == nil }
        guard let body = message.body else { return false }
        return ChatText.isAllowedBody(body)
    }

    /// Only for checked values (`isTime`).
    static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
    }
}

// MARK: Wire shapes

/// Decodes `T`, or holds nil when this one value doesn't decode, so a frame's fields can be read
/// one by one and the frame's type decide which must be there.
private struct Lenient<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: any Decoder) throws {
        value = try? T(from: decoder)
    }
}

private struct ThreadSummaryWire: Decodable {
    let id: String
    let kind: String
    let site: String
    let title: String?
    let displayUrl: String?
    let lastMessageAt: Int64
    let messageCount: Int
    let posterCount: Int

    /// Nil when a value is corrupt, or of a kind this app doesn't know.
    var summary: ChatThreadSummary? {
        let kind: ChatThreadSummary.Kind
        switch self.kind {
        case "site": kind = .site
        case "page": kind = .page
        default: return nil
        }
        guard ChatWire.isThreadID(id), ChatWire.isTime(lastMessageAt), ChatWire.isCount(messageCount), ChatWire.isCount(posterCount)
        else { return nil }
        return ChatThreadSummary(
            id: id, kind: kind, site: site, title: title, displayURL: displayUrl,
            lastMessageAt: ChatWire.date(lastMessageAt), messageCount: messageCount, posterCount: posterCount
        )
    }
}

private struct ThreadWire: Decodable {
    let id: String
    let kind: String
    let site: String
    let title: String?
    let displayUrl: String?
    let lastMessageAt: Int64
    let messageCount: Int
    let posterCount: Int
    let state: String
    let listed: Bool
    let createdAt: Int64

    var thread: ChatThread? {
        let summary = ThreadSummaryWire(
            id: id, kind: kind, site: site, title: title, displayUrl: displayUrl, lastMessageAt: lastMessageAt,
            messageCount: messageCount, posterCount: posterCount
        ).summary
        guard let summary, ChatWire.isTime(createdAt) else { return nil }
        return ChatThread(
            summary: summary, state: ChatWire.threadState(state), isListed: listed, createdAt: ChatWire.date(createdAt)
        )
    }
}

private struct AuthorWire: Decodable {
    let id: String
    let handle: String
}

private struct MessageWire: Decodable {
    let seq: Int
    let author: AuthorWire?
    let body: String?
    let createdAt: Int64
    let replyTo: Int?
    let deleted: Bool
    let hidden: Bool

    /// The message, or nil when it breaks the contract. `seq` and the time are checked before
    /// anything is built from them. A deleted message keeps neither its body nor its author,
    /// whatever was sent.
    var message: ChatMessage? {
        guard ChatWire.isSeq(seq), ChatWire.isTime(createdAt) else { return nil }
        let author = deleted ? nil : author.map { ChatAuthor(id: $0.id, handle: $0.handle) }
        let message = ChatMessage(
            seq: seq, author: author, body: deleted ? nil : body, createdAt: ChatWire.date(createdAt),
            replyTo: replyTo, isDeleted: deleted, isHidden: hidden
        )
        return ChatWire.isValid(message) ? message : nil
    }
}

private struct PageHashWire: Decodable {
    let h: String
    let id: String
}

private struct SiteRoomWire: Decodable {
    let site: String
    let state: String
    /// Optional by the contract: missing equals null.
    let siteThread: ThreadSummaryWire?
    let threads: [ThreadSummaryWire]
    let pageHashes: [PageHashWire]
}

/// A page's messages, each read so that a bad one is seen (nil) rather than failing the decoder;
/// `threadPage` then refuses the page.
private struct PageMessageWire: Decodable {
    let message: ChatMessage?

    init(from decoder: any Decoder) throws {
        message = (try? MessageWire(from: decoder))?.message
    }
}

private struct ThreadPageWire: Decodable {
    let thread: ThreadWire
    let messages: [PageMessageWire]
    let hasMore: Bool
    let here: Int
}

private struct LiveFrameWire: Decodable {
    let type: String
    let message: Lenient<MessageWire>?
    let seq: Int?
    let hidden: Bool?
    let count: Int?
    let state: String?

    enum CodingKeys: CodingKey {
        case type, message, seq, hidden, count, state
    }

    /// Only `type` is required; each other field is read on its own, since which ones a frame
    /// carries depends on its type (`frame(from:)` then requires them).
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        message = try? container.decodeIfPresent(Lenient<MessageWire>.self, forKey: .message)
        seq = try? container.decodeIfPresent(Int.self, forKey: .seq)
        hidden = try? container.decodeIfPresent(Bool.self, forKey: .hidden)
        count = try? container.decodeIfPresent(Int.self, forKey: .count)
        state = try? container.decodeIfPresent(String.self, forKey: .state)
    }
}

private struct ErrorWire: Decodable {
    struct Body: Decodable { let code: String }
    let error: Body
}
