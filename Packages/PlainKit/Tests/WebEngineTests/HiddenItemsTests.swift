#if canImport(UIKit)
import BrowserCore
import Foundation
import PDFKit
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// Hide Distracting Items on real pages: the selectors it keeps, what it refuses, the start
/// script that hides before the first paint, the guard, picking, private tabs. And Full Page's
/// PDF and where the visible part sits in it.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor
struct HiddenItemsTests {
    @Sendable nonisolated static func route(_ request: TestServer.Request) -> TestServer.Response {
        switch request.path {
        case "/clutter":
            return .html(Pages.page(title: "Clutter", body: """
                <div id=promo-box style="height:80px">Promo</div>
                <script>document.title = 'first:' + getComputedStyle(document.getElementById('promo-box')).display</script>
                <aside class="sidebar-ad" style="height:60px">Ad</aside>
                <section id=news><div class="css-1a2b3c4" style="height:60px">Hashed</div></section>
                <div class=card style="height:50px">One</div><div class=card id=c2x style="height:50px">Two</div>
                <main id=article><p>The article.</p><a id=link href="/b">Read on</a></main>
                <div id=cover style="position:fixed;inset:0;opacity:0.01">cover</div>
                <div id=chip style="position:fixed;bottom:0;left:0;width:120px;height:40px;z-index:5"><span id=chiptext>chip</span></div>
                """))
        case "/clutter-big":
            // The same site, where the saved selector now finds a full-screen view.
            return .html(Pages.page(title: "Big", body: "<div id=promo-box style='height:100vh'>Now the page</div>"))
        case "/stubborn":
            // An item whose own inline style insists on showing.
            return .html(Pages.page(title: "Stubborn", body: """
                <div id=promo-box style="display: block !important; height: 80px">Promo</div><main><p>Text</p></main>
                """))
        case "/locked":
            // A page that stopped scrolling under its overlay.
            return .html(Pages.page(title: "Locked", body: """
                <style>html, body { overflow: hidden }</style>
                <div id=overlay-box style="position:fixed;bottom:0;left:0;width:200px;height:120px">Subscribe</div>
                <main><p>Text</p></main>
                """))
        case "/numbers":
            var body = ""
            for i in 0..<400 { body += "<p style='margin:0;height:40px'>Line \(i)</p>" }
            return .html(Pages.page(title: "Numbers", body: body))
        default:
            return Pages.route(request)
        }
    }

    static let look = HiddenItemsLook(accent: .systemBlue, dissolve: 0.3, scale: 0.96, blur: 6, reduceMotion: false)

