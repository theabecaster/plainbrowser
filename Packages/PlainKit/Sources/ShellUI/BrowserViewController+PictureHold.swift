#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine

/// A remembered page's picture held over its live page (the last tab after a launch, a post opened
/// from Messages or from a proof, a sleeping tab's card: `CardFaceHold`) until the live page can take over without a blank screen between
/// them (fix-relaunch-white; the rules: `LaunchHoldRules`). One driver for them all.
///
/// While it holds, the picture takes every touch and does nothing with it: under it is a page that
/// has not painted, where a tap could follow a link nobody sees, and a drag would move nothing the
/// person can see. To VoiceOver it is the page loading, not a page to read. Past the first moments
/// (or once the person stopped the load) it eases back to about half strength over the page's
/// paper, so it reads as the remembered page while the bar shows the load.
@MainActor
final class PictureHold {
    /// Why the hold ended: the rules' reason, or `nil` when the tab or the picture went (another
    /// tab, a navigation, a drag of the strip).
    typealias End = (LaunchHoldRules.Reason?) -> Void

    let cover: UIView
    private weak var tab: Tab?
    private let pool: WebViewPool
    private let shownAt: ContinuousClock.Instant
    /// A hold with an end of its own: it lets go this long after the picture went up, in the same
    /// turn as the page's paint is known, and never starts a load.
    private let limit: Duration?
    /// When the tab under the picture became the one on screen (a launch: when the saved session
    /// came back); nil until then.
    var arrivedAt: ContinuousClock.Instant?
    private var askedAt: ContinuousClock.Instant?
    private var stopsAtStart = 0
    /// The tab's navigations when it came under the picture: one more means its load began.
    private var navigationsAtArrival = 0
    /// The navigation whose document has painted (`WebViewPool.firstPaint`).
    private var paintedNavigation: Int?
    private var probing: Int?
    /// When the tab's load ended with no paint seen (`LaunchHoldRules.State.loadEndedFor`).
    private var loadEndedAt: ContinuousClock.Instant?
    /// A finger on the picture ends the hold (`LaunchHoldRules.Reason.touched`).
    private var touchWatch: PictureTouch?
    private var backing: UIView?
    private(set) var isEased = false
    private var ended = false
    private var onEnd: End?

    init(
        cover: UIView, tab: Tab?, pool: WebViewPool, shownAt: ContinuousClock.Instant, arrivedAt: ContinuousClock.Instant?,
        limit: Duration? = nil
    ) {
        self.limit = limit
        self.cover = cover
        self.tab = tab
        self.pool = pool
        self.shownAt = shownAt
        self.arrivedAt = arrivedAt
        stopsAtStart = tab?.stopCount ?? 0
        navigationsAtArrival = tab?.navigationCount ?? 0
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.isUserInteractionEnabled = true
        // To VoiceOver it is the page loading, and the unpainted page beside it is not there.
        cover.accessibilityElementsHidden = false
        cover.isAccessibilityElement = true
        cover.accessibilityLabel = String(localized: "Loading")
        cover.accessibilityTraits = [.updatesFrequently]
        cover.accessibilityViewIsModal = true
        // The picture takes every touch while it holds; a touch ends the hold once the load has
        // begun, so the page is the person's, never frozen under a picture that waits on.
        let touch = PictureTouch { [weak self] in self?.touched() }
        cover.addGestureRecognizer(touch.recognizer)
        touchWatch = touch
    }

    /// A finger came down on the picture: the next beat lets it go once the tab's load has begun
    /// (until then the hold's own start and give-up still run: a page that never starts must not
    /// be left blank with no Reload).
    private var wasTouched = false

    private func touched() {
        guard !ended else { return }
        wasTouched = true
    }

    /// The tab under the picture, once it is known (a launch learns it when the session is back).
    func arrive(_ tab: Tab) {
        guard self.tab !== tab || arrivedAt == nil else { return }
        self.tab = tab
        arrivedAt = .now
        stopsAtStart = tab.stopCount
        navigationsAtArrival = tab.navigationCount
    }

