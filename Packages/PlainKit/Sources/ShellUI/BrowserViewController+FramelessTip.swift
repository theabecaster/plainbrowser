#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit
import WebEngine

/// The lesson that the address can be pushed off its edge (docs/state-rules.md, "Frameless"; docs/ui-motion.md,
/// "The dip"): the address dips toward its edge twice, with a line of words beside the bar. It comes to a still
/// screen, takes no touch but its ×, and changes nothing of the bar: the dip is drawn over where it rests.
@MainActor
enum FramelessTip {
    /// One for all windows.
    fileprivate static var launch = FramelessTipLaunch()

    /// Off in UI tests and perf runs unless `-PlainFramelessTip` asks for it, as the taught swipe up.
    private static let isEnabled: Bool = {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("-PlainFramelessTip") || !arguments.contains { $0.hasPrefix("-Plain") }
    }()

    /// Read once a launch, never before its first frame, then kept here as it changes. Set from
    /// outside by a test only: it is the process's, and another suite may have read it.
    static var loadedRecord: FramelessTipRecord?
    private static var record: FramelessTipRecord {
        if let loadedRecord { return loadedRecord }
        let record = FramelessTipRecord.load(from: TestIsolation.defaults)
        loadedRecord = record
        return record
    }

    static var mayShow: Bool { isEnabled && launch.mayShow && !record.isRetired }
    /// Not `mayShow`: that is false for the one that is up.
    static var isLearned: Bool { record.isRetired }

    fileprivate static func change(_ change: (inout FramelessTipRecord) -> Void) {
        var changed = record
        change(&changed)
        guard changed != record else { return }
        loadedRecord = changed
        changed.save(to: TestIsolation.defaults)
    }
}

nonisolated struct FramelessTipPage: Equatable, Sendable {
    let tab: TabID
    let navigation: Int
}

/// The lesson in one window.
struct FramelessTipState {
    /// It is up since then.
    fileprivate(set) var since: ContinuousClock.Instant?
    /// The screen is being watched for its moment, or for the end of it.
    fileprivate(set) var watch: Task<Void, Never>?
    /// How long the screen has been still. Whatever moves it starts it over.
    fileprivate var wait = FramelessTipWait<FramelessTipPage>()
    fileprivate var dips = 0
}

extension BrowserViewController {
    private static let framelessTipID = "framelessTip"
    private static let framelessDipKey = "framelessDip"

    private static func framelessTipWords(onTop: Bool) -> String {
        onTop ? String(localized: "Push the address bar up to hide controls") : String(localized: "Push the address bar down to hide controls")
    }

    /// The whole bar is here, on a page that may be alone: once both have been still for a moment the lesson comes.
    /// Called at every such change; it costs nothing once the lesson is done.
    func awaitFramelessTip() {
        // The record is read last: before the first frame there is no window in front.
        guard framelessUI.tip.watch == nil, framelessUI.tip.since == nil, mayAwaitFramelessTip, FramelessTip.mayShow else { return }
        framelessUI.tip.wait.interrupt()
        framelessUI.tip.watch = Task { [weak self] in
            var looks = 0
            while let self, FramelessTip.mayShow, mayAwaitFramelessTip, let tab = currentTab {
                let page = FramelessTipPage(tab: tab.id, navigation: tab.navigationCount), isStill = framelessTipMoment.isStill && isToastPlaceFree
                // A page that was there before anybody looked never said that it has drawn something.
                if isStill, !hasFramelessPageDrawn {
                    if await session.pool.firstPaint(in: tab, contentfulOnly: true), tab === currentTab, page.navigation == tab.navigationCount {
                        noteFramelessPageDrawn()
                    }
                } else if framelessUI.tip.wait.look(isStill ? page : nil) {
                    return showFramelessTip()
                }
                looks += 1
                // A page whose moment does not come is asked less, but for the still second itself.
                let isOften = looks < 80 || framelessUI.tip.wait.isRunning
                try? await Task.sleep(for: .seconds(isOften ? FixedChoices.framelessTipLook : FixedChoices.framelessTipLook * 10))
            }
            self?.framelessUI.tip.watch = nil
        }
    }

    /// What it waits for can still come here without anybody asking again.
    private var mayAwaitFramelessTip: Bool {
        view.window?.windowScene?.activationState == .foregroundActive && chromeRest == .expanded && mayHideControls(evenIfBehind: true)
    }

