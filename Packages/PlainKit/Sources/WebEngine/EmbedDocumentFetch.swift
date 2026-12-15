import BrowserCore
import Foundation

/// Reads an embed's document for `EmbedDocumentCheck`: one GET of the address the embed itself
/// loads, with nothing of the user's (an ephemeral session: no cookies, no cache, no credentials)
/// and the Referer the embed gets from Plain's host page. Redirects stay on the platform's own
/// site over https; the read stops at `embedDocumentMaxBytes` and ends within
/// `embedDocumentTimeout` whatever the server does. Off the main thread; only when Post View
/// opens a Facebook video or a Threads post.
nonisolated enum EmbedDocumentFetch {
    /// Whether the document shows the post. A failed read (offline, a timeout, a redirect away,
    /// a document too large) says yes: the embed's own signs decide then, as for other sites.
    @concurrent
    static func showsPost(_ url: URL, platform: SocialLink.Platform) async -> Bool {
        guard EmbedDocumentCheck.mayFollow(url, on: platform) else { return true }
        return await withTaskGroup(of: Bool?.self) { group in
            group.addTask { await read(url, platform: platform) }
            group.addTask {
                try? await Task.sleep(for: .seconds(EngineChoices.embedDocumentTimeout))
                return nil
            }
            // The first answer wins: the read's, or the deadline's (nil: shows).
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? true
        }
    }

    private static func read(_ url: URL, platform: SocialLink.Platform) async -> Bool {
        var request = URLRequest(url: url, timeoutInterval: EngineChoices.embedDocumentTimeout)
        request.setValue("https://\(EngineChoices.plainHost)/", forHTTPHeaderField: "Referer")
        let limit = EngineChoices.embedDocumentMaxBytes
        guard let data = await download(request, platform: platform, limit: limit) else { return true }
        return EmbedDocumentCheck.showsPost(String(decoding: data, as: UTF8.self), on: platform)
    }

    private static func download(_ request: URLRequest, platform: SocialLink.Platform, limit: Int) async -> Data? {
        let reader = BoundedDocumentReader(platform: platform, limit: limit)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task = session.dataTask(with: request)
                task.delegate = reader
                reader.start(task, continuation: continuation)
            }
        } onCancel: {
            reader.cancel()
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpAdditionalHeaders = ["User-Agent": EngineChoices.embedDocumentUserAgent]
        return URLSession(configuration: configuration)
    }()
}

/// Reads an embed document in chunks up to `limit` bytes, following redirects only to the
/// platform's own site over https (`EmbedDocumentCheck.mayFollow`).
private nonisolated final class BoundedDocumentReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let platform: SocialLink.Platform
    private let limit: Int
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Data?, Never>?
    private var buffer = Data()
    private var rejected = false
    private var cancelled = false
    private var resumed = false

    init(platform: SocialLink.Platform, limit: Int) {
        self.platform = platform
        self.limit = limit
    }

    func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<Data?, Never>) {
        let shouldStart = lock.withLock { () -> Bool in
            if cancelled { return false }
            self.task = task
            self.continuation = continuation
            return true
        }
        guard shouldStart else {
            task.delegate = nil
            continuation.resume(returning: nil)
            return
        }
        task.resume()
        let cancelNow = lock.withLock { () -> Bool in
            resumed = true
            return cancelled
        }
        if cancelNow { task.cancel() }
    }

    func cancel() {
        let taskToCancel = lock.withLock { () -> URLSessionDataTask? in
            cancelled = true
            return resumed ? task : nil
        }
        taskToCancel?.cancel()
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(EmbedDocumentCheck.mayFollow(request.url, on: platform) ? request : nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= Int64(limit)
        else {
            lock.withLock { rejected = true }
            completionHandler(.cancel)
            return
        }
        let expected = Int(max(0, min(response.expectedContentLength, Int64(limit))))
        if expected > 0 {
            lock.withLock { buffer.reserveCapacity(expected) }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded = lock.withLock { () -> Bool in
            guard !rejected && !cancelled else { return true }
            if buffer.count + data.count > limit {
                rejected = true
                buffer = Data()
                return true
            }
            buffer.append(data)
            return false
        }
        if exceeded { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let result = lock.withLock { () -> (CheckedContinuation<Data?, Never>?, Data?) in
            let cont = continuation
            continuation = nil
            self.task = nil
            let body: Data? = (error == nil && !rejected && !cancelled) ? buffer : nil
            buffer = Data()
            return (cont, body)
        }
        result.0?.resume(returning: result.1)
    }
}
