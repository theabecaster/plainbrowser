import BrowserCore
import Foundation
import PerfSignposts
import Synchronization

/// One frame from a live connection.
public enum ChatSocketFrame: Sendable, Equatable {
    case text(String)
    case data(Data)
}

/// An open WebSocket. `URLSessionWebSocketTask` in the app; tests use a fake.
///
/// The requirement every implementation keeps, on which the client's teardown rests: closing the
/// transport releases every pending operation, and cancelling the task of a pending operation
/// ends it. `close()` makes any waiting `receive()` and `sendPing()` throw at once; a cancelled
/// `receive()` or `sendPing()` throws at once. Nothing an implementation starts outlives its
/// `close()`.
public protocol ChatSocket: Sendable {
    /// The next frame. Throws once the connection is closed or dropped, or the task is cancelled.
    func receive() async throws -> ChatSocketFrame
    /// A protocol ping; returns when the pong arrives. Throws when the socket closes or the task
    /// is cancelled first.
    func sendPing() async throws
    /// Closes the connection and releases every pending operation. Safe to call more than once.
    func close()
}

/// Opens WebSockets.
public protocol ChatSocketConnecting: Sendable {
    /// Returns once the connection is open; throws a `ChatError` when it can't open, with the
    /// handshake's HTTP status mapped as for any request, and `CancellationError` at once when the
    /// task is cancelled (leaving nothing open behind).
    func connect(to url: URL) async throws -> any ChatSocket
}

/// Waits. The live connection's pings, ping deadlines and reconnects wait through this, so tests
/// run them without real time passing.
public protocol ChatSleeping: Sendable {
    /// Throws `CancellationError` when the task is cancelled while waiting.
    func sleep(for duration: Duration) async throws
}

/// Real time.
public struct ChatTaskSleeper: ChatSleeping {
    public init() {}

    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

/// An open thread's live connection (`GET /v1/t/{id}/live`, contract "Read"). See `ChatService`
/// for the consumption contract and `withSubscription` for its lifetime.
///
/// - Each time the socket opens, `.connected`: the screen loads the newest page and merges.
/// - A drop sends `.reconnecting` once and tries again after `FixedChoices.chatReconnectBackoff`
///   (1, 2, 5, 15, then every 30 s). The steps start over once a connection has answered a ping,
///   so one that opens and drops at once keeps backing off.
/// - A server `resync`, a known frame that can't be read, a `seq` gap after the screen caught up
///   (`LiveCursor`), and a screen too far behind reading (`LiveBuffer`) each send `.resync`.
/// - Pings every `FixedChoices.chatPingInterval`; a ping not answered within
///   `FixedChoices.chatPingTimeout` counts as a drop.
/// - Ends after `.state(.removed)`. Throws a `ChatError` that trying again can't fix, and
///   `.rateLimited` when the server is full (the contract: show the thread without live updates;
///   no automatic retry, `retryAfter` says when one may work).
public struct ChatLive: Sendable {
    private let connector: any ChatSocketConnecting
    private let baseURL: URL
    private let sleeper: any ChatSleeping
    private let pingInterval: Duration
    private let pingTimeout: Duration
    private let backoff: [Duration]
    private let bufferSize: Int

    public init(
        connector: any ChatSocketConnecting,
        baseURL: URL = FixedChoices.chatBaseURL,
        sleeper: any ChatSleeping = ChatTaskSleeper(),
        pingInterval: Duration = FixedChoices.chatPingInterval,
        pingTimeout: Duration = FixedChoices.chatPingTimeout,
        backoff: [Duration] = FixedChoices.chatReconnectBackoff,
        bufferSize: Int = FixedChoices.chatLiveBufferSize
    ) {
        self.connector = connector
        self.baseURL = baseURL
        self.sleeper = sleeper
        self.pingInterval = pingInterval
        self.pingTimeout = pingTimeout
        self.backoff = backoff.isEmpty ? [.seconds(30)] : backoff
        self.bufferSize = bufferSize
    }

