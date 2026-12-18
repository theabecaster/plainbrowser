#if canImport(UIKit)
import BrowserCore
import Foundation
import Observation
import Testing
import UIKit
import WebKit
@testable import WebEngine

@Suite(.serialized) @MainActor
struct PoolTests {
    @Test func tabFollowsNavigation() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        var progress: [Double] = []
        tab.onProgress = { progress.append($0) }
        harness.pool.attach(tab, to: harness.container)
        #expect(tab.tier == .live)

        try await harness.load("/a", in: tab)
        try await waitUntil("title A") { tab.title == "A" }
        #expect(tab.canGoBack == false)
        #expect(tab.security == .notSecure)
        #expect(progress.last == 1)

        try await harness.load("/b", in: tab)
        try await waitUntil("title B") { tab.title == "B" }
        #expect(tab.canGoBack)
        // Loads the shell started are not Back or Forward (Codex code round 3, item 2).
        #expect(harness.pool.historyNavigations == 0)
        tab.goBack()
        try await waitUntil("back to A") { tab.title == "A" && tab.canGoForward }
        #expect(harness.pool.historyNavigations == 1, "Back in a page on screen counts")
    }

    @Test func warmWebViewGoesToFirstTabWithoutABlankBackItem() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        harness.pool.warmUp()
        try await Task.sleep(for: .milliseconds(300))
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        report("warm view back list after first load: \(webView.backForwardList.backList.map { $0.url.absoluteString })")
        #expect(tab.canGoBack == false)
    }

    /// A relaunch: the saved tab takes the warm web view while its empty warm-up page may still
    /// be loading, and its restore waits (session data, cookies) before it applies history. From
    /// the take until the web view has loaded the restored page, the tab keeps its own address:
    /// never the warm page's `about:blank`, never none (gate b105: the bar read "about:blank",
    /// then the start screen showed over the last tab). Every change of `tab.url` is recorded.
    @Test func aRestoredTabNeverShowsTheWarmPagesAddress() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let source = harness.pool.makeTab()
        harness.pool.attach(source, to: harness.container)
        try await harness.load("/a", in: source)
        _ = try await harness.evaluate("sessionStorage.setItem('k', 'v'); 0", in: source)
        let state = await source.restorationState()
        harness.pool.close(source)
        let page = harness.server.url("/a")
        for round in 1...5 {
            harness.pool.warmUp()
            let tab = harness.pool.makeTab(restoring: state)
            let changes = URLChanges(tab)
            harness.pool.attach(tab, to: harness.container)
            let webView = try #require(harness.pool.existingWebView(for: tab))
            try await waitUntil("round \(round): the web view loaded the restored page") {
                webView.url == page && !webView.isLoading && webView.backForwardList.currentItem?.url == page
            }
            changes.stop()
            #expect(changes.seen.allSatisfy { $0 == page }, "round \(round): the tab showed another address: \(changes.seen)")
            #expect(tab.url == page)
            harness.pool.close(tab)
        }
    }

    /// Each value `tab.url` takes, as it is set (Observation, re-armed after every change).
    @MainActor private final class URLChanges {
        private(set) var seen: [URL?] = []
        private weak var tab: Tab?
        private var stopped = false

        init(_ tab: Tab) {
            self.tab = tab
            track()
        }

        func stop() { stopped = true }

        private func track() {
            guard !stopped, let tab else { return }
            withObservationTracking { _ = tab.url } onChange: { [weak self] in
                Task { @MainActor in
                    guard let self, !self.stopped else { return }
                    self.seen.append(self.tab?.url)
                    self.track()
                }
            }
        }
    }

    @Test func everyWebViewHasItsOwnControllerAndSafariUserAgent() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let first = harness.pool.makeTab()
        let second = harness.pool.makeTab()
        harness.pool.attach(first, to: harness.container)
        try await harness.load("/ua", in: first)
        try await harness.load("/ua", in: second)
        let a = try #require(harness.pool.existingWebView(for: first))
        let b = try #require(harness.pool.existingWebView(for: second))
        #expect(a.configuration.userContentController !== b.configuration.userContentController)
        #expect(a.configuration.websiteDataStore === b.configuration.websiteDataStore)
        let agent = try #require(try await harness.evaluate("navigator.userAgent", in: first) as? String)
        report("mobile user agent: \(agent)")
        #expect(agent.contains("Safari/604.1"))
        #expect(agent.contains("iPhone"))
    }

    /// On an iPhone (the Duo's inner screen included) a wide pane still gets the mobile site, as
    /// in Safari; Desktop Site, chosen for the site, still gives the desktop one.
    @Test func anIPhoneGetsMobileSitesInAWidePane() async throws {
        let harness = try await Harness(paneSize: CGSize(width: 951, height: 669), widePanesGetDesktop: false)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/ua", in: tab)
        #expect(tab.contentMode == .mobile)
        let agent = try #require(try await harness.evaluate("navigator.userAgent", in: tab) as? String)
        #expect(agent.contains("iPhone"))
        tab.setContentModeOverride(.desktop)
        try await waitUntil("desktop reload") { tab.contentMode == .desktop && !tab.isLoading }
        let desktop = try #require(try await harness.evaluate("navigator.userAgent", in: tab) as? String)
        #expect(desktop.contains("Macintosh"))
        // Mobile is the automatic choice here, so choosing it forgets the override.
        tab.setContentModeOverride(.mobile)
        try await waitUntil("mobile reload") { tab.contentMode == .mobile && !tab.isLoading }
        try await harness.load("/a", in: tab)
        #expect(tab.contentMode == .mobile)
    }

    @Test func desktopModeComesFromThePaneSizeAtNavigationStart() async throws {
        let harness = try await Harness(paneSize: CGSize(width: 951, height: 669))
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/ua", in: tab)
        #expect(tab.contentMode == .desktop)
        let agent = try #require(try await harness.evaluate("navigator.userAgent", in: tab) as? String)
        report("desktop user agent: \(agent)")
        #expect(agent.contains("Macintosh"))
        #expect(!agent.contains("Mobile"))

        // Resizing never switches; the next navigation decides again.
        harness.container.frame.size = CGSize(width: 382, height: 580)
        #expect(tab.contentMode == .desktop)
        try await harness.load("/a", in: tab)
        #expect(tab.contentMode == .mobile)

        // The page menu's override is remembered per site.
        tab.setContentModeOverride(.desktop)
        try await waitUntil("desktop reload") { tab.contentMode == .desktop && !tab.isLoading }
    }

    @Test func preconnectHintIsAddedOnTouch() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/links", in: tab)
        _ = try await harness.evaluate("""
            document.getElementById('far').dispatchEvent(new PointerEvent('pointerdown', { bubbles: true })); 0
            """, in: tab)
        let hint = try await harness.evaluate(
            "document.querySelector('link[rel=preconnect]')?.href ?? ''", in: tab
        ) as? String
        #expect(hint == "https://example.org/")
    }

    @Test func customSchemeAsksTheShell() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/links", in: tab)
        _ = try await harness.evaluate("document.getElementById('mail').click(); 0", in: tab)
        try await waitUntil("external prompt") { !harness.host.externalURLs.isEmpty }
        #expect(harness.host.externalURLs.first?.scheme == "mailto")
        #expect(tab.url == harness.server.url("/links"))
    }

    @Test func javaScriptDialogsReachTheShellOnlyForTheVisibleTab() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        let confirmed = try await harness.evaluate("confirm('sure?')", in: tab) as? Bool
        #expect(confirmed == true)
        let typed = try await harness.evaluate("prompt('name?', 'x')", in: tab) as? String
        #expect(typed == "typed")
        #expect(harness.host.alerts == ["sure?", "name?"])

        // An alert loop is cut off after the limit.
        _ = try await harness.evaluate("for (let i = 0; i < 10; i++) alert('spam ' + i); 0", in: tab)
        #expect(harness.host.alerts.count == EngineChoices.dialogLimit)

        // A hidden tab's dialog gets the dismissed answer without reaching the shell.
        let hidden = harness.pool.makeTab()
        try await harness.load("/a", in: hidden)
        let answer = try await harness.evaluate("confirm('hidden?')", in: hidden) as? Bool
        #expect(answer == false)
        #expect(!harness.host.alerts.contains("hidden?"))
    }

    /// A `pushState` page is a visit once per new back-forward item; `replaceState`, an anchor on
    /// the page and a reload add none, and a title set after the push renames that visit.
    @Test func sameDocumentNavigationsAreVisits() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        var visits: [URL] = []
        var renames: [(URL, String)] = []
        tab.onVisit = { url, _ in visits.append(url) }
        tab.onVisitTitleChange = { url, title in renames.append((url, title)) }
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/a", in: tab)
        #expect(visits == [harness.server.url("/a")])

        _ = try await harness.evaluate("history.pushState({}, '', '/a?two'); document.title = 'Two'; 0", in: tab)
        let two = harness.server.url("/a?two")
        try await waitUntil("pushState visit") { visits.count == 2 }
        #expect(visits.last == two)
        try await waitUntil("pushed title") { renames.contains { $0.0 == two && $0.1 == "Two" } }

        _ = try await harness.evaluate("history.replaceState({}, '', '/a?three'); 0", in: tab)
        try await waitUntil("replaced address") { tab.url == harness.server.url("/a?three") }
        _ = try await harness.evaluate("location.hash = 'here'; 0", in: tab)
        try await waitUntil("anchor") { tab.url?.fragment() == "here" }
        // The anchor's own item counts as seen: a `replaceState` on it is no visit either.
        _ = try await harness.evaluate("history.replaceState({}, '', '/a?four'); 0", in: tab)
        try await waitUntil("replaced after the anchor") { tab.url == harness.server.url("/a?four") }
        let webView = try #require(harness.pool.existingWebView(for: tab))
        webView.reload()
        try await waitUntil("reload starts") { webView.isLoading }
        try await waitUntil("reload ends") { !webView.isLoading }
        try await Task.sleep(for: .milliseconds(200))
        #expect(visits.count == 2, "replaceState, an anchor and a reload are no new visits: \(visits)")
    }

    /// An iframe loaded before location went off for Plain is watched at once, not only from its
    /// next load: its request reaches the shell.
    @Test func framesAlreadyLoadedAreWatchedWhenAFeatureGoesOff() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        harness.pool.warmUp()
        // The monitor's first read (the simulator's own answers) lands before the change below,
        // so it can't overwrite it.
        try await waitUntil("first system access read") { !harness.pool.systemAccess.access.isEmpty }
        try #require(!harness.pool.systemAccess.access(.location).isBlocked, "location must start on for this test")
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/framed-b", in: tab)
        try await waitUntil("frame loaded") { harness.server.requests.contains { $0.path == "/b" } }
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.pool.slot(for: tab)?.subframes.isEmpty == false)
        try #require(harness.pool.accessWatch.isEmpty, "nothing watched yet: the frame loaded without the script")

        harness.pool.systemAccess.record(.location, .denied)
        #expect(harness.pool.accessWatch.contains(.location))
        try await Task.sleep(for: .milliseconds(200))
        _ = try await harness.evaluate("frames[0].navigator.geolocation.getCurrentPosition(() => {}, () => {}); 0", in: tab)
        try await waitUntil("the frame's request reached the shell") {
            harness.host.deniedRequests.contains { $0.features == [.location] }
        }

        // A new document starts with no frames of the old one.
        try await harness.load("/a", in: tab)
        #expect(harness.pool.slot(for: tab)?.subframes.isEmpty == true)
    }

    /// Each pane's auxiliary slot holds one web view of the pool's until it is released; a new
    /// view in a slot replaces the one it held, and the panes never share one.
    @Test func auxiliarySlotsHoldAndReleaseTheirWebView() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let pool = harness.pool
        let page = WebViewPool.AuxiliarySlot()
        let sidePane = WebViewPool.AuxiliarySlot()
        var configured = 0
        let first = pool.auxiliaryWebView(in: page) { _ in configured += 1 }
        #expect(pool.auxiliaryWebViewCount == 1)
        do {
            let replacement = pool.auxiliaryWebView(in: page) { _ in configured += 1 }
            #expect(replacement !== first)
            #expect(pool.auxiliaryWebViewCount == 1, "a slot holds one view")
            let side = pool.auxiliaryWebView(in: sidePane, isPrivate: true) { _ in configured += 1 }
            #expect(side !== replacement)
            #expect(pool.auxiliaryWebViewCount == 2)
            pool.releaseAuxiliaryWebView(in: page)
            #expect(pool.auxiliaryWebViewCount == 1)
        }
        pool.releaseAuxiliaryWebView(in: page)
        pool.releaseAuxiliaryWebView(in: sidePane)
        #expect(pool.auxiliaryWebViewCount == 0)
        #expect(configured == 3)
        #expect(pool.existingWebView(for: pool.makeTab()) == nil, "an auxiliary view is never a tab's")
    }

    @Test func fragmentOnlyChangeIsNotAnotherPage() {
        let a = URL(string: "https://example.com/p?q=1")!
        #expect(WebViewPool.Slot.differOnlyInFragment(a, URL(string: "https://example.com/p?q=1#top")!))
        #expect(!WebViewPool.Slot.differOnlyInFragment(a, URL(string: "https://example.com/p?q=2")!))
        #expect(!WebViewPool.Slot.differOnlyInFragment(a, URL(string: "https://example.com/other")!))
    }
}
#endif
