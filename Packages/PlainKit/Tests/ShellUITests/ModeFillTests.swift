#if os(iOS)
import BrowserCore
@testable import DesignSystem
@testable import FeatureUI
import Foundation
@testable import ShellUI
import Storage
@testable import TabGalleryUI
import Testing
import UIKit
@testable import WebEngine

/// Into private and out of it ink pours over the window or drains from it (`InkFillView`), and never where
/// a private page could be seen: not under the private shield, not on the way out of it, not once the app
/// leaves the front. The shield is put up by hand: the test host has no window scene to make one in.
@MainActor @Suite(.serialized, .ownMotion, .timeLimit(.minutes(2)))
struct ModeFillTests {
    @Test(arguments: [true, false], [TabLayout.above, .left])
    func theModePoursAndIsLiveAtOnce(toPrivate: Bool, layout: TabLayout) async throws {
        try await Self.withHost(layout: layout) { browser, regular, hidden in
            browser.show(toPrivate ? regular : hidden)
            await Self.rest(browser)
            browser.show(toPrivate ? hidden : regular)
            let ink = try #require(browser.modeFillUI.ink), window = try #require(browser.view.window)
            #expect(browser.showsPrivateMode == toPrivate && browser.data.isPrivate == toPrivate)
            #expect(!ink.isUserInteractionEnabled && ink.accessibilityElementsHidden, "taps go to the new page")
            #expect(Self.inks(in: browser) == 1 && Self.covers(in: browser) == 0)
            // The whole window, over all of the browser.
            #expect(ink.superview === window && ink.frame == window.bounds && window.subviews.last === ink)
        }
    }

    /// Over a page the window fills with ink first: ink lies on the page itself, under the bars, and is gone
    /// with the change. Private's own start screen comes up through the ink.
    @Test func thePageWaitsUnderInkUntilTheWindowIsFull() async throws {
        try await Self.withHost { browser, regular, _ in
            let empty = browser.session.tabs.newTab(isPrivate: true)
            // As every way into private opens a page: asked to load before it shows. Without, the tab is empty.
            let hidden = browser.session.tabs.newTab(isPrivate: true)
            hidden.load(URL(string: "https://hidden-page.invalid/other")!)
            browser.show(regular)
            await Self.rest(browser)
            browser.show(empty)
            #expect(try #require(browser.modeFillUI.ink).ground == nil)
            browser.endModeFill()
            browser.show(regular)
            browser.endModeFill()
            browser.show(hidden)
            let ink = try #require(browser.modeFillUI.ink), ground = try #require(ink.ground, "\(Self.page(browser))")
            #expect(ground.superview === browser.panes.view && ground.frame == browser.panes.view.bounds && !ground.isUserInteractionEnabled)
            // Turned back: the regular page is above the surface at once.
            browser.show(regular)
            #expect(ground.superview == nil && browser.modeFillUI.ink?.ground == nil)
            browser.endModeFill()
            browser.show(hidden)
            let again = try #require(browser.modeFillUI.ink?.ground)
            browser.endModeFill()
            #expect(again.superview == nil)
        }
    }

    /// From the regular start screen, which is still on its way out as the ink asks what it comes to.
    @Test func aPageWaitsUnderInkFromTheStartScreenToo() async throws {
        try await Self.withHost { browser, _, hidden in
            browser.show(browser.session.tabs.newTab(isPrivate: false))
            await Self.rest(browser)
            try #require(!browser.tabsUI.start.isHidden && browser.modeFillUI.ink == nil)
            hidden.load(URL(string: "https://hidden-page.invalid/private")!)
            browser.show(hidden)
            #expect(try #require(browser.modeFillUI.ink).ground?.superview === browser.panes.view, "\(Self.page(browser))")
        }
    }

