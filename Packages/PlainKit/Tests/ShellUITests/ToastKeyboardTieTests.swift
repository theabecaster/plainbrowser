#if os(iOS)
import BrowserCore
import Foundation
@testable import ShellUI
import Storage
import Testing
import UIKit
@testable import WebEngine

/// Under a top bar (Duo inner screen / regular-regular window), the root view must not create
/// or stay constrained to `view.keyboardLayoutGuide` at rest when no toast is showing.
/// Keeping an active constraint to the root view's keyboard layout guide at launch ties the root
/// view's layout to keyboard animations and misaligns the address field's text on the Duo inner
/// screen.
@MainActor
@Suite(.serialized)
struct ToastKeyboardTieTests {
    /// Duo inner screen landscape geometry (matches `DuoLayoutTests.innerLandscape`).
    private static let innerScreenSize = CGSize(width: 951, height: 669)

    // MARK: 1a — Root view creates no keyboard layout guide at rest (RED today)

    @Test func rootViewHasNoKeyboardLayoutGuideAtRestUnderTopBar() throws {
        let (browser, window) = try Self.makeTopBarHost()
        defer { Self.tearDown(browser, in: window) }

        #expect(browser.chromeOnTop, "Duo inner screen layout must have chrome on top")
        #expect(browser.duo.top.isPillOnTop, "top-bar constraints must be active")
        #expect(!browser.tabsUI.toast.isShowing, "no toast is showing at rest")

        let guide = Self.rootKeyboardGuide(in: browser.view)
        #expect(guide == nil, "at rest with no toast, the root view must not create UIKeyboardLayoutGuide")
    }

    // MARK: 1b — No active app constraint ties anything to the root keyboard guide at rest (RED today)

