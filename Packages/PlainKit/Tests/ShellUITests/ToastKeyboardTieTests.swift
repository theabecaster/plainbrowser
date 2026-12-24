#if os(iOS)
import BrowserCore
import DesignSystem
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

    // MARK: AutoFill bar — keyboard guide ties live only while the bar shows

    @Test func hidingAutoFillBarReleasesKeyboardGuideConstraints() throws {
        let (browser, window) = try Self.makeTopBarHost()
        defer { Self.tearDown(browser, in: window) }

        #expect(browser.chromeOnTop, "Duo inner screen layout must have chrome on top")
        #expect(browser.duo.top.isPillOnTop, "top-bar constraints must be active")
        #expect(Self.rootKeyboardGuide(in: browser.view) == nil, "no keyboard guide before the bar shows")

        let tab = Tab(id: UUID(), openerID: nil, pool: browser.session.pool, restoring: nil)
        let suggestion = AutoFillBar.Suggestion(
            action: .address(UUID()), glyph: .address, title: "Home", detail: nil, accessibilityLabel: "Home"
        )

        // Show through the production path and bring the bar visible so the hide goes through `didHide`.
        browser.showAutoFillBar([suggestion], offer: AutoFillOffer(id: 1, group: .address, frameSite: nil), tab: tab)
        let bar = browser.autoFillUI.bar
        bar.show()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.autoFillUI.shown != nil)
        #expect(bar.isShowing)
        #expect(!bar.isHidden)

        let guide = try #require(
            Self.rootKeyboardGuide(in: browser.view),
            "showing the AutoFill bar needs the root view's keyboard guide"
        )
        func hasAutoFillTies(_ constraints: [NSLayoutConstraint]) -> Bool {
            let barTies = constraints.filter { $0.firstItem === bar || $0.secondItem === bar }
            return barTies.count == 2
                && Self.hasKeyboardTie(
                    from: bar, to: guide, relation: .lessThanOrEqual, priority: .required, constant: -Spacing.s, in: barTies
                )
                && Self.hasKeyboardTie(
                    from: bar, to: guide, relation: .equal, priority: .defaultHigh, constant: -Spacing.s, in: barTies
                )
        }

        let whileShowing = Self.activeAppConstraints(referencing: guide, in: window)
        #expect(
            hasAutoFillTies(whileShowing),
            "while showing, the AutoFill bar must have both exact keyboard guide ties: \(whileShowing)"
        )

        // An animated hide keeps the ties active while fading, and a re-show before completion keeps them.
        browser.hideAutoFillBar()
        if !bar.isHidden {
            let whileFading = Self.activeAppConstraints(referencing: guide, in: window)
            #expect(
                hasAutoFillTies(whileFading),
                "while fading out, the AutoFill bar must keep both exact keyboard guide ties: \(whileFading)"
            )
        }
        browser.showAutoFillBar([suggestion], offer: AutoFillOffer(id: 2, group: .address, frameSite: nil), tab: tab)
        bar.show()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        let afterReshow = Self.activeAppConstraints(referencing: guide, in: window)
        #expect(
            hasAutoFillTies(afterReshow),
            "re-showing the AutoFill bar before hide completion must keep both exact keyboard guide ties active: \(afterReshow)"
        )

        // Hide to completion through the production non-animated path, then lay out.
        browser.hideAutoFillBar(animated: false)
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.autoFillUI.shown == nil)
        #expect(!bar.isShowing)
        #expect(bar.isHidden)

        let afterHide = Self.activeAppConstraints(referencing: guide, in: window)
        #expect(
            afterHide.isEmpty,
            "after the AutoFill bar hides, no active app constraint may reference the root keyboard guide: \(afterHide)"
        )

        // While hidden and untied, the rest constraint keeps vertical layout unambiguous.
        let restConstraints = Self.activeBottomConstraints(for: bar, in: window)
        #expect(
            restConstraints.contains {
                $0.secondItem === browser.view.safeAreaLayoutGuide && $0.secondAttribute == .bottom
            },
            "while hidden, the AutoFill bar must keep its safe-area rest constraint: \(restConstraints)"
        )

        // Hiding before `bar.show()` ever runs (cancelled while awaiting keyboard settle) also unties.
        browser.showAutoFillBar([suggestion], offer: AutoFillOffer(id: 3, group: .address, frameSite: nil), tab: tab)
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        let beforeReveal = Self.activeAppConstraints(referencing: guide, in: window)
        #expect(
            hasAutoFillTies(beforeReveal),
            "showing the AutoFill bar must re-activate both exact keyboard guide ties: \(beforeReveal)"
        )
        browser.hideAutoFillBar()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(bar.isHidden)
        #expect(
            Self.activeAppConstraints(referencing: guide, in: window).isEmpty,
            "hiding the AutoFill bar before it becomes visible must still release its keyboard guide ties"
        )
    }

    // MARK: Hide Items bar — keyboard guide tie lives only while the bar shows

    @Test func hidingHideItemsBarReleasesKeyboardGuideConstraints() throws {
        let (browser, window) = try Self.makeTopBarHost()
        defer { Self.tearDown(browser, in: window) }

        #expect(browser.chromeOnTop, "Duo inner screen layout must have chrome on top")
        #expect(browser.duo.top.isPillOnTop, "top-bar constraints must be active")
        #expect(Self.rootKeyboardGuide(in: browser.view) == nil, "no keyboard guide before the bar shows")

        browser.showHideItemsBar()
        let bar = browser.hiddenItemsUI.bar
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.isShowingHideItemsBar)
        #expect(bar.isShowing)
        #expect(!bar.isHidden)

        let guide = try #require(
            Self.rootKeyboardGuide(in: browser.view),
            "showing the Hide Items bar needs the root view's keyboard guide"
        )
        func hasHideItemsTie(_ constraints: [NSLayoutConstraint]) -> Bool {
            let barTies = constraints.filter { $0.firstItem === bar || $0.secondItem === bar }
            return barTies.count == 1
                && Self.hasKeyboardTie(
                    from: bar, to: guide, relation: .equal, priority: .required, constant: -Spacing.s, in: barTies
                )
        }

        let whileShowing = Self.activeAppConstraints(referencing: guide, in: window)
        #expect(
            hasHideItemsTie(whileShowing),
            "while showing, the Hide Items bar must have its exact keyboard guide tie: \(whileShowing)"
        )

        // An animated hide keeps the tie active while fading, and a re-show before completion keeps it.
        browser.leaveHidingItems()
        if !bar.isHidden {
            let whileFading = Self.activeAppConstraints(referencing: guide, in: window)
            #expect(
                hasHideItemsTie(whileFading),
                "while fading out, the Hide Items bar must keep its exact keyboard guide tie: \(whileFading)"
            )
        }
        browser.showHideItemsBar()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(bar.isShowing)
        #expect(!bar.isHidden)
        let afterReshow = Self.activeAppConstraints(referencing: guide, in: window)
        #expect(
            hasHideItemsTie(afterReshow),
            "re-showing the Hide Items bar before hide completion must keep its exact keyboard guide tie active: \(afterReshow)"
        )

        // Hide to completion through the production non-animated path, then lay out.
        browser.leaveHidingItems(animated: false)
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(!browser.isShowingHideItemsBar)
        #expect(!bar.isShowing)
        #expect(bar.isHidden)

        let afterHide = Self.activeAppConstraints(referencing: guide, in: window)
        #expect(
            afterHide.isEmpty,
            "after the Hide Items bar hides, no active app constraint may reference the root keyboard guide: \(afterHide)"
        )

        // While hidden and untied, the rest constraint keeps vertical layout unambiguous.
        let restConstraints = Self.activeBottomConstraints(for: bar, in: window)
        #expect(
            restConstraints.contains {
                $0.secondItem === browser.view.safeAreaLayoutGuide && $0.secondAttribute == .bottom
            },
            "while hidden, the Hide Items bar must keep its safe-area rest constraint: \(restConstraints)"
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

        let toast = browser.tabsUI.toast
        let tab = Tab(id: UUID(), openerID: nil, pool: browser.session.pool, restoring: nil)
        let suggestion = AutoFillBar.Suggestion(
            action: .address(UUID()), glyph: .address, title: "Home", detail: nil, accessibilityLabel: "Home"
        )

        // 1. AutoFill bar already showing when a toast appears: toast pins to safeAreaLayoutGuide.bottom.
        browser.showAutoFillBar([suggestion], offer: AutoFillOffer(id: 1, group: .address, frameSite: nil), tab: tab)
        toast.show("Saved to AutoFill")
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.autoFillUI.shown != nil)
        #expect(toast.isShowing)

        let whileAutoFillUp = Self.activeToastBottomConstraints(toast: toast, in: window)
        #expect(
            whileAutoFillUp.contains {
                $0.firstItem === toast && $0.firstAttribute == .bottom
                    && $0.secondItem === browser.view.safeAreaLayoutGuide && $0.secondAttribute == .bottom
            },
            "with AutoFill bar up, toast.bottom must pin to safeAreaLayoutGuide.bottom: \(whileAutoFillUp)"
        )
        #expect(
            !whileAutoFillUp.contains { $0.secondItem is UIKeyboardLayoutGuide },
            "with AutoFill bar up, toast.bottom must not pin to keyboardLayoutGuide: \(whileAutoFillUp)"
        )
        if let guide = Self.rootKeyboardGuide(in: browser.view) {
            #expect(
                !Self.activeAppConstraints(referencing: guide, in: window).contains {
                    $0.firstItem === toast || $0.secondItem === toast
                },
                "with AutoFill bar up, no active constraint may tie toast to keyboardLayoutGuide"
            )
        }

        // 2. AutoFill bar leaves while the toast is still showing: toast moves back over keyboard.
        browser.hideAutoFillBar()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.autoFillUI.shown == nil)
        #expect(toast.isShowing)

        let keyboardGuide = try #require(Self.rootKeyboardGuide(in: browser.view))
        let afterAutoFillGone = Self.activeToastBottomConstraints(toast: toast, in: window)
        #expect(
            afterAutoFillGone.contains {
                $0.firstItem === toast && $0.firstAttribute == .bottom
                    && $0.secondItem === keyboardGuide && $0.secondAttribute == .top
            },
            "once AutoFill bar hides while toast shows, toast.bottom must pin to keyboardLayoutGuide.top: \(afterAutoFillGone)"
        )
        #expect(
            !afterAutoFillGone.contains { $0.secondItem === browser.view.safeAreaLayoutGuide },
            "once AutoFill bar hides, the safe-area bottom constraint must be inactive: \(afterAutoFillGone)"
        )

        // 3. AutoFill bar arrives while the toast is already showing over the keyboard.
        browser.showAutoFillBar([suggestion], offer: AutoFillOffer(id: 2, group: .address, frameSite: nil), tab: tab)
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.autoFillUI.shown != nil)
        #expect(toast.isShowing)

        let whenAutoFillReturns = Self.activeToastBottomConstraints(toast: toast, in: window)
        #expect(
            whenAutoFillReturns.contains {
                $0.firstItem === toast && $0.firstAttribute == .bottom
                    && $0.secondItem === browser.view.safeAreaLayoutGuide && $0.secondAttribute == .bottom
            },
            "when AutoFill bar returns while toast shows, toast.bottom moves back to safeAreaLayoutGuide.bottom: \(whenAutoFillReturns)"
        )
        #expect(
            !whenAutoFillReturns.contains { $0.secondItem is UIKeyboardLayoutGuide },
            "when AutoFill bar returns, keyboardLayoutGuide constraint must deactivate: \(whenAutoFillReturns)"
        )
        #expect(
            !Self.activeAppConstraints(referencing: keyboardGuide, in: window).contains {
                $0.firstItem === toast || $0.secondItem === toast
            },
            "when AutoFill bar returns, no active constraint may tie toast to keyboardLayoutGuide"
        )
    }

    // MARK: Regression — Address field text stays vertically centered after focus under a top bar

    @Test func addressFieldTextIsCenteredAfterFocusUnderTopBar() throws {
        let (browser, window) = try Self.makeTopBarHost()
        defer { Self.tearDown(browser, in: window) }

        #expect(browser.chromeOnTop, "top-bar layout must have chrome on top")
        #expect(browser.duo.top.isPillOnTop, "top-bar constraints must be active")

        let field = browser.pill.textField
        let focused = field.isFirstResponder || browser.pill.beginEditing()
        #expect(focused, "the address field must take focus")

        window.layoutIfNeeded()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        field.setNeedsLayout()
        field.layoutIfNeeded()

        var fragment = Self.findLayoutFragmentView(in: field)
        if fragment.map({ $0.convert($0.bounds, to: field).isEmpty }) ?? true {
            field.insertText("a")
            window.layoutIfNeeded()
            browser.view.setNeedsLayout()
            browser.view.layoutIfNeeded()
            field.setNeedsLayout()
            field.layoutIfNeeded()
            fragment = Self.findLayoutFragmentView(in: field)
        }

        let fragmentView = try #require(
            fragment,
            "focused address field must host a _UITextLayoutFragmentView"
        )
        let fragmentFrame = fragmentView.convert(fragmentView.bounds, to: field)
        #expect(!fragmentFrame.isEmpty, "layout fragment frame must be non-empty: \(fragmentFrame)")
        #expect(!field.bounds.isEmpty, "address field bounds must be non-empty: \(field.bounds)")
        #expect(
            abs(fragmentFrame.midY - field.bounds.midY) <= 1.5,
            "address field text must be vertically centered: frag=\(fragmentFrame) field=\(field.bounds)"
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
        browser.hideAutoFillBar(animated: false)
        if browser.isShowingHideItemsBar { browser.leaveHidingItems(animated: false) }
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

    /// Whether `constraints` contains one active `item.bottom <relation> guide.top + constant`
    /// tie with `priority`.
    private static func hasKeyboardTie(
        from item: UIView,
        to guide: UILayoutGuide,
        relation: NSLayoutConstraint.Relation,
        priority: UILayoutPriority,
        constant: CGFloat,
        in constraints: [NSLayoutConstraint]
    ) -> Bool {
        constraints.filter {
            $0.isActive
                && $0.firstItem === item
                && $0.firstAttribute == .bottom
                && $0.secondItem === guide
                && $0.secondAttribute == .top
                && $0.relation == relation
                && $0.priority == priority
                && $0.constant == constant
        }.count == 1
    }

    private static func isInternalKeyboardGuideConstraint(_ constraint: NSLayoutConstraint, for guide: UILayoutGuide) -> Bool {
        // UIKit ties a view's keyboard guide to the window's; those are not the app's ties.
        if let id = constraint.identifier,
           id.hasPrefix("UIKeyboardLayoutGuide") || id.hasPrefix("UIViewKeyboardLayoutGuide") {
            return true
        }
        let other: AnyObject? = (constraint.firstItem === guide) ? constraint.secondItem : constraint.firstItem
        guard let other else { return true }
        if other is UIKeyboardLayoutGuide { return true }
        if let owner = guide.owningView, other === owner { return true }
        if let otherGuide = other as? UILayoutGuide, otherGuide.owningView === guide.owningView {
            if let owner = guide.owningView, otherGuide === owner.safeAreaLayoutGuide { return true }
            if otherGuide.identifier.hasPrefix("UI") || otherGuide.identifier.hasPrefix("_UI") { return true }
        }
        return false
    }

    /// Active constraints in `root` with `firstItem === toast` and `firstAttribute == .bottom`.
    private static func activeToastBottomConstraints(toast: UIView, in root: UIView) -> [NSLayoutConstraint] {
        activeBottomConstraints(for: toast, in: root)
    }

    /// Active constraints in `root` with `firstItem === target` and `firstAttribute == .bottom`.
    private static func activeBottomConstraints(for target: UIView, in root: UIView) -> [NSLayoutConstraint] {
        var found: [NSLayoutConstraint] = []
        var seen = Set<ObjectIdentifier>()
        func walk(_ view: UIView) {
            for constraint in view.constraints where constraint.isActive {
                guard constraint.firstItem === target, constraint.firstAttribute == .bottom else { continue }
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

    /// Walks `root`'s visible subviews breadth-first for the field editor's `_UITextLayoutFragmentView`.
    private static func findLayoutFragmentView(in root: UIView) -> UIView? {
        var queue = root.subviews.filter { !$0.isHidden }
        var index = 0
        while index < queue.count {
            let view = queue[index]
            index += 1
            if String(describing: type(of: view)).contains("LayoutFragment") {
                return view
            }
            for child in view.subviews where !child.isHidden {
                queue.append(child)
            }
        }
        return nil
    }
}
#endif
