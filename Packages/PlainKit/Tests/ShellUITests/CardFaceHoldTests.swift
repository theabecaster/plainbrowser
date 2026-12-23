#if canImport(UIKit)
import BrowserCore
@testable import ShellUI
import Testing
import UIKit
@testable import WebEngine

/// A tab that was asleep keeps its card's face over its page until the page has drawn
/// (switcher-card-face): it never stays over another tab, over a page that was awake, or for good.
@MainActor
@Suite(.serialized) struct CardFaceHoldTests {
    private typealias World = SwitcherNoPaneTests.World

    private func pickSleepingTab(in world: World) async throws -> UIView {
        let browser = world.browser
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        try #require(browser.isAsleep(world.other))
        browser.galleryOpenTab(world.other)
        return try #require(browser.tabsUI.cardFace).cover
    }

    @Test func aSleepingTabsFaceStaysAsTheZoomLands() async throws {
        let world = try await World.make()
        defer { world.end() }
        let face = try await pickSleepingTab(in: world)
        await world.landSwitcher(at: .page)
        #expect(!world.browser.isShowingGallery)
        // The page may have failed already (no network in a test): then the face is on its way out
        // and takes no touch.
        if world.browser.tabsUI.cardFace != nil {
            #expect(face.superview === world.browser.webContainer)
            #expect(face.alpha == 1)
            #expect(face.isUserInteractionEnabled)
        } else {
            #expect(!face.isUserInteractionEnabled)
        }
        await world.spin { face.superview == nil }
        #expect(face.superview == nil, "never for good")
    }

