#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The phone bar's grabber: the tabs slot's face on the phone bar (`ControlRules.tabsSlotIsGrabber`;
/// owner, 2026-12-11). A short capsule centred on the band above the pill, the system sheet
/// grabber's form, the universal sign that a surface pulls up: the bar pulls up into the switcher.
///
/// It only draws. Its touches are the shell's (`GrabberZone`, on the root view): a tap or a swipe
/// up in the band opens the switcher, a hold opens the tabs menu, and a drag down or sideways stays
/// the page's scroll. So the view never takes a touch from the page, and the band is inside the
/// page's expanded inset (`ChromeGeometry.topBand`): it covers no live page at rest.
///
/// One capsule and nothing behind it (lead, 2026-12-11): it belongs to the page's edge, not to
/// the bar's glass, so it is the same on the regular and the private bar. It reads on any page by
/// its own ink (`Palette.barGrabber`, edged with `Palette.barGrabberEdge`), as the home indicator
/// does. One drawing, no glass of its own.
final class BarGrabber: UIView {
    /// Moves with the bar's collapse and the switcher's progress (transform and alpha only).
    let body = UIView()
    /// What VoiceOver reads and what the tabs menu and its confirmations come from: "Tabs", the
    /// tab count as its value, identifier "tabs" as the button had. It takes no touch itself.
    let menuButton = GrabberButton()
    private let capsule = UIView()

    static var capsuleSize: CGSize {
        CGSize(width: FixedChoices.phoneBarGrabberWidth, height: FixedChoices.phoneBarGrabberHeight)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        // The shell's zone takes the touches: this view never stands between a finger and the page.
        isUserInteractionEnabled = false
        body.frame = bounds
        body.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(body)
        capsule.layer.cornerRadius = Self.capsuleSize.height / 2
        capsule.layer.cornerCurve = .continuous
        capsule.backgroundColor = Palette.barGrabber
        capsule.layer.borderWidth = 0.5
        capsule.layer.borderColor = Palette.barGrabberEdge.cgColor
        body.addSubview(capsule)
        menuButton.frame = body.bounds
        menuButton.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        body.addSubview(menuButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = Self.capsuleSize
        // Above the pill's top edge (the band's bottom) by `phoneBarGrabberGap`, the page above.
        capsule.frame = CGRect(
            x: (bounds.width - size.width) / 2,
            y: bounds.height - CGFloat(FixedChoices.phoneBarGrabberGap) - size.height,
            width: size.width, height: size.height
        )
    }
}

/// The grabber's accessible face and the tabs menu's anchor. Invisible: the grabber draws. A hold
/// in the zone presents its menu (`showsMenuAsPrimaryAction`, `performPrimaryAction`); VoiceOver's
/// activate opens the switcher, and the menu's items are its custom actions.
final class GrabberButton: UIButton {
    /// VoiceOver's double tap: the switcher.
    var onActivate: () -> Void = {}
    /// The tabs menu's items as VoiceOver actions, built when VoiceOver asks (the menu is built
    /// when it opens, too).
    var menuActions: () -> [UIAccessibilityCustomAction] = { [] }

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsMenuAsPrimaryAction = true
        // The same top-to-bottom order as the Tabs button's menu: Close Tab last, on its own.
        preferredMenuElementOrder = .fixed
        isAccessibilityElement = true
        accessibilityLabel = PageButton.tabs.title
        accessibilityIdentifier = PageButton.tabs.identifier
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityActivate() -> Bool {
        onActivate()
        return true
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get { menuActions() }
        set { _ = newValue }
    }
}

/// The grabber's touch zone: the band above the phone bar's pill, inside the page's expanded inset
/// (lead, 2026-12-11). Its recognizers sit on the browser's root view and take only touches that
/// start in the zone, so the page keeps every other touch:
/// - a tap opens the switcher, a hold opens the tabs menu (the page's own taps and holds wait for
///   them to fail, in the zone only);
/// - a pan up is the swipe up (`TabSwipe`), and the page's scroll waits for it to fail; a pan down
///   or sideways never begins, so the page scrolls as it would anywhere else.
@MainActor
final class GrabberZone: NSObject, UIGestureRecognizerDelegate {
    weak var browser: BrowserViewController?
    let tap = UITapGestureRecognizer()
    let hold = UILongPressGestureRecognizer()
    let pan = UIPanGestureRecognizer()
    /// Watches the zone's finger for the swipe up's first points (`TabSwipe.preLift`).
    let touches = BarTouchTracker()

    func install(on view: UIView, browser: BrowserViewController) {
        self.browser = browser
        tap.addTarget(self, action: #selector(tapped))
        hold.addTarget(self, action: #selector(held(_:)))
        pan.addTarget(browser.tabsUI.swipe, action: #selector(TabSwipe.panned(_:)))
        pan.maximumNumberOfTouches = 1
        for recognizer in [tap, hold, pan] as [UIGestureRecognizer] {
            recognizer.delegate = self
            view.addGestureRecognizer(recognizer)
        }
        touches.accepts = { [weak self] touch in self?.contains(touch) ?? false }
        touches.onDown = { [weak browser] in browser?.tabsUI.swipe.barTouchDown($0) }
        touches.onMove = { [weak browser] in browser?.tabsUI.swipe.barTouchMoved($0) }
        touches.onLift = { [weak browser] in browser?.tabsUI.swipe.barTouchesEnded() }
        view.addGestureRecognizer(touches)
    }

    private func contains(_ touch: UITouch) -> Bool {
        guard let browser, let view = browser.view else { return false }
        return browser.grabberZone(in: view).contains(touch.location(in: view))
    }

    @objc private func tapped() {
        browser?.grabberTapped(source: "grabber")
    }

    @objc private func held(_ hold: UILongPressGestureRecognizer) {
        guard hold.state == .began else { return }
        browser?.grabberHeld()
    }

    // MARK: Delegate

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        contains(touch)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let browser else { return false }
        guard gestureRecognizer === pan else { return true }
        // Up only: down and sideways are the page's scroll, and the bar's sideways swipe belongs
        // to the pill. The swipe's own checks follow (`TabSwipe.panned`).
        let velocity = pan.velocity(in: pan.view)
        return velocity.y < 0 && abs(velocity.y) > abs(velocity.x) && browser.acceptsBarGestures && !browser.tabsUI.swipe.isActive
    }

    /// In the zone the page's taps and holds wait for the grabber's, and its scroll for the swipe
    /// up. Only for touches that start in the zone: outside it these recognizers take no touch,
    /// so nothing waits.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        guard let browser, let view = other.view, view.isDescendant(of: browser.panes.view) else { return false }
        let isPan = other is UIPanGestureRecognizer
        return gestureRecognizer === pan ? isPan : !isPan
    }
}
#endif
