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
        // Another suite's test may have run during the wait and put its own corner away or in place.
        BrowserViewController.debugStatusCorner = CGRect(x: size.width - 124, y: 26, width: 124, height: 44)
        browser.tabsUI.isLaunchDone = true
        let tab = browser.session.tabs.newTab(url: try #require(URL(string: "https://example.invalid/")), isPrivate: false)
        browser.show(tab)
        browser.view.layoutIfNeeded()
        browser.closeTab(tab, offer: .toast)
        // The launch's field was still closing: a package test gets no frames to end its motion.
        browser.sheetUI.driver.complete()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        let toast = browser.tabsUI.toast
        let mark = browser.tabsUI.start.mark
        #expect(!toast.isHidden && toast.bounds.width > 100, "the offer shows")
        #expect(!browser.tabsUI.start.isHidden)
        #expect(!browser.isEditingAddress, "it rests, with the field closed")
        #expect(!browser.sheetUI.isLaidOutOpen)
        #expect(abs(browser.pill.center.x - size.width / 2) <= 0.5, "the pill \(browser.pill.center.x) in \(size)")
        #expect(abs(toast.center.x - size.width / 2) <= 0.5, "toast \(toast.center.x) in \(size)")
        #expect(abs(mark.convert(mark.bounds, to: browser.view).midX - toast.center.x) <= 0.5)
    }

    /// The card follows the pill and the pill never the card: the pill and the open field are as wide
    /// before the card, with it and after it, and a card that has gone holds no constraint. The
    /// empty field shows its microphone each time, whole and inside the field.
    @Test(.timeLimit(.minutes(1)), arguments: [
        CGSize(width: 951, height: 669), CGSize(width: 669, height: 951),
        CGSize(width: 744, height: 1133), CGSize(width: 1376, height: 1032),
    ])
    func theCardNeverSizesThePill(_ size: CGSize) async throws {
        let (browser, window) = try Self.host(size, wide: true)
        defer { Self.tearDown(browser, in: window) }
        func width(open: Bool) -> CGFloat {
            browser.sheetUI.isLaidOutOpen = open
            browser.updatePillRestConstraint()
            browser.view.setNeedsLayout()
            browser.view.layoutIfNeeded()
            return browser.pill.bounds.width
        }
        browser.closeSearchSheet(animated: false)
        browser.sheetUI.driver.stop()
        let field = width(open: true), rest = width(open: false)
        /// Opens the field as the app does, looks for its microphone, and closes it again.
        func expectMicrophone(_ when: String) throws {
            browser.applyEditingLayout(true, animated: false)
            browser.updateFieldAccessory()
            browser.view.layoutIfNeeded()
            let text = browser.pill.textField
            text.layoutIfNeeded()
            #expect(abs(browser.pill.bounds.width - field) <= 0.5, "the open field \(when)")
            let options = try #require(text.rightView, "the field's options \(when)")
            let mic = try #require(options.subviews.first { $0.accessibilityIdentifier == "field.mic" }, "the microphone \(when)")
            let frame = mic.convert(mic.bounds, to: text)
            #expect(!mic.isHidden && mic.alpha == 1 && options.superview != nil && frame.width >= 44, "\(when)")
            #expect(text.bounds.insetBy(dx: -0.5, dy: -0.5).contains(CGPoint(x: frame.minX, y: frame.midY)), "\(frame) \(when)")
            #expect(text.bounds.insetBy(dx: -0.5, dy: -0.5).contains(CGPoint(x: frame.maxX, y: frame.midY)), "\(frame) \(when)")
            browser.applyEditingLayout(false, animated: false)
            browser.sheetUI.driver.stop()
        }
        try expectMicrophone("before the card")
        let card = DarkPagesSuggestionView()
        card.translatesAutoresizingMaskIntoConstraints = false
        browser.view.addSubview(card)
        defer { card.removeFromSuperview() }
        for _ in 0..<2 {
            browser.placeDarkPagesSuggestion(card)
            card.show()
            let link = try #require(browser.darkPagesUI.placement.first {
                $0.relation == .equal && $0.firstAttribute == .width && $0.secondItem === browser.pill
            })
            for held in browser.duo.top.pill where held.priority < .required { #expect(link.priority < held.priority, "\(held)") }
            #expect(abs(width(open: false) - rest) <= 0.5, "with the card")
            #expect(abs(card.bounds.width - min(420, max(rest, DarkPagesSuggestionView.narrowest))) <= 0.5, "the card \(card.bounds.width), the pill \(rest)")
            #expect(abs(width(open: true) - field) <= 0.5, "the field with the card")
            #expect(abs(width(open: false) - rest) <= 0.5)
            try expectMicrophone("with the card")
            await withCheckedContinuation { gone in
                let clear = card.onHidden
                card.onHidden = { [weak card] in
                    clear()
                    card?.onHidden = {}
                    gone.resume()
                }
                card.hide()
                #expect(abs(width(open: false) - rest) <= 0.5, "as the card goes")
            }
            #expect(card.isHidden && browser.darkPagesUI.placement.isEmpty)
            #expect(abs(width(open: true) - field) <= 0.5, "the field after it")
            #expect(abs(width(open: false) - rest) <= 0.5, "after it")
            try expectMicrophone("after the card")
        }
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

    /// Beside the status items the open search's panel is in the page's middle, and the toast in the
    /// panel's; it stays there once the search closes.
    @Test(arguments: [CGSize(width: 669, height: 951), CGSize(width: 951, height: 669)])
    func inTheMiddleOfTheOpenSearchPanel(_ size: CGSize) throws {
        BrowserViewController.debugStatusCorner = CGRect(x: size.width - 124, y: 26, width: 124, height: 44)
        defer { BrowserViewController.debugStatusCorner = nil }
        let (browser, window) = try Self.host(size, wide: true)
        defer { Self.tearDown(browser, in: window) }
        browser.openSearchSheet(animated: false)
        browser.tabsUI.toast.show("Tab closed", button: "Reopen")
        for _ in 0..<2 {
            browser.view.setNeedsLayout()
            browser.view.layoutIfNeeded()
        }
        let panel = browser.sheet.card.frame
        #expect(abs(panel.midX - size.width / 2) <= 0.5, "the panel \(panel) in \(size)")
        #expect(abs(browser.tabsUI.toast.center.x - panel.midX) <= 0.5)
        browser.closeSearchSheet(animated: false)
        browser.view.layoutIfNeeded()
        #expect(abs(browser.tabsUI.toast.center.x - size.width / 2) <= 0.5)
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
        // Whether a simulator can recognise speech is its own affair: here the microphone can run.
        browser.focusUI.dictation.script = FieldDictation.Script()
        browser.focusUI.dictation.prepare()
        // Another test's side pane, remembered for the scene, is not this one's.
        browser.sidePaneUI.didRestore = true
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = browser
        window.makeKeyAndVisible()
        browser.view.semanticContentAttribute = direction
        resize(browser, window, to: size, wide: wide)
        // It starts in search, whose panel would take the toast's middle.
        browser.closeSearchSheet(animated: false)
        browser.view.layoutIfNeeded()
        return (browser, window)
    }

    private static func tearDown(_ browser: BrowserViewController, in window: UIWindow) {
        if browser.sidePaneUI.isRequested { browser.closeSidePane(animated: false, cause: .user) }
        browser.sheetUI.driver.stop()
        browser.tabsUI.toast.hide(animated: false)
        browser.pill.textField.resignFirstResponder()
        window.isHidden = true
        window.rootViewController = nil
    }
}
#endif
