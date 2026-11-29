import BrowserCore
@testable import Chat
import Foundation
import Synchronization
import Testing

/// A fake network: records requests and the byte limit each was read with, and answers through
/// `handler`. A body longer than the limit fails as `URLSessionChatHTTP` fails it.
final class FakeHTTP: ChatHTTPLoading {
    let requests = Mutex<[URLRequest]>([])
    let limits = Mutex<[Int]>([])
    let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.handler = handler
    }

    func load(_ request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        requests.withLock { $0.append(request) }
        limits.withLock { $0.append(limit) }
        let (data, response) = try await handler(request)
        guard data.count <= limit else { throw ChatError.badResponse }
        return (data, response)
    }

    var requestCount: Int { requests.withLock(\.count) }
    var urls: [URL] { requests.withLock { $0.compactMap(\.url) } }

    static func answer(
        _ body: String, status: Int = 200, headers: [String: String] = [:]
    ) -> @Sendable (URLRequest) async throws -> (Data, URLResponse) {
        { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json; charset=utf-8"].merging(headers) { $1 }
            )!
            return (Data(body.utf8), response)
        }
    }
}

/// A door a fake loader waits at until the test opens it.
final class Gate: Sendable {
    private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func wait() async {
        await withCheckedContinuation { continuation in
            let open = state.withLock { state in
                if state.open { return true }
                state.waiters.append(continuation)
                return false
            }
            if open { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { state in
            state.open = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}

/// A clock for the client's cache: moves only when the test says.
final class FakeNow: Sendable {
    private let instant = Mutex(ContinuousClock.now)

    var now: @Sendable () -> ContinuousClock.Instant {
        { self.instant.withLock(\.self) }
    }

    func advance(_ duration: Duration) {
        instant.withLock { $0 += duration }
    }
}

/// Waits that end only when the test advances them, and record what was asked for. Cancelling a
/// waiting task ends its wait with `CancellationError`, as `Task.sleep` does.
final class FakeSleeper: ChatSleeping {
    private struct Waiter {
        let id: Int
        let duration: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var waiters: [Waiter] = []
        var cancelled: Set<Int> = []
        var nextID = 0
        var requested: [Duration] = []
    }

    private let state = Mutex(State())

    func sleep(for duration: Duration) async throws {
        let id = state.withLock { state in
            state.nextID += 1
            state.requested.append(duration)
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let cancelledAlready = state.withLock { state in
                    if state.cancelled.contains(id) { return true }
                    state.waiters.append(Waiter(id: id, duration: duration, continuation: continuation))
                    return false
                }
                if cancelledAlready { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                state.cancelled.insert(id)
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiters.remove(at: index)
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    /// The waits in progress, oldest first.
    var pending: [Duration] { state.withLock { $0.waiters.map(\.duration) } }
    /// Every wait asked for, in order.
    var requested: [Duration] { state.withLock(\.requested) }

    /// Ends every wait in progress.
    func advance() {
        let waiters = state.withLock { state in
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.continuation.resume() }
    }

    /// Ends the waits in progress of `duration` only.
    func advance(_ duration: Duration) {
        let waiters = state.withLock { state in
            let matching = state.waiters.filter { $0.duration == duration }
            state.waiters.removeAll { $0.duration == duration }
            return matching
        }
        for waiter in waiters { waiter.continuation.resume() }
    }

    /// Waits until the waits in progress are exactly `expected`; false (and an issue) if they
    /// never are.
    @discardableResult
    func waitForPending(equal expected: [Duration], sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        await eventually(sourceLocation: sourceLocation) { self.pending == expected }
        return pending == expected
    }
}

/// A WebSocket the test drives: frames it delivers, drops and closes, and the pings it got.
final class FakeSocket: ChatSocket {
    enum PingMode {
        /// The pong comes at once.
        case answer
        /// It fails at once.
        case fail
        /// It never comes; closing the socket releases the ping, as the protocol requires.
        case hang
        /// It never comes and nothing releases it, not even close or cancellation: a broken
        /// socket. `releaseStuckPings()` ends it after the test.
        case stuck
    }

    private struct State {
        var queued: [ChatSocketFrame] = []
        var waiter: CheckedContinuation<ChatSocketFrame, any Error>?
        var isClosed = false
        var pings = 0
        var pingMode = PingMode.answer
        var hanging: [CheckedContinuation<Void, any Error>] = []
        var stuck: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    init(frames: [String] = [], pings: PingMode = .answer) {
        state.withLock {
            $0.queued = frames.map(ChatSocketFrame.text)
            $0.pingMode = pings
        }
    }

    func receive() async throws -> ChatSocketFrame {
        try await withCheckedThrowingContinuation { continuation in
            let ready = state.withLock { state -> Result<ChatSocketFrame, any Error>? in
                if !state.queued.isEmpty { return .success(state.queued.removeFirst()) }
                if state.isClosed { return .failure(URLError(.networkConnectionLost)) }
                state.waiter = continuation
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    func sendPing() async throws {
        let mode = state.withLock { state in
            state.pings += 1
            return state.pingMode
        }
        switch mode {
        case .answer: return
        case .fail: throw URLError(.networkConnectionLost)
        case .hang:
            try await withCheckedThrowingContinuation { continuation in
                let closed = state.withLock { state in
                    if state.isClosed { return true }
                    state.hanging.append(continuation)
                    return false
                }
                if closed { continuation.resume(throwing: URLError(.networkConnectionLost)) }
            }
        case .stuck:
            await withCheckedContinuation { continuation in
                state.withLock { $0.stuck.append(continuation) }
            }
        }
    }

    func close() {
        let (waiter, hanging) = state.withLock { state in
            state.isClosed = true
            defer {
                state.waiter = nil
                state.hanging = []
            }
            return (state.waiter, state.hanging)
        }
        waiter?.resume(throwing: URLError(.networkConnectionLost))
        for ping in hanging { ping.resume(throwing: URLError(.networkConnectionLost)) }
    }

    /// Delivers a frame, now or to the next `receive()`.
    func push(_ frame: ChatSocketFrame) {
        let waiter = state.withLock { state -> CheckedContinuation<ChatSocketFrame, any Error>? in
            guard let waiter = state.waiter else {
                state.queued.append(frame)
                return nil
            }
            state.waiter = nil
            return waiter
        }
        waiter?.resume(returning: frame)
    }

    func push(_ text: String) { push(.text(text)) }

    /// The network drops the connection.
    func drop() { close() }

    func releaseStuckPings() {
        let stuck = state.withLock { state in
            defer { state.stuck = [] }
            return state.stuck
        }
        for ping in stuck { ping.resume() }
    }

    var isClosed: Bool { state.withLock(\.isClosed) }
    var pings: Int { state.withLock(\.pings) }
    var isWaiting: Bool { state.withLock { $0.waiter != nil } }
    var queuedCount: Int { state.withLock(\.queued.count) }
}

/// Opens fake sockets: each `connect` takes the next scripted outcome; once the script runs out,
/// every connect opens a new socket.
final class FakeConnector: ChatSocketConnecting {
    enum Outcome {
        case open(FakeSocket)
        case fail(ChatError)
    }

    private struct State {
        var script: [Outcome]
        var urls: [URL] = []
        var sockets: [FakeSocket] = []
    }

    private let state: Mutex<State>

    init(_ script: [Outcome] = []) {
        state = Mutex(State(script: script))
    }

    func connect(to url: URL) async throws -> any ChatSocket {
        let outcome = state.withLock { state -> Outcome in
            state.urls.append(url)
            let outcome = state.script.isEmpty ? .open(FakeSocket()) : state.script.removeFirst()
            if case .open(let socket) = outcome { state.sockets.append(socket) }
            return outcome
        }
        switch outcome {
        case .open(let socket): return socket
        case .fail(let error): throw error
        }
    }

    var urls: [URL] { state.withLock(\.urls) }
    var connectCount: Int { urls.count }
    var sockets: [FakeSocket] { state.withLock(\.sockets) }
}

/// What a test's consumer has seen of a live subscription so far, and how it ended.
final class LiveRecorder: Sendable {
    private struct State {
        var events: [ChatLiveEvent] = []
        var ended = false
        var error: (any Error)?
    }

    private let state = Mutex(State())

    var events: [ChatLiveEvent] { state.withLock(\.events) }
    var ended: Bool { state.withLock(\.ended) }
    var error: ChatError? { state.withLock { $0.error as? ChatError } }
    var messageSeqs: [Int] {
        events.compactMap { event in
            if case .message(let message) = event { return message.seq }
            return nil
        }
    }

    /// Everything but the messages, for checking the connection's signals.
    var signals: [ChatLiveEvent] {
        events.filter { if case .message = $0 { false } else { true } }
    }

    /// Reads `stream` in a task until it ends; cancel the task to stop reading.
    func consume(_ stream: AsyncThrowingStream<ChatLiveEvent, any Error>) -> Task<Void, Never> {
        Task {
            do {
                for try await event in stream {
                    state.withLock { $0.events.append(event) }
                }
            } catch {
                state.withLock { $0.error = error }
            }
            state.withLock { $0.ended = true }
        }
    }
}

/// Polls `condition`, yielding between looks, and records an issue if it doesn't hold within
/// 30 s. The bound only stops a broken test; nothing is timed by it (a loaded test Mac running
/// every suite in parallel stretches any tight bound).
func eventually(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(30)
    var looks = 0
    while ContinuousClock.now < deadline {
        if condition() { return }
        looks += 1
        if looks.isMultiple(of: 100) { try? await Task.sleep(for: .milliseconds(1)) } else { await Task.yield() }
    }
    Issue.record("condition never held", sourceLocation: sourceLocation)
}

/// A base URL the tests use instead of the configured host.
let testBase = URL(string: "https://chat.test/v1")!

/// JSON for the contract's objects.
enum ChatJSON {
    static func summary(
        id: String = "abcDEF0123", kind: String = "page", site: String = "example.com", title: String? = "A page",
        lastMessageAt: Int = 1_700_000_000_000, messageCount: Int = 3, posterCount: Int = 2
    ) -> String {
        let title = title.map { #""title":"\#($0)","# } ?? ""
        return #"{"id":"\#(id)","kind":"\#(kind)","site":"\#(site)",\#(title)"displayUrl":"example.com/a","lastMessageAt":\#(lastMessageAt),"messageCount":\#(messageCount),"posterCount":\#(posterCount)}"#
    }

    static func thread(id: String = "abcDEF0123", kind: String = "page", state: String = "live", listed: Bool = true) -> String {
        #"{"id":"\#(id)","kind":"\#(kind)","site":"example.com","title":"A page","displayUrl":null,"lastMessageAt":1700000000000,"messageCount":2,"posterCount":1,"state":"\#(state)","listed":\#(listed),"createdAt":1690000000000}"#
    }

    static func message(seq: Int, body: String = "hello", replyTo: Int? = nil, deleted: Bool = false, hidden: Bool = false) -> String {
        let reply = replyTo.map { #","replyTo":\#($0)"# } ?? ""
        let author = deleted ? "null" : #"{"id":"u1","handle":"maya"}"#
        let body = deleted ? "null" : #""\#(body)""#
        return #"{"seq":\#(seq),"author":\#(author),"body":\#(body),"createdAt":1700000000000\#(reply),"deleted":\#(deleted),"hidden":\#(hidden)}"#
    }

    static func messageFrame(seq: Int, body: String = "hello") -> String {
        #"{"type":"message","message":\#(message(seq: seq, body: body))}"#
    }

    static func page(messages: [String] = [message(seq: 1)], thread: String = thread(), hasMore: Bool = false) -> String {
        #"{"thread":\#(thread),"messages":[\#(messages.joined(separator: ","))],"hasMore":\#(hasMore),"here":0}"#
    }

    static let emptyRoom = #"{"site":"example.com","state":"open","siteThread":null,"threads":[],"pageHashes":[]}"#
    static let hashA = String(repeating: "a", count: 64)
}

/// Chat values written back as the contract's JSON, so the scripted stand-in's answers can be
/// read through the real decoder (`ScriptedConformanceTests`).
enum WireEncoder {
    private static func string(_ value: String?) -> Any { value.map { $0 as Any } ?? NSNull() }
    private static func millis(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1_000).rounded()) }

    static func summary(_ summary: ChatThreadSummary) -> [String: Any] {
        [
            "id": summary.id, "kind": summary.kind == .site ? "site" : "page", "site": summary.site,
            "title": string(summary.title), "displayUrl": string(summary.displayURL),
            "lastMessageAt": millis(summary.lastMessageAt), "messageCount": summary.messageCount,
            "posterCount": summary.posterCount,
        ]
    }

    static func thread(_ thread: ChatThread) -> [String: Any] {
        var json = summary(thread.summary)
        json["state"] = switch thread.state {
        case .live: "live"
        case .locked: "locked"
        case .removed: "removed"
        }
        json["listed"] = thread.isListed
        json["createdAt"] = millis(thread.createdAt)
        return json
    }

    static func message(_ message: ChatMessage) -> [String: Any] {
        [
            "seq": message.seq,
            "author": message.author.map { ["id": $0.id, "handle": $0.handle] as Any } ?? NSNull(),
            "body": string(message.body), "createdAt": millis(message.createdAt),
            "replyTo": message.replyTo.map { $0 as Any } ?? NSNull(),
            "deleted": message.isDeleted, "hidden": message.isHidden,
        ]
    }

    static func data(_ json: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: json)
    }

    static func room(_ room: ChatSiteRoom) -> Data {
        data([
            "site": room.site, "state": room.state == .open ? "open" : "blocked",
            "siteThread": room.siteThread.map { summary($0) as Any } ?? NSNull(),
            "threads": room.threads.map(summary),
            "pageHashes": room.pageHashes.map { ["h": $0.key, "id": $0.value] },
        ])
    }

    static func page(_ page: ChatThreadPage) -> Data {
        data(["thread": thread(page.thread), "messages": page.messages.map(message), "hasMore": page.hasMore, "here": page.here])
    }

    /// The frame for a live event; nil for the connection's own signals, which are not frames.
    static func frame(_ event: ChatLiveEvent) -> String? {
        let json: [String: Any]
        switch event {
        case .message(let m): json = ["type": "message", "message": message(m)]
        case .deleted(let seq): json = ["type": "deleted", "seq": seq]
        case .hidden(let seq, let hidden): json = ["type": "hidden", "seq": seq, "hidden": hidden]
        case .here(let count): json = ["type": "here", "count": count]
        case .state(let state): json = ["type": "state", "state": state == .live ? "live" : state == .locked ? "locked" : "removed"]
        case .resync: json = ["type": "resync"]
        case .connected, .reconnecting: return nil
        }
        return String(decoding: data(json), as: UTF8.self)
    }
}
