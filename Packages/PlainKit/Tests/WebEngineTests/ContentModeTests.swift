#if canImport(UIKit)
import BrowserCore
import Foundation
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// Desktop or mobile across the fold, on a real web view: the pane's size changes the way a fold
/// does, then the shell's `panesWillChange()` / `panesDidChange()`.
@Suite(.serialized) @MainActor
struct ContentModeTests {
    static let inner = CGSize(width: 951, height: 669)
    static let outer = CGSize(width: 382, height: 580)

    private func fold(_ harness: Harness, to size: CGSize) {
        harness.pool.panesWillChange()
        harness.container.frame.size = size
        harness.container.layoutIfNeeded()
        harness.pool.panesDidChange()
    }

    /// Set in the page: gone after a reload.
    private func mark(_ harness: Harness, _ tab: Tab) async throws {
        _ = try await harness.evaluate("window.plainMark = 1; 1", in: tab)
    }

    private func isMarked(_ harness: Harness, _ tab: Tab) async throws -> Bool {
        try await harness.evaluate("window.plainMark === 1", in: tab) as? Bool ?? false
    }

    private func platform(_ harness: Harness, _ tab: Tab) async throws -> String {
        try await harness.evaluate("navigator.platform", in: tab) as? String ?? ""
    }

    /// The paragraph at the top of the visible page.
    private func topParagraph(_ harness: Harness, _ tab: Tab) async throws -> String {
        try await harness.evaluate("""
            (() => { const el = document.elementFromPoint(innerWidth / 2, 2);
              return (el && el.textContent || '').slice(0, 9); })()
            """, in: tab) as? String ?? ""
    }

