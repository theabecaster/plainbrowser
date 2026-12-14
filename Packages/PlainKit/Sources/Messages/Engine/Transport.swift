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
    private let sessionRouter: SessionRouter
    private let streamSession: URLSession
    private let streamRouter: SessionRouter
    /// Attachments: one request may run for many minutes on a slow link (a 100 MB video).
    private let transferSession: URLSession
    private let transferRouter: SessionRouter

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
        let sessionRouter = SessionRouter()
        self.sessionRouter = sessionRouter
        session = URLSession(configuration: configuration(resourceTimeout: FixedChoices.messagesRequestTimeout * 3), delegate: sessionRouter, delegateQueue: nil)
        let streaming = configuration(resourceTimeout: FixedChoices.messagesStreamMaxAge)
        // The stream's own silence limit: no byte for this long ends it.
        streaming.timeoutIntervalForRequest = FixedChoices.messagesStreamSilence
        let streamRouter = SessionRouter()
        self.streamRouter = streamRouter
        streamSession = URLSession(configuration: streaming, delegate: streamRouter, delegateQueue: nil)
        let transferRouter = SessionRouter()
        self.transferRouter = transferRouter
        transferSession = URLSession(configuration: configuration(resourceTimeout: FixedChoices.messagesTransferTimeout), delegate: transferRouter, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
        streamSession.invalidateAndCancel()
        transferSession.invalidateAndCancel()
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let handler = BoundedDataHandler(limit: limit)
        let session = self.session
        let router = self.sessionRouter
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                handler.start(task: session.dataTask(with: request), router: router, continuation: continuation)
            }
        } onCancel: { handler.cancel() }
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
        // Streamed through a bounded writer on the shared transfer session: a byte past `limit`
        // is never written (an answer whose length header says more is refused before its body).
        let writer = try BoundedWriter(destination: destination, limit: limit, progress: progress)
        let session = self.transferSession
        let router = self.transferRouter
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPURLResponse, any Error>) in
                writer.start(session.dataTask(with: request), router: router, continuation)
            }
        } onCancel: { writer.cancel() }
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        let handler = SSEStreamHandler()
        let session = self.streamSession
        let router = self.streamRouter
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                handler.start(task: session.dataTask(with: request), router: router, continuation: continuation)
            }
        } onCancel: { handler.cancel() }
    }
}

/// Task-keyed `URLSessionDataDelegate` router shared across a session's concurrent tasks.
private protocol TaskHandler: AnyObject, Sendable {
    func didReceive(response: URLResponse) -> URLSession.ResponseDisposition
    func didReceive(data: Data, task: URLSessionDataTask)
    func didComplete(task: URLSessionTask, error: (any Error)?)
}

private final class SessionRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [Int: any TaskHandler] = [:]

    func register(_ handler: any TaskHandler, for task: URLSessionTask) {
        lock.withLock { handlers[task.taskIdentifier] = handler }
    }

    private func handler(for task: URLSessionTask) -> (any TaskHandler)? {
        lock.withLock { handlers[task.taskIdentifier] }
    }

    private func remove(for task: URLSessionTask) -> (any TaskHandler)? {
        lock.withLock { handlers.removeValue(forKey: task.taskIdentifier) }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        completionHandler(handler(for: dataTask)?.didReceive(response: response) ?? .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        handler(for: dataTask)?.didReceive(data: data, task: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        remove(for: task)?.didComplete(task: task, error: error)
    }
}

/// Chunked in-memory reader with an exact byte cap and cancellation.
private final class BoundedDataHandler: TaskHandler, @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()
    private var http: HTTPURLResponse?
    private var failure: (any Error)?
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>?

    init(limit: Int) { self.limit = limit }

    func start(
        task: URLSessionDataTask, router: SessionRouter,
        continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>
    ) {
        let go = lock.withLock { () -> Bool in
            if cancelled { return false }
            self.task = task
            self.continuation = continuation
            return true
        }
        guard go else {
            continuation.resume(throwing: CancellationError())
            return
        }
        router.register(self, for: task)
        task.resume()
    }

    func cancel() {
        let task = lock.withLock { () -> URLSessionDataTask? in
            cancelled = true
            return self.task
        }
        task?.cancel()
    }

    func didReceive(response: URLResponse) -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse else {
            lock.withLock { failure = URLError(.badServerResponse) }
            return .cancel
        }
        guard http.expectedContentLength <= Int64(limit) else {
            lock.withLock { failure = URLError(.dataLengthExceedsMaximum) }
            return .cancel
        }
        lock.withLock {
            self.http = http
            let hint = http.expectedContentLength > 0 ? Int(http.expectedContentLength) : min(limit, 1 << 16)
            data.reserveCapacity(min(limit, hint))
        }
        return .allow
    }

    func didReceive(data chunk: Data, task: URLSessionDataTask) {
        let over = lock.withLock { () -> Bool in
            guard failure == nil else { return true }
            if data.count + chunk.count > limit {
                failure = URLError(.dataLengthExceedsMaximum)
                return true
            }
            data.append(chunk)
            return false
        }
        if over { task.cancel() }
    }

    func didComplete(task: URLSessionTask, error: (any Error)?) {
        let (continuation, failure, data, http) = lock.withLock { () -> (CheckedContinuation<(Data, HTTPURLResponse), any Error>?, (any Error)?, Data, HTTPURLResponse?) in
            defer { self.continuation = nil }
            return (self.continuation, self.failure, self.data, self.http)
        }
        guard let continuation else { return }
        if let err = failure ?? error {
            continuation.resume(throwing: err)
            return
        }
        guard let http = http ?? (task.response as? HTTPURLResponse) else {
            continuation.resume(throwing: URLError(.badServerResponse))
            return
        }
        continuation.resume(returning: (data, http))
    }
}

