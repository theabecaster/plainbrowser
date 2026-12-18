#if os(iOS)
@testable import ShellUI
import Storage
import Testing
import UIKit
@testable import WebEngine

/// perf pass 2026-12-18: with a hardware keyboard the page holds the keys, and passing them on
/// costs WebKit and UIKit about 45 ms of the main thread, so a tab switch puts it off to the next
/// turn. Until then the page that left keeps them, hidden; a key typed meanwhile runs the hand-off
/// first (`KeyHandoff.settleBeforeKey`, from the app's `sendEvent`), so it lands on the page on
/// screen. New Tab's field takes them at once; a field that took them meanwhile keeps them.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct PageKeysTabSwitchTests {
    private struct Rig {
        let browser: BrowserViewController
        let window: UIWindow
        let first: Tab
        let second: Tab
    }

    private static func makeRig() async throws -> Rig {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        let browser = BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
        // In the host's scene: UIKit finds the first responder (`KeyFocusProbe`) through the
        // scene's key window, so a window outside every scene never reports one.
        let frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let window: BrowserWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = BrowserWindow(windowScene: scene)
            window.frame = frame
        } else {
            window = BrowserWindow(frame: frame)
        }
        window.rootViewController = browser
        window.makeKeyAndVisible()
        browser.view.layoutIfNeeded()
        _ = await browser.session.tabs.restoreSession()
        browser.endAddressEditing()
        let first = browser.session.tabs.newTab(url: URL(string: "https://example.invalid/a")!, inBackground: true)
        let second = browser.session.tabs.newTab(url: URL(string: "https://example.invalid/b")!, inBackground: true)
        browser.showPicked(first)
        await drainMainQueue()
        return Rig(browser: browser, window: window, first: first, second: second)
    }

    private static func tearDown(_ rig: Rig) {
        rig.browser.pill.textField.resignFirstResponder()
        rig.window.isHidden = true
        rig.window.rootViewController = nil
    }

    private static func drainMainQueue() async {
        for _ in 0..<3 {
            await Task.yield()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    /// The first page has the keys, as the claim gives them with a keyboard attached.
    private static func givePageTheKeys(_ rig: Rig) async throws {
        rig.browser.claimKeyFocusIfFree()
        await drainMainQueue()
        #expect(rig.browser.pageHoldsTheKeys(rig.first), "the page on screen holds the keys")
    }

    @Test func aKeyDuringTheSwitchLandsOnTheNewPage() async throws {
        let attached = BrowserViewController.hardwareKeyboardAttached
        BrowserViewController.hardwareKeyboardAttached = { true }
        defer { BrowserViewController.hardwareKeyboardAttached = attached }
        let rig = try await Self.makeRig()
        defer { Self.tearDown(rig) }
        try await Self.givePageTheKeys(rig)
        let old = try #require(rig.browser.session.pool.webView(for: rig.first))

        rig.browser.showPicked(rig.second)
        // Inside the switch the page that left keeps the keys, hidden, still in the window.
        #expect(old.window != nil && old.isHidden, "the old page waits hidden")
        #expect(rig.browser.pageHoldsTheKeys(rig.first), "not given up inside the switch")

        // A key comes before the hand-off's turn: the app runs the hand-off first.
        KeyHandoff.settleBeforeKey()
        #expect(rig.browser.pageHoldsTheKeys(rig.second), "the key goes to the page on screen")
        #expect(old.window == nil && !old.isHidden, "the page that left is out of the window")

        await Self.drainMainQueue()
        #expect(rig.browser.pageHoldsTheKeys(rig.second))
    }

    @Test func withoutAKeyTheNextTurnHandsTheKeysOn() async throws {
        let attached = BrowserViewController.hardwareKeyboardAttached
        BrowserViewController.hardwareKeyboardAttached = { true }
        defer { BrowserViewController.hardwareKeyboardAttached = attached }
        let rig = try await Self.makeRig()
        defer { Self.tearDown(rig) }
        try await Self.givePageTheKeys(rig)
        let old = try #require(rig.browser.session.pool.webView(for: rig.first))

        rig.browser.showPicked(rig.second)
        await Self.drainMainQueue()
        #expect(rig.browser.pageHoldsTheKeys(rig.second))
        #expect(old.window == nil && !old.isHidden)

        // And back, the same way.
        rig.browser.showPicked(rig.first)
        await Self.drainMainQueue()
        #expect(rig.browser.pageHoldsTheKeys(rig.first))
        #expect(old.window != nil && !old.isHidden)
    }

    @Test func newTabsFieldTakesTheKeysFromThePage() async throws {
        let attached = BrowserViewController.hardwareKeyboardAttached
        BrowserViewController.hardwareKeyboardAttached = { true }
        defer { BrowserViewController.hardwareKeyboardAttached = attached }
        let rig = try await Self.makeRig()
        defer { Self.tearDown(rig) }
        try await Self.givePageTheKeys(rig)
        let old = try #require(rig.browser.session.pool.webView(for: rig.first))

        rig.browser.openNewTab(private: false)
        #expect(rig.browser.pill.textField.isFirstResponder, "the browser's own field has the keys")
        #expect(old.window == nil && !old.isHidden)
        await Self.drainMainQueue()
        #expect(rig.browser.pill.textField.isFirstResponder, "and keeps them")
    }

    @Test func aFieldThatTookTheKeysMeanwhileKeepsThem() async throws {
        let attached = BrowserViewController.hardwareKeyboardAttached
        BrowserViewController.hardwareKeyboardAttached = { true }
        defer { BrowserViewController.hardwareKeyboardAttached = attached }
        let rig = try await Self.makeRig()
        defer { Self.tearDown(rig) }
        try await Self.givePageTheKeys(rig)
        let old = try #require(rig.browser.session.pool.webView(for: rig.first))

        rig.browser.showPicked(rig.second)
        rig.browser.beginAddressEditing()
        #expect(rig.browser.pill.textField.isFirstResponder)
        KeyHandoff.settleBeforeKey()
        #expect(rig.browser.pill.textField.isFirstResponder, "the hand-off never takes them from the field")
        #expect(old.window == nil && !old.isHidden)
        await Self.drainMainQueue()
        #expect(rig.browser.pill.textField.isFirstResponder)
    }

    @Test func aSwitchToAnEmptyTabLetsThePageGo() async throws {
        let attached = BrowserViewController.hardwareKeyboardAttached
        BrowserViewController.hardwareKeyboardAttached = { true }
        defer { BrowserViewController.hardwareKeyboardAttached = attached }
        let rig = try await Self.makeRig()
        defer { Self.tearDown(rig) }
        try await Self.givePageTheKeys(rig)
        let old = try #require(rig.browser.session.pool.webView(for: rig.first))
        let empty = rig.browser.session.tabs.newTab(inBackground: true)

        rig.browser.showPicked(empty)
        await Self.drainMainQueue()
        #expect(old.window == nil && !old.isHidden, "no page out of sight keeps the keys")
        #expect(!rig.browser.pageHoldsTheKeys(rig.first))
        #expect(rig.browser.isFirstResponder, "the claim gives them to the browser")
    }

    @Test func aSwitchAndBackInOneTurnShowsThePageAgain() async throws {
        let attached = BrowserViewController.hardwareKeyboardAttached
        BrowserViewController.hardwareKeyboardAttached = { true }
        defer { BrowserViewController.hardwareKeyboardAttached = attached }
        let rig = try await Self.makeRig()
        defer { Self.tearDown(rig) }
        try await Self.givePageTheKeys(rig)
        let old = try #require(rig.browser.session.pool.webView(for: rig.first))

        rig.browser.showPicked(rig.second)
        rig.browser.showPicked(rig.first)
        #expect(!old.isHidden && old.window != nil, "back on screen, shown")
        #expect(rig.browser.pageHoldsTheKeys(rig.first))
        await Self.drainMainQueue()
        #expect(!old.isHidden && old.window != nil)
        #expect(rig.browser.pageHoldsTheKeys(rig.first))
    }

    /// The pool alone: a key holder detached keeping its keys only hides; released, it leaves.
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
        pool.releaseKeyHolders()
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
