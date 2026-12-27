#if canImport(UIKit)
import BrowserCore
import Foundation
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// The line the reader is on stays at its distance from the page's top edge while a fold, a turn or
/// a window's resize lays the page out for another width (`ContentModeScripts.holdLine`).
@Suite(.serialized) @MainActor
struct LineHoldTests {
    private static let inner = CGSize(width: 951, height: 669)
    private static let outer = CGSize(width: 382, height: 580)

    @Sendable nonisolated private static func route(_ request: TestServer.Request) -> TestServer.Response {
        let style = switch request.path {
        case "/header": "header{position:sticky;top:0;height:50px;background:#eee}"
        case "/snap": "html{scroll-snap-type:y mandatory}p{scroll-snap-align:start}"
        // A site whose wide layout is another one, with a smooth scroll of its own.
        case "/columns": "html{scroll-behavior:smooth}@media(min-width:700px){nav{float:left;width:220px;height:900px}main{margin-left:270px;font-size:19px}}"
        default: ""
        }
        if request.path == "/pictures" {
            let picture = "<img width=1200 height=700 src=\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='1200' height='700'/%3E\">"
            return .html("<!doctype html><meta name=viewport content='width=device-width'><style>body{margin:0}img{display:block;width:100%;height:auto}</style>"
                + "<main>\(String(repeating: picture, count: 60))</main>")
        }
        let paragraphs = (1...60).map {
            "<p>Para \($0). " + String(repeating: "The text sets the pace and the margins give it <a href='#'>room</a> to breathe. ", count: 2 + $0 % 5) + "</p>"
        }
        return .html("<!doctype html><meta name=viewport content='width=device-width'><style>body{font:17px -apple-system;margin:20px}\(style)</style>"
            + "<header>Header</header><input id=field><nav>Sections</nav><main>\(paragraphs.joined())</main>")
    }

    private func open(_ path: String, scrolledTo y: Int) async throws -> (Harness, Tab, WKWebView) {
        let harness = try await Harness(paneSize: Self.outer, widePanesGetDesktop: false, route: Self.route)
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load(path, in: tab)
        let webView = try #require(harness.pool.existingWebView(for: tab))
        try await waitUntil("the page's height in the scroll view") { webView.scrollView.contentSize.height > 3000 }
        _ = try await harness.evaluate("scrollTo({ top: \(y), behavior: 'instant' }); 1", in: tab)
        try await waitUntil("the scroll in the scroll view") {
            abs(webView.scrollView.contentOffset.y + webView.scrollView.adjustedContentInset.top - CGFloat(y)) < 2 || path == "/snap"
        }
        return (harness, tab, webView)
    }

    /// Marks the first whole line below `edge`, by the letter it starts with (`lineTop`).
    private func markLine(_ harness: Harness, _ tab: Tab, below edge: Int = 0) async throws -> Double {
        _ = try await harness.evaluate("""
            window.letterTop = (node, i) => { const r = document.createRange(); r.setStart(node, i); r.setEnd(node, i + 1);
              return r.getBoundingClientRect().top; };
            (() => {
              for (const p of document.querySelectorAll('p')) {
                if (p.getBoundingClientRect().bottom < \(edge)) continue;
                const walk = document.createTreeWalker(p, NodeFilter.SHOW_TEXT);
                while (walk.nextNode()) for (let i = 0; i < walk.currentNode.length; i++) {
                  if (letterTop(walk.currentNode, i) >= \(edge)) { window.marked = [walk.currentNode, i]; return; }
                }
              }
            })(); 1
            """, in: tab)
        return try await lineTop(harness, tab)
    }

    private func lineTop(_ harness: Harness, _ tab: Tab) async throws -> Double {
        try #require(try await harness.evaluate("letterTop(...marked)", in: tab) as? Double)
    }

