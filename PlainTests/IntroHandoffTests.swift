import BrowserCore
@testable import FeatureUI
@testable import Plain
import PlainShared
import UIKit
import XCTest

/// Bug audit W15: a widget link or an App Intent that arrives during the intro's 220 ms dissolve
/// takes over from the intro, and the intro's finish, already on its way, built the browser a
/// second time. Hosted in the app because the scene delegate needs a window scene.
@MainActor
final class IntroHandoffTests: XCTestCase {
    func testACommandDuringTheIntrosFinishBuildsTheBrowserOnce() throws {
        guard TestIsolation.isActive else { throw XCTSkip("the host app is not isolated") }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let delegate = SceneDelegate()
        defer {
            delegate.introWindow?.isHidden = true
            delegate.window?.isHidden = true
            delegate.window?.rootViewController = nil
        }
        delegate.showIntro(in: scene)
        let intro = try XCTUnwrap(delegate.introWindow?.rootViewController as? IntroViewController)
        let finish = try XCTUnwrap(intro.onFinish, "the intro's finish, as its dissolve task will call it")

        // The intro finished; its dissolve is running when a widget link arrives.
        delegate.receive([.focusSearch], in: scene)
        XCTAssertNil(delegate.introWindow, "the intro gives way to the link")
        XCTAssertTrue(delegate.browserShown)
        let browser = try XCTUnwrap(delegate.browser)
        let window = delegate.window

        XCTAssertNil(intro.onFinish, "the takeover clears the intro's finish")
        // A finish already on its way still runs (the guard in showBrowser holds then too).
        finish()
        XCTAssertTrue(delegate.browser === browser, "the browser is built once")
        XCTAssertTrue(delegate.window === window, "in one window")
    }
}
