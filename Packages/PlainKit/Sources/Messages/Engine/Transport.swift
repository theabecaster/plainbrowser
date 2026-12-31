import BrowserCore
import Foundation
import MessagesCore

/// The network seam; tests use a scripted double.
protocol MessagesTransport: Sendable {
    /// Throws only for a transport failure.
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// A streamed answer: the head, then the body in chunks as they arrive.
    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>)
    /// A longer answer throws as soon as it shows (its length header, or the byte past the limit),
    /// never read whole first.
    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse)
    /// `progress` gets the fraction sent.
    func upload(_ request: URLRequest, fromFile file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse
    /// Refuses an answer longer than `limit` bytes as soon as it shows. `progress` gets the
    /// fraction received.
    func download(
        _ request: URLRequest, limit: Int, to destination: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse
}

extension MessagesTransport {
    /// For test doubles, which answer from memory.
    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        guard data.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        return (data, response)
    }
}

extension MessagesTransport {
    /// For test doubles.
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

/// No cookies, no cache and no credentials store: the token travels only in the header Messages
/// sets (docs/messages-auth.md §7.1).
final class URLSessionTransport: MessagesTransport {
    let requests: RequestSessions
    private let streamSession: URLSession
    private let streamRouter: SessionRouter
    /// One request may run for many minutes on a slow link (a 100 MB video).
    private let transferSession: URLSession
    private let transferRouter: SessionRouter

    /// All for tests: `protocolClasses`, a stub in place of the network; `eachRequestSession`, called
    /// with the configuration of each new request session; `now`, the clock of their renewal.
    init(
        protocolClasses: [AnyClass]? = nil, eachRequestSession: (@Sendable (URLSessionConfiguration) -> Void)? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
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
        // URLSession copies it for each session.
        let request = configuration(resourceTimeout: FixedChoices.messagesRequestTimeout * 3)
        requests = RequestSessions(now: now) { router in
            eachRequestSession?(request)
            return URLSession(configuration: request, delegate: router, delegateQueue: nil)
        }
        let streaming = configuration(resourceTimeout: FixedChoices.messagesStreamMaxAge)
        // No byte for this long ends the stream.
        streaming.timeoutIntervalForRequest = FixedChoices.messagesStreamSilence
        let streamRouter = SessionRouter()
        self.streamRouter = streamRouter
        streamSession = URLSession(configuration: streaming, delegate: streamRouter, delegateQueue: nil)
        let transferRouter = SessionRouter()
        self.transferRouter = transferRouter
        transferSession = URLSession(configuration: configuration(resourceTimeout: FixedChoices.messagesTransferTimeout), delegate: transferRouter, delegateQueue: nil)
    }