    /// Runs the hold: a beat every 50 ms until the rules let the picture go or `isCurrent` says
    /// the tab under it is no longer the one on screen. `end` runs once.
    func run(isCurrent: @escaping @MainActor (Tab) -> Bool, end: @escaping End) {
        onEnd = end
        // The loop keeps the hold (a post's picture has no other owner) until it ends.
        Task { @MainActor in
            while !self.ended {
                try? await Task.sleep(for: .milliseconds(50))
                guard !self.ended else { return }
                guard self.cover.superview != nil else { return self.finish(nil, end) }
                if let tab = self.tab, !isCurrent(tab) { return self.finish(nil, end) }
                if let reason = self.beat() { return self.finish(reason, end) }
                if let limit = self.limit, ContinuousClock.now - self.shownAt >= limit { return self.finish(.tooLong, end) }
            }
        }
    }

    /// One beat: the rules' step for the tab as it is now.
    private func beat() -> LaunchHoldRules.Reason? {
        let now = ContinuousClock.now
        let held = Self.seconds(now - shownAt)
        guard let tab, arrivedAt != nil else {
            let state = LaunchHoldRules.State(held: held, restoredFor: nil, hasBegun: false, isLoading: false, hasPainted: false)
            ease(LaunchHoldRules.isEased(state))
            if case .drop(let reason) = LaunchHoldRules.step(state) { return reason }
            return nil
        }
        // A post frame is the page while it shows: it alone says when its embed is in or will
        // not come, never the web view under it.
        if tab.showsPostFrame {
            let phase = tab.postFrame?.phase
            ease(LaunchHoldRules.isEased(LaunchHoldRules.State(held: held, restoredFor: 0, hasBegun: true, isLoading: true, hasPainted: false)))
            if wasTouched { return .touched }
            return phase != nil && phase != .idle && phase != .loading ? .painted : nil
        }
        let isLive = tab.tier == .live && pool.hasWebView(for: tab)
        probe(tab, isLive: isLive)
        let began = tab.isLoading || tab.navigationCount != navigationsAtArrival || paintedNavigation == tab.navigationCount
        if wasTouched, began {
            Signposts.signposter.emitEvent(Signposts.launchPictureHandoff, "touched")
            return .touched
        }
        if began, !tab.isLoading {
            if loadEndedAt == nil { loadEndedAt = now }
        } else {
            loadEndedAt = nil
        }
        let state = LaunchHoldRules.State(
            held: held, restoredFor: arrivedAt.map { Self.seconds(now - $0) }, hasBegun: began, isLoading: tab.isLoading,
            hasPainted: paintedNavigation == tab.navigationCount, failed: tab.loadError != nil || tab.isAwaitingResubmit,
            stopped: tab.stopCount != stopsAtStart && !tab.isLoading, askedFor: askedAt.map { Self.seconds(now - $0) },
            loadEndedFor: loadEndedAt.map { Self.seconds(now - $0) }
        )
        ease(LaunchHoldRules.isEased(state))
        switch LaunchHoldRules.step(state) {
        case .hold:
            return nil
        case .startLoad:
            guard limit == nil else { return nil }
            askedAt = now
            Signposts.signposter.emitEvent(Signposts.launchPictureHandoff, "startLoad")
            tab.reload()
            return nil
        case .drop(let reason):
            if reason == .neverStarted { tab.failToStart() }
            return reason
        }
    }

    /// Asks the page, once per navigation, whether it has painted.
    private func probe(_ tab: Tab, isLive: Bool) {
        let navigation = tab.navigationCount
        guard isLive, probing != navigation, paintedNavigation != navigation else { return }
        probing = navigation
        let pool = self.pool
        // Bounded (`WebViewPool.paintProbeLimitMs`); the hold is not kept alive by it.
        Task { @MainActor [weak self, weak tab] in
            guard let tab else { return }
            // While it loads, only the browser's own first contentful paint counts: a parsed body
            // with a ground colour can still be unpainted (b93: a snapshot then was white). Once
            // the load has ended, a laid-out body counts too (a page with no text or picture).
            let painted = await pool.firstPaint(in: tab, contentfulOnly: tab.isLoading)
            guard let self, !self.ended, tab.navigationCount == navigation else { return }
            if painted {
                self.paintedNavigation = navigation
                // The page is there: not a touch more goes to the picture over it.
                if self.limit != nil, let onEnd = self.onEnd, let reason = self.beat() { self.finish(reason, onEnd) }
            } else if self.probing == navigation {
                // The document went (a commit of the next one): ask again at the next beat.
                self.probing = nil
            }
        }
    }