    /// The wait before reconnect try `failures + 1`: the backoff's step, held at the last one.
    func delay(afterFailures failures: Int) -> Duration {
        backoff[min(max(0, failures), backoff.count - 1)]
    }

    /// Runs `body` with live events for thread `id`; the connection lives exactly as long as the
    /// call (`withLiveSubscription`). Private tabs get a subscription that has already failed with
    /// `ChatError.ineligible`, and a malformed id one failed with `.notFound`; neither connects.
    public func withSubscription<R>(
        thread id: String, isPrivate: Bool = false, isolation: isolated (any Actor)? = #isolation,
        _ body: (ChatSubscription) async throws -> R
    ) async throws -> R {
        guard ChatClient.allowsChat(isPrivate: isPrivate) else {
            return try await withFailedSubscription(.ineligible, isolation: isolation, body)
        }
        guard ChatWire.isThreadID(id), let url = ChatEndpoint.live(id, base: baseURL) else {
            return try await withFailedSubscription(.notFound, isolation: isolation, body)
        }
        let feed = LiveFeed(buffer: LiveBuffer(capacity: bufferSize), cursor: LiveCursor(noteCapacity: bufferSize))
        let live = self
        return try await withLiveSubscription(feed: feed, producer: { await live.run(url: url, feed: feed) }, isolation: isolation, body)
    }

    private enum End {
        /// The connection dropped; `answeredPing` when it stayed up long enough to answer one.
        case dropped(answeredPing: Bool)
        /// The thread was removed: no reconnect.
        case removed
        case cancelled
    }

    private func run(url: URL, feed: LiveFeed) async {
        let signposter = Signposts.signposter
        var failures = 0
        var toldReconnecting = false
        while !Task.isCancelled {
            do {
                let socket = try await connector.connect(to: url)
                signposter.emitEvent(Signposts.chatLive, "connected")
                feed.cursor.reloadDue()
                feed.deliver(.connected)
                toldReconnecting = false
                switch await connection(socket, feed: feed) {
                case .cancelled:
                    signposter.emitEvent(Signposts.chatLive, "closed stopped")
                    feed.buffer.finish()
                    return
                case .removed:
                    signposter.emitEvent(Signposts.chatLive, "closed removed")
                    feed.buffer.finish()
                    return
                case .dropped(let answeredPing):
                    if answeredPing { failures = 0 }
                }
            } catch {
                guard !Task.isCancelled, let chatError = ChatError(transport: error) else { break }
                var final = !chatError.isTransient
                if case .rateLimited = chatError { final = true }
                if final {
                    signposter.emitEvent(Signposts.chatLive, "closed \(String(describing: chatError), privacy: .public)")
                    feed.buffer.finish(throwing: chatError)
                    return
                }
            }
            guard !Task.isCancelled else { break }
            if !toldReconnecting {
                feed.deliver(.reconnecting)
                toldReconnecting = true
            }
            let wait = delay(afterFailures: failures)
            failures += 1
            signposter.emitEvent(Signposts.chatLive, "reconnect \(failures) after \(wait.chatSeconds)s")
            do { try await sleeper.sleep(for: wait) } catch { break }
        }
        signposter.emitEvent(Signposts.chatLive, "closed stopped")
        feed.buffer.finish()
    }

