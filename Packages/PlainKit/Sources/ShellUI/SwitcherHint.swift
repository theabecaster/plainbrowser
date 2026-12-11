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
/// - Only the person's own act arms it: a tab they put behind the page (Open in Background). Tabs
///   restored at launch, synced or opened by a page never do.
/// - Its one moment is right after that act: `FixedChoices.switcherHintSettle` after the act's
///   menu has gone (that menu has `FixedChoices.switcherHintWindow` to go). Then it starts only on
///   a quiet screen (`SwitcherHintMoment`): no finger, no scroll or glide, no sheet, menu or
///   keyboard, the bar expanded and still. Otherwise it skips, never waits to start later; the
///   next tab the person opens is the next try. A touch between the act and the moment skips it.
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
    /// The act waiting for its moment.
    private var pending: Task<Void, Never>?
    private static var shownThisLaunch = false

    /// The page on screen when the person acted: another page at the moment means it passed.
    private struct Act {
        let tab: TabID?
        let url: URL?
        let at: ContinuousClock.Instant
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

    /// The person put a tab behind the page on screen: the one act that arms it.
    func personOpenedTab() {
        guard let browser, Self.isEnabled, browser.rules.tabsSlotIsGrabber,
              SwitcherHintRecord.load(from: defaults).mayShow(shownThisLaunch: Self.shownThisLaunch)
        else { return }
        let act = Act(tab: browser.currentTab?.id, url: browser.currentTab?.url, at: .now)
        pending?.cancel()
        pending = Task { [weak self] in
            await self?.awaitMoment(act)
        }
    }

    /// A touch is landing (`BrowserRootView`, before it is hit-tested). Between the act and the
    /// moment, the person is doing something else: skipped. While it plays: the page is theirs.
    func touchLanding() {
        if pending != nil { skip("touch") }
        browser?.tabsUI.swipe.yieldHint()
    }

    /// The user scrolled or the page changed before the moment: skipped.
    func momentPassed(_ reason: StaticString) {
        guard pending != nil else { return }
        skip("\(reason)")
    }

    /// A swipe up opened the switcher: retired for good.
    func swipeOpenedSwitcher() {
        cancelPending()
        var record = SwitcherHintRecord.load(from: defaults)
        guard !record.isRetired else { return }
        record.swipeOpenedSwitcher()
        record.save(to: defaults)
        Signposts.signposter.emitEvent(Signposts.switcherHintSkip, "swiped")
    }

    private func cancelPending() {
        pending?.cancel()
        pending = nil
    }

    private func skip(_ reason: String) {
        cancelPending()
        Signposts.signposter.emitEvent(Signposts.switcherHintSkip, "\(reason, privacy: .public)")
        BarLog.record("hint-skip-\(reason)")
    }

    /// Waits for the act's menu to go, then the settle, then decides once.
    private func awaitMoment(_ act: Act) async {
        let deadline = act.at + .seconds(FixedChoices.switcherHintWindow)
        while MenuPresence.isOpen {
            guard ContinuousClock.now < deadline else { return skip(SwitcherHintMoment.Skip.covered.rawValue) }
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return }
        }
        try? await Task.sleep(for: .seconds(Self.settle))
        guard !Task.isCancelled, let browser else { return }
        if let reason = moment(browser, act: act).skip { return skip(reason.rawValue) }
        pending = nil
        play(browser)
    }

    /// The screen now, for `SwitcherHintMoment`.
    private func moment(_ browser: BrowserViewController, act: Act) -> SwitcherHintMoment {
        let rules = browser.rules
        let scroll = browser.pageScrollView
        return SwitcherHintMoment(
            quietSettings: Motion.prefersCrossfade || UIAccessibility.isVoiceOverRunning,
            samePage: browser.currentTab?.id == act.tab && browser.currentTab?.url == act.url,
            fingerDown: browser.screenTouches.isDown,
            scrolling: scroll.map { $0.isTracking || $0.isDragging || $0.isDecelerating } ?? false,
            covered: browser.presentedViewController != nil || browser.isEditingAddress || MenuPresence.isOpen
                || browser.isKeyboardShowing || browser.isShowingGallery || browser.tabsUI.swipe.isActive,
            barAtRest: browser.view.window != nil && browser.usesSingleRow && rules.barGrabber == .shown
                && rules.swipeUpOpensGallery && rules.state.others > 0 && browser.collapseProgress == 0
                && !browser.isChromeSnapping,
            pageLoaded: rules.state.condition == .loaded
        )
    }

    private func play(_ browser: BrowserViewController) {
        let started = browser.tabsUI.swipe.playHint { [weak self] shown in
            guard shown, let self else { return }
            Self.shownThisLaunch = true
            var record = SwitcherHintRecord.load(from: self.defaults)
            record.didShow()
            record.save(to: self.defaults)
            if record.isRetired { Signposts.signposter.emitEvent(Signposts.switcherHintSkip, "count") }
        }
        if !started { skip("state") }
    }
}
#endif
