#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine

/// A remembered page's picture held over its live page until that can take over without a blank screen between them
/// (`LaunchHoldRules`).
///
/// While it holds, the picture takes every touch: under it is a page that has not painted, where a tap could follow
/// a link nobody sees. Past the first moments it eases back to half strength over the page's paper, so it reads as
/// the remembered page.
@MainActor
final class PictureHold {
    /// Nil when the tab or the picture went.
    typealias End = (LaunchHoldRules.Reason?) -> Void

    let cover: UIView
    private weak var tab: Tab?
    private let pool: WebViewPool
    private let shownAt: ContinuousClock.Instant
    /// The hold lets go this long after the picture went up, and never starts a load.
    private let limit: Duration?
    /// When the tab under the picture became the one on screen; nil until then.
    var arrivedAt: ContinuousClock.Instant?
    private var askedAt: ContinuousClock.Instant?
    private var stopsAtStart = 0
    /// One more navigation than this means the tab's load began.
    private var navigationsAtArrival = 0
    /// The navigation whose document has painted.
    private var paintedNavigation: Int?
    private var probing: Int?
    /// When the tab's load ended with no paint seen.
    private var loadEndedAt: ContinuousClock.Instant?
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
        // To VoiceOver the picture is the page loading.
        cover.accessibilityElementsHidden = false
        cover.isAccessibilityElement = true
        cover.accessibilityLabel = String(localized: "Loading")
        cover.accessibilityTraits = [.updatesFrequently]
        cover.accessibilityViewIsModal = true
        // A touch ends the hold once the load has begun, so the page is never frozen under a picture.
        let touch = PictureTouch { [weak self] in self?.touched() }
        cover.addGestureRecognizer(touch.recognizer)
        touchWatch = touch
    }

    /// Until the tab's load has begun the hold goes on: a page that never starts must not be left blank with no
    /// Reload.
    private var wasTouched = false

    private func touched() {
        guard !ended else { return }
        wasTouched = true
    }

    /// A launch learns its tab when the session is back.
    func arrive(_ tab: Tab) {
        guard self.tab !== tab || arrivedAt == nil else { return }
        self.tab = tab
        arrivedAt = .now
        stopsAtStart = tab.stopCount
        navigationsAtArrival = tab.navigationCount
    }

    /// A beat every 50 ms until the rules let the picture go or `isCurrent` says no. `end` runs once.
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

    private func beat() -> LaunchHoldRules.Reason? {
        let now = ContinuousClock.now
        let held = Self.seconds(now - shownAt)
        guard let tab, arrivedAt != nil else {
            let state = LaunchHoldRules.State(held: held, restoredFor: nil, hasBegun: false, isLoading: false, hasPainted: false)
            ease(LaunchHoldRules.isEased(state))
            if case .drop(let reason) = LaunchHoldRules.step(state) { return reason }
            return nil
        }
        // A post frame alone says when its embed is in, never the web view under it.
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

    /// Once per navigation.
    private func probe(_ tab: Tab, isLive: Bool) {
        let navigation = tab.navigationCount
        guard isLive, probing != navigation, paintedNavigation != navigation else { return }
        probing = navigation
        let pool = self.pool
        Task { @MainActor [weak self, weak tab] in
            guard let tab else { return }
            // While it loads, only the first contentful paint counts: a parsed body with a ground colour can still be
            // unpainted. Once the load has ended, a laid-out body counts too.
            let painted = await pool.firstPaint(in: tab, contentfulOnly: tab.isLoading)
            guard let self, !self.ended, tab.navigationCount == navigation else { return }
            if painted {
                self.paintedNavigation = navigation
                if self.limit != nil, let onEnd = self.onEnd, let reason = self.beat() { self.finish(reason, onEnd) }
            } else if self.probing == navigation {
                // The document went: ask again at the next beat.
                self.probing = nil
            }
        }
    }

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

    /// The paper shows from the first frame, never the white of a page that has not loaded.
    func paperUntilPicture() {
        _ = makeBacking(alpha: 1)
    }

    /// A web view attached later went on top of the paper.
    func raiseBacking() {
        guard let backing, let superview = backing.superview, cover.superview === superview else { return }
        superview.bringSubviewToFront(backing)
    }

    var pictureAlpha: CGFloat { isEased ? 0.5 : 1 }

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

    /// The caller removes the picture.
    func removeBacking(animated: Bool) {
        guard let paper = backing else { return }
        backing = nil
        guard animated else { return paper.removeFromSuperview() }
        Motion.animate(Motion.quick, changes: { paper.alpha = 0 }, completion: Motion.ensured(Motion.quickSpring) { paper.removeFromSuperview() })
    }

    /// As if the tab had gone: the caller's end runs.
    func endNow() {
        guard !ended, let onEnd else { return }
        finish(nil, onEnd)
    }

    /// The picture was taken away for another reason: the caller's end does not run.
    func cancel() {
        ended = true
        release()
        removeBacking(animated: true)
    }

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

/// A press with no wait, so the hold ends at the touch.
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