    /// Reads one open connection until it drops, the thread is removed, or the task is cancelled,
    /// pinging beside it. Closes the socket; returns only once the pings have stopped too.
    private func connection(_ socket: any ChatSocket, feed: LiveFeed) async -> End {
        let answeredPing = Mutex(false)
        let sleeper = sleeper
        let pingInterval = pingInterval
        let pingTimeout = pingTimeout
        return await withTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    while true {
                        try await sleeper.sleep(for: pingInterval)
                        try await withChatTimeout(pingTimeout, sleeper: sleeper) { try await socket.sendPing() }
                        answeredPing.withLock { $0 = true }
                    }
                } catch {
                    // A ping that failed or timed out means a dead connection: closing it ends the
                    // read below.
                    if !Task.isCancelled { socket.close() }
                }
            }
            var end = End.cancelled
            reading: while true {
                let frame: ChatSocketFrame
                do {
                    frame = try await withTaskCancellationHandler {
                        try await socket.receive()
                    } onCancel: {
                        socket.close()
                    }
                } catch {
                    end = Task.isCancelled ? .cancelled : .dropped(answeredPing: answeredPing.withLock(\.self))
                    break reading
                }
                let decoded = switch frame {
                case .text(let text): ChatWire.frame(from: text)
                case .data(let data): ChatWire.frame(from: data)
                }
                switch decoded {
                case .unknown:
                    continue reading
                case .malformed, .event(.resync):
                    feed.cursor.reloadDue()
                    feed.deliver(.resync)
                case .event(.message(let message)):
                    if feed.cursor.accept(message.seq) == .gap { feed.deliver(.resync) }
                    feed.deliver(.message(message))
                case .event(let event):
                    feed.deliver(event)
                    if event == .state(.removed) {
                        end = .removed
                        break reading
                    }
                }
            }
            group.cancelAll()
            socket.close()
            return end
        }
    }
}

/// A subscription's buffer and cursor, kept in step: an event the buffer had to drop stops the
/// cursor, and a hole found at catch-up asks for a reload.
final class LiveFeed: Sendable {
    let buffer: LiveBuffer
    let cursor: LiveCursor

    init(buffer: LiveBuffer, cursor: LiveCursor) {
        self.buffer = buffer
        self.cursor = cursor
    }

    func deliver(_ event: ChatLiveEvent) {
        if buffer.push(event) == .dropped { cursor.reloadDue() }
    }

    func caughtUp(through seq: Int) {
        let followsOn = cursor.caughtUp(through: seq)
        if !followsOn { deliver(.resync) }
    }
}

// MARK: URLSession

/// WebSockets over a URLSession: the chat session (`ChatClient.makeSession()`), so a live
/// connection carries no cookies or credentials either. Frames past
/// `FixedChoices.chatMaxFrameBytes` are refused by the socket, which drops the connection.
public struct URLSessionChatSockets: ChatSocketConnecting {
    private let session: URLSession
    private let timeout: Duration
    private let maxFrameBytes: Int
    private let sleeper: any ChatSleeping

    /// `sleeper` is the handshake's deadline clock.
    public init(
        session: URLSession, timeout: Duration = FixedChoices.chatRequestTimeout,
        maxFrameBytes: Int = FixedChoices.chatMaxFrameBytes, sleeper: any ChatSleeping = ChatTaskSleeper()
    ) {
        self.session = session
        self.timeout = timeout
        self.maxFrameBytes = maxFrameBytes
        self.sleeper = sleeper
    }

    /// The socket task for `url`, set up but not started.
    func makeTask(for url: URL) -> URLSessionWebSocketTask {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout.chatSeconds
        request.httpShouldHandleCookies = false
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = maxFrameBytes
        return task
    }

    public func connect(to url: URL) async throws -> any ChatSocket {
        let task = makeTask(for: url)
        let opening = ChatSocketOpening()
        task.delegate = opening
        task.resume()
        do {
            // The wait ends at the handshake, at the deadline, or at once when cancelled; the task
            // is cancelled on any failure, so nothing is left open.
            try await withChatTimeout(timeout, sleeper: sleeper) { try await opening.wait() }
        } catch {
            task.cancel()
            throw error
        }
        return URLSessionChatSocket(task: task)
    }
}

final class URLSessionChatSocket: ChatSocket {
    private let task: URLSessionWebSocketTask
    private let pings = PendingPings()

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    /// Cancelling the receive closes the socket, which is what ends a pending `receive()` on a
    /// `URLSessionWebSocketTask`.
    func receive() async throws -> ChatSocketFrame {
        let message = try await withTaskCancellationHandler {
            try await task.receive()
        } onCancel: {
            close()
        }
        switch message {
        case .string(let text): return .text(text)
        case .data(let data): return .data(data)
        @unknown default: return .data(Data())
        }
    }

