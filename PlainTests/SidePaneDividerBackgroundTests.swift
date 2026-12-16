import BrowserCore
import DesignSystem
@testable import FeatureUI
import Foundation
@testable import Plain
@testable import ShellUI
@testable import Storage
import UIKit
import WebEngine
import XCTest

/// A divider settle under way when the window's scene leaves the screen ends where it was going
/// at once, as the pane's own slide does (`settleSidePane`): nothing is left half way to land in
/// one frame on return. Hosted in the app because the settle's `SpringDriver` needs a window
/// scene to get frames.
@MainActor
final class SidePaneDividerBackgroundTests: XCTestCase {
    func testASettleUnderWayEndsWhenTheSceneLeaves() async throws {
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
            browser.sidePaneUI.divider?.cancel(relayout: false)
            browser.setSidePane(open: false, flicked: false, animated: false, cause: .user)
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        XCTAssertEqual(browser.duo.layout?.sidePaneAvailable, true)
        // The divider acts only with the search sheet closed (`sidePaneDividerMayAct`).
        browser.endEditing()
        _ = browser.makeSidePaneIfNeeded()
        browser.setSidePane(open: true, flicked: false, animated: false, cause: .user)
        browser.view.layoutIfNeeded()
        await waitFrames(3)
        let divider = try XCTUnwrap(browser.sidePaneUI.divider)
        guard !Motion.prefersCrossfade else { throw XCTSkip("Reduce Motion: the settle crossfades at once") }

        let restBefore = browser.sidePaneUI.restWidth
        let takesOverBefore = browser.sidePaneUI.takesOver
        let moved = divider.step(wider: true, cause: .user) || divider.step(wider: false, cause: .user)
        XCTAssertTrue(moved, "the divider has a rest to step to (may act: \(browser.sidePaneDividerMayAct))")
        // At once, in the same turn: no frame can end the spring first.
        XCTAssertTrue(divider.isSettlingForTest, "the settle runs")

        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)

        XCTAssertFalse(divider.isSettlingForTest, "the settle ended when the scene left")
        XCTAssertFalse(divider.isActive)
        // Ended where it was going (not stopped where it was): the new rest is committed.
        XCTAssertTrue(
            browser.sidePaneUI.restWidth != restBefore || browser.sidePaneUI.takesOver != takesOverBefore,
            "the step's rest is committed"
        )
    }

    private func waitFrames(_ count: Int) async {
        final class Counter: NSObject {
            var ticks = 0
            @objc func tick(_ link: CADisplayLink) { ticks += 1 }
        }
        let counter = Counter()
        let link = CADisplayLink(target: counter, selector: #selector(Counter.tick(_:)))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        let deadline = CACurrentMediaTime() + 2.0
        while counter.ticks < count, CACurrentMediaTime() < deadline {
            await Task.yield()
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
