import BrowserCore
import CoreGraphics
import Foundation

// The shell's chrome rules, free of UIKit so `swift test` checks them on macOS.

/// The bar's three resting states (docs/state-rules.md, "Chrome while reading").
///
/// As a collapse progress: 0 expanded, 1 the pill, 2 hidden. Between expanded and the pill the bar
/// follows the finger 1:1; from the pill to hidden, and back, it springs.
enum ChromeRest: Equatable {
    /// The pill and the button bar (or the pill alone beside a vertical bar).
    case expanded
    /// The small pill low in the home-indicator zone. Taps only.
    case pill
    /// Nothing on screen: the page has the screen. A tap on the bottom edge brings the bar back.
    case hidden

    var progress: CGFloat {
        switch self {
        case .expanded: 0
        case .pill: 1
        case .hidden: 2
        }
    }

    /// The rest a snap to `progress` ends in.
    init(progress: CGFloat) {
        self = progress >= 2 ? .hidden : progress >= 1 ? .pill : .expanded
    }
}

/// Where the bottom chrome sits, expanded and collapsed, in the root view's coordinates.
///
/// The page never relayouts while the toolbar moves: the bar moves by transform and alpha, and the web view's bottom
/// `obscuredContentInsets` changes once when a snap ends (`PageInsetState`). `setMinimumViewportInset` gets the hidden and
/// expanded sizes, so CSS `svh`/`lvh` stay stable.
struct ChromeGeometry: Equatable {
    var viewHeight: CGFloat
    /// The root view's bottom safe-area inset (home indicator), without the keyboard.
    var safeBottom: CGFloat
    var hasButtonBar: Bool
    /// The bottom strip that brings the bars back while frameless; 0 otherwise.
    var framelessEdge: CGFloat = 0

    static let pillHeight: CGFloat = 48
    static let barHeight: CGFloat = 48
    static let gap: CGFloat = 6
    static let glassMergeSpacing = CGFloat(FixedChoices.chromeGlassMergeSpacing)
    /// Above the bottom edge when there is no home indicator (iPhone SE).
    static let edgeMargin: CGFloat = 8
    static let compactScale = CGFloat(FixedChoices.compactPillScale)
    /// How far above the bottom edge the collapsed pill ends: clear of the home indicator, about 13 pt from the edge.
    static let collapsedLiftOverIndicator: CGFloat = 18
    /// The shortest bottom-edge strip that brings a hidden bar back, where there is no home indicator (iPhone SE).
    static let revealEdgeMinimum: CGFloat = 16
    /// How far past the bottom edge the hidden pill's top ends, so the spring's slow tail leaves no sliver of glass (glass
    /// ignores the fade).
    static let hiddenClearance: CGFloat = 12

    var restBottom: CGFloat {
        viewHeight - max(safeBottom, Self.edgeMargin)
    }

    var pillRestBottom: CGFloat {
        hasButtonBar ? restBottom - Self.barHeight - Self.gap : restBottom
    }

    var expandedTop: CGFloat { pillRestBottom - Self.pillHeight }

    /// Low in the home-indicator zone, like Safari's compact bar.
    var collapsedBottom: CGFloat {
        safeBottom > 0 ? viewHeight - Self.collapsedLiftOverIndicator : restBottom
    }

    var collapsedTop: CGFloat { collapsedBottom - Self.pillHeight * Self.compactScale }

    /// The top of the strip a hidden bar leaves along the bottom edge, where a tap brings the bar back. The page's inset
    /// covers only it.
    var hiddenTop: CGFloat { viewHeight - max(safeBottom, Self.revealEdgeMinimum, framelessEdge) }

    var pillSink: CGFloat { viewHeight - collapsedTop + Self.hiddenClearance }

    /// The pill's transform about its center at collapse `progress`. Past 1 it sinks below the bottom edge.
    func pillTransform(progress: CGFloat) -> (translationY: CGFloat, scale: CGFloat) {
        let p = min(max(progress, 0), 1)
        let scale = 1 - (1 - Self.compactScale) * p
        let bottom = pillRestBottom + (collapsedBottom - pillRestBottom) * p
        let restCenter = pillRestBottom - Self.pillHeight / 2
        let sink = pillSink * min(max(progress - 1, 0), 1)
        return (bottom - Self.pillHeight * scale / 2 - restCenter + sink, scale)
    }

