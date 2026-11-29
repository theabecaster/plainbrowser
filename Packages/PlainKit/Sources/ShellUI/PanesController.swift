#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// One page pane: a clip view holding the container the pool attaches a tab's web view to, and
/// the veil a split lays over the pane that is not focused.
final class PaneSlot: UIViewController {
    /// Clips the page and the bar swipe's neighbour to the pane.
    let clip = UIView()
    /// Where the pool puts the tab's web view (`WebViewPool.attach(_:to:)`).
    let container = UIView()
    /// A split's cue for which pane the bar acts on: the pane that is not focused dims a little
    /// (owner, 2026-11-29: "just dim a little bit, too much will defeat the purpose of the
    /// feature"; Ghostty's unfocused split). A dark veil over the page, inside the clip, never
    /// alpha on the web view: the page keeps drawing as it is and nothing is composited through it.
    /// It takes no touches (a tap on the dim pane focuses it) and is not an accessibility element.
    private let veil = UIView()
    /// A hairline in the accent around the focused pane, only under Increase Contrast or Reduce
    /// Transparency, where a faint dim alone may not be seen (the blue box it replaces elsewhere).
    private let ring = UIView()
    /// A touch went down in the pane: it becomes the focused one. `onControl`: it landed on
    /// something that handles it itself (a button, the spinnable mark).
    var onTouch: (@MainActor @Sendable (_ onControl: Bool) -> Void)?

    /// Splits draw panes as rounded cards with a gutter; a single pane fills its area.
    private var isSplit = false
    private var isFocused = false
    private var clipInsets: [NSLayoutConstraint] = []
    private var ringTop: NSLayoutConstraint!

    override func loadView() {
        let root = TouchReportingView()
        root.onTouchDown = { [weak self] onControl in self?.onTouch?(onControl) }
        root.backgroundColor = .clear
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        clip.clipsToBounds = true
        clip.layer.cornerCurve = .continuous
        container.clipsToBounds = true
        for subview in [clip, container, veil, ring] {
            subview.translatesAutoresizingMaskIntoConstraints = false
        }
        view.addSubview(clip)
        clip.addSubview(container)
        // Over the page, inside the clip: it takes the card's rounded corners with it.
        clip.addSubview(veil)
        veil.isUserInteractionEnabled = false
        veil.isAccessibilityElement = false
        veil.backgroundColor = .black
        veil.alpha = 0
        view.addSubview(ring)
        ring.isUserInteractionEnabled = false
        ring.layer.cornerCurve = .continuous
        ring.layer.borderWidth = CGFloat(FixedChoices.paneFocusHairline)
        ring.alpha = 0
        clipInsets = [
            clip.topAnchor.constraint(equalTo: view.topAnchor),
            clip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
        ]
        ringTop = ring.topAnchor.constraint(equalTo: clip.topAnchor)
        NSLayoutConstraint.activate(clipInsets + [ringTop,
            container.topAnchor.constraint(equalTo: clip.topAnchor),
            container.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
            ring.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            ring.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            ring.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
            veil.topAnchor.constraint(equalTo: clip.topAnchor),
            veil.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            veil.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            veil.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
        ])
        resolveRingColor()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (slot: PaneSlot, _) in
            slot.resolveRingColor()
            slot.applyFocusLook(animated: false)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(reduceTransparencyChanged), name: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil
        )
    }

    @objc private func reduceTransparencyChanged() {
        applyFocusLook(animated: false)
    }

    /// The focus cue for the pane's state now: the veil over the pane that is not focused, at the
    /// strength for the appearance; the hairline on the focused one where the system asks for
    /// more contrast (`FixedChoices.paneUnfocusedDim` and its neighbours). A change of focus eases
    /// over `FixedChoices.paneFocusFade`; no haptic.
    private func applyFocusLook(animated: Bool) {
        let needsContrast = traitCollection.accessibilityContrast == .high || UIAccessibility.isReduceTransparencyEnabled
        let dark = traitCollection.userInterfaceStyle == .dark
        var dim: CGFloat = 0
        if isSplit, !isFocused {
            dim = CGFloat(needsContrast ? FixedChoices.paneUnfocusedDimHighContrast
                : (dark ? FixedChoices.paneUnfocusedDimDark : FixedChoices.paneUnfocusedDim))
        }
        let ringAlpha: CGFloat = isSplit && isFocused && needsContrast ? 1 : 0
        // Outside a split nothing fades: a fade to clear still running when the split closed (a
        // fold just after a tap) ends now, so a lone page is never left dim for its last frames.
        if !isSplit {
            veil.layer.removeAnimation(forKey: "opacity")
            ring.layer.removeAnimation(forKey: "opacity")
        }
        // The same look again (the browser refreshes the panes several times per change): a fade
        // on its way there keeps running.
        guard veil.alpha != dim || ring.alpha != ringAlpha else { return }
        let changes = { [veil, ring] in
            veil.alpha = dim
            ring.alpha = ringAlpha
        }
        guard animated, view.window != nil else {
            // Another look at once (a split opening or closing, a trait change): a fade still
            // running from a change of focus ends here, or the pane left alone would go on fading.
            veil.layer.removeAnimation(forKey: "opacity")
            ring.layer.removeAnimation(forKey: "opacity")
            return UIView.performWithoutAnimation(changes)
        }
        UIView.animate(
            withDuration: FixedChoices.paneFocusFade, delay: 0,
            options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction], animations: changes
        )
    }

    /// The hairline starts under a top bar (the Duo's inner screen): the bar is both panes', so
    /// it marks only the page it acts on.
    func setRingTopInset(_ inset: CGFloat) {
        loadViewIfNeeded()
        if ringTop.constant != inset { ringTop.constant = inset }
    }

    private func resolveRingColor() {
        ring.layer.borderColor = Palette.accentOnGlass.resolvedColor(with: traitCollection).cgColor
    }

    /// Split look (gutter, rounded corners, the other pane dimmed) or the plain full pane.
    /// `edges` says which sides face the other pane, so only those get the gutter.
    func setSplit(_ split: Bool, focused: Bool, gutterOnLeading: Bool, gutterOnTrailing: Bool) {
        loadViewIfNeeded()
        // Only a change of focus within a split eases; a split opening or closing is set at once.
        let focusMoved = isSplit && split && isFocused != focused
        isSplit = split
        isFocused = focused
        let half = split ? PaneMetrics.gutter / 2 : 0
        clipInsets[1].constant = gutterOnLeading ? half : 0
        clipInsets[2].constant = gutterOnTrailing ? half : 0
        // A split pane's corners are concentric with the display's: the outer bottom corners,
        // which meet the screen's own round corners, take the display's radius, so the card (and
        // the hairline under Increase Contrast) follows the glass edge of the screen instead of
        // being cut by it (owner, 2026-11-28; docs/ui-reference.md, "Corners"); the rest, away
        // from any display corner, stay at `Radius.large`. UIKit resolves each corner on layout,
        // per device.
        let corners: UICornerConfiguration = split
            ? .corners(radius: .containerConcentric(minimum: Radius.large)) : .corners(radius: .fixed(0))
        clip.cornerConfiguration = corners
        ring.cornerConfiguration = corners
        applyFocusLook(animated: focusMoved)
    }
}

