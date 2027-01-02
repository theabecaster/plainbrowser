#if canImport(UIKit)
import BrowserCore
@testable import DesignSystem
import Foundation
@testable import ShellUI
@testable import TabGalleryUI
import Testing
import UIKit
@testable import WebEngine

/// Leave Private shows the regular tab seen last when it is empty, else a new empty one
/// (docs/state-rules.md, "Leave Private").
@MainActor @Suite(.serialized, .ownMotion, .timeLimit(.minutes(2)))
struct LeavePrivateTests {
    enum Door: CaseIterable {
        case menu, startScreen, switcher, lockedScreen

        @MainActor func leave(_ browser: BrowserViewController) async throws {
            switch self {
            case .menu: browser.leavePrivateAction().performWithSender(nil, target: nil)
            case .startScreen: browser.startShortcutItem(.regularTab).action()
            case .switcher:
                browser.presentGallery(source: "test")
                try await ModeFillTests.wait { browser.isShowingGallery && browser.tabsUI.galleryTransition == nil }
                browser.leavePrivate()
            case .lockedScreen: browser.leavePrivateFromLock()
            }
        }
    }

    @Test(arguments: Door.allCases) func roundsFromAnEmptyTabLeaveThatOne(door: Door) async throws {
        try await ModeFillTests.withHost { browser, regular, hidden in
            let tabs = browser.session.tabs
            browser.show(regular)
            browser.openNewTab(private: false)
            let empty = try #require(browser.currentTab)
            try #require(empty !== regular && tabs.isEmpty(empty.id) && !tabs.isFallback(empty.id))
            for round in 1...3 {
                browser.openNewTab(private: true)
                try #require(browser.showsPrivateMode)
                try await door.leave(browser)
                #expect(browser.currentTab === empty && browser.isEditingAddress, "round \(round)")
                #expect(tabs.entries(private: false).map(\.id) == [regular.id, empty.id], "round \(round)")
                #expect(tabs.entries(private: true).map(\.id) == [hidden.id], "round \(round): the empty private tab is gone")
                #expect(tabs.store.recentlyClosed.isEmpty, "with no trace")
                await ModeFillTests.rest(browser)
            }
        }
    }

    @Test(arguments: Door.allCases) func fromAPageANewEmptyTabOpens(door: Door) async throws {
        try await ModeFillTests.withHost { browser, regular, hidden in
            let tabs = browser.session.tabs
            browser.show(regular)
            browser.openNewTab(private: true)
            try await door.leave(browser)
            let shown = try #require(browser.currentTab)
            #expect(shown !== regular && !shown.isPrivate && tabs.isEmpty(shown.id) && browser.isEditingAddress)
            #expect(tabs.entries(private: false).map(\.id) == [regular.id, shown.id], "the page stays")
            #expect(tabs.entries(private: true).map(\.id) == [hidden.id])
            await ModeFillTests.rest(browser)
        }
    }

    @Test func anEmptyTabOfAnotherProfileStaysWhereItIs() async throws {
        try await ModeFillTests.withHost { browser, regular, hidden in
            let tabs = browser.session.tabs
            let work = try #require(tabs.addProfile(named: "Work"))
            browser.show(regular)
            browser.openNewTab(private: false)
            let empty = try #require(browser.currentTab)
            browser.show(hidden)
            // Newer than this profile's own.
            let other = tabs.newTab(inBackground: true, profile: work)
            browser.leavePrivate()
            #expect(browser.currentTab === empty && empty !== other)
            #expect(tabs.activeProfile == Profile.defaultID && empty.profileID == Profile.defaultID)
            await ModeFillTests.rest(browser)
        }
    }

    /// The half that had the focus is the tab seen last: the page opens a new tab, the empty half
    /// comes back beside its page.
    @Test(arguments: [0, 1]) func aSplitIsSeenByItsFocusedHalf(focused: Int) async throws {
        try await ModeFillTests.withHost { browser, regular, hidden in
            let tabs = browser.session.tabs
            browser.show(regular)
            browser.openNewTab(private: false)
            let empty = try #require(browser.currentTab)
            try #require(tabs.pair(regular.id, empty.id, focused: focused, show: true))
            browser.show(focused == 0 ? regular : empty)
            await ModeFillTests.settle(browser)
            let before = tabs.entries(private: false).count
            browser.show(hidden)
            browser.leavePrivate()
            let shown = try #require(browser.currentTab)
            #expect(tabs.isEmpty(shown.id) && !shown.isPrivate)
            #expect((shown === empty) == (focused == 1))
            #expect(tabs.entries(private: false).count == before + (focused == 0 ? 1 : 0))
            #expect(tabs.split(of: empty.id) != nil, "the split stays")
            await ModeFillTests.rest(browser)
        }
    }
}
#endif