    static func pillAlpha(progress: CGFloat) -> CGFloat {
        1 - min(max(progress - 1, 0), 1)
    }

    func barTranslation(progress: CGFloat) -> CGFloat {
        let p = min(max(progress, 0), 1)
        return (viewHeight - restBottom + Self.barHeight) * p
    }

    static let barGoneProgress: CGFloat = 0.6

    /// Gone by 60% of the way, so it never covers the pill.
    static func barAlpha(progress: CGFloat) -> CGFloat {
        max(0, 1 - progress / barGoneProgress)
    }

    /// The collapse progress by which the phone bar's capsules are gone (`usesSingleRow`): a third of the way, so the small
    /// pill's widening has the rest and stays near the finger's pace.
    static let phoneBarCapsulesGone: CGFloat = 1.0 / 3.0

    static func phoneBarCapsulesAlpha(progress: CGFloat) -> CGFloat {
        max(0, 1 - progress / phoneBarCapsulesGone)
    }

    /// How far the phone bar's small pill has widened at collapse `progress`: 0 while the capsules show, then to 1 (the whole
    /// row) at a steady pace with soft ends. No spring of its own: one jumps ahead of the finger (docs/decisions.md, "The bar's
    /// collapse follows the finger").
    static func phoneBarWidening(progress: CGFloat) -> CGFloat {
        let start = phoneBarCapsulesGone
        let t = min(max((progress - start) / (1 - start), 0), 1)
        return trapezoid(t, ends: 1.0 / 6.0)
    }

    /// 0 to 1 over `t` in 0...1 at a constant speed, its start and end eased over `ends` each.
    static func trapezoid(_ t: CGFloat, ends: CGFloat) -> CGFloat {
        let t = min(max(t, 0), 1)
        let a = min(max(ends, 0.0001), 0.5)
        let peak = 1 / (1 - a)
        if t < a { return peak * t * t / (2 * a) }
        if t > 1 - a { return 1 - peak * (1 - t) * (1 - t) / (2 * a) }
        return peak * (t - a / 2)
    }

    /// The phone bar's pill on its way from between the capsules to the small pill that spans the row: how far its centre
    /// moves toward the row's (`centring`) and how far its glass reaches past its laid-out frame on each side (`outset`), both
    /// in the pill's own points, before the scale. Until it widens, the drawn pill keeps its place and width, so it never lies
    /// over a capsule. The laid-out frame never changes, so nothing lays out the chrome while the bar moves.
    /// - Parameters:
    ///   - restWidth: the pill's laid-out width between the capsules; `rowWidth` the row's.
    ///   - restMidX, rowMidX: their centres, in the same coordinates.
    static func phoneBarPill(
        widening: CGFloat, scale: CGFloat, restWidth: CGFloat, rowWidth: CGFloat, restMidX: CGFloat, rowMidX: CGFloat
    ) -> (centring: CGFloat, outset: CGFloat) {
        guard restWidth > 0, rowWidth > 0, scale > 0 else { return (0, 0) }
        let e = min(max(widening, 0), 1)
        let drawnWidth = restWidth + (rowWidth * compactScale - restWidth) * e
        return ((rowMidX - restMidX) * e, max(0, (drawnWidth / scale - restWidth) / 2))
    }

    /// The edge strip only: the smallest bottom inset the page sees.
    func hiddenInset(pageBottom: CGFloat) -> CGFloat {
        max(0, min(pageBottom - hiddenTop, collapsedInset(pageBottom: pageBottom)))
    }

    func collapsedInset(pageBottom: CGFloat) -> CGFloat {
        max(0, pageBottom - collapsedTop)
    }

