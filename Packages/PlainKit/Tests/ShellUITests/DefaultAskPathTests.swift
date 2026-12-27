#if canImport(UIKit) && DEBUG
import BrowserCore
@testable import FeatureUI
import Foundation
@testable import ShellUI
import Storage
import Testing
import UIKit
import WebEngine

/// From what an older build kept on the phone to the default-browser row in the open field
/// (docs/decisions.md, "The default-browser reminder really shows"): the rules are
/// `DefaultBrowserAsksTests`'; this is what a person sees of them.
@MainActor @Suite(.serialized) struct DefaultAskPathTests {
    /// A phone with `kept` on it, for a build that can be the default.
    private func phone(_ kept: DefaultBrowserKept) -> UserDefaults {
        let name = "DefaultAskPathTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        kept.put(in: defaults)
        return defaults
    }

    /// `launch`: what happens to the launch's own field, before any tab is in.
    private func withBrowser(
        _ phone: UserDefaults, splash: Bool = false, launch: (BrowserViewController) throws -> Void = { _ in },
        _ body: (BrowserViewController) async throws -> Void = { _ in }
    ) async throws {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        browser.defaultAsk.read = {
            DefaultBrowserPrompts.laterAsk(arguments: [], defaults: phone, entitled: true) == .shows
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        if splash { browser.holdLaunchKeyboard() }
        window.rootViewController = browser
        window.makeKeyAndVisible()
        defer {
            browser.sheetUI.driver.stop()
            browser.pill.textField.resignFirstResponder()
            window.isHidden = true
            window.rootViewController = nil
        }
        try launch(browser)
        _ = await session.tabs.restoreSession()
        browser.endAddressEditing()
        try await body(browser)
    }

    /// Opens the field as a tap on the bar does. Returns whether the ask is a row in the sheet.
    private func opensWithRow(_ browser: BrowserViewController) -> Bool {
        browser.endAddressEditing()
        browser.pillTapped()
        #expect(browser.isEditingAddress)
        let isInSheet = browser.sheet.shownRows.contains { $0.pick == .defaultBrowser }
        #expect(isInSheet == (browser.defaultAskItem != nil))
        return isInSheet
    }

    @Test(arguments: DefaultBrowserKept.allCases, [1, 2])
    func aStuckPhoneHasTheRowInEveryProfile(kept: DefaultBrowserKept, profiles: Int) async throws {
        let phone = phone(kept)
        try await withBrowser(phone) { browser in
            let tabs = browser.session.tabs
            browser.show(tabs.newTab())
            #expect(browser.startShowsOffer(private: false, profile: tabs.activeProfile), "one profile: the card too")
            if profiles == 2 {
                let work = try #require(tabs.addProfile(named: "Work"))
                #expect(opensWithRow(browser), "Personal")
                browser.endAddressEditing()
                browser.showProfile(work, tick: false)
                browser.show(tabs.newTab())
                #expect(!browser.startShowsOffer(private: false, profile: work), "the sentence names the profile")
            }
            #expect(opensWithRow(browser))
            // Closed: over for its wait, in the next opening too.
            DefaultBrowserAsks.update(defaults: phone) { $0.end(at: .now) }
            #expect(!opensWithRow(browser))
        }
    }

    @Test func theFreshSearchOverAPageHasItAndATapOnTheAddressDoesNot() async throws {
        try await withBrowser(phone(.closed)) { browser in
            browser.show(browser.session.tabs.newTab(url: URL(string: "https://example.invalid/a")!))
            #expect(!opensWithRow(browser), "a page the person is on")
            browser.endAddressEditing()
            browser.appDidReturn(awayFrom: .now.addingTimeInterval(-5 * 3600), now: .now)
            #expect(browser.launchUI.isFreshSearch && browser.isEditingAddress)
            #expect(browser.sheet.shownRows.contains { $0.pick == .defaultBrowser })
        }
    }

    /// The first field after the update is the launch's own, open before any tab is in.
    @Test(arguments: DefaultBrowserKept.allCases) func theLaunchFieldHasItBeforeTheTabsAreIn(kept: DefaultBrowserKept) async throws {
        func hasRow(_ browser: BrowserViewController) -> Bool {
            browser.currentTab == nil && browser.isEditingAddress && browser.sheet.shownRows.contains { $0.pick == .defaultBrowser }
        }
        try await withBrowser(phone(kept), launch: { browser in
            #expect(hasRow(browser), "a window with no splash")
        })
        try await withBrowser(phone(kept), splash: true, launch: { browser in
            #expect(!browser.defaultAsk.isRead, "the first frame does not pay for it")
            browser.releaseLaunchKeyboard()
            #expect(hasRow(browser), "the splash went before the tabs came")
        })
    }

    @Test func neverInAPrivateTab() async throws {
        try await withBrowser(phone(.believed)) { browser in
            browser.show(browser.session.tabs.newTab(isPrivate: true))
            #expect(!opensWithRow(browser))
        }
    }

    @Test func aLinkFromAnotherAppTakesTheRowAway() async throws {
        let phone = phone(.believed)
        try await withBrowser(phone) { browser in
            browser.show(browser.session.tabs.newTab())
            #expect(opensWithRow(browser))
            DefaultBrowserStatus.recordLinkFromAnotherApp(
                [URL(string: "https://example.com")!], arguments: [], defaults: phone, entitled: true, onMac: false)
            #expect(browser.defaultAskItem == nil, "at once, in the open field")
            #expect(!opensWithRow(browser))
        }
    }
}
#endif
