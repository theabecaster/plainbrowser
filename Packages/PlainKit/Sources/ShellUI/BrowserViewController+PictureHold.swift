#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine

/// A remembered page's picture held over its live page (the last tab after a launch, a post opened
/// from Messages or from a proof) until the live page can take over without a blank screen between
/// them (fix-relaunch-white; the rules: `LaunchHoldRules`). One driver for the three.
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
    /// When the tab under the picture became the one on screen (a launch: when the saved session
    /// came back); nil until then.
    var arrivedAt: ContinuousClock.Instant?
    private var askedAt: ContinuousClock.Instant?
    private var stopsAtStart = 0
    /// The navigation whose document has painted (`WebViewPool.firstPaint`).
    private var paintedNavigation: Int?
    private var probing: Int?
    private var backing: UIView?
    private(set) var isEased = false
    private var ended = false

    init(cover: UIView, tab: Tab?, pool: WebViewPool, shownAt: ContinuousClock.Instant, arrivedAt: ContinuousClock.Instant?) {
        self.cover = cover
        self.tab = tab
        self.pool = pool
        self.shownAt = shownAt
        self.arrivedAt = arrivedAt
        stopsAtStart = tab?.stopCount ?? 0
        cover.isUserInteractionEnabled = true
        cover.isAccessibilityElement = true
        cover.accessibilityLabel = String(localized: "Loading")
        cover.accessibilityTraits = [.updatesFrequently]
    }

    /// The tab under the picture, once it is known (a launch learns it when the session is back).
    func arrive(_ tab: Tab) {
        guard self.tab !== tab || arrivedAt == nil else { return }
        self.tab = tab
        arrivedAt = .now
        stopsAtStart = tab.stopCount
    }

    /// Runs the hold: a beat every 50 ms until the rules let the picture go or `isCurrent` says
    /// the tab under it is no longer the one on screen. `end` runs once.
    func run(isCurrent: @escaping @MainActor (Tab) -> Bool, end: @escaping End) {
        // The loop keeps the hold (a post's picture has no other owner) until it ends.
        Task { @MainActor in
            while !self.ended {
                try? await Task.sleep(for: .milliseconds(50))
                guard !self.ended else { return }
                guard self.cover.superview != nil else { return self.finish(nil, end) }
                if let tab = self.tab, !isCurrent(tab) { return self.finish(nil, end) }
                if let reason = self.beat() { return self.finish(reason, end) }
            }
        }
    }

    /// One beat: the rules' step for the tab as it is now.
    private func beat() -> LaunchHoldRules.Reason? {
        let now = ContinuousClock.now
        let held = Self.seconds(now - shownAt)
        guard let tab, arrivedAt != nil else {
            let state = LaunchHoldRules.State(held: held, restoredFor: nil, isLive: false, isLoading: false, hasPainted: false)
            ease(LaunchHoldRules.isEased(state))
            if case .drop(let reason) = LaunchHoldRules.step(state) { return reason }
            return nil
        }
        // A post frame says itself when its embed is in or will not come.
        if tab.showsPostFrame, let phase = tab.postFrame?.phase, phase != .idle, phase != .loading { return .painted }
        let isLive = tab.tier == .live && pool.hasWebView(for: tab)
        probe(tab, isLive: isLive)
        let state = LaunchHoldRules.State(
            held: held, restoredFor: arrivedAt.map { Self.seconds(now - $0) }, isLive: isLive, isLoading: tab.isLoading,
            hasPainted: paintedNavigation == tab.navigationCount, failed: tab.loadError != nil || tab.isAwaitingResubmit,
            stopped: tab.stopCount != stopsAtStart && !tab.isLoading, askedFor: askedAt.map { Self.seconds(now - $0) }
        )
        ease(LaunchHoldRules.isEased(state))
        switch LaunchHoldRules.step(state) {
        case .hold:
            return nil
        case .startLoad:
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
        Task { @MainActor [weak self, weak tab] in
            guard let self, let tab else { return }
            let painted = await self.pool.firstPaint(in: tab)
            guard tab.navigationCount == navigation else { return }
            if painted {
                self.paintedNavigation = navigation
            } else if self.probing == navigation {
                // The document went (a commit of the next one): ask again at the next beat.
                self.probing = nil
            }
        }
    }

    /// The picture at full strength, or eased back over the page's paper.
    private func ease(_ eased: Bool) {
        guard eased != isEased, let superview = cover.superview else { return }
        isEased = eased
        if eased, backing == nil {
            let paper = UIView(frame: cover.frame)
            paper.autoresizingMask = cover.autoresizingMask
            paper.backgroundColor = Palette.background
            paper.isUserInteractionEnabled = false
            paper.alpha = 0
            superview.insertSubview(paper, belowSubview: cover)
            backing = paper
        }
        let paper = backing
        Motion.animate(Motion.crossfadeAnimation) { [cover] in
            paper?.alpha = eased ? 1 : 0
            cover.alpha = eased ? 0.5 : 1
        }
    }

    private func finish(_ reason: LaunchHoldRules.Reason?, _ end: End) {
        guard !ended else { return }
        ended = true
        cover.isUserInteractionEnabled = false
        cover.isAccessibilityElement = false
        end(reason)
    }

    /// Takes the paper behind an eased picture away with it (the caller fades or removes the
    /// picture).
    func removeBacking(animated: Bool) {
        guard let paper = backing else { return }
        backing = nil
        guard animated else { return paper.removeFromSuperview() }
        Motion.animate(Motion.quick, changes: { paper.alpha = 0 }) { paper.removeFromSuperview() }
    }

    /// Ends the hold from outside (the picture was taken away for another reason).
    func cancel() {
        ended = true
        removeBacking(animated: true)
    }

    private static func seconds(_ d: Duration) -> TimeInterval {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
}
#endif
