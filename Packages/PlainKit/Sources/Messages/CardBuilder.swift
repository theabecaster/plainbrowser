#if DEBUG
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
    public var totalMs: Double
    /// Where it read the card from: "oembed", "opengraph", or "none".
    public var source: String
    /// Why something was not read, when it was not.
    public var failure: String?
}

/// Builds a card for a pasted or shared link (§6, step 2 and 3): one fetch on an ephemeral
/// session (no cookies, no cache), then the image. Runs off the main thread throughout.
public final class CardBuilder: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let session: URLSession
    /// Instagram serves Open Graph to a phone browser logged out.
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    public override init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = LinkFetchRules.totalSeconds
        configuration.timeoutIntervalForResource = LinkFetchRules.totalSeconds
        configuration.httpAdditionalHeaders = ["User-Agent": Self.userAgent, "Accept-Language": "en"]
        session = URLSession(configuration: configuration)
        super.init()
    }

    deinit { session.invalidateAndCancel() }

    /// Builds `url`'s card within `LinkFetchRules.totalSeconds`; on any failure the fallback card.
    /// Signposts: `proof.cardBuild` for the whole build, `proof.cardFetch`, `proof.cardParse` and
    /// `proof.cardImage` for its phases.
    @concurrent
    public func build(_ url: URL) async -> CardBuild {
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
        let deadline = start + .seconds(LinkFetchRules.totalSeconds)
        // What has been read so far: kept when the deadline cuts the build short.
        let box = BuildBox(build)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [self] in
                    try await read(target, link: link, into: box, deadline: deadline)
                }
                group.addTask {
                    try await Task.sleep(until: deadline, clock: .continuous)
                    throw BuildError.timedOut
                }
                try await group.next()
                group.cancelAll()
            }
        } catch {
            box.update { $0.failure = (error as? BuildError)?.rawValue ?? String(describing: type(of: error)) }
        }
        var result = box.value
        result.totalMs = Self.ms(since: start)
        return result
    }

    private func read(
        _ url: URL, link: SocialLink?, into box: BuildBox, deadline: ContinuousClock.Instant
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
        if let link, let endpoint = OEmbed.endpoint(for: link) {
            let data = try await fetch(endpoint, limit: 512 * 1024, stopAtHead: false)
            let fetchMs = Self.ms(since: fetchStart)
            endPhase()
            endPhase = phase(Signposts.proofCardParse)
            let parseStart = ContinuousClock.now
            let oembed = try JSONDecoder().decode(OEmbed.self, from: data)
            imageURL = oembed.thumbnailURL.flatMap(URL.init(string:))
            let parseMs = Self.ms(since: parseStart)
            box.update { build in
                build.fetchMs = fetchMs
                build.card.authorName = CardText.clean(oembed.authorName, limit: 80)
                if link.platform == .x {
                    build.card.caption = CardText.clean(oembed.postText, limit: 400)
                } else {
                    build.card.title = CardText.clean(oembed.title, limit: 200)
                }
                if link.platform == .youtube { build.card.isVideo = true }
                build.source = "oembed"
                build.parseMs = parseMs
            }
            endPhase()
        } else {
            let data = try await fetch(url, limit: LinkFetchRules.pageBytes, stopAtHead: true)
            let fetchMs = Self.ms(since: fetchStart)
            endPhase()
            endPhase = phase(Signposts.proofCardParse)
            let parseStart = ContinuousClock.now
            let tags = OpenGraph.parse(String(decoding: data, as: UTF8.self))
            imageURL = OpenGraph.imageURL(tags)
            let parseMs = Self.ms(since: parseStart)
            box.update { build in
                build.fetchMs = fetchMs
                build.card.apply(openGraph: tags, link: link)
                build.source = tags.isEmpty ? "none" : "opengraph"
                build.parseMs = parseMs
            }
            endPhase()
        }
        try Task.checkCancellation()
        if let imageURL, LinkFetchRules.isAllowed(imageURL), ContinuousClock.now < deadline {
            endPhase = phase(Signposts.proofCardImage)
            let imageStart = ContinuousClock.now
            let data = try await fetch(imageURL, limit: LinkFetchRules.imageBytes, stopAtHead: false)
            // The decode cannot be interrupted: it starts only with time left (a 2400 px
            // thumbnail takes tens of milliseconds).
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw BuildError.timedOut }
            let thumbnail = Self.thumbnail(data)
            let imageMs = Self.ms(since: imageStart)
            box.update { build in
                if let (jpeg, aspect) = thumbnail {
                    build.card.imageData = jpeg
                    build.card.imageAspect = aspect
                }
                build.imageMs = imageMs
            }
            endPhase()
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
            let (data, response) = try await session.data(from: endpoint, delegate: self)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let error = (json?["error"] as? [String: Any])?["message"] as? String
            return FacebookCheck(status: status, ms: Self.ms(since: start), hasHTML: json?["html"] is String, error: error)
        } catch {
            return FacebookCheck(status: 0, ms: Self.ms(since: start), hasHTML: false, error: error.localizedDescription)
        }
    }

    /// GETs `url` (redirects re-checked by the delegate), reading at most `limit` bytes, or up to
    /// the end of `<head>` when `stopAtHead`.
    private func fetch(_ url: URL, limit: Int, stopAtHead: Bool) async throws -> Data {
        guard LinkFetchRules.isAllowed(url) else { throw BuildError.refusedHost }
        let (bytes, response) = try await session.bytes(from: url, delegate: self)
        // Every way out stops the transfer: what is not read is not downloaded.
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw BuildError.httpStatus
        }
        if http.expectedContentLength > Int64(limit) && !stopAtHead { throw BuildError.tooLarge }
        var data = Data()
        data.reserveCapacity(min(limit, 256 * 1024))
        let marker = Array("</head>".utf8)
        var matched = 0
        for try await byte in bytes {
            data.append(byte)
            if stopAtHead {
                let lowered = byte >= 65 && byte <= 90 ? byte + 32 : byte
                matched = lowered == marker[matched] ? matched + 1 : (lowered == marker[0] ? 1 : 0)
                if matched == marker.count { break }
            }
            if data.count >= limit {
                if stopAtHead { break }
                throw BuildError.tooLarge
            }
        }
        return data
    }

    /// The image decoded through ImageIO only, as a thumbnail of at most 2400 px, after checking
    /// the declared size, then re-encoded as JPEG. Nil for anything that is not a sane image.
    static func thumbnail(_ data: Data) -> (Data, Double)? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width * height <= LinkFetchRules.maxDeclaredPixels else { return nil }
        let thumbOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: LinkFetchRules.imagePixels,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (out as Data, Double(image.width) / Double(image.height))
    }

    // MARK: URLSessionTaskDelegate

    /// Each redirect is re-checked; the sixth is refused.
    public func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let url = request.url, LinkFetchRules.isAllowed(url), redirectCount(for: task) < LinkFetchRules.maxRedirects else {
            return nil
        }
        noteRedirect(for: task)
        return request
    }

    private let redirectLock = NSLock()
    private var redirects: [Int: Int] = [:]

    private func redirectCount(for task: URLSessionTask) -> Int {
        redirectLock.withLock { redirects[task.taskIdentifier] ?? 0 }
    }

    private func noteRedirect(for task: URLSessionTask) {
        redirectLock.withLock { redirects[task.taskIdentifier, default: 0] += 1 }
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
#endif
