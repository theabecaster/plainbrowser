#if DEBUG
import BrowserCore
import CoreGraphics
import Foundation
import ImageIO
@testable import Messages
import Testing
import UniformTypeIdentifiers

/// Answers the card builder's requests from saved pages: no request leaves the test.
class SavedPages: URLProtocol, @unchecked Sendable {
    struct Answer: Sendable {
        var status = 200
        var body = Data()
        var redirect: String?
        var delay: Duration = .zero
    }

    final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String: Answer] = [:]
        private var asked: [URL] = []
        private var cookies = 0

        var requestsWithCookies: Int { lock.withLock { cookies } }
        var requested: [URL] { lock.withLock { asked } }
        var requestedHosts: Set<String> { Set(requested.compactMap { $0.host() }) }

        func serve(_ routes: [String: Answer]) {
            lock.withLock {
                answers = routes
                asked = []
            }
        }

        func answer(for url: URL, key: String, hadCookie: Bool) -> Answer? {
            lock.withLock {
                asked.append(url)
                if hadCookie { cookies += 1 }
                return answers[key]
            }
        }
    }

    private static let defaultStore = Store()
    class var store: Store { defaultStore }

    /// Requests that carried a `Cookie` header, ever.
    class var requestsWithCookies: Int { self.store.requestsWithCookies }

    /// Sets what each address (without its query) answers, and forgets what was asked.
    class func serve(_ routes: [String: Answer]) { self.store.serve(routes) }

    class var requested: [URL] { self.store.requested }
    class var requestedHosts: Set<String> { self.store.requestedHosts }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        var key = URLComponents(url: url, resolvingAgainstBaseURL: false)
        key?.query = nil
        // The fetch never carries cookies (docs/research/post-previews.md, privacy).
        let hadCookie = request.value(forHTTPHeaderField: "Cookie") != nil
        let answer = type(of: self).store.answer(for: url, key: key?.string ?? "", hadCookie: hadCookie)
        Task {
            guard let answer else {
                self.client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocolDidFinishLoading(self)
                return
            }
            try? await Task.sleep(for: answer.delay)
            if let redirect = answer.redirect, let target = URL(string: redirect) {
                let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": redirect])!
                self.client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: nil)!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: answer.body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

/// The card builder against each platform's saved answers (docs/research/post-previews.md):
/// which addresses it asks, what card comes back, and what it never asks.
@Suite(.serialized) struct CardBuilderPlatformTests {
    /// What is read, not how fast: the production budget (`LinkFetchRules.totalSeconds`, 8 s) ran
    /// out in full test runs on loaded Macs (a reel's build took 11.8 s, its picture never asked).
    /// The budget itself is tested where a build must stop (`within:` below, `CardBuilderTests`).
    static let budget: Double = 60

    static func fixture(_ name: String) throws -> Data {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "BrowserCoreTests/Fixtures/PostPreviews")
        return try Data(contentsOf: folder.appending(path: name))
    }

    static func picture(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.9, green: 0.5, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return out as Data
    }

    static let reelPicture = "https://scontent-mia5-2.cdninstagram.com/v/t51.75761-15/470283333_18283488925245451_6045712009972665219_n.jpg"

    @Test func anInstagramShareLinkBuildsTheReelsCard() async throws {
        SavedPages.serve([
            "https://www.instagram.com/share/reel/BAJfQmVdTz": .init(body: try Self.fixture("instagram-reel.html")),
            Self.reelPicture: .init(body: try Self.picture(width: 360, height: 640)),
        ])
        let texts = Texts()
        let build = await CardBuilder(protocols: [SavedPages.self], budgetSeconds: Self.budget).build(URL(string: "https://www.instagram.com/share/reel/BAJfQmVdTz")!) {
            texts.add($0.card)
        }
        #expect(build.source == "opengraph" && build.failure == nil && build.pictureFailure == nil)
        #expect(build.card.platform == .instagram && build.card.isVideo)
        #expect(build.card.url.absoluteString == "https://www.instagram.com/reel/DDmBy_zRria/")
        #expect(build.card.authorName == "SunshineNate" && build.card.handle == "sunshinenateastro")
        #expect(build.card.imageData != nil && build.card.imageAspect == 9.0 / 16.0)
        // The text was ready before the picture, already as the reel's card.
        #expect(texts.all.first?.platform == .instagram && texts.all.first?.imageData == nil)
        // Only the link's own site and the picture it named were asked.
        #expect(SavedPages.requestedHosts == ["www.instagram.com", "scontent-mia5-2.cdninstagram.com"])
        #expect(SavedPages.requestsWithCookies == 0)
        // What the message carries: the canonical address, never the share link.
        let wire = MessageCard(build.card)
        #expect(wire.url == build.card.url && wire.authorName == "SunshineNate" && wire.isVideo && wire.imageAspect == 9.0 / 16.0)
    }

    @Test func aTikTokShortLinkIsTheVideoItLeadsTo() async throws {
        SavedPages.serve([
            "https://vm.tiktok.com/ZMabc123/": .init(redirect: "https://www.tiktok.com/@nba/video/7255379108241198378?_r=1"),
            "https://www.tiktok.com/@nba/video/7255379108241198378": .init(body: try Self.fixture("tiktok-video.html")),
        ])
        let build = await CardBuilder(protocols: [SavedPages.self], budgetSeconds: Self.budget).build(URL(string: "https://vm.tiktok.com/ZMabc123/")!)
        #expect(build.card.platform == .tiktok && build.card.handle == "nba" && build.card.isVideo)
        #expect(build.card.url.absoluteString == "https://www.tiktok.com/@nba/video/7255379108241198378")
        #expect(build.card.title == nil && build.card.imageData == nil)
    }

    @Test func aLoginPageIsNeverReadIntoTheCard() async throws {
        SavedPages.serve([
            // A video's card reads its canonical address, `/watch/?v=<id>` (Post View's recognizer,
            // 2026-12-08); routes match without the query.
            "https://www.facebook.com/watch/": .init(redirect: "https://m.facebook.com/login/?next=x"),
            "https://m.facebook.com/login/": .init(body: try Self.fixture("facebook-login.html")),
        ])
        let build = await CardBuilder(protocols: [SavedPages.self], budgetSeconds: Self.budget).build(URL(string: "https://www.facebook.com/NASA/videos/10155497958441772/")!)
        #expect(build.source == "wall" && build.card.isFallback && build.card.site?.key == .facebook)
        #expect(build.card.url.absoluteString == "https://www.facebook.com/watch/?v=10155497958441772" && build.card.isVideo)
        // What the sharing app handed over still makes a card of it.
        let shared = await MessagesService.shareCard(
            .init(url: build.card.url, title: "NASA | Launch day", text: nil, picture: try Self.picture(width: 640, height: 360)),
            builder: CardBuilder(protocols: [SavedPages.self], budgetSeconds: Self.budget)
        )
        #expect(shared?.card.title == "NASA | Launch day" && shared?.image != nil)
        #expect(abs((shared?.card.imageAspect ?? 0) - 16.0 / 9.0) < 0.01)
    }

    @Test func redditIsReadFromItsOEmbedOnly() async throws {
        let post = "https://www.reddit.com/r/thespikegame/comments/1h8z1kd/enough_setters/"
        SavedPages.serve(["https://www.reddit.com/oembed": .init(body: try Self.fixture("reddit-post.oembed.json"))])
        let build = await CardBuilder(protocols: [SavedPages.self], budgetSeconds: Self.budget).build(URL(string: post)!)
        #expect(build.source == "oembed" && build.card.title == "ENOUGH SETTERS!?!?" && build.card.authorName == "r/thespikegame")
        #expect(SavedPages.requested.map(\.path) == ["/oembed"])

        // Its short link ends on the post; the check page there is not read, the oEmbed is.
        SavedPages.serve([
            "https://redd.it/1h8z1kd": .init(redirect: post),
            post: .init(body: try Self.fixture("reddit-botcheck.html")),
            "https://www.reddit.com/oembed": .init(body: try Self.fixture("reddit-post.oembed.json")),
        ])
        let short = await CardBuilder(protocols: [SavedPages.self], budgetSeconds: Self.budget).build(URL(string: "https://redd.it/1h8z1kd")!)
        #expect(short.card.title == "ENOUGH SETTERS!?!?" && short.card.authorName == "r/thespikegame" && short.card.site?.key == .reddit)
    }

    @Test func xIsReadFromItsPageAndElseItsOEmbed() async throws {
        let post = "https://x.com/NASA/status/1383221042504638464"
        SavedPages.serve([
            post: .init(body: try Self.fixture("x-post.html")),
            "https://pbs.twimg.com/media/EzIwNPpVoAkRZAQ": .init(body: try Self.picture(width: 1024, height: 576)),
        ])
        let page = await CardBuilder(protocols: [SavedPages.self], budgetSeconds: Self.budget).build(URL(string: post)!)
        #expect(page.source == "opengraph" && page.card.authorName == "NASA" && page.card.imageData != nil)
        #expect(page.card.caption?.hasPrefix("Encouraging news") == true)

        SavedPages.serve([
            post: .init(body: Data("<html><head><title>X</title></head></html>".utf8)),
            "https://publish.x.com/oembed": .init(body: try Self.fixture("x-post.oembed.json")),
        ])
        let oembed = await CardBuilder(protocols: [SavedPages.self], budgetSeconds: Self.budget).build(URL(string: post)!)
        #expect(oembed.source == "oembed" && oembed.card.authorName == "NASA" && oembed.card.imageData == nil)
        #expect(oembed.card.caption?.hasPrefix("Encouraging news") == true)
    }

    @Test func aYouTubeShortsPictureIsTall() async throws {
        SavedPages.serve([
            "https://www.youtube.com/oembed": .init(body: try Self.fixture("youtube-short.oembed.json")),
            "https://i.ytimg.com/vi/tPEE9ZwTmy0/hqdefault.jpg": .init(body: try Self.picture(width: 480, height: 360)),
        ])
        let build = await CardBuilder(protocols: [SavedPages.self], budgetSeconds: Self.budget).build(URL(string: "https://youtube.com/shorts/tPEE9ZwTmy0?si=x")!)
        #expect(build.card.platform == .youtube && build.card.isVideo && build.card.imageData != nil)
        // The card shows the middle of YouTube's 4:3 picture at the Short's own shape.
        #expect(build.card.imageAspect == 9.0 / 16.0)
        #expect(build.card.title == "Shortest Video on Youtube")
    }

    @Test func aSlowSiteNeverHoldsASharedLinkPastItsWait() async throws {
        SavedPages.serve(["https://slow.example.com/post": .init(body: try Self.fixture("article.html"), delay: .seconds(3))])
        let start = ContinuousClock.now
        let shared = await MessagesService.shareCard(
            .init(url: URL(string: "https://slow.example.com/post"), title: "A slow page", text: nil),
            builder: CardBuilder(protocols: [SavedPages.self], budgetSeconds: Self.budget), within: 0.3
        )
        #expect(ContinuousClock.now - start < .seconds(2))
        // It goes with what the sharing app gave.
        #expect(shared?.card.title == "A slow page" && shared?.image == nil && shared?.card.imageAspect == nil)
    }

    final class Texts: @unchecked Sendable {
        private let lock = NSLock()
        private var cards: [PostCard] = []
        func add(_ card: PostCard) { lock.withLock { cards.append(card) } }
        var all: [PostCard] { lock.withLock { cards } }
    }
}
#endif