    /// The largest bottom inset the page sees, never equal to the collapsed one (WebKit wants the maximum viewport inset
    /// strictly larger).
    func expandedInset(pageBottom: CGFloat) -> CGFloat {
        max(pageBottom - expandedTop, collapsedInset(pageBottom: pageBottom) + 1)
    }

    /// The page's obscured bottom inset for the bar resting at `rest`.
    func obscuredInset(pageBottom: CGFloat, rest: ChromeRest) -> CGFloat {
        switch rest {
        case .expanded: expandedInset(pageBottom: pageBottom)
        case .pill: collapsedInset(pageBottom: pageBottom)
        case .hidden: hiddenInset(pageBottom: pageBottom)
        }
    }
}

/// Tracks the toolbar from the page's scroll (docs/state-rules.md, "Chrome while reading").
struct ChromeCollapse: Equatable {
    /// What a scroll sample asks of the bar.
    enum Step: Equatable {
        case none
        /// `progress` moved with the finger (between expanded and the pill).
        case moved
        /// Hide the bar: spring to `ChromeRest.hidden`.
        case hide
        /// Bring the whole bar back: spring to `ChromeRest.expanded`.
        case reveal
    }

    /// 0 expanded, 1 the pill, 2 hidden (`ChromeRest.progress`).
    private(set) var progress: CGFloat = 0
    /// Where the bar rests, or where the snap running now takes it.
    private(set) var rest = ChromeRest.expanded
    /// Scroll distance that takes the bar from expanded to the pill.
    let distance: CGFloat
    /// Further downward travel past the pill, in one drag or over several, before the bar hides.
    let hideDistance: CGFloat
    /// Downward page travel since the bar was last expanded; moves up take it back.
    private(set) var downTravel: CGFloat = 0
    /// Upward travel in the current drag while the bar is hidden.
    private var upTravel: CGFloat = 0
    private var lastOffset: CGFloat?

    init(
        distance: CGFloat = CGFloat(FixedChoices.chromeCollapseDistance),
        hideDistance: CGFloat = CGFloat(FixedChoices.chromeHideDistance)
    ) {
        self.distance = distance
        self.hideDistance = hideDistance
    }

    static let revealDistance = CGFloat(FixedChoices.chromeRevealDistance)
    /// An upward drag at least this fast (points per millisecond) brings it back sooner, after `revealMinimumTravel`.
    static let revealVelocity = CGFloat(FixedChoices.chromeRevealVelocity)
    static let revealMinimumTravel = CGFloat(FixedChoices.chromeRevealMinimumTravel)

    var hideTravel: CGFloat { distance + hideDistance }

    /// Feeds a new content offset and returns what the bar should do.
    ///
    /// - Parameters:
    ///   - top: the offset at the page's top; `bottom` the largest offset at rest.
    ///   - pageEnd: the offset where the page's end reaches the screen's bottom edge. Arriving there brings the bar back,
    ///     and the bar does not collapse in the last `distance` before it.
    ///   - tracking: the finger is on the page. Coasting never moves the bar 1:1.
    ///   - snapping: a snap or a hide is moving the bar; only hide and reveal decisions apply.
    ///   - velocity: the finger's speed in points per millisecond, positive down the page.
    ///   - canHide: the state and the page allow the hidden bar.
    @discardableResult
    mutating func scrolled(
        to offset: CGFloat, top: CGFloat, bottom: CGFloat, pageEnd: CGFloat = .greatestFiniteMagnitude,
        tracking: Bool = true, snapping: Bool = false, velocity: CGFloat = 0, canHide: Bool = false
    ) -> Step {
        let last = lastOffset
        lastOffset = offset
        if offset <= top {
            if rest != .expanded, snapping || !tracking || progress > 1 { return .reveal }
            guard tracking, !snapping, progress != 0 else { return .none }
            progress = 0
            downTravel = 0
            return .moved
        }
        guard let last else { return .none }
        let delta = offset - last
        if last < pageEnd, offset >= pageEnd, rest != .expanded || progress > 0 { return .reveal }
        guard offset < bottom else { return .none }

        if rest == .hidden {
            guard tracking else { return .none }
            upTravel = delta < 0 ? upTravel - delta : 0
            let fast = -velocity >= Self.revealVelocity && upTravel >= Self.revealMinimumTravel
            return upTravel >= Self.revealDistance || fast ? .reveal : .none
        }

        // Collapsing close to the end would only bring the bar back.
        let nearEnd = offset >= pageEnd - distance
        if delta < 0 || !nearEnd, tracking || rest == .pill {
            downTravel = max(0, downTravel + delta)
        }
        if canHide, !nearEnd, delta > 0, downTravel >= hideTravel { return .hide }
        guard tracking, !snapping, delta < 0 || !nearEnd else { return .none }
        let before = progress
        progress = min(max(progress + delta / distance, 0), 1)
        if progress == 0 { downTravel = 0 }
        return progress != before ? .moved : .none
    }

