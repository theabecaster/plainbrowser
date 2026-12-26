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
