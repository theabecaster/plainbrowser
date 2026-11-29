import BrowserCore
@testable import Chat
import Foundation
import Synchronization
import Testing

// MARK: Waiting without polling

/// Every fake reports each change of its state here, and a test waits for a condition with
/// `until`: no polling, no real-time sleep. A condition that never holds hangs the test until its
/// time limit fails it, so nothing after a wait runs on a state it didn't reach.
enum Changes {
    private struct Waiter {
        let condition: @Sendable () -> Bool
        let continuation: CheckedContinuation<Void, Never>
    }

    private static let waiters = Mutex<[Waiter]>([])

    static func notify() {
        let ready = waiters.withLock { waiters -> [Waiter] in
            var ready: [Waiter] = []
            waiters.removeAll { waiter in
                guard waiter.condition() else { return false }
                ready.append(waiter)
                return true
            }
            return ready
        }
        for waiter in ready { waiter.continuation.resume() }
    }

    static func until(_ condition: @escaping @Sendable () -> Bool) async {
        if condition() { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let holds = waiters.withLock { waiters in
                if condition() { return true }
                waiters.append(Waiter(condition: condition, continuation: continuation))
                return false
            }
            if holds { continuation.resume() }
        }
    }
}

func until(_ condition: @escaping @Sendable () -> Bool) async {
    await Changes.until(condition)
}

// MARK: Network

/// A fake network: records requests and the byte limit each was read with, and answers through
/// `handler`. A body longer than the limit fails as `URLSessionChatHTTP` fails it. `inFlight`
/// counts loads not yet ended, so a test can check that nothing outlives a call.
final class FakeHTTP: ChatHTTPLoading {
    private struct State {
        var requests: [URLRequest] = []
        var limits: [Int] = []
        var inFlight = 0
    }

    private let state = Mutex(State())
    let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.handler = handler
    }

    func load(_ request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        state.withLock { state in
            state.requests.append(request)
            state.limits.append(limit)
            state.inFlight += 1
        }
        Changes.notify()
        defer {
            state.withLock { $0.inFlight -= 1 }
            Changes.notify()
        }
        let (data, response) = try await handler(request)
        guard data.count <= limit else { throw ChatError.badResponse }
        return (data, response)
    }

    var requestCount: Int { state.withLock(\.requests.count) }
    var requests: [URLRequest] { state.withLock(\.requests) }
    var urls: [URL] { requests.compactMap(\.url) }
    var limits: [Int] { state.withLock(\.limits) }
    var inFlight: Int { state.withLock(\.inFlight) }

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

/// A door a fake waits at until the test opens it. A waiter whose task is cancelled leaves at once
/// with `CancellationError`, as every seam's operations must.
final class Gate: Sendable {
    private struct State {
        var open = false
        var waiters: [Int: CheckedContinuation<Void, any Error>] = [:]
        var cancelledEarly: Set<Int> = []
        var next = 0
    }

    private let state = Mutex(State())

    func wait() async throws {
        let id = state.withLock { state in
            state.next += 1
            return state.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let ready = state.withLock { state -> Result<Void, any Error>? in
                    if state.open { return .success(()) }
                    if state.cancelledEarly.remove(id) != nil { return .failure(CancellationError()) }
                    state.waiters[id] = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) } else { Changes.notify() }
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard let waiter = state.waiters.removeValue(forKey: id) else {
                    state.cancelledEarly.insert(id)
                    return nil
                }
                return waiter
            }
            waiter?.resume(throwing: CancellationError())
            Changes.notify()
        }
    }

    func open() {
        let waiters = state.withLock { state in
            state.open = true
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume() }
        Changes.notify()
    }

    var waiting: Int { state.withLock(\.waiters.count) }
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
                    if state.cancelled.remove(id) != nil { return true }
                    state.waiters.append(Waiter(id: id, duration: duration, continuation: continuation))
                    return false
                }
                if cancelledAlready { continuation.resume(throwing: CancellationError()) }
                Changes.notify()
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else {
                    state.cancelled.insert(id)
                    return nil
                }
                return state.waiters.remove(at: index)
            }
            waiter?.continuation.resume(throwing: CancellationError())
            Changes.notify()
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
        Changes.notify()
    }

    /// Ends the waits in progress of `duration` only.
    func advance(_ duration: Duration) {
        let waiters = state.withLock { state in
            let matching = state.waiters.filter { $0.duration == duration }
            state.waiters.removeAll { $0.duration == duration }
            return matching
        }
        for waiter in waiters { waiter.continuation.resume() }
        Changes.notify()
    }

    /// Waits until the waits in progress are exactly `expected`.
    func waitForPending(_ expected: [Duration]) async {
        await until { self.pending == expected }
    }
}

// MARK: Sockets

