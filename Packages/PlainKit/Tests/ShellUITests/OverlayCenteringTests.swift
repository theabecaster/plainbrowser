#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
@testable import ShellUI
import Storage
import Testing
import UIKit

/// The toast and the Page Appearance card stand in the middle of the page under a top bar, whose
/// pill does not (owner, iPhone Duo's inner screen, 2026-12-22), and on a phone.
@MainActor
@Suite(.serialized)
struct OverlayCenteringTests {
    /// The Duo's inner screen on its side and upright, the smallest and the largest iPad.
    @Test(arguments: [
        CGSize(width: 951, height: 669), CGSize(width: 669, height: 951),
        CGSize(width: 744, height: 1133), CGSize(width: 1376, height: 1032),
    ])
    func centeredOnThePageUnderATopBar(_ size: CGSize) throws {
        for direction in [UISemanticContentAttribute.forceLeftToRight, .forceRightToLeft] {
            let (browser, window) = try Self.host(size, wide: true, direction: direction)
            defer { Self.tearDown(browser, in: window) }
            #expect(browser.duo.top.isPillOnTop)
            // Wider, with no status corner here, the pill's cap lets it stand near the middle.
            if size.width < 800 {
                #expect(abs(browser.pill.center.x - size.width / 2) > 20, "the pill is off the middle, or this proves nothing")
            }
            let (toast, card) = Self.showBoth(browser)
            #expect(abs(toast.midX - size.width / 2) <= 0.5, "toast \(toast) in \(size)")
            #expect(abs(card.midX - size.width / 2) <= 0.5, "card \(card) in \(size)")
        }
    }

    /// Upright the page beside the pane is narrower than the card's cap: the card keeps to the page.
    @Test(arguments: [CGSize(width: 951, height: 669), CGSize(width: 669, height: 951)], [UIContentSizeCategory.large, .accessibilityExtraLarge])
    func centeredOnThePageBesideTheSidePane(_ size: CGSize, _ text: UIContentSizeCategory) throws {
        let (browser, window) = try Self.host(size, wide: true)
        defer { Self.tearDown(browser, in: window) }
        #expect(browser.openSidePane(.history, cause: .user))
        browser.settleSidePane()
        browser.traitOverrides.preferredContentSizeCategory = text
        browser.updateTraitsIfNeeded()
        let (toast, card) = Self.showBoth(browser)
        let lane = browser.duo.chromeLane.layoutFrame
        #expect(lane.maxX < size.width, "the pane took its share")
        #expect(abs(toast.midX - lane.midX) <= 0.5)
        #expect(abs(card.midX - lane.midX) <= 0.5)
        #expect(card.minX >= lane.minX && card.maxX <= lane.maxX)
    }

