import BrowserCore
import Foundation
import ImageIO
import PerfSignposts
import os
import UniformTypeIdentifiers

/// Facebook's tokenless oEmbed answer.
public struct FacebookCheck: Sendable, Codable {
    public var status: Int
    public var ms: Double
    public var hasHTML: Bool
    public var error: String?
}

/// One card build and where its time went (the card build proof, docs/research/messages-proofs.md).
public struct CardBuild: Sendable, Codable {
    public var card: PostCard
    /// Request to the answer read (the page's head or the oEmbed JSON).
    public var fetchMs: Double
    /// Parsing the answer.
    public var parseMs: Double
    /// Fetching and decoding the image.
    public var imageMs: Double
    /// The whole build, the picture included.
    public var totalMs: Double
    /// Where it read the card from: "oembed", "opengraph", "wall" (a sign-in page answered), or "none".
    public var source: String
    /// Why something was not read, when it was not.
    public var failure: String?
    /// The card ready to show: its platform, author and caption read (`fetchMs` and `parseMs`
    /// and what lies between). §14's 1.5 s is for this; the picture follows and fades in. Nil
    /// when the text was never read.
    public var textMs: Double? = nil
    /// The picture ready, from the build's start; nil when the post has none or it did not come.
    public var pictureMs: Double? = nil
    /// Why the picture did not come, when the text did (the card stands without it).
    public var pictureFailure: String? = nil
}

extension MessageCard {
    /// A built card as the message carries it. The picture travels beside it
    /// (`OutgoingMessage.cardImage`).
    public init(_ post: PostCard) {
        self.init(
            url: post.url, title: post.title, caption: post.caption, authorName: post.authorName, handle: post.handle,
            isVideo: post.isVideo, durationSeconds: post.durationSeconds, imageAspect: post.imageData == nil ? nil : post.imageAspect
        )
    }
}

/// Builds a card for a pasted or shared link (§6, step 2 and 3): one fetch on an ephemeral
/// session (no cookies, no cache), then the image. Runs off the main thread throughout.
public final class CardBuilder: Sendable {
    private let session: URLSession
    private let fetchDelegate: FetchDelegate
    /// Instagram serves Open Graph to a phone browser logged out.
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    /// The most pixels a picture this builder decodes whole may have (`LinkFetchRules`).
    let wholeDecodePixels: Int
    /// The longest a build may take: `LinkFetchRules.totalSeconds`. Only tests change it, so a
    /// machine slowed by a full test run does not cut a build that checks what is read.
    let budgetSeconds: Double
    /// `LinkFetchRules.shareExtensionWholeDecodePixels`, for the Share extension's own code.
    public static let shareExtensionWholeDecodePixels = LinkFetchRules.shareExtensionWholeDecodePixels

    /// `protocols`: tests answer the builder's requests from saved pages (`URLProtocol` classes).
    /// `wholeDecodePixels`: `LinkFetchRules.shareExtensionWholeDecodePixels` in the Share extension.
    public convenience init(protocols: [AnyClass]? = nil, wholeDecodePixels: Int = LinkFetchRules.maxWholeDecodePixels) {
        self.init(protocols: protocols, wholeDecodePixels: wholeDecodePixels, budgetSeconds: LinkFetchRules.totalSeconds)
    }