    /// A fold as the shell reports it; ends once the page has the new width and has then stood still
    /// for longer than the hold lasts (0.25 s), by the page's own frames.
    private func fold(_ harness: Harness, _ tab: Tab, to size: CGSize) async throws {
        _ = try await harness.evaluate("""
            window.atRest = false;
            (() => {
              let y = scrollY, wide = innerWidth, since = performance.now();
              const look = () => {
                if (scrollY !== y || innerWidth !== wide) { y = scrollY; wide = innerWidth; since = performance.now(); }
                window.atRest = wide === \(Int(size.width)) && performance.now() - since > 400;
                if (!window.atRest) requestAnimationFrame(look);
              };
              requestAnimationFrame(look);
            })(); 1
            """, in: tab)
        harness.pool.panesWillChange()
        harness.container.frame.size = size
        harness.container.layoutIfNeeded()
        harness.pool.panesDidChange()
        try await waitUntilAsync("the page at rest, \(size.width) pt wide") {
            try await harness.evaluate("atRest", in: tab) as? Bool == true
        }
        // Until then a new size belongs to the same change, and the place is not read again.
        try await waitUntil("the end of the change") { !harness.pool.modeChecks.changeOpen }
    }

    private func isHeld(_ webView: WKWebView) async throws -> Bool {
        try await webView.callAsyncJavaScript(
            "return globalThis.plainLineHold != null", contentWorld: UserScripts.world
        ) as? Bool ?? false
    }

    @Test(arguments: ["/text", "/header", "/columns"])
    func theLineStaysThroughAnUnfoldAndBack(_ path: String) async throws {
        let (harness, tab, webView) = try await open(path, scrolledTo: 3210)
        defer { harness.cleanUp() }
        let start = webView.scrollView.contentOffset.y
        let before = try await markLine(harness, tab, below: path == "/header" ? 50 : 0)
        for size in [Self.inner, Self.outer, Self.inner, Self.outer] {
            try await fold(harness, tab, to: size)
            let after = try await lineTop(harness, tab)
            report("\(path) \(Int(size.width)): line at \(after), was \(before)")
            #expect(abs(after - before) <= 3, "\(path), \(size.width) pt wide: the line is at \(after), was at \(before)")
        }
        #expect(abs(webView.scrollView.contentOffset.y - start) <= 1, "there and back ends where it began")
    }

    @Test func aPageAtItsTopStaysThere() async throws {
        let (harness, tab, webView) = try await open("/text", scrolledTo: 0)
        defer { harness.cleanUp() }
        try await fold(harness, tab, to: Self.inner)
        #expect(try await harness.evaluate("scrollY", in: tab) as? Double == 0)
        #expect(try await !isHeld(webView))
    }

    /// The reader's touch ends the hold: the page goes where it is then sent.
    @Test func aTouchEndsTheHold() async throws {
        let (harness, tab, _) = try await open("/text", scrolledTo: 3210)
        defer { harness.cleanUp() }
        _ = try await harness.evaluate("""
            addEventListener('resize', () => setTimeout(() => {
              document.body.dispatchEvent(new Event('touchstart', { bubbles: true })); scrollTo(0, 700);
            }, 50), { once: true }); 1
            """, in: tab)
        try await fold(harness, tab, to: Self.inner)
        #expect(try await harness.evaluate("scrollY", in: tab) as? Double == 700)
    }

    /// A page that scrolls itself for its new size (to its chosen item, say) is left there.
    @Test func aPagesOwnScrollForItsNewSizeStands() async throws {
        let (harness, tab, _) = try await open("/text", scrolledTo: 3210)
        defer { harness.cleanUp() }
        _ = try await harness.evaluate("addEventListener('resize', () => scrollTo(0, 700)); 1", in: tab)
        try await fold(harness, tab, to: Self.inner)
        #expect(try await harness.evaluate("scrollY", in: tab) as? Double == 700)
    }