/// The split's look. Fixed visual values; the split rules themselves live in `FixedChoices`.
enum PaneMetrics {
    /// Between two panes, so the rounded corners read as two pages.
    static let gutter: CGFloat = 6
}

/// A view that reports each touch that lands in it (or in its subviews) before the touch is
/// delivered, without taking part in gesture recognition: the page keeps every gesture.
final class TouchReportingView: UIView {
    /// `onControl`: the touch landed on a control or a view with its own gestures (the start
    /// screen's buttons, the spinnable mark), which handles it.
    var onTouchDown: (@MainActor @Sendable (_ onControl: Bool) -> Void)?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if let hit, event?.type == .touches, let onTouchDown {
            let onControl = Self.handlesTouches(hit, below: self)
            // Hit testing may run more than once per touch, and must not change the hierarchy:
            // report after it.
            DispatchQueue.main.async { onTouchDown(onControl) }
        }
        return hit
    }

    /// Whether `view`, or a view between it and `root`, is a control or has gestures of its own.
    private static func handlesTouches(_ view: UIView, below root: UIView) -> Bool {
        var current: UIView? = view
        while let candidate = current, candidate !== root {
            if candidate is UIControl || candidate.gestureRecognizers?.contains(where: \.isEnabled) == true { return true }
            current = candidate.superview
        }
        return false
    }
}

/// Two panes side by side at a set split: the first `primaryWidth` wide from the leading edge, the
/// second taking the rest. Frames only, so it lays them out the same in any window shape.
private final class PairHost: UIViewController {
    var primaryWidth: CGFloat = 0 {
        didSet { if primaryWidth != oldValue { view.setNeedsLayout() } }
    }
    /// The first pane, then the second.
    var panes: [UIViewController] = []

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard panes.count == 2 else { return }
        let bounds = view.bounds
        let width = min(max(0, primaryWidth), bounds.width)
        panes[0].view.frame = CGRect(x: bounds.minX, y: bounds.minY, width: width, height: bounds.height)
        panes[1].view.frame = CGRect(x: bounds.minX + width, y: bounds.minY, width: bounds.width - width, height: bounds.height)
    }
}

