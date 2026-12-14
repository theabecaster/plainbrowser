import BrowserCore
import Foundation

/// The network seam (plan §8: "Seams for HTTP, the event stream…, each with a scripted double").
protocol MessagesTransport: Sendable {
    /// One request and its whole answer. Throws only for a transport failure.
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// A streamed answer: the head, then the body in chunks as they arrive.
    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>)
    /// One request whose answer may be at most `limit` bytes. A longer one throws as soon as it
    /// shows (its length header, or the byte past the limit), never read whole first.
    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse)
    /// Sends the file at `file` as the body (an attachment's PUT). `progress` gets the fraction sent.
    func upload(_ request: URLRequest, fromFile file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse
    /// Saves the answer's body to `destination`, refusing one longer than `limit` bytes as soon as
    /// it shows. `progress` gets the fraction received.
    func download(
        _ request: URLRequest, limit: Int, to destination: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse
}

extension MessagesTransport {
    /// Test doubles answer from memory: the whole answer, then the same check.
    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        guard data.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        return (data, response)
    }
}

extension MessagesTransport {
    /// Test doubles: the file as an in-memory body.
    func upload(_ request: URLRequest, fromFile file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse {
        var request = request
        request.httpBody = try Data(contentsOf: file)
        let (_, response) = try await data(for: request)
        progress(1)
        return response
    }

    func download(
        _ request: URLRequest, limit: Int, to destination: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse {
        let (data, response) = try await data(for: request, limit: limit)
        if response.statusCode == 200 { try data.write(to: destination, options: .atomic) }
        progress(1)
        return response
    }
}

/// URLSession, with no cookies, no cache and no credentials store: the token travels only in
/// the header Messages sets (docs/messages-auth.md §7.1).
final class URLSessionTransport: MessagesTransport {
    private let session: URLSession
    private let streamSession: URLSession
    /// Attachments: one request may run for many minutes on a slow link (a 100 MB video).
    private let transferSession: URLSession

    /// `protocolClasses`: tests only, a stub in place of the network.
    init(protocolClasses: [AnyClass]? = nil) {
        func configuration(resourceTimeout: TimeInterval) -> URLSessionConfiguration {
            let c = URLSessionConfiguration.ephemeral
            if let protocolClasses { c.protocolClasses = protocolClasses }
            c.httpCookieStorage = nil
            c.httpShouldSetCookies = false
            c.urlCache = nil
            c.urlCredentialStorage = nil
            c.requestCachePolicy = .reloadIgnoringLocalCacheData
            c.timeoutIntervalForRequest = FixedChoices.messagesRequestTimeout
            c.timeoutIntervalForResource = resourceTimeout
            c.waitsForConnectivity = false
            return c
        }
        session = URLSession(configuration: configuration(resourceTimeout: FixedChoices.messagesRequestTimeout * 3))
        let streaming = configuration(resourceTimeout: FixedChoices.messagesStreamMaxAge)
        // The stream's own silence limit: no byte for this long ends it.
        streaming.timeoutIntervalForRequest = FixedChoices.messagesStreamSilence
        streamSession = URLSession(configuration: streaming)
        transferSession = URLSession(configuration: configuration(resourceTimeout: FixedChoices.messagesTransferTimeout))
    }

    deinit {
        session.invalidateAndCancel()
        streamSession.invalidateAndCancel()
        transferSession.invalidateAndCancel()
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        // Countdowns count in server time (chat-timer-plan §14 G2).
        ServerTime.shared.observe(http)
        return (data, http)
    }

    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        ServerTime.shared.observe(http)
        guard http.expectedContentLength <= Int64(limit) else {
            bytes.task.cancel()
            throw URLError(.dataLengthExceedsMaximum)
        }
        var data = Data()
        data.reserveCapacity(http.expectedContentLength > 0 ? Int(http.expectedContentLength) : min(limit, 1 << 16))
        for try await byte in bytes {
            guard data.count < limit else {
                bytes.task.cancel()
                throw URLError(.dataLengthExceedsMaximum)
            }
            data.append(byte)
        }
        return (data, http)
    }

    func upload(_ request: URLRequest, fromFile file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse {
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPURLResponse, any Error>) in
                let task = transferSession.uploadTask(with: request, fromFile: file) { _, response, error in
                    if let error { return continuation.resume(throwing: error) }
                    guard let http = response as? HTTPURLResponse else { return continuation.resume(throwing: URLError(.badServerResponse)) }
                    continuation.resume(returning: http)
                }
                box.start(task) { task in
                    task.countOfBytesExpectedToSend > 0 ? Double(task.countOfBytesSent) / Double(task.countOfBytesExpectedToSend) : nil
                } progress: { progress($0) }
            }
        } onCancel: { box.cancel() }
    }

    func download(
        _ request: URLRequest, limit: Int, to destination: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse {
        // Streamed through a bounded writer: a byte past `limit` is never written (an answer whose
        // length header says more is refused before its body), review round, media-send.
        let writer = try BoundedWriter(destination: destination, limit: limit, progress: progress)
        let session = URLSession(configuration: transferSession.configuration, delegate: writer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPURLResponse, any Error>) in
                writer.start(session.dataTask(with: request), continuation)
            }
        } onCancel: { writer.cancel() }
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        let (bytes, response) = try await streamSession.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        ServerTime.shared.observe(http)
        let chunks = AsyncThrowingStream<Data, any Error> { continuation in
            let task = Task {
                do {
                    // Lines are the stream's own unit; a chunk per line keeps events prompt.
                    var buffer = Data()
                    for try await byte in bytes {
                        buffer.append(byte)
                        if byte == 0x0A {
                            continuation.yield(buffer)
                            buffer = Data()
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                bytes.task.cancel()
            }
        }
        return (http, chunks)
    }
}

/// An upload's task, its cancel and its progress: the task's byte counts are read on a timer
/// (4 times a second) rather than by key-value observation, so nothing outlives the task.
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false
    private var timer: DispatchSourceTimer?

    func start(_ task: URLSessionTask, fraction: @escaping @Sendable (URLSessionTask) -> Double?, progress: @escaping @Sendable (Double) -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        let go = lock.withLock { () -> Bool in
            self.task = task
            self.timer = timer
            return !cancelled
        }
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if task.state == .completed || task.state == .canceling {
                self.stopTimer()
                return
            }
            if let value = fraction(task) { progress(min(1, max(0, value))) }
        }
        timer.resume()
        if go { task.resume() } else { task.cancel() }
    }

    private func stopTimer() {
        let timer = lock.withLock { () -> DispatchSourceTimer? in
            defer { self.timer = nil }
            return self.timer
        }
        timer?.cancel()
    }

    func cancel() {
        let task = lock.withLock { () -> URLSessionTask? in
            cancelled = true
            return self.task
        }
        task?.cancel()
        stopTimer()
    }

    deinit { timer?.cancel() }
}