    @Test func aFastSecondSwitchTakesTheFaceAwayAtOnce() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        let first = try #require(browser.currentTab)
        let face = try await pickSleepingTab(in: world)
        browser.show(first)
        #expect(face.superview == nil)
        #expect(browser.tabsUI.cardFace == nil)
    }

    @Test func aPageThatIsAwakeGetsNoFace() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        let current = try #require(browser.currentTab)
        #expect(!browser.isAsleep(current.id))
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        browser.galleryOpenTab(current.id)
        #expect(browser.tabsUI.cardFace == nil)
        await world.landSwitcher(at: .page)
    }

    /// A page that begins its load and never paints: the hold ends by itself, gives the touch back
    /// and leaves nothing over the page. It runs past the moment a launch picture eases back
    /// (`launchPictureMaxHold`), whose paper would stay on the page for good.
    @Test func theFaceHasALimit() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        let cover = UIView(frame: browser.webContainer.bounds)
        let page = browser.webContainer.subviews
        browser.webContainer.addSubview(cover)
        defer { cover.removeFromSuperview() }
        // A tab with no web view paints nothing.
        let asleep = try #require(browser.session.tabs.existingTab(world.other))
        let hold = PictureHold(
            cover: cover, tab: asleep, pool: browser.session.pool, shownAt: .now - FixedChoices.launchPictureMaxHold,
            arrivedAt: .now, limit: FixedChoices.launchPictureMaxHold + .milliseconds(200)
        )
        var ended: LaunchHoldRules.Reason??
        let start = ContinuousClock.now
        hold.run(isCurrent: { _ in true }) { ended = .some($0) }
        #expect(cover.isUserInteractionEnabled)
        await world.spin { ended != nil }
        #expect(ended == .some(.tooLong))
        #expect(ContinuousClock.now - start >= .milliseconds(150))
        #expect(!cover.isUserInteractionEnabled)
        #expect(cover.alpha == 1, "it never eases back")
        #expect(browser.webContainer.subviews.filter { $0 !== cover } == page, "nothing else was put over the page")
        #expect(browser.session.tabs.existingTab(world.other)?.isLoading == false, "it starts no load of its own")
    }

    // MARK: The face always leaves

    /// What lies over the page of the tab on screen and can be seen, in the page's own container.
    private func coversOfThePage(in world: World) -> [UIView] {
        let browser = world.browser
        guard let tab = browser.currentTab, let page = browser.session.pool.existingWebView(for: tab) else { return [] }
        let views = browser.webContainer.subviews
        guard let place = views.firstIndex(where: { page.isDescendant(of: $0) }) else { return views }
        return views[(place + 1)...].filter { !$0.isHidden && $0.alpha > 0.01 }
    }

    /// The page is the person's: nothing seen lies over it but what `before` had, or its own message
    /// (an error with Reload), and a touch in its middle is the page's.
    private func expectThePageIsBare(in world: World, before: [UIView], _ comment: Comment) {
        let browser = world.browser
        #expect(browser.tabsUI.cardFace == nil, comment)
        let message = browser.engineUI.madePageState
        let covers = coversOfThePage(in: world).filter { view in view !== message && !before.contains { $0 === view } }
        #expect(covers.isEmpty, comment)
        guard let tab = browser.currentTab, tab.loadError == nil, let page = browser.session.pool.existingWebView(for: tab) else { return }
        let container = browser.webContainer
        let hit = container.hitTest(CGPoint(x: container.bounds.midX, y: container.bounds.midY), with: nil)
        #expect(hit?.isDescendant(of: page) == true, comment)
    }

    /// Longer than any motion that ends a hold: what is still there then stays.
    private func settle(_ time: Duration = .seconds(1)) async throws { try await Task.sleep(for: time) }

    /// A page slower than the limit: the face goes at the limit and the page, drawn later, is seen.
    @Test func aPageSlowerThanTheLimitIsNeverLeftCovered() async throws {
        let server = try await HeldPageServer()
        defer { server.stop() }
        let world = try await World.make(other: server.url("/held"))
        defer { world.end() }
        let before = coversOfThePage(in: world)
        let picked = ContinuousClock.now
        let face = try await pickSleepingTab(in: world)
        await world.landSwitcher(at: .page)
        #expect(face.superview === world.browser.webContainer, "held: the page has not come")
        await world.spin { face.superview == nil }
        let held = ContinuousClock.now - picked
        #expect(held >= FixedChoices.cardFaceMaxHold)
        #expect(held < FixedChoices.cardFaceMaxHold + .seconds(3))
        try await settle()
        expectThePageIsBare(in: world, before: before, "the page has not come yet")
        server.release()
        let tab = try #require(world.browser.currentTab)
        await world.spin { !tab.isLoading && tab.title == "Held" }
        #expect(tab.title == "Held")
        try await settle()
        expectThePageIsBare(in: world, before: before, "the page has come")
    }

    /// A page that commits and never draws, one with nothing to draw, and one that cannot load.
    @Test(arguments: ["/begun", "/empty", "fails"])
    func aPageThatNeverPaintsIsNeverLeftCovered(path: String) async throws {
        let server = try await HeldPageServer()
        defer { server.stop() }
        let gone = path == "fails"
        if gone { server.stop() }
        let world = try await World.make(other: server.url(gone ? "/held" : path))
        defer { world.end() }
        let before = coversOfThePage(in: world)
        let face = try await pickSleepingTab(in: world)
        await world.landSwitcher(at: .page)
        await world.spin { face.superview == nil }
        #expect(face.superview == nil)
        try await settle(FixedChoices.cardFaceMaxHold + .seconds(1))
        if gone { #expect(world.browser.currentTab?.loadError != nil) }
        expectThePageIsBare(in: world, before: before, "\(path)")
    }

    /// The page's process dies under the face: the page starts again, and the face still leaves.
    @Test(arguments: [true, false])
    func aProcessThatDiesUnderTheFaceNeverLeavesItThere(comesBack: Bool) async throws {
        let server = try await HeldPageServer()
        defer { server.stop() }
        let world = try await World.make(other: server.url("/begun"))
        defer { world.end() }
        let browser = world.browser
        let before = coversOfThePage(in: world)
        let face = try await pickSleepingTab(in: world)
        await world.landSwitcher(at: .page)
        let tab = try #require(browser.currentTab)
        let page = try #require(browser.session.pool.existingWebView(for: tab))
        await world.spin { tab.navigationCount > 0 && server.paths.contains("/begun") }
        try #require(browser.tabsUI.cardFace != nil, "it dies while the face is there")
        let kill = NSSelectorFromString("_killWebContentProcess")
        try #require(page.responds(to: kill))
        page.perform(kill)
        await world.spin { server.paths.filter { $0 == "/begun" }.count > 1 }
        #expect(server.paths.filter { $0 == "/begun" }.count > 1, "the page started again")
        if comesBack { server.release() }
        await world.spin { face.superview == nil }
        #expect(face.superview == nil)
        if comesBack { await world.spin { !tab.isLoading } }
        try await settle(FixedChoices.cardFaceMaxHold + .seconds(1))
        expectThePageIsBare(in: world, before: before, comesBack ? "it came back" : "it never came back")
    }

    /// Away and back while the face is there, by a tab switch and through the switcher, and on to
    /// another sleeping tab: the first face never returns, and none stays.
    @Test func awayAndBackLeavesNoFace() async throws {
        let server = try await HeldPageServer()
        defer { server.stop() }
        let world = try await World.make(other: server.url("/held"))
        defer { world.end() }
        let browser = world.browser
        let first = try #require(browser.currentTab)
        let before = coversOfThePage(in: world)
        let face = try await pickSleepingTab(in: world)
        await world.landSwitcher(at: .page)
        let slow = try #require(browser.currentTab)
        browser.show(first)
        #expect(face.superview == nil)
        browser.show(slow)
        #expect(face.superview == nil)
        expectThePageIsBare(in: world, before: before, "back by a tab switch")

        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        browser.galleryOpenTab(world.third)
        let second = browser.tabsUI.cardFace?.cover
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        #expect(second?.superview == nil || browser.currentTab?.id == world.third)
        browser.galleryOpenTab(slow.id)
        #expect(second?.superview == nil, "another tab's face is not over this page")
        await world.landSwitcher(at: .page)
        try await settle(FixedChoices.cardFaceMaxHold + .seconds(1))
        #expect(browser.currentTab === slow)
        expectThePageIsBare(in: world, before: before, "back through the switcher")
        server.release()
        await world.spin { slow.title == "Held" }
        try await settle()
        expectThePageIsBare(in: world, before: before, "the page has come")
    }
}
#endif
