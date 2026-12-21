import BrowserCore
@testable import Plain
@testable import ShellUI
@testable import Storage
import UIKit
import WebEngine
import XCTest

/// A swipe from a page to a tab of a split ends with every pane at rest: the pane the swipe moved
/// is the one put back, even when the split's focus lands on the other pane. Hosted in the app:
/// a split needs a wide window in a scene.
@MainActor
final class TabSwipeSplitTests: XCTestCase {
    func testASwitchIntoASplitsSecondPaneLeavesNoPaneOffset() async throws {
        let browser = try Self.makeBrowser()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = BrowserWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 669)
        window.windowLevel = .normal + 1
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.tabsUI.swipe.cancel()
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        XCTAssertTrue(browser.canSplit, "a split can show at 951 pt, regular")

        // B | C split, then A on its own, right after C in the order: a swipe back from A lands
        // on C, the split's second pane, so the focus moves from pane 0 to pane 1 mid-switch.
        let b = browser.session.tabs.newTab()
        let c = browser.session.tabs.newTab()
        let a = browser.session.tabs.newTab()
        browser.show(b)
        browser.openInOtherPane(c, cause: .user)
        XCTAssertTrue(browser.isSplit)
        browser.show(a)
        browser.view.layoutIfNeeded()
        XCTAssertTrue(browser.currentTab === a)
        XCTAssertEqual(browser.session.tabs.focusedPane, 0, "A on its own takes the first pane")
        XCTAssertEqual(browser.session.tabs.neighbours(of: a.id).previous, c.id, "C is just before A")

        browser.tabsUI.swipe.switchTab(side: -1)
        let deadline = Date().addingTimeInterval(3)
        while browser.tabsUI.swipe.isSwitchingTabs, Date() < deadline {
            await Task.yield()
        }
        XCTAssertFalse(browser.tabsUI.swipe.isSwitchingTabs, "the switch ended")
        XCTAssertTrue(browser.currentTab === c, "the switch landed on C")
        XCTAssertTrue(browser.isSplit, "C shows in its split")
        XCTAssertEqual(browser.session.tabs.focusedPane, 1, "the focus moved to the second pane")
        for (index, slot) in browser.panes.slots.enumerated() {
            XCTAssertEqual(slot.container.transform, .identity, "pane \(index) is at rest")
        }
    }

    private static func makeBrowser() throws -> BrowserViewController {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        let browser = BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
        browser.loadViewIfNeeded()
        return browser
    }
}
