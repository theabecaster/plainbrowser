#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
@testable import ShellUI
import Storage
import Testing
import UIKit
@testable import WebEngine

/// Reproduces the address field's off-centre text seen on the iPhone Duo inner screen when a
/// forced layout pass lands during the focus morph from the pre-morph pill (48 pt tall, narrow)
/// to the focused top-bar field (532x44).
@MainActor
@Suite(.serialized)
struct AddressFieldMorphLayoutTests {
    /// Duo inner screen landscape geometry (matches `ToastKeyboardTieTests` / `DuoLayoutTests.innerLandscape`).
    private static let innerScreenSize = CGSize(width: 951, height: 669)
    /// Compact phone geometry used to give the pill a real pre-morph frame (48 pt tall, narrower
    /// than the focused top-bar field) before transitioning the host window to the top bar.
    private static let preMorphSize = CGSize(width: 390, height: 844)

    // MARK: 1 — Control

    @Test func controlBeginEditingThenLayoutCentersText() throws {
        let variant = "1-control"
        let (browser, window) = try Self.makeMorphTopBarHost()
        defer { Self.tearDown(browser, in: window) }

        let field = browser.pill.textField
        let beforeBounds = Self.assertPrecondition(variant: variant, field: field, glass: browser.pill.glassView)

        #expect(browser.pill.beginEditing(), "[\(variant)] address field must take focus")
        browser.view.layoutIfNeeded()

        Self.assertFinalLayoutAndCentered(
            variant: variant,
            browser: browser,
            field: field,
            beforeBounds: beforeBounds
        )
    }

    // MARK: 2 — Forced pass at keyboard's moment (textDidBeginEditingNotification)

    @Test func forcedRootLayoutInTextDidBeginEditingNotificationCentersText() throws {
        let variant = "2-notification-root-layout"
        let (browser, window) = try Self.makeMorphTopBarHost()
        defer { Self.tearDown(browser, in: window) }

        let field = browser.pill.textField
        let beforeBounds = Self.assertPrecondition(variant: variant, field: field, glass: browser.pill.glassView)

        let hook = NotificationHook {
            browser.view.layoutIfNeeded()
        }
        NotificationCenter.default.addObserver(
            hook,
            selector: #selector(NotificationHook.handle(_:)),
            name: UITextField.textDidBeginEditingNotification,
            object: field
        )
        defer { NotificationCenter.default.removeObserver(hook) }

        #expect(browser.pill.beginEditing(), "[\(variant)] address field must take focus")
        #expect(hook.fireCount == 1, "[\(variant)] textDidBeginEditingNotification must fire once")

        browser.view.layoutIfNeeded()

        Self.assertFinalLayoutAndCentered(
            variant: variant,
            browser: browser,
            field: field,
            beforeBounds: beforeBounds
        )
    }

    // MARK: 3 — Forced pass inside keyboard animation block

    @Test func forcedAnimatedRootLayoutInTextDidBeginEditingNotificationCentersText() throws {
        let variant = "3-notification-animated-root-layout"
        let (browser, window) = try Self.makeMorphTopBarHost()
        defer { Self.tearDown(browser, in: window) }

        let field = browser.pill.textField
        let beforeBounds = Self.assertPrecondition(variant: variant, field: field, glass: browser.pill.glassView)

        let hook = NotificationHook {
            UIView.animate(withDuration: 0.25) {
                browser.view.layoutIfNeeded()
            }
        }
        NotificationCenter.default.addObserver(
            hook,
            selector: #selector(NotificationHook.handle(_:)),
            name: UITextField.textDidBeginEditingNotification,
            object: field
        )
        defer { NotificationCenter.default.removeObserver(hook) }

        #expect(browser.pill.beginEditing(), "[\(variant)] address field must take focus")
        #expect(hook.fireCount == 1, "[\(variant)] textDidBeginEditingNotification must fire once")

        browser.view.layoutIfNeeded()

        Self.assertFinalLayoutAndCentered(
            variant: variant,
            browser: browser,
            field: field,
            beforeBounds: beforeBounds
        )
    }

    // MARK: 4 — Forced pass on text field only, mid-morph