    func sendPing() async throws {
        let task = task
        try await pings.wait { done in
            task.sendPing { error in done(error) }
        }
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        pings.failAll()
    }
}

/// Pings waiting for their pong. Each resumes exactly once: at the pong, when its task is
/// cancelled (before or after it was sent), or when the socket closes (`failAll`), whichever comes
/// first; a late pong is ignored. Each ping has its own state from the moment it starts, so a
/// cancellation that arrives before the ping is registered is never lost.
final class PendingPings: Sendable {
    private enum Phase {
        /// Started, its continuation not installed yet.
        case starting
        /// Cancelled before its continuation was installed.
        case cancelledEarly
        case waiting(CheckedContinuation<Void, any Error>)
    }

    private struct State {
        var pings: [Int: Phase] = [:]
        var next = 0
        var closed = false
    }

    private let state = Mutex(State())

    /// Starts a ping with `send`, which calls its argument once with the pong's error (nil when it
    /// came), and waits for it.
    func wait(_ send: (@escaping @Sendable ((any Error)?) -> Void) -> Void) async throws {
        let id = state.withLock { state in
            state.next += 1
            state.pings[state.next] = .starting
            return state.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Next { case send, closed, cancelled }
                let next = state.withLock { state -> Next in
                    if state.closed {
                        state.pings[id] = nil
                        return .closed
                    }
                    if case .cancelledEarly = state.pings[id] {
                        state.pings[id] = nil
                        return .cancelled
                    }
                    state.pings[id] = .waiting(continuation)
                    return .send
                }
                switch next {
                case .closed: continuation.resume(throwing: URLError(.networkConnectionLost))
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .send: send { [self] error in resume(id, with: error.map { .failure($0) } ?? .success(())) }
                }
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                switch state.pings[id] {
                case .starting:
                    state.pings[id] = .cancelledEarly
                    return nil
                case .waiting(let continuation):
                    state.pings[id] = nil
                    return continuation
                case .cancelledEarly, nil:
                    return nil
                }
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func failAll() {
        let waiters = state.withLock { state in
            state.closed = true
            let waiters = state.pings.values.compactMap { phase -> CheckedContinuation<Void, any Error>? in
                if case .waiting(let continuation) = phase { return continuation }
                return nil
            }
            state.pings = [:]
            return waiters
        }
        for waiter in waiters { waiter.resume(throwing: URLError(.networkConnectionLost)) }
    }

    /// Pings not yet resolved, for tests.
    var count: Int { state.withLock(\.pings.count) }

    private func resume(_ id: Int, with result: Result<Void, any Error>) {
        let waiter = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard case .waiting(let continuation) = state.pings[id] else { return nil }
            state.pings[id] = nil
            return continuation
        }
        waiter?.resume(with: result)
    }
}

/// Waits for one WebSocket's handshake: open, the error it failed with, or cancellation.
private final class ChatSocketOpening: NSObject, URLSessionWebSocketDelegate, Sendable {
    private struct State {
        var result: Result<Void, any Error>?
        var waiter: CheckedContinuation<Void, any Error>?
    }

    private let state = Mutex(State())

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let ready = state.withLock { state -> Result<Void, any Error>? in
                    if let result = state.result { return result }
                    state.waiter = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            resolve(.failure(CancellationError()))
        }
    }

    private func resolve(_ result: Result<Void, any Error>) {
        let waiter = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard state.result == nil else { return nil }
            state.result = result
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(with: result)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        resolve(.success(()))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let response = task.response as? HTTPURLResponse, response.statusCode != 101 {
            let failure = ChatError(
                status: response.statusCode, body: Data(), retryAfter: response.value(forHTTPHeaderField: "Retry-After")
            )
            resolve(.failure(failure))
            return
        }
        let failure: any Error
        if let error {
            failure = ChatError(transport: error).map { $0 as any Error } ?? CancellationError()
        } else {
            failure = ChatError.unavailable
        }
        resolve(.failure(failure))
    }
}
