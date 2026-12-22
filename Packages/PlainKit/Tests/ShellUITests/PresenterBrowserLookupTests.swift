#if canImport(UIKit)
@testable import ShellUI
import Testing
import UIKit

/// The Passport's ticket lookup (`AppMessages.browser(for:)`): the browser whose window hosts the
/// presenter wins over any other, then the presenter's own chain. Plain view controllers stand in
/// for browsers.
@MainActor @Suite struct PresenterBrowserLookupTests {
    final class Browser: UIViewController {}

    @Test func noPresenterNoBrowser() {
        #expect(PresenterBrowserLookup.browser(for: nil, among: [Browser()]) == nil)
    }

    @Test func theBrowserInThePresentersWindowWins() {
        let front = Browser(), back = Browser()
        let frontWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let backWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        // The presenter is not under the browser: only the shared window ties them.
        let container = UIViewController()
        backWindow.rootViewController = container
        for child in [back, UIViewController()] {
            container.addChild(child)
            container.view.addSubview(child.view)
            child.didMove(toParent: container)
        }
        let presenter = container.children[1]
        frontWindow.rootViewController = front
        frontWindow.isHidden = false
        backWindow.isHidden = false
        defer { frontWindow.isHidden = true; backWindow.isHidden = true }
        // The front window's browser is listed first; the presenter's window still decides.
        #expect(PresenterBrowserLookup.browser(for: presenter, among: [front, back]) === back)
        // Without a browser in its window: one in the same window scene, if the windows have one
        // (the test host gives them its scene), else nothing (no browser up the chain).
        let sameScene = backWindow.windowScene != nil && backWindow.windowScene === frontWindow.windowScene
        #expect(PresenterBrowserLookup.browser(for: presenter, among: [front]) === (sameScene ? front : nil))
    }

    @Test func offScreenThePresentersChainDecides() {
        let browser = Browser(), other = Browser()
        let child = UIViewController()
        browser.addChild(child)
        child.didMove(toParent: browser)
        #expect(PresenterBrowserLookup.browser(for: child, among: [other, browser]) === browser)
    }

    @Test func aNavigationControllerHoldingABrowserCounts() {
        let browser = Browser()
        let nav = UINavigationController(rootViewController: browser)
        let sheet = UIViewController()
        nav.addChild(sheet)
        sheet.didMove(toParent: nav)
        #expect(PresenterBrowserLookup.browser(for: sheet, among: [Browser()]) === browser)
    }

    @Test func noBrowserAnywhereIsNil() {
        #expect(PresenterBrowserLookup.browser(for: UIViewController(), among: [Browser]()) == nil)
    }
}
#endif
