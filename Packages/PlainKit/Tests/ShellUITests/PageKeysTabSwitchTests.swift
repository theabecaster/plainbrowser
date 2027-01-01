#if os(iOS)
import Testing
import UIKit
@testable import WebEngine

/// A tab switch puts off passing a page's keys to the next turn, and the pool keeps the page that
/// left hidden in the window until then. Who holds the keys can't be read in a package test
/// (`KeyFocusProbe` routes through the app's key scene, which the test host lacks): GestureTests'
/// keys right after a bar swipe prove the hand-off.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct PageKeysTabSwitchTests {
    @Test func thePoolHidesAKeyHolderUntilReleased() throws {
        let pool = WebViewPool(dataStore: .nonPersistent(), sessionCookies: { _ in nil })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        window.isHidden = false
        defer { window.isHidden = true }
        let tab = pool.makeTab()
        pool.attach(tab, to: container)
        let webView = try #require(pool.webView(for: tab))
        pool.detach(tab, keepingKeys: true)
        #expect(webView.superview === container && webView.isHidden)
        #expect(pool.isHiddenKeyHolder(webView))
        pool.releaseKeyHolders()
        #expect(!pool.isHiddenKeyHolder(webView))
        #expect(webView.superview == nil && !webView.isHidden)

        pool.attach(tab, to: container)
        pool.detach(tab, keepingKeys: true)
        pool.attach(tab, to: container)
        #expect(webView.superview === container && !webView.isHidden && container.subviews.last === webView)
        pool.releaseKeyHolders()
        #expect(webView.superview === container, "an attached page stays")
        pool.close(tab)
    }
}
#endif
