#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

/// Gestures on the expanded address bar: a sideways swipe moves between neighbouring tabs, a swipe up opens the gallery, and a push
/// of the address off its own edge (down at the bottom, up at the top) hides the controls. The collapsed bar takes the push alone,
/// beside its tap.
///
/// A sideways swipe tracks the finger 1:1. The neighbour shows as its live web view when it has one, else as a picture kept for the
/// two neighbours only (`TabsUIState.previews`). A finger can grab the settling page mid-flight. Past the last tab a New Tab card
/// rubber-bands in; pulled `FixedChoices.newTabSwipeThreshold` far, it opens a new tab.
final class TabSwipe: NSObject, UIGestureRecognizerDelegate {
    weak var browser: BrowserViewController?
    /// Lands once the page is visibly at rest (`Signposts.visualSettle`), so the hand-off to the new tab does not wait out the spring's
    /// sub-point tail.
    private let driver = SpringDriver(spring: Motion.tabSwitchSpring, restDistance: CGFloat(Signposts.visualSettle))
    private var swipe: Swipe?
    /// Next Tab / Previous Tab presses that came while a switch was running, in order (1 next, -1 previous). None is dropped, and none
    /// is netted against another (at the last tab, Next then Previous is not nothing).
    private var queuedSteps: [Int] = []
    private var isQueuedStepScheduled = false
    /// Between popping a step and starting its slide, so `isSwitchingTabs` never dips to false between consecutive queued switches.
    private var isStartingQueuedStep = false
    /// While `finish(at:)` hands off to the new tab, so `cancelSlide(resume: false)` inside `show(_:)` does not report the switch ended
    /// before `currentTab` is replaced.
    private var isHandingOff = false
    #if DEBUG
    /// Unit tests only: holds the first slide's handoff without the launch argument.
    var holdsEndForTests = false
    /// Unit tests only: when false, a queued press stays behind the held slide, modelling an in-flight spring.
    var releasesHoldOnQueueForTests = true
    /// Unit tests only.
    var onSwitchReportedForTests: ((Bool) -> Void)?
    /// Unit tests only: called with the new current tab's id.
    var onHandoffForTests: ((UUID) -> Void)?
    /// Unit tests only: negative `offset` is toward the next tab; `ended` false is a touch cancelled by the system.
    func dragForTests(_ offset: CGFloat, ended: Bool) {
        beginTabSwipe()
        track(offset)
        release(velocity: 0, ended: ended)
        mode = .none
    }
    /// Isolated Debug test hold at the slide's end (`Swipe.holdsEnd`).
    private var heldFinish: (swipe: Swipe, target: CGFloat, timer: Task<Void, Never>)?
    #endif
    private var galleryTransition: TabGalleryTransition?
    private var galleryLatch = ThresholdLatch(
        threshold: CGFloat(FixedChoices.gallerySwipeCommit), hysteresis: FixedChoices.hapticProgressHysteresis
    )
    private var mode = Mode.none {
        // Whatever takes the bar from a push finds it back in its place.
        didSet { if oldValue == .push, mode != .push { browser?.cancelFramelessPush() } }
    }
    private var startOffset: CGFloat = 0
    private var recognizers: [UIPanGestureRecognizer] = []

    private enum Mode { case none, tabs, gallery, push, bump }
    /// A gesture with nothing to do: the page follows the finger a little on this axis and springs back (docs/state-rules.md,
    /// principle 4).
    private var bumpVertical = false
    private var bumpsDown = false
    /// Where the finger landed on the bar, in the window's root view. A push counts from here: the small phone has few points under its
    /// address.
    private var landedAt: CGFloat = 0
    /// The rules when the finger came down: one read of the tab list per gesture, not per frame.
    private var gestureRules: ControlRules?
    private var preLift: PreLift?

    /// A finger on the phone bar (or the grabber's zone) that may become the swipe up. Until the pan's own start (about 10 pt) nothing
    /// else answers the finger, so the page follows it here, from `FixedChoices.barPreLiftStart` of upward travel on; the pan takes it
    /// from exactly there.
    private struct PreLift {
        /// Where the finger came down, in the browser's view.
        let start: CGPoint
        /// Where the lift began, once it has: translations count from it.
        var anchor: CGPoint?
        /// The page's frame at rest and the card it heads for, in the browser's view.
        var page: CGRect = .zero
        var card: CGRect = .zero
        var interval: OSSignpostIntervalState?
        /// The page clip the lift moved, even if another pane's page is the browser's `pageClip` by then.
        weak var clip: UIView?
    }
    /// The taught swipe up while it runs (`playHint`).
    private var hint: Hint?

    private struct Hint {
        let link: CADisplayLink
        let start: CFTimeInterval
        let interval: OSSignpostIntervalState
        let transition: TabGalleryTransition
        let ended: (Bool) -> Void
        /// Nil while it rises.
        var released: StaticString?
    }