    /// Scrolls paragraph 60 to the top of the page and waits until both sides of WebKit have it
    /// there: the page (the web process) and the scroll view (the app's).
    ///
    /// A script's scroll moves the page in the web process at once, but the scroll view can only
    /// follow once the page's first layer tree gave it the page's height. The load ends before
    /// that on a busy simulator, and the scroll view then answers a scroll with its own place,
    /// the top, which the page takes back. So the page's height comes first, and the scroll
    /// counts when the scroll view is where the page says it is.
    private func scrollToParagraph60(_ harness: Harness, _ tab: Tab) async throws {
        let webView = try #require(harness.pool.existingWebView(for: tab))
        let scrollView = webView.scrollView
        if scrollView.contentSize.height <= webView.bounds.height {
            report("the load ended before the scroll view had the page's height (\(scrollView.contentSize.height))")
        }
        try await waitUntil("the page's height in the scroll view") {
            scrollView.contentSize.height > webView.bounds.height * 2
        }
        _ = try await harness.evaluate("document.querySelectorAll('p')[59].scrollIntoView(); 1", in: tab)
        let deadline = ContinuousClock.now + .seconds(15)
        while true {
            let scrollY = (try await harness.evaluate("scrollY", in: tab) as? NSNumber)?.doubleValue ?? 0
            let offset = (scrollView.contentOffset.y + scrollView.adjustedContentInset.top) / max(scrollView.zoomScale, 0.01)
            if scrollY > webView.bounds.height, abs(offset - scrollY) < 2 { break }
            if ContinuousClock.now > deadline {
                throw Timeout(what: "the scroll in the scroll view (page at \(scrollY), scroll view at \(offset))")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let top = try await topParagraph(harness, tab)
        let scrolledPlace = await place(harness, tab)
        #expect(top.hasPrefix("Para 60") || top.hasPrefix("Site"), "top paragraph \(top), \(scrolledPlace)")
    }

    /// Where the page is, for a failure's message: the page's own scroll and the scroll view's.
    private func place(_ harness: Harness, _ tab: Tab) async -> String {
        guard let webView = harness.pool.existingWebView(for: tab) else { return "no web view" }
        let scrollY = (try? await harness.evaluate("Math.round(scrollY) + ' of ' + document.documentElement.scrollHeight", in: tab)) as? String
        let scrollView = webView.scrollView
        return "page at \(scrollY ?? "?"), scroll view at \(Int(scrollView.contentOffset.y)) of \(Int(scrollView.contentSize.height)), zoom \(scrollView.zoomScale)"
    }

    private func settle(_ tab: Tab, _ harness: Harness) async throws {
        try await Task.sleep(for: FixedChoices.contentModeSettleDelay + .milliseconds(150))
        try await waitUntil("switch done", timeout: .seconds(10)) {
            !tab.isLoading && harness.pool.slot(for: tab)?.contentMode.running == nil
        }
    }

    /// Waits for `mode`, saying why the page kept its mode if it never comes.
    private func waitForMode(_ mode: ContentMode, _ tab: Tab, _ harness: Harness) async throws {
        do {
            try await waitUntil("\(mode)", timeout: .seconds(10)) { tab.contentMode == mode }
        } catch {
            report("kept: \(String(describing: harness.pool.slot(for: tab)?.contentMode.lastKept))")
            throw error
        }
    }

    /// The iPhone's rule (the Duo): as Safari, mobile on both screens. A fold and an unfold change
    /// nothing, so the page is never reloaded; a site's Desktop Site choice holds on both screens.
    @Test func onAnIPhoneTheFoldNeverSwitchesOrReloads() async throws {
        let harness = try await Harness(paneSize: Self.inner, widePanesGetDesktop: false)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/fold", in: tab)
        #expect(tab.contentMode == .mobile)
        #expect(try await platform(harness, tab) != "MacIntel")
        try await mark(harness, tab)
        fold(harness, to: Self.outer)
        try await settle(tab, harness)
        fold(harness, to: Self.inner)
        try await settle(tab, harness)
        #expect(tab.contentMode == .mobile)
        #expect(try await isMarked(harness, tab), "a fold reloaded a page whose mode did not change")

        tab.setContentModeOverride(.desktop)
        try await waitForMode(.desktop, tab, harness)
        try await waitUntil("desktop reload", timeout: .seconds(10)) { !tab.isLoading }
        try await mark(harness, tab)
        fold(harness, to: Self.outer)
        try await settle(tab, harness)
        #expect(tab.contentMode == .desktop)
        #expect(try await isMarked(harness, tab), "a fold reloaded a page with a site choice")
    }

    /// What an opener writes into a window has no address to load it from again: Plain never
    /// reloads it, as it comes on screen or as its pane changes. Written over the empty document, a page
    /// still on its way, or (`later`) a page that is in.
    @Test(arguments: ["", "/a", "/slow"], [true, false])
    func aWrittenWindowIsNeverReloaded(address: String, later: Bool) async throws {
        let harness = try await Harness(paneSize: Self.inner) { request in
            request.path == "/slow" ? .html("", headers: ["X-Never-Answers": "1"]) : Pages.route(request)
        }
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/b", in: tab)
        let write = "window.child.document.write('<h1>Written</h1>');"
        _ = try await harness.evaluate("window.child = window.open('\(address)'); \(later ? "" : write) 0", in: tab)
        let child = try #require(harness.host.opened.last?.child)
        let webView = try #require(harness.pool.existingWebView(for: child))
        if later {
            if address == "/a" {
                try await harness.waitForLoad(of: harness.server.url("/a"), in: child)
            } else if address == "/slow" {
                try await waitUntil("asked for") { harness.server.requests.contains { $0.path == "/slow" } }
            }
            _ = try await harness.evaluate("\(write) 0", in: tab)
        }
        // WebKit gives the document its writer's address: to Plain it looks like that page.
        try await waitUntil("written") { webView.url == harness.server.url("/b") && !webView.isLoading }
        let asked = { harness.server.requests.filter { $0.path != "/favicon.ico" }.count }
        let before = asked()

        harness.pool.detach(tab)
        harness.pool.attach(child, to: harness.container)
        try await waitUntil("checked as it came on screen") { harness.pool.slot(for: child)?.contentMode.lastKept == .written }
        harness.pool.slot(for: child)?.contentMode.lastKept = nil
        fold(harness, to: Self.outer)
        try await settle(child, harness)
        fold(harness, to: Self.inner)
        try await waitUntil("checked after the fold") { harness.pool.slot(for: child)?.contentMode.lastKept == .written }

        #expect(harness.pool.slot(for: child)?.contentMode.lastStart == nil)
        #expect(asked() == before)
        #expect(try await harness.evaluate("document.body.innerText", in: child) as? String == "Written")
        // The window's next page has the pane's mode, and follows it as any page does.
        try await harness.load("/long", in: child)
        #expect(child.contentMode == .desktop)
        fold(harness, to: Self.outer)
        try await waitForMode(.mobile, child, harness)
    }

    /// A page that gave itself another address is still a page to load again: it follows the fold.
    @Test(arguments: ["history.replaceState(0, '', '/long?own')", "history.pushState(0, '', '/long?own#place')", "location.hash = 'place'"])
    func aPageThatChangedItsAddressStillSwitches(script: String) async throws {
        let harness = try await Harness(paneSize: Self.inner)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/long", in: tab)
        _ = try await harness.evaluate("\(script); 0", in: tab)
        try await waitUntil("the address") { tab.url != harness.server.url("/long") }
        fold(harness, to: Self.outer)
        try await waitForMode(.mobile, tab, harness)
    }

    @Test func foldSwitchesToMobileAndBackKeepingTheParagraph() async throws {
        let harness = try await Harness(paneSize: Self.inner)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/long", in: tab)
        #expect(tab.contentMode == .desktop)
        #expect(try await platform(harness, tab) == "MacIntel")
        try await scrollToParagraph60(harness, tab)
        let before = try await topParagraph(harness, tab)
        try await mark(harness, tab)

        let folded = ContinuousClock.now
        fold(harness, to: Self.outer)
        // Nothing happens before the fold has settled: the pages are checked the full settle delay
        // after it, and the switch starts no sooner, by the time it recorded itself. (A 200 ms
        // sleep, then a look at the page, raced the 450 ms delay on a loaded Mac: the sleep and
        // the page's answer together can take longer.)
        #expect(tab.contentMode == .desktop && !tab.isLoading)
        let check = try #require(harness.pool.modeChecks.pendingDeadline)
        #expect(check - folded >= FixedChoices.contentModeSettleDelay)
        try await waitForMode(.mobile, tab, harness)
        try await settle(tab, harness)
        let start = try #require(harness.pool.slot(for: tab)?.contentMode.lastStart)
        #expect(start.at - folded >= FixedChoices.contentModeSettleDelay)
        // The page's picture covered the reload from its start.
        #expect(start.covered)
        // The picture fades (`contentModeCrossfade`), then leaves the container.
        try await waitUntil("the picture is gone", timeout: .seconds(2)) { harness.container.subviews.count == 1 }
        #expect(try await platform(harness, tab) != "MacIntel")
        #expect(!(try await isMarked(harness, tab)))
        let afterFold = try await topParagraph(harness, tab)
        report("top paragraph: before \(before), after fold \(afterFold)")
        let afterFoldPlace = await place(harness, tab)
        #expect(afterFold.hasPrefix("Para 60") || afterFold.hasPrefix("Para 59") || afterFold.hasPrefix("Para 61"), "top paragraph \(afterFold), \(afterFoldPlace)")
        #expect(tab.canGoBack == false, "a switch adds no history")

        fold(harness, to: Self.inner)
        try await waitForMode(.desktop, tab, harness)
        try await settle(tab, harness)
        #expect(try await platform(harness, tab) == "MacIntel")
        let afterUnfold = try await topParagraph(harness, tab)
        report("top paragraph after unfold \(afterUnfold)")
        let afterUnfoldPlace = await place(harness, tab)
        #expect(afterUnfold.hasPrefix("Para 60") || afterUnfold.hasPrefix("Para 59") || afterUnfold.hasPrefix("Para 61"), "top paragraph \(afterUnfold), \(afterUnfoldPlace)")
    }

    /// What covers the page's top may change with its width: nothing over a wide page without its bars,
    /// the status row over a narrow one. The first line under it stays the first, both ways, also where
    /// the site holds a header there. Counted twice, the change moved the page by as much again.
    @Test(arguments: ["/long", "/long-sticky"])
    func theLineStaysUnderATopThatChanges(path: String) async throws {
        let harness = try await Harness(paneSize: Self.inner)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load(path, in: tab)
        try await scrollToParagraph60(harness, tab)
        let before = try await firstLine(harness, tab)

        harness.pool.panesWillChange()
        harness.pool.setObscuredTop(53, for: tab)
        fold(harness, to: Self.outer)
        try await waitForMode(.mobile, tab, harness)
        try await settle(tab, harness)
        let narrow = try await firstLine(harness, tab)

        harness.pool.panesWillChange()
        harness.pool.setObscuredTop(0, for: tab)
        fold(harness, to: Self.inner)
        try await waitForMode(.desktop, tab, harness)
        try await settle(tab, harness)
        let wide = try await firstLine(harness, tab)
        report("\(path): line \(before) narrow \(narrow) wide \(wide)")
        #expect(narrow.number == before.number)
        #expect(abs(narrow.top - before.top) < 4)
        #expect(wide.number == before.number)
        #expect(abs(wide.top - before.top) < 4)
    }

    /// The paragraph at the page's top edge, behind a header too, and where it begins.
    private func firstLine(_ harness: Harness, _ tab: Tab) async throws -> (number: Int, top: Double) {
        let found = try await harness.evaluate("""
            (() => { const all = [...document.querySelectorAll('p')];
              const index = all.findIndex((p) => p.getBoundingClientRect().bottom > 1);
              return [index + 1, all[index].getBoundingClientRect().top]; })()
            """, in: tab) as? [NSNumber] ?? []
        return (found.first?.intValue ?? 0, found.last?.doubleValue ?? 0)
    }

    /// The Duo's unfold: the safe area makes the page wider (and reflows it) a few frames before
    /// the resize is announced. The place put back is the one read at that first notice.
    @Test func unfoldKeepsThePlaceReadBeforeTheFirstReflow() async throws {
        let harness = try await Harness(paneSize: Self.outer)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/long", in: tab)
        #expect(tab.contentMode == .mobile)
        try await scrollToParagraph60(harness, tab)

        // The first notice, then the wider page, then the announced resize. On the device these
        // are a few frames apart, well inside the settle delay. Here the page's reflow is waited
        // for, however long a busy simulator takes. With the app's delay a slow answer lets the
        // check run between the notice and the resize: the place is then forgotten and read
        // again at the resize, from the page as the reflow left it, which is not what a fold does.
        harness.pool.modeChecks.settleDelay = .seconds(60)
        harness.pool.panesMayChange()
        harness.container.frame.size = CGSize(width: 520, height: Self.outer.height)
        harness.container.layoutIfNeeded()
        let deadline = ContinuousClock.now + .seconds(15)
        while try await harness.evaluate("innerWidth", in: tab) as? Int != 520 {
            if ContinuousClock.now > deadline { throw Timeout(what: "the page 520 pt wide") }
            try await Task.sleep(for: .milliseconds(20))
        }
        report("top paragraph after the first reflow \(try await topParagraph(harness, tab))")
        harness.pool.modeChecks.settleDelay = FixedChoices.contentModeSettleDelay
        fold(harness, to: Self.inner)
        try await waitForMode(.desktop, tab, harness)
        try await settle(tab, harness)
        let after = try await topParagraph(harness, tab)
        report("top paragraph after unfold \(after)")
        let afterPlace = await place(harness, tab)
        #expect(after.hasPrefix("Para 60") || after.hasPrefix("Para 59") || after.hasPrefix("Para 61"), "top paragraph \(after), \(afterPlace)")
    }

    @Test func theProbeAnswers() async throws {
        let harness = try await Harness(paneSize: Self.inner)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/long", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        do {
            let answer = try await webView.callAsyncJavaScript(
                ContentModeScripts.probe, arguments: ["topInset": 0.0], in: nil, contentWorld: UserScripts.world
            )
            report("probe: \(String(describing: answer))")
            let probe = try #require((answer as? [String: Any]).map(ContentModeProbe.init))
            #expect(probe.isDesktop == true)
            #expect(!probe.hasTypedInput)
            #expect(!probe.isEditing)
        } catch {
            report("probe error: \(error)")
            throw error
        }
    }

    @Test func typedTextKeepsTheModeUntilTheNextNavigation() async throws {
        let harness = try await Harness(paneSize: Self.inner)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/long", in: tab)
        _ = try await harness.evaluate("document.getElementById('field').value = 'typed'; 1", in: tab)
        try await mark(harness, tab)
        fold(harness, to: Self.outer)
        try await Task.sleep(for: FixedChoices.contentModeSettleDelay + .milliseconds(600))
        #expect(try await isMarked(harness, tab), "no reload")
        #expect(tab.contentMode == .desktop)
        #expect(try await harness.evaluate("document.getElementById('field').value", in: tab) as? String == "typed")
        // The next page gets the pane's mode.
        try await harness.load("/a", in: tab)
        #expect(tab.contentMode == .mobile)
    }

    @Test func aChangedChoiceAndAFocusedFieldKeepTheMode() async throws {
        let harness = try await Harness(paneSize: Self.inner)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/long", in: tab)
        _ = try await harness.evaluate("document.getElementById('pick').selectedIndex = 1; 1", in: tab)
        try await mark(harness, tab)
        fold(harness, to: Self.outer)
        try await Task.sleep(for: FixedChoices.contentModeSettleDelay + .milliseconds(600))
        #expect(try await isMarked(harness, tab))

        try await harness.load("/long", in: tab)
        #expect(tab.contentMode == .mobile)
        _ = try await harness.evaluate("document.getElementById('field').focus(); 1", in: tab)
        try await mark(harness, tab)
        fold(harness, to: Self.inner)
        try await Task.sleep(for: FixedChoices.contentModeSettleDelay + .milliseconds(600))
        #expect(try await isMarked(harness, tab))
        #expect(tab.contentMode == .mobile)
    }

    @Test func aFoldThenAQuickUnfoldDoesNothing() async throws {
        let harness = try await Harness(paneSize: Self.inner)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/long", in: tab)
        try await mark(harness, tab)
        fold(harness, to: Self.outer)
        try await Task.sleep(for: .milliseconds(150))
        fold(harness, to: Self.inner)
        try await Task.sleep(for: FixedChoices.contentModeSettleDelay + .milliseconds(600))
        #expect(try await isMarked(harness, tab))
        #expect(tab.contentMode == .desktop)
    }

    @Test func aSiteChoiceWinsOverTheFold() async throws {
        let harness = try await Harness(paneSize: Self.inner)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/long", in: tab)
        tab.setContentModeOverride(.mobile)
        try await waitUntil("mobile by choice") { tab.contentMode == .mobile && !tab.isLoading }
        try await mark(harness, tab)
        fold(harness, to: Self.outer)
        try await Task.sleep(for: FixedChoices.contentModeSettleDelay + .milliseconds(400))
        fold(harness, to: Self.inner)
        try await Task.sleep(for: FixedChoices.contentModeSettleDelay + .milliseconds(600))
        #expect(try await isMarked(harness, tab), "the choice holds open and closed")
        #expect(tab.contentMode == .mobile)
    }

    @Test func aBackgroundTabSwitchesWhenItComesOnScreen() async throws {
        let harness = try await Harness(paneSize: Self.inner)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/long", in: tab)
        #expect(tab.contentMode == .desktop)
        harness.pool.detach(tab)
        fold(harness, to: Self.outer)
        try await Task.sleep(for: FixedChoices.contentModeSettleDelay + .milliseconds(300))
        #expect(tab.contentMode == .desktop, "a hidden tab waits")
        harness.pool.attach(tab, to: harness.container)
        try await waitForMode(.mobile, tab, harness)
        try await settle(tab, harness)
        #expect(try await platform(harness, tab) != "MacIntel")
    }

    @Test func aPageFromTheBackForwardCacheIsCheckedToo() async throws {
        let harness = try await Harness(paneSize: Self.inner)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/long", in: tab)
        _ = try await harness.evaluate("document.getElementById('field').value = 'keep me'; 1", in: tab)
        fold(harness, to: Self.outer)
        try await Task.sleep(for: FixedChoices.contentModeSettleDelay + .milliseconds(300))
        #expect(tab.contentMode == .desktop)
        try await harness.load("/a", in: tab)
        #expect(tab.contentMode == .mobile)
        tab.goBack()
        try await waitUntil("back") { tab.title == "Long" && !tab.isLoading }
        try await Task.sleep(for: FixedChoices.contentModeAttachDelay + .milliseconds(500))
        let platformNow = try await platform(harness, tab)
        report("back to the long page: platform \(platformNow), tab mode \(tab.contentMode), kept \(String(describing: harness.pool.slot(for: tab)?.contentMode.lastKept))")
        // Whatever WebKit served (its cache or a fresh load), the tab says which mode shows.
        #expect((platformNow == "MacIntel") == (tab.contentMode == .desktop))
    }
}
#endif
