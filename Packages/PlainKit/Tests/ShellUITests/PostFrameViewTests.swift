#if os(iOS) && DEBUG
import BrowserCore
import Foundation
import Storage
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

    // MARK: The stand-in

    private func standIn(_ address: String) throws -> PostFrameView {
        let link = try #require(SocialLink(URL(string: address)!))
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { $0.fill(CGRect(x: 0, y: 0, width: 100, height: 100)) }
        return PostFrameView.standIn(for: FramedPost(link: link), picture: picture, size: CGSize(width: 390, height: 740), top: 0, bottom: 34)
    }

    /// Turned or folded while the post loads, the card's picture and the spinner take the new size.
    @Test(arguments: ["https://www.instagram.com/p/ABC123/", "https://www.tiktok.com/@nba/video/7255379108241198378"])
    func theStandInFollowsTheScreen(_ address: String) throws {
        let view = try standIn(address)
        let picture = try #require(view.firstSubview(UIImageView.self) { $0.contentMode == .scaleAspectFill })
        let spinner = try #require(view.firstSubview(UIActivityIndicatorView.self) { _ in true })
        let stage = try #require(picture.superview)
        #expect(spinner.isAnimating)
        #expect(try #require(stage.subviews.firstIndex(of: picture)) < #require(stage.subviews.firstIndex(of: spinner)), "the spinner is over the picture")
        for (size, bottom) in [(CGSize(width: 390, height: 740), CGFloat(34)), (CGSize(width: 844, height: 300), 21), (CGSize(width: 660, height: 860), 0)] {
            view.frame.size = size
            view.setObscured(UIEdgeInsets(top: 0, left: 0, bottom: bottom, right: 0))
            view.layoutIfNeeded()
            let clear = stage.bounds.height - bottom
            #expect(picture.frame.width == size.width)
            #expect(picture.frame.height == min(size.width, clear))
            #expect(picture.frame.minY == (address.contains("tiktok") ? max(0, (clear - size.width) / 2) : 0))
            #expect(spinner.center == CGPoint(x: size.width / 2, y: clear / 2), "the middle of what the bars leave clear")
        }
    }

    /// The viewer tells its cover what the screen covers now, not what it covered at the tap.
    @Test func theViewersCoverKeepsTheScreensOwnBottom() throws {
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.size))
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        let viewer = PostViewerView(frame: host.view.bounds)
        host.view.addSubview(viewer)
        viewer.layoutIfNeeded()
        let cover = try standIn("https://www.instagram.com/p/ABC123/")
        viewer.setCover(cover)
        let spinner = try #require(cover.firstSubview(UIActivityIndicatorView.self) { _ in true })
        for bottom in [CGFloat(60), 20] {
            host.additionalSafeAreaInsets.bottom = bottom
            window.layoutIfNeeded()
            viewer.setNeedsLayout()
            viewer.layoutIfNeeded()
            cover.layoutIfNeeded()
            let stage = try #require(spinner.superview)
            #expect(viewer.safeAreaInsets.bottom >= bottom)
            #expect(abs(spinner.center.y - (stage.bounds.height - viewer.safeAreaInsets.bottom) / 2) < 0.01)
        }
    }

    /// Over a chat the viewer keeps to the page's own sides, whichever side the vertical bar's column
    /// takes, fills the window's height, and takes the touches in the column.
    @Test func theViewerEndsWhereThePageDoes() async throws {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        browser.sidePaneUI.didRestore = true
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.size))
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.sheetUI.driver.stop()
            window.isHidden = true
            window.rootViewController = nil
        }
        _ = await session.tabs.restoreSession()
        for sides in [UIEdgeInsets.zero, UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 84), UIEdgeInsets(top: 0, left: 84, bottom: 0, right: 0)] {
            browser.additionalSafeAreaInsets = sides
            browser.view.setNeedsLayout()
            window.layoutIfNeeded()
            let frame = browser.postViewerFrame(.overMessages)
            let whole = browser.view.bounds
            #expect(frame == CGRect(x: sides.left, y: 0, width: whole.width - sides.left - sides.right, height: whole.height))
            let viewer = PostViewerView(frame: frame)
            browser.view.addSubview(viewer)
            let edges = [CGPoint(x: 2, y: 300), CGPoint(x: whole.width - 2, y: 300)]
            #expect(edges.allSatisfy { viewer.point(inside: viewer.convert($0, from: browser.view), with: nil) })
            viewer.accessibilityViewIsModal = false
            #expect(edges.filter { viewer.point(inside: viewer.convert($0, from: browser.view), with: nil) }.count == (sides == .zero ? 2 : 1))
            viewer.removeFromSuperview()
        }
    }

    // MARK: The Page Appearance question

    /// The question is the website's: it is dropped for a post in the tab, waits under the post
    /// viewer, and has its whole moment once the page is in front.
    @Test func thePageAppearanceQuestionWaitsForTheWebsite() async throws {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        browser.sidePaneUI.didRestore = true
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.size))
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.hideDarkPagesSuggestion()
            browser.sheetUI.driver.stop()
            window.isHidden = true
            window.rootViewController = nil
        }
        _ = await session.tabs.restoreSession()
        let ui = browser.darkPagesUI
        let answer = ui.suggestions.state
        ui.suggestions.state = .neverAsked
        defer { ui.suggestions.state = answer }
        let page = URL(string: "https://example.invalid/")!
        let tab = session.tabs.newTab(url: page, isPrivate: false)
        browser.show(tab)
        tab.set(\.url, page)
        tab.set(\.darkPagesDocument, "page")
        tab.set(\.darkPages, .available)
        let website = TabSnapshot(tab)
        browser.darkPagesPageChanged(from: nil, to: website)
        #expect(ui.pending != nil, "a page that could be converted gets its moment")

        tab.set(\.showsPostFrame, true)
        tab.set(\.url, URL(string: "https://www.instagram.com/p/ABC123/")!)
        let post = TabSnapshot(tab)
        browser.darkPagesPageChanged(from: website, to: post)
        #expect(ui.pending == nil && ui.momentTab == nil, "nothing is asked over a post")

        tab.set(\.showsPostFrame, false)
        tab.set(\.url, page)
        browser.darkPagesPageChanged(from: post, to: TabSnapshot(tab))
        #expect(ui.pending != nil, "the page is back, with its whole moment")

        // The post viewer over the page area: the moment is held, then starts again.
        let key = PostViewerKey(message: UUID(), url: post.url!)
        _ = browser.messagesUI.viewer.rules.open(key, now: Date())
        #expect(ui.pending == nil && ui.momentTab === tab)
        browser.messagesUI.viewer.rules.dropShown()
        #expect(ui.pending != nil, "the page is in front again")
    }
}

private extension UIView {
    /// The first view of `type` under this one that `matches`.
    func firstSubview<V: UIView>(_ type: V.Type, _ matches: (V) -> Bool) -> V? {
        for view in subviews {
            if let found = view as? V, matches(found) { return found }
            if let found = view.firstSubview(type, matches) { return found }
        }
        return nil
    }
}
#endif
