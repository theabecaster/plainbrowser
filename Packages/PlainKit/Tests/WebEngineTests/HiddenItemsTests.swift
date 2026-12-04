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
        let got = await pick
        let state = try await webView.callAsyncJavaScript(
            "const P = __plainHidden.picker; return JSON.stringify({on: P.on, queue: P.queue, down: P.down, target: P.target ? P.target.el.className : null})",
            arguments: [:], in: nil, contentWorld: UserScripts.world
        ) as? String
        #expect(got == .hidden(selector: "aside.sidebar-ad", unlocksScroll: false), "the moved press took nothing; the tap did: \(String(describing: got)) \(state ?? "")")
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

    @Test func fullPageIsTheWholePageWithTheVisiblePartLocated() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/numbers", in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        webView.scrollView.setContentOffset(CGPoint(x: 0, y: 4000 - webView.scrollView.adjustedContentInset.top), animated: false)
        let visible = FullPagePDF.visibleRect(of: webView)
        #expect(abs(visible.minY - 4000) < 1)
        let made = try #require(await FullPagePDF.make(from: webView, visible: visible))
        let document = try #require(PDFDocument(data: made.data))
        #expect((document.string ?? "").contains("Line 399"), "the whole page")
        let page = try #require(document.page(at: made.location.page))
        let shown = page.selection(for: made.location.rect)?.string ?? ""
        #expect(shown.contains("Line 100"), "the rect is what was on screen: \(shown.prefix(40))")
        #expect(!shown.contains("Line 90\n"))
    }
}
#endif