    private func world(_ webView: WKWebView, _ body: String) async throws -> Any? {
        try await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: UserScripts.world)
    }

    private func display(_ id: String, _ webView: WKWebView) async throws -> String? {
        try await webView.evaluateJavaScript("getComputedStyle(document.getElementById('\(id)')).display") as? String
    }

    private func picking(_ harness: Harness, store: any HiddenItemsStore) async throws -> (Tab, WKWebView, HiddenItemsSession) {
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/clutter", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        let session = try #require(await harness.pool.beginHidingItems(on: tab, look: Self.look))
        return (tab, webView, session)
    }

    @Test func selectorsAreTheMostRobustThatFindOnlyTheItem() async throws {
        let store = InMemoryHiddenItemsStore()
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let (_, webView, session) = try await picking(harness, store: store)
        let selector: (String) async throws -> String? = { query in
            try await self.world(webView, "return __plainHidden.picker.selector(document.querySelector(\"\(query)\"))") as? String
        }
        #expect(try await selector("#promo-box") == "#promo-box", "a stable id")
        #expect(try await selector("aside") == "aside.sidebar-ad", "a stable class")
        #expect(try await selector("#news > div") == "#news div", "a hashed class is skipped; anchored to an id")
        // Two of a kind: an id like "c2x" is fine, the first card needs its position.
        #expect(try await selector(".card") == "body > div.card:nth-of-type(2)")
        await harness.pool.endHidingItems(session, keep: false)
    }

    @Test func refusesThePageItselfAndMostOfTheScreen() async throws {
        let store = InMemoryHiddenItemsStore()
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let (_, webView, session) = try await picking(harness, store: store)
        let refused: (String) async throws -> Bool? = { query in
            try await self.world(webView, "const c = __plainHidden.picker.candidate(document.querySelector(\"\(query)\")); return c ? c.refused : null") as? Bool
        }
        #expect(try await refused("body") == true)
        #expect(try await refused("main") == true, "the main column")
        #expect(try await refused("main p") == false, "an item inside it (an inline ad) is fine")
        #expect(try await refused("#cover") == true, "covers the whole screen")
        #expect(try await refused("#chiptext") == false)
        // The chip's text means the fixed chip.
        let picked = try await world(webView, "return __plainHidden.picker.candidate(document.getElementById('chiptext')).el.id") as? String
        #expect(picked == "chip")
        await harness.pool.endHidingItems(session, keep: false)
    }

    @Test func aTapHidesAndDoneKeepsItForTheSite() async throws {
        let store = InMemoryHiddenItemsStore()
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let (tab, webView, session) = try await picking(harness, store: store)
        async let pick = harness.pool.nextHiddenItem(in: session)
        _ = try await webView.evaluateJavaScript("document.getElementById('promo-box').click()")
        #expect(await pick == .hidden(selector: "#promo-box", unlocksScroll: false))
        // A link tapped while picking hides instead of following.
        async let second = harness.pool.nextHiddenItem(in: session)
        _ = try await webView.evaluateJavaScript("document.querySelector('aside').click()")
        #expect(await second == .hidden(selector: "aside.sidebar-ad", unlocksScroll: false))
        async let third = harness.pool.nextHiddenItem(in: session)
        _ = try await webView.evaluateJavaScript("document.getElementById('link').click()")
        #expect(await third == .hidden(selector: "#link", unlocksScroll: false))
        // The cover over the whole screen is refused.
        async let fourth = harness.pool.nextHiddenItem(in: session)
        _ = try await webView.evaluateJavaScript("document.getElementById('cover').click()")
        #expect(await fourth == .refused)
        try await Task.sleep(for: .milliseconds(450))
        #expect(webView.url?.path() == "/clutter", "nothing navigated")
        #expect(await harness.pool.endHidingItems(session, keep: true) == 3)
        #expect(store.choices.sites["127.0.0.1"] == ["#promo-box", "aside.sidebar-ad", "#link"])
        #expect(harness.pool.hiddenItemCount(for: tab) == 3)
        #expect(webView.allowsLinkPreview, "link previews come back")

        // The next visit: hidden before the first paint, by the start script.
        try await harness.load("/b", in: tab)
        try await harness.load("/clutter", in: tab)
        // The title comes from the page's process in its own message, which can trail the load's.
        try await waitUntil("the page's title") { webView.title?.hasPrefix("first:") == true }
        #expect(webView.title == "first:none", "never shown, not even for a frame")
        #expect(try await display("promo-box", webView) == "none")

        // Show Hidden Items: back without a reload.
        harness.pool.showHiddenItems(on: tab)
        try await waitUntil("shown again") { store.choices.sites.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await display("promo-box", webView) == "block")
    }

    /// A finger's tap: taken on the lift (WebKit holds back the click of a tap that changed what
    /// shows); a press that moved (a scroll) takes nothing.
    @Test func aTapIsTakenOnTheLift() async throws {
        let store = InMemoryHiddenItemsStore()
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let (_, webView, session) = try await picking(harness, store: store)
        // The page's full-screen cover would take every press (it is refused, as it should be).
        _ = try await webView.evaluateJavaScript("document.getElementById('cover').remove(); 0")
        // In a function: two runs in one page can't both declare the same top-level constants.
        let press = { (query: String, dx: Int) in """
            (() => {
              const r = document.querySelector('\(query)').getBoundingClientRect();
              const x = r.left + r.width / 2, y = r.top + r.height / 2;
              const at = (type, dx) => dispatchEvent(new PointerEvent(type, { clientX: x + dx, clientY: y, pointerId: 7,
                isPrimary: true, pointerType: 'touch', bubbles: true }));
              at('pointerdown', 0); at('pointerup', \(dx));
              return 0;
            })()
            """ }
        _ = try await webView.evaluateJavaScript(press("#promo-box", 40))
        async let pick = harness.pool.nextHiddenItem(in: session)
        _ = try await webView.evaluateJavaScript(press("aside", 0))
        #expect(await pick == .hidden(selector: "aside.sidebar-ad", unlocksScroll: false), "the moved press took nothing; the tap did")
        await harness.pool.endHidingItems(session, keep: false)
    }

    @Test func cancelBringsEverythingBack() async throws {
        let store = InMemoryHiddenItemsStore()
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let (_, webView, session) = try await picking(harness, store: store)
        async let pick = harness.pool.nextHiddenItem(in: session)
        _ = try await webView.evaluateJavaScript("document.getElementById('promo-box').click()")
        _ = await pick
        // Mid-dissolve.
        await harness.pool.endHidingItems(session, keep: false)
        #expect(try await display("promo-box", webView) == "block")
        let opacity = try await webView.evaluateJavaScript("document.getElementById('promo-box').style.opacity") as? String
        #expect(opacity == "", "the page's own styles are back")
        #expect(store.choices.sites.isEmpty)
    }

    @Test func aRuleThatFindsThePageIsDroppedAndNewNodesAreHidden() async throws {
        let store = InMemoryHiddenItemsStore()
        store.setItems(["main", "aside.sidebar-ad"], forSite: "127.0.0.1")
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/clutter", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        try await waitUntil("guard ran") { true }
        #expect(try await display("article", webView) == "block", "the main column is never hidden")
        #expect(try await webView.evaluateJavaScript("getComputedStyle(document.querySelector('aside')).display") as? String == "none")
        // A single-page app adding the item later.
        _ = try await webView.evaluateJavaScript("""
            const a = document.createElement('aside'); a.className = 'sidebar-ad'; a.id = 'late';
            document.body.appendChild(a); document.documentElement.querySelectorAll('style[data-plain]').length
            """)
        #expect(try await display("late", webView) == "none")
    }

    /// After a relaunch (the store already holds the site), Show Hidden Items reaches the open page.
    @Test func showHiddenItemsAfterARelaunchReachesTheOpenPage() async throws {
        let store = InMemoryHiddenItemsStore()
        store.setItems(["#promo-box"], forSite: "127.0.0.1")
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/clutter", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        #expect(try await display("promo-box", webView) == "none")
        harness.pool.showHiddenItems(on: tab)
        var shown = false
        for _ in 0..<40 where !shown {
            try await Task.sleep(for: .milliseconds(50))
            shown = try await display("promo-box", webView) == "block"
        }
        #expect(shown, "the open page shows it again without a reload")
    }

    /// The page leaves before Done reaches it: what was picked is still kept.
    @Test func picksSurviveThePageLeaving() async throws {
        let store = InMemoryHiddenItemsStore()
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let (tab, webView, session) = try await picking(harness, store: store)
        async let pick = harness.pool.nextHiddenItem(in: session)
        _ = try await webView.evaluateJavaScript("document.getElementById('promo-box').click()")
        _ = await pick
        try await harness.load("/b", in: tab)
        #expect(await harness.pool.endHidingItems(session, keep: true) == 1)
        #expect(store.choices.sites["127.0.0.1"] == ["#promo-box"])
    }

    @Test func aSecondTapMidDissolveThenCancelLeavesTheItemAsItWas() async throws {
        let store = InMemoryHiddenItemsStore()
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let (_, webView, session) = try await picking(harness, store: store)
        async let first = harness.pool.nextHiddenItem(in: session)
        _ = try await webView.evaluateJavaScript("document.getElementById('promo-box').click()")
        _ = await first
        async let second = harness.pool.nextHiddenItem(in: session)
        _ = try await webView.evaluateJavaScript("document.getElementById('promo-box').click()")
        #expect(await second == .refused, "already going")
        await harness.pool.endHidingItems(session, keep: false)
        #expect(try await display("promo-box", webView) == "block")
        let styles = try await webView.evaluateJavaScript("document.getElementById('promo-box').getAttribute('style')") as? String
        #expect(styles == "height: 80px;", "the page's own style, nothing of the dissolve: \(styles ?? "nil")")
    }

    @Test func aSelectorThatNowFindsMostOfTheScreenIsDropped() async throws {
        let store = InMemoryHiddenItemsStore()
        store.setItems(["#promo-box", "#late"], forSite: "127.0.0.1")
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/clutter-big", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        #expect(try await display("promo-box", webView) == "block", "a page-size view is never hidden")
        // A page that swaps its body later is still guarded: a rule that now finds its main column goes.
        _ = try await webView.evaluateJavaScript("""
            const body = document.createElement('body');
            body.innerHTML = '<main id=late><p>New page</p></main>';
            document.documentElement.replaceChild(body, document.body); 0
            """)
        try await Task.sleep(for: .milliseconds(1300))
        #expect(try await display("late", webView) == "block")
    }

    @Test func anItemThatInsistsOnShowingIsStillHidden() async throws {
        let store = InMemoryHiddenItemsStore()
        store.setItems(["#promo-box"], forSite: "127.0.0.1")
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/stubborn", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        #expect(try await display("promo-box", webView) == "none", "inline !important loses too")
        // The page insists again later: answered at once.
        _ = try await webView.evaluateJavaScript("document.getElementById('promo-box').style.setProperty('display', 'flex', 'important'); 0")
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await display("promo-box", webView) == "none", "a later inline !important loses too")
        harness.pool.showHiddenItems(on: tab)
        var shown = false
        for _ in 0..<40 where !shown {
            try await Task.sleep(for: .milliseconds(50))
            shown = try await display("promo-box", webView) == "flex"
        }
        #expect(shown)
        try await Task.sleep(for: .milliseconds(400))
        let inline = try await webView.evaluateJavaScript(
            "const s = document.getElementById('promo-box').style; s.getPropertyValue('display') + ' ' + s.getPropertyPriority('display')"
        ) as? String
        #expect(inline == "flex important", "the page's own (latest) inline value is back: \(inline ?? "nil")")
    }

    /// Done while a pick's reply is still on its way: it is kept, with the scroll lock it lifts.
    @Test func donePicksUpAPickStillQueued() async throws {
        let store = InMemoryHiddenItemsStore()
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/locked", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        let session = try #require(await harness.pool.beginHidingItems(on: tab, look: Self.look))
        // Nobody asked for the next pick: it waits in the page's queue.
        _ = try await webView.evaluateJavaScript("document.getElementById('overlay-box').click(); 0")
        #expect(await harness.pool.endHidingItems(session, keep: true) == 1)
        #expect(store.choices.sites["127.0.0.1"] == ["#overlay-box", HiddenItemsChoices.unlockScroll])
        try await Task.sleep(for: .milliseconds(100))
        let overflow = try await webView.evaluateJavaScript("getComputedStyle(document.body).overflowY") as? String
        #expect(overflow == "auto", "the page scrolls again")
    }

    @Test func privateTabsKeepTheirItemsInMemoryOnly() async throws {
        let store = InMemoryHiddenItemsStore()
        let harness = try await Harness(hiddenItems: store, route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/clutter", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        let session = try #require(await harness.pool.beginHidingItems(on: tab, look: Self.look))
        async let pick = harness.pool.nextHiddenItem(in: session)
        _ = try await webView.evaluateJavaScript("document.getElementById('promo-box').click()")
        _ = await pick
        #expect(await harness.pool.endHidingItems(session, keep: true) == 1)
        #expect(store.choices.sites.isEmpty, "nothing private reaches the app's store")
        #expect(harness.pool.hiddenItemCount(for: tab) == 1)
        let regular = harness.pool.makeTab()
        #expect(harness.pool.hiddenItemCount(for: regular) == 0)
        harness.pool.endPrivateSession()
        #expect(harness.pool.hiddenItemsChoices(isPrivate: true).sites.isEmpty, "gone with the private session")
    }

    // MARK: Full Page

    @Test func locatesTheVisiblePartInThePDF() {
        let one = [CGRect(x: 0, y: 0, width: 390, height: 3000)]
        #expect(FullPagePDF.locate(CGRect(x: 0, y: 0, width: 390, height: 700), in: one)
            == .init(page: 0, rect: CGRect(x: 0, y: 2300, width: 390, height: 700)))
        #expect(FullPagePDF.locate(CGRect(x: 0, y: 2300, width: 390, height: 700), in: one).rect.minY == 0)
        // Two slices: the top of the view is in the second.
        let two = [CGRect(x: 0, y: 0, width: 390, height: 14400), CGRect(x: 0, y: 0, width: 390, height: 1000)]
        #expect(FullPagePDF.locate(CGRect(x: 0, y: 14500, width: 390, height: 700), in: two)
            == .init(page: 1, rect: CGRect(x: 0, y: 200, width: 390, height: 700)))
        // Straddling the cut: clipped to the first slice.
        #expect(FullPagePDF.locate(CGRect(x: 0, y: 14000, width: 390, height: 700), in: two)
            == .init(page: 0, rect: CGRect(x: 0, y: 0, width: 390, height: 400)))
    }

    @Test func theViewportMapsOntoThePDFWhateverItsUnits() {
        let viewport = FullPagePDF.Viewport(visible: CGRect(x: 0, y: 3000, width: 390, height: 700), content: CGSize(width: 390, height: 9000))
        // A PDF painted at two thirds of the points (a page zoom of 150%): the same part of it.
        let rect = FullPagePDF.documentRect(viewport, pages: [CGRect(x: 0, y: 0, width: 260, height: 6000)])
        #expect(abs(rect.minY - 2000) < 0.01 && abs(rect.width - 260) < 0.01 && abs(rect.height - 2000.0 / 3 * 0.7) < 0.01)
    }

    /// Returns once the web view's scroll view shows CSS pixel `y` at its top: it hears of a scroll
    /// the page made after the page itself does. Its own change notices (KVO), not a poll.
    private func scrollViewReaches(_ y: Double, in webView: WKWebView) async throws {
        let height = try await webView.evaluateJavaScript("document.documentElement.scrollHeight") as? Double ?? 0
        try #require(height > 0)
        let scroll = webView.scrollView
        let reached = { () -> Bool in
            guard scroll.contentSize.height > 0 else { return false }
            let points = scroll.contentSize.height / height
            return abs(scroll.contentOffset.y + scroll.adjustedContentInset.top - y * points) < 2 * points
        }
        let (changes, change) = AsyncStream<Void>.makeStream()
        let offset = scroll.observe(\.contentOffset) { _, _ in change.yield() }
        let size = scroll.observe(\.contentSize) { _, _ in change.yield() }
        defer { offset.invalidate(); size.invalidate(); change.finish() }
        if reached() { return }
        let deadline = Task {
            try await ContinuousClock().sleep(for: .seconds(10))
            change.finish()
        }
        defer { deadline.cancel() }
        for await _ in changes where reached() { return }
        guard reached() else {
            throw Timeout(what: "scrollView to reach y=\(y) (contentOffset=\(scroll.contentOffset), adjustedContentInset=\(scroll.adjustedContentInset), contentSize=\(scroll.contentSize), scrollHeight=\(height))")
        }
        try Task.checkCancellation()
    }

    /// At 100%, and at a page zoom either side of it (Zoom − % +), the editor opens on what was on screen.
    @Test(arguments: [1.0, 0.85, 1.5])
    func fullPageIsTheWholePageWithTheVisiblePartLocated(zoom: Double) async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/numbers", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        harness.pool.setPageZoom(zoom, for: tab)
        // Events, not guessed times (a loaded host laid the zoom out after the scroll, which then
        // moved, batch b57): the page's CSS width says the zoom is laid out, the scroll's own
        // frames say it landed, and the scroll view (where `FullPagePDF.viewport` reads the place)
        // says it heard of it.
        let cssWidth = webView.bounds.width / zoom
        let scrollY = try await webView.callAsyncJavaScript("""
            await new Promise((done, fail) => {
                const laidOut = () => Math.abs(window.innerWidth - width) < 2;
                if (laidOut()) return done();
                const check = () => {
                    if (laidOut()) {
                        clearTimeout(timer);
                        removeEventListener("resize", check);
                        done();
                    }
                };
                const timer = setTimeout(() => {
                    removeEventListener("resize", check);
                    fail(new Error(`resize timed out: innerWidth=${window.innerWidth}, expected=${width}, scrollY=${window.scrollY}`));
                }, 10000);
                addEventListener("resize", check);
            });
            window.scrollTo(0, 4000);
            await new Promise((done, fail) => {
                let raf = 0;
                const timer = setTimeout(() => {
                    cancelAnimationFrame(raf);
                    fail(new Error(`animation frames timed out: innerWidth=${window.innerWidth}, expected=${width}, scrollY=${window.scrollY}`));
                }, 5000);
                raf = requestAnimationFrame(() => {
                    raf = requestAnimationFrame(() => {
                        clearTimeout(timer);
                        done();
                    });
                });
            });
            return window.scrollY;
            """, arguments: ["width": cssWidth], contentWorld: .page) as? Double ?? 0
        try #require(abs(scrollY - 4000) < 2, "scrolled to line 100 at \(zoom): got \(scrollY)")
        try await scrollViewReaches(4000, in: webView)
        let made = try #require(await FullPagePDF.make(from: webView, viewport: FullPagePDF.viewport(of: webView)))
        let document = try #require(PDFDocument(data: made.data))
        #expect((document.string ?? "").contains("Line 399"), "the whole page")
        let page = try #require(document.page(at: made.location.page))
        let shown = page.selection(for: made.location.rect)?.string ?? ""
        #expect(shown.hasPrefix("Line 100") || shown.hasPrefix("Line 99\n") || shown.hasPrefix("Line 101"),
                "the rect starts at what was on screen at \(zoom): \(shown.prefix(30))")
    }
}
#endif
