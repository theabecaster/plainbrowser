#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Foundation
import PerfSignposts
import UIKit
import WebEngine

/// The taught swipe up (docs/ui-motion.md, "The taught swipe up"): the page starts toward its card, then settles back (`TabSwipe.playHint`).
///
/// - Only the person's own act of making another tab arms it, never tabs restored, synced or opened by a page by itself.
/// - Its one moment is right after that act: once the act's menu has gone, or once the new tab's first page has loaded. That load has no clock:
///   a slow network must not cost the lesson.
/// - After `FixedChoices.switcherHintSettle` it starts only on a quiet screen (`SwitcherHintMoment`); otherwise it skips, never waits.
/// - A touch while it plays lands the page at rest in that frame, before UIKit picks the touch's view, so the touch is the page's.
///
/// At most `FixedChoices.switcherHintMaxShows` times in all, once per launch, and never once a swipe up has opened the switcher. Off in UI
/// tests and perf runs without `-PlainSwitcherHint`.
@MainActor
final class SwitcherHint {
    weak var browser: BrowserViewController?
    private var armed: Act? {
        didSet { updateTouchWatch() }
    }
    /// The settle, and for a tab put behind the wait for the act's menu.
    private var countdown: Task<Void, Never>?
    private var playing = false {
        didSet { updateTouchWatch() }
    }
    private static var shownThisLaunch = false
    /// No other lesson comes meanwhile.
    var isPendingOrPlaying: Bool { armed != nil || playing }

    private struct Act {
        let tab: TabID?
        /// The page on screen for a tab put behind: another one at the moment means it passed.
        let url: URL?
        let at: ContinuousClock.Instant
        let inFront: Bool
        /// So that load's end is the act's.
        var loadBegan: Bool
        /// The settle runs: a touch now skips it.
        var isOver: Bool
    }

    enum Placement {
        case behind
        case inFront
    }

