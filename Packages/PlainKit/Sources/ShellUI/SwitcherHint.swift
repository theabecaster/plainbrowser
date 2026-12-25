#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Foundation
import PerfSignposts
import UIKit
import WebEngine

/// The taught swipe up (lead, 2026-12-11; docs/ui-motion.md, "The taught swipe up"): the page
/// starts toward its card with the switcher showing behind it, then settles back, as a swipe up
/// let go early does (`TabSwipe.playHint`, the swipe's own transition: a bare gap behind the page
/// would teach nothing). Form and motion, never words.
///
/// It never starts at a moment the person did not choose, and never costs a touch:
/// - Only the person's own act arms it: every way they make another tab in this launch (lead,
///   2026-12-11): Open in Background, Open in New Tab, New Tab (the sheet, the hold menu, the
///   keyboard, the swipe past the last tab) and a link their tap opens in a new tab
///   (`target=_blank`). Tabs restored at launch, synced or opened by a page by itself never do.
/// - Its one moment is right after that act is over. A tab put behind the page: once the act's
///   menu has gone (`FixedChoices.switcherHintWindow` for it to go). A tab brought to the front:
///   once that tab's first page has loaded and a New Tab's sheet has closed into the pill. The arming lasts through the field, the typing and the
///   go of a New Tab, and the touches of the act (typing, a suggestion, a favourite) never skip
///   it. No clock on that load (lead, 2026-12-11: a slow network must not cost the lesson; the
///   quiet-screen check protects the person): it lasts until the load finishes or fails, and a
///   failed load skips it. Leaving that tab, closing it or opening the switcher first skips it.
/// - Then `FixedChoices.switcherHintSettle`, and it starts only on a quiet screen
///   (`SwitcherHintMoment`): no finger, no scroll or glide, no sheet, menu or keyboard, the bar
///   expanded and still. Otherwise it skips, never waits to start later; the next tab the person
///   opens is the next try. A touch in the settle skips it.
/// - A touch while it plays lands the page at rest and takes the switcher away in that frame,
///   before UIKit picks the touch's view (`BrowserRootView`), so the touch is the page's as if
///   nothing had played (`TabSwipe.yieldHint`).
///
/// At most `FixedChoices.switcherHintMaxShows` times in all, once per launch, and never again once
/// a swipe up has opened the switcher (`SwitcherHintRecord`). Off in UI tests and perf runs unless
/// `-PlainSwitcherHint` asks for it.
@MainActor
final class SwitcherHint {
    weak var browser: BrowserViewController?
    /// The act armed and not yet at its moment.
    private var armed: Act? {
        didSet { updateTouchWatch() }
    }
    /// The settle before the moment (and, for a tab put behind, the wait for the act's menu).
    private var countdown: Task<Void, Never>?
    /// The motion is on screen.
    private var playing = false {
        didSet { updateTouchWatch() }
    }
    private static var shownThisLaunch = false
    /// It waits for its moment or plays: no other lesson comes now.
    var isPendingOrPlaying: Bool { armed != nil || playing }

    /// The tab the act was about, and how far the act has got.
    private struct Act {
        let tab: TabID?
        /// The page on screen for a tab put behind: another page at the moment means it passed.
        let url: URL?
        let at: ContinuousClock.Instant
        /// A tab brought to the front: the act is over once its first page has loaded.
        let inFront: Bool
        /// That page's load began (the go of a New Tab, a link's new tab), so its end is the act's.
        var loadBegan: Bool
        /// The act is over: the settle runs, and a touch now skips it.
        var isOver: Bool
    }

    /// How the person made the tab.
    enum Placement {
        /// Behind the page on screen (Open in Background).
        case behind
        /// On screen, in front (New Tab, Open in New Tab, a link's new tab).
        case inFront
    }

    /// Whether this launch may show it at all.
    static var isEnabled: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-PlainSwitcherHint") { return true }
        return !arguments.contains { $0.hasPrefix("-Plain") }
    }

    private var defaults: UserDefaults { TestIsolation.defaults }

    /// The settle; a UI test may ask for a longer one (`-PlainSwitcherHintSettle <seconds>`), so
    /// it can touch the screen or move the bar before the moment comes.
    private static var settle: Double {
        let arguments = ProcessInfo.processInfo.arguments
        guard TestIsolation.isActive, let index = arguments.firstIndex(of: "-PlainSwitcherHintSettle"),
              index + 1 < arguments.count, let seconds = Double(arguments[index + 1]) else { return FixedChoices.switcherHintSettle }
        return seconds
    }

    /// The person made another tab: the act that arms it. Call it once the tab is placed (shown,
    /// for `.inFront`).
    func personOpenedTab(_ placement: Placement) {
        guard let browser, Self.isEnabled,
              SwitcherHintRecord.load(from: defaults).mayShow(shownThisLaunch: Self.shownThisLaunch)
        else { return }
        countdown?.cancel()
        countdown = nil
        let inFront = placement == .inFront
        // A link's new tab may be loading already: its load began with the act.
        armed = Act(
            tab: browser.currentTab?.id, url: browser.currentTab?.url, at: .now, inFront: inFront,
            loadBegan: inFront && browser.currentTab?.isLoading == true, isOver: !inFront
        )
        if !inFront { startCountdown() }
    }

    /// The tab on screen changed its state (`tabChanged`): a tab brought to the front by the act
    /// began or finished its first load, or another tab took the screen.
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

    /// A touch is landing (`BrowserRootView`, before it is hit-tested; it hears of touches only
    /// once the act is over or while the motion plays). In the settle: skipped. While it plays:
    /// the page is theirs.
    func touchLanding() {
        if armed?.isOver == true { skip("touch") }
        browser?.tabsUI.swipe.yieldHint()
    }

    /// The user scrolled, or the switcher opened, before the moment. A scroll while a tab in front
    /// still loads is part of the act; the switcher always skips it.
    func momentPassed(_ reason: StaticString) {
        guard let act = armed, act.isOver || "\(reason)" == "switcher" else { return }
        skip("\(reason)")
    }

    /// A swipe up opened the switcher: retired for good.
    func swipeOpenedSwitcher() {
        disarm()
        var record = SwitcherHintRecord.load(from: defaults)
        guard !record.isRetired else { return }
        record.swipeOpenedSwitcher()
        record.save(to: defaults)
        Signposts.signposter.emitEvent(Signposts.switcherHintSkip, "swiped")
    }

    /// The root view hears of touches only once an act is over and waits for its moment, or while
    /// the motion plays: otherwise its hit test costs one bool check
    /// (`BrowserRootView.lessons`).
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

    /// Waits for the act's menu to go (and, for a New Tab, its search sheet to finish closing
    /// into the pill: its spring's last frames run past the page's load), then the settle, then
    /// decides once.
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

    /// The screen now, for `SwitcherHintMoment`.
    private func moment(_ browser: BrowserViewController, act: Act) -> SwitcherHintMoment {
        let rules = browser.rules
        let scroll = browser.pageScrollView
        return SwitcherHintMoment(
            quietSettings: Motion.prefersCrossfade || UIAccessibility.isVoiceOverRunning,
            // A tab in front may have moved on since its load (a redirect): the tab is what counts.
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
