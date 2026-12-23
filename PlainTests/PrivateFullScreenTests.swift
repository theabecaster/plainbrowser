import BrowserCore
import FeatureUI
@testable import Plain
@testable import ShellUI
@testable import Storage
import UIKit
import WebEngine
import XCTest

/// A full screen right over the page takes the browser's view out of its window for a while (one over
/// a sheet does not). The private cover comes up all the same, stays, and gives the window back.
/// Hosted: UIKit finishes a presentation only in a running app's scene.
@MainActor
final class PrivateFullScreenTests: XCTestCase {
    func testAFullScreenOverThePageIsCovered() async throws {
        try await check(overASheet: false)
    }

    func testAFullScreenOverASheetIsCovered() async throws {
        try await check(overASheet: true)
    }

    private func check(overASheet: Bool) async throws {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = BrowserWindow(windowScene: scene)
        window.windowLevel = .normal + 1
        window.rootViewController = browser
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        _ = await session.tabs.restoreSession()
        browser.tabsUI.isLaunchDone = true
        browser.show(session.tabs.newTab(url: try XCTUnwrap(URL(string: "https://example.invalid/")), isPrivate: true))
        XCTAssertTrue(browser.showsPrivateContent)
        // Not locked, whatever the device has: the cover is what is checked.
        stores.privateLock.hasPrivatePages = { false }

        var presenter: UIViewController = browser
        if overASheet {
            let sheet = UIViewController()
            await present(sheet, from: browser)
            presenter = sheet
        }
        let full = UIViewController()
        full.modalPresentationStyle = .fullScreen
        await present(full, from: presenter)
        XCTAssertTrue(full.view.window === window, "the full screen is up")
        // Over a sheet UIKit leaves the browser's view where it is.
        XCTAssertEqual(browser.view.window == nil, !overASheet, "the browser's view and its window")

        browser.privateSceneWillResignActive()
        XCTAssertEqual(browser.privateLockUI.shield?.look, .cover)
        XCTAssertEqual(window.alpha, 0)
        XCTAssertTrue(window.accessibilityElementsHidden)
        // Asked again while the full screen is still up.
        browser.updatePrivateShield(animated: false)
        XCTAssertEqual(window.alpha, 0)

        browser.privateSceneDidBecomeActive()
        XCTAssertNil(browser.privateLockUI.shield)
        XCTAssertEqual(window.alpha, 1)
        XCTAssertFalse(window.accessibilityElementsHidden)
        XCTAssertTrue(presenter.presentedViewController === full, "the full screen stays")
        browser.dismiss(animated: false)
    }

    private func present(_ controller: UIViewController, from presenter: UIViewController) async {
        let up = expectation(description: "presented")
        presenter.present(controller, animated: false) { up.fulfill() }
        await fulfillment(of: [up], timeout: 10)
    }
}