    /// A page that keeps growing (a feed, an answer being written) and follows its own end does not
    /// renew the hold: it is over within its limit, and the page's own scroll stands from then on.
    ///
    /// Judged by Plain's own moves, of the page and of its scroll view, not by where the page finds itself: on a busy Mac WebKit now and then
    /// has the page elsewhere for a moment, mostly at the scroll view's last position, a few steps behind the page's own
    /// scroll (docs/testing.md, "A page's own scroll can jump for a moment under load").
    @Test func aPageThatKeepsGrowingEndsTheHold() async throws {
        let (harness, tab, webView) = try await open("/text", scrolledTo: 3210)
        defer { harness.cleanUp() }
        _ = try await harness.evaluate("""
            window.ticks = 0; window.grown = false;
            addEventListener('resize', () => {
              const began = performance.now();
              const timer = setInterval(() => {
                if (performance.now() - began > 4000) { clearInterval(timer); window.grown = true; return; }
                document.querySelector('main').insertAdjacentHTML('beforeend', '<p>One more line.</p>');
                scrollTo(0, document.documentElement.scrollHeight);
                window.ticks += 1;
              }, 50);
            }, { once: true }); 1
            """, in: tab)
        // Plain's scripts have a world of their own: only their moves pass here, by the time since the new size.
        _ = try await webView.callAsyncJavaScript("""
            const move = globalThis.scrollTo.bind(globalThis);
            let began = null;
            globalThis.plainMoves = [];
            addEventListener('resize', () => { began = performance.now(); globalThis.plainBegan = Date.now(); }, { capture: true, once: true });
            globalThis.scrollTo = (...to) => { plainMoves.push(began === null ? 0 : performance.now() - began); move(...to); };
            """, contentWorld: UserScripts.world)
        // The page only ever scrolls down: a step up of the scroll view is somebody else's.
        var steppedUp: Date?
        let watch = webView.scrollView.observe(\.contentOffset, options: [.old, .new]) { _, change in
            guard let from = change.oldValue?.y, let to = change.newValue?.y, to < from - 1 else { return }
            MainActor.assumeIsolated { steppedUp = Date() }
        }
        defer { watch.invalidate() }
        harness.pool.panesWillChange()
        harness.container.frame.size = Self.inner
        harness.container.layoutIfNeeded()
        harness.pool.panesDidChange()
        try await waitUntilAsync("the page done growing") {
            try await harness.evaluate("grown", in: tab) as? Bool == true
        }
        try await waitUntilAsync("the page's end, where it scrolled itself") {
            let left = try await harness.evaluate("document.documentElement.scrollHeight - innerHeight - scrollY", in: tab) as? Double
            return abs(try #require(left)) <= 2
        }
        let moves = try #require(try await webView.callAsyncJavaScript("return plainMoves", contentWorld: UserScripts.world) as? [Double])
        let ticks = try #require(try await harness.evaluate("ticks", in: tab) as? Int)
        let last = try #require(moves.last, "the hold moved the page")
        let began = try #require(try await webView.callAsyncJavaScript("return plainBegan", contentWorld: UserScripts.world) as? Double)
        let up = steppedUp.map { $0.timeIntervalSince1970 * 1000 - began } ?? 0
        report("growing page: \(moves.count) moves, the last \(Int(last)) ms after the resize, the scroll view's last step up \(Int(up)) ms, \(ticks) ticks")
        #expect(ticks > 5)
        #expect(last < 2000, "the hold still moved the page \(last) ms after the resize")
        #expect(up < 2000, "the scroll view still went back \(up) ms after the resize")
        // A move of Plain's this late is seen: the limit above can fail.
        let late = try await webView.callAsyncJavaScript("scrollTo(0, scrollY); return plainMoves.at(-1)", contentWorld: UserScripts.world) as? Double
        #expect(try #require(late) > 2000)
    }

    /// A page that replaces its text in one change is held again in the next.
    @Test func aLineThatIsGoneIsNotLookedForAgain() async throws {
        let (harness, tab, _) = try await open("/text", scrolledTo: 3210)
        defer { harness.cleanUp() }
        _ = try await harness.evaluate("""
            addEventListener('resize', () => { const main = document.querySelector('main'); main.innerHTML = main.innerHTML; }, { once: true }); 1
            """, in: tab)
        try await fold(harness, tab, to: Self.inner)
        let before = try await markLine(harness, tab)
        try await fold(harness, tab, to: Self.outer)
        #expect(abs(try await lineTop(harness, tab) - before) <= 3)
    }

    /// A bar can leave a moment before the window has its new size, and its inset moves the page's top edge: the line is
    /// the one read before that, also where the new size comes only after the first change was over.
    @Test(arguments: [false, true])
    func theLineIsReadBeforeTheBarsInsetMoves(_ isLate: Bool) async throws {
        let (harness, tab, webView) = try await open("/text", scrolledTo: 3210)
        defer { harness.cleanUp() }
        let before = try await markLine(harness, tab)
        harness.pool.panesMayChange()
        let insets = UIEdgeInsets(top: 82, left: 0, bottom: 0, right: 0)
        harness.pool.setInsets(for: tab, obscured: insets, minimumViewport: insets, maximumViewport: UIEdgeInsets(top: 83, left: 0, bottom: 0, right: 0))
        #expect(webView.obscuredContentInsets.top == 82)
        if isLate { try await waitUntil("the end of the first change") { !harness.pool.modeChecks.changeOpen } }
        try await fold(harness, tab, to: Self.inner)
        let after = try await lineTop(harness, tab)
        report("inset first, \(isLate ? "late" : "soon"): line at \(after), was \(before)")
        #expect(abs(after - before) <= 3)
    }

    /// Frameless puts the page back after its own change of width: the line it read is back at its height on the
    /// screen, wherever in its paragraph it stands. The shell can tell the pool of that change first.
    @Test(arguments: [false, true])
    func framelessKeepsTheLineToo(_ isNoticedFirst: Bool) async throws {
        let (harness, tab, webView) = try await open("/text", scrolledTo: 3210)
        defer { harness.cleanUp() }
        for width in [466.0, 382, 466, 382] {
            let before = try await markLine(harness, tab)
            if isNoticedFirst { harness.pool.panesMayChange() }
            var isBack = false
            harness.pool.keepReadingPlace(of: tab) { isBack = true }
            let insets = UIEdgeInsets(top: width == 466 ? 30 : 0, left: 0, bottom: 0, right: 0)
            let was = webView.obscuredContentInsets.top
            harness.pool.setInsets(for: tab, obscured: insets, minimumViewport: insets, maximumViewport: UIEdgeInsets(top: insets.top + 1, left: 0, bottom: 0, right: 0))
            harness.container.frame.size.width = width
            harness.container.layoutIfNeeded()
            try await waitUntil("back in place") { isBack }
            let after = try await lineTop(harness, tab)
            report("frameless \(Int(width)): line at \(after + insets.top) on the screen, was \(before + was)")
            #expect(abs(after + insets.top - before - was) <= 3, "\(width) pt wide")
            _ = try await harness.evaluate("scrollBy({ top: 137, behavior: 'instant' }); 1", in: tab)
        }
    }

    /// Frameless puts the page back after its own change of width: the hold leaves it that one, and takes over
    /// when the window itself changes meanwhile.
    @Test func framelessAndTheHoldNeverBothMoveThePage() async throws {
        let (harness, tab, webView) = try await open("/text", scrolledTo: 3210)
        defer { harness.cleanUp() }
        var isBack = false
        harness.pool.keepReadingPlace(of: tab) { isBack = true }
        harness.pool.panesMayChange()
        harness.container.frame.size.width += 80
        harness.container.layoutIfNeeded()
        #expect(try await !isHeld(webView), "frameless's own change")
        try await waitUntil("back in place") { isBack }
        #expect(try await !isHeld(webView))
        #expect(harness.pool.slot(for: tab)?.contentMode.framelessKeepsPlace == false)
        try await waitUntil("the end of the change") { !harness.pool.modeChecks.changeOpen }

        let before = try await markLine(harness, tab)
        isBack = false
        harness.pool.keepReadingPlace(of: tab, within: 5) { isBack = true }
        harness.pool.panesMayChange()
        try await fold(harness, tab, to: Self.inner)
        #expect(try await isHeld(webView), "the window's own change")
        #expect(abs(try await lineTop(harness, tab) - before) <= 3)
        #expect(isBack)
    }

    /// A change of the window's size that is under way keeps its hold: frameless's own change in the middle of it
    /// starts nothing. Noticed and not announced yet, it takes the place over from frameless.
    @Test(arguments: [true, false])
    func aWindowsChangeKeepsItsHoldFromFrameless(_ isAnnounced: Bool) async throws {
        let (harness, tab, webView) = try await open("/text", scrolledTo: 3210)
        defer { harness.cleanUp() }
        let before = try await markLine(harness, tab)
        if isAnnounced { harness.pool.panesWillChange() } else { harness.pool.panesMayChange() }
        var isBack = false
        harness.pool.keepReadingPlace(of: tab) { isBack = true }
        #expect(isBack == isAnnounced, "at once, where the new size is announced")
        #expect(harness.pool.slot(for: tab)?.contentMode.framelessKeepsPlace == !isAnnounced)
        try await fold(harness, tab, to: Self.inner)
        #expect(try await isHeld(webView))
        #expect(abs(try await lineTop(harness, tab) - before) <= 3)
        #expect(isBack)
    }

    /// A picture at the page's top, or text whose letter is gone, keeps its height on the screen too, also where
    /// an inset comes that was not there.
    @Test(arguments: ["/pictures", "/text"])
    func framelessKeepsWhatHasNoLetter(_ path: String) async throws {
        let (harness, tab, webView) = try await open(path, scrolledTo: 3210)
        defer { harness.cleanUp() }
        // The share of the element at the page's top edge, and where that is now. No links: the
        // paragraph itself is at the edge, not a part of it.
        let y = try #require(try await harness.evaluate("""
            for (const link of [...document.querySelectorAll('main a')]) link.replaceWith(link.textContent);
            window.all = () => [...document.querySelectorAll('main > *')];
            scrollTo({ top: scrollY + all()[20].getBoundingClientRect().top + 40, behavior: 'instant' });
            window.share = (() => { const rect = all()[20].getBoundingClientRect(); return (1 - rect.top) / rect.height; })();
            scrollY
            """, in: tab) as? Double)
        try await waitUntil("the scroll in the scroll view") {
            abs(webView.scrollView.contentOffset.y + webView.scrollView.adjustedContentInset.top - y) < 2
        }
        var isBack = false
        harness.pool.keepReadingPlace(of: tab, within: 5) { isBack = true }
        // Once the place is read: the same text in new nodes.
        if path == "/text" { _ = try await harness.evaluate("(() => { const main = document.querySelector('main'); main.innerHTML = main.innerHTML; })(); 1", in: tab) }
        let insets = UIEdgeInsets(top: 82, left: 0, bottom: 0, right: 0)
        harness.pool.setInsets(for: tab, obscured: insets, minimumViewport: insets, maximumViewport: UIEdgeInsets(top: 83, left: 0, bottom: 0, right: 0))
        harness.container.frame.size.width = 466
        harness.container.layoutIfNeeded()
        try await waitUntil("back in place") { isBack }
        let after = try #require(try await harness.evaluate("(() => { const rect = all()[20].getBoundingClientRect(); return rect.top + rect.height * share - 1; })()", in: tab) as? Double)
        report("frameless \(path): at \(after + 82) on the screen, was 0")
        #expect(abs(after + 82) <= 3)
    }

    /// A page that does not answer, or that goes away, does not keep the next change from its hold.
    @Test func framelessLetsGoOfAPageThatDoesNotAnswer() async throws {
        let (harness, tab, webView) = try await open("/text", scrolledTo: 3210)
        defer { harness.cleanUp() }
        let slot = try #require(harness.pool.slot(for: tab))
        // Not waited for: the page is at it when frameless asks.
        webView.evaluateJavaScript("(() => { const began = performance.now(); while (performance.now() - began < 3000); window.awake = true; })(); 1", completionHandler: nil)
        var isBack = false
        harness.pool.keepReadingPlace(of: tab) { isBack = true }
        let asked = ContinuousClock.now
        #expect(slot.contentMode.framelessKeepsPlace)
        try await waitUntil("an end without an answer") { isBack }
        #expect(!slot.contentMode.framelessKeepsPlace)
        #expect(ContinuousClock.now - asked < .seconds(2.5), "before the page could answer")
        try await waitUntilAsync("the page answers again") { try await harness.evaluate("window.awake === true", in: tab) as? Bool == true }
        let before = try await markLine(harness, tab)
        try await fold(harness, tab, to: Self.inner)
        #expect(try await isHeld(webView))
        #expect(abs(try await lineTop(harness, tab) - before) <= 3)

        harness.pool.keepReadingPlace(of: tab, within: 60) {}
        #expect(slot.contentMode.framelessKeepsPlace)
        try await harness.load("/header", in: tab)
        #expect(!slot.contentMode.framelessKeepsPlace, "another document")
    }

    /// A reload in the other mode looks after its place for some frames. A newer keeper ends that.
    @Test(arguments: ["nobody", "frameless", "window"])
    func aNewerKeeperEndsTheReloadsWayBack(_ keeper: String) async throws {
        let (harness, tab, webView) = try await open("/text", scrolledTo: 3210)
        defer { harness.cleanUp() }
        _ = try await webView.callAsyncJavaScript(
            ContentModeScripts.restore, arguments: ["topInset": 0, "fraction": 0.5, "anchor": NSNull()], contentWorld: UserScripts.world
        )
        switch keeper {
        case "frameless": harness.pool.keepReadingPlace(of: tab, within: 5) {}
        case "window": harness.pool.panesWillChange()
        default: break
        }
        // The page is sent elsewhere, and looked at once the reload's checks are over.
        _ = try await harness.evaluate("""
            window.over = false; scrollTo(0, 700);
            (() => { let left = 60; const look = () => { if (--left) requestAnimationFrame(look); else window.over = true; }; requestAnimationFrame(look); })(); 1
            """, in: tab)
        try await waitUntilAsync("sixty frames") { try await harness.evaluate("over", in: tab) as? Bool == true }
        let y = try #require(try await harness.evaluate("scrollY", in: tab) as? Double)
        #expect((abs(y - 700) < 2) == (keeper != "nobody"), "\(keeper): the page is at \(y)")
        if keeper == "window" { harness.pool.panesDidChange() }
    }

    @Test func aPageThatMovesOrIsTypedInIsLeftAlone() async throws {
        let (harness, tab, webView) = try await open("/text", scrolledTo: 3210)
        defer { harness.cleanUp() }
        webView.scrollView.setContentOffset(CGPoint(x: 0, y: 5000), animated: true)
        harness.pool.panesWillChange()
        harness.pool.panesDidChange()
        #expect(try await !isHeld(webView), "scrolling itself")

        let (typed, typedTab, typedView) = try await open("/text", scrolledTo: 3210)
        defer { typed.cleanUp() }
        _ = try await typed.evaluate("document.getElementById('field').focus({ preventScroll: true }); 1", in: typedTab)
        typed.pool.panesWillChange()
        typed.pool.panesDidChange()
        #expect(try await !isHeld(typedView), "a field in focus")

        let (snapping, _, snappingView) = try await open("/snap", scrolledTo: 3210)
        defer { snapping.cleanUp() }
        snapping.pool.panesWillChange()
        snapping.pool.panesDidChange()
        #expect(try await !isHeld(snappingView), "a page that snaps")
    }
}
#endif
