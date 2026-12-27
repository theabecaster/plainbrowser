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
            #expect(browser.modeFillUI.ink?.toPrivate == true, "the ink pours")
            #expect(browser.privateLockUI.shield == nil && browser.privateLockUI.window == nil, "no locked screen on the way")
            try await Self.wait { felt.figures.map(\.name) == ["privateIn"] }
            #expect(Self.privateTabs(browser) == before + (door.opensATab ? 1 : 0), "once")
            if door == .sidebar { #expect(browser.currentTab === hidden) }
            if door == .link { #expect(browser.currentTab?.isPrivate == true && browser.currentTab !== hidden) }
            if door.opensTheField { #expect(browser.isEditingAddress) }
            try await Self.wait { browser.modeFillUI.ink == nil }
            await Self.settle(browser)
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
            if refusal != .backgroundAfterTheAnswer { browser.privateSceneDidBecomeActive() }
            try await Self.wait { !lock.isUnlocking }
            browser.privateSceneDidBecomeActive()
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

    /// A window that only passed the ask on shows nothing private: private closes again.
    @Test func privateIsNotLeftOpenWhereNothingCameOfIt() async throws {
        try await Self.withLockedPrivate(answers: "unlock", door: .switcher) { browser, regular, _ in
            Door.switcher.ask(browser, from: regular)
            browser.tabsUI.gallery = nil
            try await Self.wait { !browser.privateLock.isUnlocking }
            await Self.settle(browser)
            #expect(browser.privateLock.isLocked && !browser.showsPrivateMode)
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