    @Test func forcedTextFieldLayoutOnlyMidMorphCentersText() throws {
        let variant = "4-notification-field-only-mid-morph"
        let (browser, window) = try Self.makeMorphTopBarHost()
        defer { Self.tearDown(browser, in: window) }

        let field = browser.pill.textField
        let beforeBounds = Self.assertPrecondition(variant: variant, field: field, glass: browser.pill.glassView)

        var midMorphBounds: CGRect?
        let hook = NotificationHook {
            midMorphBounds = field.bounds
            field.setNeedsLayout()
            field.layoutIfNeeded()
            if let editor = Self.findFieldEditor(in: field) {
                editor.setNeedsLayout()
                editor.layoutIfNeeded()
            }
        }
        NotificationCenter.default.addObserver(
            hook,
            selector: #selector(NotificationHook.handle(_:)),
            name: UITextField.textDidBeginEditingNotification,
            object: field
        )
        defer { NotificationCenter.default.removeObserver(hook) }

        #expect(browser.pill.beginEditing(), "[\(variant)] address field must take focus")
        #expect(hook.fireCount == 1, "[\(variant)] textDidBeginEditingNotification must fire once")
        let observedMidMorph = try #require(midMorphBounds)
        #expect(
            observedMidMorph.width < 500,
            "[\(variant)] forced field layout must run before the pill has laid out at its new size: midMorph=\(observedMidMorph)"
        )

        browser.view.layoutIfNeeded()

