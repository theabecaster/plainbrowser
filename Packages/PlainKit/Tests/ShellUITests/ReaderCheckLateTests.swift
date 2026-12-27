#if DEBUG && canImport(UIKit)
import BrowserCore
@testable import ShellUI
import Testing
import UIKit
import WebKit

/// Reader's check is read off the main thread after the first frame. A page that finished before it
/// was ready still says whether it has an article: the pane never waits for the next page.
@MainActor
@Suite(.serialized, .ownMessages) struct ReaderCheckLateTests {
    typealias World = SwitcherNoPaneTests.World

    @Test(arguments: [false, true])
    func thePaneReadsAPageThatLoadedBeforeTheCheck(isPrivate: Bool) async throws {
        var isHeld = true
        ReaderPageScripts.debugHold = { await Self.until(60) { !isHeld } }
        defer { isHeld = false; ReaderPageScripts.debugHold = nil }
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser, session = browser.session
        if isPrivate { browser.show(session.tabs.newTab(url: URL(string: "https://example.com/private")!, isPrivate: true)) }
        let tab = try #require(browser.currentTab)
        #expect(tab.isPrivate == isPrivate)
        let page = try #require(session.pool.webView(for: tab))
        try await Self.load(page)
        try #require(!session.reader.isPrepared, "the check was not held back: this proves nothing")
        var reports = 0
        let shell = session.reader.onAvailability
        session.reader.onAvailability = { if $0 === page { reports += 1 }; shell?($0, $1) }

        try world.openPane(.reader, width: .half)
        let reader = try #require(browser.sidePaneUI.controller?.children.compactMap { $0 as? SidePaneReader }.first)
        #expect(session.reader.isAvailable(in: page) == nil)

        isHeld = false
        await Self.until { await Self.words(reader.presenter.webView).contains("First") }
        #expect(session.reader.isPrepared)
        #expect(session.reader.isAvailable(in: page) == true, "the page never said it has an article")
        #expect(await Self.words(reader.presenter.webView).contains("First"), "Reader waits beside a loaded article")
        #expect(reports == 1)
        for id in [world.other, world.third] {
            let sleeping = session.tabs.tab(id)
            #expect(session.pool.webView(for: sleeping) == nil, "a tab that was asleep got a web view")
        }
    }

    /// An article in the tab's page, with no network, loaded to its end.
    private static func load(_ page: WKWebView) async throws {
        let text = String(repeating: "Plain words that make a paragraph long enough to be read as an article, one after another. ", count: 4)
        let body = (0..<12).map { "<p>\(text) \($0).</p>" }.joined()
        let html = "<html><head><title>First</title></head><body><article><h1>First</h1>\(body)</article></body></html>"
        // The tab's own load of its address may still end after this one began.
        for _ in 0..<5 where !(await words(page).contains("First")) {
            page.stopLoading()
            page.loadHTMLString(html, baseURL: URL(string: "https://example.com/first"))
            await until(5) {
                let shown = await words(page)
                return !page.isLoading && shown.contains("First")
            }
        }
        let shown = await words(page)
        try #require(!page.isLoading && shown.contains("First"), "the page did not load")
    }

    private static func words(_ page: WKWebView?) async -> String {
        guard let page else { return "" }
        return (try? await page.evaluateJavaScript("document.title + ' ' + (document.body ? document.body.innerText : '')") as? String) ?? ""
    }

    /// A bounded poll.
    private static func until(_ seconds: Double = 10, _ condition: () async -> Bool) async {
        let limit = ContinuousClock.now + .seconds(seconds)
        while !(await condition()), ContinuousClock.now < limit {
            await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { next.resume() }
            }
        }
    }
}
#endif
