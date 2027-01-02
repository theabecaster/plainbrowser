#if canImport(UIKit)
import BrowserCore
import Foundation
import Reader
@testable import ShellUI
import Testing
import WebEngine
import WebKit

@MainActor
@Suite(.serialized) struct ReaderKeptPageTests {
    /// A page WebKit kept says again whether it has an article when it comes back.
    @Test func aKeptPageOffersReaderAfterBackAndForward() async throws {
        let extractor = ReaderExtractor()
        try await extractor.prepare()
        let world = try await ReaderRulesTests.World(#"[{"trigger":{"url-filter":"/blocked"},"action":{"type":"block"}}]"#, pageScripts: ReaderPageScripts(extractor: extractor))
        defer { world.end() }
        var reports = 0
        extractor.onAvailability = { _, _ in reports += 1 }
        let words = String(repeating: "Plain words that make a paragraph long enough to be read as an article, one after another. ", count: 4)
        let body = (0..<12).map { "<p>\(words) \($0).</p>" }.joined()
        world.server.pages = [
            "/article": "<html><head><title>First</title></head><body><article><h1>First</h1>\(body)</article></body></html>",
            "/short": "<html><head><title>Short</title></head><body><p>Few words.</p></body></html>",
        ]
        let tab = world.pool.makeTab()
        world.pool.attach(tab, to: world.container)
        func shows(_ title: String, _ offers: Bool) async throws {
            let page = try #require(world.pool.webView(for: tab))
            try await ReaderRulesTests.until(title) { page.title == title && !page.isLoading }
            try await ReaderRulesTests.until("\(title) says whether it has an article") { extractor.isAvailable(in: page) != nil }
            #expect(extractor.isAvailable(in: page) == offers)
        }
        tab.load(world.server.url("/article"))
        try await shows("First", true)
        let page = try #require(world.pool.webView(for: tab))
        _ = try await page.callAsyncJavaScript("window.kept = 1", contentWorld: .page)
        tab.load(world.server.url("/short"))
        try await shows("Short", false)
        #expect(reports == 2)
        _ = try await page.callAsyncJavaScript("window.kept = 2", contentWorld: .page)
        tab.goBack()
        try await shows("First", true)
        #expect(try await page.callAsyncJavaScript("return window.kept", contentWorld: .page) as? Int == 1, "the page was loaded again")
        tab.goForward()
        try await shows("Short", false)
        #expect(try await page.callAsyncJavaScript("return window.kept", contentWorld: .page) as? Int == 2, "the page was loaded again")
        #expect(reports == 4)
    }
}
#endif
