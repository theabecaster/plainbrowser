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
            case "/form":
                return .html(Pages.page(title: "Form", body: "<form id=f method=post action='/result'></form>"))
            case "/result":
                return .html(Pages.page(title: "Result", body: "<a id=l href='/b'>B</a>"))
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
        let slow = otherSite ? slowElsewhere(harness) : harness.server.url("/slow")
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

    // MARK: - WebKit never hears of the end

    /// `/slow` at another site, on its way from the page on screen; its process is gone before the
    /// page began, which WebKit tells no one.
    private static func hang(_ harness: Harness, _ tab: Tab) async throws -> WKWebView {
        let webView = try #require(harness.pool.existingWebView(for: tab))
        let before = count("/slow", harness)
        tab.load(slowElsewhere(harness))
        let coming = { webView.value(forKey: "_provisionalWebProcessIdentifier") as? Int32 ?? 0 }
        try await waitUntil("asked for") {
            count("/slow", harness) == before + 1 && harness.pool.slot(for: tab)?.isNavigationProvisional == true && coming() > 0
        }
        #expect(Darwin.kill(coming(), SIGKILL) == 0)
        try await waitUntil("its process is gone") { coming() == 0 }
        return webView
    }

    private static func slowElsewhere(_ harness: Harness) -> URL {
        URL(string: "http://localhost:\(harness.server.port)/slow")!
    }

    /// A tab on `path` with text typed in and scrolled down, its next page hung.
    private static func hung(_ harness: Harness, at path: String = "/field") async throws -> (tab: Tab, webView: WKWebView) {
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        try await harness.load(path, in: tab)
        _ = try await harness.evaluate("document.getElementById('t').value = 'typed'; window.marker = 1; scrollTo(0, 700); 0", in: tab)
        return (tab, try await hang(harness, tab))
    }

    /// The bar goes in the same turn, the page on screen keeps its text and its place, and the web
    /// view is free again.
    @Test(arguments: ["/field", "/field#place"])
    func aStopWebKitCannotDoEndsTheLoadAndKeepsThePage(path: String) async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let (tab, webView) = try await Self.hung(harness, at: path)
        let page = try #require(harness.pool.slot(for: tab)?.committed?.url)
        #expect(webView.isLoading && tab.isLoading)
        tab.stopLoading()
        #expect(!tab.isLoading)
        #expect(tab.url == page)
        var shown: Set<String> = []
        try await waitUntil("WebKit let go") {
            shown.insert("\(tab.url?.absoluteString ?? "nil") \(tab.isLoading)")
            return !webView.isLoading && harness.pool.slot(for: tab)?.isNavigationProvisional == false
        }
        #expect(shown == ["\(page.absoluteString) false"])
        #expect(tab.url == page && !tab.isLoading && tab.loadError == nil && tab.canGoBack)
        let kept = try await harness.evaluate("window.marker + document.getElementById('t').value + (scrollY > 600)", in: tab)
        #expect(kept as? String == "1typedtrue")
        try await harness.load("/b", in: tab)
        try await waitUntil("its title") { tab.title == "B" }
    }

    enum Next: CaseIterable { case address, sameAddress, link, back, close }

    /// What a person does next works from the hung load, before and after Stop.
    @Test(arguments: Next.allCases, [false, true])
    func theNextThingWorks(_ next: Next, afterStop: Bool) async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let (tab, _) = try await Self.hung(harness)
        if afterStop { tab.stopLoading() }
        switch next {
        case .address:
            tab.load(harness.server.url("/b"))
            try await harness.waitForLoad(of: harness.server.url("/b"), in: tab)
        case .sameAddress:
            tab.load(Self.slowElsewhere(harness))
            try await waitUntil("asked again, and shown") {
                Self.count("/slow", harness) == 2 && tab.isLoading && tab.url == Self.slowElsewhere(harness)
            }
            tab.stopLoading()
            try await waitUntil("stopped") { !tab.isLoading && tab.url == harness.server.url("/field") }
        case .link:
            _ = try await harness.evaluate("document.getElementById('l').click(); 0", in: tab)
            try await harness.waitForLoad(of: harness.server.url("/b"), in: tab)
        case .back:
            tab.goBack()
            try await harness.waitForLoad(of: harness.server.url("/a"), in: tab)
        case .close:
            harness.pool.close(tab)
            #expect(harness.pool.liveWebViewCount == 0)
        }
        // Plain's own way out never comes after the person's.
        let asked = harness.server.requests.count
        let end = ContinuousClock.now + EngineChoices.stopSettle * 2
        try await waitUntil("some time later") { ContinuousClock.now > end }
        #expect(harness.server.requests.count == asked)
        if next != .close { #expect(!tab.isLoading) }
    }

    /// Stop in the same turn as the load, before WebKit has said that it started.
    @Test func aStopBeforeTheStartStands() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/field", in: tab)
        _ = try await harness.evaluate("document.getElementById('t').value = 'typed'; 0", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        tab.load(Self.slowElsewhere(harness))
        tab.stopLoading()
        var loading = tab.isLoading
        let end = ContinuousClock.now + EngineChoices.stopSettle * 2
        try await waitUntil("WebKit is done") {
            loading = loading || tab.isLoading
            return ContinuousClock.now > end && !webView.isLoading
        }
        #expect(!loading)
        #expect(tab.url == harness.server.url("/field"))
        #expect(try await harness.evaluate("document.getElementById('t').value", in: tab) as? String == "typed")
        try await harness.load("/b", in: tab)
    }

    /// Another address in the same turn as Stop, on a living site: its load is shown.
    @Test func aLoadRightAfterStopIsShown() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let (tab, _) = try await Self.onItsWay(harness, otherSite: true)
        tab.stopLoading()
        #expect(!tab.isLoading)
        tab.load(harness.server.url("/slow"))
        try await waitUntil("asked for, and shown") {
            Self.count("/slow", harness) == 2 && tab.isLoading && tab.url == harness.server.url("/slow")
        }
        tab.stopLoading()
        try await waitUntil("stopped") { !tab.isLoading && tab.url == harness.server.url("/field") }
    }

    /// The very first page's process dies as Stop is tapped: back to Start, nothing loads again.
    @Test func aFirstPageThatDiesUnderStopGoesBackToStart() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        tab.load(harness.server.url("/slow"))
        try await waitUntil("asked for") {
            Self.count("/slow", harness) == 1 && harness.pool.slot(for: tab)?.isNavigationProvisional == true
        }
        let webView = try #require(harness.pool.existingWebView(for: tab))
        let own = webView.value(forKey: "_webProcessIdentifier") as? Int32 ?? 0
        try #require(own > 0)
        #expect(Darwin.kill(own, SIGKILL) == 0)
        tab.stopLoading()
        #expect(!tab.isLoading)
        let end = ContinuousClock.now + EngineChoices.stopSettle * 2
        try await waitUntil("some time later") { ContinuousClock.now > end }
        #expect(tab.url == nil && !tab.isLoading && tab.loadError == nil)
        #expect(Self.count("/slow", harness) == 1)
        try await harness.load("/b", in: tab)
        try await waitUntil("its title") { tab.title == "B" }
    }

    /// The page moved within itself just before: Stop goes back to where it was, not to before.
    @Test func aStopGoesBackToThePagesOwnMove() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/field", in: tab)
        let moved = harness.server.url("/moved")
        _ = try await harness.evaluate("window.marker = 1; history.pushState(null, '', '/moved'); 0", in: tab)
        try await waitUntil("moved") { tab.url == moved }
        let webView = try await Self.hang(harness, tab)
        tab.stopLoading()
        #expect(tab.url == moved)
        try await waitUntil("WebKit let go") { !webView.isLoading }
        #expect(tab.url == moved)
        #expect(try await harness.evaluate("window.marker", in: tab) as? Int == 1)
    }

    /// What the way out costs and leaves: one GET of the page on screen, and the history as it was,
    /// both ways.
    @Test func theHistoryIsAsItWas() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        for path in ["/a", "/field", "/b"] { try await harness.load(path, in: tab) }
        tab.goBack()
        try await harness.waitForLoad(of: harness.server.url("/field"), in: tab)
        let list = try #require(harness.pool.existingWebView(for: tab)).backForwardList
        func history() -> [String] {
            list.backList.map { "back " + $0.url.path() } + ["at " + (list.currentItem?.url.path() ?? "none")]
                + list.forwardList.map { "forward " + $0.url.path() }
        }
        let before = history()
        #expect(before == ["back /a", "at /field", "forward /b"])
        let webView = try await Self.hang(harness, tab)
        let asked = harness.server.requests.count
        tab.stopLoading()
        try await waitUntil("WebKit let go") { !webView.isLoading }
        #expect(history() == before)
        #expect(tab.canGoBack && tab.canGoForward)
        let extra = harness.server.requests.dropFirst(asked).filter { $0.path != "/favicon.ico" }.map { "\($0.method) \($0.path)" }
        #expect(extra == ["GET /field"] || extra.isEmpty)
        tab.goForward()
        try await harness.waitForLoad(of: harness.server.url("/b"), in: tab)
        tab.goBack()
        try await harness.waitForLoad(of: harness.server.url("/field"), in: tab)
        tab.goBack()
        try await harness.waitForLoad(of: harness.server.url("/a"), in: tab)
        #expect(!tab.canGoBack)
    }

    /// The private tabs locked right after Stop: nothing is asked for behind the lock.
    @Test func aLockedPrivateTabAsksForNothing() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/field", in: tab)
        _ = try await Self.hang(harness, tab)
        let asked = harness.server.requests.count
        tab.stopLoading()
        harness.pool.privateTabsAreLocked = { true }
        let end = ContinuousClock.now + EngineChoices.stopSettle * 2
        try await waitUntil("some time later") { ContinuousClock.now > end }
        #expect(harness.server.requests.count == asked)
        #expect(!tab.isLoading && tab.url == harness.server.url("/field"))
        harness.pool.privateTabsAreLocked = { false }
        try await harness.load("/b", in: tab)
    }

    /// A command that starts nothing (a history entry that is gone) while Plain's own load ends
    /// the stopped one: that load is still stopped, never shown.
    @Test func aCommandThatStartsNothingKeepsThePage() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let (tab, webView) = try await Self.hung(harness)
        // Plain's load is stopped as it starts, about 5 ms after it was asked for: a look now and then
        // misses it on a busy Mac. The web view tells its new address as the load is asked for, so the
        // command comes right then.
        var commands = 0
        let watch = webView.observe(\.url) { _, _ in
            MainActor.assumeIsolated {
                guard commands == 0, harness.pool.slot(for: tab)?.stop.wayOutURL != nil else { return }
                commands += 1
                harness.pool.performUserLoad(in: tab) { _ in false }
            }
        }
        defer { watch.invalidate() }
        tab.stopLoading()
        try await waitUntil("WebKit let go") { !webView.isLoading }
        #expect(commands == 1, "the command never came while Plain's load was on its way")
        #expect(tab.url == harness.server.url("/field") && !tab.isLoading)
        #expect(try await harness.evaluate("window.marker", in: tab) as? Int == 1)
    }

    /// The load a form replaces ends after the form was sent: the result is still a form's.
    @Test func aFormSentOverALoadIsStillAForm() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/form", in: tab)
        tab.load(Self.slowElsewhere(harness))
        try await waitUntil("on its way") {
            Self.count("/slow", harness) == 1 && harness.pool.slot(for: tab)?.isNavigationProvisional == true
        }
        _ = try await harness.evaluate("document.getElementById('f').submit(); 0", in: tab)
        try await waitUntil("the result") { tab.title == "Result" && !tab.isLoading }
        #expect(tab.isFormResult)
    }

    /// A form's result is not asked for again, by any method; the tab still says it stopped, and
    /// works. `returned`: the person went on from the result and came Back to it.
    @Test(arguments: [false, true])
    func aStopOverAFormsResultAsksForNothing(returned: Bool) async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/form", in: tab)
        _ = try await harness.evaluate("document.getElementById('f').submit(); 0", in: tab)
        try await waitUntil("the result") { tab.title == "Result" && !tab.isLoading && tab.isFormResult }
        if returned {
            try await harness.load("/b", in: tab)
            tab.goBack()
            try await waitUntil("the result again") { tab.url == harness.server.url("/result") && !tab.isLoading && tab.title == "Result" }
        }
        _ = try await Self.hang(harness, tab)
        let asked = harness.server.requests.count
        tab.stopLoading()
        let end = ContinuousClock.now + EngineChoices.stopSettle * 2
        try await waitUntil("some time later") { ContinuousClock.now > end }
        #expect(harness.server.requests.count == asked)
        #expect(!tab.isLoading && tab.url == harness.server.url("/result") && tab.isFormResult)
        try await harness.load("/b", in: tab)
        try await waitUntil("its title") { tab.title == "B" }
    }
}
#endif