    deinit {
        requests.cancelAll()
        streamSession.invalidateAndCancel()
        transferSession.invalidateAndCancel()
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request, limit: .max)
    }

    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let handler = BoundedDataHandler(limit: limit)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let (task, router) = requests.task(with: request)
                handler.start(task: task, router: router, continuation: continuation)
            }
        } onCancel: { handler.cancel() }
    }

    func upload(_ request: URLRequest, fromFile file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse {
        let box = TaskBox()
        var request = request
        request.timeoutInterval = FixedChoices.messagesUploadTimeout(bytes: try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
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
        // A byte past `limit` is never written, and an answer whose length header says more is
        // refused before its body.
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

/// The session the requests go to. URLSession goes on putting requests on a connection that went
/// dead, and only a new session is sure to open another. So a request that timed out without a byte,
/// while no other request to its host heard anything either, makes the next ones use a new session,
/// whatever their host.
final class RequestSessions: @unchecked Sendable {
    private let lock = NSLock()
    private let now: @Sendable () -> ContinuousClock.Instant
    private let make: (SessionRouter) -> URLSession
    private(set) var session: URLSession!
    private var router: SessionRouter!
    /// When each open request of `session` began, by its task's identifier.
    private var begun: [Int: ContinuousClock.Instant] = [:]
    /// The last byte of any answer in `session`, by host and port: each has its own connections.
    private var heardAt: [String: ContinuousClock.Instant] = [:]
    private var renewedAt: ContinuousClock.Instant?
    /// Until their open requests have ended.
    private var retired: [URLSession] = []

    fileprivate init(now: @escaping @Sendable () -> ContinuousClock.Instant, make: @escaping (SessionRouter) -> URLSession) {
        self.now = now
        self.make = make
        open()
    }

    private func open() {
        router = SessionRouter(requests: self)
        session = make(router)
        begun = [:]
        heardAt = [:]
    }

    private static func origin(of task: URLSessionTask) -> String {
        let url = task.originalRequest?.url
        return "\(url?.host() ?? ""):\(url?.port ?? 443)"
    }

    var retiredCount: Int { lock.withLock { retired.count } }

    /// Made under the lock: a task made in a session that was invalidated is an exception.
    fileprivate func task(with request: URLRequest) -> (URLSessionDataTask, SessionRouter) {
        lock.withLock {
            let task = session.dataTask(with: request)
            begun[task.taskIdentifier] = now()
            return (task, router)
        }
    }

    fileprivate func heard(_ task: URLSessionTask, in session: URLSession) {
        let origin = Self.origin(of: task)
        lock.withLock {
            if session === self.session { heardAt[origin] = now() }
        }
    }

    /// Before the request's caller hears of it, so its next try is already in the new session.
    fileprivate func ended(_ task: URLSessionTask, in session: URLSession, error: (any Error)?) {
        let origin = Self.origin(of: task)
        let small = (task.originalRequest?.httpBody?.count ?? 0) <= FixedChoices.messagesSessionSmallRequestBytes
        let old = lock.withLock { () -> URLSession? in
            guard session === self.session, let start = begun.removeValue(forKey: task.taskIdentifier),
                  (error as? URLError)?.code == .timedOut, task.response == nil, task.countOfBytesReceived == 0
            else { return nil }
            // Another request was answered meanwhile: the connection lives, and is only slow.
            let heard = heardAt[origin]
            if let heard, heard >= start { return nil }
            let now = now()
            // A small request passes on any link that lives, so one that times out where another
            // was answered means a second dead connection: the limit is not for it.
            if let renewedAt, now - renewedAt < FixedChoices.messagesSessionRenewalInterval, !(small && heard != nil) { return nil }
            renewedAt = now
            retired.append(session)
            open()
            return session
        }
        // Its open requests end by themselves, and a late answer still arrives.
        old?.finishTasksAndInvalidate()
    }

    fileprivate func closed(_ session: URLSession) {
        lock.withLock { retired.removeAll { $0 === session } }
    }

    fileprivate func cancelAll() {
        let all: [URLSession] = lock.withLock { retired + [session] }
        for session in all { session.invalidateAndCancel() }
    }
}

private protocol TaskHandler: AnyObject, Sendable {
    func didReceive(response: URLResponse) -> URLSession.ResponseDisposition
    func didReceive(data: Data, task: URLSessionDataTask)
    func didComplete(task: URLSessionTask, error: (any Error)?)
}

private final class SessionRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [Int: any TaskHandler] = [:]
    /// Nil for the stream's and the transfers' session. Weak: a session keeps its delegate.
    private weak let requests: RequestSessions?

    init(requests: RequestSessions? = nil) { self.requests = requests }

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
        requests?.heard(dataTask, in: session)
        completionHandler(handler(for: dataTask)?.didReceive(response: response) ?? .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        requests?.heard(dataTask, in: session)
        handler(for: dataTask)?.didReceive(data: data, task: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        requests?.ended(task, in: session, error: error)
        remove(for: task)?.didComplete(task: task, error: error)
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        requests?.closed(session)
    }

    #if DEBUG
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard requests != nil, let last = metrics.transactionMetrics.last else { return }
        let answer = last.responseStartDate.map { String(format: "answered after %.2f s", $0.timeIntervalSince(metrics.taskInterval.start)) } ?? "no answer"
        MessagesEngine.log.debug("request: reused connection \(last.isReusedConnection), \(answer, privacy: .public)")
    }
    #endif
}

private final class BoundedDataHandler: TaskHandler, @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()
    private var http: HTTPURLResponse?
    private var failure: (any Error)?
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var resumed = false
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>?

    init(limit: Int) { self.limit = limit }

    func start(
        task: URLSessionDataTask, router: SessionRouter,
        continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>
    ) {
        let shouldStart = lock.withLock { () -> Bool in
            if cancelled { return false }
            self.task = task
            self.continuation = continuation
            return true
        }
        guard shouldStart else {
            // Never resumed, it would keep a retired session open.
            task.cancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        router.register(self, for: task)
        task.resume()
        let taskToCancel = lock.withLock { () -> URLSessionDataTask? in
            resumed = true
            return cancelled ? self.task : nil
        }
        taskToCancel?.cancel()
    }

    func cancel() {
        let taskToCancel = lock.withLock { () -> URLSessionDataTask? in
            cancelled = true
            return resumed ? self.task : nil
        }
        taskToCancel?.cancel()
    }

    func didReceive(response: URLResponse) -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse else {
            lock.withLock { failure = URLError(.badServerResponse) }
            return .cancel
        }
        // Countdowns count in server time.
        ServerTime.shared.observe(http)
        guard http.expectedContentLength <= Int64(limit) else {
            lock.withLock { failure = URLError(.dataLengthExceedsMaximum) }
            return .cancel
        }
        lock.withLock {
            self.http = http
            let hint = http.expectedContentLength > 0 ? Int(http.expectedContentLength) : min(limit, 1 << 16)
            data.reserveCapacity(min(limit, hint, 4 << 20))
        }
        return .allow
    }

    func didReceive(data chunk: Data, task: URLSessionDataTask) {
        let over = lock.withLock { () -> Bool in
            guard failure == nil else { return true }
            if chunk.count > limit - data.count {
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
            defer {
                self.continuation = nil
                self.task = nil
            }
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

/// Splits a 200 stream into lines on LF, CRLF or bare CR, each at most
/// `Wire.EventStreamParser.maxBufferedBytes`. A non-200 body passes through bounded and verbatim.
private final class SSEStreamHandler: TaskHandler, @unchecked Sendable {
    private static let maxLineBytes = Wire.EventStreamParser.maxBufferedBytes

    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var resumed = false
    private var isEventStream = false
    private var skipLF = false
    private var failed = false
    private var nonStreamBytes = 0
    private var responseContinuation: CheckedContinuation<(HTTPURLResponse, AsyncThrowingStream<Data, any Error>), any Error>?
    private var stream: AsyncThrowingStream<Data, any Error>?
    private var streamContinuation: AsyncThrowingStream<Data, any Error>.Continuation?
    private var buffer = Data()

    func start(
        task: URLSessionDataTask, router: SessionRouter,
        continuation: CheckedContinuation<(HTTPURLResponse, AsyncThrowingStream<Data, any Error>), any Error>
    ) {
        var streamCont: AsyncThrowingStream<Data, any Error>.Continuation?
        let stream = AsyncThrowingStream<Data, any Error>(
            bufferingPolicy: .bufferingOldest(FixedChoices.messagesStreamMaxBufferedLines)
        ) { c in
            streamCont = c
            c.onTermination = { [weak self] _ in self?.cancel() }
        }
        let shouldStart = lock.withLock { () -> Bool in
            if cancelled { return false }
            self.task = task
            self.responseContinuation = continuation
            self.stream = stream
            self.streamContinuation = streamCont
            return true
        }
        guard shouldStart else {
            streamCont?.finish()
            continuation.resume(throwing: CancellationError())
            return
        }
        router.register(self, for: task)
        task.resume()
        let taskToCancel = lock.withLock { () -> URLSessionDataTask? in
            resumed = true
            return cancelled ? self.task : nil
        }
        taskToCancel?.cancel()
    }

    func cancel() {
        let taskToCancel = lock.withLock { () -> URLSessionDataTask? in
            cancelled = true
            return resumed ? self.task : nil
        }
        taskToCancel?.cancel()
    }

    func didReceive(response: URLResponse) -> URLSession.ResponseDisposition {
        let (isCancelled, cont, stream) = lock.withLock {
            () -> (
                Bool,
                CheckedContinuation<(HTTPURLResponse, AsyncThrowingStream<Data, any Error>), any Error>?,
                AsyncThrowingStream<Data, any Error>?
            ) in
            if cancelled { return (true, nil, nil) }
            isEventStream = (response as? HTTPURLResponse)?.statusCode == 200
            defer {
                self.responseContinuation = nil
                self.stream = nil
            }
            return (false, self.responseContinuation, self.stream)
        }
        guard !isCancelled else { return .cancel }
        guard let http = response as? HTTPURLResponse, let stream else {
            cont?.resume(throwing: URLError(.badServerResponse))
            lock.withLock {
                let sc = streamContinuation
                streamContinuation = nil
                return sc
            }?.finish()
            return .cancel
        }
        // Countdowns count in server time.
        ServerTime.shared.observe(http)
        cont?.resume(returning: (http, stream))
        return .allow
    }

    func didReceive(data chunk: Data, task: URLSessionDataTask) {
        guard !chunk.isEmpty else { return }
        enum Outcome {
            case ignore
            case yield([Data], AsyncThrowingStream<Data, any Error>.Continuation)
            case overflow([Data], AsyncThrowingStream<Data, any Error>.Continuation)
        }
        let outcome = lock.withLock { () -> Outcome in
            guard let sc = streamContinuation, !failed else { return .ignore }
            if !isEventStream {
                if nonStreamBytes + chunk.count > Self.maxLineBytes {
                    failed = true
                    streamContinuation = nil
                    buffer = Data()
                    return .overflow([], sc)
                }
                nonStreamBytes += chunk.count
                return .yield([chunk], sc)
            }
            var out = [Data]()
            var offset = 0
            let count = chunk.count
            let exceeded = chunk.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                if skipLF {
                    skipLF = false
                    if offset < count, base[offset] == 0x0A { offset += 1 }
                }
                while offset < count {
                    var idx = offset
                    while idx < count {
                        let b = base[idx]
                        if b == 0x0A || b == 0x0D { break }
                        idx += 1
                    }
                    let segLen = idx - offset
                    if buffer.count + segLen > Self.maxLineBytes {
                        return true
                    }
                    if idx < count {
                        var line = Data()
                        line.reserveCapacity(buffer.count + segLen + 1)
                        if !buffer.isEmpty {
                            line.append(buffer)
                            buffer = Data()
                        }
                        if segLen > 0 {
                            line.append(base + offset, count: segLen)
                        }
                        line.append(0x0A)
                        out.append(line)
                        if base[idx] == 0x0D {
                            if idx + 1 < count {
                                offset = base[idx + 1] == 0x0A ? idx + 2 : idx + 1
                            } else {
                                skipLF = true
                                offset = count
                            }
                        } else {
                            offset = idx + 1
                        }
                    } else {
                        if segLen > 0 {
                            buffer.append(base + offset, count: segLen)
                        }
                        offset = count
                    }
                }
                return false
            }
            if exceeded {
                failed = true
                streamContinuation = nil
                buffer = Data()
                return .overflow(out, sc)
            }
            return out.isEmpty ? .ignore : .yield(out, sc)
        }
        switch outcome {
        case .ignore:
            break
        case .yield(let lines, let sc):
            for line in lines {
                if case .dropped = sc.yield(line) {
                    let shouldCancel = lock.withLock { () -> Bool in
                        guard !failed else { return false }
                        failed = true
                        streamContinuation = nil
                        buffer = Data()
                        return true
                    }
                    if shouldCancel {
                        sc.finish(throwing: URLError(.dataLengthExceedsMaximum))
                        task.cancel()
                    }
                    break
                }
            }
        case .overflow(let lines, let sc):
            for line in lines { _ = sc.yield(line) }
            sc.finish(throwing: URLError(.dataLengthExceedsMaximum))
            task.cancel()
        }
    }

    func didComplete(task: URLSessionTask, error: (any Error)?) {
        // Released outside the lock: dropping the stream's last reference can synchronously call
        // `onTermination` and `cancel()`, which take `lock` again.
        let (respCont, heldStream, streamCont, trailing, hadFailed) = lock.withLock {
            () -> (
                CheckedContinuation<(HTTPURLResponse, AsyncThrowingStream<Data, any Error>), any Error>?,
                AsyncThrowingStream<Data, any Error>?,
                AsyncThrowingStream<Data, any Error>.Continuation?,
                Data,
                Bool
            ) in
            defer {
                responseContinuation = nil
                stream = nil
                streamContinuation = nil
                self.task = nil
                buffer = Data()
            }
            return (responseContinuation, stream, streamContinuation, buffer, failed)
        }
        _ = heldStream
        if let respCont {
            respCont.resume(throwing: error ?? URLError(.badServerResponse))
            streamCont?.finish()
            return
        }
        guard !hadFailed else { return }
        if let error {
            streamCont?.finish(throwing: error)
        } else {
            if !trailing.isEmpty { streamCont?.yield(trailing) }
            streamCont?.finish()
        }
    }
}

/// The byte counts are read on a timer (4 times a second) instead of observed, so nothing outlives
/// the task.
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

/// Writes each chunk only while the total stays within the limit, and cancels a non-200 body at
/// once while keeping its status. `synchronize()` and `close()` run off the shared delegate queue,
/// so concurrent transfers never stall.
private final class BoundedWriter: TaskHandler, @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let destination: URL
    private let limit: Int
    private let progress: @Sendable (Double) -> Void
    private var expectedBytes: Int
    private var written = 0
    private var failure: (any Error)?
    private var non200Response: HTTPURLResponse?
    private var task: URLSessionTask?
    private var cancelled = false
    private var resumed = false
    private var continuation: CheckedContinuation<HTTPURLResponse, any Error>?
    private var lastProgressAt: ContinuousClock.Instant?
    private var lastProgressValue: Double = -1

    init(destination: URL, limit: Int, progress: @escaping @Sendable (Double) -> Void) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        handle = try FileHandle(forWritingTo: destination)
        self.destination = destination
        self.limit = limit
        self.expectedBytes = max(1, limit)
        self.progress = progress
    }

    func start(_ task: URLSessionDataTask, router: SessionRouter, _ continuation: CheckedContinuation<HTTPURLResponse, any Error>) {
        let shouldStart = lock.withLock { () -> Bool in
            if cancelled { return false }
            self.task = task
            self.continuation = continuation
            return true
        }
        guard shouldStart else {
            try? handle.close()
            try? FileManager.default.removeItem(at: destination)
            continuation.resume(throwing: CancellationError())
            return
        }
        router.register(self, for: task)
        task.resume()
        let taskToCancel = lock.withLock { () -> URLSessionTask? in
            resumed = true
            return cancelled ? self.task : nil
        }
        taskToCancel?.cancel()
    }

    func cancel() {
        let taskToCancel = lock.withLock { () -> URLSessionTask? in
            cancelled = true
            return resumed ? self.task : nil
        }
        taskToCancel?.cancel()
    }

    func didReceive(response: URLResponse) -> URLSession.ResponseDisposition {
        enum Disposition { case allow, cancel }
        let disposition = lock.withLock { () -> Disposition in
            if cancelled { return .cancel }
            guard let http = response as? HTTPURLResponse else {
                failure = URLError(.badServerResponse)
                return .cancel
            }
            // Only a 200's body is the object; the status of any other is kept for the caller.
            guard http.statusCode == 200 else {
                non200Response = http
                return .cancel
            }
            if http.expectedContentLength > Int64(limit) {
                failure = URLError(.dataLengthExceedsMaximum)
                return .cancel
            }
            if http.expectedContentLength > 0 {
                expectedBytes = min(limit, Int(http.expectedContentLength))
            }
            return .allow
        }
        return disposition == .allow ? .allow : .cancel
    }

    func didReceive(data: Data, task: URLSessionDataTask) {
        let now = ContinuousClock.now
        let (over, emitFraction) = lock.withLock { () -> (Bool, Double?) in
            guard failure == nil, non200Response == nil, !cancelled else { return (true, nil) }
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
            let fraction = min(1, Double(written) / Double(max(1, expectedBytes)))
            let shouldEmit: Bool
            if let last = lastProgressAt {
                let elapsed = now - last
                shouldEmit = (fraction >= 1 && lastProgressValue < 1)
                    || (elapsed >= FixedChoices.messagesDownloadProgressMinInterval
                        && fraction - lastProgressValue >= FixedChoices.messagesDownloadProgressMinDelta)
                    || elapsed >= FixedChoices.messagesDownloadProgressMaxSilence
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
        let http = task.response as? HTTPURLResponse
        let (continuation, failure, non200, finalEmit) = lock.withLock {
            () -> (CheckedContinuation<HTTPURLResponse, any Error>?, (any Error)?, HTTPURLResponse?, Double?) in
            defer {
                self.continuation = nil
                self.task = nil
            }
            let emit: Double?
            if self.non200Response == nil, self.failure == nil, error == nil, http?.statusCode == 200 {
                emit = lastProgressValue < 1 ? 1 : nil
                if emit != nil { lastProgressValue = 1 }
            } else {
                emit = nil
            }
            return (self.continuation, self.failure, self.non200Response, emit)
        }
        guard let continuation else { return }
        DispatchQueue.global(qos: .utility).async {
            self.finish(continuation: continuation, non200: non200, problem: failure ?? error, http: http, finalEmit: finalEmit)
        }
    }

    private func finish(
        continuation: CheckedContinuation<HTTPURLResponse, any Error>,
        non200: HTTPURLResponse?,
        problem: (any Error)?,
        http: HTTPURLResponse?,
        finalEmit: Double?
    ) {
        if let non200 {
            try? handle.close()
            try? FileManager.default.removeItem(at: destination)
            continuation.resume(returning: non200)
            return
        }
        if let problem {
            try? handle.close()
            try? FileManager.default.removeItem(at: destination)
            continuation.resume(throwing: problem)
            return
        }
        guard let http else {
            try? handle.close()
            try? FileManager.default.removeItem(at: destination)
            continuation.resume(throwing: URLError(.badServerResponse))
            return
        }
        if http.statusCode != 200 {
            try? handle.close()
            try? FileManager.default.removeItem(at: destination)
        } else {
            try? handle.synchronize()
            try? handle.close()
            if let finalEmit { progress(finalEmit) }
        }
        continuation.resume(returning: http)
    }
}
