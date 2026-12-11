#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Foundation
import PerfSignposts
import UIKit
import WebEngine

/// The taught swipe up (lead, 2026-12-11; docs/ui-motion.md, "The taught swipe up"): the first time
/// there is somewhere to switch to, the page starts toward its card with the switcher showing
/// behind it, then settles back, as a swipe up let go early does (`TabSwipe.playHint`, the swipe's
/// own transition: a bare gap behind the page would teach nothing). Form and motion, never words.
///
/// It arms when another tab opens while a page shows (a link opened in the background, the first
/// moment the switcher has a second card). It runs once the screen has been calm for
/// `FixedChoices.switcherHintCalm`: the page loaded, the bar expanded, no finger on the bar, the
/// toast gone, no sheet. If the moment passes first (the user scrolled, typed or went to another
/// page, or `FixedChoices.switcherHintWindow` went by), it is skipped, never shown late. At most
/// `FixedChoices.switcherHintMaxShows` times in all, once per launch, and never again once a swipe
/// up has opened the switcher (`SwitcherHintRecord`). Not under Reduce Motion or VoiceOver; off in
/// UI tests and perf runs unless `-PlainSwitcherHint` asks for it.
@MainActor
final class SwitcherHint {
    weak var browser: BrowserViewController?
    private var lastOthers: Int?
    private var moment: Moment?
    private var watch: Task<Void, Never>?
    private static var shownThisLaunch = false

    /// What was on screen when it armed: another page there means the moment has passed.
    private struct Moment {
        let tab: TabID?
        let url: URL?
        let armed: ContinuousClock.Instant
    }

    /// Whether this launch may show it at all.
    static var isEnabled: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-PlainSwitcherHint") { return true }
        return !arguments.contains { $0.hasPrefix("-Plain") }
    }

    private var defaults: UserDefaults { TestIsolation.defaults }

    /// The tab list changed: a tab more than before, with a page on screen, arms it.
    func tabsChanged() {
        guard let browser else { return }
        let rules = browser.rules
        let others = rules.state.others
        defer { lastOthers = others }
        guard let last = lastOthers, others > last, rules.state.hasPage, rules.tabsSlotIsGrabber,
              Self.isEnabled, SwitcherHintRecord.load(from: defaults).mayShow(shownThisLaunch: Self.shownThisLaunch)
        else { return }
        arm(browser)
    }

    /// The user scrolled, typed or the page changed: the moment has passed.
    func momentPassed(_ reason: StaticString) {
        guard moment != nil else { return }
        Signposts.signposter.emitEvent(Signposts.switcherHintSkip, "\(reason)")
        disarm()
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

    private func arm(_ browser: BrowserViewController) {
        disarm()
        moment = Moment(tab: browser.currentTab?.id, url: browser.currentTab?.url, armed: .now)
        watch = Task { [weak self] in
            await self?.waitForCalm()
        }
    }

    private func disarm() {
        watch?.cancel()
        watch = nil
        moment = nil
    }

    /// Polls a few times a second (cheap reads, on the main actor) until the screen has been calm
    /// long enough, or the moment passes.
    private func waitForCalm() async {
        let step = Duration.milliseconds(200)
        let calmNeeded = Duration.seconds(FixedChoices.switcherHintCalm)
        let window = Duration.seconds(FixedChoices.switcherHintWindow)
        var calmSince: ContinuousClock.Instant?
        while !Task.isCancelled {
            try? await Task.sleep(for: step)
            guard !Task.isCancelled, let browser, let moment else { return }
            if moment.armed.duration(to: .now) > window { return momentPassed("window") }
            switch check(browser, moment: moment) {
            case .passed(let reason): return momentPassed(reason)
            case .busy: calmSince = nil
            case .calm:
                let since = calmSince ?? .now
                calmSince = since
                if since.duration(to: .now) >= calmNeeded { return play(browser) }
            }
        }
    }

    private enum Check {
        case calm, busy
        case passed(StaticString)
    }

    private func check(_ browser: BrowserViewController, moment: Moment) -> Check {
        // Another page or tab on screen, or the field open: the moment is gone.
        guard browser.currentTab?.id == moment.tab, browser.currentTab?.url == moment.url else { return .passed("navigated") }
        if browser.isEditingAddress { return .passed("typed") }
        if Motion.prefersCrossfade || UIAccessibility.isVoiceOverRunning { return .passed("settings") }
        let rules = browser.rules
        guard browser.view.window != nil, browser.usesSingleRow, rules.barGrabber == .shown, rules.swipeUpOpensGallery,
              rules.state.condition == .loaded, browser.collapseProgress == 0, !browser.barTouches.isDown,
              !browser.grabberTouchZone.touches.isDown, !browser.tabsUI.toast.isShowing,
              browser.presentedViewController == nil, !browser.isShowingGallery, !browser.tabsUI.swipe.isActive
        else { return .busy }
        return .calm
    }

    private func play(_ browser: BrowserViewController) {
        disarm()
        let started = browser.tabsUI.swipe.playHint { [weak self] shown in
            guard shown, let self else { return }
            Self.shownThisLaunch = true
            var record = SwitcherHintRecord.load(from: self.defaults)
            record.didShow()
            record.save(to: self.defaults)
            if record.isRetired { Signposts.signposter.emitEvent(Signposts.switcherHintSkip, "count") }
        }
        if !started { Signposts.signposter.emitEvent(Signposts.switcherHintSkip, "state") }
    }
}
#endif
