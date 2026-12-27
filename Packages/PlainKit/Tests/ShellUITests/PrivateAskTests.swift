#if canImport(UIKit)
import BrowserCore
@testable import DesignSystem
@testable import FeatureUI
import Foundation
@testable import ShellUI
@testable import TabGalleryUI
import Testing
import UIKit
@testable import WebEngine

/// Private is locked and someone on a regular screen asks for it (docs/state-rules.md, "Private lock"): the
/// system asks first and nothing changes under it, then the ink pours and what was asked for happens, once.
/// The answers are `DeviceOwner`'s own for tests, 150 ms after the ask.
extension ModeFillTests {
    /// The ways into private from inside the app.
    enum Door: CaseIterable {
        case newTab, link, key, sidebar, switcher, keyInSwitcher

        var opensATab: Bool { self != .sidebar && self != .switcher }
        var isInSwitcher: Bool { self == .switcher || self == .keyInSwitcher }
        /// Out of the switcher into a new tab: the switcher's own fade, locked or not.
        var pours: Bool { self != .keyInSwitcher }
        /// Keys are felt nowhere.
        var isFelt: Bool { self != .key && self != .keyInSwitcher }
        var opensTheField: Bool { self == .newTab || self == .key || self == .keyInSwitcher }

        @MainActor func ask(_ browser: BrowserViewController, from regular: Tab) {
            switch self {
            case .newTab: browser.openNewTab(private: true)
            case .link: browser.tab(regular, open: URL(string: "https://hidden-page.invalid/link")!, placement: .privateTab)
            case .key, .keyInSwitcher: browser.perform(.newPrivateTab)
            case .sidebar: browser.sidebarTogglePrivate()
            case .switcher: browser.tabsUI.gallery?.showPrivate(true)
            }
        }
    }

    /// What ends the ask with nothing.
    enum Refusal: CaseIterable { case cancel, failure, background, backgroundAfterTheAnswer, lockOpens }

