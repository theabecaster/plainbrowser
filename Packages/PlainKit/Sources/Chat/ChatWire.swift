import BrowserCore
import Foundation

/// The wire contract's JSON (docs/research/site-chat-api.md) read into BrowserCore's chat values.
///
/// Lenient where the contract allows it, strict where a wrong value would mislead:
/// - unknown fields are ignored and a missing optional field is nil (the contract's rules);
/// - a site's room is an index: a thread in it that can't be read, or of an unknown `kind` (a
///   later `dm`, say), is left out and the rest kept. A room past the contract's caps (50 listed
///   threads, 2,000 page hashes) is refused whole;
/// - a page of messages is content: any message that can't be read, a `seq` out of range,
///   repeated or out of order, more messages than asked for, or one not under `before`, makes the
///   whole page `ChatError.badResponse`. Nothing is repaired silently, since a repaired page would
///   hide a hole in the thread;
/// - a message obeys the contract: a deleted one has neither body nor author (both are cleared
///   whatever the server sent); any other has a body of 1 to 500 Unicode scalars;
/// - an unknown thread `state` reads as `.locked`, the safest value that still shows the
///   messages: never `.live`, which would offer posting to a thread the server may have closed,
///   and never `.removed`, which would hide a readable thread;
/// - an unknown room `state` reads as `.blocked`, and a blocked room is always empty, so an
///   owner's opt-out is honoured even by an older app;
/// - thread ids must be the contract's 10 characters of `[0-9A-Za-z]`;
/// - a live frame of an unknown `type` is skipped; a frame of a known type that can't be read is
///   `malformed`, which the live connection treats as a possible hole (`ChatLiveEvent.resync`).
///
/// Every function here is nonisolated and synchronous; callers run them off the main thread.
enum ChatWire {
    /// The largest `seq` accepted: the largest integer a JavaScript server holds exactly. Anything
    /// above it is not a real position in a thread.
    static let maxSeq = 9_007_199_254_740_991

    static func siteRoom(from data: Data, requestedSite: String) throws(ChatError) -> ChatSiteRoom {
        let wire: SiteRoomWire
        do { wire = try JSONDecoder().decode(SiteRoomWire.self, from: data) } catch { throw .badResponse }
        let state: ChatSiteRoom.State = wire.state == "open" ? .open : .blocked
        let site = wire.site ?? requestedSite
        guard state == .open else { return ChatSiteRoom(site: site, state: .blocked) }
        let threads = wire.threads ?? []
        let entries = wire.pageHashes ?? []
        guard threads.count <= FixedChoices.chatMaxListedThreads, entries.count <= FixedChoices.chatMaxPageHashes else {
            throw .badResponse
        }
        var hashes: [String: String] = [:]
        for entry in entries.compactMap(\.value) {
            let hash = entry.h.lowercased()
            guard isURLHash(hash), isThreadID(entry.id), hashes[hash] == nil else { continue }
            hashes[hash] = entry.id
        }
        return ChatSiteRoom(
            site: site,
            state: .open,
            siteThread: wire.siteThread?.value.flatMap(\.summary),
            threads: threads.compactMap { $0.value?.summary },
            pageHashes: hashes
        )
    }