        Self.assertFinalLayoutAndCentered(
            variant: variant,
            browser: browser,
            field: field,
            beforeBounds: beforeBounds
        )
    }

    // MARK: 5 — Forced pass from .editingDidBegin control event (delegate path)

    @Test func forcedRootLayoutInEditingDidBeginControlEventCentersText() throws {
        let variant = "5-editing-did-begin-event"
        let (browser, window) = try Self.makeMorphTopBarHost()
        defer { Self.tearDown(browser, in: window) }

        let field = browser.pill.textField
        let beforeBounds = Self.assertPrecondition(variant: variant, field: field, glass: browser.pill.glassView)

        var eventFired = false
        let action = UIAction { _ in
            eventFired = true
            browser.view.layoutIfNeeded()
        }
        field.addAction(action, for: .editingDidBegin)
        defer { field.removeAction(action, for: .editingDidBegin) }

        #expect(browser.pill.beginEditing(), "[\(variant)] address field must take focus")
        #expect(eventFired, "[\(variant)] .editingDidBegin control event must fire during becomeFirstResponder")

        browser.view.layoutIfNeeded()

        Self.assertFinalLayoutAndCentered(
            variant: variant,
            browser: browser,
            field: field,
            beforeBounds: beforeBounds
        )
    }

    // MARK: Helpers

    /// Builds a `BrowserViewController` in a 951x669 regular/regular window (chrome on top once
    /// laid out), laid out first at its pre-morph bottom-bar size (48 pt tall, narrower) with
    /// focus deferred so `pill.beginEditing()` enters the morph into the 532x44 top-bar field.
    private static func makeMorphTopBarHost() throws -> (browser: BrowserViewController, window: UIWindow) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        let browser = BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})

        let window = UIWindow(frame: CGRect(origin: .zero, size: preMorphSize))
        window.traitOverrides.horizontalSizeClass = .compact
        window.traitOverrides.verticalSizeClass = .regular
        browser.traitOverrides.horizontalSizeClass = .compact
        browser.traitOverrides.verticalSizeClass = .regular

        let field = browser.pill.textField
        // Prevent `viewIsAppearing` from taking first responder during the pre-morph layout pass.
        field.isEnabled = false
        window.rootViewController = browser
        window.makeKeyAndVisible()
        window.updateTraitsIfNeeded()
        browser.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()

        // Switch the host window to the Duo inner screen (951x669, regular/regular) without
        // flushing layout yet, so the focus morph into the top-bar field is pending.
        window.frame = CGRect(origin: .zero, size: innerScreenSize)
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.updateTraitsIfNeeded()
        browser.updateTraitsIfNeeded()
        if browser.view.frame != window.bounds {
            browser.view.frame = window.bounds
        }
        browser.view.setNeedsLayout()

        field.isEnabled = true
        field.text = "example.com"
        return (browser, window)
    }

    private static func tearDown(_ browser: BrowserViewController, in window: UIWindow) {
        browser.sheetUI.driver.stop()
        browser.tabsUI.toast.hide(animated: false)
        browser.hideAutoFillBar(animated: false)
        if browser.isShowingHideItemsBar { browser.leaveHidingItems(animated: false) }
        browser.pill.textField.resignFirstResponder()
        window.isHidden = true
        window.rootViewController = nil
    }

    private static func assertPrecondition(variant: String, field: UITextField, glass: UIView) -> CGRect {
        let beforeBounds = field.bounds
        #expect(
            abs(glass.bounds.height - 44) > 0.5,
            "[\(variant)] precondition: glass must not yet be at focused height 44 before focus: glass=\(glass.bounds)"
        )
        #expect(!field.isFirstResponder, "[\(variant)] field must not already be first responder before focus")
        #expect(
            beforeBounds.width < 500,
            "[\(variant)] precondition: field must not yet be at focused top-bar width before focus: field=\(beforeBounds)"
        )
        return beforeBounds
    }

    private static func assertFinalLayoutAndCentered(
        variant: String,
        browser: BrowserViewController,
        field: UITextField,
        beforeBounds: CGRect
    ) {
        #expect(browser.chromeOnTop, "[\(variant)] top-bar layout must have chrome on top")
        #expect(browser.duo.top.isPillOnTop, "[\(variant)] top-bar constraints must be active")

        var found = findLayoutFragment(in: field)
        if found.map({ $0.fragment.convert($0.fragment.bounds, to: field).isEmpty }) ?? true {
            field.insertText("a")
            browser.view.layoutIfNeeded()
            found = findLayoutFragment(in: field)
        }

        let afterBounds = field.bounds
        #expect(
            abs(afterBounds.height - 44) <= 0.5,
            "[\(variant)] field must finish at top-bar height 44: before=\(beforeBounds) field=\(afterBounds)"
        )
        #expect(
            afterBounds.width > beforeBounds.width + 1,
            "[\(variant)] field must widen during focus morph: before=\(beforeBounds) field=\(afterBounds)"
        )

        guard let pair = found else {
            print("MORPH: \(variant) before=\(beforeBounds) field=\(afterBounds) frag=none")
            Issue.record("[\(variant)] focused address field must host a _UITextLayoutFragmentView under UIFieldEditor (field=\(afterBounds))")
            return
        }

        let frag = pair.fragment.convert(pair.fragment.bounds, to: field)
        let editor = pair.editor.convert(pair.editor.bounds, to: field)
        print("MORPH: \(variant) before=\(beforeBounds) field=\(afterBounds) editor=\(editor) frag=\(frag)")

        #expect(!frag.isEmpty, "[\(variant)] layout fragment must be non-empty: frag=\(frag) field=\(afterBounds)")
        #expect(
            abs(frag.midY - afterBounds.midY) <= 1,
            "[\(variant)] text fragment must be vertically centered: frag=\(frag) field=\(afterBounds)"
        )
    }

    /// Walks `root`'s visible subviews breadth-first for the first view whose type name matches `predicate`.
    private static func findSubview(in root: UIView, matching predicate: (String) -> Bool) -> UIView? {
        var queue = root.subviews.filter { !$0.isHidden }
        var index = 0
        while index < queue.count {
            let view = queue[index]
            index += 1
            let name = String(describing: type(of: view))
            if predicate(name) {
                return view
            }
            for child in view.subviews where !child.isHidden {
                queue.append(child)
            }
        }
        return nil
    }

    private static func findFieldEditor(in field: UITextField) -> UIView? {
        findSubview(in: field) { $0 == "UIFieldEditor" || $0.contains("FieldEditor") }
    }

    /// Finds `_UITextLayoutFragmentView` under `UIFieldEditor`, matching `AddressPill.findTextSubviews`.
    private static func findLayoutFragment(in field: UITextField) -> (editor: UIView, fragment: UIView)? {
        guard let editor = findFieldEditor(in: field) else { return nil }
        guard let fragment = findSubview(in: editor, matching: {
            $0 == "_UITextLayoutFragmentView" || $0.contains("LayoutFragment")
        }) else {
            return nil
        }
        return (editor, fragment)
    }
}

@MainActor
private final class NotificationHook: NSObject {
    private let handler: () -> Void
    private(set) var fireCount = 0

    init(handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func handle(_ notification: Notification) {
        fireCount += 1
        handler()
    }
}
#endif
