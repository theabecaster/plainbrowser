#if canImport(UIKit)
import BrowserCore
import DesignSystem
import TabGalleryUI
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
    /// The gutter's part behind the top bar, in the page's own background: the paper gutter starts
    /// under the bar, and behind the bar's glass the two pages read as one surface (the gutter ran
    /// up behind the bar as a paper line). A plain view the gutter's half wide, placed on layout.
    private let gutterCap = UIView()
    /// The pane's dim over the cap, so the dim pane's cap is not a bright line beside it.
    private let capVeil = UIView()
    /// The top bar's bottom, from the pane's top: the cap's height (0: no bar over the panes).
    private var capHeight: CGFloat = 0
    /// A touch went down in the pane: it becomes the focused one. `onControl`: it landed on
    /// something that handles it itself (a button, the spinnable mark).
    var onTouch: (@MainActor @Sendable (_ onControl: Bool) -> Void)?
    /// The container (and the web view in it, which follows it by autoresizing) has a new size.
    /// Called in the layout pass that resized it, before WebKit hears of the frame.
    var onContainerResize: (@MainActor () -> Void)?
    private var containerSize: CGSize = .zero

    /// Splits draw panes as rounded cards with a gutter; a single pane fills its area.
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
            capVeil.layer.removeAnimation(forKey: "opacity")
            ring.layer.removeAnimation(forKey: "opacity")
        }
        // The same look again (the browser refreshes the panes several times per change): a fade
        // on its way there keeps running.
        guard veil.alpha != dim || ring.alpha != ringAlpha else { return }
        let changes = { [veil, ring, capVeil] in
            veil.alpha = dim
            capVeil.alpha = dim
            ring.alpha = ringAlpha
        }
        guard animated, view.window != nil else {
            // Another look at once (a split opening or closing, a trait change): a fade still
            // running from a change of focus ends here, or the pane left alone would go on fading.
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

    /// The hairline starts under a top bar (the Duo's inner screen): the bar is both panes', so
    /// it marks only the page it acts on.
    func setRingTopInset(_ inset: CGFloat) {
        loadViewIfNeeded()
        if ringTop.constant != inset { ringTop.constant = inset }
    }

    /// The top bar's bottom edge, from the pane's top (0 without a bar over the panes): the
    /// gutter starts there, and above it the cap stands in for it.
    func setGutterTop(_ top: CGFloat) {
        loadViewIfNeeded()
        guard capHeight != top else { return }
        // The corners depend only on whether there is a cap: a moving bar changes the frames alone.
        let cornersChange = (capHeight > 0) != (top > 0)
        capHeight = top
        if cornersChange { applyCorners() }
        updateGutterCap()
    }

    /// The page's own background (what WebKit shows past the page's edges), for the gutter's part
    /// behind the top bar. nil: paper, as the gutter below.
    func setPageBackground(_ color: UIColor?) {
        loadViewIfNeeded()
        gutterCap.backgroundColor = color
        updateGutterCap()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateGutterCap()
        // The container's frame comes from the clip's layout, which follows this one: lay it out
        // now, so its new size (and the web view's) is known in this pass.
        clip.layoutIfNeeded()
        let size = container.bounds.size
        guard size != containerSize else { return }
        containerSize = size
        onContainerResize?()
    }

    /// The cap fills the gutter's half on this pane's side from the top edge to the bar's bottom.
    /// Hidden outside a split, without a bar, or without a page color.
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

    private func resolveRingColor() {
        ring.layer.borderColor = Palette.accentOnGlass.resolvedColor(with: traitCollection).cgColor
    }

    /// A split pane's corners are concentric with the display's: the outer bottom corners,
    /// which meet the screen's own round corners, take the display's radius, so the card (and
    /// the hairline under Increase Contrast) follows the glass edge of the screen instead of
    /// being cut by it (owner, 2026-11-28;
    /// docs/ui-reference.md, "Corners"); the rest, away from any display corner, stay at
    /// `Radius.large`. UIKit resolves each corner on layout, per device. Under a top bar the
    /// page's top corner beside the gutter stays square: the gutter starts under the bar, so
    /// behind the bar the two pages meet (`gutterCap`).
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

    /// Split look (gutter, rounded corners, the other pane dimmed) or the plain full pane.
    /// `edges` says which sides face the other pane, so only those get the gutter.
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

/// The page area's drop target for a tab dragged out of the strip or the sidebar: dropped on the
/// pages, the tab opens in the other pane (a split opens, or the pane under the finger takes it).
///
/// The pages' web views take drops of their own, so the target is a view over them that takes
/// part in hit testing only while a tab's drag is under way: armed when one begins
/// (`TabDrag.didBegin`), disarmed when the drag ends wherever it ends (`TabDrag.didEnd`) or its
/// session ends here. Touches and the pointer always pass through it.
final class PaneDropTarget: UIView, UIDropInteractionDelegate {
    /// Whether the dragged tab may land on the pages now, and the frame (in this view) of the
    /// pane it would take at `point`; nil where it can't.
    var destination: (@MainActor (_ tab: UUID, _ point: CGPoint) -> (pane: Int, frame: CGRect)?)?
    /// The tab was dropped on `pane`.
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

    /// The drag the target is armed for (`TabDrag`'s token for it).
    private var armedDrag: UUID?
    #if DEBUG
    /// What happened to the last drags, for the pane probe (`-PlainPaneProbe`): a UI test that
    /// fails on a drop says where the drop stopped.
    private(set) var trace: [String] = []
    private func note(_ what: String) {
        if trace.last != what { trace.append(what) }
        if trace.count > 24 { trace.removeFirst(trace.count - 24) }
    }
    #else
    private func note(_ what: String) {}
    #endif

    /// Drag `drag` of a tab began: the target takes part in the drag's hit testing.
    func arm(for drag: UUID) {
        armedDrag = drag
        isArmed = true
        note("arm")
    }

    /// Drag `drag` is over: the pages take every drop again. An older drag's late end leaves a
    /// newer one armed.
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
            // Touches and the pointer are the page's, armed or not (a second finger may scroll
            // the page under a held tab).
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
    /// The `UIArrangementViewController` (iOS 27.1) on 27.1 and later; a plain stand-in on 27.0,
    /// which runs on no phone that folds (27.1 shipped for the Duo only), so nothing is ever
    /// partly folded there and the stand-in only keeps the host list the same.
    let arrangement: UIViewController = {
        if #available(iOS 27.1, *) { return UIArrangementViewController() }
        return UIViewController()
    }()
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
    /// Over the pages: where a dragged tab lands to open in the other pane.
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

    /// Shows `slotsToShow` (one or two slot indices), a split's primary `primaryWidth` wide, side
    /// by side (nil: partly folded, the arrangement places them beside the fold). Does nothing
    /// when nothing changed.
    func show(_ slotsToShow: [Int], primaryWidth requestedWidth: CGFloat?) {
        // iOS 27.0 never reports a fold, so the layout never asks for the arrangement there; if it
        // did, halves side by side are the flat split's answer.
        var primaryWidth = requestedWidth
        if #unavailable(iOS 27.1), primaryWidth == nil, slotsToShow.count == 2 { primaryWidth = view.bounds.width / 2 }
        guard slotsToShow != shown || (slotsToShow.count == 2 && primaryWidth != self.primaryWidth) else { return }
        let previous = shown
        let wasArranged = previous.count == 2 && self.primaryWidth == nil
        shown = slotsToShow
        self.primaryWidth = primaryWidth
        let order = slotsToShow.map { slots[$0] }

        // Out of the arrangement unless it keeps the same two panes (a partly folded split).
        let staysArranged = wasArranged && slotsToShow.count == 2 && primaryWidth == nil && previous == slotsToShow
        if wasArranged, !staysArranged, #available(iOS 27.1, *), let arrangement = arrangement as? UIArrangementViewController {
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

        // Partly folded: the arrangement puts one pane on each side of the crease. Only a phone
        // that folds gets here, and every one runs iOS 27.1 or later.
        guard #available(iOS 27.1, *), let arrangement = arrangement as? UIArrangementViewController else { return }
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
