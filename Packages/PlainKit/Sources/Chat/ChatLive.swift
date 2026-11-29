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
    /// Closes the connection. Any `receive()` waiting throws. Safe to call more than once.
    func close()
}

/// Opens WebSockets.
public protocol ChatSocketConnecting: Sendable {
    /// Returns once the connection is open; throws a `ChatError` (or `CancellationError`) when it
    /// can't open, with the handshake's HTTP status mapped as for any request.
    func connect(to url: URL) async throws -> any ChatSocket
}

/// Waits. The live connection's pings and reconnects wait through this, so tests run them
/// without real time passing.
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

/// An open thread's live connection (`GET /v1/t/{id}/live?after=<seq>`, contract "Read").
///
/// `events(thread:after:)` returns an `AsyncThrowingStream` of `ChatLiveEvent`: first the
/// messages after `after` (the server's catch-up, at most 100; past that one `.resync`, and the
/// screen loads the thread again), then live frames. A stream that throws, rather
/// than one that just ends, because the screen must tell "the thread is gone" (`notFound`,
/// `removed`, `ineligible`: it shows a note) from "you stopped watching" (nothing to show).
/// Dropped connections are not errors; they reconnect by themselves:
///
/// - with the newest `seq` seen, so nothing is missed or repeated (a repeated message is dropped);
/// - after `FixedChoices.chatReconnectBackoff` (1, 2, 5, 15, then every 30 s), or the server's
///   `Retry-After` when it is longer. The steps start over once a connection has answered a
///   ping, so a connection that opens and drops at once keeps backing off;
/// - forever, until the consumer stops.
///
/// The stream ends cleanly after a `.state(.removed)` event, and throws only a `ChatError` that
/// trying again can't fix (`ChatError.isTransient` false). It pings every
/// `FixedChoices.chatPingInterval`; a ping that fails counts as a drop.
///
/// Stopping: when the consumer stops iterating (its task is cancelled, or it drops the stream),
/// the stream's task is cancelled, which closes the socket and ends any wait. The task holds the
/// values it needs, never the `ChatLive`, so nothing keeps anything alive after that.
public struct ChatLive: Sendable {
    private let connector: any ChatSocketConnecting
    private let baseURL: URL
    private let sleeper: any ChatSleeping
    private let pingInterval: Duration
    private let backoff: [Duration]

    public init(
        connector: any ChatSocketConnecting,
        baseURL: URL = FixedChoices.chatBaseURL,
        sleeper: any ChatSleeping = ChatTaskSleeper(),
        pingInterval: Duration = FixedChoices.chatPingInterval,
        backoff: [Duration] = FixedChoices.chatReconnectBackoff
    ) {
        self.connector = connector
        self.baseURL = baseURL
        self.sleeper = sleeper
        self.pingInterval = pingInterval
        self.backoff = backoff.isEmpty ? [.seconds(30)] : backoff
    }

    /// The wait before reconnect try `failures + 1`: the backoff's step, held at the last one.
    func delay(afterFailures failures: Int) -> Duration {
        backoff[min(max(0, failures), backoff.count - 1)]
    }

