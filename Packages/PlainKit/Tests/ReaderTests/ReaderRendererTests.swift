// The reader page: template, escaping, and loading from the plain-reader scheme. Screenshots
// are written when READER_SHOTS_DIR is set (pass it to xcodebuild as TEST_RUNNER_READER_SHOTS_DIR).
#if os(iOS)
import Foundation
@testable import Reader
import Testing
import WebKit

@MainActor
@Suite(.serialized) struct ReaderRendererTests {
    let server = FixtureServer()
    let waiter = LoadWaiter()

    @Test func escapesTextAndKeepsContent() async throws {
        let article = ReaderArticle(
            title: "Fish & <Chips> {{content}}",
            byline: "  By\n   Ana \"A\" Ruiz ",
            siteName: "The <Site>",
            contentHTML: "<p>Body {{title}}</p>",
            textLength: 9,
            lang: "en\" onload=\"x",
            dir: "RTL",
            url: URL(string: "https://www.example.com/a")
        )
        let page = try await ReaderRenderer().page(for: article)
        #expect(page.contains("<h1>Fish &amp; &lt;Chips&gt; {{content}}</h1>"))
        #expect(page.contains(#"<span class="site" translate="no">The &lt;Site&gt;</span> · By Ana &quot;A&quot; Ruiz"#))
        #expect(page.contains("<p>Body {{title}}</p>"))
        #expect(page.contains(#"<html lang="" dir="rtl" class="">"#))
        #expect(page.contains("Content-Security-Policy"))
    }

    @Test func fallsBackToTheHostAndDropsADuplicateByline() async throws {
        let article = ReaderArticle(
            title: "T", byline: "example.com", contentHTML: "<p>x</p>", textLength: 1,
            url: URL(string: "https://www.example.com/a"))
        let page = try await ReaderRenderer().page(for: article)
        #expect(page.contains(#"<p class="meta"><span class="site" translate="no">example.com</span></p>"#))
    }

    /// The page and its stylesheet load from the scheme handler, with page JavaScript off.
    @Test func loadsFromTheSchemeWithoutTheNetwork() async throws {
        let article = try #require(try await extract("v8-blog"))
        let (webView, handler) = readerWebView(width: 402, height: 874)

        let clock = ContinuousClock()
        let start = clock.now
        try await waiter.run(in: webView) { try await handler.show(article, in: webView) }
        let first = milliseconds(clock.now - start)
        let again = clock.now
        try await waiter.run(in: webView) { try await handler.show(article, in: webView) }
        print("reader.show v8-blog: first (new web content process) \(format(first)), "
            + "next \(format(milliseconds(clock.now - again)))")

        #expect(webView.url?.scheme == ReaderRenderer.scheme)
        let checks = try await webView.evaluateJavaScript("""
            [document.title,
             getComputedStyle(document.querySelector('article')).maxWidth,
             document.querySelectorAll('pre').length,
             document.styleSheets.length]
            """) as? [Any] ?? []
        #expect(checks.first as? String == article.title)
        #expect((checks[1] as? String)?.hasSuffix("px") == true, "stylesheet applied: \(checks)")
        #expect((checks[2] as? Int ?? 0) > 0)
        #expect(checks[3] as? Int == 1)
        #expect(!webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)

        // The paper tile comes from the scheme too, at 256 px, and sits under the page.
        let paper = try await webView.callAsyncJavaScript("""
            const image = new Image();
            image.src = 'plain-reader://reader/paper-day.png';
            await image.decode();
            return [image.naturalWidth, getComputedStyle(document.documentElement).backgroundImage];
            """, contentWorld: .page) as? [Any] ?? []
        #expect(paper.first as? Int == 256, "paper tile: \(paper)")
        #expect((paper.last as? String)?.contains("paper-") == true, "paper under the page: \(paper)")
    }

    /// A cancelled show loads nothing; the next one loads.
    @Test func cancelledShowLoadsNothing() async throws {
        let (webView, handler) = readerWebView(width: 402, height: 874)
        let older = ReaderArticle(title: "Older", contentHTML: "<p>old</p>", textLength: 3)
        let newer = ReaderArticle(title: "Newer", contentHTML: "<p>new</p>", textLength: 3)
        let cancelled = Task { try await handler.show(older, in: webView) }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(webView.url == nil)

        try await waiter.run(in: webView) { try await handler.show(newer, in: webView) }
        #expect(try await webView.evaluateJavaScript("document.title") as? String == "Newer")
    }

