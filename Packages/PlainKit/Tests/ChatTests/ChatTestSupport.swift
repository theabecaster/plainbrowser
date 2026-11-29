import BrowserCore
import Chat
import Foundation
import Synchronization
import Testing

/// A fake network: records requests and answers through `handler`.
final class FakeHTTP: HTTPLoading {
    let requests = Mutex<[URLRequest]>([])
    let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.handler = handler
    }

    func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.withLock { $0.append(request) }
        return try await handler(request)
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

    /// Waits until the waits in progress are exactly `expected`; false (and an issue) if they
    /// never are. Use this over `waitForPending(_:)` when a wait is about to be replaced (a
    /// drop cancels the ping wait, then the backoff wait starts).
    @discardableResult
    func waitForPending(equal expected: [Duration], sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        await eventually(sourceLocation: sourceLocation) { self.pending == expected }
        return pending == expected
    }

    /// Waits until exactly `count` waits are in progress, then returns their durations.
    @discardableResult
    func waitForPending(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async -> [Duration] {
        await eventually(sourceLocation: sourceLocation) { self.pending.count == count }
        return pending
    }
}

/// A WebSocket the test drives: frames it delivers, drops and closes, and the pings it got.
final class FakeSocket: ChatSocket {
    private struct State {
        var queued: [ChatSocketFrame] = []
        var waiter: CheckedContinuation<ChatSocketFrame, any Error>?
        var isClosed = false
        var pings = 0
        var pingsFail = false
    }

    private let state = Mutex(State())

    init(frames: [String] = []) {
        state.withLock { $0.queued = frames.map(ChatSocketFrame.text) }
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
        let fails = state.withLock { state in
            state.pings += 1
            return state.pingsFail
        }
        if fails { throw URLError(.networkConnectionLost) }
    }

    func close() {
        let waiter = state.withLock { state in
            state.isClosed = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(throwing: URLError(.networkConnectionLost))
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

    var isClosed: Bool { state.withLock(\.isClosed) }
    var pings: Int { state.withLock(\.pings) }
    var isWaiting: Bool { state.withLock { $0.waiter != nil } }

    func failPings() { state.withLock { $0.pingsFail = true } }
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

    /// The `after` query value of each connect.
    var afters: [Int] {
        urls.map { url in
            Int(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }?.value ?? "") ?? -1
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
        return #"{"seq":\#(seq),"author":{"id":"u1","handle":"maya"},"body":"\#(body)","createdAt":1700000000000\#(reply),"deleted":\#(deleted),"hidden":\#(hidden)}"#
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
