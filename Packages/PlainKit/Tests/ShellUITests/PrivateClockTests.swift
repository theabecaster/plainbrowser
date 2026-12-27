#if os(iOS)
import BrowserCore
@testable import DesignSystem
@testable import FeatureUI
import Foundation
@testable import ShellUI
import Testing
import UIKit
@testable import WebEngine

/// The clock's color after unlocking private tabs: from the moment the locked screen starts to leave,
/// it is the color of the screen under it, never the locked screen's own.
@MainActor @Suite(.serialized, .ownMessages, .ownMotion, .timeLimit(.minutes(2)))
struct PrivateClockTests {
    private typealias Walk = PrivateFlowWalkTests

    /// A page leaves the color to the system (dark on a light page, light on a dark one). The locked
    /// screen's own is light, also when it comes back.
    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func aPageTakesItsClockBack(style: UIUserInterfaceStyle) async throws {
        let (browser, window) = try await Self.makeHost(style)
        defer { Walk.tearDown(browser, in: window) }
        let regular = try #require(browser.currentTab)
        let page = Self.privatePage(in: browser)
        for round in 1...2 {
            let locked = try await Self.lock(browser, from: regular, to: page)
            #expect(locked.preferredStatusBarStyle == .lightContent, "locked, round \(round)")
            await Self.unlock(browser)
            #expect(browser.privateLockUI.shield == nil)
            // The page is what shows: its address never loads here.
            browser.tabsUI.prefersLightStatusBar = false
            #expect(locked.preferredStatusBarStyle == .default, "unlocked, round \(round)")
        }
    }

    /// The empty private screen is drawn dark in either mode: the clock stays light all the way.
    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func theEmptyPrivateScreenKeepsItLight(style: UIUserInterfaceStyle) async throws {
        let (browser, window) = try await Self.makeHost(style)
        defer { Walk.tearDown(browser, in: window) }
        let regular = try #require(browser.currentTab)
        _ = Self.privatePage(in: browser)
        let empty = browser.session.tabs.newTab(isPrivate: true)
        let locked = try await Self.lock(browser, from: regular, to: empty)
        await Self.unlock(browser)
        #expect(browser.privateLockUI.shield == nil)
        #expect(locked.leavesFor === browser && browser.preferredStatusBarStyle == .lightContent)
        #expect(locked.preferredStatusBarStyle == .lightContent)
    }

    /// Messages filling the window stands on its own paper: the clock is the system's from the moment its
    /// edge reaches the clock, and light on the empty private screen again once it has left.
    @Test(arguments: [false, true])
    func messagesOverTheEmptyPrivateScreenHasItsOwnClock(reduceMotion: Bool) async throws {
        let (model, service) = (MessagesEntry.debugModelOverride, MessagesEntry.service)
        MessagesEntry.debugModelOverride = MessagesFixtureModel(.standard)
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = model
            MessagesEntry.service = service
        }
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        browser.openNewTab(private: true)
        await Walk.rest(browser)
        // The clock turns with the change of mode, not with the tap.
        while browser.isChangingMode || browser.modeFillUI.ink != nil { await Task.yield() }
        #expect(browser.preferredStatusBarStyle == .lightContent)
        Motion.debugReducesMotion = reduceMotion
        defer { Motion.debugReducesMotion = false }
        for _ in 1...2 {
            #expect(browser.setMessagesOpen(true, motion: .animated, cause: .user))
            #expect(browser.preferredStatusBarStyle == .lightContent, "not before it is there")
            await Self.messagesRests(in: browser)
            #expect(browser.preferredStatusBarStyle == .default)
            #expect(browser.setMessagesOpen(false, motion: .animated, cause: .user))
            #expect(browser.preferredStatusBarStyle == .default, "not before it has left")
            await Self.messagesRests(in: browser)
            #expect(browser.preferredStatusBarStyle == .lightContent)
        }
        // At once, without a motion.
        browser.setMessagesOpen(true, motion: .instant, cause: .user)
        #expect(browser.preferredStatusBarStyle == .default)
        browser.setMessagesOpen(false, motion: .instant, cause: .user)
        #expect(browser.preferredStatusBarStyle == .lightContent)
    }

    /// Reduce Motion: the locked screen is gone at once, and its clear window lets touches through
    /// until the system has seen the page.
    @Test func withReduceMotionTheClearWindowStaysAMoment() async throws {
        let (browser, window) = try await Self.makeHost(.light)
        defer { Walk.tearDown(browser, in: window) }
        let regular = try #require(browser.currentTab)
        let locked = try await Self.lock(browser, from: regular, to: Self.privatePage(in: browser))
        let over = try #require(browser.privateLockUI.window)
        Motion.debugReducesMotion = true
        defer { Motion.debugReducesMotion = false }
        await Self.unlock(browser)
        #expect(browser.privateLockUI.shield == nil && locked.shield.alpha == 0)
        #expect(!over.isHidden && !over.isUserInteractionEnabled)
        while !over.isHidden { await Task.yield() }
    }

    /// The slide is put at its end: a test's window without a screen gives it no frames. A fade ends by itself.
    private static func messagesRests(in browser: BrowserViewController) async {
        if browser.messagesUI.surfaceDriver.isRunning { return browser.messagesUI.surfaceDriver.complete() }
        await withCheckedContinuation { continuation in
            browser.messagesUI.afterSurfaceRest.append { continuation.resume() }
        }
    }

    private static func makeHost(_ style: UIUserInterfaceStyle) async throws -> (BrowserViewController, UIWindow) {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        window.overrideUserInterfaceStyle = style
        browser.privateLock.owner = DeviceOwner(arguments: ["-PlainPrivateLock", "faceID"])
        browser.openNewTab(private: false)
        await Walk.rest(browser)
        return (browser, window)
    }

    private static func privatePage(in browser: BrowserViewController) -> Tab {
        browser.session.tabs.newTab(url: URL(string: "https://example.invalid/1")!, isPrivate: true)
    }

    /// Private is shown, left (that locks it) and shown again: the locked screen's controller.
    private static func lock(
        _ browser: BrowserViewController, from regular: Tab, to tab: Tab
    ) async throws -> PrivateShieldController {
        if !browser.privateLock.isLocked {
            browser.show(tab)
            await Walk.rest(browser)
            browser.show(regular)
            await Walk.rest(browser)
        }
        try #require(browser.privateLock.isLocked)
        browser.show(tab)
        return try #require(browser.privateLockUI.window?.rootViewController as? PrivateShieldController)
    }

    /// The locked screen may be asking by itself already: that answer unlocks too.
    private static func unlock(_ browser: BrowserViewController) async {
        _ = await browser.privateLock.unlock()
        while browser.privateLock.isUnlocking { await Task.yield() }
    }
}
#endif