    /// One swipe from a tab toward a neighbour, kept while the page settles so a finger can grab it.
    private final class Swipe {
        let current: Tab
        /// The focused pane's container, taken at the swipe's start: a switch that lands in a split moves the focus, and this one must
        /// still come back to rest.
        let page: UIView
        let interval: OSSignpostIntervalState
        /// From the finger lifting until the page settles (`tab.swipeSettle`).
        var settleInterval: OSSignpostIntervalState?
        var side = 0
        var neighbour: Tab?
        var isNewTabCard = false
        var attachedLive = false
        let preview = UIView()
        var offset: CGFloat = 0
        /// Half the width toward a neighbour, `newTabSwipeThreshold` for the New Tab card (docs/ui-reference.md, "Haptics").
        var latch = ThresholdLatch(threshold: .infinity, hysteresis: FixedChoices.hapticThresholdHysteresis)
        var target: CGFloat?
        #if DEBUG
        /// Isolated Debug tests (`-PlainHoldTabSwitch`): hold at the slide's end until another press queues or
        /// `TestIsolation.tabSwitchHoldLimit` passes. Never set on queued steps.
        var holdsEnd = false
        #endif

        init(current: Tab, page: UIView) {
            self.current = current
            self.page = page
            // Exclusive: one swipe at a time, and the perf gate's XCTOSSignpostMetric matches it.
            interval = Signposts.signposter.beginInterval(Signposts.tabSwipe)
        }
    }

    static let panName = "bar swipe"

    func install(on views: [UIView]) {
        for view in views {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
            pan.name = Self.panName
            pan.delegate = self
            pan.maximumNumberOfTouches = 1
            view.addGestureRecognizer(pan)
            recognizers.append(pan)
        }
    }

    var isActive: Bool { swipe != nil || mode != .none || isPreLifted }
    var isPreLifted: Bool { preLift?.anchor != nil }
    var isSwitchingTabs: Bool { swipe != nil || !queuedSteps.isEmpty || isStartingQueuedStep || isHandingOff }
    var targetTabID: TabID? { swipe?.neighbour?.id }

    /// The swipe's offsets are along the reading direction; this turns them into the screen's x (1, or -1 in a right-to-left layout).
    private var direction: CGFloat {
        browser?.view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
    }