    /// Live events for thread `id` from just after `after` (the newest `seq` the screen has; 0
    /// for none). Private tabs get a stream that throws `ChatError.ineligible` at once.
    public func events(thread id: String, after: Int, isPrivate: Bool = false) -> AsyncThrowingStream<ChatLiveEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: ChatLiveEvent.self)
        guard ChatClient.allowsChat(isPrivate: isPrivate) else {
            continuation.finish(throwing: ChatError.ineligible)
            return stream
        }
        guard ChatWire.isThreadID(id) else {
            continuation.finish(throwing: ChatError.notFound)
            return stream
        }
        let live = self
        let task = Task {
            await live.run(thread: id, after: max(0, after), continuation: continuation)
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    private enum End {
        /// The connection dropped; `answeredPing` when it stayed up long enough to answer one.
        case dropped(answeredPing: Bool)
        /// The thread was removed: no reconnect.
        case removed
        case cancelled
    }

    private func run(thread id: String, after: Int, continuation: AsyncThrowingStream<ChatLiveEvent, any Error>.Continuation) async {
        let signposter = Signposts.signposter
        var lastSeq = after
        var failures = 0
        while !Task.isCancelled {
            guard let url = ChatEndpoint.live(id, after: lastSeq, base: baseURL) else {
                signposter.emitEvent(Signposts.chatLive, "closed badRequest")
                continuation.finish(throwing: ChatError.badRequest)
                return
            }
            var serverWait: Duration?
            do {
                let socket = try await connector.connect(to: url)
                signposter.emitEvent(Signposts.chatLive, "connected")
                let (end, newest) = await connection(socket, lastSeq: lastSeq, continuation: continuation)
                lastSeq = newest
                switch end {
                case .cancelled:
                    signposter.emitEvent(Signposts.chatLive, "closed stopped")
                    continuation.finish()
                    return
                case .removed:
                    signposter.emitEvent(Signposts.chatLive, "closed removed")
                    continuation.finish()
                    return
                case .dropped(let answeredPing):
                    if answeredPing { failures = 0 }
                }
            } catch {
                guard !Task.isCancelled, let chatError = ChatError(transport: error) else { break }
                if !chatError.isTransient {
                    signposter.emitEvent(Signposts.chatLive, "closed \(String(describing: chatError), privacy: .public)")
                    continuation.finish(throwing: chatError)
                    return
                }
                if case .rateLimited(let wait) = chatError { serverWait = wait }
            }
            guard !Task.isCancelled else { break }
            let wait = max(delay(afterFailures: failures), serverWait ?? .zero)
            failures += 1
            signposter.emitEvent(Signposts.chatLive, "reconnect \(failures) after \(wait.chatSeconds)s")
            do { try await sleeper.sleep(for: wait) } catch { break }
        }
        signposter.emitEvent(Signposts.chatLive, "closed stopped")
        continuation.finish()
    }

    /// Reads one open connection until it drops, the thread is removed, or the task is cancelled,
    /// pinging beside it. Returns how it ended and the newest `seq` seen. Closes the socket.
    private func connection(
        _ socket: any ChatSocket, lastSeq: Int, continuation: AsyncThrowingStream<ChatLiveEvent, any Error>.Continuation
    ) async -> (End, Int) {
        let answeredPing = Mutex(false)
        let sleeper = sleeper
        let pingInterval = pingInterval
        return await withTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    while true {
                        try await sleeper.sleep(for: pingInterval)
                        try await socket.sendPing()
                        answeredPing.withLock { $0 = true }
                    }
                } catch {
                    // A ping that failed means a dead connection: closing it ends the read below.
                    if !Task.isCancelled { socket.close() }
                }
            }
            var newest = lastSeq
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
                let event: ChatLiveEvent? = switch frame {
                case .text(let text): ChatWire.liveEvent(from: text)
                case .data(let data): ChatWire.liveEvent(from: data)
                }
                guard let event else { continue }
                if case .message(let message) = event {
                    guard message.seq > newest else { continue }
                    newest = message.seq
                }
                if case .terminated = continuation.yield(event) {
                    end = .cancelled
                    break reading
                }
                if case .state(.removed) = event {
                    end = .removed
                    break reading
                }
            }
            group.cancelAll()
            socket.close()
            return (end, newest)
        }
    }
}

// MARK: URLSession

/// WebSockets over a URLSession: the chat session (`ChatClient.makeSession()`), so a live
/// connection carries no cookies or credentials either.
public struct URLSessionChatSockets: ChatSocketConnecting {
    private let session: URLSession
    private let timeout: Duration

    public init(session: URLSession, timeout: Duration = FixedChoices.chatRequestTimeout) {
        self.session = session
        self.timeout = timeout
    }

    public func connect(to url: URL) async throws -> any ChatSocket {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout.chatSeconds
        request.httpShouldHandleCookies = false
        let task = session.webSocketTask(with: request)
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

private final class URLSessionChatSocket: ChatSocket {
    let task: URLSessionWebSocketTask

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
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            task.sendPing { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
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