    private var framelessTipMoment: FramelessTipMoment {
        var moment = FramelessTipMoment()
        moment.mayHide = mayHideControls
        moment.isCovered = presentedViewController != nil || isUnderPresentation || MenuPresence.isOpen || darkPagesUI.suggestion?.isShowing == true
            || (chromeOnTop && inAppNoticeUI.queue.shown != nil)
        moment.hasWholeBar = chromeRest == .expanded && collapseProgress == 0 && !isChromeSnapping && isBarFree
        moment.isMoving = screenTouches.isDown || duo.isResizing || tabsUI.swipe.isActive || tabsUI.swipe.isSwitchingTabs
            || pageScrollView.map { $0.isMovedByReader || $0.isZooming } ?? true
        moment.isLearned = FramelessTip.isLearned
        moment.hasOtherLesson = switcherHint.isPendingOrPlaying
        moment.screensToScroll = pageScrollView.map { Double(($0.contentSize.height - $0.bounds.height) / max(1, $0.bounds.height)) } ?? 0
        return moment
    }

    private var isToastPlaceFree: Bool { tabsUI.toast.isFree && tabsUI.waitingToasts.isEmpty }

    private func showFramelessTip() {
        FramelessTip.launch.begin()
        var words = Toast(
            Self.framelessTipWords(onTop: chromeOnTop),
            button: Toast.Button(String(), symbol: "xmark", accessibilityLabel: String(localized: "Close"), identifier: "framelessTip.close"),
            stay: .timed(.seconds(FixedChoices.framelessTipStay)), id: Self.framelessTipID
        ) { FramelessTip.launch.closed() }
        words.takesOnlyItsButton = true
        words.hangsUnderBar = chromeOnTop
        words.ended = { [weak self] in self?.endFramelessTip() }
        framelessUI.tip.since = .now
        tabsUI.toast.show(words)
        TestIsolation.note("framelessTip")
        dipAddress()
        framelessUI.tip.watch = Task { [weak self] in
            // Whatever changes the screen says so itself where it must be quick; the rest is seen here.
            while let self, framelessUI.tip.since != nil, !Task.isCancelled {
                guard framelessTipMoment.isRight else { return endFramelessTip() }
                try? await Task.sleep(for: .seconds(FixedChoices.framelessTipLook))
            }
        }
    }

    /// Its time is over, something else took its place, or what it speaks of is gone or in use.
    func endFramelessTip() {
        interruptFramelessTip()
        guard let since = framelessUI.tip.since else { return }
        framelessUI.tip.since = nil
        framelessUI.tip.watch?.cancel()
        framelessUI.tip.watch = nil
        stopFramelessDip()
        if FramelessTip.launch.ended(after: since.duration(to: .now) / .seconds(1)) {
            FramelessTip.change { $0.didShow() }
            TestIsolation.note("framelessTipCounted")
        }
        removeToast(Self.framelessTipID)
        awaitFramelessTip()
    }

    /// A finger came down, or something else moved: the still second starts over.
    func interruptFramelessTip() { framelessUI.tip.wait.interrupt() }

    /// The page moves under it: after its time to be read it goes, and at once if the bar goes.
    func framelessTipScrolled() {
        interruptFramelessTip()
        guard let since = framelessUI.tip.since else { return }
        if collapseProgress > 0 || since.duration(to: .now) >= .seconds(FixedChoices.framelessTipRead) { endFramelessTip() }
    }

    /// A push has hidden the controls: nothing is left to teach.
    func framelessPushLearned() {
        FramelessTip.change { $0.pushed() }
        TestIsolation.note("framelessTipRetired")
    }

    // MARK: The dip

    /// Drawn over the address where it rests, by the render server: the bar's state, its neighbours, the page and what
    /// a touch finds stay as they are.
    private func dipAddress() {
        guard !Motion.prefersCrossfade else { return }
        let way = CGFloat(FixedChoices.framelessDip) * (chromeOnTop ? -1 : 1), steps = Int(FramelessDip.duration * 120)
        let dip = CAKeyframeAnimation(keyPath: "transform.translation.y")
        dip.values = (0...steps).map { CGFloat(FramelessDip.share(at: FramelessDip.duration * Double($0) / Double(steps))) * way }
        dip.duration = FramelessDip.duration
        dip.isAdditive = true
        dip.preferredFrameRateRange = SpringDriver.frameRateRange
        // The words are there first.
        dip.beginTime = pill.layer.convertTime(CACurrentMediaTime(), from: nil) + FixedChoices.framelessDipDelay
        framelessUI.tip.dips += 1
        let dips = framelessUI.tip.dips
        watchTouches(for: .dip, true)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            if let self, framelessUI.tip.dips == dips { watchTouches(for: .dip, false) }
        }
        pill.layer.add(dip, forKey: Self.framelessDipKey)
        CATransaction.commit()
    }

    /// A finger comes down, or the bar moves: the address is where it rests, in this frame.
    func stopFramelessDip() {
        guard pill.layer.animation(forKey: Self.framelessDipKey) != nil else { return }
        pill.layer.removeAnimation(forKey: Self.framelessDipKey)
    }

    func watchTouches(for lesson: BrowserRootView.Lessons, _ isOn: Bool) {
        guard let root = viewIfLoaded as? BrowserRootView else { return }
        if isOn { root.lessons.insert(lesson) } else { root.lessons.remove(lesson) }
    }
}
#endif
