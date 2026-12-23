#if canImport(UIKit)
import BrowserCore
@testable import ShellUI
import Testing
import UIKit
import WebEngine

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
}
#endif