/// The page panes. A flat split's two panes sit side by side in a plain host at the width the
/// layout decided (on the crease on the Duo, halves on iPad). A partly folded split's live in a
/// `UIArrangementViewController` (`.split`, horizontal axis), which places them on either side of
/// the crease. A lone pane lives in a plain container that fills the area: the arrangement never
/// lets a view cross an active fold (it shrinks it to one side, or hides it), and a single page
/// keeps spanning the screen in book pose (docs/plan.md, section 6).
///
/// The arrangement is only for the fold: in a portrait-shaped area (the iPad in portrait, 1032 by
/// 1376 pt) it shows the primary view alone, filling the area, and hides the secondary, whatever
/// widths it is given (docs/research/notes.md).
///
/// Slot `i` always shows the window's pane `i`. Where only one pane can show (the outer screen,
/// inner portrait), the focused pane's slot shows alone, so its web view keeps its parent (the
/// slot's container) through a fold; only the slot moves between the hosts.
final class PanesController {
    let arrangement = UIArrangementViewController()
    /// Holds a flat split's two panes.
    private let pair = PairHost()
    /// Holds a lone pane, filling `view`.
    private let single = UIViewController()
    let slots = [PaneSlot(), PaneSlot()]
    /// Which slots are on screen, in arrangement order.
    private(set) var shown: [Int] = []
    private var primaryWidth: CGFloat?
    /// The panes' area, laid out by the browser.
    let view = UIView()

    func install(in parent: UIViewController) {
        view.backgroundColor = .clear
        for host in [arrangement, pair, single] {
            parent.addChild(host)
            host.view.frame = view.bounds
            host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.view.backgroundColor = .clear
            view.addSubview(host.view)
            host.didMove(toParent: parent)
        }
    }

    /// Shows `slotsToShow` (one or two slot indices), a split's primary `primaryWidth` wide, side
    /// by side (nil: partly folded, the arrangement places them beside the fold). Does nothing
    /// when nothing changed.
    func show(_ slotsToShow: [Int], primaryWidth: CGFloat?) {
        guard slotsToShow != shown || (slotsToShow.count == 2 && primaryWidth != self.primaryWidth) else { return }
        let previous = shown
        let wasArranged = previous.count == 2 && self.primaryWidth == nil
        shown = slotsToShow
        self.primaryWidth = primaryWidth
        let order = slotsToShow.map { slots[$0] }

        // Out of the arrangement unless it keeps the same two panes (a partly folded split).
        let staysArranged = wasArranged && slotsToShow.count == 2 && primaryWidth == nil && previous == slotsToShow
        if wasArranged, !staysArranged {
            arrangement.setViewController(nil, for: .secondary)
            arrangement.setViewController(nil, for: .primary)
        }

        guard slotsToShow.count == 2 else {
            // Alone: into the full-size container.
            let slot = order[0]
            if slot.parent !== single {
                for other in slots where other.parent === single || other.parent === pair { remove(other) }
                pair.panes = []
                single.addChild(slot)
                slot.view.frame = single.view.bounds
                slot.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                single.view.addSubview(slot.view)
                slot.didMove(toParent: single)
            }
            reveal(single)
            return
        }

        if let primaryWidth {
            // Flat: side by side at the layout's width.
            if pair.panes.map({ ObjectIdentifier($0) }) != order.map({ ObjectIdentifier($0) }) {
                for slot in slots where slot.parent === single || slot.parent === pair { remove(slot) }
                for slot in order {
                    pair.addChild(slot)
                    slot.view.autoresizingMask = []
                    pair.view.addSubview(slot.view)
                    slot.didMove(toParent: pair)
                }
                pair.panes = order
            }
            pair.primaryWidth = primaryWidth
            pair.view.setNeedsLayout()
            reveal(pair)
            return
        }

        // Partly folded: the arrangement puts one pane on each side of the crease.
        var arrangementValue = UISplitArrangement.split.axes(.horizontal)
        var primary = arrangementValue.defaultViewProperties
        var secondary = arrangementValue.defaultViewProperties
        primary.width.preferred = .fractional(0.5)
        secondary.width.preferred = .fractional(0.5)
        arrangementValue.setViewProperties(primary, for: .primary)
        arrangementValue.setViewProperties(secondary, for: .secondary)
        if !staysArranged {
            for slot in slots where slot.parent === single || slot.parent === pair { remove(slot) }
            pair.panes = []
            arrangement.setViewController(order[0], for: .primary)
            arrangement.setViewController(order[1], for: .secondary)
        }
        arrangement.updateArrangement(arrangementValue, animated: false)
        reveal(arrangement)
    }

    /// Shows `host` and hides the other two.
    private func reveal(_ host: UIViewController) {
        for other in [arrangement, pair, single] { other.view.isHidden = other !== host }
    }

    private func remove(_ slot: PaneSlot) {
        slot.willMove(toParent: nil)
        slot.view.removeFromSuperview()
        slot.removeFromParent()
    }
}
#endif