    @Test(arguments: Door.allCases) func theAskComesBeforeTheInk(door: Door) async throws {
        try await Self.withLockedPrivate(answers: "unlock", door: door) { browser, regular, hidden in
            let lock = browser.privateLock, before = Self.privateTabs(browser), felt = Felt(browser)
            door.ask(browser, from: regular)
            // The prompt takes the window's focus, as the system's does.
            browser.privateSceneWillResignActive()
            #expect(lock.isUnlocking)
            Self.expectNothingChanged(browser, regular, before)
            // A second wish while it asks: no second ask, and no second tab.
            door.ask(browser, from: regular)
            // Answered, and the prompt still leaves the screen: locked, and nothing moves yet.
            try await Self.wait { browser.privateLockUI.returning != nil }
            #expect(lock.isUnlocking && lock.isLocked && felt.figures.isEmpty)
            Self.expectNothingChanged(browser, regular, before)

            browser.privateSceneDidBecomeActive()
            try await Self.wait { !lock.isLocked && browser.showsPrivateContent }
            #expect((browser.modeFillUI.ink?.toPrivate == true) == door.pours, "the ink pours")
            #expect(browser.privateLockUI.shield == nil && browser.privateLockUI.window == nil, "no locked screen on the way")
            #expect(Self.privateTabs(browser) == before + (door.opensATab ? 1 : 0), "once")
            if door == .sidebar { #expect(browser.currentTab === hidden) }
            if door == .link { #expect(browser.currentTab?.isPrivate == true && browser.currentTab !== hidden) }
            if door.opensTheField { #expect(browser.isEditingAddress) }
            try await Self.wait { browser.modeFillUI.ink == nil }
            await Self.settle(browser)
            #expect(felt.figures.map(\.name) == (door.isFelt ? ["privateIn"] : []), "felt with the ink")
            #expect(!lock.isLocked && !lock.isUnlocking, "it stays open")
        }
    }

    @Test(arguments: Door.allCases, Refusal.allCases) func noYesLeavesTheScreenAsItIs(door: Door, refusal: Refusal) async throws {
        let answers = switch refusal {
        case .cancel: "cancel,unlock"
        case .failure: "fail,unlock"
        case .background, .backgroundAfterTheAnswer, .lockOpens: "unlock"
        }
        try await Self.withLockedPrivate(answers: answers, door: door) { browser, regular, _ in
            let lock = browser.privateLock, before = Self.privateTabs(browser), felt = Felt(browser)
            door.ask(browser, from: regular)
            browser.privateSceneWillResignActive()
            switch refusal {
            case .cancel, .failure: break
            case .background: browser.privateSceneDidLeave()
            case .backgroundAfterTheAnswer:
                try await Self.wait { browser.privateLockUI.returning != nil }
                browser.privateSceneDidLeave()
            case .lockOpens: lock.hasPrivatePages = { false }
            }
            // The answer comes first, then the window is active again.
            try await Self.wait { !lock.isUnlocking || browser.privateLockUI.returning != nil }
            browser.privateSceneDidBecomeActive()
            try await Self.wait { !lock.isUnlocking }
            await Self.settle(browser)
            Self.expectNothingChanged(browser, regular, before)
            #expect(felt.figures.isEmpty && felt.ticks.isEmpty)
            #expect(!browser.tabsUI.toast.isBusy)
            #expect(lock.isLocked == (refusal != .lockOpens))
            // Asked again, the prompt comes again.
            guard refusal != .lockOpens else { return }
            door.ask(browser, from: regular)
            #expect(lock.isUnlocking)
            try await Self.wait { browser.showsPrivateContent }
            #expect(!lock.isLocked)
        }
    }

    /// The screen that asked gave way to another meanwhile: private never opens, in any window.
    @Test func anotherScreenDropsTheWish() async throws {
        try await Self.withLockedPrivate(answers: "unlock", door: .switcher) { browser, regular, _ in
            let lock = browser.privateLock
            var opened = false
            let observer = NotificationCenter.default.addObserver(forName: PrivateLock.didChange, object: lock, queue: nil) { _ in
                MainActor.assumeIsolated { opened = opened || !lock.isLocked }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            Door.switcher.ask(browser, from: regular)
            browser.privateSceneWillResignActive()
            try await Self.wait { browser.privateLockUI.returning != nil }
            // Still fading out as the answer comes to count.
            browser.dismissGalleryFading()
            try #require(browser.isShowingGallery)
            browser.privateSceneDidBecomeActive()
            try await Self.wait { !lock.isUnlocking }
            await Self.settle(browser)
            #expect(lock.isLocked && !opened && !browser.showsPrivateContent)
        }
    }

    /// Sound held the lock open as private was left, and has stopped since: the way back in asks.
    @Test func aLockHeldBySoundAsksOnceItIsQuiet() async throws {
        try await Self.withLockedPrivate(answers: "unlock", door: .newTab) { browser, regular, hidden in
            let lock = browser.privateLock
            _ = await lock.unlock()
            browser.show(hidden)
            lock.privateMediaPlays = { true }
            browser.show(regular)
            await Self.rest(browser)
            try #require(!lock.isLocked)
            lock.privateMediaPlays = { false }
            Door.newTab.ask(browser, from: regular)
            #expect(lock.isUnlocking && !browser.showsPrivateContent)
            try await Self.wait { browser.showsPrivateContent }
        }
    }

    /// A locked screen that came up while another window asked has its button back when that ask ends.
    @Test func aCancelGivesTheOtherButtonsBack() async throws {
        try await Self.withLockedPrivate(answers: "cancel", door: .newTab) { browser, _, _ in
            let lock = browser.privateLock
            var told = 0
            let observer = NotificationCenter.default.addObserver(forName: PrivateLock.didChange, object: lock, queue: nil) { _ in
                MainActor.assumeIsolated { told += lock.isUnlocking ? 0 : 1 }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            #expect(await lock.unlock() == .cancelled)
            #expect(told == 1)
        }
    }

    /// Reduce Motion, Low Power Mode or a hot phone: the crossfade, after the ask too.
    @Test func whereNothingPoursItCrossfadesAfterTheAsk() async throws {
        try await Self.withLockedPrivate(answers: "unlock", door: .newTab) { browser, regular, _ in
            Motion.debugPlaysPaper = false
            Door.newTab.ask(browser, from: regular)
            #expect(!browser.isChangingMode)
            try await Self.wait { browser.showsPrivateMode }
            #expect(browser.modeFillUI.ink == nil && browser.isChangingMode && browser.privateLockUI.shield == nil)
        }
    }

    /// From outside the app (the shortcut), private comes up behind its locked screen, as on a launch.
    @Test func fromOutsideTheLockedScreenComes() async throws {
        try await Self.withLockedPrivate(answers: "cancel", door: .newTab) { browser, _, _ in
            browser.openNewTab(private: true, cause: .late(browser.sidePaneTicket(), door: "test"))
            #expect(browser.showsPrivateMode && browser.isPrivateLocked && browser.modeFillUI.ink == nil)
        }
    }

    private static func privateTabs(_ browser: BrowserViewController) -> Int { browser.session.tabs.entries(private: true).count }

    private static func expectNothingChanged(
        _ browser: BrowserViewController, _ regular: Tab, _ tabs: Int, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(!browser.showsPrivateContent && browser.currentTab === regular, sourceLocation: sourceLocation)
        #expect(privateTabs(browser) == tabs, sourceLocation: sourceLocation)
        #expect(!browser.isEditingAddress && browser.modeFillUI.ink == nil, sourceLocation: sourceLocation)
        #expect(browser.privateLockUI.shield == nil, sourceLocation: sourceLocation)
    }

    /// A regular page on screen (under the switcher for its doors), and private locked behind it.
    private static func withLockedPrivate(
        answers: String, door: Door, _ body: (BrowserViewController, _ regular: Tab, _ hidden: Tab) async throws -> Void
    ) async throws {
        try await withHost(locks: true) { browser, regular, hidden in
            let lock = browser.privateLock
            lock.owner = DeviceOwner(arguments: ["-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", answers])
            browser.show(regular)
            try await wait { lock.isLocked }
            await rest(browser)
            if door.isInSwitcher {
                browser.presentGallery(source: "test")
                try await wait { browser.isShowingGallery && browser.tabsUI.galleryTransition == nil }
            }
            try await body(browser, regular, hidden)
        }
    }
}
#endif
