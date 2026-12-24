import BrowserCore
import FeatureUI
@testable import Plain
@testable import ShellUI
@testable import Storage
import UIKit
import WebEngine
import XCTest

/// Full Keyboard Access (or a keyboard's Tab) moving focus into the side pane with the search
/// sheet up closes the sheet, as a touch there does; focus elsewhere leaves it open. Hosted: the
/// side pane needs a wide window in a scene.
@MainActor
final class SidePaneFocusTests: XCTestCase {
    func testFocusIntoThePaneClosesTheSearchSheet() async throws {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        browser.loadViewIfNeeded()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = BrowserWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 669)
        window.windowLevel = .normal + 1
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.setSidePane(open: false, flicked: false, animated: false, cause: .user)
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        XCTAssertEqual(browser.duo.layout?.sidePaneAvailable, true)
        let pane = try XCTUnwrap(browser.makeSidePaneIfNeeded().view)
        browser.setSidePane(open: true, flicked: false, animated: false, cause: .user)
        browser.view.layoutIfNeeded()
        if !browser.isEditingAddress { browser.beginAddressEditing() }
        XCTAssertTrue(browser.isEditingAddress, "the search sheet is up")

        // Focus elsewhere (the page area): the sheet stays.
        browser.sidePaneTookFocus(browser.webContainer)
        XCTAssertTrue(browser.isEditingAddress)

        // Focus on a control inside the pane: the sheet closes.
        let control = UIButton(type: .system)
        pane.addSubview(control)
        defer { control.removeFromSuperview() }
        browser.sidePaneTookFocus(control)
        XCTAssertFalse(browser.isEditingAddress, "focus in the pane closed the search sheet")

        // VoiceOver's own activation of a pane control (no touch, no focus move): the control's
        // announcement closes the sheet through the browser's observer.
        browser.beginAddressEditing()
        XCTAssertTrue(browser.isEditingAddress, "the search sheet is up again")
        NotificationCenter.default.post(name: .plainActivatesWithoutTouch, object: control)
        XCTAssertFalse(browser.isEditingAddress, "an activation in the pane closed the search sheet")

        // One outside the pane leaves it open.
        browser.beginAddressEditing()
        let outside = UIButton(type: .system)
        browser.view.addSubview(outside)
        defer { outside.removeFromSuperview() }
        NotificationCenter.default.post(name: .plainActivatesWithoutTouch, object: outside)
        XCTAssertTrue(browser.isEditingAddress)
    }
}