    /// A page asked for with `before` and `limit`; checked against both.
    static func threadPage(from data: Data, before: Int? = nil, limit: Int = FixedChoices.chatPageSize) throws(ChatError) -> ChatThreadPage {
        let wire: ThreadPageWire
        do { wire = try JSONDecoder().decode(ThreadPageWire.self, from: data) } catch { throw .badResponse }
        guard let thread = wire.thread.thread, wire.messages.count <= min(limit, FixedChoices.chatPageSize) else {
            throw .badResponse
        }
        var messages: [ChatMessage] = []
        messages.reserveCapacity(wire.messages.count)
        for element in wire.messages {
            guard let message = element.message, messages.last.map({ $0.seq < message.seq }) ?? true else {
                throw .badResponse
            }
            if let before, message.seq >= before { throw .badResponse }
            messages.append(message)
        }
        return ChatThreadPage(thread: thread, messages: messages, hasMore: wire.hasMore, here: max(0, wire.here ?? 0))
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
            guard let count = frame.count else { return .malformed }
            return .event(.here(count: max(0, count)))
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

    static func threadState(_ raw: String) -> ChatThread.State {
        switch raw {
        case "live": .live
        case "removed": .removed
        default: .locked
        }
    }

    static func isSeq(_ seq: Int) -> Bool {
        (1...maxSeq).contains(seq)
    }

    /// The contract's thread id: exactly 10 characters of `[0-9A-Za-z]`.
    static func isThreadID(_ id: String) -> Bool {
        id.utf8.count == 10 && id.utf8.allSatisfy { byte in
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
        }
    }

    /// A lowercase hex SHA-256: 64 characters of `[0-9a-f]`.
    static func isURLHash(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { byte in
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
        }
    }

    /// Whether `message` is one the contract allows. The scripted stand-in is held to this too.
    static func isValid(_ message: ChatMessage) -> Bool {
        guard isSeq(message.seq) else { return false }
        if message.isDeleted { return message.body == nil && message.author == nil }
        guard let body = message.body else { return false }
        return (1...FixedChoices.chatMaxBodyScalars).contains(body.unicodeScalars.count)
    }

    static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
    }
}

// MARK: Wire shapes

/// Decodes `T`, or holds nil when this one value doesn't decode, so one bad element never sinks
/// the list it is in.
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

    var summary: ChatThreadSummary? {
        let kind: ChatThreadSummary.Kind
        switch self.kind {
        case "site": kind = .site
        case "page": kind = .page
        default: return nil
        }
        guard ChatWire.isThreadID(id) else { return nil }
        return ChatThreadSummary(
            id: id, kind: kind, site: site, title: title, displayURL: displayUrl,
            lastMessageAt: ChatWire.date(lastMessageAt), messageCount: max(0, messageCount),
            posterCount: max(0, posterCount)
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
        guard let summary else { return nil }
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
    /// A present but unreadable author reads as a deleted account, not a lost message.
    let author: Lenient<AuthorWire>?
    let body: String?
    let createdAt: Int64
    let replyTo: Int?
    let deleted: Bool
    let hidden: Bool

    /// The message, or nil when it breaks the contract (`ChatWire.isValid`). A deleted message
    /// keeps neither its body nor its author, whatever was sent.
    var message: ChatMessage? {
        let author = deleted ? nil : self.author?.value.map { ChatAuthor(id: $0.id, handle: $0.handle) }
        let message = ChatMessage(
            seq: seq, author: author, body: deleted ? nil : body, createdAt: ChatWire.date(createdAt),
            // A reply names an earlier top-level message; any other value is a broken link, shown as
            // a top-level message (the text itself is intact).
            replyTo: replyTo.flatMap { (1..<seq).contains($0) ? $0 : nil }, isDeleted: deleted, isHidden: hidden
        )
        return ChatWire.isValid(message) ? message : nil
    }
}

private struct PageHashWire: Decodable {
    let h: String
    let id: String
}

private struct SiteRoomWire: Decodable {
    let site: String?
    let state: String
    let siteThread: Lenient<ThreadSummaryWire>?
    let threads: [Lenient<ThreadSummaryWire>]?
    let pageHashes: [Lenient<PageHashWire>]?
}

/// A page's messages, each read leniently so a bad one is seen (nil) rather than failing the
/// decoder; `threadPage` then refuses the page.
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
    /// Missing reads as 0: the contract sends 0 until the count ships, and an older server may
    /// leave it out.
    let here: Int?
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

    /// Only `type` is required; each other field is read leniently, since which ones a frame
    /// carries depends on its type.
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