/// A WebSocket the test drives: frames it delivers, drops and closes, and the pings it got. It
/// keeps the `ChatSocket` requirement: closing it, or cancelling a pending call, releases every
/// pending `receive()` and `sendPing()`. `outstanding` counts calls not yet ended.
final class FakeSocket: ChatSocket {
    enum PingMode {
        /// The pong comes at once.
        case answer
        /// It fails at once.
        case fail
        /// It never comes; closing the socket or cancelling the ping releases it.
        case hang
    }

    private struct State {
        var queued: [ChatSocketFrame] = []
        var receiver: (id: Int, continuation: CheckedContinuation<ChatSocketFrame, any Error>)?
        var hanging: [Int: CheckedContinuation<Void, any Error>] = [:]
        var cancelledEarly: Set<Int> = []
        var next = 0
        var isClosed = false
        var pings = 0
        var pingMode = PingMode.answer
        var outstanding = 0
    }

    private let state = Mutex(State())

    init(frames: [String] = [], pings: PingMode = .answer) {
        state.withLock {
            $0.queued = frames.map(ChatSocketFrame.text)
            $0.pingMode = pings
        }
    }

    private func begin() -> Int {
        state.withLock { state in
            state.next += 1
            state.outstanding += 1
            return state.next
        }
    }

    private func end() {
        state.withLock { $0.outstanding -= 1 }
        Changes.notify()
    }

    func receive() async throws -> ChatSocketFrame {
        let id = begin()
        defer { end() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ChatSocketFrame, any Error>) in
                let ready = state.withLock { state -> Result<ChatSocketFrame, any Error>? in
                    if state.cancelledEarly.remove(id) != nil { return .failure(CancellationError()) }
                    if !state.queued.isEmpty { return .success(state.queued.removeFirst()) }
                    if state.isClosed { return .failure(URLError(.networkConnectionLost)) }
                    state.receiver = (id, continuation)
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
                Changes.notify()
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<ChatSocketFrame, any Error>? in
                guard let receiver = state.receiver, receiver.id == id else {
                    state.cancelledEarly.insert(id)
                    return nil
                }
                state.receiver = nil
                return receiver.continuation
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func sendPing() async throws {
        let id = begin()
        defer { end() }
        let mode = state.withLock { state in
            state.pings += 1
            return state.pingMode
        }
        Changes.notify()
        switch mode {
        case .answer: return
        case .fail: throw URLError(.networkConnectionLost)
        case .hang:
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    let ready = state.withLock { state -> Result<Void, any Error>? in
                        if state.cancelledEarly.remove(id) != nil { return .failure(CancellationError()) }
                        if state.isClosed { return .failure(URLError(.networkConnectionLost)) }
                        state.hanging[id] = continuation
                        return nil
                    }
                    if let ready { continuation.resume(with: ready) }
                    Changes.notify()
                }
            } onCancel: {
                let waiter = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                    guard let waiter = state.hanging.removeValue(forKey: id) else {
                        state.cancelledEarly.insert(id)
                        return nil
                    }
                    return waiter
                }
                waiter?.resume(throwing: CancellationError())
            }
        }
    }

    func close() {
        let (receiver, hanging) = state.withLock { state in
            state.isClosed = true
            defer {
                state.receiver = nil
                state.hanging = [:]
            }
            return (state.receiver?.continuation, Array(state.hanging.values))
        }
        receiver?.resume(throwing: URLError(.networkConnectionLost))
        for ping in hanging { ping.resume(throwing: URLError(.networkConnectionLost)) }
        Changes.notify()
    }

    /// Delivers a frame, now or to the next `receive()`.
    func push(_ frame: ChatSocketFrame) {
        let waiter = state.withLock { state -> CheckedContinuation<ChatSocketFrame, any Error>? in
            guard let receiver = state.receiver else {
                state.queued.append(frame)
                return nil
            }
            state.receiver = nil
            return receiver.continuation
        }
        waiter?.resume(returning: frame)
        Changes.notify()
    }

    func push(_ text: String) { push(.text(text)) }

    /// The network drops the connection.
    func drop() { close() }

    var isClosed: Bool { state.withLock(\.isClosed) }
    var pings: Int { state.withLock(\.pings) }
    var hangingPings: Int { state.withLock(\.hanging.count) }
    /// A `receive()` waits with nothing queued: the client has taken every frame so far.
    var isWaiting: Bool { state.withLock { $0.receiver != nil && $0.queued.isEmpty } }
    var queuedCount: Int { state.withLock(\.queued.count) }
    var outstanding: Int { state.withLock(\.outstanding) }
}

/// Opens fake sockets: each `connect` takes the next scripted outcome; once the script runs out,
/// every connect opens a new socket. `.hold` waits until `releaseHeld()` or the task's
/// cancellation, as a slow handshake does.
final class FakeConnector: ChatSocketConnecting {
    enum Outcome {
        case open(FakeSocket)
        case fail(ChatError)
        case hold
    }

    private struct State {
        var script: [Outcome]
        var urls: [URL] = []
        var sockets: [FakeSocket] = []
        var pending = 0
        var cancelled = 0
    }