    /// Forgets the last offset, so the next scroll starts fresh (a new drag, a finished snap).
    mutating func resetTracking() {
        lastOffset = nil
        upTravel = 0
    }

    /// A snap or a hide starts toward `rest`: hide and reveal decisions follow it from now.
    mutating func head(to rest: ChromeRest) {
        self.rest = rest
        upTravel = 0
        if rest == .expanded { downTravel = 0 }
    }

    /// The value on screen in a snap's frame. The scroll tracking is left alone.
    mutating func place(at value: CGFloat) {
        progress = min(max(value, 0), 2)
    }

    /// Sets the progress outright (a snap's end, a drag taking over mid-snap, or expanding for a
    /// new page). The next scroll starts fresh from it.
    mutating func settle(at value: CGFloat) {
        progress = min(max(value, 0), 2)
        rest = ChromeRest(progress: progress)
        if progress == 0 { downTravel = 0 }
        resetTracking()
    }

    /// A release at the page's top keeps the bar out, unless the flick carries the page on from there: on a busy main thread
    /// a quick flick's release can come before the page has moved a point. A page pulled past its top bounces back first.
    static func staysAtTop(offset: CGFloat, top: CGFloat, coastEnd: CGFloat) -> Bool {
        offset < top - 0.5 || (offset <= top && coastEnd <= top)
    }

    /// Where the bar should settle when the finger lifts.
    ///
    /// - Parameters:
    ///   - velocity: the release velocity in points per millisecond, positive down the page.
    ///   - coast: how far down the page will still travel after the release. A flick past the hide travel goes straight to
    ///     hidden.
    ///   - canHide: as in `scrolled`. `coastReachesEnd`: the coast ends near the page's end, where the bar comes back
    ///     anyway. `atEnd`: the finger lifts near the end already.
    func settleTarget(
        velocity: CGFloat = 0, coast: CGFloat = 0, canHide: Bool = false, coastReachesEnd: Bool = false,
        atEnd: Bool = false
    ) -> ChromeRest {
        if atEnd { return .expanded }
        if rest == .hidden { return velocity < -Self.clearVelocity ? .expanded : .hidden }
        if canHide, !coastReachesEnd, velocity > 0, downTravel + max(coast, 0) >= hideTravel { return .hidden }
        if velocity > Self.clearVelocity { return .pill }
        if velocity < -Self.clearVelocity { return .expanded }
        return progress >= 0.5 ? .pill : .expanded
    }

    static let clearVelocity = CGFloat(FixedChoices.chromeSnapClearVelocity)
    static let maxSnapVelocity = CGFloat(FixedChoices.chromeSnapMaxVelocity)

    /// The snap's starting velocity in progress per second, from the scroll's release velocity: the bar keeps the speed it had
    /// under the finger. Only velocity toward `target` carries over.
    func snapVelocity(scrollVelocity: CGFloat, toward target: CGFloat) -> CGFloat {
        let perSecond = scrollVelocity * 1000 / distance
        let towardTarget = (target - progress) * perSecond >= 0 ? perSecond : 0
        return min(max(towardTarget, -Self.maxSnapVelocity), Self.maxSnapVelocity)
    }

    var isMidway: Bool { progress > 0 && progress < 1 }
}

