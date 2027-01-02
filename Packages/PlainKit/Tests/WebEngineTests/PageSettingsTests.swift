#if canImport(UIKit)
import BrowserCore
import Darwin
import Foundation
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// A load that ends without a page leaves the page's user agent and content rules as they were.
@Suite(.serialized) @MainActor
struct PageSettingsTests {
    /// Blocks `/blocked`, but not for pages of `localhost`.
    final class OneList: UserContentRules {
        let list: WKContentRuleList
        private var attached: Set<ObjectIdentifier> = []

        init() async throws {
            let store = try #require(WKContentRuleListStore(
                url: FileManager.default.temporaryDirectory.appending(path: "plain-ps-\(UUID().uuidString)")
            ))
            list = try #require(try await store.compileContentRuleList(
                forIdentifier: "one", encodedContentRuleList: #"[{"trigger":{"url-filter":"/blocked"},"action":{"type":"block"}}]"#
            ))
        }

        func apply(to controller: WKUserContentController, forMainFrameURL url: URL?, isPrivate: Bool) {
            let id = ObjectIdentifier(controller)
            if url?.host() == "localhost" {
                if attached.remove(id) != nil { controller.remove(list) }
            } else if attached.insert(id).inserted {
                controller.add(list)
            }
        }

        func release(_ controller: WKUserContentController) {}
    }

    @Sendable nonisolated static func route(_ request: TestServer.Request) -> TestServer.Response {
        let port = request.headers["host"]?.split(separator: ":").last.map(String.init) ?? ""
        switch request.path {
        case "/never", "/never-2": return .html("", headers: ["X-Never-Answers": "1"])
        case "/hop": return TestServer.Response(status: 302, reason: "Found", headers: ["Location": "http://localhost:\(port)/never"])
        case "/empty": return TestServer.Response(status: 204, reason: "No Content")
        default: return Pages.route(request)
        }
    }

    private struct Settings: Equatable, CustomStringConvertible {
        var isDesktop: Bool, blocks: Bool
        var description: String { "\(isDesktop ? "desktop" : "mobile"), \(blocks ? "blocks" : "blocks nothing")" }
        static let own = Settings(isDesktop: false, blocks: true)
        static let elsewhere = Settings(isDesktop: true, blocks: false)
    }

    /// `localhost` has Desktop Site chosen and nothing blocked. The tab shows `/a` of `127.0.0.1`.
    private func makeHarness() async throws -> (harness: Harness, tab: Tab, webView: WKWebView) {
        let harness = try await Harness(contentRules: try await OneList(), widePanesGetDesktop: false, route: Self.route)
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        let desktop = elsewhere("/b", harness)
        tab.load(desktop)
        try await harness.waitForLoad(of: desktop, in: tab)
        harness.pool.setContentModeOverride(.desktop, for: tab)
        try await waitUntil("desktop") { tab.contentMode == .desktop && !tab.isLoading }
        try await harness.load("/a", in: tab)
        return (harness, tab, try #require(harness.pool.existingWebView(for: tab)))
    }

    private func elsewhere(_ path: String, host: String = "localhost", _ harness: Harness) -> URL {
        URL(string: "http://\(host):\(harness.server.port)\(path)")!
    }

    private func asked(_ path: String, _ harness: Harness) -> TestServer.Request? {
        harness.server.requests.last { $0.path == path }
    }

    /// As the page on screen has them now.
    private func settings(_ webView: WKWebView) async throws -> Settings {
        let answer = try await webView.callAsyncJavaScript("""
            let blocks = false; try { await fetch('/blocked'); } catch (e) { blocks = true; }
            return [navigator.userAgent.includes('Macintosh'), blocks];
            """, arguments: [:], in: nil, contentWorld: .page)
        let both = try #require(answer as? [Bool])
        return Settings(isDesktop: both[0], blocks: both[1])
    }

    private func follow(_ url: URL, _ harness: Harness, _ tab: Tab) async throws {
        _ = try await harness.evaluate("location.href = '\(url.absoluteString)'; 0", in: tab)
    }

    enum End: String, CaseIterable {
        case stopAtOnce, stop, pageStop, lostConnection, lostAfterRedirect, lostProcess, download, noContent, app
    }

    @Test(arguments: End.allCases)
    func aLoadThatEndsWithoutAPageLeavesThePagesSettings(_ end: End) async throws {
        let (harness, tab, webView) = try await makeHarness()
        defer { harness.cleanUp() }
        #expect(try await settings(webView) == .own)
        let page = harness.server.url("/a")
        let decided = tab.navigationCount
        switch end {
        case .stopAtOnce:
            try await follow(elsewhere("/never", harness), harness, tab)
            try await waitUntil("decided") { tab.navigationCount > decided }
            tab.stopLoading()
        case .stop, .pageStop, .lostConnection, .lostAfterRedirect, .lostProcess:
            try await follow(end == .lostAfterRedirect ? harness.server.url("/hop") : elsewhere("/never", harness), harness, tab)
            try await waitUntil("asked for") { asked("/never", harness) != nil }
            // The request needs them, so they are set until the load ends.
            #expect(try await settings(webView) == .elsewhere)
            switch end {
            case .stop: tab.stopLoading()
            case .lostProcess:
                let coming = { webView.value(forKey: "_provisionalWebProcessIdentifier") as? Int32 ?? 0 }
                try #require(coming() > 0)
                #expect(Darwin.kill(coming(), SIGKILL) == 0)
                try await waitUntil("its process is gone") { coming() == 0 }
                tab.stopLoading()
            default:
                // A page's own stop does not end a load to another site: it ends with the connection.
                if end == .pageStop { _ = try await harness.evaluate("window.stop(); 0", in: tab) }
                try await waitUntil("the load failed") {
                    harness.server.dropUnanswered()
                    return tab.loadError != nil || !webView.isLoading
                }
            }
        case .download:
            try await follow(elsewhere("/file.bin", harness), harness, tab)
            try await waitUntil("the download") { !harness.host.endedDownloads.isEmpty }
        case .noContent:
            try await follow(elsewhere("/empty", harness), harness, tab)
            try await waitUntil("asked for") { asked("/empty", harness) != nil }
        case .app:
            harness.host.appTakesPaths = ["/never"]
            tab.loadFromOutside(harness.server.url("/hop"), closesTabOnHandoff: false)
            try await waitUntil("the offer") { !harness.host.appOffers.isEmpty }
        }
        try await waitUntil("the load ended") { !webView.isLoading && !tab.isLoading }
        try await waitUntilAsync("the page's own settings") { try await settings(webView) == .own }
        #expect(webView.url == page && tab.contentMode == .mobile)
        // And the next load has its own.
        let next = elsewhere("/ua", harness)
        tab.load(next)
        try await harness.waitForLoad(of: next, in: tab)
        #expect(asked("/ua", harness)?.headers["user-agent"]?.contains("Macintosh") == true)
        #expect(try await settings(webView) == .elsewhere)
    }

    /// The end of the load it replaced never takes the second load's settings away.
    @Test(arguments: [false, true])
    func aSecondLoadKeepsItsOwnSettings(firstIsDesktop: Bool) async throws {
        let (harness, tab, webView) = try await makeHarness()
        defer { harness.cleanUp() }
        let first = elsewhere("/never", host: firstIsDesktop ? "localhost" : "a.localhost", harness)
        let second = elsewhere("/never-2", host: firstIsDesktop ? "a.localhost" : "localhost", harness)
        try await follow(first, harness, tab)
        try await waitUntil("the first is asked for") { asked("/never", harness) != nil }
        try await follow(second, harness, tab)
        try await waitUntil("the second is asked for") { asked("/never-2", harness) != nil }
        #expect(asked("/never-2", harness)?.headers["user-agent"]?.contains("Macintosh") == !firstIsDesktop)
        #expect(try await settings(webView) == (firstIsDesktop ? .own : .elsewhere))
        tab.stopLoading()
        try await waitUntil("stopped") { !webView.isLoading && !tab.isLoading }
        try await waitUntilAsync("the page's own settings") { try await settings(webView) == .own }
    }

    @Test func aSecondLoadThatShowsItsPageKeepsItsSettings() async throws {
        let (harness, tab, webView) = try await makeHarness()
        defer { harness.cleanUp() }
        try await follow(elsewhere("/never", host: "a.localhost", harness), harness, tab)
        try await waitUntil("the first is asked for") { asked("/never", harness) != nil }
        let second = elsewhere("/ua", harness)
        try await follow(second, harness, tab)
        try await harness.waitForLoad(of: second, in: tab)
        #expect(asked("/ua", harness)?.headers["user-agent"]?.contains("Macintosh") == true)
        #expect(try await settings(webView) == .elsewhere)
        // They are the page's own now: a load that ends without a page gives them back.
        try await follow(harness.server.url("/never-2"), harness, tab)
        try await waitUntil("the third is asked for") { asked("/never-2", harness) != nil }
        #expect(try await settings(webView) == .own)
        tab.stopLoading()
        try await waitUntil("stopped") { !webView.isLoading && !tab.isLoading }
        try await waitUntilAsync("the page's own settings") { try await settings(webView) == .elsewhere }
    }

    /// A page WebKit kept has its own settings again when it comes back, without a reload.
    @Test func aKeptPageHasItsOwnSettingsAfterBackAndForward() async throws {
        let (harness, tab, webView) = try await makeHarness()
        defer { harness.cleanUp() }
        _ = try await harness.evaluate("window.kept = 1; 0", in: tab)
        let other = elsewhere("/ua", harness)
        try await follow(other, harness, tab)
        try await harness.waitForLoad(of: other, in: tab)
        #expect(try await settings(webView) == .elsewhere)
        _ = try await harness.evaluate("window.kept = 2; 0", in: tab)
        tab.goBack()
        try await harness.waitForLoad(of: harness.server.url("/a"), in: tab)
        #expect(try await harness.evaluate("window.kept", in: tab) as? Int == 1, "the page was loaded again")
        #expect(try await settings(webView) == .own)
        tab.goForward()
        try await harness.waitForLoad(of: other, in: tab)
        #expect(try await harness.evaluate("window.kept", in: tab) as? Int == 2, "the page was loaded again")
        #expect(try await settings(webView) == .elsewhere)
    }

    /// A page that comes back from the back/forward list is the page whose settings return.
    @Test func aStoppedLoadAfterBackLeavesThatPagesSettings() async throws {
        let (harness, tab, webView) = try await makeHarness()
        defer { harness.cleanUp() }
        let other = elsewhere("/b", host: "a.localhost", harness)
        tab.load(other)
        try await harness.waitForLoad(of: other, in: tab)
        tab.goBack()
        try await harness.waitForLoad(of: harness.server.url("/a"), in: tab)
        tab.goBack()
        try await harness.waitForLoad(of: elsewhere("/b", harness), in: tab)
        try await follow(elsewhere("/never", host: "a.localhost", harness), harness, tab)
        try await waitUntil("asked for") { asked("/never", harness) != nil }
        #expect(try await settings(webView) == .own)
        tab.stopLoading()
        try await waitUntil("stopped") { !webView.isLoading && !tab.isLoading }
        try await waitUntilAsync("the page's own settings") { try await settings(webView) == .elsewhere }
    }
}
#endif
