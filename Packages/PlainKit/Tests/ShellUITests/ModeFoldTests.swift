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

/// Into private and out of it the page folds (`PaperFold`), and never where a private page could be
/// seen: not under the private shield, not on the way out of it, not once the app leaves the front.
/// The shield is put up by hand: the test host has no window scene to make one in.
@MainActor @Suite(.serialized, .ownMotion, .timeLimit(.minutes(2)))
struct ModeFoldTests {
    @Test(arguments: [true, false], [TabLayout.above, .left])
    func theModeFoldsAndIsLiveAtOnce(toPrivate: Bool, layout: TabLayout) async throws {
        try await Self.withHost(layout: layout) { browser, regular, hidden in
            browser.show(toPrivate ? regular : hidden)
            await Self.rest(browser)
            browser.show(toPrivate ? hidden : regular)
            let fold = try #require(browser.modeFoldUI.fold)
            #expect(browser.showsPrivateMode == toPrivate && browser.data.isPrivate == toPrivate)
            #expect(!fold.isUserInteractionEnabled, "taps go to the new page")
            #expect(Self.folds(in: browser) == 1 && Self.covers(in: browser) == 0)
        }
    }

    /// The tab row lists the new mode's tabs from the first frame; the bars keep their colours until
    /// the edge passes them, then change together, while the page still folds. Nothing fades.
    @Test(arguments: [true, false]) func theBarsChangeInOneStep(toPrivate: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(toPrivate ? regular : hidden)
            await Self.rest(browser)
            let strip = try #require(browser.duo.strip)
            // The fold's own end comes far later than the step, however busy the Mac is.
            browser.view.layer.speed = 0.01
            browser.show(toPrivate ? hidden : regular)
            #expect((strip.items[hidden.id] != nil) == toPrivate && (strip.items[regular.id] != nil) != toPrivate)
            #expect(browser.modeFoldUI.holdsChrome && browser.pill.isPrivateTint != toPrivate)
            let left = try #require(browser.pill.restingHostText?.string)
            #expect((strip.view.overrideUserInterfaceStyle == .dark) != toPrivate)
            // The row left stands over the live one, which keeps its taps.
            let held = browser.modeFoldUI.held
            #expect(held.count == 2 && held.allSatisfy { $0.superview != nil && !$0.isUserInteractionEnabled })
            #expect(strip.view.layer.mask != nil && strip.view.isUserInteractionEnabled)
            #expect(Self.transitions(in: browser.view.layer) == [], "one list's titles would lie over the other's")
            let fold = try #require(browser.modeFoldUI.fold)
            #expect(fold.frame.minY > browser.panes.view.frame.minY, "no paper passes under the band's glass")
            try await Self.wait { !browser.modeFoldUI.holdsChrome }
            #expect(browser.modeFoldUI.fold != nil, "at the edge, not at the fold's end")
            #expect(browser.modeFoldUI.held.isEmpty && held.allSatisfy { $0.superview == nil } && strip.view.layer.mask == nil)
            #expect(browser.pill.isPrivateTint == toPrivate)
            #expect(browser.pill.restingHostText?.string != left, "the address and its mark come with the colours")
            #expect((strip.view.overrideUserInterfaceStyle == .dark) == toPrivate)
            #expect(Self.transitions(in: browser.view.layer) == [], "one list's titles would lie over the other's")
        }
    }

    /// With the lock on, the page left is gone with the tap, folding or crossfading: bare private
    /// ground stands for it. With the lock off it is the page's own picture.
    @Test(arguments: [true, false], [true, false])
    func leavingWithTheLockOnPicturesNoPage(locks: Bool, folds: Bool) async throws {
        try await Self.withHost(locks: locks) { browser, regular, hidden in
            Motion.debugPlaysPaper = folds
            browser.show(hidden)
            await Self.rest(browser)
            browser.setClock(nil) // as private entered under the lock leaves it
            // The test's page never loads: its address is put in the bar here.
            browser.pill.display(url: URL(string: "https://hidden-page.invalid/private")!)
            try #require(browser.pill.restingHostText?.string.contains("hidden") == true)
            browser.show(regular)
            try #require((browser.modeFoldUI.fold != nil) == folds)
            if folds { #expect(browser.modeFoldUI.clockStyle == .lightContent, "the system's own choice fades") }
            let picture = try #require(
                browser.modeFoldUI.fold?.picture ?? browser.view.subviews.first { $0.tag == BrowserViewController.modeCoverTag }
            )
            #expect((type(of: picture) == UIView.self) == locks && browser.modeFoldUI.picturesPrivate != locks)
            if folds {
                let left = browser.pill.restingHostText?.string.contains("hidden") ?? false
                #expect(browser.pill.isPrivateTint && left != locks, "a locked page's address goes with it")
            }
            if locks {
                #expect(picture.subviews.isEmpty && picture.layer.contents == nil)
                #expect(picture.backgroundColor?.resolvedColor(with: picture.traitCollection).cgColor.alpha == 1)
            }
            #expect(browser.duo.strip?.items[hidden.id] == nil, "no private title in the live row")
            if locks { #expect(browser.modeFoldUI.held.isEmpty && browser.duo.strip?.view.layer.mask == nil, "nor in a picture of it") }
            if locks, let strip = browser.duo.strip { #expect(!Self.hasTransition(strip.view.layer), "the row changes at once") }
        }
    }

    /// A lock closing during the change ends it at once, folding or crossfading.
    @Test(arguments: [true, false]) func aLockClosingMidwayEndsTheChange(folds: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            Motion.debugPlaysPaper = folds
            browser.show(hidden)
            await Self.rest(browser)
            browser.show(regular)
            try #require((browser.modeFoldUI.fold != nil) == folds && Self.covers(in: browser) == (folds ? 0 : 1))
            try #require(browser.modeFoldUI.picturesPrivate)
            let strip = try #require(browser.duo.strip)
            if !folds { try #require(Self.hasTransition(strip.view.layer)) }
            let lock = browser.privateLock
            lock.owner = DeviceOwner(arguments: ["-PlainPrivateLock", "faceID"])
            lock.hasPrivatePages = { true }
            lock.lockRestoredTabs()
            try #require(lock.isLocked)
            #expect(Self.folds(in: browser) == 0 && Self.covers(in: browser) == 0 && !browser.pill.isPrivateTint)
            #expect(browser.modeFoldUI.held.isEmpty && browser.modeFoldUI.fold == nil && !browser.modeFoldUI.picturesPrivate)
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
            try #require(Self.folds(in: browser) == 0 && Self.covers(in: browser) == 0)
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

    /// Left alone, the step comes by itself and nothing of the fold stays.
    @Test func theFoldEndsByItself() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            browser.show(hidden)
            try await Self.wait { browser.modeFoldUI.fold == nil }
            #expect(browser.modeFoldUI.fold == nil && !browser.modeFoldUI.holdsChrome && !browser.isChangingMode)
            #expect(browser.pill.isPrivateTint && browser.modeFoldUI.held.isEmpty)
            #expect(Self.folds(in: browser) == 0)
            // Light as long as the band is private, whichever way it ends.
            #expect(browser.preferredStatusBarStyle == .lightContent)
            Motion.debugPlaysPaper = false
            browser.show(regular)
            #expect(browser.modeFoldUI.clockStyle == nil)
        }
    }

    /// The field opening with the change rises from a pill already in the new mode, and what it
    /// searches is never the other mode's.
    @Test func aFieldNeverOpensInTheModeLeft() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            browser.show(hidden)
            try #require(browser.modeFoldUI.holdsChrome)
            browser.textFieldDidBeginEditing(browser.pill.textField)
            #expect(browser.pill.isPrivateTint && browser.data.isPrivate && !browser.modeFoldUI.holdsChrome)
            browser.endAddressEditing()
            await Self.rest(browser)
            browser.show(regular)
            await Self.rest(browser)
            browser.openNewTab(private: true)
            #expect(browser.pill.isPrivateTint && !browser.modeFoldUI.holdsChrome)
        }
    }

    /// The second tap takes over from where the page is; the first one's picture goes with it.
    @Test(arguments: [true, false]) func thereAndBackIsOneFold(startsPrivate: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            let (first, second) = startsPrivate ? (hidden, regular) : (regular, hidden)
            browser.show(first)
            await Self.rest(browser)
            browser.show(second)
            let there = try #require(browser.modeFoldUI.fold)
            // On its way, by the render server's own clock.
            let start: CGFloat = startsPrivate ? 1 : 0
            try await Self.wait { there.superview == nil || abs(there.shareOnScreen - start) > 0.1 }
            try #require(there.superview != nil)
            browser.show(first)
            let back = try #require(browser.modeFoldUI.fold)
            #expect(back !== there && there.superview == nil && Self.folds(in: browser) == 1)
            #expect(back.duration < Motion.paperDuration, "it starts from where the first one was")
            browser.show(second)
            browser.show(first)
            #expect(Self.folds(in: browser) <= 1 && Self.covers(in: browser) == 0)
            browser.endModeFold()
            browser.settleModeChrome()
            #expect(browser.pill.isPrivateTint == startsPrivate)
        }
    }

    /// Turned back before the first one was drawn: nothing moves, and nothing of either stays.
    @Test func backInTheSameFrameLeavesNothing() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            browser.show(hidden)
            browser.show(regular)
            #expect(browser.modeFoldUI.fold == nil && Self.folds(in: browser) == 0 && Self.covers(in: browser) == 0)
            #expect(!browser.modeFoldUI.holdsChrome && !browser.isChangingMode && browser.modeFoldUI.clockStyle == nil)
            #expect(!browser.pill.isPrivateTint && browser.pill.restingHostText?.string.contains("hidden") == false)
        }
    }

    enum Ending: CaseIterable { case leavesTheFront, switcher, resize, locked }

    /// Its picture goes at once, and the bars are the new mode's.
    @Test(arguments: [(Ending.leavesTheFront, true), (.leavesTheFront, false), (.switcher, true), (.switcher, false),
                      (.resize, true), (.resize, false), (.locked, true)])
    func thePictureNeverOutlives(ending: Ending, toPrivate: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(toPrivate ? regular : hidden)
            await Self.rest(browser)
            browser.show(toPrivate ? hidden : regular)
            let fold = try #require(browser.modeFoldUI.fold)
            switch ending {
            case .leavesTheFront: browser.privateSceneWillResignActive()
            case .switcher: browser.presentGallery(source: "test")
            case .resize: browser.viewWillTransition(to: CGSize(width: 800, height: 1100), with: StillCoordinator())
            case .locked:
                // Only over a private page; leaving pictures none (`leavingWithTheLockOnPicturesNoPage`).
                browser.privateLockUI.isInactive = true
                browser.updatePrivateShield(animated: true)
                #expect(browser.view.window?.alpha == 0)
                #expect(!Self.hasTransition(browser.view.layer))
            }
            #expect(browser.modeFoldUI.fold == nil && fold.superview == nil && Self.folds(in: browser) == 0)
            #expect(!browser.modeFoldUI.holdsChrome && browser.pill.isPrivateTint == toPrivate)
            #expect(browser.modeFoldUI.held.isEmpty && browser.duo.strip?.view.layer.mask == nil)
            #expect(!browser.modeFoldUI.picturesPrivate)
            #expect(browser.modeFoldUI.clockStyle == (toPrivate ? .lightContent : nil), "the band's clock is the mode's")
        }
    }

    /// The browser's own window draws nothing while the shield is up: a fold is a view of the page's
    /// screen, so even one still there could not show.
    @Test func theFoldGoesWithTheBrowsersWindow() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            browser.show(hidden)
            let fold = try #require(browser.modeFoldUI.fold)
            #expect(fold.superview === browser.view && fold.layer.zPosition == 0)
            browser.privateLockUI.isInactive = true
            browser.updatePrivateShield(animated: true)
            let window = try #require(browser.view.window)
            #expect(fold.superview == nil && window.alpha == 0)
            // A change under the shield brings none back.
            Self.putUpShield(browser)
            browser.show(regular)
            browser.show(hidden)
            #expect(browser.modeFoldUI.fold == nil && Self.folds(in: browser) == 0 && Self.covers(in: browser) == 0)
        }
    }

    /// Under the shield, and on every way out of it, nothing folds and nothing crossfades.
    @Test func nothingFoldsUnderTheShieldOrAsItLeaves() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(hidden)
            await Self.rest(browser)
            Self.putUpShield(browser)
            browser.show(regular)
            #expect(browser.isUnderPrivateShield && browser.privateLockUI.shield == nil)
            #expect(browser.modeFoldUI.fold == nil && Self.covers(in: browser) == 0 && !browser.pill.isPrivateTint)
            // The shield still counts as leaving: back into private and out again.
            browser.show(hidden)
            #expect(browser.modeFoldUI.fold == nil && Self.covers(in: browser) == 0 && browser.pill.isPrivateTint)
            browser.show(regular)
            #expect(browser.modeFoldUI.fold == nil && Self.covers(in: browser) == 0 && !browser.pill.isPrivateTint)
        }
    }

    /// Reduce Motion, Low Power Mode and heat keep the crossfade.
    @Test func withoutPaperTheModeCrossfades() async throws {
        try await Self.withHost { browser, regular, hidden in
            Motion.debugPlaysPaper = false
            browser.show(regular)
            await Self.rest(browser)
            browser.show(hidden)
            #expect(browser.modeFoldUI.fold == nil && Self.covers(in: browser) == 1 && browser.pill.isPrivateTint)
        }
        Motion.debugPlaysPaper = nil
        Motion.debugReducesMotion = true
        #expect(!Motion.playsPaper)
        Motion.debugReducesMotion = false
    }

    // MARK: Felt

    /// One figure per fold, on the fold's own moments, inside the limits every figure keeps.
    @Test(arguments: [true, false]) func theFoldIsFeltOnceOnItsOwnMoments(toPrivate: Bool) async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(toPrivate ? regular : hidden)
            await Self.rest(browser)
            let felt = Felt(browser)
            browser.show(toPrivate ? hidden : regular)
            let fold = try #require(browser.modeFoldUI.fold)
            let (leaves, lands) = (try #require(fold.leaves), try #require(fold.lands))
            // The first sample at or past the share: within a frame of the display.
            #expect(leaves < lands && lands < fold.duration && fold.duration == Motion.paperDuration)
            try await Self.wait { browser.modeFoldUI.fold == nil }
            #expect(felt.figures.count == 1)
            let cue = try #require(felt.figures.first)
            #expect(cue.keepsLimits(gap: FixedChoices.hapticMinimumGap) && cue.name == (toPrivate ? "privateIn" : "privateOut"))
            #expect(cue.taps.count == 2 && zip(cue.taps, [leaves, lands]).allSatisfy { abs($0.time - $1) < 0.001 })
            // The crisp one lands on the way in and opens on the way out.
            let (first, last) = (try #require(cue.taps.first), try #require(cue.taps.last))
            #expect(first.style == (toPrivate ? .soft : .rigid) && last.style == (toPrivate ? .rigid : .soft))
            // A tap too late for its frame is dropped, so a busy Mac may play fewer: never another kind.
            #expect(felt.ticks.count <= 2 && felt.ticks.allSatisfy { $0 == .figure }, "no second haptic beside the figure")
        }
    }

    /// Turned back midway: what was still ahead is not felt, and the way back has only its landing.
    @Test func aFoldTurnedBackCancelsItsTaps() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            let felt = Felt(browser)
            browser.show(hidden)
            let there = try #require(browser.modeFoldUI.fold)
            try await Self.wait { there.superview == nil || (there.shareOnScreen > 0.2 && felt.figures.count == 1) }
            try #require(there.superview != nil)
            browser.show(regular)
            let back = try #require(browser.modeFoldUI.fold)
            #expect(felt.cancelled == 1 && back.leaves == nil && back.lands != nil)
            try await Self.wait { browser.modeFoldUI.fold == nil }
            #expect(felt.figures.count == 2 && felt.figures.last?.taps.count == 1 && felt.figures.last?.name == "privateOut")
        }
    }

    enum Silence: CaseIterable { case sameFrame, keyCommand, underShield, crossfade }

    @Test(arguments: Silence.allCases) func noFigureWhereNoneBelongs(_ silence: Silence) async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(regular)
            await Self.rest(browser)
            let felt = Felt(browser)
            switch silence {
            case .sameFrame:
                browser.show(hidden)
                browser.show(regular)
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
            try await Self.wait { browser.modeFoldUI.fold == nil && Self.covers(in: browser) == 0 }
            #expect(felt.figures.isEmpty && felt.ticks.isEmpty)
        }
    }

    /// The lock closing midway takes the taps still ahead with the picture.
    @Test func aDroppedFoldIsFeltNoFurther() async throws {
        try await Self.withHost { browser, regular, hidden in
            browser.show(hidden)
            await Self.rest(browser)
            let felt = Felt(browser)
            browser.show(regular)
            try await Self.wait { !felt.figures.isEmpty }
            try #require(browser.modeFoldUI.fold != nil)
            browser.dropModeCrossfades()
            #expect(felt.cancelled == 1)
            let before = felt.ticks.count
            try await Task.sleep(for: .seconds(Motion.paperDuration)) // the time its landing would have come in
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
    @MainActor private final class Felt {
        private(set) var figures: [HapticFigure] = []
        private(set) var cancelled = 0
        private(set) var ticks: [Haptic] = []

        init(_ browser: BrowserViewController, ticksIn view: UIView? = nil) {
            browser.modeFoldUI.haptics.player.recorder = { [weak self] figure in
                if let figure { self?.figures.append(figure) } else { self?.cancelled += 1 }
            }
            // Other suites' browsers play too: only this one's.
            let own: UIView? = view ?? browser.view
            Haptic.asked = { [weak self, weak own] kind, view in
                if let own, view === own { self?.ticks.append(kind) }
            }
        }
    }

    private static func folds(in browser: BrowserViewController) -> Int {
        browser.view.subviews.count { $0 is PaperFold }
    }

    private static func covers(in browser: BrowserViewController) -> Int {
        browser.view.subviews.count { $0.tag == BrowserViewController.modeCoverTag }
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

    private static func wait(until condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<500 where !condition() {
            // The interval of a bounded poll: the render server reports neither where it is nor
            // the end of a motion taken off.
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition(), "the wait ran out", sourceLocation: sourceLocation)
    }

    /// Lets the tabs-changed pass (the next main-actor turn) and the layout after it run.
    private static func settle(_ browser: BrowserViewController) async {
        for _ in 0..<3 {
            await Task.yield()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        browser.view.layoutIfNeeded()
    }

    /// Settled, with nothing left of the change before.
    private static func rest(_ browser: BrowserViewController) async {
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
    private static func withHost(
        layout: TabLayout = .above, locks: Bool = false, _ body: (BrowserViewController, _ regular: Tab, _ hidden: Tab) async throws -> Void
    ) async throws {
        Motion.debugPlaysPaper = true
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
        // The launch leaves the field open, and a change with the field open holds no bars.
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
