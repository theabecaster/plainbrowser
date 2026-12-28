#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
@testable import ShellUI
import Storage
import Testing
import UIKit
@testable import WebEngine

/// The address field has one height in every pill, 44 pt, and its text and caret stand in the middle of
/// the glass (docs/decisions.md, "The address field keeps one height"), also when the Duo unfolds with it
/// open (owner's screen, 2026-12-27). `AddressFieldFoldTests` shows the same on a real fold.
@MainActor
@Suite(.serialized)
struct AddressFieldHeightTests {
    /// The Duo's inner screen: the bar lies in the top safe area, beside the clock.
    private static let innerSafeTop: CGFloat = 82, innerPillTop: CGFloat = 26

    private static func makePill(height: CGFloat) -> (AddressPill, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 660, height: 600))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.additionalSafeAreaInsets.top = innerSafeTop - window.safeAreaInsets.top
        let pill = AddressPill(frame: CGRect(x: 40, y: innerPillTop, width: 380, height: height))
        host.view.addSubview(pill)
        pill.setEditing(true)
        window.layoutIfNeeded()
        return (pill, window)
    }

    private static func end(_ pill: AddressPill, _ window: UIWindow) {
        pill.textField.resignFirstResponder()
        window.isHidden = true
        window.rootViewController = nil
    }

    private static func find(_ name: String, in view: UIView) -> UIView? {
        var queue = view.subviews
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if NSStringFromClass(type(of: next)).contains(name) { return next }
            queue += next.subviews
        }
        return nil
    }

    private static func editor(_ pill: AddressPill) throws -> UIScrollView {
        try #require(find("FieldEditor", in: pill.textField) as? UIScrollView, "the open field has its editor")
    }

    /// The caret and the text's line as drawn, scroll offset and all, against the glass.
    private static func expectCentred(_ pill: AddressPill, _ when: Comment) async throws {
        let editor = try editor(pill)
        let glass = pill.glassView.convert(pill.glassView.bounds, to: nil)
        // UIKit places the caret a turn or more after the layout.
        let limit = ContinuousClock.now + .seconds(5)
        #expect(editor.contentOffset.y == 0, "as laid out, \(when)")
        while ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(20))
            pill.layoutIfNeeded()
            if let caret = find("TextCursorView", in: editor), caret.bounds.height > 10,
               abs(caret.convert(caret.bounds, to: nil).midY - glass.midY) <= 1 { break }
        }
        #expect(editor.contentOffset.y == 0, when)
        for name in ["TextCursorView", "LayoutFragment"] {
            let view = try #require(find(name, in: editor), "\(name) \(when)")
            let drawn = view.convert(view.bounds, to: nil)
            #expect(drawn.height > 10, "\(name) \(when)")
            #expect(abs(drawn.midY - glass.midY) <= 1, "\(name) \(drawn) in \(glass), \(when)")
            #expect(drawn.minY >= glass.minY && drawn.maxY <= glass.maxY, "\(name) inside the glass, \(when)")
        }
    }

    /// The unfold as the field meets it: in one layout pass the pill gets shorter (48 to 44 pt) and comes to
    /// lie in the top safe area. UIKit then scrolled the text of a field that got shorter with it 11 pt
    /// down for good. In two passes, or without the safe area, it never did.
    @Test(arguments: ["", "dnj", "https://example.com/a-long-address/that-does-not-fit/in-the-field/of-the-closed-duo"])
    func theTextStaysInTheMiddleThroughAnUnfold(text: String) async throws {
        let (pill, window) = Self.makePill(height: 48)
        defer { Self.end(pill, window) }
        let host = try #require(window.rootViewController)
        let inset = host.additionalSafeAreaInsets.top
        func place(open: Bool) {
            host.additionalSafeAreaInsets.top = open ? inset : inset - Self.innerSafeTop
            pill.frame.origin.y = open ? Self.innerPillTop : 145
            pill.frame.size.height = open ? 44 : 48
            window.layoutIfNeeded()
        }
        let field = pill.textField
        field.text = text
        place(open: false)
        #expect(pill.beginEditing())
        window.layoutIfNeeded()
        #expect(field.safeAreaInsets.top == 0, "closed: clear of the safe area")
        try await Self.expectCentred(pill, "closed")
        let sideways = try Self.editor(pill).contentOffset.x
        for round in 1...2 {
            place(open: true)
            #expect(field.safeAreaInsets.top > 0, "open: in the safe area")
            try await Self.expectCentred(pill, "open, \(round)")
            #expect(try abs(Self.editor(pill).contentOffset.x - sideways) <= 1, "its place sideways, open, \(round)")
            place(open: false)
            try await Self.expectCentred(pill, "closed again, \(round)")
            #expect(try abs(Self.editor(pill).contentOffset.x - sideways) <= 1, "its place sideways, closed, \(round)")
        }
        place(open: true)
        field.insertText("x")
        try await Self.expectCentred(pill, "typed on")
        pill.textField.resignFirstResponder()
        #expect(pill.beginEditing())
        window.layoutIfNeeded()
        try await Self.expectCentred(pill, "opened again")
    }

    /// The 48 pt pill is taller than its field: a touch at its very edge is still the field's.
    @Test(arguments: [CGFloat(36), 44, 48])
    func theWholeGlassTakesTheFieldsTouches(height: CGFloat) {
        // The skinny bar: a 44 pt pill whose glass is 36.
        let (pill, window) = Self.makePill(height: max(height, 44))
        defer { Self.end(pill, window) }
        pill.setCompact(height == 36)
        window.layoutIfNeeded()
        let glass = pill.glassView.convert(pill.glassView.bounds, to: pill)
        #expect(glass.height == height)
        #expect(pill.textField.bounds.height == Metrics.tapTarget)
        for y in [glass.minY + 0.5, glass.midY, glass.maxY - 0.5] {
            let hit = pill.hitTest(CGPoint(x: 120, y: y), with: nil)
            #expect(hit?.isDescendant(of: pill.textField) == true, "at \(y) of \(height)")
        }
    }

    /// The sheet hides the caret while it grows. Increase Contrast gives a tint back adjusted, so whether
    /// it is hidden is never read from the tint: the caret and the selection come back in every contrast.
    @Test(arguments: [UIAccessibilityContrast.normal, .high])
    func theCaretComesBackAfterTheSheetGrew(contrast: UIAccessibilityContrast) {
        let (pill, window) = Self.makePill(height: 44)
        defer { Self.end(pill, window) }
        window.traitOverrides.accessibilityContrast = contrast
        window.updateTraitsIfNeeded()
        let field = pill.textField
        field.text = "dnj"
        #expect(pill.beginEditing())
        field.selectAll(nil)
        let shown = field.tintColor.resolvedColor(with: field.traitCollection)
        pill.holdSelectionHighlight(true)
        #expect(field.tintColor.cgColor.alpha == 0, "hidden")
        pill.holdSelectionHighlight(false)
        #expect(field.tintColor.resolvedColor(with: field.traitCollection) == shown, "back")
    }

    // MARK: The browser

    struct Screen: CustomTestStringConvertible {
        let name: String, size: CGSize, safeTop: CGFloat
        var testDescription: String { name }
        var isWide: Bool { min(size.width, size.height) > 600 }
        static let outer = Screen(name: "Duo closed", size: CGSize(width: 466, height: 678), safeTop: 0)
        static let inner = Screen(name: "Duo open, upright", size: CGSize(width: 669, height: 951), safeTop: 82)
        static let innerWide = Screen(name: "Duo open, on its side", size: CGSize(width: 951, height: 669), safeTop: 82)
        static let phone = Screen(name: "iPhone 17", size: CGSize(width: 402, height: 874), safeTop: 62)
        static let pad = Screen(name: "iPad", size: CGSize(width: 1032, height: 1376), safeTop: 32)
    }

    private static func show(_ screen: Screen, _ browser: BrowserViewController, _ window: UIWindow) {
        window.traitOverrides.horizontalSizeClass = screen.isWide ? .regular : .compact
        window.traitOverrides.verticalSizeClass = .regular
        window.frame = CGRect(origin: .zero, size: screen.size)
        browser.additionalSafeAreaInsets.top = max(0, screen.safeTop - window.safeAreaInsets.top)
        window.updateTraitsIfNeeded()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
    }

    /// Search opens on `first`, then the window becomes the others with the field open.
    @Test(arguments: [
        [Screen.outer, .inner, .innerWide, .inner, .outer, .innerWide], [.inner, .outer, .inner], [.phone], [.pad, .inner],
    ])
    func theOpenSearchHasOneHeightAndCentredText(screens: [Screen]) async throws {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        browser.sidePaneUI.didRestore = true
        browser.duo.didRestoreSidebar = true
        let window = UIWindow(frame: CGRect(origin: .zero, size: screens[0].size))
        window.rootViewController = browser
        window.makeKeyAndVisible()
        defer {
            browser.sheetUI.driver.stop()
            browser.pill.textField.resignFirstResponder()
            window.isHidden = true
            window.rootViewController = nil
        }
        let pill = browser.pill
        for screen in screens {
            Self.show(screen, browser, window)
            #expect(pill.textField.isFirstResponder, "\(screen.name)")
            #expect(pill.textField.bounds.height == Metrics.tapTarget, "\(screen.name)")
            try await Self.expectCentred(pill, "empty, \(screen.name)")
            pill.textField.insertText("dnj")
            try await Self.expectCentred(pill, "typed, \(screen.name)")
            pill.textField.text = ""
        }
    }
}
#endif