/// When the page's bottom inset may follow the bar's resting state: once per motion, never per frame. A bar that comes
/// back moves it as the motion starts, so a fixed page footer rises with it; a bar that goes away moves it when the bar
/// rests. While the page is pulled past its top or bottom the change waits: WebKit clamps the overscroll on any inset
/// change and the bounce would jump.
struct PageInsetState: Equatable {
    private(set) var rest = ChromeRest.expanded
    /// A resting state waiting for the bounce to end.
    private(set) var pending: ChromeRest?

    mutating func barRested(_ rest: ChromeRest) {
        pending = rest == self.rest ? nil : rest
    }

    mutating func barMoved() {
        pending = nil
    }

    /// A snap starts toward `rest`. Coming back, the inset follows now; going away, it waits for `barRested`.
    mutating func barHeading(to rest: ChromeRest) {
        pending = rest.progress < self.rest.progress ? rest : nil
    }

    /// Applies a waiting change when the page is within its scroll range (`top` to `bottom` at rest). True when the inset
    /// should change now.
    mutating func applyIfSettled(offset: CGFloat, top: CGFloat, bottom: CGFloat) -> Bool {
        guard let pending else { return false }
        // A page shorter than the screen rests at its top.
        let isOverscrolled = offset < top - 0.5 || offset > max(bottom, top) + 0.5
        guard !isOverscrolled else { return false }
        rest = pending
        self.pending = nil
        return true
    }
}


/// Pull to refresh's threshold logic.
struct PullToRefreshTracker: Equatable {
    enum Change: Equatable {
        case armed
        case disarmed
    }

    static let threshold = CGFloat(FixedChoices.pullToRefreshThreshold)
    /// An armed pull disarms only this far back under the threshold, so a finger resting on the line never chatters.
    static let disarmHysteresis = FixedChoices.hapticThresholdHysteresis
    private(set) var isArmed = false

    /// Feeds how far past the top the page is pulled. Returns the arm state's change, if any.
    mutating func pulled(_ distance: CGFloat) -> Change? {
        if !isArmed, distance >= Self.threshold {
            isArmed = true
            return .armed
        }
        if isArmed, distance < Self.threshold - Self.disarmHysteresis {
            isArmed = false
            return .disarmed
        }
        return nil
    }

    /// The finger lifted. Returns true when the page should reload.
    mutating func released() -> Bool {
        defer { isArmed = false }
        return isArmed
    }
}

/// Reload on an error page, watched until its load ends: one that fails again gets the warning haptic. Another tab on
/// screen, a load that ends without failing, or a failure of another address ends it silently.
struct RetryWatch: Equatable {
    private(set) var tab: UUID?
    private var address: URL?
    private var failures = 0
    private var started = false

    /// `failures`: the tab's failed-load count as Reload was tapped.
    mutating func begin(_ tab: UUID, address: URL?, failures: Int) {
        self.tab = tab
        self.address = address
        self.failures = failures
        started = false
    }

    /// True once, when the retried address failed again. A failure is told by the count, and a success by the error page gone,
    /// not by the loading state, which one observation can miss when a load ends at once.
    mutating func update(tab id: UUID?, isLoading: Bool, isFailed: Bool, failures: Int, failedAddress: URL?) -> Bool {
        guard let tab else { return false }
        guard id == tab else {
            self.tab = nil
            return false
        }
        if failures != self.failures {
            self.tab = nil
            return failedAddress == address
        }
        if isLoading {
            started = true
        } else if started || !isFailed {
            self.tab = nil
        }
        return false
    }
}

/// What brought a collapsed or hidden bar back, for the `toolbar.reveal` signpost.
enum ChromeRevealReason: String {
    case scrollUp = "scroll up"
    case pageTop = "page top"
    case pageEnd = "page end"
    case edgeTap = "edge tap"
    case bandTap = "band tap"
    case pointer
    /// A drag arrived at the collapsed top band: the strip comes out to take it.
    case drag
    case statusBar = "status bar"
    case keyboard
    case find
    case alert
    case newTab = "new tab"
    case shortPage = "short page"
    case state
    case accessibility
    case postViewer = "post viewer"
}