    /// The owner's picture: the last tab closed on the Duo's inner screen, upright, beside the status
    /// items. The start screen's "Tab closed  Reopen" is under the mark, not under the pill.
    @Test(arguments: [CGSize(width: 669, height: 951), CGSize(width: 951, height: 669)])
    func theLastTabClosed(_ size: CGSize) async throws {
        BrowserViewController.debugStatusCorner = CGRect(x: size.width - 124, y: 26, width: 124, height: 44)
        defer { BrowserViewController.debugStatusCorner = nil }
        let (browser, window) = try Self.host(size, wide: true)
        defer { Self.tearDown(browser, in: window) }
        _ = await browser.session.tabs.restoreSession()
        browser.tabsUI.isLaunchDone = true
        let tab = browser.session.tabs.newTab(url: try #require(URL(string: "https://example.invalid/")), isPrivate: false)
        browser.show(tab)
        browser.view.layoutIfNeeded()
        browser.closeTab(tab, offer: .toast)
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        let toast = browser.tabsUI.toast
        let mark = browser.tabsUI.start.mark
        #expect(!toast.isHidden && toast.bounds.width > 100, "the offer shows")
        #expect(!browser.tabsUI.start.isHidden)
        #expect(!browser.isEditingAddress, "it rests, with the field closed")
        #expect(abs(browser.pill.center.x - size.width / 2) > 20, "the pill is off the middle, or this proves nothing")
        #expect(abs(toast.center.x - size.width / 2) <= 0.5, "toast \(toast.center.x) in \(size)")
        #expect(abs(mark.convert(mark.bounds, to: browser.view).midX - toast.center.x) <= 0.5)
    }

    /// A phone, and the Duo folded, opened and folded again: over the pill, as before.
    @Test func overThePillOnThePhonesBar() throws {
        let phone = CGSize(width: 402, height: 874)
        let (browser, window) = try Self.host(phone, wide: false)
        defer { Self.tearDown(browser, in: window) }
        for wide in [false, true, false] {
            Self.resize(browser, window, to: wide ? CGSize(width: 951, height: 669) : phone, wide: wide)
            #expect(browser.duo.top.isPillOnTop == wide)
            #expect(browser.duo.top.overlayOnPill.isActive == !wide)
            #expect(browser.duo.top.overlayOnLane.isActive == wide)
            let (toast, card) = Self.showBoth(browser)
            let middle = wide ? 951 / 2 : browser.pill.center.x
            #expect(abs(toast.midX - browser.view.bounds.midX) <= 0.5, "the page's middle, on every screen")
            #expect(abs(card.midX - middle) <= 0.5)
        }
    }

    /// Over the open search a toast is low, clear of the field and the first rows under it, and
    /// back above the pill once the search closes.
    @Test func lowOverTheOpenSearchOnAPhone() throws {
        let (browser, window) = try Self.host(CGSize(width: 375, height: 667), wide: false)
        defer { Self.tearDown(browser, in: window) }
        let rest = browser.pill.frame
        browser.openSearchSheet(animated: false)
        let toast = browser.tabsUI.toast
        toast.show("Tab closed", button: "Reopen")
        browser.view.layoutIfNeeded()
        #expect(browser.pill.frame.maxY < rest.minY - 200, "the field stands high, or this proves nothing")
        #expect(abs(toast.frame.maxY - (rest.minY - Spacing.s)) <= 0.5, "no keyboard here: above the resting pill")
        browser.closeSearchSheet(animated: false)
        browser.view.layoutIfNeeded()
        #expect(abs(toast.frame.maxY - (browser.pill.frame.minY - Spacing.s)) <= 0.5)
        toast.hide(animated: false)
        #expect(browser.duo.top.toastOverPill.isActive)
        #expect(browser.duo.top.toastLow?.isActive != true, "nothing is tied to the keyboard at rest")
    }

    private static func showBoth(_ browser: BrowserViewController) -> (toast: CGRect, card: CGRect) {
        let card = DarkPagesSuggestionView()
        card.translatesAutoresizingMaskIntoConstraints = false
        browser.view.addSubview(card)
        browser.placeDarkPagesSuggestion(card)
        browser.tabsUI.toast.show("Tab closed", button: "Reopen")
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        defer { card.removeFromSuperview() }
        func frame(_ view: UIView) -> CGRect {
            CGRect(
                x: view.center.x - view.bounds.width / 2, y: view.center.y - view.bounds.height / 2,
                width: view.bounds.width, height: view.bounds.height
            )
        }
        return (frame(browser.tabsUI.toast), frame(card))
    }

    private static func resize(_ browser: BrowserViewController, _ window: UIWindow, to size: CGSize, wide: Bool) {
        window.frame = CGRect(origin: .zero, size: size)
        let sizeClass: UIUserInterfaceSizeClass = wide ? .regular : .compact
        for overrides in [window.traitOverrides, browser.traitOverrides] {
            var overrides = overrides
            overrides.horizontalSizeClass = sizeClass
            overrides.verticalSizeClass = .regular
        }
        window.updateTraitsIfNeeded()
        browser.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
    }

    private static func host(
        _ size: CGSize, wide: Bool, direction: UISemanticContentAttribute = .unspecified
    ) throws -> (BrowserViewController, UIWindow) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = browser
        window.makeKeyAndVisible()
        browser.view.semanticContentAttribute = direction
        resize(browser, window, to: size, wide: wide)
        return (browser, window)
    }

    private static func tearDown(_ browser: BrowserViewController, in window: UIWindow) {
        browser.sheetUI.driver.stop()
        browser.tabsUI.toast.hide(animated: false)
        browser.pill.textField.resignFirstResponder()
        window.isHidden = true
        window.rootViewController = nil
    }
}
#endif
