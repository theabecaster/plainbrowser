#if os(iOS) && DEBUG
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import WebEngine
@testable import ShellUI
import WebKit

/// Post View's stage against the bar (owner, 2026-12-27: a post was cut above the address bar,
/// with a flat block behind it): it runs to the bottom edge, a post's scroll range ends above the
/// bar, and a player stands clear of it. The embeds' addresses go to a closed local port.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5)))
struct PostFrameViewTests {
    private static let size = CGSize(width: 390, height: 844)
    private static let bar: CGFloat = 96

    /// `address`'s post in a tab on screen, under a bar `bar` points tall.
    private func withPost(_ address: String, bar: CGFloat = bar, _ check: (PostFrameView, WKWebView, Tab, WebViewPool) throws -> Void) throws {
        let link = try #require(SocialLink(URL(string: address)!))
        let origin = PostViewTestSite.origin
        PostViewTestSite.origin = "http://127.0.0.1:9"
        defer { PostViewTestSite.origin = origin }
        let pool = WebViewPool(dataStore: .nonPersistent(), sessionCookies: { _ in nil })
        pool.makePostFrameSurface = { PostFrameView($0) }
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.size))
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        window.isHidden = false
        defer { window.isHidden = true }
        let tab = pool.makeTab()
        defer { pool.close(tab) }
        pool.framePost(FramedPost(link: link), in: tab)
        pool.attach(tab, to: container)
        setBar(bar, tab, pool)
        let view = try #require(tab.postFrame?.surface as? PostFrameView)
        view.layoutIfNeeded()
        try check(view, try #require(tab.postFrame?.webView), tab, pool)
    }

    private func setBar(_ bottom: CGFloat, _ tab: Tab, _ pool: WebViewPool) {
        let insets = UIEdgeInsets(top: 47, left: 0, bottom: bottom, right: 0)
        pool.setInsets(for: tab, obscured: insets, minimumViewport: insets, maximumViewport: insets)
    }

    @Test(arguments: [
        "https://www.instagram.com/p/ABC123/", "https://x.com/NASA/status/20",
        "https://www.reddit.com/r/space/comments/1bq1s8a/x/", "https://www.threads.com/@mosseri/post/C0j585AvsJq",
    ])
    func aPostRunsBehindTheBarAndEndsAboveIt(_ address: String) throws {
        try withPost(address) { view, webView, tab, pool in
            let frame = webView.convert(webView.bounds, to: view)
            #expect(frame.maxY == view.bounds.maxY, "the post reaches the bottom edge")
            #expect(webView.obscuredContentInsets.bottom == Self.bar)
            #expect(webView.scrollView.adjustedContentInset.bottom == Self.bar, "its scroll range ends above the bar")
            #expect(view.embedSize == webView.bounds.size, "the embed loads at the size it shows at")

            // The bar's room follows it, and the post keeps the bottom edge.
            setBar(60, tab, pool)
            view.layoutIfNeeded()
            #expect(webView.scrollView.adjustedContentInset.bottom == max(60, view.safeAreaInsets.bottom))
            #expect(webView.convert(webView.bounds, to: view).maxY == view.bounds.maxY)
        }
    }

    @Test(arguments: [
        "https://www.tiktok.com/@nba/video/7255379108241198378", "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        "https://www.facebook.com/watch/?v=10153231379946729",
    ])
    func aPlayerStandsClearOfTheBar(_ address: String) throws {
        try withPost(address) { view, webView, _, _ in
            let stage = try #require(webView.superview)
            #expect(stage.convert(stage.bounds, to: view).maxY == view.bounds.maxY, "its ground reaches the bottom edge")
            #expect(webView.convert(webView.bounds, to: view).maxY == view.bounds.maxY - Self.bar)
            #expect(webView.scrollView.adjustedContentInset.bottom == 0)
            // Facebook's landscape video keeps its own size on Plain's ground; the others stand on black.
            #expect(stage.backgroundColor == (address.contains("facebook") ? .clear : .black))
            #expect(view.embedSize == webView.bounds.size)
        }
    }

    /// No bar tells of itself (the post viewer): the home indicator is kept clear.
    @Test func withNoBarThePostEndsAboveTheHomeIndicator() throws {
        try withPost("https://www.instagram.com/p/ABC123/", bar: 0) { view, webView, _, _ in
            #expect(webView.scrollView.adjustedContentInset.bottom == view.safeAreaInsets.bottom)
        }
    }

    /// Instagram's embed is white in both looks, so its white goes on below the post; the others
    /// take Plain's look and keep Plain's ground.
    @Test func whatShowsBelowAPost() throws {
        try withPost("https://www.instagram.com/p/ABC123/") { _, webView, _, _ in #expect(webView.backgroundColor == .white) }
        try withPost("https://x.com/NASA/status/20") { _, webView, _, _ in #expect(webView.backgroundColor == .clear) }
    }
}
#endif