    // MARK: Gesture

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if mode == .none { landedAt = touch.location(in: browser?.view).y }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, let browser, let view = pan.view else { return false }
        let velocity = pan.velocity(in: view)
        if browser.isChromeCollapsed {
            // Off its edge and nowhere else.
            return view === (browser.chromeOnTop ? browser.duo.top.band : browser.pill) && swipe == nil
                && abs(velocity.y) > abs(velocity.x) && (velocity.y < 0) == browser.chromeOnTop && browser.mayPushBar
        }
        guard browser.acceptsBarGestures, view !== browser.duo.top.band else { return false }
        if abs(velocity.x) > abs(velocity.y) {
            return view === browser.pill
        }
        // Not while a sideways swipe is settling. The swipe up starts from the glass beside the pill too; the push off the
        // bar's edge is the pill's alone.
        guard velocity.y != 0, swipe == nil else { return false }
        return view === browser.pill ? velocity.y < 0 || !browser.chromeOnTop : velocity.y < 0 && !browser.chromeOnTop
    }

    @objc func panned(_ pan: UIPanGestureRecognizer) {
        guard let browser, let view = browser.view else { return }
        let translation = pan.translation(in: view)
        let velocity = pan.velocity(in: view)
        switch pan.state {
        case .began:
            let rules = browser.currentRules()
            gestureRules = rules
            let isCompact = browser.isChromeCollapsed
            if !isCompact, abs(velocity.x) > abs(velocity.y) || swipe != nil {
                endPreLift(animated: false, reason: "sideways")
                // A finger takes over from any queued key or menu presses.
                queuedSteps = []
                if rules.barSwipeSwitchesTabs || swipe != nil {
                    beginTabSwipe()
                } else {
                    beginBump(vertical: false)
                }
                reportSwitching()
            } else if isCompact || browser.chromeOnTop || velocity.y > 0 {
                endPreLift(animated: false, reason: "push")
                queuedSteps = []
                reportSwitching()
                if browser.beginFramelessPush(landedAt: landedAt) {
                    mode = .push
                    pan.setTranslation(.zero, in: view)
                } else if !isCompact {
                    beginBump(vertical: true, down: !browser.chromeOnTop)
                }
            } else if rules.swipeUpOpensGallery {
                queuedSteps = []
                reportSwitching()
                mode = .gallery
                galleryLatch.reset()
                Haptic.threshold.prepare(in: view)
                // The first points already moved the page (`preLift`): the transition takes it from there, in the same frame.
                let lifted = handOverPreLift(at: pan.location(in: view))
                galleryTransition = browser.presentGallery(source: "swipe", interactive: true)
                if let lifted {
                    pan.setTranslation(lifted, in: view)
                    trackGallery(lifted)
                } else {
                    // The travel the recognizer needed to begin (about 10 pt) is not the page's: with it, the first update would
                    // move the page that far in one frame.
                    pan.setTranslation(.zero, in: view)
                }
                // The page's bar follows the page after the finger lets go too.
                galleryTransition?.onProgress = { [weak browser] in browser?.setChromeGalleryProgress($0) }
            } else {
                endPreLift(animated: false, reason: "bump")
                queuedSteps = []
                reportSwitching()
                beginBump(vertical: true)
            }
            // Whatever the pan became.
            endPreLift(animated: true, reason: "pan")
        case .changed:
            switch mode {
            case .tabs: track(startOffset + direction * translation.x)
            case .gallery: trackGallery(translation)
            case .push: browser.trackFramelessPush(translation.y * (browser.chromeOnTop ? -1 : 1))
            case .bump: trackBump(translation)
            case .none: break
            }
        case .ended, .cancelled, .failed:
            switch mode {
            case .tabs: release(velocity: pan.state == .ended ? direction * velocity.x : 0, ended: pan.state == .ended)
            case .gallery: releaseGallery(velocity: pan.state == .ended ? velocity : .zero)
            case .push:
                let way: CGFloat = browser.chromeOnTop ? -1 : 1
                browser.releaseFramelessPush(way * (pan.location(in: browser.view).y - landedAt), speed: way * velocity.y, ended: pan.state == .ended)
            case .bump: releaseBump()
            case .none: break
            }
            mode = .none
            gestureRules = nil
        default:
            break
        }
    }

    // MARK: Swipe up: the gallery

    private func trackGallery(_ translation: CGPoint) {
        guard let browser, let transition = galleryTransition else { return }
        let progress = transition.track(translation: translation)
        browser.setChromeGalleryProgress(progress)
        // After the frame is applied: the haptic lands with the page reaching the commit size. Under Reduce Motion this is the
        // only cue that release will open it.
        galleryLatch.update(progress)?.play(in: browser.view)
    }

    private func releaseGallery(velocity: CGPoint) {
        guard let browser, let transition = galleryTransition else { return }
        galleryTransition = nil
        let opens = transition.release(velocity: velocity) == .gallery
        if opens { browser.switcherHint.swipeOpenedSwitcher() }
        // Already announced while the finger was down: silent. A flick that opens it without arming taps; armed and flicked back
        // ticks.
        if opens != galleryLatch.isArmed { (opens ? Haptic.tap : Haptic.selection).play(in: browser.view) }
        galleryLatch.reset()
        // The finger already moved the two bars apart, and `onProgress` goes on. Under Reduce Motion nothing follows a finger: the
        // bar fades to its end with the crossfade.
        if transition.followsFinger {
            browser.chromeFollowsGalleryRun()
        } else {
            browser.setChromeHiddenForGallery(opens, animated: true, staggered: false)
        }
    }

    // MARK: Swipe up: the first points (the phone bar)

    func barTouchDown(_ touch: UITouch) {
        guard let browser else { return }
        // `BrowserRootView` landed the taught motion already, before the touch was hit-tested; this is the backstop.
        if hint != nil { yieldHint() }
        endPreLift(animated: false, reason: "down")
        guard preLiftAllowed(browser) else { return }
        preLift = PreLift(start: touch.location(in: browser.view))
    }

    /// The finger moved before the pan began: past the start line, upward more than sideways, the page follows it.
    func barTouchMoved(_ touch: UITouch) {
        guard let browser, var lift = preLift, mode == .none else { return }
        guard preLiftAllowed(browser) else { return endPreLift(animated: true, reason: "state") }
        let point = touch.location(in: browser.view)
        let delta = CGPoint(x: point.x - lift.start.x, y: point.y - lift.start.y)
        let line = CGFloat(FixedChoices.barPreLiftStart)
        guard let anchor = lift.anchor else {
            if -delta.y >= line, abs(delta.y) > abs(delta.x) {
                lift.anchor = point
                // A return still settling from the last lift is the finger's now.
                browser.pageClip.layer.removeAllAnimations()
                browser.chromeGlass.layer.removeAllAnimations()
                lift.clip = browser.pageClip
                lift.page = browser.pageClip.convert(browser.pageClip.bounds, to: browser.view)
                lift.card = SwitcherPreview.estimatedCard(for: lift.page)
                lift.interval = Signposts.signposter.beginInterval(Signposts.barPreLift)
                preLift = lift
                BarLog.record("lift")
            } else if abs(delta.x) >= line || delta.y >= line {
                preLift = nil
            }
            return
        }
        applyPreLift(CGPoint(x: point.x - anchor.x, y: point.y - anchor.y), lift: lift, browser: browser)
    }

    func barTouchesEnded() {
        endPreLift(animated: true, reason: "lift")
    }

    /// Only where the swipe up runs from the bar: the phone bar, expanded and at rest, nothing over it, and the switcher with a card to
    /// show. Not under Reduce Motion.
    private func preLiftAllowed(_ browser: BrowserViewController) -> Bool {
        preLiftBlocker(browser) == nil
    }

    /// What keeps the first points (and the taught swipe up) from running now; nil: nothing. Named in the bar log.
    private func preLiftBlocker(_ browser: BrowserViewController) -> StaticString? {
        if !browser.usesSingleRow { return "rows" }
        if browser.chromeOnTop { return "top" }
        if Motion.prefersCrossfade { return "crossfade" }
        if swipe != nil { return "swipe" }
        if browser.presentedViewController != nil { return "presented" }
        if browser.isEditingAddress { return "editing" }
        if browser.collapseProgress != 0 { return "collapsed" }
        if !browser.acceptsBarGestures {
            if browser.sheetUI.isLaidOutOpen { return "gestures-sheet" }
            if browser.isShowingGallery { return "gestures-gallery" }
            if browser.isChromeCollapsed { return "gestures-collapsing" }
            return "gestures-rules"
        }
        if !browser.rules.swipeUpOpensGallery { return "rule" }
        if galleryTransition != nil { return "transition" }
        return nil
    }

    /// The page at the swipe's pose for `translation` (from the lift's start), and the bar with it. Transform and alpha only.
    private func applyPreLift(_ translation: CGPoint, lift: PreLift, browser: BrowserViewController) {
        let frame = SwitcherPreview.pageFrame(
            translation: translation, page: lift.page, card: lift.card, topOvershoot: Motion.galleryHeldTopOvershoot
        )
        let scale = frame.width / max(1, lift.page.width)
        UIView.performWithoutAnimation {
            (lift.clip ?? browser.pageClip).transform = CGAffineTransform(
                translationX: frame.midX - lift.page.midX, y: frame.midY - lift.page.midY
            ).scaledBy(x: scale, y: scale)
            browser.setChromeGalleryProgress(
                SwitcherPreview.progress(translationY: translation.y, pageHeight: lift.page.height)
            )
        }
    }

    /// The pan began as the swipe up: the page goes back to rest in the same frame the transition draws it at the finger. Nil when
    /// nothing was lifted.
    private func handOverPreLift(at point: CGPoint) -> CGPoint? {
        guard let lift = preLift, let anchor = lift.anchor, let browser else {
            preLift = nil
            return nil
        }
        preLift = nil
        UIView.performWithoutAnimation { (lift.clip ?? browser.pageClip).transform = .identity }
        // A return of an earlier lift may still run on the bar.
        browser.chromeGlass.layer.removeAllAnimations()
        if let interval = lift.interval { Signposts.signposter.endInterval(Signposts.barPreLift, interval, "swipe") }
        BarLog.record("swipe")
        return CGPoint(x: point.x - anchor.x, y: point.y - anchor.y)
    }

    /// The touch was not a swipe up after all: the page and the bar spring back to rest, or go at once where something else takes the
    /// page now.
    func endPreLift(animated: Bool, reason: StaticString) {
        guard let lift = preLift else { return }
        preLift = nil
        guard lift.anchor != nil, let browser else { return }
        if let interval = lift.interval { Signposts.signposter.endInterval(Signposts.barPreLift, interval, "\(reason)") }
        BarLog.record("rest-\(reason)")
        let clip = lift.clip ?? browser.pageClip
        let restore = {
            clip.transform = .identity
            browser.setChromeGalleryProgress(0)
        }
        if animated, clip.window != nil {
            Motion.animate(Motion.cardReturn, changes: restore)
        } else {
            UIView.performWithoutAnimation(restore)
        }
    }

    // MARK: The taught motion

    /// The swipe up shown with no finger (`SwitcherHint`): the swipe's own transition lifts the page `FixedChoices.switcherHintProgress`
    /// toward its card, then a release short of the commit line carries it back. Nil once it started; else why it could not start now.
    /// `ended` runs once the page is back and the switcher gone, and says whether the lift reached its top.
    func playHint(ended: @escaping (Bool) -> Void) -> StaticString? {
        guard let browser else { return "browser" }
        if hint != nil { return "hint" }
        if preLift != nil { return "lifted" }
        if mode != .none { return "mode" }
        if let blocker = preLiftBlocker(browser) { return blocker }
        if browser.view.window == nil { return "window" }
        let interval = Signposts.signposter.beginInterval(Signposts.switcherHint)
        // The toast of the act stays: the motion answers it.
        guard let transition = browser.presentGallery(source: "hint", interactive: true, keepsToast: true) else {
            Signposts.signposter.endInterval(Signposts.switcherHint, interval, "no switcher")
            return "switcher"
        }
        galleryTransition = transition
        galleryLatch.reset()
        transition.onProgress = { [weak browser] in browser?.setChromeGalleryProgress($0) }
        // A backstop for `yieldHint` from `BrowserRootView`; never a way into the switcher.
        transition.onTapWhileMoving = { [weak self] in self?.yieldHint() }
        mode = .gallery
        BarLog.record("hint")
        let link = CADisplayLink(target: self, selector: #selector(hintFrame(_:)))
        hint = Hint(link: link, start: CACurrentMediaTime(), interval: interval, transition: transition, ended: ended)
        link.add(to: .main, forMode: .common)
        return nil
    }

    @objc private func hintFrame(_ link: CADisplayLink) {
        guard let hint else { return link.invalidate() }
        if hint.transition.isFinished { return finishHint() }
        // The transition carries the page back; wait for it to land.
        if hint.released != nil { return }
        let t = min(1, max(0, (link.targetTimestamp - hint.start) / FixedChoices.switcherHintRise))
        let eased = 1 - pow(1 - t, 3)
        let height = browser?.pageClip.bounds.height ?? 0
        trackGallery(CGPoint(x: 0, y: SwitcherPreview.translationY(
            forProgress: CGFloat(FixedChoices.switcherHintProgress) * eased, pageHeight: height
        )))
        if t >= 1 { releaseHint(reason: "shown") }
    }

    /// Short of the commit line, the transition carries the page back and the switcher away.
    private func releaseHint(reason: StaticString) {
        guard var hint, hint.released == nil else { return }
        hint.released = reason
        self.hint = hint
        if mode == .gallery { mode = .none }
        releaseGallery(velocity: .zero)
    }

    /// A touch is landing while the taught motion plays. Called before UIKit picks the touch's view (`BrowserRootView`): everything is
    /// back at rest in this frame, so the touch reaches the page as if nothing had played.
    func yieldHint() {
        guard var hint else { return }
        BarLog.record("hint-touch-\(Int((CACurrentMediaTime() - hint.start) * 1000))")
        if hint.released == nil {
            hint.released = "touch"
            self.hint = hint
        }
        if galleryTransition === hint.transition { galleryTransition = nil }
        if mode == .gallery { mode = .none }
        galleryLatch.reset()
        // First, so the gallery's end finds the bar shown and fades nothing in.
        UIView.performWithoutAnimation { browser?.setChromeGalleryProgress(0) }
        hint.transition.land(at: .page)
        finishHint()
    }

    private func finishHint() {
        guard let hint else { return }
        self.hint = nil
        hint.link.invalidate()
        if mode == .gallery { mode = .none }
        // Cut short before it let go.
        if galleryTransition === hint.transition { galleryTransition = nil }
        let reason = hint.released ?? "cut"
        Signposts.signposter.endInterval(Signposts.switcherHint, hint.interval, "\(reason)")
        BarLog.record("rest-\(reason)")
        hint.ended(reason.description == "shown")
    }

    // MARK: Nothing there: the bump

    private func beginBump(vertical: Bool, down: Bool = false) {
        browser?.tabsUI.closeCovers.removeAll()
        mode = .bump
        bumpVertical = vertical
        bumpsDown = down
        Haptic.nothingThere.prepare(in: browser?.view)
    }

    private func trackBump(_ translation: CGPoint) {
        guard let browser else { return }
        let travel = !bumpVertical ? translation.x : bumpsDown ? max(translation.y, 0) : min(translation.y, 0)
        let limit = CGFloat(FixedChoices.nothingThereBumpTravel)
        let banded = limit * (1 - 1 / (abs(travel) / limit * 0.5 + 1)) * (travel < 0 ? -1 : 1)
        browser.webContainer.transform = bumpVertical
            ? CGAffineTransform(translationX: 0, y: banded)
            : CGAffineTransform(translationX: banded, y: 0)
    }

    private func releaseBump() {
        guard let browser else { return }
        Haptic.nothingThere.play(in: browser.view)
        Signposts.signposter.emitEvent(Signposts.tabSwipeEnd, "bump")
        let container = browser.webContainer
        Motion.animate(Motion.tabSwitch) { container.transform = .identity }
    }

    // MARK: Sideways: tabs

    private func beginTabSwipe() {
        // The first points of a lift never stay under the next page.
        endPreLift(animated: false, reason: "switch")
        browser?.tabsUI.closeCovers.removeAll()
        mode = .tabs
        if let swipe {
            #if DEBUG
            cancelHeldFinish()
            swipe.holdsEnd = false
            #endif
            // A finger on a settling page takes it from where it is on screen. With nothing beside it the page is rubber-banded,
            // so the spot on screen is turned back into the finger travel that shows it there.
            let shown = driver.stop()
            if swipe.neighbour == nil {
                startOffset = travel(showing: shown, width: swipe.page.bounds.width)
            } else {
                startOffset = shown
            }
            swipe.target = nil
            swipe.offset = startOffset
            // Silently: a grab past the line plays no threshold of its own.
            if let browser, let value = latchValue(swipe, browser: browser) { swipe.latch.sync(value) }
            return
        }
        guard let browser, let current = browser.currentTab else {
            mode = .none
            return
        }
        startOffset = 0
        let swipe = Swipe(current: current, page: browser.webContainer)
        swipe.preview.clipsToBounds = true
        Paper.apply(to: swipe.preview)
        swipe.preview.bounds = swipe.page.bounds
        swipe.preview.center = swipe.page.center
        // Hidden until the finger picks a side: the empty preview would blank the page until the first move arrives.
        swipe.preview.isHidden = true
        browser.pageClip.insertSubview(swipe.preview, aboveSubview: swipe.page)
        self.swipe = swipe
        reportSwitching()
        Haptic.threshold.prepare(in: browser.view)
        Haptic.selection.prepare(in: browser.view)
    }

    /// `offset`: negative toward the next tab.
    private func track(_ offset: CGFloat) {
        guard let swipe, let browser else { return }
        let side = offset < 0 ? 1 : (offset > 0 ? -1 : swipe.side)
        if side != swipe.side { prepare(side: side) }
        swipe.offset = offset
        apply(swipe, browser: browser)
        // From what is on screen after the transform, never the raw finger.
        guard let value = latchValue(swipe, browser: browser) else { return swipe.latch.reset() }
        swipe.latch.update(value)?.play(in: browser.view)
    }

    /// How far into its commit zone the page is on screen; sets the latch's line for what is beside it. nil with nothing beside it.
    private func latchValue(_ swipe: Swipe, browser: BrowserViewController) -> CGFloat? {
        let width = swipe.page.bounds.width
        let shown = displayed(swipe.offset, swipe: swipe, width: width)
        if swipe.neighbour != nil {
            swipe.latch.threshold = width / 2
            return abs(shown)
        }
        if swipe.isNewTabCard {
            swipe.latch.threshold = CGFloat(FixedChoices.newTabSwipeThreshold)
            return -shown
        }
        return nil
    }

    /// The rubber band's inverse: the finger travel that shows the page at `shown`.
    private func travel(showing shown: CGFloat, width: CGFloat) -> CGFloat {
        let width = max(width, 1)
        let band = min(abs(shown) / width, 0.99)
        return (shown < 0 ? -1 : 1) * band / (1 - band) * width / 0.55
    }

    private func displayed(_ offset: CGFloat, swipe: Swipe, width: CGFloat) -> CGFloat {
        if swipe.neighbour != nil { return min(max(offset, -width), width) }
        let sign: CGFloat = offset < 0 ? -1 : 1
        let distance = abs(offset)
        // UIScrollView's rubber band.
        let banded = (1 - 1 / (distance * 0.55 / max(width, 1) + 1)) * width
        return sign * banded
    }

    private func apply(_ swipe: Swipe, browser: BrowserViewController) {
        let width = swipe.page.bounds.width
        let shown = displayed(swipe.offset, swipe: swipe, width: width)
        swipe.page.transform = CGAffineTransform(translationX: direction * shown, y: 0)
        let previewX = direction * (shown + CGFloat(swipe.side) * width)
        swipe.preview.transform = CGAffineTransform(translationX: previewX, y: 0)
        swipe.preview.isHidden = swipe.side == 0 || (swipe.neighbour == nil && !swipe.isNewTabCard)
        browser.pill.slideHost(progress: (swipe.neighbour != nil || swipe.isNewTabCard) ? direction * shown / max(width, 1) : 0)
    }

    private func prepare(side: Int) {
        guard let swipe, let browser else { return }
        clearPreview(swipe, browser: browser)
        swipe.side = side
        let neighbours = browser.session.tabs.neighbours(of: swipe.current.id)
        let id = side > 0 ? neighbours.next : neighbours.previous
        // From bounds and center: a transform already moves the page container.
        swipe.preview.transform = .identity
        swipe.preview.bounds = swipe.page.bounds
        swipe.preview.center = swipe.page.center
        if let id {
            let tab = browser.session.tabs.tab(id)
            swipe.neighbour = tab
            // An empty tab's page is its start screen, which the shell draws: its picture moves in, never its blank web view.
            if tab.tier != .discarded, !browser.session.tabs.isEmpty(id) {
                // Re-parented, no reload.
                browser.session.pool.attach(tab, to: swipe.preview)
                swipe.attachedLive = true
                if let ground = browser.statusGround(for: tab, width: swipe.preview.bounds.width) {
                    swipe.preview.addSubview(ground)
                }
            } else {
                swipe.preview.addSubview(browser.tabPicture(for: id, size: swipe.preview.bounds.size))
            }
            browser.pill.beginHostSlide(to: tab.url)
        } else if side > 0, (gestureRules ?? browser.currentRules()).offersNewTabCard {
            swipe.isNewTabCard = true
            swipe.preview.addSubview(NewTabCard(frame: swipe.preview.bounds, isPrivate: browser.currentTab?.isPrivate == true))
            browser.pill.beginHostSlide(to: nil)
        }
    }

    private func clearPreview(_ swipe: Swipe, browser: BrowserViewController) {
        if swipe.attachedLive, let neighbour = swipe.neighbour {
            browser.session.pool.detach(neighbour)
        }
        swipe.attachedLive = false
        swipe.neighbour = nil
        swipe.isNewTabCard = false
        swipe.preview.subviews.forEach { $0.removeFromSuperview() }
        browser.pill.endHostSlide()
    }

    /// `ended` false (the system cancelled the touch): nothing commits and the page springs back.
    private func release(velocity: CGFloat, ended: Bool = true) {
        guard let swipe, let browser else { return }
        let width = swipe.page.bounds.width
        // UIScrollView's normal deceleration.
        let rate = UIScrollView.DecelerationRate.normal.rawValue
        let projected = swipe.offset + velocity / 1000 * rate / (1 - rate)
        var target: CGFloat = 0
        if ended, swipe.neighbour != nil, swipe.side != 0, abs(projected) > width / 2,
           (projected < 0) == (swipe.side > 0) {
            target = -CGFloat(swipe.side) * width
        } else if swipe.isNewTabCard, swipe.latch.isArmed, ended, velocity < FixedChoices.galleryFlickSpeed {
            target = -width
        }
        // One haptic per outcome, as the spring starts (docs/ui-reference.md, "Haptics"): armed and committing is already
        // announced; a flick that commits without arming ticks (a new tab: taps); armed and springing back ticks.
        let commits = target != 0
        if commits != swipe.latch.isArmed {
            (commits && swipe.isNewTabCard ? Haptic.tap : Haptic.selection).play(in: browser.view)
        } else if !commits, swipe.side != 0, swipe.neighbour == nil, !swipe.isNewTabCard {
            Haptic.nothingThere.play(in: browser.view)
        }
        swipe.latch.reset()
        swipe.settleInterval = Signposts.signposter.beginInterval(Signposts.tabSwipeSettle)
        settle(to: target, velocity: velocity)
    }

    /// 0 back, ±width onto the neighbour or card.
    private func settle(to target: CGFloat, velocity: CGFloat) {
        guard let swipe, let browser else { return }
        let width = swipe.page.bounds.width
        swipe.target = target
        // The rubber band is undone first: the spring runs in on-screen points.
        if swipe.neighbour == nil { swipe.offset = displayed(swipe.offset, swipe: swipe, width: width) }
        if swipe.isNewTabCard {
            swipe.neighbour = nil
        }
        driver.jump(to: swipe.offset)
        let isCard = swipe.isNewTabCard
        let direction = direction
        driver.animate(to: target, velocity: velocity, in: browser.view, onFrame: { [weak self] value in
            guard let self, let swipe = self.swipe, let browser = self.browser else { return }
            swipe.offset = value
            if isCard {
                // 1:1 now, not the band.
                swipe.page.transform = CGAffineTransform(translationX: direction * value, y: 0)
                swipe.preview.transform = CGAffineTransform(translationX: direction * (value + width), y: 0)
                browser.pill.slideHost(progress: direction * value / max(width, 1))
            } else {
                self.apply(swipe, browser: browser)
            }
        }, completion: { [weak self] in
            self?.slideEnded(at: target)
        })
    }

    private func slideEnded(at target: CGFloat) {
        #if DEBUG
        if let swipe, swipe.holdsEnd, queuedSteps.isEmpty {
            holdFinish(at: target, for: swipe)
            return
        }
        #endif
        finish(at: target)
    }

    #if DEBUG
    private func holdFinish(at target: CGFloat, for swipe: Swipe) {
        cancelHeldFinish()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: TestIsolation.tabSwitchHoldLimit)
            guard !Task.isCancelled else { return }
            self?.releaseHeldFinish()
        }
        heldFinish = (swipe: swipe, target: target, timer: timer)
    }

    private func releaseHeldFinish() {
        guard let held = heldFinish else { return }
        heldFinish = nil
        held.timer.cancel()
        guard swipe === held.swipe else { return }
        finish(at: held.target)
    }

    private func cancelHeldFinish() {
        heldFinish?.timer.cancel()
        heldFinish = nil
    }
    #endif

    private func finish(at target: CGFloat) {
        #if DEBUG
        cancelHeldFinish()
        #endif
        guard let swipe, let browser else { return }
        self.swipe = nil
        isHandingOff = true
        var handedOff = false
        defer {
            isHandingOff = false
            if !queuedSteps.isEmpty, !browser.duo.isResizing { runQueuedStep() }
            if !reportSwitching(), handedOff { browser.tabSwitchStateDidChange() }
        }
        let signposter = Signposts.signposter
        let tabs = browser.session.tabs
        if target != 0, let neighbour = swipe.neighbour,
           tabs.entry(neighbour.id) != nil, tabs.store.windowID(of: neighbour.id) == tabs.windowID {
            // No haptic here: the release played it as the spring started.
            let cover = swipe.attachedLive ? nil : swipe.preview.subviews.first
            let handoff = signposter.beginInterval(Signposts.tabSwipeHandoff)
            browser.completeTabSwipe(to: neighbour, cover: cover)
            handedOff = true
            reset(swipe, browser: browser, detachingNeighbour: false)
            signposter.endInterval(Signposts.tabSwipeHandoff, handoff)
            signposter.endInterval(Signposts.tabSwipe, swipe.interval)
            if let settle = swipe.settleInterval { signposter.endInterval(Signposts.tabSwipeSettle, settle) }
            signposter.emitEvent(Signposts.tabSwipeEnd, "switched")
            #if DEBUG
            if let id = browser.currentTab?.id { onHandoffForTests?(id) }
            #endif
        } else if target != 0, swipe.isNewTabCard {
            reset(swipe, browser: browser, detachingNeighbour: false)
            browser.openNewTabFromSwipe()
            handedOff = true
            signposter.endInterval(Signposts.tabSwipe, swipe.interval)
            if let settle = swipe.settleInterval { signposter.endInterval(Signposts.tabSwipeSettle, settle) }
            signposter.emitEvent(Signposts.tabSwipeEnd, "newTab")
            #if DEBUG
            if let id = browser.currentTab?.id { onHandoffForTests?(id) }
            #endif
        } else {
            reset(swipe, browser: browser, detachingNeighbour: true)
            signposter.endInterval(Signposts.tabSwipe, swipe.interval)
            if let settle = swipe.settleInterval { signposter.endInterval(Signposts.tabSwipeSettle, settle) }
            signposter.emitEvent(Signposts.tabSwipeEnd, "stayed")
        }
    }

    private func reset(_ swipe: Swipe, browser: BrowserViewController, detachingNeighbour: Bool) {
        if detachingNeighbour {
            clearPreview(swipe, browser: browser)
        } else {
            browser.pill.endHostSlide()
        }
        swipe.page.transform = .identity
        swipe.preview.removeFromSuperview()
    }

    /// Next Tab / Previous Tab from the tabs menu or a key: the same motion as a swipe. Pressed while a switch is running (or a window
    /// resize is in flight), it waits its turn (`queuedSteps`).
    func switchTab(side: Int) {
        guard swipe == nil, !isHandingOff, queuedSteps.isEmpty, browser?.duo.isResizing != true else {
            queuedSteps.append(side)
            reportSwitching()
            #if DEBUG
            BrowserWindow.tabSwitchQueued?()
            if browser?.duo.isResizing != true, releasesHoldOnQueueForTests { releaseHeldFinish() }
            #endif
            return
        }
        startSwitch(side: side)
    }

    private func startSwitch(side: Int, fromQueue: Bool = false) {
        guard let browser, let current = browser.currentTab else {
            queuedSteps = []
            isStartingQueuedStep = false
            reportSwitching()
            return
        }
        let neighbours = browser.session.tabs.neighbours(of: current.id)
        let hasNeighbour = (side > 0 ? neighbours.next : neighbours.previous) != nil
        guard hasNeighbour else {
            isStartingQueuedStep = false
            if fromQueue, !queuedSteps.isEmpty {
                runQueuedStep()
            } else {
                reportSwitching()
            }
            return
        }
        // Else the empty search field stays focused over the next tab's page (a queued Previous after New Tab).
        if browser.isEditingAddress { browser.endAddressEditing() }
        beginTabSwipe()
        mode = .none
        isStartingQueuedStep = false
        guard let swipe else {
            reportSwitching()
            return
        }
        #if DEBUG
        swipe.holdsEnd = !fromQueue && (TestIsolation.holdsTabSwitch || holdsEndForTests)
        #endif
        prepare(side: side)
        guard swipe.neighbour != nil else {
            finish(at: 0)
            return
        }
        apply(swipe, browser: browser)
        settle(to: -CGFloat(side) * swipe.page.bounds.width, velocity: 0)
    }

    /// Runs on the next turn of the main loop, so the new tab is in place before it moves again. A step with no neighbour on its side is
    /// dropped and the next runs.
    private func runQueuedStep() {
        guard !isQueuedStepScheduled else { return }
        isQueuedStepScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isQueuedStepScheduled = false
            guard self.swipe == nil, !self.queuedSteps.isEmpty, self.browser?.duo.isResizing != true else { return }
            self.isStartingQueuedStep = true
            defer {
                self.isStartingQueuedStep = false
                self.reportSwitching()
            }
            guard let browser = self.browser, let current = browser.currentTab else {
                self.queuedSteps = []
                return
            }
            let neighbours = browser.session.tabs.neighbours(of: current.id)
            while !self.queuedSteps.isEmpty {
                let side = self.queuedSteps.removeFirst()
                if (side > 0 ? neighbours.next : neighbours.previous) != nil {
                    self.startSwitch(side: side, fromQueue: true)
                    return
                }
            }
        }
    }

    private var reportedSwitching = false
    @discardableResult
    private func reportSwitching() -> Bool {
        let switching = isSwitchingTabs
        guard switching != reportedSwitching else { return false }
        reportedSwitching = switching
        #if DEBUG
        BrowserWindow.tabSwitchChanged?(switching)
        #endif
        browser?.tabSwitchStateDidChange()
        #if DEBUG
        onSwitchReportedForTests?(switching)
        #endif
        return true
    }

    /// Ends the running slide without dropping queued presses. Callers that wait on layout pass `resume: false` and call
    /// `resumeQueuedSteps()` on settle.
    func cancelSlide(resume: Bool = true) {
        #if DEBUG
        cancelHeldFinish()
        #endif
        if let swipe, let browser {
            driver.stop()
            self.swipe = nil
            mode = .none
            reset(swipe, browser: browser, detachingNeighbour: true)
            Signposts.signposter.endInterval(Signposts.tabSwipe, swipe.interval)
            if let settle = swipe.settleInterval { Signposts.signposter.endInterval(Signposts.tabSwipeSettle, settle) }
            Signposts.signposter.emitEvent(Signposts.tabSwipeEnd, "cancelled")
        }
        if resume, !queuedSteps.isEmpty, browser?.duo.isResizing != true { runQueuedStep() }
        reportSwitching()
    }

    func resumeQueuedSteps() {
        guard swipe == nil, !queuedSteps.isEmpty, browser?.duo.isResizing != true else { return }
        runQueuedStep()
    }

    /// Ends any swipe at once, where it would go back (the page is about to change under it), with the presses waiting their turn.
    func cancel() {
        queuedSteps = []
        endPreLift(animated: false, reason: "cancel")
        cancelSlide(resume: false)
    }
}

private final class NewTabCard: UIView {
    /// Looked up once: the card is made during a swipe.
    private static let title = String(localized: "New Tab")

    init(frame: CGRect, isPrivate: Bool) {
        super.init(frame: frame)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if isPrivate { setPrivateLook(true) }
        Paper.apply(to: self, private: isPrivate)
        let symbol = UIImageView(image: UIImage(systemName: "plus.circle", withConfiguration: UIImage.SymbolConfiguration(textStyle: .largeTitle)))
        if isPrivate {
            // Its own colour, not a tint: UIKit's Increase Contrast copy of the tint can come out blue.
            symbol.image = symbol.image?.withTintColor(Palette.privateAccent, renderingMode: .alwaysOriginal)
        } else {
            symbol.tintColor = Palette.accent
        }
        let label = UILabel()
        label.text = Self.title
        label.font = .preferredFont(forTextStyle: .headline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.textSecondary
        let stack = UIStackView(arrangedSubviews: [symbol, label])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = Spacing.s
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            // So it reads while only part of the card shows.
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.xl),
        ])
        accessibilityIdentifier = "newTabCard"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
#endif
