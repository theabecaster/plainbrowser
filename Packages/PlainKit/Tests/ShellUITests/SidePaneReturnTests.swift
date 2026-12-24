#if canImport(UIKit)
import BrowserCore
@testable import ShellUI
import Testing
import UIKit
import WebKit

/// The side pane comes back on the page that shows, whichever way it went (a close, a fold).
@MainActor
@Suite(.serialized, .ownMessages) struct SidePaneReturnTests {
    typealias World = SwitcherNoPaneTests.World

    /// - Parameters:
    ///   - way: how the pane goes and comes back.
    ///   - otherPage: another tab is on screen when it is back.
    @Test(arguments: ["close", "fold"], [false, true])
    func readerIsBackWithThePagesArticle(_ way: String, otherPage: Bool) async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        try await Self.load("First", in: world.first, of: world)
        try world.openPane(.reader, width: .half)
        let reader = try #require(browser.sidePaneUI.controller?.children.compactMap { $0 as? SidePaneReader }.first)
        await Self.until { await Self.words(reader.presenter.webView).contains("First") }
        try #require(await Self.words(reader.presenter.webView).contains("First"), "no article beside the page: this proves nothing")

        try await Self.awayAndBack(way, on: .reader, otherPage: otherPage, in: world)
        let expected = otherPage ? "Second" : "First"
        await Self.until { await Self.words(reader.presenter.webView).contains(expected) }
        #expect(browser.sidePaneUI.controller?.section == .reader)
        #expect(await Self.words(reader.presenter.webView).contains(expected), "Reader is not on the page that shows")
    }

    @Test(arguments: ["close", "fold"], [false, true])
    func findIsBackWithThePagesMatches(_ way: String, otherPage: Bool) async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        try await Self.load("First", in: world.first, of: world)
        try world.openPane(.find, width: .half)
        let find = try #require(browser.sidePaneUI.controller?.children.compactMap { $0 as? SidePaneFind }.first)
        find.debugSearch("needle")
        await Self.until { find.matchesForTests.count == 1 }
        try #require(find.matchesForTests.count == 1 && find.matchesForTests.page != nil, "nothing found: this proves nothing")

        try await Self.awayAndBack(way, on: .find, otherPage: otherPage, in: world)
        let page = try #require(browser.currentTab.flatMap { browser.session.pool.webView(for: $0) })
        await Self.until { find.matchesForTests.page === page }
        #expect(browser.sidePaneUI.controller?.section == .find)
        #expect(find.matchesForTests.page === page, "its matches are of no page that shows")
        #expect(find.matchesForTests.count == (otherPage ? 2 : 1))
    }

    private static func awayAndBack(_ way: String, on section: SidePaneSection, otherPage: Bool, in world: World) async throws {
        let browser = world.browser
        if way == "close" {
            #expect(browser.closeSidePane(animated: false, cause: .user))
            browser.settleSidePane()
        } else {
            world.fold()
        }
        #expect(!browser.isSidePaneShown)
        if otherPage {
            browser.show(try #require(browser.session.tabs.tab(world.other)))
            try await load("Second", in: world.other, of: world)
        }
        if way == "close" { try world.openPane(section, width: .half) } else { world.unfold(CGSize(width: 1194, height: 834)) }
        #expect(browser.isSidePaneShown)
    }

    /// An article of its own in the tab's page, with no network: "First" names the needle once,
    /// "Second" twice.
    private static func load(_ title: String, in id: TabID, of world: World) async throws {
        let session = world.browser.session
        let tab = try #require(session.tabs.tab(id)), page = try #require(session.pool.webView(for: tab))
        let text = String(repeating: "Plain words that make a paragraph long enough to be read as an article, one after another. ", count: 4)
        let body = (0..<12).map { "<p>\(text) \($0).</p>" }.joined()
        let needles = title == "First" ? "<p>needle</p>" : "<p>needle</p><p>needle</p>"
        let html = "<html><head><title>\(title)</title></head><body><article><h1>\(title)</h1>\(body)\(needles)</article></body></html>"
        // The tab's own load of its address may still end after this one began.
        for _ in 0..<5 {
            let shown = await words(page)
            if session.reader.isAvailable(in: page) == true, shown.contains(title) { break }
            page.loadHTMLString(html, baseURL: URL(string: "https://example.com/\(title)"))
            await until(5) { session.reader.isAvailable(in: page) == true && !page.isLoading }
        }
        try #require(await words(page).contains(title), "the page did not load")
        try #require(session.reader.isAvailable(in: page) == true, "the page has no article")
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