    /// The page's paper under the picture, made once.
    private func makeBacking(alpha: CGFloat) -> UIView? {
        if let backing { return backing }
        guard let superview = cover.superview else { return nil }
        let paper = UIView(frame: cover.frame)
        paper.autoresizingMask = cover.autoresizingMask
        paper.backgroundColor = Palette.background
        paper.isUserInteractionEnabled = false
        paper.alpha = alpha
        superview.insertSubview(paper, belowSubview: cover)
        backing = paper
        return paper
    }

    /// There is no picture (yet): the paper shows from the first frame, never the white of a page
    /// that has not loaded; a picture that comes later fades in over it.
    func paperUntilPicture() {
        _ = makeBacking(alpha: 1)
    }

    /// The paper back just under the picture (a web view attached later went on top of it).
    func raiseBacking() {
        guard let backing, let superview = backing.superview, cover.superview === superview else { return }
        superview.bringSubviewToFront(backing)
    }

    /// The picture's strength now: half once eased.
    var pictureAlpha: CGFloat { isEased ? 0.5 : 1 }

    /// The picture at full strength, or eased back over the page's paper.
    private func ease(_ eased: Bool) {
        // A hold with a limit ends instead of easing: the paper made here would outlive it.
        guard limit == nil, eased != isEased, cover.superview != nil else { return }
        isEased = eased
        if eased { _ = makeBacking(alpha: 0) }
        let paper = backing
        Motion.animate(Motion.crossfadeAnimation) { [cover] in
            paper?.alpha = eased ? 1 : 0
            cover.alpha = eased ? 0.5 : 1
        }
    }

    private func finish(_ reason: LaunchHoldRules.Reason?, _ end: End) {
        guard !ended else { return }
        ended = true
        release()
        end(reason)
    }

    /// Takes the paper behind an eased picture away with it (the caller fades or removes the
    /// picture).
    func removeBacking(animated: Bool) {
        guard let paper = backing else { return }
        backing = nil
        guard animated else { return paper.removeFromSuperview() }
        Motion.animate(Motion.quick, changes: { paper.alpha = 0 }, completion: Motion.ensured(Motion.quickSpring) { paper.removeFromSuperview() })
    }

    /// Ends the hold now, as if the tab had gone (the person navigated): the caller's end runs.
    func endNow() {
        guard !ended, let onEnd else { return }
        finish(nil, onEnd)
    }

    /// Ends the hold from outside (the picture was taken away for another reason).
    func cancel() {
        ended = true
        release()
        removeBacking(animated: true)
    }

    /// The picture no longer holds the page: touches and VoiceOver reach the page again.
    private func release() {
        if let touchWatch { cover.removeGestureRecognizer(touchWatch.recognizer) }
        touchWatch = nil
        cover.isUserInteractionEnabled = false
        cover.isAccessibilityElement = false
        cover.accessibilityViewIsModal = false
    }

    private static func seconds(_ d: Duration) -> TimeInterval {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
}

/// A finger coming down on a held picture: a press with no wait, so the hold ends at the touch.
@MainActor
private final class PictureTouch: NSObject {
    let recognizer: UILongPressGestureRecognizer
    private let onTouch: () -> Void

    init(onTouch: @escaping () -> Void) {
        self.onTouch = onTouch
        recognizer = UILongPressGestureRecognizer()
        super.init()
        recognizer.minimumPressDuration = 0
        recognizer.allowableMovement = .greatestFiniteMagnitude
        recognizer.addTarget(self, action: #selector(pressed(_:)))
    }

    @objc private func pressed(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        onTouch()
    }
}
#endif
