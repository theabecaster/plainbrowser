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
/// Drawn on the bar's own ground (the soft paper glow the capsules sit on, `ChromeScrim`), never
/// bare over the page, so it reads over any page, dark ones too. One drawing, no glass of its own.
final class BarGrabber: UIView {
    /// Moves with the bar's collapse and the switcher's progress (transform and alpha only).
    let body = UIView()
    /// What VoiceOver reads and what the tabs menu and its confirmations come from: "Tabs", the
    /// tab count as its value, identifier "tabs" as the button had. It takes no touch itself.
    let menuButton = GrabberButton()
    private let scrim = ChromeScrim(
        feather: FixedChoices.chromeGlowFeather, inset: FixedChoices.chromeGlowInset, opacity: FixedChoices.chromeGlowOpacity
    )
    private let capsule = UIView()
    private var isPrivate = false

    static var capsuleSize: CGSize {
        CGSize(width: FixedChoices.phoneBarGrabberWidth, height: FixedChoices.phoneBarGrabberHeight)
    }

    /// The ground under the capsule: the capsule and a margin, a capsule itself.
    static var groundSize: CGSize {
        CGSize(width: capsuleSize.width + 2 * Spacing.s, height: capsuleSize.height + 2 * Spacing.xs)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        // The shell's zone takes the touches: this view never stands between a finger and the page.
        isUserInteractionEnabled = false
        body.frame = bounds
        body.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(body)
        scrim.frame = body.bounds
        scrim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        body.addSubview(scrim)
        capsule.layer.cornerRadius = Self.capsuleSize.height / 2
        capsule.layer.cornerCurve = .continuous
        body.addSubview(capsule)
        menuButton.frame = body.bounds
        menuButton.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        body.addSubview(menuButton)
        applyLook()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = Self.capsuleSize
        // Centred in the band: the pill's top edge is under it, the page above.
        capsule.frame = CGRect(
            x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height
        )
        let ground = Self.groundSize
        scrim.shapes = [CGRect(
            x: (bounds.width - ground.width) / 2, y: (bounds.height - ground.height) / 2, width: ground.width, height: ground.height
        )]
    }

    /// Paper, or Night while a private tab is on screen (as the capsules' glass and glow).
    func setPrivate(_ isPrivate: Bool) {
        guard isPrivate != self.isPrivate else { return }
        self.isPrivate = isPrivate
        applyLook()
    }

    private func applyLook() {
        scrim.isPrivate = isPrivate
        // The sheet grabber's quiet ink by day; the private glyph's dimmed light on Night.
        capsule.backgroundColor = isPrivate ? Palette.privateGlyphDimmed : Palette.sheetGrabber
        overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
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