    /// Search opens with the change: of the start screen only the ground shows, until the ink is gone.
    @Test(arguments: [true, false]) func noMarkGhostsThroughTheInk(toPrivate: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(toPrivate ? regular : hidden)
            await Self.rest(browser)
            browser.openNewTab(private: toPrivate)
            try #require(browser.modeFillUI.ink != nil && browser.isEditingAddress)
            #expect(browser.tabsUI.start.isBare)
            browser.endModeFill()
            #expect(!browser.tabsUI.start.isBare)
        }
    }

    /// The menu the change was chosen from closes over the ink by itself, and is in no picture.
    @Test func anOpenMenuStaysOverTheInk() async throws {
        final class ContextMenuStandIn: UIView {}
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            let window = try #require(browser.view.window)
            let parts = window.subviews.filter { !$0.isHidden && $0.alpha > 0 }.count
            let menu = ContextMenuStandIn(frame: window.bounds)
            window.addSubview(menu)
            defer { menu.removeFromSuperview() }
            browser.show(hidden)
            let ink = try #require(browser.modeFillUI.ink)
            #expect(window.subviews.last === menu && window.subviews.dropLast().last === ink)
            #expect(ink.picture?.subviews.count == parts)
        }
    }

    /// Under the ink the bars, the row and the address are the new mode's from the first frame, whole:
    /// nothing fades and nothing changes in a step of its own.
    @Test(arguments: [true, false]) func theBarsAreTheNewModesAtOnce(toPrivate: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(toPrivate ? regular : hidden)
            await Self.rest(browser)
            let strip = try #require(browser.duo.strip)
            let left = try #require(browser.pill.restingHostText?.string)
            browser.show(toPrivate ? hidden : regular)
            #expect((strip.items[hidden.id] != nil) == toPrivate && (strip.items[regular.id] != nil) != toPrivate)
            #expect(browser.pill.isPrivateTint == toPrivate && browser.pill.restingHostText?.string != left)
            #expect((strip.view.overrideUserInterfaceStyle == .dark) == toPrivate && strip.view.isUserInteractionEnabled)
            #expect(Self.transitions(in: browser.view.layer) == [], "one list's titles would lie over the other's")
        }
    }

    /// With the lock on, the page left is gone with the tap, pouring or crossfading: bare ink or private
    /// ground stands for it. With the lock off it is the page's own picture.
    @Test(arguments: [true, false], [true, false])
    func leavingWithTheLockOnPicturesNoPage(locks: Bool, pours: Bool) async throws {
        try await Self.withHost(locks: locks) { browser, regular, hidden in
            Motion.debugPlaysPaper = pours
            browser.show(hidden)
            await Self.rest(browser)
            browser.setClock(nil) // as private entered under the lock leaves it
            // The test's page never loads: its address is put in the bar here.
            browser.pill.display(url: URL(string: "https://hidden-page.invalid/private")!)
            try #require(browser.pill.restingHostText?.string.contains("hidden") == true)
            browser.show(regular)
            try #require((browser.modeFillUI.ink != nil) == pours)
            #expect(browser.modeFillUI.picturesPrivate != locks)
            #expect(browser.pill.restingHostText?.string.contains("hidden") == false && !browser.pill.isPrivateTint)
            if pours {
                #expect(browser.modeFillUI.clockStyle == .lightContent, "the system's own choice fades")
                let ink = try #require(browser.modeFillUI.ink)
                #expect((ink.picture == nil) == locks)
                #expect(Self.pictures(in: ink) == (locks ? 0 : 1), "nothing of the page left is anywhere in the ink")
            } else {
                let picture = try #require(browser.view.subviews.first { $0.tag == BrowserViewController.modeCoverTag })
                #expect((type(of: picture) == UIView.self) == locks)
                if locks {
                    #expect(picture.subviews.isEmpty && picture.layer.contents == nil)
                    #expect(picture.backgroundColor?.resolvedColor(with: picture.traitCollection).cgColor.alpha == 1)
                }
            }
            #expect(browser.duo.strip?.items[hidden.id] == nil, "no private title in the live row")
            if locks, let strip = browser.duo.strip { #expect(!Self.hasTransition(strip.view.layer), "the row changes at once") }
        }
    }

    /// A lock closing during the change ends it at once, pouring or crossfading.
    @Test(arguments: [true, false]) func aLockClosingMidwayEndsTheChange(pours: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            Motion.debugPlaysPaper = pours
            browser.show(hidden)
            await Self.rest(browser)
            browser.show(regular)
            try #require((browser.modeFillUI.ink != nil) == pours && Self.covers(in: browser) == (pours ? 0 : 1))
            try #require(browser.modeFillUI.picturesPrivate)
            let strip = try #require(browser.duo.strip)
            if !pours { try #require(Self.hasTransition(strip.view.layer)) }
            let lock = browser.privateLock
            lock.owner = DeviceOwner(arguments: ["-PlainPrivateLock", "faceID"])
            lock.hasPrivatePages = { true }
            lock.lockRestoredTabs()
            try #require(lock.isLocked)
            #expect(Self.inks(in: browser) == 0 && Self.covers(in: browser) == 0 && !browser.pill.isPrivateTint)
            #expect(browser.modeFillUI.ink == nil && !browser.modeFillUI.picturesPrivate)
            #expect(!Self.hasTransition(strip.view.layer))
        }
    }

    /// With no picture to fade, the lists still change by the lock's rule, and a lock closing later
    /// ends what they still play.
    @Test(arguments: [true, false]) func theListsFollowTheLockWithNoPicture(locks: Bool) async throws {
        try await Self.withHost(locks: locks) { browser, regular, hidden in
            Motion.debugPlaysPaper = false
            browser.show(hidden)
            await Self.rest(browser)
            browser.panes.view.isHidden = true
            browser.show(regular)
            try #require(Self.inks(in: browser) == 0 && Self.covers(in: browser) == 0)
            let strip = try #require(browser.duo.strip)
            #expect(Self.hasTransition(strip.view.layer) != locks)
            guard !locks else { return }
            let lock = browser.privateLock
            lock.owner = DeviceOwner(arguments: ["-PlainPrivateLock", "faceID"])
            lock.hasPrivatePages = { true }
            lock.lockRestoredTabs()
            try #require(lock.isLocked)
            #expect(!Self.hasTransition(strip.view.layer))
        }
    }

    /// Left alone, it goes by itself and nothing of it stays.
    @Test(arguments: [true, false]) func theInkEndsByItself(toPrivate: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(toPrivate ? regular : hidden)
            await Self.rest(browser)
            browser.show(toPrivate ? hidden : regular)
            weak var ink = browser.modeFillUI.ink
            try await Self.wait { browser.modeFillUI.ink == nil }
            #expect(!browser.isChangingMode && !browser.modeFillUI.picturesPrivate && Self.inks(in: browser) == 0)
            #expect(browser.pill.isPrivateTint == toPrivate)
            // Light as long as the band is private, whichever way it ends.
            #expect(browser.modeFillUI.clockStyle == (toPrivate ? .lightContent : nil))
            if toPrivate { #expect(browser.preferredStatusBarStyle == .lightContent) }
            await Self.settle(browser)
            #expect(ink == nil, "the view and its picture are released")
        }
    }

    /// The clock is said once to change, as the surface passes it, and not before.
    @Test(arguments: [true, false]) func theClockTurnsOnceAtTheSurface(toPrivate: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(toPrivate ? regular : hidden)
            await Self.rest(browser)
            browser.show(toPrivate ? hidden : regular)
            let ink = try #require(browser.modeFillUI.ink)
            browser.view.window?.layoutIfNeeded() // a drain's surface starts with the commit
            // A drain's surface stands until its picture is ink.
            try await Self.wait { ink.time(passing: 20).map { $0 < CACurrentMediaTime() + 10 } ?? false }
            let passes = try #require(ink.time(passing: browser.clockMiddle(in: ink)))
            let left = browser.modeFillUI.clockStyle
            #expect(browser.modeFillUI.holdsClock && left == (toPrivate ? .darkContent : .lightContent))
            var changes = 0, last = left, at = 0.0
            try await Self.wait {
                if browser.modeFillUI.clockStyle != last {
                    if changes == 0 { at = CACurrentMediaTime() }
                    (changes, last) = (changes + 1, browser.modeFillUI.clockStyle)
                }
                return browser.modeFillUI.ink == nil
            }
            #expect(changes >= 1 && browser.preferredStatusBarStyle != left && !browser.modeFillUI.holdsClock)
            #expect(at >= passes - 0.02, "with the surface, not with the tap")
            #expect(at < passes + 0.2, "nor with the end")
        }
    }

    /// The field opening with the change rises from a pill already in the new mode, and what it
    /// searches is never the other mode's.
    @Test func aFieldNeverOpensInTheModeLeft() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            browser.show(hidden)
            browser.textFieldDidBeginEditing(browser.pill.textField)
            #expect(browser.pill.isPrivateTint && browser.data.isPrivate)
            browser.endAddressEditing()
            await Self.rest(browser)
            browser.show(regular)
            await Self.rest(browser)
            browser.openNewTab(private: true)
            #expect(browser.pill.isPrivateTint && browser.data.isPrivate)
        }
    }

    /// The second tap takes over from where the surface is: the same ink, turned round, with the picture of
    /// the screen left now. The first one's picture is gone.
    @Test(arguments: [true, false]) func thereAndBackIsOneSurface(startsPrivate: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            let (first, second) = startsPrivate ? (hidden, regular) : (regular, hidden)
            browser.show(first)
            await Self.rest(browser)
            browser.show(second)
            let ink = try #require(browser.modeFillUI.ink)
            weak var picture = ink.picture
            let whole = ink.duration, start: CGFloat = startsPrivate ? 1 : 0
            try await Self.wait { ink.superview == nil || abs(ink.shareOnScreen - start) > 0.2 }
            try #require(ink.superview != nil)
            let before = ink.shareOnScreen
            browser.show(first)
            #expect(browser.modeFillUI.ink === ink && ink.toPrivate == startsPrivate && Self.inks(in: browser) == 1)
            #expect(abs(ink.shareOnScreen - before) < 0.5 && ink.duration < whole + 0.2)
            #expect(picture == nil || picture?.superview == nil)
            #expect(Self.pictures(in: ink) == 1)
            browser.endModeFill()
            #expect(browser.pill.isPrivateTint == startsPrivate && Self.inks(in: browser) == 0)
        }
    }

    /// Turned back in the same turn: the ink that rose since the tap goes back, and nothing of either stays.
    @Test func backInTheSameTurnLeavesNothing() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            browser.show(hidden)
            browser.show(regular)
            #expect(Self.inks(in: browser) <= 1 && browser.modeFillUI.ink?.toPrivate != true)
            try await Self.wait { browser.modeFillUI.ink == nil }
            #expect(Self.inks(in: browser) == 0 && Self.covers(in: browser) == 0)
            #expect(!browser.isChangingMode && browser.modeFillUI.clockStyle == nil)
            #expect(!browser.pill.isPrivateTint && browser.pill.restingHostText?.string.contains("hidden") == false)
        }
    }

    /// Twenty changes as fast as they can be asked for: one surface, and nothing left of any.
    @Test func twentyQuickChangesLeaveNothing() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            for turn in 0..<20 {
                browser.show(turn % 2 == 0 ? hidden : regular)
                #expect(Self.inks(in: browser) <= 1 && Self.covers(in: browser) == 0)
                await Self.settle(browser)
            }
            try await Self.wait { browser.modeFillUI.ink == nil }
            #expect(Self.inks(in: browser) == 0 && !browser.isChangingMode && !browser.pill.isPrivateTint)
        }
    }

    /// The switcher's Private | Tabs side: the ink over the window, the other list under it at once.
    @Test func theSwitchersSidesPour() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            browser.presentGallery(source: "test")
            await Self.rest(browser)
            let gallery = try #require(browser.tabsUI.gallery), tabs = try #require(browser.tabsUI.galleryTabs)
            try await Self.wait { browser.isShowingGallery && browser.tabsUI.galleryTransition == nil }
            let felt = Felt(browser)
            for toPrivate in [true, false] {
                gallery.showPrivate(toPrivate)
                #expect((browser.modeFillUI.ink?.ground?.superview === gallery.view) == toPrivate, "ink on the cards of a pour")
                browser.view.window?.layoutIfNeeded() // the motion starts with the commit
                let ink = try #require(browser.modeFillUI.ink)
                #expect(ink.toPrivate == toPrivate && tabs.isShowingPrivateTabs == toPrivate)
                #expect(tabs.tabs.map(\.id) == [toPrivate ? hidden.id : regular.id])
                #expect(Self.transitions(in: gallery.view.layer) == [])
                // A drain is felt as its surface starts, over whole ink.
                try await Self.wait { felt.figures.last?.name == (toPrivate ? "privateIn" : "privateOut") }
                try await Self.wait { browser.modeFillUI.ink == nil }
                #expect(Self.inks(in: browser) == 0)
            }
            Motion.debugPlaysPaper = false
            gallery.showPrivate(true)
            #expect(browser.modeFillUI.ink == nil && Self.hasTransition(gallery.view.layer), "the crossfade")
        }
    }

    /// Where nothing pours and leaving locks private, the lists change at once: no card in a fade.
    @Test func theSwitcherFadesNoLockedCards() async throws {
        try await Self.withHost(locks: true) { browser, regular, _ in
            // Over a private page the switcher's regular list leaves nothing: private stays open under it.
            browser.show(regular)
            await Self.rest(browser)
            browser.presentGallery(source: "test")
            let gallery = try #require(browser.tabsUI.gallery), tabs = try #require(browser.tabsUI.galleryTabs)
            try await Self.wait { browser.isShowingGallery && browser.tabsUI.galleryTransition == nil }
            Motion.debugPlaysPaper = false
            gallery.showPrivate(true)
            try await Self.wait { tabs.isShowingPrivateTabs }
            // The way in may fade; it is not this change's.
            await Self.rest(browser)
            gallery.view.layer.removeTransitions()
            gallery.showPrivate(false)
            #expect(!tabs.isShowingPrivateTabs && browser.modeFillUI.ink == nil)
            #expect(Self.transitions(in: gallery.view.layer) == [])
        }
    }

    /// The switcher left while its sides still change: the ink and its picture go with it.
    @Test func theSwitchersInkEndsWithIt() async throws {
        try await Self.withHost { browser, regular, _ in
            browser.show(regular)
            await Self.rest(browser)
            browser.presentGallery(source: "test")
            try await Self.wait { browser.isShowingGallery && browser.tabsUI.galleryTransition == nil }
            try #require(browser.tabsUI.gallery).showPrivate(true)
            try #require(browser.modeFillUI.ink != nil)
            browser.dismissGalleryFading()
            #expect(browser.modeFillUI.ink == nil && Self.inks(in: browser) == 0)
        }
    }

    /// Every press or menu that leads into private makes the ink ready, so the first change of a cold app pours
    /// too. A key and a shortcut have no press before them: they find it made at rest, or made again after a
    /// memory warning (`InkFillReleaseTests`).
    @Test func everyWayInPreparesTheInk() async throws {
        try await Self.withHost { browser, regular, _ in
            browser.show(regular)
            await Self.rest(browser)
            func prepares(_ way: String, _ act: () -> Void) {
                let before = InkFillView.askedForTests
                act()
                #expect(InkFillView.askedForTests > before, "\(way)")
            }
            prepares("a link's menu") { browser.tab(regular, linkMenuShown: true) }
            browser.tab(regular, linkMenuShown: false)
            prepares("the tabs button's menu") { _ = browser.tabsMenuElements() }
            prepares("the start screen's button") { browser.tabsUI.start.onPressShortcut?("start.privateTab") }
            prepares("Leave Private in More") { _ = browser.leavePrivateAction() }
            prepares("the switcher") { browser.presentGallery(source: "test") }
        }
    }

    enum Ending: CaseIterable { case leavesTheFront, switcher, resize, locked, sheet }

    /// It goes at once with its picture, and the bars are the new mode's.
    @Test(arguments: [(Ending.leavesTheFront, true), (.leavesTheFront, false), (.switcher, true), (.switcher, false),
                      (.resize, true), (.resize, false), (.locked, true),
                      (.sheet, true), (.sheet, false)])
    func thePictureNeverOutlives(ending: Ending, toPrivate: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(toPrivate ? regular : hidden)
            await Self.rest(browser)
            let window = try #require(browser.view.window)
            // The search sheet of the launch asks for 120 Hz too, while it closes: what is counted below is the ink's.
            try await Self.wait { Self.fastRequests(in: window.layer) == 0 }
            browser.show(toPrivate ? hidden : regular)
            let ink = try #require(browser.modeFillUI.ink)
            window.layoutIfNeeded() // on its way
            weak var renderer = ink.rendererForTests
            #expect(Self.fastRequests(in: window.layer) > 0 && renderer != nil)
            switch ending {
            case .leavesTheFront: browser.privateSceneWillResignActive()
            case .switcher: browser.presentGallery(source: "test")
            case .resize: browser.viewWillTransition(to: CGSize(width: 800, height: 1100), with: StillCoordinator())
            case .sheet: browser.present(UIViewController(), animated: false)
            case .locked:
                // Only over a private page; leaving pictures none (`leavingWithTheLockOnPicturesNoPage`).
                browser.privateLockUI.isInactive = true
                browser.updatePrivateShield(animated: true)
                #expect(browser.view.window?.alpha == 0)
                #expect(!Self.hasTransition(browser.view.layer))
            }
            #expect(browser.modeFillUI.ink == nil && ink.superview == nil && Self.inks(in: browser) == 0)
            #expect(Self.fastRequests(in: window.layer) == 0, "nothing asks for 120 Hz any more")
            try await Self.wait { renderer == nil } // its thread and link with it
            #expect(browser.pill.isPrivateTint == toPrivate && !browser.modeFillUI.holdsClock)
            #expect(!browser.modeFillUI.picturesPrivate)
            #expect(browser.modeFillUI.clockStyle == (toPrivate ? .lightContent : nil), "the band's clock is the mode's")
        }
    }

    /// The browser's own window draws nothing while the shield is up: the ink is a view of that window, so
    /// even one still there could not show.
    @Test func theInkGoesWithTheBrowsersWindow() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            browser.show(hidden)
            let ink = try #require(browser.modeFillUI.ink)
            let window = try #require(browser.view.window)
            #expect(ink.superview === window && ink.layer.zPosition == 0)
            browser.privateLockUI.isInactive = true
            browser.updatePrivateShield(animated: true)
            #expect(ink.superview == nil && window.alpha == 0)
            // A change under the shield brings none back.
            Self.putUpShield(browser)
            browser.show(regular)
            browser.show(hidden)
            #expect(browser.modeFillUI.ink == nil && Self.inks(in: browser) == 0 && Self.covers(in: browser) == 0)
        }
    }

    /// Under the shield, and on every way out of it, nothing pours and nothing crossfades.
    @Test func nothingPoursUnderTheShieldOrAsItLeaves() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(hidden)
            await Self.rest(browser)
            Self.putUpShield(browser)
            browser.show(regular)
            #expect(browser.isUnderPrivateShield && browser.privateLockUI.shield == nil)
            #expect(browser.modeFillUI.ink == nil && Self.covers(in: browser) == 0 && !browser.pill.isPrivateTint)
            // The shield still counts as leaving: back into private and out again.
            browser.show(hidden)
            #expect(browser.modeFillUI.ink == nil && Self.covers(in: browser) == 0 && browser.pill.isPrivateTint)
            browser.show(regular)
            #expect(browser.modeFillUI.ink == nil && Self.covers(in: browser) == 0 && !browser.pill.isPrivateTint)
        }
    }

    /// Reduce Motion, Low Power Mode and heat keep the crossfade.
    @Test func withoutPaperTheModeCrossfades() async throws {
        try await Self.withHost { browser, regular, hidden in
            Motion.debugPlaysPaper = false
            browser.show(regular)
            await Self.rest(browser)
            browser.show(hidden)
            #expect(browser.modeFillUI.ink == nil && Self.covers(in: browser) == 1 && browser.pill.isPrivateTint)
        }
        Motion.debugPlaysPaper = nil
        Motion.debugReducesMotion = true
        #expect(!Motion.playsPaper)
        Motion.debugReducesMotion = false
    }

    // MARK: Felt

    /// One figure per change, on the ink's own moments, inside the limits every figure keeps.
    @Test(arguments: [true, false]) func theInkIsFeltOnceOnItsOwnMoments(toPrivate: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(toPrivate ? regular : hidden)
            await Self.rest(browser)
            let felt = Felt(browser)
            browser.show(toPrivate ? hidden : regular)
            let ink = try #require(browser.modeFillUI.ink)
            let (foot, top) = (try #require(ink.foot) - ink.start, try #require(ink.top) - ink.start)
            #expect(toPrivate ? foot == 0 && top > foot : top == 0 && foot > top)
            #expect(max(foot, top) < ink.duration)
            try await Self.wait { browser.modeFillUI.ink == nil }
            #expect(felt.figures.count == 1)
            let cue = try #require(felt.figures.first)
            #expect(cue.keepsLimits(gap: FixedChoices.hapticMinimumGap) && cue.name == (toPrivate ? "privateIn" : "privateOut"))
            #expect(cue.taps.count == 2 && zip(cue.taps, [min(foot, top), max(foot, top)]).allSatisfy { abs($0.time - $1) < 0.001 })
            // Soft at the foot, lighter at the top.
            #expect(cue.taps.map(\.style) == (toPrivate ? [.soft, .light] : [.light, .soft]))
            // A tap too late for its frame is dropped, so a busy Mac may play fewer: never another kind.
            #expect(felt.ticks.count <= 2 && felt.ticks.allSatisfy { $0 == .figure }, "no second haptic beside the figure")
        }
    }

    /// Turned back midway: what was still ahead is not felt, and the way back has only its end.
    @Test func inkTurnedBackCancelsItsTaps() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            let felt = Felt(browser)
            browser.show(hidden)
            let ink = try #require(browser.modeFillUI.ink)
            try await Self.wait { ink.superview == nil || ink.shareOnScreen > 0.2 }
            try #require(ink.superview != nil)
            let isAtTop = CACurrentMediaTime() >= (ink.top ?? 0)
            browser.show(regular)
            try #require(browser.modeFillUI.ink === ink && !isAtTop)
            #expect(felt.cancelled >= 1 && ink.top == nil && ink.foot != nil)
            try await Self.wait { browser.modeFillUI.ink == nil }
            #expect(felt.figures.count == 2 && felt.figures.last?.taps.count == 1 && felt.figures.last?.name == "privateOut")
        }
    }

    enum Silence: CaseIterable { case keyCommand, underShield, crossfade }

    @Test(arguments: Silence.allCases) func noFigureWhereNoneBelongs(_ silence: Silence) async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            let felt = Felt(browser)
            switch silence {
            case .keyCommand: Haptic.withoutFeedback { browser.show(hidden) }
            case .underShield:
                Self.putUpShield(browser)
                browser.show(hidden)
            case .crossfade:
                Motion.debugPlaysPaper = false
                browser.show(hidden)
            }
            // Past the first frame, where a figure is sent.
            await Self.settle(browser)
            try await Self.wait { browser.modeFillUI.ink == nil && Self.covers(in: browser) == 0 }
            #expect(felt.figures.isEmpty && felt.ticks.isEmpty)
        }
    }

    /// The lock closing midway takes the taps still ahead with the picture.
    @Test func droppedInkIsFeltNoFurther() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(hidden)
            await Self.rest(browser)
            let felt = Felt(browser)
            browser.show(regular)
            try await Self.wait { !felt.figures.isEmpty }
            try #require(browser.modeFillUI.ink != nil)
            browser.dropModeCrossfades()
            #expect(felt.cancelled >= 1)
            let before = felt.ticks.count
            try await Task.sleep(for: .seconds(FixedChoices.inkPour)) // the time its last tap would have come in
            #expect(felt.ticks.count == before)
        }
    }

    /// Reduce Motion: no figure, one tick with the crossfade.
    @Test func reduceMotionKeepsTheOneTick() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            Motion.debugPlaysPaper = nil
            Motion.debugReducesMotion = true
            defer { Motion.debugReducesMotion = false }
            let felt = Felt(browser)
            browser.show(hidden)
            try await Self.wait { !felt.ticks.isEmpty }
            #expect(felt.ticks == [.selection] && felt.figures.isEmpty)
        }
    }

    // MARK: Another profile's cards

    /// One tick, as the turn passes its middle; none on the tap.
    @Test func aProfilesTurnTicksOnceAtItsMiddle() async throws {
        try await Self.withHost { browser, regular, _ in
            browser.show(regular)
            let work = try #require(browser.session.tabs.addProfile(named: "Work"))
            await Self.rest(browser)
            browser.presentGallery(source: "test")
            await Self.rest(browser)
            let gallery = try #require(browser.tabsUI.gallery)
            let home = try #require(browser.tabsUI.galleryTabs).shownProfile
            let felt = Felt(browser, ticksIn: gallery.view)
            browser.showProfile(work)
            let turn = try #require(gallery.cardsTurn)
            #expect(felt.ticks.isEmpty)
            var share: CGFloat = 0
            try await Self.wait {
                if felt.ticks.isEmpty { share = turn.shareOnScreen }
                return turn.superview == nil
            }
            #expect(felt.ticks == [.selection] && share < 0.75 && felt.figures.isEmpty)
            // Turned back before its middle, it has none.
            browser.showProfile(home)
            let there = try #require(gallery.cardsTurn)
            gallery.dropCardsTurn()
            #expect(there.superview == nil)
            await Self.settle(browser)
            #expect(felt.ticks.count == 1)
        }
    }

    /// The press on the menu takes the cards' picture, the turn uses it, and it never stays.
    @Test func theCardsPictureComesFromThePressAndGoes() async throws {
        try await Self.withHost { browser, regular, _ in
            browser.show(regular)
            let work = try #require(browser.session.tabs.addProfile(named: "Work"))
            await Self.rest(browser)
            browser.presentGallery(source: "test")
            await Self.rest(browser)
            let gallery = try #require(browser.tabsUI.gallery)
            gallery.pictureCards()
            let picture = try #require(gallery.cardsPicture?.view)
            browser.showProfile(work, tick: false)
            #expect(picture.superview === gallery.cardsTurn && gallery.cardsPicture == nil)
            gallery.dropCardsTurn()
            gallery.pictureCards()
            gallery.reloadTabs(animated: false)
            #expect(gallery.cardsPicture == nil, "other cards than the ones pictured")
            // A press that opens no menu (a scroll, a cancel, a finger dragged off) leaves nothing.
            let button = gallery.profileButton.button
            for end in [UIControl.Event.touchCancel, .touchUpOutside] {
                button.sendActions(for: .touchDown)
                #expect(gallery.cardsPicture != nil)
                button.sendActions(for: end)
                try await Self.wait { gallery.cardsPicture == nil }
                #expect(gallery.cardsPicture == nil)
            }
            // Pressed again within that moment: the new press keeps its own picture.
            button.sendActions(for: .touchDown)
            button.sendActions(for: .touchCancel)
            button.sendActions(for: .touchDown)
            let again = try #require(gallery.cardsPicture?.view)
            let pressed = ContinuousClock.now
            try await Self.wait { pressed.duration(to: .now) > .seconds(FixedChoices.barMenuLiftGrace + 0.1) }
            #expect(gallery.cardsPicture?.view === again)
            gallery.pictureCards()
            browser.privateSceneWillResignActive()
            #expect(gallery.cardsPicture == nil)
        }
    }

    @Test func aProfilesCardsTurnAndTurnBack() async throws {
        try await Self.withHost { browser, regular, _ in
            browser.show(regular)
            let work = try #require(browser.session.tabs.addProfile(named: "Work"))
            let other = browser.session.tabs.newTab(url: URL(string: "https://example.invalid/work")!, inBackground: true, profile: work)
            await Self.rest(browser)
            browser.presentGallery(source: "test")
            await Self.rest(browser)
            let gallery = try #require(browser.tabsUI.gallery)
            let tabs = try #require(browser.tabsUI.galleryTabs)
            let home = tabs.shownProfile
            try #require(home != work)
            browser.showProfile(work, tick: false)
            let there = try #require(gallery.cardsTurn)
            #expect(!there.isUserInteractionEnabled && tabs.tabs.map(\.id) == [other.id])
            // The bar has its new row at once: no control comes or goes after the others.
            let done = gallery.bottomBar.doneButton
            #expect(done.isHidden)
            try await Self.wait { there.superview == nil || there.shareOnScreen > 0.1 }
            try #require(there.superview != nil)
            browser.showProfile(home, tick: false)
            let back = try #require(gallery.cardsTurn)
            #expect(back !== there && there.superview == nil && tabs.tabs.contains { $0.id == regular.id })
            #expect(back.duration < Motion.paperDuration, "it turns back from where it is")
            #expect(!done.isHidden && done.alpha == 1)
            // A third profile is a turn of its own, not the way back of the one it ends.
            let third = try #require(browser.session.tabs.addProfile(named: "Third"))
            browser.showProfile(third, tick: false)
            let away = try #require(gallery.cardsTurn)
            browser.showProfile(work, tick: false)
            let own = try #require(gallery.cardsTurn)
            #expect(away.superview == nil && own.duration == Motion.paperDuration)
            browser.privateSceneWillResignActive()
            #expect(gallery.cardsTurn == nil && own.superview == nil)
            #expect(gallery.view.subviews.allSatisfy { $0.layer.zPosition == 0 }, "what is under the cards is back in place")
            // No direction (the private list, a profile deleted): the crossfade.
            gallery.showList(tick: false)
            #expect(gallery.cardsTurn == nil)
            // Without paper the cards fade in place, and the bar still takes its row whole.
            Motion.debugPlaysPaper = false
            await Self.rest(browser)
            browser.showProfile(home, tick: false)
            #expect(gallery.cardsTurn == nil && Self.hasTransition(gallery.view.layer))
            #expect(gallery.view.layer.animation(forKey: kCATransition) == nil && !Self.hasTransition(gallery.bottomBar.layer))
            #expect(!done.isHidden && done.alpha == 1)
        }
    }

    // MARK: Host

    /// What a browser's changes play, from here on.
    @MainActor final class Felt {
        private(set) var figures: [HapticFigure] = []
        private(set) var cancelled = 0
        private(set) var ticks: [Haptic] = []

        init(_ browser: BrowserViewController, ticksIn view: UIView? = nil) {
            browser.modeFillUI.haptics.player.recorder = { [weak self] figure in
                if let figure { self?.figures.append(figure) } else { self?.cancelled += 1 }
            }
            // Other suites' browsers play too: only this one's.
            let own: UIView? = view ?? browser.view
            Haptic.asked = { [weak self, weak own] kind, view in
                if let own, view === own { self?.ticks.append(kind) }
            }
        }
    }

    static func inks(in browser: BrowserViewController) -> Int {
        browser.view.window?.subviews.count { $0 is InkFillView } ?? 0
    }

    /// Animations that hold the display at 120 Hz.
    private static func fastRequests(in layer: CALayer) -> Int {
        (layer.animationKeys() ?? []).count { (layer.animation(forKey: $0)?.preferredFrameRateRange.minimum ?? 0) >= 120 }
            + (layer.sublayers ?? []).reduce(0) { $0 + fastRequests(in: $1) }
    }

    /// The pictures of a screen the ink holds.
    private static func pictures(in ink: InkFillView) -> Int { ink.subviews.reduce(0) { $0 + $1.subviews.count } }

    private static func covers(in browser: BrowserViewController) -> Int {
        browser.view.subviews.count { $0.tag == BrowserViewController.modeCoverTag }
    }

    /// What the shell knows of the page on screen, for a failure's message.
    private static func page(_ browser: BrowserViewController) -> String {
        guard let tab = browser.currentTab else { return "no tab" }
        return "empty \(browser.session.tabs.isEmpty(tab.id)), url \(tab.url?.absoluteString ?? "nil"), asked \(tab.askedURL?.absoluteString ?? "nil"), "
            + "loading \(tab.isLoading), error \(tab.loadError.map { "\($0)" } ?? "nil"), start hidden \(browser.tabsUI.start.isHidden)"
    }

    private static func hasTransition(_ layer: CALayer) -> Bool { !transitions(in: layer).isEmpty }

    /// The views that fade in place, by class, name and the animation's key.
    private static func transitions(in layer: CALayer) -> [String] {
        let view = layer.delegate as? UIView
        let name = "\(view.map { String(describing: type(of: $0)) } ?? "layer") \(view?.accessibilityIdentifier ?? "")"
        return (layer.animationKeys() ?? []).filter { layer.animation(forKey: $0) is CATransition }.map { "\(name) \($0)" }
            + (layer.sublayers ?? []).flatMap { transitions(in: $0) }
    }

    private static func putUpShield(_ browser: BrowserViewController) {
        browser.privateLockUI.window = UIWindow()
        let shield = PrivateShield()
        shield.set(.locked, biometry: .none, tabCount: 1)
        browser.privateLockUI.shield = shield
    }

    static func wait(until condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<500 where !condition() {
            // The interval of a bounded poll: the render server reports neither where it is nor
            // the end of a motion taken off.
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition(), "the wait ran out", sourceLocation: sourceLocation)
    }

    /// Lets the tabs-changed pass (the next main-actor turn) and the layout after it run.
    static func settle(_ browser: BrowserViewController) async {
        for _ in 0..<3 {
            await Task.yield()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        browser.view.layoutIfNeeded()
    }

    /// Settled, with nothing left of the change before.
    static func rest(_ browser: BrowserViewController) async {
        await settle(browser)
        browser.dropModeCrossfades()
        browser.view.layer.removeTransitions()
    }

    /// Frameless's way back holds a picture of the page over it for a moment: a private page's is gone
    /// before another tab shows, whatever that way is up to, and the shell lets go of it.
    @Test(arguments: [true, false])
    func aPictureOfAPageGoesBeforeAnotherTabShows(toPrivate: Bool) async throws {
        try await Self.withHost { browser, regular, _ in
            let other = toPrivate
                ? browser.session.tabs.newTab(url: URL(string: "https://hidden-page.invalid/other")!, isPrivate: true) : regular
            let before = browser.view.subviews.count, inWindow = browser.view.window?.subviews.count
            weak var released: FramelessCovers?
            do {
                let covers = try #require(FramelessCovers(
                    entering: false, root: browser.view, over: browser.panes.view, columnFrame: CGRect(x: 1040, y: 0, width: 60, height: 800),
                    barPicture: UIView(), page: browser.webContainer, pageColor: .white, turnsRound: false
                ))
                browser.framelessUI.hold(covers)
                released = covers
            }
            #expect(browser.view.subviews.count == before + 1, "the page's picture is up")
            browser.show(other)
            #expect(browser.framelessUI.covers == nil && released == nil)
            browser.endModeFill()
            #expect(browser.view.window?.subviews.count == inWindow)
        }
    }

    /// The motion's own end lets go of the pictures too.
    @Test func thePicturesAreReleasedWhenTheyHaveFaded() async throws {
        try await Self.withHost { browser, _, _ in
            browser.framelessUI.hold(FramelessCovers(
                entering: false, root: browser.view, over: browser.panes.view, columnFrame: CGRect(x: 1040, y: 0, width: 60, height: 800),
                barPicture: UIView(), page: browser.webContainer, pageColor: .white, turnsRound: false
            ))
            let covers = try #require(browser.framelessUI.covers), letGo = covers.onGone
            await withCheckedContinuation { faded in
                covers.onGone = {
                    letGo?()
                    faded.resume()
                }
                covers.pageIsReady()
                covers.columnRests()
            }
            #expect(browser.framelessUI.covers == nil)
        }
    }

    /// A window of the Duo's inner size past its launch, with one page of each mode.
    static func withHost(
        layout: TabLayout = .above, locks: Bool = false, _ body: (BrowserViewController, _ regular: Tab, _ hidden: Tab) async throws -> Void
    ) async throws {
        Motion.debugPlaysPaper = true
        // The GPU's part, as the quiet moment after a launch makes it.
        InkFillView.warm(now: true)
        try await wait { InkFillView.isReady }
        defer {
            Motion.debugPlaysPaper = nil
            Haptic.asked = nil
        }
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1100, height: 800))
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.makeKeyAndVisible()
        window.updateTraitsIfNeeded()
        browser.updateTraitsIfNeeded()
        defer {
            browser.dropModeCrossfades()
            browser.sheetUI.driver.stop()
            browser.tabsUI.closeCovers.removeAll()
            browser.tabsUI.toast.hide(animated: false)
            browser.pill.textField.resignFirstResponder()
            window.isHidden = true
            window.rootViewController = nil
        }
        // Said either way: a simulator may answer as a device with a passcode.
        stores.privateLock.owner = DeviceOwner(arguments: ["-PlainPrivateLock", locks ? "faceID" : "noPasscode"])
        _ = await session.tabs.restoreSession()
        browser.tabsUI.isLaunchDone = true
        browser.duo.tabLayout = layout
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        // The launch leaves the field open, and a change with the field open is another one.
        browser.endAddressEditing()
        let regular = session.tabs.newTab(url: URL(string: "https://example.invalid/regular")!)
        browser.show(regular)
        let hidden = session.tabs.newTab(url: URL(string: "https://hidden-page.invalid/private")!, isPrivate: true)
        browser.show(hidden)
        await rest(browser)
        try await body(browser, regular, hidden)
    }
}