    static var isEnabled: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-PlainSwitcherHint") { return true }
        return !arguments.contains { $0.hasPrefix("-Plain") }
    }

    private var defaults: UserDefaults { TestIsolation.defaults }

    /// `-PlainSwitcherHintSettle <seconds>` lets a UI test touch the screen before the moment.
    private static var settle: Double {
        let arguments = ProcessInfo.processInfo.arguments
        guard TestIsolation.isActive, let index = arguments.firstIndex(of: "-PlainSwitcherHintSettle"),
              index + 1 < arguments.count, let seconds = Double(arguments[index + 1]) else { return FixedChoices.switcherHintSettle }
        return seconds
    }

    /// Call it once the tab is placed (shown, for `.inFront`).
    func personOpenedTab(_ placement: Placement) {
        guard let browser, Self.isEnabled,
              SwitcherHintRecord.load(from: defaults).mayShow(shownThisLaunch: Self.shownThisLaunch)
        else { return }
        countdown?.cancel()
        countdown = nil
        let inFront = placement == .inFront
        // A link's new tab may be loading already.
        armed = Act(
            tab: browser.currentTab?.id, url: browser.currentTab?.url, at: .now, inFront: inFront,
            loadBegan: inFront && browser.currentTab?.isLoading == true, isOver: !inFront
        )
        if !inFront { startCountdown() }
    }

    /// The tab on screen began or finished its first load, or another tab took the screen.
    func pageStateChanged(isLoading: Bool, isFailed: Bool) {
        guard var act = armed, act.inFront, !act.isOver, let browser else { return }
        guard browser.currentTab?.id == act.tab else { return skip("navigated") }
        if isLoading {
            if !act.loadBegan {
                act.loadBegan = true
                armed = act
            }
            return
        }
        guard act.loadBegan else { return }
        if isFailed { return skip(SwitcherHintMoment.Skip.loading.rawValue) }
        act.isOver = true
        armed = act
        startCountdown()
    }

    /// From `BrowserRootView`, before the touch is hit-tested. In the settle: skipped. While it plays: the page is theirs.
    func touchLanding() {
        if armed?.isOver == true { skip("touch") }
        browser?.tabsUI.swipe.yieldHint()
    }

    /// A scroll while a tab in front still loads is part of the act; the switcher always skips it.
    func momentPassed(_ reason: StaticString) {
        guard let act = armed, act.isOver || "\(reason)" == "switcher" else { return }
        skip("\(reason)")
    }

    /// Retired for good.
    func swipeOpenedSwitcher() {
        disarm()
        var record = SwitcherHintRecord.load(from: defaults)
        guard !record.isRetired else { return }
        record.swipeOpenedSwitcher()
        record.save(to: defaults)
        Signposts.signposter.emitEvent(Signposts.switcherHintSkip, "swiped")
    }

    /// Only while needed, so the root view's hit test otherwise costs one check.
    private func updateTouchWatch() {
        browser?.watchTouches(for: .swipeUp, armed?.isOver == true || playing)
    }

    private func disarm() {
        countdown?.cancel()
        countdown = nil
        armed = nil
    }

    private func skip(_ reason: String) {
        disarm()
        Signposts.signposter.emitEvent(Signposts.switcherHintSkip, "\(reason, privacy: .public)")
        BarLog.record("hint-skip-\(reason)")
    }

    private func startCountdown() {
        countdown?.cancel()
        countdown = Task { [weak self] in
            await self?.awaitMoment()
        }
    }

    /// Waits for the act's menu to go (and a New Tab's search sheet: its spring's last frames run past the page's load), then the settle.
    private func awaitMoment() async {
        guard let act = armed else { return }
        let deadline = ContinuousClock.now + .seconds(FixedChoices.switcherHintWindow)
        while MenuPresence.isOpen || browser?.closingSearchSheet == true {
            guard ContinuousClock.now < deadline else { return skip(SwitcherHintMoment.Skip.covered.rawValue) }
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return }
        }
        try? await Task.sleep(for: .seconds(Self.settle))
        guard !Task.isCancelled else { return }
        guard let browser else { return disarm() }
        if let reason = moment(browser, act: act).skip { return skip(reason.rawValue) }
        disarm()
        play(browser)
    }

    private func moment(_ browser: BrowserViewController, act: Act) -> SwitcherHintMoment {
        let rules = browser.rules
        let scroll = browser.pageScrollView
        return SwitcherHintMoment(
            quietSettings: Motion.prefersCrossfade || UIAccessibility.isVoiceOverRunning,
            // A tab in front may have redirected since its load: the tab is what counts.
            samePage: browser.currentTab?.id == act.tab && (act.inFront || browser.currentTab?.url == act.url),
            fingerDown: browser.screenTouches.isDown,
            scrolling: scroll.map { $0.isTracking || $0.isDragging || $0.isDecelerating } ?? false,
            covered: browser.presentedViewController != nil || browser.isEditingAddress || MenuPresence.isOpen
                || browser.isKeyboardShowing || browser.isShowingGallery || browser.tabsUI.swipe.isActive,
            barAtRest: browser.view.window != nil && browser.usesSingleRow && rules.barGrabber == .shown
                && rules.swipeUpOpensGallery && rules.state.others > 0 && browser.collapseProgress == 0
                && !browser.isChromeSnapping,
            pageLoaded: rules.state.hasPage && rules.state.condition == .loaded
        )
    }

    private func play(_ browser: BrowserViewController) {
        playing = true
        let blocker = browser.tabsUI.swipe.playHint { [weak self] shown in
            self?.playing = false
            guard shown, let self else { return }
            Self.shownThisLaunch = true
            var record = SwitcherHintRecord.load(from: self.defaults)
            record.didShow()
            record.save(to: self.defaults)
            if record.isRetired { Signposts.signposter.emitEvent(Signposts.switcherHintSkip, "count") }
        }
        if let blocker {
            playing = false
            skip("state-\(blocker)")
        }
    }
}
#endif