    private let state: Mutex<State>
    private let held = Gate()

    init(_ script: [Outcome] = []) {
        state = Mutex(State(script: script))
    }

    func connect(to url: URL) async throws -> any ChatSocket {
        let outcome = state.withLock { state -> Outcome in
            state.urls.append(url)
            state.pending += 1
            let outcome = state.script.isEmpty ? .open(FakeSocket()) : state.script.removeFirst()
            if case .open(let socket) = outcome { state.sockets.append(socket) }
            return outcome
        }
        Changes.notify()
        defer {
            state.withLock { $0.pending -= 1 }
            Changes.notify()
        }
        switch outcome {
        case .open(let socket): return socket
        case .fail(let error): throw error
        case .hold:
            do {
                try await held.wait()
            } catch {
                state.withLock { $0.cancelled += 1 }
                throw error
            }
            let socket = FakeSocket()
            state.withLock { $0.sockets.append(socket) }
            return socket
        }
    }

    func releaseHeld() { held.open() }

    var urls: [URL] { state.withLock(\.urls) }
    var connectCount: Int { state.withLock(\.urls.count) }
    var sockets: [FakeSocket] { state.withLock(\.sockets) }
    var pending: Int { state.withLock(\.pending) }
    var cancelledConnects: Int { state.withLock(\.cancelled) }
    var heldWaiting: Int { held.waiting }

    /// Every operation any of its sockets has in progress, and its pending connects.
    var outstanding: Int { pending + sockets.map(\.outstanding).reduce(0, +) }
}

// MARK: Reading a subscription

/// What a test's consumer has seen of a live subscription, and exactly how it ended.
final class LiveRecorder: Sendable {
    enum Outcome: Equatable {
        case reading
        case finished
        case failed(ChatError)
        /// An error that is not a `ChatError` (its description).
        case failedOther(String)
    }

    private struct State {
        var events: [ChatLiveEvent] = []
        var outcome = Outcome.reading
    }

    private let state = Mutex(State())

    var events: [ChatLiveEvent] { state.withLock(\.events) }
    var outcome: Outcome { state.withLock(\.outcome) }
    var ended: Bool { outcome != .reading }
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

    /// Reads `stream` in a task until it ends.
    func consume(_ stream: AsyncThrowingStream<ChatLiveEvent, any Error>) -> Task<Void, Never> {
        Task { await read(stream) }
    }

    /// Reads `stream` until it ends.
    func read(_ stream: AsyncThrowingStream<ChatLiveEvent, any Error>) async {
        do {
            for try await event in stream {
                state.withLock { $0.events.append(event) }
                Changes.notify()
            }
            state.withLock { $0.outcome = .finished }
        } catch let error as ChatError {
            state.withLock { $0.outcome = .failed(error) }
        } catch {
            state.withLock { $0.outcome = .failedOther(String(describing: error)) }
        }
        Changes.notify()
    }
}

/// Runs `steps` inside a subscription scope with a recorder reading it beside them, then returns
/// the recorder once the scope has ended and the reading with it.
func watch(
    _ live: ChatLive, thread id: String = "abcDEF0123", _ steps: (ChatSubscription, LiveRecorder) async throws -> Void
) async throws -> LiveRecorder {
    let recorder = LiveRecorder()
    var reading: Task<Void, Never>?
    try await live.withSubscription(thread: id) { subscription in
        reading = recorder.consume(subscription.events)
        try await steps(subscription, recorder)
    }
    await reading?.value
    return recorder
}

/// A base URL the tests use instead of the configured host.
let testBase = URL(string: "https://chat.test/v1")!

/// A client over `http` whose deadlines never pass by themselves.
func testClient(_ http: FakeHTTP, sleeper: FakeSleeper = FakeSleeper(), now fake: FakeNow? = nil, cacheSize: Int = 16, maxBytes: Int = 1_048_576) -> ChatClient {
    var clock: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    if let fake { clock = fake.now }
    return ChatClient(http: http, baseURL: testBase, cacheSize: cacheSize, maxBytes: maxBytes, sleeper: sleeper, now: clock)
}

// MARK: JSON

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

    /// A page; `hasMore` follows from the first seq unless given.
    static func page(messages: [String] = [message(seq: 1)], thread: String = thread(), hasMore: Bool? = nil, firstSeq: Int? = nil) -> String {
        let more = hasMore ?? ((firstSeq ?? 1) > 1)
        return #"{"thread":\#(thread),"messages":[\#(messages.joined(separator: ","))],"hasMore":\#(more),"here":0}"#
    }

    static func room(site: String = "example.com", siteThread: String = "null", threads: [String] = [], hashes: [String] = []) -> String {
        #"{"site":"\#(site)","state":"open","siteThread":\#(siteThread),"threads":[\#(threads.joined(separator: ","))],"pageHashes":[\#(hashes.joined(separator: ","))]}"#
    }

    static let emptyRoom = room()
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
