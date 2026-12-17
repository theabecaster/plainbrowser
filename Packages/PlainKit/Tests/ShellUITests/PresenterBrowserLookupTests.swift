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
        backWindow.rootViewController = back
        frontWindow.rootViewController = front
        frontWindow.isHidden = false
        backWindow.isHidden = false
        defer { frontWindow.isHidden = true; backWindow.isHidden = true }
        let presenter = UIViewController()
        back.addChild(presenter)
        back.view.addSubview(presenter.view)
        presenter.didMove(toParent: back)
        // The front window's browser is listed first; the presenter's window still decides.
        #expect(PresenterBrowserLookup.browser(for: presenter, among: [front, back]) === back)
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
