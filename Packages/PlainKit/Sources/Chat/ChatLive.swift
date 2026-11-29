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
public protocol ChatSocket: Sendable {
    /// The next frame. Throws once the connection is closed or dropped.
    func receive() async throws -> ChatSocketFrame
    /// A protocol ping; returns when the pong arrives.
    func sendPing() async throws
    /// Closes the connection. A `receive()` or `sendPing()` still waiting throws at once. Safe to
    /// call more than once.
    func close()
}

/// Opens WebSockets.
public protocol ChatSocketConnecting: Sendable {
    /// Returns once the connection is open; throws a `ChatError` (or `CancellationError`) when it
    /// can't open, with the handshake's HTTP status mapped as for any request.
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
/// for the consumption contract and `ChatSubscription` for its lifetime.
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

    /// Live events for thread `id`. Private tabs get a subscription that has already failed with
    /// `ChatError.ineligible`, and a malformed id one failed with `.notFound`; neither connects.
    public func subscribe(thread id: String, isPrivate: Bool = false) -> ChatSubscription {
        guard ChatClient.allowsChat(isPrivate: isPrivate) else { return .failed(.ineligible) }
        guard ChatWire.isThreadID(id), let url = ChatEndpoint.live(id, base: baseURL) else { return .failed(.notFound) }
        let feed = LiveFeed(buffer: LiveBuffer(capacity: bufferSize), cursor: LiveCursor(noteCapacity: bufferSize))
        let live = self
        let task = Task { await live.run(url: url, feed: feed) }
        feed.buffer.onCancelledReader { task.cancel() }
        return ChatSubscription(events: feed.buffer.stream, caughtUp: { feed.caughtUp(through: $0) }, task: task)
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

    public init(session: URLSession, timeout: Duration = FixedChoices.chatRequestTimeout, maxFrameBytes: Int = FixedChoices.chatMaxFrameBytes) {
        self.session = session
        self.timeout = timeout
        self.maxFrameBytes = maxFrameBytes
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
            try await withChatTimeout(timeout) { try await opening.wait() }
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

    func receive() async throws -> ChatSocketFrame {
        switch try await task.receive() {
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
/// cancelled, or when the socket closes (`failAll`), whichever comes first; a late pong is
/// ignored.
final class PendingPings: Sendable {
    private struct State {
        var waiters: [Int: CheckedContinuation<Void, any Error>] = [:]
        var next = 0
        var closed = false
    }

    private let state = Mutex(State())

    /// Starts a ping with `send`, which calls its argument once with the pong's error (nil when it
    /// came), and waits for it.
    func wait(_ send: (@escaping @Sendable ((any Error)?) -> Void) -> Void) async throws {
        let id = state.withLock { state in
            state.next += 1
            return state.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let closed = state.withLock { state in
                    if state.closed { return true }
                    state.waiters[id] = continuation
                    return false
                }
                if closed {
                    continuation.resume(throwing: URLError(.networkConnectionLost))
                    return
                }
                send { [self] error in resume(id, with: error.map { .failure($0) } ?? .success(())) }
            }
        } onCancel: {
            resume(id, with: .failure(CancellationError()))
        }
    }

    func failAll() {
        let waiters = state.withLock { state in
            state.closed = true
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume(throwing: URLError(.networkConnectionLost)) }
    }

    var count: Int { state.withLock(\.waiters.count) }

    private func resume(_ id: Int, with result: Result<Void, any Error>) {
        let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
        waiter?.resume(with: result)
    }
}

/// Waits for one WebSocket's handshake: open, or the error it failed with.
private final class ChatSocketOpening: NSObject, URLSessionWebSocketDelegate, Sendable {
    private let outcome = ChatOutcome<Void>()

    func wait() async throws {
        try await withCheckedThrowingContinuation { continuation in
            outcome.attach(continuation)
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        outcome.resolve(.success(()))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let response = task.response as? HTTPURLResponse, response.statusCode != 101 {
            let failure = ChatError(
                status: response.statusCode, body: Data(), retryAfter: response.value(forHTTPHeaderField: "Retry-After")
            )
            outcome.resolve(.failure(failure))
            return
        }
        let failure: any Error
        if let error {
            failure = ChatError(transport: error).map { $0 as any Error } ?? CancellationError()
        } else {
            failure = ChatError.unavailable
        }
        outcome.resolve(.failure(failure))
    }
}
