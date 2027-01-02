// WebKit, so these run on an iOS simulator only
// (`xcodebuild test -scheme PlainKit-Package -destination ... -only-testing:ReaderTests`).
#if os(iOS)
import Foundation
@testable import Reader
import Testing
import WebKit

@MainActor
@Suite(.serialized) struct ReaderExtractorTests {
    let server = FixtureServer()
    let waiter = LoadWaiter()

    private func load(_ name: String) async throws -> WKWebView {
        let webView = try await server.makeWebView()
        try await waiter.load(URLRequest(url: FixtureServer.url(name)), in: webView)
        return webView
    }

    @Test(arguments: FixtureServer.articles)
    func extractsArticles(_ name: String) async throws {
        let webView = try await load(name)
        let extractor = ReaderExtractor()

        let clock = ContinuousClock()
        let start = clock.now
        let article = try #require(try await extractor.article(in: webView))
        let cold = milliseconds(clock.now - start)

        let expected = try FixtureServer.expected(name)
        #expect(article.title == expected.title)
        if let byline = expected.byline {
            #expect(ReaderRenderer.clean(article.byline) == ReaderRenderer.clean(byline))
        }
        #expect(article.textLength > 1_000)
        #expect(article.contentHTML.contains("<p"))
        #expect(!article.contentHTML.contains("<script"))
        #expect(article.url == FixtureServer.url(name))

        // Readability is installed again in the new page.
        let again = try await load(name)
        let warmStart = clock.now
        let second = try await extractor.article(in: again)
        let warm = milliseconds(clock.now - warmStart)
        #expect(second == article.with(url: again.url))

        let elements = try await webView.evaluateJavaScript("document.getElementsByTagName('*').length") as? Int ?? 0
        print("reader.extract \(name): first \(format(cold)), next page \(format(warm)), "
            + "\(elements) elements, \(article.textLength) chars")
    }

    @Test func returnsNilOnANonArticlePage() async throws {
        let webView = try await load(FixtureServer.nonArticle)
        let extractor = ReaderExtractor()
        let clock = ContinuousClock()
        let start = clock.now
        let article = try await extractor.article(in: webView)
        print("reader.extract \(FixtureServer.nonArticle): nil in \(format(milliseconds(clock.now - start)))")
        #expect(article == nil)
    }

    /// Full Readability waits for a request.
    @Test(arguments: FixtureServer.articles + [FixtureServer.nonArticle])
    func reportsAvailabilityWithoutFullReadability(_ name: String) async throws {
        let extractor = ReaderExtractor()
        var reports: [Bool] = []
        extractor.onAvailability = { _, available in reports.append(available) }
        let webView = try await server.makeWebView(extractor: extractor)
        try await waiter.load(URLRequest(url: FixtureServer.url(name)), in: webView)
        // The report is a script message; it can land just after didFinish.
        for _ in 0..<100 where reports.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

        #expect(reports == [name != FixtureServer.nonArticle])
        #expect(extractor.isAvailable(in: webView) == (name != FixtureServer.nonArticle))
        let world = WKContentWorld.world(name: ReaderWorld.contentWorldName)
        let types = try await webView.evaluateJavaScript(
            "typeof isProbablyReaderable + ' ' + typeof Readability", in: nil, contentWorld: world) as? String
        #expect(types == "function undefined")

        guard name != FixtureServer.nonArticle else { return }
        let article = try await extractor.article(in: webView)
        #expect(article != nil)
        #if DEBUG
        #expect(extractor.extractions == 1, "the first read runs Readability")
        #endif
        // Checked by the reads that went to the page, not by their time.
        for _ in 0..<5 {
            let kept = try await extractor.article(in: webView)
            #expect(kept == article)
        }
        #if DEBUG
        #expect(extractor.extractions == 1, "the kept article never goes back to the page")
        #endif
    }