    /// An older show that finishes after a newer one loads nothing: the newer page stays.
    @Test func anOlderShowThatFinishesLateLoadsNothing() async throws {
        let (webView, handler) = readerWebView(width: 402, height: 874)
        let older = ReaderArticle(title: "Older", contentHTML: "<p>old</p>", textLength: 3)
        let newer = ReaderArticle(title: "Newer", contentHTML: "<p>new</p>", textLength: 3)
        handler.delayBeforeLoad = { $0.title == "Older" ? .milliseconds(400) : nil }
        let late = Task { try await handler.show(older, in: webView) }
        // Let the older show begin rendering before the newer one starts.
        try await Task.sleep(for: .milliseconds(50))
        try await waiter.run(in: webView) { try await handler.show(newer, in: webView) }
        #expect(try await webView.evaluateJavaScript("document.title") as? String == "Newer")
        await #expect(throws: CancellationError.self) { try await late.value }
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await webView.evaluateJavaScript("document.title") as? String == "Newer", "the late show loaded nothing")
    }

    /// The eyebrow sits over the title and the dek under it, escaped like every text value.
    @Test func rendersTheEyebrowAndDekInTheHeader() async throws {
        let article = ReaderArticle(
            title: "T", contentHTML: "<p>x</p>", textLength: 1, eyebrow: "Biz & IT", dek: "A <short> summary.")
        let page = try await ReaderRenderer().page(for: article)
        #expect(page.contains(#"<p class="eyebrow">Biz &amp; IT</p>\#n<h1>T</h1>\#n<p class="dek">A &lt;short&gt; summary.</p>"#))
        let plain = try await ReaderRenderer().page(for: ReaderArticle(title: "T", contentHTML: "<p>x</p>", textLength: 1))
        #expect(!plain.contains("eyebrow") && !plain.contains(#"class="dek""#))
    }

    /// Reduce Transparency flattens the paper: from the first render, and at once on a change
    /// while the reader shows (WebKit has no prefers-reduced-transparency).
    @Test func reduceTransparencyFlattensThePaper() async throws {
        let flat = try await ReaderRenderer().page(
            for: ReaderArticle(title: "T", contentHTML: "<p>x</p>", textLength: 1), reduceTransparency: true)
        #expect(flat.contains(#"class="reduce-transparency""#))

        let (webView, handler) = readerWebView(width: 402, height: 874)
        handler.setReduceTransparency(false)
        let article = ReaderArticle(title: "Paper", contentHTML: "<p>text</p>", textLength: 4)
        try await waiter.run(in: webView) { try await handler.show(article, in: webView) }
        let background = "getComputedStyle(document.documentElement).backgroundImage"
        #expect((try await webView.evaluateJavaScript(background) as? String)?.contains("paper-") == true)

        handler.setReduceTransparency(true)
        try await Task.sleep(for: .milliseconds(150))
        #expect(try await webView.evaluateJavaScript(background) as? String == "none", "flat while it is on")
        #expect(try await webView.evaluateJavaScript("location.href") as? String == webView.url?.absoluteString)

        handler.setReduceTransparency(false)
        try await Task.sleep(for: .milliseconds(150))
        #expect((try await webView.evaluateJavaScript(background) as? String)?.contains("paper-") == true, "paper back")

        // A kept page rendered before a change is served with the current setting.
        let page = Data(#"<html lang="en" dir="auto" class="">"#.utf8)
        #expect(ReaderSchemeHandler.settingClass(in: page, flat: true) == Data(#"<html lang="en" dir="auto" class="reduce-transparency">"#.utf8))
        #expect(ReaderSchemeHandler.settingClass(in: ReaderSchemeHandler.settingClass(in: page, flat: true), flat: false) == page)
    }

    /// The measure: about 70 characters a line on a wide screen; a phone's column is unchanged;
    /// the side pane's narrow style keeps the header small and fits a two-column table.
    @Test func measureAndNarrowWidth() async throws {
        let wiki = try #require(try await extract("wikipedia"))
        // Characters per line: a long paragraph's text alone (no links or superscripts, whose
        // boxes sit off the line) in a probe paragraph, its height over its line height.
        let perLine = """
            const source = Array.from(document.querySelectorAll('.content p')).find(p => p.textContent.length > 600);
            const p = document.createElement('p');
            p.textContent = source.textContent.replace(/\\s+/g, ' ').trim();
            document.querySelector('.content').appendChild(p);
            const lines = Math.round(p.getBoundingClientRect().height / parseFloat(getComputedStyle(p).lineHeight));
            const chars = p.textContent.length / lines;
            p.remove();
            return [chars, document.querySelector('article').getBoundingClientRect().width];
            """
        func measure(width: CGFloat) async throws -> (chars: Double, width: Double, h1: Double, table: [Any]) {
            let (webView, handler) = readerWebView(width: width, height: 874)
            try await waiter.run(in: webView) { try await handler.show(wiki, in: webView) }
            let line = try await webView.callAsyncJavaScript(perLine, contentWorld: .page) as? [Double] ?? []
            let h1 = try await webView.evaluateJavaScript(
                "parseFloat(getComputedStyle(document.querySelector('header h1')).fontSize)") as? Double ?? 0
            let table = try await webView.evaluateJavaScript("""
                (() => { const t = Array.from(document.querySelectorAll('.content table'))
                  .find(t => !t.querySelector('tr > :nth-child(3)'));
                  return t ? [getComputedStyle(t).display, t.scrollWidth <= t.clientWidth + 1] : []; })()
                """) as? [Any] ?? []
            print("reader measure at \(Int(width)) pt: \(line) h1 \(h1) table \(table)")
            return (line.first ?? 0, line.last ?? 0, h1, table)
        }
        let wide = try await measure(width: 900)
        #expect(wide.chars > 62 && wide.chars < 78, "about 70 a line at Full Width: \(wide.chars)")
        let phone = try await measure(width: 402)
        #expect(phone.width >= 401, "the phone's column is not capped: \(phone.width)")
        let pane = try await measure(width: 250)
        #expect(pane.h1 < phone.h1, "a smaller title in the side pane")
        if pane.table.count == 2 {
            #expect(pane.table.first as? String == "table")
            #expect(pane.table.last as? Bool == true, "the two-column table fits the pane")
        }
    }

    @Test func cspBlocksBaseFormsAndScripts() {
        let csp = ReaderRenderer.contentSecurityPolicy
        for directive in ["default-src 'none'", "base-uri 'none'", "form-action 'none'"] {
            #expect(csp.contains(directive))
        }
        #expect(!csp.contains("script-src"))
        #expect(ReaderRenderer.isReaderURL(URL(string: "plain-reader://article/x")))
        #expect(!ReaderRenderer.isReaderURL(URL(string: "https://example.com")))
    }

    /// Writes rendered reader pages and the stylesheet to READER_SHOTS_DIR, for screenshots in
    /// a simulator browser: a test bundle has no window server, so it cannot snapshot a web view.
    @Test func writesPagesForScreenshots() async throws {
        guard let folder = ProcessInfo.processInfo.environment["READER_SHOTS_DIR"] else { return }
        let base = URL(fileURLWithPath: folder)
        try await ReaderResources.stylesheet().write(to: base.appending(path: "reader.css"))
        try await ReaderResources.paperTile(.day).write(to: base.appending(path: "paper-day.png"))
        try await ReaderResources.paperTile(.night).write(to: base.appending(path: "paper-night.png"))
        for name in ["ars-1", "v8-blog", "dropbox-blog", "wikipedia"] {
            let article = try #require(try await extract(name))
            let page = try await ReaderRenderer().page(for: article)
                .replacingOccurrences(of: "\(ReaderRenderer.scheme)://reader/reader.css", with: "reader.css")
                .replacingOccurrences(of: "style-src \(ReaderRenderer.scheme):", with: "style-src 'self'")
                .replacingOccurrences(of: "img-src \(ReaderRenderer.scheme):", with: "img-src 'self'")
            try Data(page.utf8).write(to: base.appending(path: "\(name).html"))
        }
    }

    private func extract(_ name: String) async throws -> ReaderArticle? {
        let webView = try await server.makeWebView()
        try await waiter.load(URLRequest(url: FixtureServer.url(name)), in: webView)
        return try await ReaderExtractor().article(in: webView)
    }

    /// The reader's configuration is a copy of the pages' one (`WebViewPool.auxiliaryWebView(in:)`),
    /// and a copy shares `defaultWebpagePreferences`: turning JavaScript off for the reader must
    /// leave it on for every page.
    @Test func installLeavesTheCopiedConfigurationsJavaScriptOn() {
        let pages = WKWebViewConfiguration()
        let reader = pages.copy() as! WKWebViewConfiguration
        ReaderSchemeHandler.install(in: reader)
        #expect(!reader.defaultWebpagePreferences.allowsContentJavaScript)
        #expect(pages.defaultWebpagePreferences.allowsContentJavaScript)
    }

    private func readerWebView(width: CGFloat, height: CGFloat) -> (WKWebView, ReaderSchemeHandler) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let handler = ReaderSchemeHandler.install(in: configuration)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: height), configuration: configuration)
        return (webView, handler)
    }
}
#endif