/// Chunked SSE line framer over `URLSessionDataDelegate`: splits incoming `Data` chunks on `0x0A`
/// without per-byte async iteration, yielding one chunk per line so events stay prompt.
private final class SSEStreamHandler: TaskHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var responseContinuation: CheckedContinuation<(HTTPURLResponse, AsyncThrowingStream<Data, any Error>), any Error>?
    private var stream: AsyncThrowingStream<Data, any Error>?
    private var streamContinuation: AsyncThrowingStream<Data, any Error>.Continuation?
    private var buffer = Data()

    func start(
        task: URLSessionDataTask, router: SessionRouter,
        continuation: CheckedContinuation<(HTTPURLResponse, AsyncThrowingStream<Data, any Error>), any Error>
    ) {
        var streamCont: AsyncThrowingStream<Data, any Error>.Continuation?
        let stream = AsyncThrowingStream<Data, any Error> { c in
            streamCont = c
            c.onTermination = { _ in task.cancel() }
        }
        let go = lock.withLock { () -> Bool in
            if cancelled { return false }
            self.task = task
            self.responseContinuation = continuation
            self.stream = stream
            self.streamContinuation = streamCont
            return true
        }
        guard go else {
            streamCont?.finish()
            continuation.resume(throwing: CancellationError())
            return
        }
        router.register(self, for: task)
        task.resume()
    }

    func cancel() {
        let task = lock.withLock { () -> URLSessionDataTask? in
            cancelled = true
            return self.task
        }
        task?.cancel()
    }

    func didReceive(response: URLResponse) -> URLSession.ResponseDisposition {
        let (cont, stream) = lock.withLock { () -> (CheckedContinuation<(HTTPURLResponse, AsyncThrowingStream<Data, any Error>), any Error>?, AsyncThrowingStream<Data, any Error>?) in
            defer {
                self.responseContinuation = nil
                self.stream = nil
            }
            return (self.responseContinuation, self.stream)
        }
        guard let http = response as? HTTPURLResponse, let stream else {
            cont?.resume(throwing: URLError(.badServerResponse))
            lock.withLock {
                let sc = streamContinuation
                streamContinuation = nil
                return sc
            }?.finish()
            return .cancel
        }
        cont?.resume(returning: (http, stream))
        return .allow
    }

    func didReceive(data chunk: Data, task: URLSessionDataTask) {
        guard !chunk.isEmpty else { return }
        let (lines, streamCont) = lock.withLock { () -> ([Data], AsyncThrowingStream<Data, any Error>.Continuation?) in
            guard let sc = streamContinuation else { return ([], nil) }
            var out = [Data]()
            var start = chunk.startIndex
            while start < chunk.endIndex {
                if let nl = chunk[start...].firstIndex(of: 0x0A) {
                    let end = chunk.index(after: nl)
                    if buffer.isEmpty {
                        out.append(Data(chunk[start..<end]))
                    } else {
                        buffer.append(chunk[start..<end])
                        out.append(buffer)
                        buffer = Data()
                    }
                    start = end
                } else {
                    buffer.append(chunk[start...])
                    break
                }
            }
            return (out, sc)
        }
        if let streamCont {
            for line in lines { streamCont.yield(line) }
        }
    }

    func didComplete(task: URLSessionTask, error: (any Error)?) {
        let (respCont, streamCont, trailing) = lock.withLock {
            () -> (
                CheckedContinuation<(HTTPURLResponse, AsyncThrowingStream<Data, any Error>), any Error>?,
                AsyncThrowingStream<Data, any Error>.Continuation?,
                Data
            ) in
            defer {
                responseContinuation = nil
                stream = nil
                streamContinuation = nil
                buffer = Data()
            }
            return (responseContinuation, streamContinuation, buffer)
        }
        if let respCont {
            respCont.resume(throwing: error ?? URLError(.badServerResponse))
            streamCont?.finish()
            return
        }
        if let error {
            streamCont?.finish(throwing: error)
        } else {
            if !trailing.isEmpty { streamCont?.yield(trailing) }
            streamCont?.finish()
        }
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

/// A download's handler: writes each chunk to the file only while the total stays within the
/// limit, throttles progress updates (~8 Hz / >= 1% delta, always initial & completion), and stops
/// the task at the first chunk (or length header) that would pass the limit.
private final class BoundedWriter: TaskHandler, @unchecked Sendable {
    private static let minProgressInterval: Duration = .milliseconds(125)
    private static let maxProgressSilence: Duration = .milliseconds(250)
    private static let minProgressDelta: Double = 0.01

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
    private var lastProgressAt: ContinuousClock.Instant?
    private var lastProgressValue: Double = -1

    init(destination: URL, limit: Int, progress: @escaping @Sendable (Double) -> Void) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        handle = try FileHandle(forWritingTo: destination)
        self.destination = destination
        self.limit = limit
        self.progress = progress
    }

    func start(_ task: URLSessionDataTask, router: SessionRouter, _ continuation: CheckedContinuation<HTTPURLResponse, any Error>) {
        let go = lock.withLock { () -> Bool in
            if cancelled { return false }
            self.task = task
            self.continuation = continuation
            return true
        }
        guard go else {
            try? handle.close()
            try? FileManager.default.removeItem(at: destination)
            continuation.resume(throwing: CancellationError())
            return
        }
        router.register(self, for: task)
        task.resume()
    }

    func cancel() {
        let task = lock.withLock { () -> URLSessionTask? in
            cancelled = true
            return self.task
        }
        task?.cancel()
    }

    func didReceive(response: URLResponse) -> URLSession.ResponseDisposition {
        let http = response as? HTTPURLResponse
        // Only a 200's body is the object; any other answer's body is not kept.
        guard http?.statusCode == 200 else { return .allow }
        if response.expectedContentLength > Int64(limit) {
            lock.withLock { failure = URLError(.dataLengthExceedsMaximum) }
            return .cancel
        }
        return .allow
    }

    func didReceive(data: Data, task: URLSessionDataTask) {
        guard (task.response as? HTTPURLResponse)?.statusCode == 200 else { return }
        let now = ContinuousClock.now
        let (over, emitFraction) = lock.withLock { () -> (Bool, Double?) in
            guard failure == nil else { return (true, nil) }
            if written + data.count > limit {
                failure = URLError(.dataLengthExceedsMaximum)
                return (true, nil)
            }
            do {
                try handle.write(contentsOf: data)
                written += data.count
            } catch {
                failure = error
                return (true, nil)
            }
            let fraction = min(1, Double(written) / Double(max(1, limit)))
            let shouldEmit: Bool
            if let last = lastProgressAt {
                let elapsed = now - last
                shouldEmit = (fraction >= 1 && lastProgressValue < 1)
                    || (elapsed >= Self.minProgressInterval && fraction - lastProgressValue >= Self.minProgressDelta)
                    || elapsed >= Self.maxProgressSilence
            } else {
                shouldEmit = true
            }
            if shouldEmit {
                lastProgressAt = now
                lastProgressValue = fraction
                return (false, fraction)
            }
            return (false, nil)
        }
        if over {
            task.cancel()
            return
        }
        if let emitFraction { progress(emitFraction) }
    }

    func didComplete(task: URLSessionTask, error: (any Error)?) {
        let (continuation, failure, finalEmit) = lock.withLock { () -> (CheckedContinuation<HTTPURLResponse, any Error>?, (any Error)?, Double?) in
            defer { self.continuation = nil }
            let emit: Double?
            if self.failure == nil, error == nil, (task.response as? HTTPURLResponse)?.statusCode == 200 {
                let finalFraction = min(1, Double(written) / Double(max(1, limit)))
                emit = lastProgressValue < finalFraction ? finalFraction : nil
                if let emit { lastProgressValue = emit }
            } else {
                emit = nil
            }
            return (self.continuation, self.failure, emit)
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
        if http.statusCode != 200 {
            try? FileManager.default.removeItem(at: destination)
        } else if let finalEmit {
            progress(finalEmit)
        }
        continuation?.resume(returning: http)
    }
}