    /// The time limit is a guard against a report that never comes.
    @Test(.timeLimit(.minutes(1)), arguments: [FixtureServer.articles[0], FixtureServer.nonArticle])
    func aPageLoadedBeforeTheCheckReportsOnce(_ name: String) async throws {
        let extractor = ReaderExtractor()
        var reports: [Bool] = []
        let (arrivals, arrival) = AsyncStream<Void>.makeStream()
        var arrived = arrivals.makeAsyncIterator()
        extractor.onAvailability = { _, available in
            reports.append(available)
            arrival.yield()
        }
        let webView = try await server.makeWebView()
        try await waiter.load(URLRequest(url: FixtureServer.url(name)), in: webView)
        try await extractor.install(in: webView.configuration.userContentController)
        #expect(extractor.isAvailable(in: webView) == nil)

        extractor.checkLoadedPage(in: webView)
        extractor.checkLoadedPage(in: webView)
        await arrived.next(isolation: #isolation)
        // The page answers in order, so a second report would be in by now.
        _ = try await webView.evaluateJavaScript("1")
        #expect(reports == [name != FixtureServer.nonArticle])

        // Its next page reports by itself.
        try await waiter.load(URLRequest(url: FixtureServer.url(name)), in: webView)
        await arrived.next(isolation: #isolation)
        extractor.checkLoadedPage(in: webView)
        _ = try await webView.evaluateJavaScript("1")
        #expect(reports.count == 2)
    }

    /// Readability is not a sanitizer.
    @Test func stripsActiveMarkup() async throws {
        let webView = try await load("hostile")
        let article = try #require(try await ReaderExtractor().article(in: webView))
        let html = article.contentHTML.lowercased()
        for banned in ["<meta", "<base", "<iframe", "<object", "<embed", "<form", "<input", "<button",
                       "<animate", "<foreignobject", "onerror", "style=", "javascript:", "formaction"] {
            #expect(!html.contains(banned), "\(banned) survived")
        }
        #expect(html.contains("https://example.com/ok"))
        #expect(html.contains("data:image/png"))
        #expect(html.contains("after the trap"))
        #expect(!html.contains(">#</a>"))
    }

    /// The window between a reload's commit and its document end.
    @Test func keptArticleNeedsTheSameDocument() async throws {
        let extractor = ReaderExtractor()
        let webView = try await load("lamp-blog")
        let first = try #require(try await extractor.article(in: webView))
        server.replacements["lamp-blog"] = "harbor-news"
        try await waiter.run(in: webView) { webView.reload() }
        let reloaded = try await extractor.article(in: webView)
        #expect(reloaded?.title == (try FixtureServer.expected("harbor-news").title))
        #expect(reloaded?.title != first.title)
    }

    @Test func reloadDropsTheKeptArticle() async throws {
        let extractor = ReaderExtractor()
        var reports = 0
        extractor.onAvailability = { _, _ in reports += 1 }
        let webView = try await server.makeWebView(extractor: extractor)
        try await waiter.load(URLRequest(url: FixtureServer.url("lamp-blog")), in: webView)
        for _ in 0..<100 where reports == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let first = try #require(try await extractor.article(in: webView))

        #expect(try await extractor.article(in: webView) == first)

        server.replacements["lamp-blog"] = "harbor-news"
        try await waiter.run(in: webView) { webView.reload() }
        for _ in 0..<100 where reports < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reports == 2)
        #expect(webView.url == FixtureServer.url("lamp-blog"))
        let reloaded = try await extractor.article(in: webView)
        let expected = try FixtureServer.expected("harbor-news").title
        #expect(reloaded?.title == expected)
        #expect(reloaded?.title != first.title)
    }

    /// No navigation, same address.
    @Test func aPageChangedInPlaceIsReadAgain() async throws {
        let extractor = ReaderExtractor()
        let webView = try await load("lamp-blog")
        let first = try #require(try await extractor.article(in: webView))
        #expect(try await extractor.article(in: webView) == first, "unchanged: the kept article")
        let added = "This paragraph was added by the page itself after the reader first read the article."
        _ = try await webView.evaluateJavaScript("""
            (() => { const p = document.createElement('p'); p.textContent = '\(added)';
              const ps = document.querySelectorAll('p'); ps[Math.floor(ps.length / 2)].parentElement.appendChild(p); return true; })()
            """)
        let changed = try #require(try await extractor.article(in: webView))
        #expect(changed.contentHTML.contains(added), "the article as the page shows it now")
        #if DEBUG
        #expect(extractor.extractions == 2)
        #endif
        #expect(try await extractor.article(in: webView) == changed, "unchanged again: kept")
        #if DEBUG
        #expect(extractor.extractions == 2)
        #endif
    }

    @Test func summaryTextKeepsDivProseAndSkipsScripts() async throws {
        // With the readerable check in the page, as in the app's web views.
        let webView = try await server.makeWebView(extractor: ReaderExtractor())
        let html = """
            <html lang=en><head><title>Notes</title></head><body>
            <nav>Home About</nav>
            <div>Prose the page keeps in a div, with no paragraph around it.</div>
            <p>A paragraph after it.</p>
            <script>var leaked = "SCRIPT TEXT";</script>
            </body></html>
            """
        try await waiter.run(in: webView) { webView.loadHTMLString(html, baseURL: nil) }
        let text = try #require(try await ReaderExtractor.text(in: webView, limit: 4_000))
        #expect(!text.isArticle)
        #expect(text.text.contains("Prose the page keeps in a div"))
        #expect(text.text.contains("A paragraph after it."))
        #expect(!text.text.contains("Home About"), "navigation is left out")
        #expect(!text.text.contains("SCRIPT TEXT"))

        let bare = "<html><body><div>Only a div holds this text.</div><script>var x = 'SCRIPT TEXT';</script></body></html>"
        try await waiter.run(in: webView) { webView.loadHTMLString(bare, baseURL: nil) }
        let other = try #require(try await ReaderExtractor.text(in: webView, limit: 4_000))
        #expect(other.text == "Only a div holds this text.")
    }

    /// A "Boats & Tides —" kicker and a bold deck sit before the article; left in the body they read
    /// as two extra headings.
    @Test func takesTheKickerAndDeckOutOfTheBody() async throws {
        let article = try #require(try await ReaderExtractor().article(in: try await load("harbor-news")))
        #expect(article.eyebrow == "Boats & Tides")
        #expect(article.dek == "Three-year-old part lets a single knock stop a whole morning of crossings.")
        #expect(!article.contentHTML.contains("Boats &amp; Tides"), "the kicker left the body")
        #expect(!article.contentHTML.contains("Three-year-old part lets"), "the deck left the body")
        #expect(article.contentHTML.contains("<p"), "the body keeps its paragraphs")
        for name in ["lamp-blog", "sorting-blog", "field-wiki"] {
            let other = try #require(try await ReaderExtractor().article(in: try await load(name)))
            #expect(other.eyebrow == nil, "\(name): \(other.eyebrow ?? "")")
            #expect(other.dek == nil, "\(name): \(other.dek ?? "")")
        }
    }

    @Test func runsOutsideThePageWorld() async throws {
        let webView = try await load("lamp-blog")
        let extractor = ReaderExtractor()
        _ = try await extractor.article(in: webView)

        let inPage = try await webView.evaluateJavaScript(
            "typeof Readability + ' ' + typeof isProbablyReaderable") as? String
        #expect(inPage == "undefined undefined")
        let inReader = try await webView.evaluateJavaScript(
            "typeof Readability", in: nil, contentWorld: .world(name: ReaderWorld.contentWorldName)) as? String
        #expect(inReader == "function")
    }

    @Test func ignoresPageTampering() async throws {
        let webView = try await load("lamp-blog")
        _ = try await webView.evaluateJavaScript(
            "window.Readability = function() { throw 1 }; window.isProbablyReaderable = () => false; true")
        let article = try await ReaderExtractor().article(in: webView)
        #expect(article != nil)
    }
}

extension ReaderArticle {
    func with(url: URL?) -> ReaderArticle {
        var copy = self
        copy.url = url
        return copy
    }
}
#endif
