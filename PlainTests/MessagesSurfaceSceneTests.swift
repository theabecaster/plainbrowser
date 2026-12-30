import BrowserCore
@testable import FeatureUI
import Foundation
@testable import Plain
@testable import ShellUI
@testable import Storage
import UIKit
import WebEngine
import XCTest

/// On an iPad with two windows one window goes to the background while the app stays active, and
/// its surface must not come back half way. Hosted in the app because the browser needs a window
/// scene.
@MainActor
final class MessagesSurfaceSceneTests: XCTestCase {
    func testTheSurfaceSettlesWithItsOwnSceneOnly() throws {
        guard TestIsolation.isActive else { throw XCTSkip("the host app is not isolated") }
        let browser = try Self.makeBrowser()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = BrowserWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.windowLevel = .normal + 1
        window.rootViewController = browser
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.view.layoutIfNeeded()
        let start = browser.messagesUI.settlesForTest

        // Its own scene leaves: the surface settles.
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        XCTAssertEqual(browser.messagesUI.settlesForTest, start + 1, "the window's own scene left: the surface settles")

        // (Another window's scene cannot be made in the test host, which has one scene; the
        // observer takes only its own window's.)

        // The app's background is not the window's.
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: UIApplication.shared)
        XCTAssertEqual(browser.messagesUI.settlesForTest, start + 1, "the app's background alone settles nothing")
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
