import BrowserCore
import Foundation

/// The wire contract's JSON (docs/research/site-chat-api.md) read into BrowserCore's chat values.
///
/// Lenient where the contract allows it and strict where a wrong value would mislead:
/// - unknown fields are ignored and a missing optional field is nil (the contract's rules);
/// - a missing or mistyped required field makes that object unreadable. In a list, only that
///   element is dropped; at the top of a response, the whole answer is `ChatError.badResponse`;
/// - an unknown thread `kind` (a later `dm`, say) drops that thread: the app can't show what it
///   doesn't know;
/// - an unknown thread `state` reads as `.locked`, the safest value that still shows the
///   messages: never `.live`, which would offer posting to a thread the server may have closed,
///   and never `.removed`, which would hide a readable thread;
/// - an unknown room `state` reads as `.blocked`, and a blocked room is always empty, so an owner's
///   opt-out is honoured even by an older app;
/// - thread ids must be the contract's 10 characters of `[0-9A-Za-z]`; anything else is dropped,
///   so a hostile answer can't steer a later request's path;
/// - an unknown live frame `type`, or a frame that doesn't parse, is skipped.
///
/// Every function here is nonisolated and synchronous; callers run them off the main thread.
enum ChatWire {
    static func siteRoom(from data: Data, requestedSite: String) throws(ChatError) -> ChatSiteRoom {
        let wire: SiteRoomWire
        do { wire = try JSONDecoder().decode(SiteRoomWire.self, from: data) } catch { throw .badResponse }
        let state: ChatSiteRoom.State = wire.state == "open" ? .open : .blocked
        let site = wire.site ?? requestedSite
        guard state == .open else { return ChatSiteRoom(site: site, state: .blocked) }
        var hashes: [String: String] = [:]
        for entry in wire.pageHashes?.compactMap(\.value) ?? [] {
            let hash = entry.h.lowercased()
            guard isURLHash(hash), isThreadID(entry.id), hashes[hash] == nil else { continue }
            hashes[hash] = entry.id
        }
        return ChatSiteRoom(
            site: site,
            state: .open,
            siteThread: wire.siteThread?.value.flatMap(\.summary),
            threads: wire.threads?.compactMap { $0.value?.summary } ?? [],
            pageHashes: hashes
        )
    }

    static func threadPage(from data: Data) throws(ChatError) -> ChatThreadPage {
        let wire: ThreadPageWire
        do { wire = try JSONDecoder().decode(ThreadPageWire.self, from: data) } catch { throw .badResponse }
        guard let thread = wire.thread.thread else { throw .badResponse }
        // Ascending by seq, each seq once, whatever order the server sent.
        var seen = Set<Int>()
        let messages = wire.messages.compactMap { $0.value?.message }
            .sorted { $0.seq < $1.seq }
            .filter { seen.insert($0.seq).inserted }
        return ChatThreadPage(thread: thread, messages: messages, hasMore: wire.hasMore, here: max(0, wire.here ?? 0))
    }

    /// One live frame, or nil for a frame to skip (unknown type, unreadable).
    static func liveEvent(from data: Data) -> ChatLiveEvent? {
        guard let frame = try? JSONDecoder().decode(LiveFrameWire.self, from: data) else { return nil }
        switch frame.type {
        case "message":
            return frame.message?.value?.message.map(ChatLiveEvent.message)
        case "deleted":
            guard let seq = frame.seq, seq >= 1 else { return nil }
            return .deleted(seq: seq)
        case "hidden":
            guard let seq = frame.seq, seq >= 1, let hidden = frame.hidden else { return nil }
            return .hidden(seq: seq, isHidden: hidden)
        case "here":
            guard let count = frame.count else { return nil }
            return .here(count: max(0, count))
        case "state":
            guard let state = frame.state else { return nil }
            return .state(threadState(state))
        case "resync":
            return .resync
        default:
            return nil
        }
    }

    static func liveEvent(from text: String) -> ChatLiveEvent? {
        liveEvent(from: Data(text.utf8))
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

    var message: ChatMessage? {
        guard seq >= 1 else { return nil }
        let author = self.author?.value.map { ChatAuthor(id: $0.id, handle: $0.handle) }
        return ChatMessage(
            seq: seq, author: author, body: deleted ? nil : body, createdAt: ChatWire.date(createdAt),
            replyTo: replyTo.flatMap { $0 >= 1 && $0 != seq ? $0 : nil }, isDeleted: deleted, isHidden: hidden
        )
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

private struct ThreadPageWire: Decodable {
    let thread: ThreadWire
    let messages: [Lenient<MessageWire>]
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
