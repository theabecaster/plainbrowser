#if canImport(UIKit)
import BrowserCore
import Darwin
import Foundation
import os
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// Stop before a page begins ends the load in what the person sees, always, and gives back the
/// page that is on screen as they left it (docs/state-rules.md §7).
@Suite(.serialized) @MainActor
struct StopTests {
    /// `/field` is a page with a text field and a link; `/slow` never answers.
    static func harness() async throws -> Harness {
        try await Harness { request in
            switch request.path {
            case "/field":
                return .html(Pages.page(title: "Field", body: "<input id=t><a id=l href='/b'>B</a><div style='height:4000px'></div>"))
            case "/slow":
                return .html("", headers: ["X-Never-Answers": "1"])
            default:
                return Pages.route(request)
            }
        }
    }

    static func count(_ path: String, _ harness: Harness) -> Int {
        harness.server.requests.filter { $0.path == path }.count
    }

    /// A tab on `/field` with text typed in and scrolled down, on its way to `/slow`. `otherSite`:
    /// at another site, whose page has a process of its own.
    static func onItsWay(_ harness: Harness, otherSite: Bool) async throws -> (tab: Tab, webView: WKWebView) {
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        try await harness.load("/field", in: tab)
        _ = try await harness.evaluate("document.getElementById('t').value = 'typed'; window.marker = 1; scrollTo(0, 700); 0", in: tab)
        let slow = otherSite ? URL(string: "http://localhost:\(harness.server.port)/slow")! : harness.server.url("/slow")
        tab.load(slow)
        try await waitUntil("asked for") { count("/slow", harness) == 1 }
        return (tab, try #require(harness.pool.existingWebView(for: tab)))
    }

    /// The slow page's site is alive: a Stop leaves the page on screen untouched, nothing loads.
    @Test(arguments: [false, true])
    func aStopOnASlowPageReloadsNothing(otherSite: Bool) async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let (tab, webView) = try await Self.onItsWay(harness, otherSite: otherSite)
        let asked = harness.server.requests.count
        tab.stopLoading()
        try await waitUntil("stopped") { !webView.isLoading && !tab.isLoading && tab.url == harness.server.url("/field") }
        // Longer than Plain waits before it takes a Stop as one that did not work.
        let end = ContinuousClock.now + .seconds(3)
        try await waitUntil("some time later") { ContinuousClock.now > end }
        #expect(harness.server.requests.count == asked)
        #expect(tab.loadError == nil)
        #expect(tab.url == harness.server.url("/field"))
        let kept = try await harness.evaluate("window.marker + document.getElementById('t').value + (scrollY > 600)", in: tab)
        #expect(kept as? String == "1typedtrue")
    }
}
#endif
