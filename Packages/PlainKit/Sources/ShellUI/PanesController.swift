#if canImport(UIKit)
import BrowserCore
import DesignSystem
import TabGalleryUI
import UIKit

/// One page pane: a clip view holding the container the pool attaches a tab's web view to.
final class PaneSlot: UIViewController {
    let clip = UIView()
    let container = UIView()
    /// A split's cue for which pane the bar acts on: a faint dark veil over the one that is not focused, never alpha on the web
    /// view, so nothing is composited through it. It takes no touches.
    private let veil = UIView()
    /// A hairline around the focused pane, only under Increase Contrast or Reduce Transparency, where a faint dim may not be
    /// seen.
    private let ring = UIView()
    /// The gutter's part behind the top bar, in the page's own background, so behind the bar's glass the two pages read as one
    /// surface.
    private let gutterCap = UIView()
    /// The pane's dim over the cap.
    private let capVeil = UIView()
    /// The top bar's bottom, from the pane's top: the cap's height (0: no bar over the panes).
    private var capHeight: CGFloat = 0
    /// A touch went down in the pane. `onControl`: it landed on something that handles it itself.
    var onTouch: (@MainActor @Sendable (_ onControl: Bool) -> Void)?
    /// The container has a new size. Called in the layout pass that resized it, before WebKit hears of the frame.
    var onContainerResize: (@MainActor () -> Void)?
    private var containerSize: CGSize = .zero

    private var isSplit = false
    private var isFocused = false
    private var clipInsets: [NSLayoutConstraint] = []
    private var ringTop: NSLayoutConstraint!
    private var gutterOnLeading = false
    private var gutterOnTrailing = false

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
        gutterCap.isUserInteractionEnabled = false
        gutterCap.isHidden = true
        capVeil.backgroundColor = .black
        capVeil.alpha = 0
        capVeil.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        gutterCap.addSubview(capVeil)
        view.addSubview(gutterCap)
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