    /// `budgetSeconds`: tests only (`budgetSeconds`).
    init(protocols: [AnyClass]?, wholeDecodePixels: Int = LinkFetchRules.maxWholeDecodePixels, budgetSeconds: Double) {
        self.wholeDecodePixels = wholeDecodePixels
        self.budgetSeconds = budgetSeconds
        let configuration = URLSessionConfiguration.ephemeral
        if let protocols { configuration.protocolClasses = protocols }
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = budgetSeconds
        configuration.timeoutIntervalForResource = budgetSeconds
        configuration.httpAdditionalHeaders = ["User-Agent": Self.userAgent, "Accept-Language": "en"]
        let delegate = FetchDelegate()
        fetchDelegate = delegate
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// Builds `url`'s card within `LinkFetchRules.totalSeconds`; on any failure the fallback card.
    /// The card is ready when its text is: `textReady` gets it then (platform, author, caption,
    /// and the picture's place when the answer tells its shape), once, off the main thread; the
    /// returned build has the picture too, when one came in time. A picture that fails or is
    /// late leaves the text card standing (`pictureFailure`).
    /// Signposts: `proof.cardBuild` for the whole build, `proof.cardFetch`, `proof.cardParse` and
    /// `proof.cardImage` for its phases, `proof.cardText` when the text is ready.
    @concurrent
    public func build(
        _ url: URL, within seconds: Double? = nil, textReady: (@Sendable (CardBuild) -> Void)? = nil
    ) async -> CardBuild {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.proofCardBuild, id: signposter.makeSignpostID(), "\(url.host() ?? "")")
        defer { signposter.endInterval(Signposts.proofCardBuild, interval) }
        let start = ContinuousClock.now
        let link = SocialLink(url)
        let target = link?.canonicalURL ?? url
        var build = CardBuild(
            card: PostCard(url: target, platform: link?.platform, handle: link?.handle, isVideo: link?.isVideoByAddress ?? false),
            fetchMs: 0, parseMs: 0, imageMs: 0, totalMs: 0, source: "none"
        )
        let deadline = start + .seconds(min(seconds ?? budgetSeconds, budgetSeconds))
        // What has been read so far: kept when the deadline cuts the build short.
        let box = BuildBox(build)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [self] in
                    try await read(target, link: link, into: box, start: start, deadline: deadline, textReady: textReady)
                }
                group.addTask {
                    try await Task.sleep(until: deadline, clock: .continuous)
                    throw BuildError.timedOut
                }
                try await group.next()
                group.cancelAll()
            }
        } catch {
            let reason = (error as? BuildError)?.rawValue ?? String(describing: type(of: error))
            // With the text read, only the picture is missing: the card is whole without it.
            box.update { build in
                if build.textMs != nil { build.pictureFailure = reason } else { build.failure = reason }
            }
        }
        var result = box.value
        result.totalMs = Self.ms(since: start)
        // No picture after all: the place kept for it closes.
        if result.card.imageData == nil { result.card.imageAspect = nil }
        return result
    }

    private func read(
        _ url: URL, link: SocialLink?, into box: BuildBox, start: ContinuousClock.Instant, deadline: ContinuousClock.Instant,
        textReady: (@Sendable (CardBuild) -> Void)?
    ) async throws {
        let signposter = Signposts.signposter
        // One phase's interval: begun here, ended once by the returned closure (a throw ends it
        // through the `defer` below).
        func phase(_ name: StaticString) -> () -> Void {
            let state = signposter.beginInterval(name, id: signposter.makeSignpostID())
            let ended = OSAllocatedUnfairLock(initialState: false)
            return {
                guard !ended.withLock({ let was = $0; $0 = true; return was }) else { return }
                signposter.endInterval(name, state)
            }
        }
        var imageURL: URL?
        let fetchStart = ContinuousClock.now
        var endPhase = phase(Signposts.proofCardFetch)
        defer { endPhase() }
        // X's own page gives the post's picture as well as its text; its oEmbed, the text only.
        // The page is read first and the oEmbed answers when the page says nothing.
        var pageRead = false
        if let link, link.platform == .x, let page = try? await fetch(url, limit: LinkFetchRules.pageBytes, stopAtHead: true),
           !CardRead.leftItsSite(original: url, final: page.final) {
            let tags = OpenGraph.parse(String(decoding: page.data, as: UTF8.self))
            if !CardRead.isWall(original: url, final: page.final, tags: tags), tags["og:title"] != nil || tags["og:description"] != nil {
                let fetchMs = Self.ms(since: fetchStart)
                imageURL = OpenGraph.imageURL(tags)
                box.update { build in
                    build.fetchMs = fetchMs
                    if imageURL != nil { build.card.imageAspect = OpenGraph.imageAspect(tags, link: link) }
                    build.card.apply(openGraph: tags, link: link)
                    build.source = "opengraph"
                }
                pageRead = true
            }
        }
        let oembedEndpoint = pageRead ? nil : (link.flatMap(OEmbed.endpoint(for:)) ?? CardRead.redditOEmbed(url))
        if pageRead {
            endPhase()
        } else if let endpoint = oembedEndpoint {
            let data = try await fetch(endpoint, limit: 512 * 1024, stopAtHead: false).data
            let fetchMs = Self.ms(since: fetchStart)
            endPhase()
            endPhase = phase(Signposts.proofCardParse)
            let parseStart = ContinuousClock.now
            let oembed = try JSONDecoder().decode(OEmbed.self, from: data)
            imageURL = oembed.thumbnailURL.flatMap(URL.init(string:))
            let parseMs = Self.ms(since: parseStart)
            box.update { build in
                // The picture's place, from the answer: the card does not move when it lands.
                if imageURL != nil, let link, link.platform == .youtube {
                    build.card.imageAspect = CardRead.youTubeAspect(link)
                } else if imageURL != nil, let width = oembed.thumbnailWidth, let height = oembed.thumbnailHeight, width > 0, height > 0 {
                    build.card.imageAspect = width / height
                }
                build.fetchMs = fetchMs
                if link == nil || link?.platform == .reddit {
                    // Reddit: the post's title, under its community (from the address) or its author.
                    build.card.authorName = CardRead.subreddit(url) ?? CardText.clean(oembed.authorName, limit: 80).map { "u/" + $0 }
                    build.card.title = CardText.clean(oembed.title, limit: 200)
                } else {
                    build.card.authorName = CardText.clean(oembed.authorName, limit: 80)
                    if link?.platform == .x {
                        build.card.caption = CardText.clean(oembed.postText, limit: 400)
                    } else {
                        build.card.title = CardText.clean(oembed.title, limit: 200)
                    }
                }
                if link?.platform == .youtube { build.card.isVideo = true }
                build.source = "oembed"
                build.parseMs = parseMs
            }
            endPhase()
        } else {
            let page = try await fetch(url, limit: LinkFetchRules.pageBytes, stopAtHead: true)
            let fetchMs = Self.ms(since: fetchStart)
            endPhase()
            endPhase = phase(Signposts.proofCardParse)
            let parseStart = ContinuousClock.now
            // A sign-in page, or the site's front page in the post's place, says nothing of the link.
            // Nor does another site's page, reached through a known site's link.
            let read = OpenGraph.parse(String(decoding: page.data, as: UTF8.self))
            // A short or share link is the post it leads to (`CardRead.link`).
            let resolved = link ?? CardRead.link(original: url, final: page.final, tags: read)
            let elsewhere = resolved == nil && CardRead.leftItsSite(original: url, final: page.final)
            let walled = elsewhere || CardRead.isWall(original: url, final: page.final, tags: read)
            let tags = walled ? [:] : read
            imageURL = OpenGraph.imageURL(tags)
            let parseMs = Self.ms(since: parseStart)
            box.update { build in
                build.fetchMs = fetchMs
                if link == nil, let resolved {
                    build.card.url = resolved.canonicalURL
                    build.card.platform = resolved.platform
                    build.card.handle = resolved.handle
                    build.card.isVideo = resolved.isVideoByAddress
                }
                if imageURL != nil { build.card.imageAspect = OpenGraph.imageAspect(tags, link: resolved) }
                build.card.apply(openGraph: tags, link: resolved)
                build.source = tags.isEmpty ? (walled ? "wall" : "none") : "opengraph"
                build.parseMs = parseMs
            }
            endPhase()
            // Reddit's short link (`redd.it`) ends on a post: its title comes from the oEmbed, as
            // a post's own address does (whatever the page there said: Reddit's is often a check page).
            if link == nil, let final = page.final, final != url, let endpoint = CardRead.redditOEmbed(final),
               let answer = try? await fetch(endpoint, limit: 512 * 1024, stopAtHead: false).data,
               let oembed = try? JSONDecoder().decode(OEmbed.self, from: answer) {
                box.update { build in
                    build.card.authorName = CardRead.subreddit(final) ?? CardText.clean(oembed.authorName, limit: 80).map { "u/" + $0 }
                    build.card.title = CardText.clean(oembed.title, limit: 200)
                    build.source = "oembed"
                }
            }
        }
        try Task.checkCancellation()
        // The card is ready: its text shows now, the picture follows.
        box.update { $0.textMs = Self.ms(since: start) }
        signposter.emitEvent(Signposts.proofCardText)
        textReady?(box.value)
        if let imageURL, LinkFetchRules.isAllowed(imageURL), ContinuousClock.now < deadline {
            endPhase = phase(Signposts.proofCardImage)
            let imageStart = ContinuousClock.now
            let data = try await fetch(imageURL, limit: LinkFetchRules.imageBytes, stopAtHead: false).data
            // The decode cannot be interrupted: it starts only with time left (a 2400 px
            // thumbnail takes tens of milliseconds).
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw BuildError.timedOut }
            let thumbnail = Self.thumbnail(data, wholeDecodePixels: wholeDecodePixels)
            let imageMs = Self.ms(since: imageStart)
            let pictureMs = Self.ms(since: start)
            box.update { build in
                if let (jpeg, aspect) = thumbnail {
                    build.card.imageData = jpeg
                    // The place the text card gave the picture stays (the picture fills it); only
                    // a card that did not know its picture's shape takes it from the picture.
                    if build.card.imageAspect == nil { build.card.imageAspect = aspect }
                    build.pictureMs = pictureMs
                } else {
                    build.pictureFailure = "notAnImage"
                }
                build.imageMs = imageMs
            }
            endPhase()
        } else if imageURL != nil {
            box.update { $0.pictureFailure = "refusedHost" }
        }
    }

    /// Facebook's tokenless oEmbed (§14, "Facebook oEmbed"): Graph's `oembed_post` with no access
    /// token. Checked 2026-12-04: it answers 200 with the embed's HTML (no author or picture), so
    /// a card still needs Open Graph.
    @concurrent
    public func facebookOEmbed(_ post: URL) async -> FacebookCheck {
        let start = ContinuousClock.now
        let encoded = post.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        guard let endpoint = URL(string: "https://graph.facebook.com/v22.0/oembed_post?url=\(encoded)") else {
            return FacebookCheck(status: 0, ms: 0, hasHTML: false, error: "bad url")
        }
        do {
            let (data, response) = try await session.data(from: endpoint, delegate: RedirectGuard())
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let error = (json?["error"] as? [String: Any])?["message"] as? String
            return FacebookCheck(status: status, ms: Self.ms(since: start), hasHTML: json?["html"] is String, error: error)
        } catch {
            return FacebookCheck(status: 0, ms: Self.ms(since: start), hasHTML: false, error: error.localizedDescription)
        }
    }

    /// GETs `url` (redirects re-checked by the delegate), reading at most `limit` bytes, or up to
    /// the end of `<head>` when `stopAtHead`. `final` is where the redirects ended.
    private func fetch(_ url: URL, limit: Int, stopAtHead: Bool) async throws -> (data: Data, final: URL?) {
        guard LinkFetchRules.isAllowed(url) else { throw BuildError.refusedHost }
        let handler = FetchHandler(limit: limit, stopAtHead: stopAtHead)
        let session = self.session
        let delegate = self.fetchDelegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: url)
                handler.start(task: task, delegate: delegate, continuation: continuation)
            }
        } onCancel: {
            handler.cancel()
        }
    }

    /// The image decoded through ImageIO only, as a thumbnail of the card's size
    /// (`LinkFetchRules.cardPixels`, never the picture's full size), after checking the declared
    /// size, then re-encoded as JPEG. Nil for anything that is not a sane image, and for a
    /// picture ImageIO would decode whole (a GIF, a WebP) past `wholeDecodePixels`.
    public static func thumbnail(_ data: Data, wholeDecodePixels: Int = LinkFetchRules.maxWholeDecodePixels) -> (Data, Double)? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        return CGImageSourceCreateWithData(data as CFData, options).flatMap { thumbnail($0, wholeDecodePixels: wholeDecodePixels) }
    }

    /// The same from a file, read by ImageIO as it decodes: the whole file is never in memory
    /// (the Share extension's picture). Nil past `LinkFetchRules.imageBytes`.
    public static func thumbnail(file: URL, wholeDecodePixels: Int = LinkFetchRules.maxWholeDecodePixels) -> (Data, Double)? {
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0, size <= LinkFetchRules.imageBytes else {
            return nil
        }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        return CGImageSourceCreateWithURL(file as CFURL, options).flatMap { thumbnail($0, wholeDecodePixels: wholeDecodePixels) }
    }

    private static func thumbnail(_ source: CGImageSource, wholeDecodePixels: Int) -> (Data, Double)? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width * height <= LinkFetchRules.maxDeclaredPixels else { return nil }
        // A format ImageIO cannot thumbnail as it reads holds its whole bitmap for a moment.
        let type = CGImageSourceGetType(source) as String? ?? ""
        guard LinkFetchRules.streamedThumbnailTypes.contains(type) || width * height <= wholeDecodePixels else { return nil }
        let thumbOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: LinkFetchRules.cardPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (out as Data, Double(image.width) / Double(image.height))
    }

    // MARK: Redirects and chunked fetching

    /// Shared redirect policy for both chunked card fetches and `facebookOEmbed`: each redirect is
    /// re-checked against `LinkFetchRules.isAllowed`, and the sixth is refused.
    private struct RedirectCounter: Sendable {
        private var count = 0

        mutating func allow(_ request: URLRequest) -> URLRequest? {
            guard let url = request.url, LinkFetchRules.isAllowed(url), count < LinkFetchRules.maxRedirects else {
                return nil
            }
            count += 1
            return request
        }
    }

    /// Per-call redirect delegate for `session.data(from:delegate:)` in `facebookOEmbed`: owns its
    /// own `RedirectCounter` and is released when the call finishes, leaking no task IDs.
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        private let counter = OSAllocatedUnfairLock(initialState: RedirectCounter())

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            counter.withLock { $0.allow(request) }
        }
    }

    /// Task-keyed chunked `URLSessionDataDelegate` for `CardBuilder.fetch`: checks redirects,
    /// enforces exact byte limits, and stops early at `</head>` on contiguous chunks without
    /// per-byte async suspension.
    private final class FetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var handlers: [Int: FetchHandler] = [:]

        func register(_ handler: FetchHandler, for task: URLSessionTask) {
            lock.withLock { handlers[task.taskIdentifier] = handler }
        }

        private func handler(for task: URLSessionTask) -> FetchHandler? {
            lock.withLock { handlers[task.taskIdentifier] }
        }

        private func remove(for task: URLSessionTask) -> FetchHandler? {
            lock.withLock { handlers.removeValue(forKey: task.taskIdentifier) }
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let handler = handler(for: task) else {
                completionHandler(nil)
                return
            }
            completionHandler(handler.redirect(request))
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let handler = handler(for: dataTask) else {
                completionHandler(.allow)
                return
            }
            completionHandler(handler.didReceive(response: response))
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            handler(for: dataTask)?.didReceive(chunk: data, task: dataTask)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            remove(for: task)?.didComplete(error: error)
        }
    }

    private final class FetchHandler: @unchecked Sendable {
        private static let headEndMarker: [UInt8] = Array("</head>".utf8)
        private let lock = NSLock()
        private let limit: Int
        private let stopAtHead: Bool
        private var task: URLSessionDataTask?
        private var continuation: CheckedContinuation<(data: Data, final: URL?), any Error>?
        private var cancelled = false
        private var resumed = false
        private var redirects = RedirectCounter()
        private var finalURL: URL?
        private var data = Data()
        private var matched = 0
        private var failure: (any Error)?

        init(limit: Int, stopAtHead: Bool) {
            self.limit = limit
            self.stopAtHead = stopAtHead
        }

        func start(
            task: URLSessionDataTask, delegate: FetchDelegate,
            continuation: CheckedContinuation<(data: Data, final: URL?), any Error>
        ) {
            let shouldStart = lock.withLock { () -> Bool in
                if cancelled { return false }
                self.task = task
                self.continuation = continuation
                return true
            }
            guard shouldStart else {
                continuation.resume(throwing: CancellationError())
                return
            }
            delegate.register(self, for: task)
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

        func redirect(_ request: URLRequest) -> URLRequest? {
            lock.withLock { redirects.allow(request) }
        }

        func didReceive(response: URLResponse) -> URLSession.ResponseDisposition {
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                lock.withLock { failure = BuildError.httpStatus }
                return .cancel
            }
            if http.expectedContentLength > Int64(limit) && !stopAtHead {
                lock.withLock { failure = BuildError.tooLarge }
                return .cancel
            }
            lock.withLock {
                finalURL = http.url
                let hint = http.expectedContentLength > 0 ? Int(http.expectedContentLength) : 64 * 1024
                data.reserveCapacity(min(limit, min(hint, 256 * 1024)))
            }
            return .allow
        }

        func didReceive(chunk: Data, task: URLSessionDataTask) {
            enum Action {
                case keepReading
                case completeEarly(CheckedContinuation<(data: Data, final: URL?), any Error>?, Data, URL?)
                case fail(CheckedContinuation<(data: Data, final: URL?), any Error>?, any Error)
            }
            let action: Action = lock.withLock {
                guard continuation != nil, failure == nil else { return .keepReading }
                if stopAtHead {
                    let remaining = limit - data.count
                    if remaining <= 0 {
                        let c = continuation
                        continuation = nil
                        return .completeEarly(c, data, finalURL)
                    }
                    let take = min(chunk.count, remaining)
                    var endOffset: Int?
                    var m = matched
                    chunk.withUnsafeBytes { raw in
                        let bytes = raw.bindMemory(to: UInt8.self)
                        var idx = 0
                        while idx < take {
                            let b = bytes[idx]
                            let lowered = b >= 65 && b <= 90 ? b + 32 : b
                            if lowered == Self.headEndMarker[m] {
                                m += 1
                                if m == Self.headEndMarker.count {
                                    endOffset = idx + 1
                                    break
                                }
                            } else {
                                m = lowered == Self.headEndMarker[0] ? 1 : 0
                            }
                            idx += 1
                        }
                    }
                    matched = m
                    if let endOffset {
                        data.append(chunk.prefix(endOffset))
                        let c = continuation
                        continuation = nil
                        return .completeEarly(c, data, finalURL)
                    }
                    data.append(take == chunk.count ? chunk : chunk.prefix(take))
                    if data.count >= limit {
                        let c = continuation
                        continuation = nil
                        return .completeEarly(c, data, finalURL)
                    }
                    return .keepReading
                } else {
                    if data.count + chunk.count > limit {
                        failure = BuildError.tooLarge
                        let c = continuation
                        continuation = nil
                        return .fail(c, BuildError.tooLarge)
                    }
                    data.append(chunk)
                    return .keepReading
                }
            }
            switch action {
            case .keepReading:
                break
            case .completeEarly(let c, let result, let url):
                c?.resume(returning: (result, url))
                task.cancel()
            case .fail(let c, let error):
                c?.resume(throwing: error)
                task.cancel()
            }
        }

        func didComplete(error: (any Error)?) {
            let (c, result, url, err) = lock.withLock { () -> (CheckedContinuation<(data: Data, final: URL?), any Error>?, Data, URL?, (any Error)?) in
                defer {
                    continuation = nil
                    self.task = nil
                }
                return (continuation, data, finalURL, failure ?? error)
            }
            guard let c else { return }
            if let err {
                c.resume(throwing: err)
            } else {
                c.resume(returning: (result, url))
            }
        }
    }

    /// A build in progress, shared by the reading task and the deadline.
    private final class BuildBox: @unchecked Sendable {
        private let lock = NSLock()
        private var build: CardBuild
        init(_ build: CardBuild) { self.build = build }
        var value: CardBuild { lock.withLock { build } }
        func update(_ change: (inout CardBuild) -> Void) { lock.withLock { change(&build) } }
    }

    enum BuildError: String, Error {
        case refusedHost, httpStatus, tooLarge, timedOut
    }

    static func ms(since start: ContinuousClock.Instant) -> Double {
        let duration = ContinuousClock.now - start
        return Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }
}
