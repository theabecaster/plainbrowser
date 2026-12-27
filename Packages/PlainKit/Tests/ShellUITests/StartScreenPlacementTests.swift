#if os(iOS)
import DesignSystem
import FeatureUI
@testable import ShellUI
import Storage
import TabGalleryUI
import Testing
import UIKit
@testable import WebEngine

/// The start screen keeps clear of the bar, on every screen (2026-12-21: on the Duo's inner screen
/// the private one's mark was cut off by the tab strip, and on a phone on its side its last
/// shortcut ran under the bottom bar).
@MainActor
@Suite(.serialized)
struct StartScreenPlacementTests {
    struct Screen: CustomTestStringConvertible, Sendable {
        let name: String
        let size: CGSize
        let isWide: Bool
        var isShort = false
        var testDescription: String { name }
    }

    nonisolated static let screens = [
        Screen(name: "Duo inner", size: CGSize(width: 950, height: 668), isWide: true),
        Screen(name: "Duo inner, portrait", size: CGSize(width: 668, height: 950), isWide: true),
        Screen(name: "iPad", size: CGSize(width: 1032, height: 1376), isWide: true),
        Screen(name: "phone", size: CGSize(width: 402, height: 874), isWide: false),
        Screen(name: "phone on its side", size: CGSize(width: 874, height: 402), isWide: false, isShort: true),
        Screen(name: "small phone on its side", size: CGSize(width: 667, height: 375), isWide: false, isShort: true),
    ]

    @Test(arguments: screens, [true, false])
    func theColumnSitsBetweenTheBars(_ screen: Screen, isPrivate: Bool) throws {
        let (browser, window) = try Self.makeHost(screen)
        defer { Self.tearDown(browser, in: window) }
        browser.show(browser.session.tabs.newTab(isPrivate: isPrivate))
        browser.endAddressEditing()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()

        let start = browser.tabsUI.start
        #expect(!start.isHidden)
        #expect(start.isPrivate == isPrivate)
        #expect((browser.duo.topGeometry != nil) == screen.isWide, "the bar this screen has")
        let column = try #require(start.mark.superview)
        let mark = start.mark.convert(start.mark.bounds, to: browser.view)
        let frame = column.convert(column.bounds, to: browser.view)
        let top = max(browser.duo.topGeometry?.expandedInset ?? 0, browser.view.safeAreaInsets.top)
        let bottom = screen.isWide ? browser.view.bounds.height - browser.view.safeAreaInsets.bottom : browser.geometry.expandedTop
        #expect(mark.minY >= top + Spacing.l - 0.5, "the mark starts under the bar and its strip: \(mark.minY), \(top)")
        #expect(frame.maxY <= bottom, "the last shortcut ends above the bar: \(frame.maxY), \(bottom)")
        #expect(abs(mark.width / mark.height - MarkView.aspect) < 0.02, "the mark keeps its shape")
        if !screen.isShort { #expect(abs(mark.width - EmptyTabView.markSize) < 0.5, "whole size where there is room") }
        if screen.isWide {
            let middle = (top + bottom) / 2
            // At the middle or above it, to a rounding of the layout's.
            #expect(frame.midY <= middle + 0.5 && frame.midY > middle - 60, "about the middle, a little above: \(frame.midY), \(middle)")
        }
    }

    /// The default-browser card with a shortcut under it: whole above the bar at every text size,
    /// on the smallest phone and the Duo's outer screen.
    @Test(arguments: [CGSize(width: 375, height: 667), CGSize(width: 466, height: 678)],
          [UIContentSizeCategory.large, .extraExtraExtraLarge, .accessibilityMedium, .accessibilityExtraLarge, .accessibilityExtraExtraExtraLarge])
    func theDefaultBrowserCardClearsTheBar(size: CGSize, text: UIContentSizeCategory) throws {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.traitOverrides.preferredContentSizeCategory = text
        window.isHidden = false
        defer { window.isHidden = true }
        let start = EmptyTabView(resting: true)
        start.frame = window.bounds
        start.restingInsets = UIEdgeInsets(top: 20, left: 0, bottom: 0, right: 0)
        start.chromeInsets = UIEdgeInsets(top: 0, left: 0, bottom: 64, right: 0)
        window.addSubview(start)
        start.setShortcuts([.init(id: "private", title: "Private Tab", symbol: "plain.private") {}])
        start.setOffer(.init(
            message: DefaultBrowserPrompts.cardMessage, buttonTitle: DefaultBrowserPrompts.cardButtonTitle,
            buttonID: "offer", closeID: "close", action: {}, close: {}
        ), animated: false)
        window.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        let column = try #require(start.mark.superview as? UIStackView)
        let button = try #require(column.arrangedSubviews.first { $0.accessibilityIdentifier == "offer" } as? UIButton)
        let bar = size.height - 64
        #expect(button.convert(button.bounds, to: window).maxY <= bar)
        #expect(column.convert(column.bounds, to: window).maxY <= bar, "the shortcut too")
        #expect(start.mark.convert(start.mark.bounds, to: window).minY >= 20)
        let title = try #require(button.titleLabel)
        #expect(title.bounds.height + 0.5 >= title.sizeThatFits(CGSize(width: title.bounds.width, height: .greatestFiniteMagnitude)).height, "whole words")
        #expect(button.bounds.height >= title.bounds.height)
    }

    // MARK: Host

    private static func makeHost(_ screen: Screen) throws -> (browser: BrowserViewController, window: UIWindow) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        let browser = BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
        let window = UIWindow(frame: CGRect(origin: .zero, size: screen.size))
        window.traitOverrides.horizontalSizeClass = screen.isWide ? .regular : .compact
        window.traitOverrides.verticalSizeClass = screen.isShort ? .compact : .regular
        window.rootViewController = browser
        window.makeKeyAndVisible()
        // The simulator is upright and gives any window its status bar's inset; a phone on its side
        // has none at its top, so the window grows by it and the room under it is the phone's.
        if screen.isShort { window.frame.size.height += window.safeAreaInsets.top }
        window.updateTraitsIfNeeded()
        browser.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        return (browser, window)
    }

    private static func tearDown(_ browser: BrowserViewController, in window: UIWindow) {
        browser.sheetUI.driver.stop()
        browser.pill.textField.resignFirstResponder()
        window.isHidden = true
        window.rootViewController = nil
    }
}
#endif