    private func applyFocusLook(animated: Bool) {
        let needsContrast = traitCollection.accessibilityContrast == .high || UIAccessibility.isReduceTransparencyEnabled
        let dark = traitCollection.userInterfaceStyle == .dark
        var dim: CGFloat = 0
        if isSplit, !isFocused {
            dim = CGFloat(needsContrast ? FixedChoices.paneUnfocusedDimHighContrast
                : (dark ? FixedChoices.paneUnfocusedDimDark : FixedChoices.paneUnfocusedDim))
        }
        let ringAlpha: CGFloat = isSplit && isFocused && needsContrast ? 1 : 0
        // Outside a split nothing fades: a fade still running when the split closed ends now, so a lone page is never
        // left dim.
        if !isSplit {
            veil.layer.removeAnimation(forKey: "opacity")
            capVeil.layer.removeAnimation(forKey: "opacity")
            ring.layer.removeAnimation(forKey: "opacity")
        }
        // The same look again: a fade on its way there keeps running.
        guard veil.alpha != dim || ring.alpha != ringAlpha else { return }
        let changes = { [veil, ring, capVeil] in
            veil.alpha = dim
            capVeil.alpha = dim
            ring.alpha = ringAlpha
        }
        guard animated, view.window != nil else {
            // A fade still running from a change of focus would leave the pane fading.
            veil.layer.removeAnimation(forKey: "opacity")
            capVeil.layer.removeAnimation(forKey: "opacity")
            ring.layer.removeAnimation(forKey: "opacity")
            return UIView.performWithoutAnimation(changes)
        }
        UIView.animate(
            withDuration: FixedChoices.paneFocusFade, delay: 0,
            options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction], animations: changes
        )
    }

    /// The hairline starts under a top bar: the bar is both panes'.
    func setRingTopInset(_ inset: CGFloat) {
        loadViewIfNeeded()
        if ringTop.constant != inset { ringTop.constant = inset }
    }

    /// The top bar's bottom edge, from the pane's top (0 without one): the gutter starts there.
    func setGutterTop(_ top: CGFloat) {
        loadViewIfNeeded()
        guard capHeight != top else { return }
        // The corners depend only on whether there is a cap: a moving bar changes the frames alone.
        let cornersChange = (capHeight > 0) != (top > 0)
        capHeight = top
        if cornersChange { applyCorners() }
        updateGutterCap()
    }

    /// The page's own background, for the gutter's part behind the top bar. nil: paper.
    func setPageBackground(_ color: UIColor?) {
        loadViewIfNeeded()
        gutterCap.backgroundColor = color
        updateGutterCap()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateGutterCap()
        // The container's frame comes from the clip's layout, which follows this one.
        clip.layoutIfNeeded()
        let size = container.bounds.size
        guard size != containerSize else { return }
        containerSize = size
        onContainerResize?()
    }

    private func updateGutterCap() {
        let half = PaneMetrics.gutter / 2
        let height = capHeight
        let shows = isSplit && height > 0 && gutterCap.backgroundColor != nil && (gutterOnLeading || gutterOnTrailing)
        if gutterCap.isHidden == shows { gutterCap.isHidden = !shows }
        guard shows else { return }
        let onLeft = gutterOnLeading != (view.effectiveUserInterfaceLayoutDirection == .rightToLeft)
        let frame = CGRect(x: onLeft ? 0 : view.bounds.width - half, y: 0, width: half, height: height)
        if gutterCap.frame != frame {
            gutterCap.frame = frame
            capVeil.frame = gutterCap.bounds
        }
    }

    func setPrivate(_ isPrivate: Bool) {
        ringIsPrivate = isPrivate
        resolveRingColor()
    }

    private var ringIsPrivate = false

    private func resolveRingColor() {
        if ringIsPrivate { return ring.layer.borderColor = Palette.privateAccent.cgColor }
        ring.layer.borderColor = Palette.accentOnGlass.resolvedColor(with: traitCollection).cgColor
    }

    /// The outer bottom corners meet the screen's own round corners, so they take the display's radius
    /// (docs/ui-reference.md, "Corners"); the rest stay at `Radius.large`. Under a top bar the top corner beside the gutter
    /// stays square, so behind the bar the two pages meet (`gutterCap`).
    private func applyCorners() {
        guard isSplit else {
            clip.cornerConfiguration = .corners(radius: .fixed(0))
            ring.cornerConfiguration = .corners(radius: .fixed(0))
            return
        }
        let round = UICornerRadius.containerConcentric(minimum: Radius.large)
        ring.cornerConfiguration = .corners(radius: round)
        guard capHeight > 0, gutterOnLeading || gutterOnTrailing else {
            clip.cornerConfiguration = .corners(radius: round)
            return
        }
        let gutterOnLeft = gutterOnLeading != (view.effectiveUserInterfaceLayoutDirection == .rightToLeft)
        let both = gutterOnLeading && gutterOnTrailing
        clip.cornerConfiguration = .corners(
            topLeftRadius: gutterOnLeft || both ? .fixed(0) : round, topRightRadius: !gutterOnLeft || both ? .fixed(0) : round,
            bottomLeftRadius: round, bottomRightRadius: round
        )
    }

    /// Split look or the plain full pane. Only the sides that face the other pane get the gutter.
    func setSplit(_ split: Bool, focused: Bool, gutterOnLeading: Bool, gutterOnTrailing: Bool) {
        loadViewIfNeeded()
        // Only a change of focus within a split eases; a split opening or closing is set at once.
        let focusMoved = isSplit && split && isFocused != focused
        isSplit = split
        isFocused = focused
        self.gutterOnLeading = split && gutterOnLeading
        self.gutterOnTrailing = split && gutterOnTrailing
        let half = split ? PaneMetrics.gutter / 2 : 0
        clipInsets[1].constant = gutterOnLeading ? half : 0
        clipInsets[2].constant = gutterOnTrailing ? half : 0
        applyCorners()
        applyFocusLook(animated: focusMoved)
        updateGutterCap()
    }
}

enum PaneMetrics {
    /// Between two panes, so the rounded corners read as two pages.
    static let gutter: CGFloat = 6
}

