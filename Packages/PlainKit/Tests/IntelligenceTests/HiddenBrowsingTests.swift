#if canImport(UIKit)
@testable import BrowserCore
import Foundation
@testable import Intelligence
import Reader
import Testing
import WebEngine
import WebKit

/// Browse for Me's hidden views against saved pages from a local server: the results page's
/// organic links (a saved DuckDuckGo lite page), the challenge page, an article read with its
/// JavaScript off, and that nothing is left behind: no view, no cookie in the tabs' store.
@MainActor @Suite(.serialized) struct HiddenBrowsingTests {
    nonisolated static func fixture(_ name: String) -> Data {
        let url = Bundle.module.url(forResource: name, withExtension: "html", subdirectory: "Fixtures")!
        return try! Data(contentsOf: url)
    }

    nonisolated static let route: @Sendable (TestServer.Request) -> TestServer.Response = { request in
        switch request.path {
        case "/lite": .data(fixture("ddg-lite"), type: "text/html; charset=utf-8")
        case "/challenge": .data(fixture("challenge"), type: "text/html; charset=utf-8")
        case "/article":
            .data(fixture("article"), type: "text/html; charset=utf-8", headers: ["Set-Cookie": "session=abc; Path=/"])
        case "/file.pdf": .data(Data("%PDF-1.4".utf8), type: "application/pdf")
        case "/slow":
            {
                // Answers when the test lets it (20 s at most, so a failed test frees the server).
                slowPage.waitForRelease()
                return .html("<p>late</p>")
            }()
        default: .notFound
        }
    }

    /// `/slow`'s answer, released by the test.
    nonisolated static let slowPage = SlowPage()

    /// The slow page's answer: the test releases it, or it comes by itself after 20 s (so a read
    /// that waits for the page can't hang the test), and `answers` counts the answers given.
    nonisolated final class SlowPage: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var _answers = 0
        var answers: Int { lock.withLock { _answers } }
        func waitForRelease() {
            _ = semaphore.wait(timeout: .now() + 20)
            lock.withLock { _answers += 1 }
        }
        func release() { semaphore.signal() }
    }

    let server: TestServer
    let pool: WebViewPool
    let tabsStore: WKWebsiteDataStore

    init() async throws {
        server = try await TestServer(route: Self.route)
        // A local, not the property: the pool takes its store as an escaping autoclosure (made on
        // first use), which can't capture this struct's `self` from its initializer.
        let store = WKWebsiteDataStore.nonPersistent()
        tabsStore = store
        pool = WebViewPool(dataStore: store)
    }

    func litePage() -> BrowseForMe.ResultsPage {
        var page = BrowseForMe.resultsPages(for: "webkit performance", engine: .duckDuckGo)[0]
        page.url = server.url("/lite")
        return page
    }

    @Test func theLitePagesOrganicResultsInOrder() async throws {
        let browsing = HiddenBrowsing(pool: pool)
        let page = litePage()
        let links = try await browsing.links(on: page)
        #expect(pool.hiddenWebViewCount == 0)
        // Both sponsored rows are marked; the y.js link is an ad either way.
        #expect(links.filter(\.isAd).map(\.title) == ["Sponsored: Fast Shoes", "Shoes on sale"])
        let results = BrowseForMe.organicResults(links, engineHosts: page.engineHosts, limit: 20)
        #expect(results.count >= 5)
        #expect(results.first?.url.absoluteString == "https://webkit.org/performance/")
        #expect(results.first?.title == "Performance Testing - WebKit")
        #expect(!results.contains { $0.url.host() == "shoes.example" })
        // One page per site.
        #expect(Set(results.map { BrowseForMe.siteName($0.url) }).count == results.count)
    }

    @Test func aChallengePageIsNotResults() async throws {
        let browsing = HiddenBrowsing(pool: pool)
        var page = litePage()
        page.url = server.url("/challenge")
        await #expect(throws: BrowseReadError.blocked) { try await browsing.links(on: page) }
        #expect(pool.hiddenWebViewCount == 0)
    }

    @Test func anArticleIsReadWithItsScriptsOff() async throws {
        let browsing = HiddenBrowsing(pool: pool)
        let text = try #require(try await browsing.text(of: server.url("/article")))
        #expect(text.isArticle)
        #expect(text.title.contains("How tides work"))
        #expect(text.text.contains("Tides rise and fall twice a day"))
        #expect(text.text.contains("number 29"))
        #expect(!text.text.contains("Subscribe"))
        #expect(!text.text.contains("Copyright"))
        #expect(text.text.count >= FixedChoices.browseMinimumText)
        #expect(pool.hiddenWebViewCount == 0)
        // The page's cookie never reached the tabs' store.
        let cookies = await tabsStore.httpCookieStore.allCookies()
        #expect(cookies.isEmpty)
    }

    @Test func notAPageIsSkipped() async throws {
        let browsing = HiddenBrowsing(pool: pool)
        await #expect(throws: (any Error).self) { try await browsing.text(of: server.url("/file.pdf")) }
        #expect(pool.hiddenWebViewCount == 0)
    }

    /// The page answers only when the test lets it, after the read: a read that returns while the
    /// page still hasn't answered returned on the cancel, not on the page (no wall clock; a read
    /// that waited for the page hits the time limit).
    @Test(.timeLimit(.minutes(1))) func cancellingAReadReturnsAtOnceAndReleasesTheView() async throws {
        let browsing = HiddenBrowsing(pool: pool)
        let url = server.url("/slow")
        let answersBefore = Self.slowPage.answers
        let read = Task { try await browsing.text(of: url) }
        // Wait for the read to make its hidden view (polled, up to 5 s), not a fixed time.
        for _ in 0..<500 where pool.hiddenWebViewCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(pool.hiddenWebViewCount == 1)
        read.cancel()
        _ = try? await read.value
        #expect(Self.slowPage.answers == answersBefore, "the read returned before the page answered")
        #expect(pool.hiddenWebViewCount == 0)
        Self.slowPage.release()
    }

    @Test func aWholeRunAgainstTheSavedPagesLeavesNothing() async throws {
        let browsing = HiddenBrowsing(pool: pool)
        let page = litePage()
        let links = try await browsing.links(on: page)
        // The saved results point at the real web; read the article fixture in their place.
        let results = BrowseForMe.organicResults(links, engineHosts: page.engineHosts)
        try #require(results.count >= 3)
        // Three at once, as a run reads them.
        let url = server.url("/article")
        async let first = browsing.text(of: url)
        async let second = browsing.text(of: url)
        async let third = browsing.text(of: url)
        let texts = try await [first, second, third]
        #expect(texts.compactMap { $0 }.count == 3)
        #expect(pool.hiddenWebViewCount == 0)
    }
}
#endif
