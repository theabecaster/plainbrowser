import BrowserCore
import Foundation
import MessagesCore
import Synchronization

/// The network seam; tests use a scripted double.
protocol MessagesTransport: Sendable {
    /// Throws only for a transport failure.
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// The same, and how long the answer took. `forLargeRow`: it may take as long as the largest row
    /// needs on the slowest link.
    func timedData(for request: URLRequest, forLargeRow: Bool) async throws -> (Data, HTTPURLResponse, AnswerTime)
    /// A streamed answer: the head, then the body in chunks as they arrive.
    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>)
    /// A longer answer throws as soon as it shows (its length header, or the byte past the limit),
    /// never read whole first.
    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse)
    /// For a request of an upload in parts: never on a connection a text could wait on.
    func partData(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// `progress` gets the fraction sent. `silence`: how long it may hear nothing; nil is
    /// `messagesUploadTimeout` for the file's size, whatever limit the request has.
    func upload(_ request: URLRequest, fromFile file: URL, silence: TimeInterval?, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse
    /// Refuses an answer longer than `limit` bytes as soon as it shows. `progress` gets the
    /// fraction received.
    ///
    /// `resuming`: `destination` is there already and is the start of an object of `limit` bytes. Only
    /// the rest is asked for, a failure keeps what came, and a whole answer (200) starts it over.
    /// Throws `UnfitRange` for a part (206) that does not go on from there. One that ends before the
    /// object does is fine: the file is then still short.
    func download(
        _ request: URLRequest, limit: Int, to destination: URL, resuming: Bool, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse
}

/// How much of an answer is here, for a caller that must know while the rest is on its way.
final class AnswerStart: Sendable {
    @TaskLocal static var current: AnswerStart?

    private struct State {
        /// What came by when: the first piece and the last. The time of the first one's bytes is not known.
        var first: (bytes: Int, at: ContinuousClock.Instant)?
        var last: (bytes: Int, at: ContinuousClock.Instant)?
        var length = 0
        /// When the request's time is over.
        var end: ContinuousClock.Instant?
        var giveUp: (@Sendable () -> Void)?

        var isLate: Bool {
            guard let first, let last, let end, last.bytes > first.bytes, last.at > first.at else { return false }
            let left = Double(length - last.bytes) / Double(last.bytes - first.bytes)
            return last.at + (last.at - first.at) * left > end
        }
    }

    private let state = Mutex(State())

    /// `length`: what the answer's header says, 0 or less when it says nothing.
    func begin(length: Int64, end: ContinuousClock.Instant) {
        guard length > 0 else { return }
        state.withLock { ($0.length, $0.end) = (Int(clamping: length), end) }
    }

    /// `bytes`: all so far.
    func came(_ bytes: Int, at now: ContinuousClock.Instant = .now) {
        let giveUp = state.withLock { state in
            if state.first == nil { state.first = (bytes, now) }
            state.last = (bytes, now)
            return Self.taken(&state)
        }
        giveUp?()
    }

    /// Calls `giveUp` once the rest cannot come before the request's time is over, as far as the
    /// bytes here tell: now or with a later piece.
    func ifLate(_ giveUp: (@Sendable () -> Void)?) {
        state.withLock { state in
            state.giveUp = giveUp
            return Self.taken(&state)
        }?()
    }

    private static func taken(_ state: inout State) -> (@Sendable () -> Void)? {
        guard state.isLate else { return nil }
        defer { state.giveUp = nil }
        return state.giveUp
    }
}

struct UnfitRange: Error {}

/// The rest of an object that is here in part.
enum RestOfObject {
    static func length(of file: URL) throws -> Int {
        try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0
    }

    static func asked(_ request: URLRequest, from start: Int) -> URLRequest {
        guard start > 0 else { return request }
        var request = request
        request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
        return request
    }

    /// Where the part ends: `Content-Range: bytes <start>-<end>/<total>` with exactly this start and
    /// total, else nil.
    static func end(_ answer: HTTPURLResponse, from start: Int, total: Int) -> Int? {
        guard start > 0, let value = answer.value(forHTTPHeaderField: "Content-Range"), value.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, Int(parts[1]) == total else { return nil }
        let ends = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count == 2, Int(ends[0]) == start, let end = Int(ends[1]), end >= start, end < total,
              answer.expectedContentLength < 0 || answer.expectedContentLength == Int64(end - start + 1)
        else { return nil }
        return end + 1
    }
}

extension MessagesTransport {
    func upload(_ request: URLRequest, fromFile file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse {
        try await upload(request, fromFile: file, silence: nil, progress: progress)
    }

    func download(
        _ request: URLRequest, limit: Int, to destination: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse {
        try await download(request, limit: limit, to: destination, resuming: false, progress: progress)
    }
}

struct AnswerTime: Sendable {
    /// From the request sent to the answer's first byte, the connection's set-up left out.
    var wait: Duration
    /// From the first byte to the last.
    var transfer: Duration
}

extension MessagesTransport {
    /// For test doubles, which know no first byte.
    func timedData(for request: URLRequest, forLargeRow: Bool) async throws -> (Data, HTTPURLResponse, AnswerTime) {
        let started = ContinuousClock.now
        let (data, response) = try await data(for: request)
        return (data, response, AnswerTime(wait: ContinuousClock.now - started, transfer: .zero))
    }

    /// For test doubles, which answer from memory.
    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        guard data.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        return (data, response)
    }

    func partData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { try await data(for: request) }
}

extension MessagesTransport {
    /// For test doubles.
    func upload(_ request: URLRequest, fromFile file: URL, silence: TimeInterval?, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse {
        var request = request
        request.httpBody = try Data(contentsOf: file)
        let (_, response) = try await data(for: request)
        progress(1)
        return response
    }

    func download(
        _ request: URLRequest, limit: Int, to destination: URL, resuming: Bool, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse {
        let start = resuming ? try RestOfObject.length(of: destination) : 0
        let (data, response) = try await data(for: RestOfObject.asked(request, from: start), limit: limit)
        switch response.statusCode {
        case 200: try data.write(to: destination, options: .atomic)
        case 206:
            guard let end = RestOfObject.end(response, from: start, total: limit), start + data.count <= end else { throw UnfitRange() }
            let file = try FileHandle(forWritingTo: destination)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: data)
            guard start + data.count == end else { throw URLError(.networkConnectionLost) }
            progress(Double(end) / Double(limit))
            return response
        default: return response
        }
        progress(1)
        return response
    }
}

/// No cookies, no cache and no credentials store: the token travels only in the header Messages
/// sets (docs/messages-auth.md §7.1).
final class URLSessionTransport: MessagesTransport {
    let requests: RequestSessions
    /// A part takes a slow link for up to a minute, and a text on the same connection waits behind it.
    let partRequests: RequestSessions
    private let streamSession: URLSession
    private let streamRouter: SessionRouter
    /// One request may run for many minutes on a slow link (a 100 MB video).
    private let transferSession: URLSession
    private let transferRouter: SessionRouter
    private let largeRowSession: @Sendable (SessionRouter) -> URLSession
    private let longestAnswer: Int

    /// All for tests: `protocolClasses`, a stub in place of the network; `eachRequestSession`, called
    /// with the configuration of each new request session, a large row's too, and `eachPartSession`, with
    /// that of each new one for parts; `now`, the clock of their renewal.
    /// `longestAnswer`: a longer one fails as soon as it shows, for a process with little memory.
    init(
        protocolClasses: [AnyClass]? = nil, eachRequestSession: (@Sendable (URLSessionConfiguration) -> Void)? = nil,
        eachPartSession: (@Sendable (URLSessionConfiguration) -> Void)? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, longestAnswer: Int = .max
    ) {
        self.longestAnswer = longestAnswer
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
        let largeRow = configuration(resourceTimeout: FixedChoices.messagesTransferTimeout)
        largeRowSession = { router in
            eachRequestSession?(largeRow)
            return URLSession(configuration: largeRow, delegate: router, delegateQueue: nil)
        }
        let part = configuration(resourceTimeout: FixedChoices.messagesRequestTimeout * 3)
        partRequests = RequestSessions(limitsFollowSize: true, now: now) { router in
            eachPartSession?(part)
            return URLSession(configuration: part, delegate: router, delegateQueue: nil)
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
        partRequests.cancelAll()
        streamSession.invalidateAndCancel()
        transferSession.invalidateAndCancel()
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request, limit: longestAnswer)
    }

    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        try await answer(to: request, BoundedDataHandler(limit: limit), in: requests)
    }

    func partData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await answer(to: request, BoundedDataHandler(limit: longestAnswer), in: partRequests)
    }

    func timedData(for request: URLRequest, forLargeRow: Bool) async throws -> (Data, HTTPURLResponse, AnswerTime) {
        let handler = BoundedDataHandler(limit: longestAnswer, isLong: forLargeRow), started = ContinuousClock.now
        let (data, response) = try await answer(to: request, handler, in: requests, forLargeRow: forLargeRow)
        return (data, response, handler.time ?? AnswerTime(wait: ContinuousClock.now - started, transfer: .zero))
    }

    private func answer(
        to request: URLRequest, _ handler: BoundedDataHandler, in requests: RequestSessions, forLargeRow: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        var request = request
        if forLargeRow { request.timeoutInterval = FixedChoices.messagesLargeRowSilence }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { [request] continuation in
                guard forLargeRow else {
                    let (task, router) = requests.task(with: request)
                    return handler.start(task: task, router: router, continuation: continuation)
                }
                // A session of its own: the last try's connection may be dead, and what it still
                // carries of a page that was cut off goes when it closes.
                let router = SessionRouter(), session = largeRowSession(router)
                handler.start(task: session.dataTask(with: request), router: router, continuation: continuation)
                session.finishTasksAndInvalidate()
            }
        } onCancel: { handler.cancel() }
    }

    func upload(_ request: URLRequest, fromFile file: URL, silence: TimeInterval?, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse {
        let box = TaskBox()
        var request = request
        request.timeoutInterval = try silence ?? FixedChoices.messagesUploadTimeout(bytes: file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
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
        _ request: URLRequest, limit: Int, to destination: URL, resuming: Bool, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse {
        // A byte past `limit` is never written, and an answer whose length header says more is
        // refused before its body.
        let writer = try BoundedWriter(destination: destination, limit: limit, resuming: resuming, progress: progress)
        let request = RestOfObject.asked(request, from: writer.start)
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
    /// Each request's time limit fits its size or the link's pace here, so the time-out of a large one
    /// says as much as a small one's.
    private let limitsFollowSize: Bool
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

    fileprivate init(limitsFollowSize: Bool = false, now: @escaping @Sendable () -> ContinuousClock.Instant, make: @escaping (SessionRouter) -> URLSession) {
        self.limitsFollowSize = limitsFollowSize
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
        let small = limitsFollowSize || (task.originalRequest?.httpBody?.count ?? 0) <= FixedChoices.messagesSessionSmallRequestBytes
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
    /// Before `didComplete`.
    func didCollect(_ metrics: URLSessionTaskMetrics)
    func didComplete(task: URLSessionTask, error: (any Error)?)
}

extension TaskHandler {
    func didCollect(_ metrics: URLSessionTaskMetrics) {}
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

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        handler(for: task)?.didCollect(metrics)
        #if DEBUG
        guard requests != nil, let last = metrics.transactionMetrics.last else { return }
        let answer = last.responseStartDate.map { String(format: "answered after %.2f s", $0.timeIntervalSince(metrics.taskInterval.start)) } ?? "no answer"
        MessagesEngine.log.debug("request: reused connection \(last.isReusedConnection), \(answer, privacy: .public)")
        #endif
    }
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
    private var answerTime: AnswerTime?
    private var neverConnected = false
    /// Read where the request is made: URLSession's delegate has no task of the caller's.
    private let answerStart = AnswerStart.current
    /// When the session ends the request.
    private let end: ContinuousClock.Instant

    init(limit: Int, isLong: Bool = false) {
        self.limit = limit
        end = .now + .seconds(isLong ? FixedChoices.messagesTransferTimeout : FixedChoices.messagesRequestTimeout * 3)
    }

    var time: AnswerTime? { lock.withLock { answerTime } }

    /// The system's own times: a short answer is handed over in one piece, long after its first byte.
    func didCollect(_ metrics: URLSessionTaskMetrics) {
        guard let last = metrics.transactionMetrics.last else { return }
        // After a time-out no other time tells: those of the connection are missing too.
        if last.resourceFetchType == .networkLoad, last.requestStartDate == nil { lock.withLock { neverConnected = true } }
        guard let sent = last.requestEndDate,
              let first = last.responseStartDate, let end = last.responseEndDate
        else { return }
        let time = AnswerTime(wait: .seconds(first.timeIntervalSince(sent)), transfer: .seconds(end.timeIntervalSince(first)))
        lock.withLock { answerTime = time }
    }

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
        answerStart?.begin(length: http.expectedContentLength, end: end)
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
        let count = lock.withLock { () -> Int? in
            guard failure == nil else { return nil }
            if chunk.count > limit - data.count {
                failure = URLError(.dataLengthExceedsMaximum)
                return nil
            }
            data.append(chunk)
            return data.count
        }
        guard let count else { return task.cancel() }
        answerStart?.came(count)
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
            if let code = (err as? URLError)?.code, PageSize.isCutOff(err), lock.withLock({ neverConnected }) {
                return continuation.resume(throwing: URLError(code, userInfo: [PageSize.neverConnectedKey: true]))
            }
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

/// Writes each chunk only while the total stays within the limit, and cancels the body of a refusal
/// at once while keeping its status. `synchronize()` and `close()` run off the shared delegate queue,
/// so concurrent transfers never stall.
private final class BoundedWriter: TaskHandler, @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let destination: URL
    private let limit: Int
    private let resuming: Bool
    /// The bytes that are here already.
    let start: Int
    private let progress: @Sendable (Double) -> Void
    private var expectedBytes: Int
    private var written = 0
    /// Where a 206 said it ends.
    private var partEnd: Int?
    private var failure: (any Error)?
    private var refusal: HTTPURLResponse?
    private var task: URLSessionTask?
    private var cancelled = false
    private var resumed = false
    private var continuation: CheckedContinuation<HTTPURLResponse, any Error>?
    private var lastProgressAt: ContinuousClock.Instant?
    private var lastProgressValue: Double = -1

    init(destination: URL, limit: Int, resuming: Bool, progress: @escaping @Sendable (Double) -> Void) throws {
        // A file to go on with that is gone meanwhile was given up: it is not made again.
        if !resuming { FileManager.default.createFile(atPath: destination.path, contents: nil) }
        handle = try FileHandle(forWritingTo: destination)
        self.resuming = resuming
        start = resuming ? Int(try handle.seekToEnd()) : 0
        self.destination = destination
        self.limit = limit
        self.expectedBytes = max(1, limit)
        self.progress = progress
    }

    private func close() {
        try? handle.close()
        if !resuming { try? FileManager.default.removeItem(at: destination) }
    }

    func start(_ task: URLSessionDataTask, router: SessionRouter, _ continuation: CheckedContinuation<HTTPURLResponse, any Error>) {
        let shouldStart = lock.withLock { () -> Bool in
            if cancelled { return false }
            self.task = task
            self.continuation = continuation
            return true
        }
        guard shouldStart else {
            close()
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
            // Only a 200's body is the object, and a 206's its rest; the status of any other is kept
            // for the caller.
            if http.statusCode == 206 {
                guard let end = RestOfObject.end(http, from: start, total: limit) else {
                    failure = UnfitRange()
                    return .cancel
                }
                (written, partEnd) = (start, end)
                return .allow
            }
            guard http.statusCode == 200 else {
                refusal = http
                return .cancel
            }
            if http.expectedContentLength > Int64(limit) {
                failure = URLError(.dataLengthExceedsMaximum)
                return .cancel
            }
            if http.expectedContentLength > 0 {
                expectedBytes = min(limit, Int(http.expectedContentLength))
            }
            if start > 0 {
                do { try handle.truncate(atOffset: 0) } catch {
                    failure = error
                    return .cancel
                }
            }
            return .allow
        }
        return disposition == .allow ? .allow : .cancel
    }

    func didReceive(data: Data, task: URLSessionDataTask) {
        let now = ContinuousClock.now
        let (over, emitFraction) = lock.withLock { () -> (Bool, Double?) in
            guard failure == nil, refusal == nil, !cancelled else { return (true, nil) }
            if written + data.count > partEnd ?? limit {
                failure = partEnd == nil ? URLError(.dataLengthExceedsMaximum) : UnfitRange()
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
        let (continuation, failure, refusal, finalEmit) = lock.withLock {
            () -> (CheckedContinuation<HTTPURLResponse, any Error>?, (any Error)?, HTTPURLResponse?, Double?) in
            defer {
                self.continuation = nil
                self.task = nil
            }
            let emit: Double?
            if self.refusal == nil, self.failure == nil, error == nil, let partEnd, written < partEnd {
                // It ended before the end it named: a cut, however cleanly it ended.
                self.failure = URLError(.networkConnectionLost)
            }
            if self.refusal == nil, self.failure == nil, error == nil, http != nil {
                let here = partEnd.map { Double($0) / Double(limit) } ?? 1
                emit = lastProgressValue < here ? here : nil
                if emit != nil { lastProgressValue = here }
            } else {
                emit = nil
            }
            return (self.continuation, self.failure, self.refusal, emit)
        }
        guard let continuation else { return }
        DispatchQueue.global(qos: .utility).async {
            self.finish(continuation: continuation, refusal: refusal, problem: failure ?? error, http: http, finalEmit: finalEmit)
        }
    }

    private func finish(
        continuation: CheckedContinuation<HTTPURLResponse, any Error>,
        refusal: HTTPURLResponse?,
        problem: (any Error)?,
        http: HTTPURLResponse?,
        finalEmit: Double?
    ) {
        if let refusal {
            close()
            continuation.resume(returning: refusal)
            return
        }
        guard problem == nil, let http else {
            close()
            continuation.resume(throwing: problem ?? URLError(.badServerResponse))
            return
        }
        try? handle.synchronize()
        try? handle.close()
        if let finalEmit { progress(finalEmit) }
        continuation.resume(returning: http)
    }
}