    @Test func noActiveAppConstraintReferencesRootKeyboardGuideAtRestUnderTopBar() throws {
        let (browser, window) = try Self.makeTopBarHost()
        defer { Self.tearDown(browser, in: window) }

        #expect(browser.chromeOnTop, "Duo inner screen layout must have chrome on top")
        #expect(browser.duo.top.isPillOnTop, "top-bar constraints must be active")
        #expect(!browser.tabsUI.toast.isShowing, "no toast is showing at rest")

        guard let guide = Self.rootKeyboardGuide(in: browser.view) else { return }
        let appConstraints = Self.activeAppConstraints(referencing: guide, in: window)
        #expect(
            appConstraints.isEmpty,
            "no active app constraint may reference the root view's keyboard guide at rest: \(appConstraints)"
        )
    }

    // MARK: 1c — Showing then hiding a toast releases its keyboard guide constraint (RED today)

    @Test func hidingToastUnderTopBarReleasesKeyboardGuideConstraints() throws {
        let (browser, window) = try Self.makeTopBarHost()
        defer { Self.tearDown(browser, in: window) }

        #expect(browser.chromeOnTop, "Duo inner screen layout must have chrome on top")
        #expect(browser.duo.top.isPillOnTop, "top-bar constraints must be active")
        #expect(!browser.tabsUI.toast.isShowing)

        browser.tabsUI.toast.show("Tab closed", button: "Reopen")
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.tabsUI.toast.isShowing)

        let guide = try #require(
            Self.rootKeyboardGuide(in: browser.view),
            "showing a toast under a top bar needs the root view's keyboard guide"
        )
        let whileShowing = Self.activeAppConstraints(referencing: guide, in: window)
        #expect(
            whileShowing.contains { $0.firstItem === browser.tabsUI.toast || $0.secondItem === browser.tabsUI.toast },
            "while showing without AutoFill, the toast must be constrained to the root keyboard guide"
        )

        // Drive hide completion synchronously via the non-animated path, then run a layout pass.
        browser.tabsUI.toast.hide(animated: false)
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(!browser.tabsUI.toast.isShowing)
        #expect(browser.tabsUI.toast.isHidden)

        let afterHide = Self.activeAppConstraints(referencing: guide, in: window)
        #expect(
            afterHide.isEmpty,
            "after the toast hides, no active app constraint may reference the root keyboard guide: \(afterHide)"
        )
    }

    // MARK: 1d — Measurement: UIKit's own constraints on view.keyboardLayoutGuide with no app constraints

    /// Reports whether UIKit keeps active internal constraints on `view.keyboardLayoutGuide` when
    /// no app constraint references it (both immediately after creation and after a temporary app
    /// constraint is deactivated). Read the `KBGUIDE:` lines from the test log and record the
    /// observed behavior here once run on the simulator.
    @Test func keyboardLayoutGuideInternalConstraintsWithoutAppConstraints() throws {
        let controller = UIViewController()
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.innerScreenSize))
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        controller.traitOverrides.horizontalSizeClass = .regular
        controller.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = controller
        window.makeKeyAndVisible()
        window.updateTraitsIfNeeded()
        controller.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        controller.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let root = try #require(controller.view)
        let hadGuideBefore = Self.rootKeyboardGuide(in: root) != nil
        print("KBGUIDE: before-access hasGuide=\(hadGuideBefore)")

        // Accessing `keyboardLayoutGuide` creates it with zero app constraints.
        let guide = root.keyboardLayoutGuide
        root.setNeedsLayout()
        root.layoutIfNeeded()

        let direct = Self.constraints(referencing: guide, in: root.constraints)
        let activeDirect = direct.filter(\.isActive)
        let hierarchyActive = Self.activeConstraints(referencing: guide, in: window)
        print("KBGUIDE: created-no-app-constraints direct=\(direct.count) activeDirect=\(activeDirect.count) hierarchyActive=\(hierarchyActive.count)")
        for constraint in direct {
            print("KBGUIDE:   [\(constraint.isActive ? "active" : "inactive")] \(type(of: constraint)) id=\(constraint.identifier ?? "nil") \(constraint)")
        }

        #expect(root.layoutGuides.contains { $0 === guide }, "reading view.keyboardLayoutGuide installs it on view")
        #expect(direct.allSatisfy { $0.firstItem === guide || $0.secondItem === guide })

        // Activate a temporary app constraint to the guide, lay out, then deactivate and remove it.
        let probe = UIView()
        probe.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(probe)
        let temp = probe.bottomAnchor.constraint(equalTo: guide.topAnchor)
        temp.isActive = true
        root.setNeedsLayout()
        root.layoutIfNeeded()
        temp.isActive = false
        probe.removeFromSuperview()
        root.setNeedsLayout()
        root.layoutIfNeeded()

        let afterDirect = Self.constraints(referencing: guide, in: root.constraints)
        let afterActive = afterDirect.filter(\.isActive)
        let afterHierarchyActive = Self.activeConstraints(referencing: guide, in: window)
        print("KBGUIDE: after-deactivate direct=\(afterDirect.count) activeDirect=\(afterActive.count) hierarchyActive=\(afterHierarchyActive.count)")
        for constraint in afterDirect {
            print("KBGUIDE:   [\(constraint.isActive ? "active" : "inactive")] \(type(of: constraint)) id=\(constraint.identifier ?? "nil") \(constraint)")
        }

        #expect(!temp.isActive)
        #expect(!afterActive.contains { $0 === temp })
    }

    // MARK: I2 — While the AutoFill bar is up under a top bar, a toast uses the safe-area bottom

    @Test func toastUsesSafeAreaWhileAutoFillBarShowsUnderTopBar() throws {
        let (browser, window) = try Self.makeTopBarHost()
        defer { Self.tearDown(browser, in: window) }

        #expect(browser.chromeOnTop, "Duo inner screen layout must have chrome on top")
        #expect(browser.duo.top.isPillOnTop, "top-bar constraints must be active")

        // 1. AutoFill bar already showing when a toast appears: toast pins to safe area bottom.
        browser.autoFillUI.shown = (UUID(), AutoFillOffer(id: 1, group: .address, frameSite: nil))
        browser.placeLowToast()
        browser.tabsUI.toast.show("Saved to AutoFill")
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.tabsUI.toast.isShowing)

        let whileAutoFillUp = Self.activeToastBottomTargets(toast: browser.tabsUI.toast, in: window)
        #expect(
            whileAutoFillUp.contains { $0 === browser.view.safeAreaLayoutGuide },
            "with AutoFill bar up, toast bottom must pin to safeAreaLayoutGuide"
        )
        #expect(
            !whileAutoFillUp.contains { $0 is UIKeyboardLayoutGuide },
            "with AutoFill bar up, toast bottom must not pin to keyboardLayoutGuide"
        )

        // 2. AutoFill bar leaves while the toast is still showing: toast moves back over keyboard.
        browser.hideAutoFillBar()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.autoFillUI.shown == nil)
        #expect(browser.tabsUI.toast.isShowing)

        let keyboardGuide = try #require(Self.rootKeyboardGuide(in: browser.view))
        let afterAutoFillGone = Self.activeToastBottomTargets(toast: browser.tabsUI.toast, in: window)
        #expect(
            afterAutoFillGone.contains { $0 === keyboardGuide },
            "once AutoFill bar hides while toast shows, toast bottom must pin to keyboardLayoutGuide"
        )
        #expect(
            !afterAutoFillGone.contains { $0 === browser.view.safeAreaLayoutGuide },
            "once AutoFill bar hides, the safe-area bottom constraint must be inactive"
        )

        // 3. AutoFill bar arrives while the toast is already showing over the keyboard.
        browser.autoFillUI.shown = (UUID(), AutoFillOffer(id: 2, group: .address, frameSite: nil))
        browser.placeLowToast()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()

        let whenAutoFillReturns = Self.activeToastBottomTargets(toast: browser.tabsUI.toast, in: window)
        #expect(
            whenAutoFillReturns.contains { $0 === browser.view.safeAreaLayoutGuide },
            "when AutoFill bar returns while toast shows, toast moves back to safeAreaLayoutGuide"
        )
        #expect(
            !whenAutoFillReturns.contains { $0 is UIKeyboardLayoutGuide },
            "when AutoFill bar returns, keyboardLayoutGuide constraint must deactivate"
        )
    }

    // MARK: Helpers

    private static func makeTopBarHost() throws -> (browser: BrowserViewController, window: UIWindow) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        let browser = BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
        let window = UIWindow(frame: CGRect(origin: .zero, size: innerScreenSize))
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.makeKeyAndVisible()
        window.updateTraitsIfNeeded()
        browser.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        return (browser, window)
    }

    private static func tearDown(_ browser: BrowserViewController, in window: UIWindow) {
        browser.sheetUI.driver.stop()
        browser.tabsUI.toast.hide(animated: false)
        browser.pill.textField.resignFirstResponder()
        window.isHidden = true
        window.rootViewController = nil
    }

    /// Reads the root view's existing `UIKeyboardLayoutGuide` without triggering lazy creation.
    private static func rootKeyboardGuide(in view: UIView) -> UIKeyboardLayoutGuide? {
        view.layoutGuides.first { $0 is UIKeyboardLayoutGuide } as? UIKeyboardLayoutGuide
    }

    private static func constraints(referencing guide: UILayoutGuide, in list: [NSLayoutConstraint]) -> [NSLayoutConstraint] {
        list.filter { $0.firstItem === guide || $0.secondItem === guide }
    }

    /// Walks `root`'s view hierarchy and collects every active constraint referencing `guide`.
    private static func activeConstraints(referencing guide: UILayoutGuide, in root: UIView) -> [NSLayoutConstraint] {
        var found: [NSLayoutConstraint] = []
        var seen = Set<ObjectIdentifier>()
        func walk(_ view: UIView) {
            for constraint in view.constraints where constraint.isActive {
                guard constraint.firstItem === guide || constraint.secondItem === guide else { continue }
                if seen.insert(ObjectIdentifier(constraint)).inserted {
                    found.append(constraint)
                }
            }
            for subview in view.subviews {
                walk(subview)
            }
        }
        walk(root)
        return found
    }

    /// Active constraints in `root` referencing `guide`, excluding UIKit's own internal constraints
    /// that size or position `guide` within its owning view.
    private static func activeAppConstraints(referencing guide: UILayoutGuide, in root: UIView) -> [NSLayoutConstraint] {
        activeConstraints(referencing: guide, in: root).filter { !isInternalKeyboardGuideConstraint($0, for: guide) }
    }

    private static func isInternalKeyboardGuideConstraint(_ constraint: NSLayoutConstraint, for guide: UILayoutGuide) -> Bool {
        if let id = constraint.identifier, id.hasPrefix("UIKeyboardLayoutGuide") { return true }
        let other: AnyObject? = (constraint.firstItem === guide) ? constraint.secondItem : constraint.firstItem
        guard let other else { return true }
        if let owner = guide.owningView, other === owner { return true }
        if let otherGuide = other as? UILayoutGuide, otherGuide.owningView === guide.owningView {
            if let owner = guide.owningView, otherGuide === owner.safeAreaLayoutGuide { return true }
            if otherGuide.identifier.hasPrefix("UI") || otherGuide.identifier.hasPrefix("_UI") { return true }
        }
        return false
    }

    /// The items actively constraining `toast.bottomAnchor` anywhere in `root`.
    private static func activeToastBottomTargets(toast: UIView, in root: UIView) -> [AnyObject] {
        var targets: [AnyObject] = []
        func walk(_ view: UIView) {
            for constraint in view.constraints where constraint.isActive {
                if constraint.firstItem === toast, constraint.firstAttribute == .bottom,
                   let second = constraint.secondItem {
                    targets.append(second)
                } else if constraint.secondItem === toast, constraint.secondAttribute == .bottom,
                          let first = constraint.firstItem {
                    targets.append(first)
                }
            }
            for subview in view.subviews {
                walk(subview)
            }
        }
        walk(root)
        return targets
    }
}
#endif