/// Reports each touch that lands in it before the touch is delivered, without taking part in gesture recognition.
final class TouchReportingView: UIView {
    /// `onControl`: the touch landed on a control or a view with its own gestures, which handles it.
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

/// The page area's drop target for a tab dragged out of the strip or the sidebar: the tab opens in the other pane.
///
/// The web views take drops of their own, so the target is a view over them that takes part in hit testing only while a
/// tab's drag is under way (`TabDrag.didBegin`, `TabDrag.didEnd`). Touches and the pointer always pass through it.
final class PaneDropTarget: UIView, UIDropInteractionDelegate {
    /// The pane a dragged tab would take at `point` and its frame in this view; nil where it can't land.
    var destination: (@MainActor (_ tab: UUID, _ point: CGPoint) -> (pane: Int, frame: CGRect)?)?
    var onDrop: (@MainActor (_ tab: UUID, _ pane: Int) -> Void)?
    private let highlight = UIView()
    private var isArmed = false
    private var shownPane: Int?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isAccessibilityElement = false
        highlight.isUserInteractionEnabled = false
        highlight.alpha = 0
        highlight.backgroundColor = Palette.accent.withAlphaComponent(CGFloat(FixedChoices.paneDropTint))
        highlight.layer.borderColor = Palette.accent.cgColor
        highlight.layer.borderWidth = CGFloat(FixedChoices.paneDropEdge)
        highlight.layer.cornerCurve = .continuous
        highlight.cornerConfiguration = .corners(radius: .containerConcentric(minimum: Radius.large))
        addSubview(highlight)
        addInteraction(UIDropInteraction(delegate: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var armedDrag: UUID?
    #if DEBUG
    /// What happened to the last drags, for the pane probe (`-PlainPaneProbe`).
    private(set) var trace: [String] = []
    private func note(_ what: String) {
        if trace.last != what { trace.append(what) }
        if trace.count > 24 { trace.removeFirst(trace.count - 24) }
    }
    #else
    private func note(_ what: String) {}
    #endif

    func arm(for drag: UUID) {
        armedDrag = drag
        isArmed = true
        note("arm")
    }

    /// An older drag's late end leaves a newer one armed.
    func disarm(for drag: UUID) {
        guard drag == armedDrag else { return }
        disarm()
    }

    private func disarm() {
        if isArmed { note("disarm") }
        armedDrag = nil
        isArmed = false
        show(nil)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isArmed, !isHidden, bounds.contains(point) else { return nil }
        switch event?.type {
        case .touches?, .presses?, .hover?, .scroll?, .transform?:
            // Touches are the page's, armed or not (a second finger may scroll the page under a held tab).
            return nil
        default:
            return self
        }
    }

    private func show(_ target: (pane: Int, frame: CGRect)?) {
        if let target {
            let frame = target.frame.insetBy(dx: PaneMetrics.gutter / 2, dy: 0)
            guard shownPane != target.pane || highlight.frame != frame else { return }
            if shownPane == nil { highlight.frame = frame }
            shownPane = target.pane
            Motion.animate(Motion.quick) { [highlight] in
                highlight.frame = frame
                highlight.alpha = 1
            }
        } else if shownPane != nil {
            shownPane = nil
            Motion.animate(Motion.quick) { [highlight] in highlight.alpha = 0 }
        }
    }

    private func target(_ session: any UIDropSession) -> (tab: UUID, pane: Int, frame: CGRect)? {
        guard let tab = TabDrag.localTab(session), let place = destination?(tab, session.location(in: self)) else { return nil }
        return (tab, place.pane, place.frame)
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
        note("canHandle:\(TabDrag.localTab(session) != nil)")
        return TabDrag.localTab(session) != nil
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
        guard let target = target(session) else {
            note("update:none")
            show(nil)
            return UIDropProposal(operation: .cancel)
        }
        note("update:\(target.pane)")
        if let shownPane, shownPane != target.pane { Haptic.selection.play(in: self, at: session.location(in: self)) }
        show((target.pane, target.frame))
        return UIDropProposal(operation: .move)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: any UIDropSession) {
        show(nil)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: any UIDropSession) {
        disarm()
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) {
        let target = target(session)
        note("drop:\(target.map { String($0.pane) } ?? "none")")
        disarm()
        guard let target else { return }
        onDrop?(target.tab, target.pane)
    }
}

/// Two panes side by side at a set split. Frames only, so it lays them out the same in any window shape.
private final class PairHost: UIViewController {
    var primaryWidth: CGFloat = 0 {
        didSet { if primaryWidth != oldValue { view.setNeedsLayout() } }
    }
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

/// The page panes. A flat split's two sit side by side in a plain host at the width the layout decided. A partly folded
/// split's live in a `UIArrangementViewController`, which places them on either side of the crease. A lone pane lives in a
/// plain container: the arrangement never lets a view cross an active fold, and a single page spans the screen in book
/// pose.
///
/// The arrangement is only for the fold: in a portrait-shaped area it shows the primary view alone, whatever widths it is
/// given.
///
/// Slot `i` always shows the window's pane `i`, so its web view keeps its parent through a fold; only the slot moves
/// between the hosts.
final class PanesController {
    let arrangement = UIArrangementViewController()
    private let pair = PairHost()
    private let single = UIViewController()
    let slots = [PaneSlot(), PaneSlot()]
    private(set) var shown: [Int] = []
    private var primaryWidth: CGFloat?
    let view = UIView()
    let dropTarget = PaneDropTarget()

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
        dropTarget.frame = view.bounds
        dropTarget.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(dropTarget)
    }

    /// Shows `slotsToShow` (one or two slot indices), a split's primary `primaryWidth` wide (nil: partly folded, the
    /// arrangement places them beside the fold).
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
