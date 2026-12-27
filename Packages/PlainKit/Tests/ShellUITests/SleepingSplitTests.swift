#if canImport(UIKit)
import BrowserCore
@testable import ShellUI
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// A split whose two pages were asleep (both web views released: memory ran low, or neither was
/// shown since the launch) comes back with both pages, whichever way it comes on screen.
@MainActor
@Suite(.serialized, .ownMessages, .timeLimit(.minutes(5))) struct SleepingSplitTests {
    private typealias World = SwitcherNoPaneTests.World

    enum WayIn: CaseIterable {
        /// Two tabs made one split; a half of a parked split picked in the strip, and its card in
        /// the switcher; the tab over it closed; a window that was too narrow for it widened.
        case combined, leftHalf, rightHalf, splitCard, closedOver, unfolded
    }

    @Test(arguments: WayIn.allCases, [true, false])
    func bothPagesComeBack(way: WayIn, shownBefore: Bool) async throws {
        let server = try await HeldPageServer()
        defer { server.stop() }
        server.release()
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser, tabs = browser.session.tabs, pool = browser.session.pool
        let over = try #require(browser.currentTab)
        let left = tabs.newTab(url: server.url("/left"), inBackground: true)
        let right = tabs.newTab(url: server.url("/right"), inBackground: true)
        if shownBefore {
            for tab in [left, right] {
                browser.show(tab)
                await world.spin { tab.title == "Held" && !tab.isLoading }
                try #require(tab.title == "Held")
            }
            browser.show(over)
        }
        if way != .combined { #expect(tabs.pair(left.id, right.id, focused: 1, show: false)) }
        if way == .unfolded {
            browser.showPicked(right)
            world.layout()
            #expect(browser.duo.layout?.splitShown == true)
            world.fold()
            browser.show(over)
        }
        world.layout()
        #expect(browser.duo.layout?.splitShown != true, "\(way): not on screen yet")
        // A page that just left counts as busy until WebKit says it plays nothing.
        await world.spin {
            pool.handleMemoryWarning()
            return !pool.hasWebView(for: left) && !pool.hasWebView(for: right)
        }
        try #require(!pool.hasWebView(for: left) && !pool.hasWebView(for: right), "both asleep: \(left.tier) \(right.tier) current \(browser.currentTab === left) \(browser.currentTab === right) split \(String(describing: browser.duo.layout?.splitShown))")

        switch way {
        case .combined: #expect(browser.combineTabs(right.id, onto: left.id))
        case .leftHalf: browser.showPicked(left)
        case .rightHalf: browser.showPicked(right)
        case .splitCard:
            browser.presentGallery(source: "test")
            await world.landSwitcher(at: .gallery)
            browser.galleryOpenTab(left.id)
            await world.landSwitcher(at: .page)
        case .closedOver:
            for other in [world.other, world.third] { browser.closeTab(tabs.tab(other), offer: .undoOnly) }
            browser.closeTab(over, offer: .undoOnly)
        case .unfolded:
            browser.show(right)
            world.unfold(CGSize(width: 1194, height: 834))
        }
        world.layout()
        try #require(browser.duo.layout?.splitShown == true, "the split shows")
        for tab in [left, right] {
            await world.spin { pool.webView(for: tab)?.url != nil && tab.title == "Held" && !tab.isLoading }
            let web = try #require(pool.webView(for: tab))
            #expect(web.url == server.url(tab === left ? "/left" : "/right"), "\(way): the page came back, not \(String(describing: web.url))")
            let words = try? await web.evaluateJavaScript("document.body.innerText") as? String
            #expect(words?.contains("Drawn at last") == true, "\(way): \(words ?? "no words")")
            let pane = tab === left ? 0 : 1
            #expect(web.superview === browser.panes.slots[pane].container && !web.isHidden, "\(way): in its own pane")
            #expect(web.bounds.width > 200 && web.bounds.height > 200, "\(way): \(web.frame)")
            // A split's card holds each half's face until its page has drawn.
            await world.spin { browser.tabsUI.cardFaces.isEmpty && browser.panes.slots[pane].container.subviews.last { !$0.isHidden && $0.alpha > 0.01 } === web }
            let cover = browser.panes.slots[pane].container.subviews.last { !$0.isHidden && $0.alpha > 0.01 }
            #expect(cover === web, "\(way): nothing lies over it")
        }
        report("\(way) shownBefore=\(shownBefore) asked \(server.paths)")
    }

    /// The split's card opened while neither page answers yet: each half keeps its card's face, as a
    /// single tab does (`CardFaceHoldTests`), also as the other half takes the focus, until its own
    /// page has drawn. Until 2026-12-24 both panes were blank from the zoom's end on.
    @Test func eachHalfKeepsItsFaceUntilItsPageDraws() async throws {
        let server = try await HeldPageServer()
        defer { server.stop() }
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser, tabs = browser.session.tabs
        browser.tabsUI.cardFaceMaxHold = .seconds(120)
        let left = tabs.newTab(url: server.url("/left"), inBackground: true)
        let right = tabs.newTab(url: server.url("/right"), inBackground: true)
        #expect(tabs.pair(left.id, right.id, focused: 1, show: false))
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        browser.galleryOpenTab(left.id)
        await world.landSwitcher(at: .page)
        #expect(browser.duo.layout?.splitShown == true && !browser.isShowingGallery)

        func cover(_ pane: Int) throws -> UIView? {
            let container = browser.panes.slots[pane].container
            let web = try #require(browser.session.pool.existingWebView(for: pane == 0 ? left : right))
            #expect(web.superview === container)
            let top = container.subviews.last { !$0.isHidden && $0.alpha > 0.01 }
            return top === web ? nil : top
        }
        let faces = [try cover(0), try cover(1)]
        for pane in 0...1 {
            let face = try #require(faces[pane], "pane \(pane): blank until its page draws")
            #expect(face.frame == browser.panes.slots[pane].container.bounds, "pane \(pane)")
        }
        browser.focusPane(browser.session.tabs.focusedPane == 0 ? 1 : 0)
        #expect(try cover(0) === faces[0] && cover(1) === faces[1], "the other half's focus changes nothing")

        browser.swapPanes()
        world.layout()
        for (pane, tab) in [(0, right), (1, left)] {
            let container = browser.panes.slots[pane].container
            #expect(browser.session.pool.existingWebView(for: tab)?.superview === container)
            #expect(container.subviews.last { !$0.isHidden && $0.alpha > 0.01 } === faces[1 - pane], "its face goes with it")
        }
        browser.swapPanes()
        world.layout()
        #expect(try cover(0) === faces[0] && cover(1) === faces[1])

        // Picked again before anything drew: still covered.
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        browser.galleryOpenTab(left.id)
        await world.landSwitcher(at: .page)
        #expect(try cover(0) === faces[0] && cover(1) === faces[1])

        server.release()
        await world.spin { ((try? cover(0)) ?? nil) == nil && ((try? cover(1)) ?? nil) == nil && left.title == "Held" && right.title == "Held" }
        #expect(try cover(0) == nil && cover(1) == nil, "the pages took over")
        #expect(browser.tabsUI.cardFaces.isEmpty)
    }

    /// Another tab takes the screen: both faces go at once.
    @Test func bothFacesGoWithTheSplit() async throws {
        let server = try await HeldPageServer()
        defer { server.stop() }
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser, tabs = browser.session.tabs
        let over = try #require(browser.currentTab)
        let left = tabs.newTab(url: server.url("/left"), inBackground: true)
        let right = tabs.newTab(url: server.url("/right"), inBackground: true)
        #expect(tabs.pair(left.id, right.id, focused: 1, show: false))
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        browser.galleryOpenTab(right.id)
        let covers = browser.tabsUI.cardFaces.map(\.cover)
        #expect(covers.count == 2)
        browser.show(over)
        #expect(covers.allSatisfy { $0.superview == nil } && browser.tabsUI.cardFaces.isEmpty)
    }

    private func report(_ line: String) { print("[sleeping-split] \(line)") }
}
#endif