/// A resize that moves nothing: the test calls only what comes before it.
private final class StillCoordinator: NSObject, UIViewControllerTransitionCoordinator {
    var isAnimated: Bool { false }
    var presentationStyle: UIModalPresentationStyle { .none }
    var initiallyInteractive: Bool { false }
    var isInterruptible: Bool { false }
    var isInteractive: Bool { false }
    var isCancelled: Bool { false }
    var transitionDuration: TimeInterval { 0 }
    var percentComplete: CGFloat { 0 }
    var completionVelocity: CGFloat { 0 }
    var completionCurve: UIView.AnimationCurve { .linear }
    var containerView: UIView { UIView() }
    var targetTransform: CGAffineTransform { .identity }
    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { nil }
    func view(forKey key: UITransitionContextViewKey) -> UIView? { nil }
    func animate(
        alongsideTransition animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
        completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)? = nil
    ) -> Bool { true }
    func animateAlongsideTransition(
        in view: UIView?, animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
        completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)? = nil
    ) -> Bool { true }
    func notifyWhenInteractionEnds(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}
    func notifyWhenInteractionChanges(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}
}

private extension CALayer {
    func removeTransitions() {
        for key in animationKeys() ?? [] where animation(forKey: key) is CATransition { removeAnimation(forKey: key) }
        for layer in sublayers ?? [] { layer.removeTransitions() }
    }
}
#endif