/// A download's delegate: writes each chunk to the file only while the total stays within the
/// limit, and stops the task at the first chunk (or length header) that would pass it.
private final class BoundedWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let destination: URL
    private let limit: Int
    private let progress: @Sendable (Double) -> Void
    private var written = 0
    private var failure: (any Error)?
    private var task: URLSessionTask?
    private var cancelled = false
    private var continuation: CheckedContinuation<HTTPURLResponse, any Error>?

    init(destination: URL, limit: Int, progress: @escaping @Sendable (Double) -> Void) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        handle = try FileHandle(forWritingTo: destination)
        self.destination = destination
        self.limit = limit
        self.progress = progress
    }

    func start(_ task: URLSessionDataTask, _ continuation: CheckedContinuation<HTTPURLResponse, any Error>) {
        let go = lock.withLock { () -> Bool in
            self.task = task
            self.continuation = continuation
            return !cancelled
        }
        if go { task.resume() } else { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock { () -> URLSessionTask? in
            cancelled = true
            return self.task
        }
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse
    ) async -> URLSession.ResponseDisposition {
        let http = response as? HTTPURLResponse
        // Only a 200's body is the object; any other answer's body is not kept.
        guard http?.statusCode == 200 else { return .allow }
        if response.expectedContentLength > Int64(limit) {
            lock.withLock { failure = URLError(.dataLengthExceedsMaximum) }
            return .cancel
        }
        return .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard (dataTask.response as? HTTPURLResponse)?.statusCode == 200 else { return }
        let over = lock.withLock { () -> Bool in
            guard failure == nil else { return true }
            if written + data.count > limit {
                failure = URLError(.dataLengthExceedsMaximum)
                return true
            }
            do {
                try handle.write(contentsOf: data)
                written += data.count
            } catch {
                failure = error
                return true
            }
            return false
        }
        if over {
            dataTask.cancel()
            return
        }
        progress(min(1, Double(lock.withLock { written }) / Double(max(1, limit))))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (continuation, failure) = lock.withLock { () -> (CheckedContinuation<HTTPURLResponse, any Error>?, (any Error)?) in
            defer { self.continuation = nil }
            return (self.continuation, self.failure)
        }
        try? handle.synchronize()
        try? handle.close()
        if let problem = failure ?? error {
            try? FileManager.default.removeItem(at: destination)
            continuation?.resume(throwing: problem)
            return
        }
        guard let http = task.response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: destination)
            continuation?.resume(throwing: URLError(.badServerResponse))
            return
        }
        if http.statusCode != 200 { try? FileManager.default.removeItem(at: destination) }
        continuation?.resume(returning: http)
    }
}
