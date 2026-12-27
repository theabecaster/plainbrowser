#if os(iOS)
import BrowserCore
import Foundation
@testable import ShellUI
@testable import TabGalleryUI
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// The space around the switcher's cards never changes the mode (docs/state-rules.md §6; owner,
/// 2026-12-23): a list with no tabs keeps the switcher up, another mode's list goes to its own tab.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct SwitcherEmptySpaceTests {
    typealias Walk = PrivateFlowWalkTests
    enum Way: CaseIterable { case tap, swipe }

    /// A finished swipe up, as the empty space's recognizer reports it.
    private final class SwipeUp: UIPanGestureRecognizer {
        override var state: UIGestureRecognizer.State {
            get { .ended }
            set {}
        }
        override func translation(in view: UIView?) -> CGPoint { CGPoint(x: 0, y: -300) }
        override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: 0, y: -1500) }
    }

    /// The other side of the switch with no tabs, over a page: nothing moves.
    @Test(arguments: [false, true], Way.allCases)
    func anEmptyListOfTheOtherModeStays(listIsPrivate: Bool, way: Way) async throws {
        for width in Walk.Width.allCases {
            let (browser, window) = try await Walk.makeHost(width: width, layout: .above)
            defer { Walk.tearDown(browser, in: window) }
            browser.openNewTab(private: !listIsPrivate)
            await rest(browser)
            let gallery = try openSwitcher(browser, private: listIsPrivate)
            try #require(gallery.order.isEmpty)
            let screen = browser.currentTab?.id
            use(way, on: gallery)
            await rest(browser)
            #expect(staysUp(browser, private: listIsPrivate), "\(width)")
            #expect(browser.currentTab?.id == screen && browser.showsPrivateMode != listIsPrivate, "\(width)")
        }
    }

    /// No tabs in the mode on screen, and one in the other (with nothing open at all the phone has no
    /// switcher): the empty space does nothing, and Done goes back to its start screen, in its mode.
    @Test(arguments: [false, true], Way.allCases)
    func noTabsInTheModeOnScreenStays(isPrivate: Bool, way: Way) async throws {
        for width in Walk.Width.allCases {
            let (browser, window) = try await Walk.makeHost(width: width, layout: .above)
            defer { Walk.tearDown(browser, in: window) }
            browser.openNewTab(private: !isPrivate)
            await rest(browser)
            browser.openNewTab(private: isPrivate)
            await rest(browser)
            browser.closeTab(try #require(browser.currentTab), offer: .toast)
            await rest(browser)
            let gallery = try openSwitcher(browser, private: isPrivate)
            try #require(gallery.order.isEmpty)
            use(way, on: gallery)
            await rest(browser)
            #expect(staysUp(browser, private: isPrivate), "\(width)")
            let done = try #require(Walk.find("galleryDone", in: gallery.view) as? UIControl)
            #expect(!done.isHidden, "\(width)")
            done.sendActions(for: .primaryActionTriggered)
            await gone(browser)
            #expect(!browser.isShowingGallery && browser.showsPrivateMode == isPrivate, "\(width)")
        }
    }

    /// Cards of the other mode: the empty space goes to that list's own tab, the one seen last.
    @Test(arguments: [false, true], Way.allCases)
    func cardsOfTheOtherModeLeadToTheirOwnTab(listIsPrivate: Bool, way: Way) async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: listIsPrivate)
        await rest(browser)
        browser.openNewTab(private: listIsPrivate)
        await rest(browser)
        // Neither the first card nor the last: the one seen last.
        let middle = try #require(browser.currentTab)
        browser.openNewTab(private: listIsPrivate)
        await rest(browser)
        browser.show(middle)
        await rest(browser)
        browser.openNewTab(private: !listIsPrivate)
        await rest(browser)
        let gallery = try openSwitcher(browser, private: listIsPrivate)
        try #require(gallery.order.count == 3)
        use(way, on: gallery)
        await gone(browser)
        #expect(!browser.isShowingGallery && browser.currentTab === middle && browser.showsPrivateMode == listIsPrivate)
    }

    /// The list of the tab on screen: the empty space goes back to it, as before.
    @Test(arguments: [false, true], Way.allCases)
    func theListOnScreenLeadsBackToItsTab(isPrivate: Bool, way: Way) async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: isPrivate)
        await rest(browser)
        let tab = try #require(browser.currentTab)
        use(way, on: try openSwitcher(browser, private: isPrivate))
        await gone(browser)
        #expect(!browser.isShowingGallery && browser.currentTab === tab)
    }

    /// Another profile's list over a regular page: with tabs, back to the page, in the window's
    /// profile; with none, nothing.
    @Test(arguments: [false, true])
    func anotherProfilesListKeepsTheWindowsProfile(hasTabs: Bool) async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: false)
        await rest(browser)
        let tab = try #require(browser.currentTab)
        let own = browser.session.tabs.activeProfile
        let work = try #require(browser.session.tabs.addProfile(named: "Work"))
        if hasTabs {
            _ = browser.galleryNewTab(private: false, profile: work)
            await rest(browser)
            browser.show(tab, pickingProfile: true)
            await rest(browser)
        }
        try #require(browser.session.tabs.activeProfile == own && browser.currentTab === tab)
        let gallery = try openSwitcher(browser, private: false)
        browser.tabsUI.galleryTabs?.setShowingProfile(work)
        gallery.showList(tick: false)
        try #require(gallery.order.count == (hasTabs ? 1 : 0))
        use(.tap, on: gallery)
        if hasTabs { await gone(browser) } else { await rest(browser) }
        #expect(browser.isShowingGallery == !hasTabs)
        #expect(browser.currentTab === tab && browser.session.tabs.activeProfile == own)
    }

    /// Opened over Messages filling the window: back to what it covered from the other mode's cards,
    /// and still nothing from a list with none.
    @Test(arguments: [false, true])
    func overWhatCoversThePageItGoesBackToThat(hasPrivateTabs: Bool) async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        if hasPrivateTabs {
            browser.openNewTab(private: true)
            await rest(browser)
        }
        browser.openNewTab(private: false)
        await rest(browser)
        let tab = try #require(browser.currentTab)
        let gallery = try openSwitcher(browser, private: true)
        gallery.leavesToWhatItCovered = true
        use(.tap, on: gallery)
        if hasPrivateTabs { await gone(browser) } else { await rest(browser) }
        #expect(browser.isShowingGallery == !hasPrivateTabs)
        #expect(browser.currentTab === tab)
    }

    /// Under the private shield (the cover here, the locked screen in the same window) the switcher's
    /// empty space gets no touch: every point is the shield's, in a window over the browser's.
    @Test(.ownMotion) func underTheShieldTheEmptySpaceGetsNoTouch() async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        if window.windowScene == nil {
            window.windowScene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        }
        // As big as the scene, as the app's window is: the cover is made in the scene, whatever
        // simulator this runs on.
        window.frame = try #require(window.windowScene).coordinateSpace.bounds
        window.layoutIfNeeded()
        browser.openNewTab(private: true)
        await rest(browser)
        browser.openNewTab(private: false)
        await rest(browser)
        _ = try openSwitcher(browser, private: true)
        browser.privateSceneWillResignActive()
        defer { browser.privateSceneDidBecomeActive() }
        let shield = try #require(browser.privateLockUI.shield)
        let over = try #require(browser.privateLockUI.window)
        over.layoutIfNeeded()
        #expect(!over.isHidden && over.windowLevel > window.windowLevel && over.bounds.contains(window.bounds))
        for x in stride(from: 5, to: over.bounds.width, by: 40) {
            for y in stride(from: 5, to: over.bounds.height, by: 40) {
                let hit = over.hitTest(CGPoint(x: x, y: y), with: nil)
                #expect(hit?.isDescendant(of: shield) == true, "\(x), \(y)")
            }
        }
    }

    // MARK: Steps

    private func openSwitcher(_ browser: BrowserViewController, private isPrivate: Bool) throws -> TabGalleryViewController {
        browser.presentGallery(source: "test")
        try #require(browser.isShowingGallery)
        let gallery = try #require(browser.tabsUI.gallery)
        let tabs = try #require(browser.tabsUI.galleryTabs)
        if tabs.isShowingPrivateTabs != isPrivate {
            tabs.setShowingPrivateTabs(isPrivate)
            gallery.showList(tick: false)
        }
        return gallery
    }

    private func use(_ way: Way, on gallery: TabGalleryViewController) {
        switch way {
        case .tap: gallery.backgroundTapped()
        case .swipe: gallery.backgroundSwiped(SwipeUp())
        }
    }

    private func staysUp(_ browser: BrowserViewController, private isPrivate: Bool) -> Bool {
        browser.isShowingGallery && browser.tabsUI.galleryTabs?.isShowingPrivateTabs == isPrivate
    }

    private func rest(_ browser: BrowserViewController) async {
        await Walk.rest(browser)
    }

    private func gone(_ browser: BrowserViewController) async {
        // The interval of a bounded poll for the end of the switcher's way out.
        for _ in 0..<100 where browser.isShowingGallery { try? await Task.sleep(for: .milliseconds(20)) }
        await rest(browser)
    }
}
#endif
