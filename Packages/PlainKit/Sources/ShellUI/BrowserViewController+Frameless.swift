#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import PerfSignposts
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebEngine
import os

/// Frameless mode (docs/research/frameless-plan.md): the page alone on screen. The one owner of its
/// state in this window. From the way in until the return has settled, only frameless moves
/// the chrome: the page's scroll, a load and a snap leave it alone.
final class FramelessUIState {
    enum Phase { case off, entering, on, leaving }

    fileprivate(set) var phase = Phase.off
    /// Counts entries and ends, so what waits for one acts only for its own.
    fileprivate var generation = 0
    /// The paper round the page, and the one progress of the way in and back: 0 the bars, 1 frameless.
    let fold = FrameFoldView()
    /// The paper kept for the next way (`+FramelessPaper`).
    var paper = FramelessPaperState()
    /// `fold` is on its way, the crossfade that stands in for it included.
    fileprivate var isMoving = false
    /// The closed Duo's column is on its way back, and the status items come after it.
    fileprivate(set) var clockWaits = false
    /// The window's size that move began in.
    fileprivate var movingSize = CGSize.zero
    /// The bar on that progress: from where it stood at `since` to `target`.
    fileprivate var bar: (from: CGFloat, target: CGFloat, since: CGFloat)?
    /// A top bar on that progress, where a push had moved it before the paper began: from `from` at `since`.
    fileprivate var band: (from: CGFloat, since: CGFloat)?
    /// A finger pushes the address off its edge: the window's size, the tab, the site and the bar it began with.
    fileprivate var push: (size: CGSize, tab: TabID, origin: FramelessOrigin, onTop: Bool, rest: ChromeRest, path: FramelessPush)?
    /// The bar and the strip are the finger's.
    var isPushed: Bool { push != nil }
    /// The top bar's way back from a push that was let go.
    fileprivate let pushReturn = SpringDriver(spring: Motion.toolbarSnap)
    /// A page at its top as a push let the paper begin: where it stood. It waited for that and moves with it.
    fileprivate var pageTop: CGFloat?
    var placesPageTop: Bool { pageTop != nil }
    /// The closed Duo's column on its way out or in, and its picture for the way back.
    /// Held no longer than they are on screen: they show a page, maybe a private one.
    private(set) var covers: FramelessCovers?
    fileprivate var columnFrame = CGRect.zero
    fileprivate var barPicture: (view: UIView, size: CGSize, look: UIUserInterfaceStyle, isPrivate: Bool)?
    fileprivate var enterInterval: OSSignpostIntervalState?
    fileprivate var leaveInterval: OSSignpostIntervalState?

    /// The page's load, a thin line along the top edge while there is no pill to show it.
    fileprivate let progressLine = ProgressBar.pageLoad()
    /// The way back: a tap on the strip along the bottom edge.
    fileprivate let edgeTap = FramelessEdgeTap()
    /// The lesson of the push (`+FramelessTip`).
    var tip = FramelessTipState()
    /// The page that has drawn something.
    fileprivate var drawn: (tab: TabID, navigation: Int)?
    fileprivate var drawing: Task<Void, Never>?
    /// A field of the page has the focus, as the page says.
    fileprivate var isPageFieldFocused = false
    /// The person put it there: a finger, or the keyboard is or was up for it.
    fileprivate var isFieldByHand = false
    /// When a finger last came down on this page, in the touches' own time.
    fileprivate var pageTouch: TimeInterval?
    /// The keyboard is up for this window's page: it says so where the page cannot.
    fileprivate(set) var isKeyboardUp = false
    /// A page opened this tab, and its load has not begun.
    fileprivate var emptyTab: TabID?
    /// Frameless stepped aside, and comes back by itself: `from` is when it may at the earliest.
    fileprivate var paused: (cause: FramelessPause, use: FramelessControlUse, from: ContinuousClock.Instant?)?
    fileprivate var pauses = FramelessPauses()
    /// Waits for the page to be quiet, once what it stepped aside for is over.
    fileprivate var returning: Task<Void, Never>?
    /// A question that needs the address waits for its answer.
    var hasOpenQuestion = false
    /// The page is being asked whether a field of its has the keys: nothing goes away meanwhile.
    fileprivate var fieldQuestion: Task<Void, Never>?
    /// It did not say: it is asked again after this.
    fileprivate var fieldRetry: Task<Void, Never>?
    /// The page's bottom inset is the strip's height (`insetFramelessEdgeIfSettled`).
    fileprivate(set) var insetsEdge = false

    /// The safe area's top as it was with the status items: a hidden status bar may shorten the
    /// system's, and nothing laid out from it may move. Nil while the system's is right.
    fileprivate(set) var safeTop: CGFloat?
    /// The clock's corner of a top bar's row, kept with `safeTop`: its buttons stay where they are as the clock goes.
    fileprivate(set) var statusCorner: CGRect?
    /// The window's size `safeTop` belongs to.
    fileprivate var safeTopSize = CGSize.zero
    /// The kind of bar held away: a fold, or a window resized across it, brings another one.
    fileprivate var barKind: FramelessBarKind?
    /// The window's size where the system's vertical bar was on at the way in. Off, the system no
    /// longer says that this screen has one, so Plain remembers it for this screen, either way up,
    /// until the bar is back.
    fileprivate(set) var verticalBarSize: CGSize?
    /// Folded to a screen that may have the system's vertical bar: nobody knows before the bar is let on again.
    fileprivate var mayGainColumn = false
    /// The way in or back began with the page's top in sight, which then moves with a top bar.
    fileprivate(set) var movesPageTop = false
    /// The hint shows, at least until then.
    fileprivate var hintUntil: ContinuousClock.Instant?
    /// This entry's hint was asked for, and was on screen long enough to be read.
    fileprivate var hintAsked = false
    fileprivate var hintWasRead = false
    fileprivate var hintReading: Task<Void, Never>?
    /// In place of the last ones, which go now.
    func hold(_ covers: FramelessCovers?) {
        dropCovers()
        self.covers = covers
        covers?.onGone = { [weak self, weak covers] in
            if let self, self.covers === covers { self.covers = nil }
        }
    }

    /// Another tab or mode is about to show, or the motion was cut off: no picture of a page stays.
    func dropCovers() {
        covers?.remove()
        covers = nil
    }

    /// Some of the way in or back is on screen: paper, or a picture.
    var showsMotion: Bool { isMoving || !fold.isHidden || covers?.isShowing == true }
    /// Where the bar goes along with the paper; nil while it moves by itself, or rests.
    var barTarget: CGFloat? { bar?.target }
    /// Something else moves the bar from here on.
    func letBarGo() { bar = nil }
    /// Frameless, or on its way there.
    var isOn: Bool { phase == .entering || phase == .on }
    /// The bars are here for a while only.
    var isPaused: Bool { paused != nil }
    /// Nothing but frameless moves the chrome.
    var ownsChrome: Bool { phase != .off }
}

struct FramelessBarKind: Equatable {
    var onTop: Bool
    var vertical: Bool
}

extension BrowserViewController {
    /// Adds the paper over the page, under the bar, and the way back's tap.
    func installFrameless() {
        let ui = framelessUI
        for subview in [ui.fold, ui.progressLine] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.insertSubview(subview, belowSubview: sheet)
        }
        NSLayoutConstraint.activate([
            ui.fold.topAnchor.constraint(equalTo: view.topAnchor),
            ui.fold.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ui.fold.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            ui.fold.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ui.progressLine.topAnchor.constraint(equalTo: view.topAnchor),
            ui.progressLine.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            ui.progressLine.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ui.progressLine.heightAnchor.constraint(equalToConstant: 2.5),
        ])
        ui.progressLine.isHidden = true
        // On the root view, outside every web view, so no page can hold it back; and a recognizer
        // rather than a view over the page, so everything but a tap stays the page's.
        ui.edgeTap.onTap = { [weak self] in self?.endFrameless(.edge) }
        ui.edgeTap.onPress = { [weak self] isDown in self?.framelessEdgePressed(isDown) }
        // The find bar rests on the strip.
        ui.edgeTap.isCovered = { [weak self] in self.map { $0.isUnderPresentation || $0.isFinding } ?? true }
        ui.edgeTap.isOn = { [weak self] in self?.framelessUI.isOn == true }
        ui.edgeTap.isEnabled = false
        view.addGestureRecognizer(ui.edgeTap)
        NotificationCenter.default.addObserver(
            self, selector: #selector(framelessSceneLeft(_:)), name: UIScene.willDeactivateNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(framelessSceneIsBack(_:)), name: UIScene.didActivateNotification, object: nil
        )
        installFramelessPaper()
    }

    // MARK: The window as it is

    /// The window as the rules see it. `rules` is the cached state, so a scroll may ask.
    private var framelessState: FramelessState {
        FramelessState(
            url: currentTab?.url, condition: isFramelessTabEmpty ? .loading : rules.state.condition, hasDrawn: hasFramelessPageDrawn,
            isKeyboardUp: framelessUI.isKeyboardUp, isInPageField: isInPageField,
            isCovered: isEditingAddress || isHidingItems || isShowingGallery
                || isMessagesSurfaceOpen || isShowingPostViewer || currentTab?.showsPostFrame == true,
            isFindOpen: rules.state.isFindOpen, isReaderOpen: isShowingReader,
            hasOpenQuestion: framelessUI.hasOpenQuestion,
            hasOtherPane: duo.layout?.splitShown == true || isSidePaneShown,
            usesAssistiveTech: rules.state.usesAssistiveTech,
            isInFront: isInFrontForFrameless
        )
    }

    /// A focus the page took by itself shows no keyboard, so nobody types there, but on a keyboard of the device's own.
    var isInPageField: Bool {
        framelessUI.isPageFieldFocused && (framelessUI.isFieldByHand || Self.hardwareKeyboardAttached())
    }

    private var isFramelessTabEmpty: Bool {
        guard let tab = currentTab, framelessUI.emptyTab == tab.id else { return false }
        return tab.url == nil && tab.loadError == nil
    }

    var hasFramelessPageDrawn: Bool {
        guard let tab = currentTab, let drawn = framelessUI.drawn else { return false }
        return drawn.tab == tab.id && drawn.navigation == tab.navigationCount
    }

    func noteFramelessPageDrawn() { framelessUI.drawn = currentTab.map { ($0.id, $0.navigationCount) } }

    /// Notes when the page on screen, which still loads, has drawn something.
    private func watchForFramelessPage() {
        let ui = framelessUI
        ui.drawing?.cancel()
        guard let tab = currentTab, tab.isLoading else { return }
        ui.drawing = Task { [weak self] in
            while !Task.isCancelled, tab.isLoading {
                let navigation = tab.navigationCount
                let isDrawn = await self?.session.pool.firstPaint(in: tab, contentfulOnly: true) == true
                guard !Task.isCancelled, let self, tab === currentTab else { return }
                if isDrawn, navigation == tab.navigationCount {
                    noteFramelessPageDrawn()
                    return checkFrameless()
                }
                // It answered at once: the next document is not there yet.
                try? await Task.sleep(for: .seconds(FixedChoices.framelessPaintWait))
            }
        }
    }

    private var isInFrontForFrameless: Bool {
        guard let scene = view.window?.windowScene else { return false }
        return scene.activationState == .foregroundActive && !SceneCover.shared.isCovered(scene)
    }

    private var framelessBarKind: FramelessBarKind { FramelessBarKind(onTop: chromeOnTop, vertical: usesVerticalBar) }

    /// Whether the person may go frameless now, but for a sheet over the page (More's row asks from one).
    var mayHideControls: Bool { mayHideControls() }

    /// `evenIfBehind`: also under another window of Plain's (the private lock, an update intro), which goes without a word.
    func mayHideControls(evenIfBehind: Bool = false) -> Bool {
        guard !framelessUI.ownsChrome else { return false }
        var state = framelessState
        if evenIfBehind { state.isInFront = true }
        return FramelessRules.mayHide(state)
    }

    @objc private func framelessSceneLeft(_ note: Notification) {
        guard note.object as? UIScene === view.window?.windowScene else { return }
        stopReadingFramelessHint()
        endFramelessTip()
        // Its time starts again once the window is back.
        stopReturningToFrameless()
    }

    /// What waited for the window may go on.
    @objc private func framelessSceneIsBack(_ note: Notification) {
        guard note.object as? UIScene === view.window?.windowScene else { return }
        // At a start there is no page to be alone with yet: asked after the first frame.
        guard isPastFirstFrame else { return relaysOutAfterFirstFrame = true }
        checkFrameless()
    }

    /// The person scrolled the page: whoever scrolls it has it on screen.
    func framelessPageScrolled() {
        // A zoom, or a page pulled past its end that springs back, says nothing of it.
        guard let page = pageScrollView, !page.isZooming, !page.isZoomBouncing, isPageWithinItsRange else { return }
        noteFramelessPageDrawn()
    }

    /// Another tab shows: what was going on was the last one's, but for frameless itself, which goes on here. The
    /// rules look at the tab next (`chromeRulesChanged`).
    func framelessTabChanged() {
        let ui = framelessUI
        cancelFramelessPush()
        endFramelessTip()
        forgetFramelessField()
        ui.fieldQuestion?.cancel()
        ui.fieldQuestion = nil
        stopReturningToFrameless()
        ui.emptyTab = nil
        if currentTab?.isLoading != true { ui.progressLine.finish() }
        watchForFramelessPage()
        let isEmpty = currentTab.map { $0.openerID != nil && $0.url == nil && !$0.isLoading } ?? false
        #if DEBUG
        FramelessWatch.begin(over: self)
        // No load of its own ends the watch of a page that is there.
        if !isEmpty, currentTab?.isLoading != true { FramelessWatch.endSoon() }
        #endif
        guard isEmpty, let tab = currentTab else { return }
        ui.emptyTab = tab.id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.framelessNewTabWait))
            guard let self, framelessUI.emptyTab == tab.id else { return }
            framelessUI.emptyTab = nil
            checkFrameless()
        }
    }

    /// Another page or tab: nothing is typed there yet, and it has brought no bars back.
    private func forgetFramelessField() {
        let ui = framelessUI
        ui.isPageFieldFocused = false
        ui.isFieldByHand = false
        ui.pageTouch = nil
        ui.fieldRetry?.cancel()
        ui.pauses = FramelessPauses()
        ui.paused?.from = nil
    }

    // MARK: In

    /// More's Hide Controls, once the sheet has gone: in the tab it was asked for.
    func hideControls(of tab: Tab) {
        let ui = framelessUI
        ui.fold.prepare(private: tab.isPrivate)
        Task { [weak self] in
            await ui.fold.isReady()
            guard let self else { return }
            if tab === currentTab, presentedViewController == nil, mayHideControls { enterFrameless() }
        }
    }

    /// A finger on the strip that brings the bars back: the paper is ready by the time it lifts.
    private func framelessEdgePressed(_ isDown: Bool) {
        let ui = framelessUI
        guard ui.phase == .on else { return }
        guard isDown else { return ui.fold.pressCancelled() }
        ui.fold.prepare(private: currentTab?.isPrivate == true)
        ui.fold.pressBegan()
    }

    /// `returning`: by itself, after a pause: the bars alone go, with no paper, nothing felt and the hint not
    /// shown again once it was read.
    private func enterFrameless(returning: Bool = false) {
        let ui = framelessUI
        dropFramelessPause()
        // A field the page still has the focus in is what the person turned away from.
        if !returning {
            ui.isPageFieldFocused = false
            ui.isFieldByHand = false
        }
        ui.generation += 1
        ui.phase = .entering
        ui.clockWaits = false
        ui.barKind = framelessBarKind
        ui.mayGainColumn = false
        if usesVerticalBar { ui.verticalBarSize = view.bounds.size }
        if ui.safeTop == nil { (ui.safeTop, ui.safeTopSize, ui.statusCorner) = (layoutSafeTop, view.bounds.size, duo.statusCorner) }
        if !returning { ui.hintWasRead = false }
        ui.hintAsked = ui.hintWasRead
        ui.enterInterval = Signposts.signposter.beginInterval(Signposts.framelessEnter)
        dropPendingChromeMoves()
        updateFramelessEdge()
        ui.movesPageTop = chromeOnTop && isPageTopUnderTheBand
        if duo.top.away > 0 {
            ui.band = (duo.top.away, 0)
            ui.pageTop = ui.movesPageTop ? pageScrollView?.contentOffset.y : nil
        }
        // Hidden, or on its way there by its own: a finger may have pushed it as far, and it rests nowhere.
        if !chromeOnTop, chromeRest != .hidden {
            Motion.playsPaper ? takeBar(to: ChromeRest.hidden.progress) : hideBarForFrameless()
        }
        coverForFrameless(showsSamePage: true)
        updatePageInsets()
        updateFramelessSystemBars()
        layOutPageForFrameless()
        moveFrameless(entering: true, withPaper: !returning, felt: !returning)
    }

    /// The page is at its top or not a band's height below it: nothing of the page would take the band's place, so
    /// it goes up with the band. Left behind it would jump once the bars' room goes.
    private var isPageTopUnderTheBand: Bool { pageScrollView.map { $0.contentOffset.y < 0 } == true }

    // MARK: The push

    /// The bar rests, whole or as reading leaves it, and it may go: a finger may push it off its edge. Not while the
    /// page or a snap moves the bar, or the window changes.
    var mayPushBar: Bool {
        guard mayHideControls, isBarFree, !isUnderPresentation, !duo.isResizing, !isChromeSnapping, framelessUI.push == nil,
              pageScrollView?.isTracking != true, !duo.top.stripReleaseDriver.isRunning else { return false }
        return chromeRest != .hidden && collapseProgress == chromeRest.progress
    }

    /// A finger that landed at `landedAt` pushes the address off its own edge. False: there is nothing to hide the
    /// controls of.
    func beginFramelessPush(landedAt: CGFloat) -> Bool {
        let ui = framelessUI
        guard mayPushBar, let tab = currentTab, let origin = FramelessOrigin(tab.url) else { return false }
        endFramelessTip()
        ui.pushReturn.stop()
        let isCompact = chromeRest == .pill, onTop = chromeOnTop
        let path = if onTop {
            // The slim band goes with the finger, point for point: its glass has its shadow's room to go too.
            FramelessPush(
                from: duo.top.away, to: 1,
                length: bandHeight + (isCompact ? CGFloat(FixedChoices.framelessBandClearance) : 0), room: isCompact ? landedAt : nil
            )
        } else {
            FramelessPush(
                from: collapseProgress, to: ChromeRest.hidden.progress,
                length: isCompact ? geometry.pillSink : CGFloat(FixedChoices.chromeCollapseDistance),
                room: isCompact ? view.bounds.height - landedAt : nil
            )
        }
        ui.push = (view.bounds.size, tab.id, origin, onTop, chromeRest, path)
        ui.fold.prepare(private: tab.isPrivate)
        return true
    }

    /// A top bar's height as it rests now, whole or slim.
    private var bandHeight: CGFloat {
        duo.topGeometry.map { $0.pageObscuredTop(reading: collapseProgress, strip: duo.top.stripProgress) } ?? 0
    }

    private var mayGoOnPushing: Bool {
        guard let push = framelessUI.push else { return false }
        return push.size == view.bounds.size && push.onTop == chromeOnTop && push.tab == currentTab?.id && !duo.isResizing
            && !isUnderPresentation && !framelessUI.ownsChrome
            && FramelessRules.pushGoesOn(framelessState, from: push.origin)
    }

    /// The page, or what else has the bar now, is not the one the push began with.
    /// `returnsBar`: false where the bar is on its way somewhere else already.
    func cancelFramelessPush(returnsBar: Bool = true) {
        if framelessUI.push != nil { endFramelessPush(returnsBar: returnsBar) }
    }

    /// The bar follows the finger; the page and the paper wait for the release. Nothing follows under Reduce Motion.
    func trackFramelessPush(_ travel: CGFloat) {
        guard let push = framelessUI.push else { return }
        guard mayGoOnPushing else { return endFramelessPush() }
        guard !Motion.prefersCrossfade else { return }
        let place = push.path.place(at: travel)
        if push.onTop {
            duo.top.away = place
            applyCollapse(collapseProgress)
        } else {
            placeBarForFrameless(at: place)
        }
    }

    func releaseFramelessPush(_ travel: CGFloat, speed: CGFloat, ended: Bool) {
        guard let push = framelessUI.push else { return }
        guard ended, mayGoOnPushing, push.path.enters(travel: travel, speed: speed) else { return endFramelessPush() }
        framelessUI.push = nil
        framelessPushLearned()
        enterFrameless()
    }

    /// Turned back, cancelled by the system, the window changed or the page no longer allows it: the bar goes
    /// back to where the finger took it, by one way for all of them.
    private func endFramelessPush(returnsBar: Bool = true) {
        let ui = framelessUI
        guard let push = ui.push else { return }
        ui.push = nil
        // A top bar went as one piece, whatever its collapse. The page may have coasted to an end meanwhile,
        // where the whole bar is.
        if returnsBar, !push.onTop || !chromeOnTop || isPageAtAnEnd {
            returnBarFromPush(to: isPageAtAnEnd ? .expanded : push.rest)
        }
        guard duo.top.away > 0 else { return settleStripAfterPush() }
        ui.pushReturn.jump(to: duo.top.away)
        ui.pushReturn.animate(to: 0, in: view, onFrame: { [weak self] away in
            guard let self, !framelessUI.ownsChrome else { return }
            duo.top.away = away
            applyCollapse(collapseProgress)
        }, completion: { [weak self] in
            guard let self, !framelessUI.ownsChrome else { return }
            duo.top.away = 0
            applyCollapse(collapseProgress)
            settleStripAfterPush()
        })
    }

    /// The tab strip stands still while a push has the bar and until it is back at its edge, or gone, whatever
    /// the page does meanwhile: a coast to its top would grow the band under the finger.
    var holdsStripForPush: Bool {
        framelessUI.push != nil || duo.top.away > 0 && (framelessUI.phase == .off || framelessUI.phase == .entering)
    }

    // MARK: Aside

    /// Something needs the bars for a while: they come back alone, without the paper, and go again by
    /// themselves once it is over (`checkFrameless`).
    func pauseFrameless(_ cause: FramelessPause, animated: Bool = true) {
        let ui = framelessUI
        guard ui.isOn else { return }
        // Only a field comes and goes by the page's own doing.
        ui.paused = (cause, FramelessControlUse(), cause == .field ? ui.pauses.another() : nil)
        TestIsolation.note("framelessPaused.\(cause)")
        bringBarsBack(why: cause.rawValue, withPaper: false, felt: false, showsSamePage: cause != .page && cause != .panes, animated: animated)
    }

    /// The bars stay.
    private func dropFramelessPause() {
        let ui = framelessUI
        stopReturningToFrameless()
        ui.fieldQuestion?.cancel()
        ui.fieldQuestion = nil
        ui.fieldRetry?.cancel()
        ui.paused = nil
    }

    private func stopReturningToFrameless() {
        framelessUI.returning?.cancel()
        framelessUI.returning = nil
    }

    private func checkFramelessPause() {
        let ui = framelessUI
        guard let paused = ui.paused else { return }
        switch FramelessRules.outcome(framelessState) {
        case .end: dropFramelessPause()
        case .pause: stopReturningToFrameless()
        case .stay: paused.use.happened ? dropFramelessPause() : returnToFrameless()
        }
    }

    /// Back once the page has been quiet for a moment, however long that takes.
    private func returnToFrameless() {
        let ui = framelessUI
        guard ui.returning == nil, isInFrontForFrameless else { return }
        ui.returning = Task { [weak self] in
            let patience = ContinuousClock.now + .seconds(FixedChoices.framelessReturnPatience)
            var quiet = FramelessQuiet()
            while !Task.isCancelled {
                guard let self else { return }
                if quiet.look(framelessRestingOffset) {
                    TestIsolation.note("framelessReturned")
                    return enterFrameless(returning: true)
                }
                let wait = ContinuousClock.now < patience ? FixedChoices.framelessReturnWait : FixedChoices.framelessReturnSlowLook
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// Where the page rests, once the bars could go; nil while anything still moves or is open.
    private var framelessRestingOffset: Double? {
        if let from = framelessUI.paused?.from, from > .now { return nil }
        guard !framelessUI.ownsChrome, FramelessRules.mayReturn(framelessState), framelessUI.push == nil, framelessUI.fieldQuestion == nil, !isUnderPresentation, engineUI.findWatch == nil,
              !session.pool.isKeyboardMoving, !screenTouches.isDown, !duo.isResizing, !tabsUI.swipe.isSwitchingTabs,
              let page = pageScrollView, !page.isDecelerating, !page.isZooming, isPageWithinItsRange else { return nil }
        return Double(page.contentOffset.y)
    }

    /// A finger came down in this window. On the bars, or the sidebar: the person uses them, and they stay. What they
    /// are told about them goes with a touch anywhere but on the page.
    func framelessWindowTouched(_ touch: UITouch) {
        interruptFramelessTip()
        guard !isUnderPresentation, let touched = touch.view else { return }
        if touched.isDescendant(of: webContainer) { return framelessPageTouched(at: touch.timestamp) }
        guard framelessUI.isPaused || framelessUI.tip.since != nil else { return }
        // The system keeps the Duo's vertical bar out of Plain's view tree.
        let isInView = touched.isDescendant(of: view)
        let isOnColumn = !isInView && usesVerticalBar && verticalBarGround.bounds.contains(touch.location(in: verticalBarGround))
        if isOnColumn || isInView && !touched.isDescendant(of: tabsUI.toast) { endFramelessTip() }
        if isOnColumn || isOfTheBars(touched) { framelessControlsUsed(at: touch.timestamp) }
    }

    /// The bar and its buttons, the slim band, the tab strip, the sidebar and what dims the page under it: not a toast,
    /// a card or anything else of Plain's that lies over the page.
    func isOfTheBars(_ touched: UIView) -> Bool {
        [chromeGlass, duo.top.band, duo.strip?.view, duo.sidebar?.view, duo.sidebarScrim].contains { $0.map(touched.isDescendant) == true }
    }

    /// A focus that comes now is this finger's. One that shows no keyboard may go without a word, as an element that is
    /// taken out of its page never says it: the page is asked once the finger has done what it came for.
    private func framelessPageTouched(at time: TimeInterval) {
        let ui = framelessUI
        guard time != ui.pageTouch else { return }
        ui.pageTouch = time
        guard ui.isPaused, ui.isPageFieldFocused, !ui.isKeyboardUp else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.framelessReturnWait))
            guard let self, framelessUI.pageTouch == time, framelessUI.isPaused else { return }
            askPageForFramelessField()
        }
    }

    /// The person uses the bars over a page that could be alone, or while a field has them here: they stay. In the
    /// reader its way out is there, so it tells once the reader has gone (`readerClosedByHand`). In Plain's own
    /// screens, beside another pane and where no page shows, the bars are the only way on, and using them says nothing.
    func framelessControlsUsed(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard framelessUI.isPaused else { return }
        switch FramelessRules.outcome(framelessState) {
        case .stay, .end, .pause(.field), .pause(.question): dropFramelessPause()
        case .pause(.reader): framelessUI.paused?.use.touched(at: time)
        case .pause: break
        }
    }

    /// A key is the newest input now: no touch before it is what closes the reader.
    func framelessKeyPressed() { framelessUI.paused?.use.keyPressed() }

    func readerClosedByHand() { framelessUI.paused?.use.forgiveNewest() }

    /// A sheet is gone, or the window has another size. What happened to the page's field meanwhile may never
    /// have been told (a fold takes the keyboard away, and not the field), so the page is asked. Of one that does
    /// not say, what it told last holds, and it is asked again, ever less often: it may have been busy, and a field
    /// taken out of it is never told. `again`: how long until then, in seconds.
    func askPageForFramelessField(again: Double = FixedChoices.framelessReturnSlowLook) {
        let ui = framelessUI
        guard ui.isPaused, let tab = currentTab else { return checkFrameless() }
        stopReturningToFrameless()
        ui.fieldRetry?.cancel()
        ui.fieldQuestion?.cancel()
        ui.fieldQuestion = Task { [weak self] in
            let hasKeys = await self?.session.pool.fieldHasKeys(in: tab)
            guard let self, !Task.isCancelled else { return }
            framelessUI.fieldQuestion = nil
            if let hasKeys, hasKeys != framelessUI.isPageFieldFocused { return framelessFieldFocus(hasKeys) }
            checkFrameless()
            // A keyboard that goes asks by itself.
            guard hasKeys == nil, framelessUI.isPaused, framelessUI.isPageFieldFocused, !framelessUI.isKeyboardUp else { return }
            framelessUI.fieldRetry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(again))
                guard !Task.isCancelled, let self, framelessUI.isPageFieldFocused, !framelessUI.isKeyboardUp else { return }
                askPageForFramelessField(again: again * 2)
            }
        }
    }

    // MARK: A question

    /// Makes the window ready for a question that needs the address, before it shows and with no motion: the
    /// bars are whole and in their place, whatever had them away. False: it is not to be asked here.
    func showAddressForQuestion(of tab: Tab, on origin: FramelessOrigin?, needing needs: PromptNeeds) -> Bool {
        let ui = framelessUI, barsAreAway = ui.isOn || ui.isPaused
        let isUnderSheet = topPresenter !== navigationController ?? self
        switch needs {
        case .address:
            let shown = currentTab.map { (tab: $0.id, origin: FramelessOrigin($0.url)) }
            guard FramelessRules.mayAsk(from: (tab.id, origin), over: shown, barsAreAway: barsAreAway, isUnderSheet: isUnderSheet)
            else { return false }
        case .trust:
            guard FramelessRules.mayWarn(of: tab.id, over: currentTab?.id, barsAreAway: barsAreAway, isUnderSheet: isUnderSheet)
            else { return false }
        case .typing, .nothing: break
        }
        // Pushed away, on its way back from a push, or from anywhere: it has no time for that now.
        let isAway = barsAreAway || ui.push != nil || duo.top.away > 0 || isChromeSnapping && chromeRest == .expanded
        if barsAreAway { closeFindForBars() }
        ui.hasOpenQuestion = true
        pauseFrameless(.question, animated: false)
        completeFramelessReturn()
        ui.push = nil
        ui.pushReturn.stop()
        duo.top.away = 0
        // An ordinary bar that rests away for reading comes back by its own spring (`revealChrome`).
        if isAway {
            expandChrome(animated: false)
            applyCollapse(collapseProgress)
        }
        return true
    }

    // MARK: Out

    /// The person brings the bars back, or an assistive technology needs them. Nothing happens when frameless is not on.
    func endFrameless(_ reason: FramelessEnd) {
        guard framelessUI.isOn else { return }
        FramelessHintRecord.cameBack(reason, wasRead: framelessUI.hintWasRead, in: TestIsolation.defaults)
        TestIsolation.note("framelessEnded.\(reason)")
        bringBarsBack(why: reason.rawValue, felt: reason != .accessibility, showsSamePage: true, animated: true)
    }

    /// The one way back, for good or for a while. `showsSamePage`: the page is laid out for the bars under a picture of it.
    private func bringBarsBack(why: String, withPaper: Bool = true, felt: Bool, showsSamePage: Bool, animated: Bool) {
        let ui = framelessUI
        // Under a sheet nobody sees it, and its pictures would lie over the sheet.
        let animated = animated && !isUnderPresentation
        ui.generation += 1
        ui.phase = .leaving
        if let interval = ui.enterInterval { Signposts.signposter.endInterval(Signposts.framelessEnter, interval, "reversed") }
        ui.enterInterval = nil
        ui.leaveInterval = Signposts.signposter.beginInterval(Signposts.framelessLeave, "\(why, privacy: .public)")
        ui.progressLine.isHidden = true
        closeFindForBars()
        hideFramelessHint()
        // On its way out with the bar still, a page at its top turns around with it.
        ui.movesPageTop = chromeOnTop && (ui.insetsEdge ? (pageScrollView?.contentOffset.y ?? 1) <= 0.5 : ui.movesPageTop)
        if ui.band != nil { ui.band = (duo.top.away, ui.fold.progress) }
        ui.pageTop = nil
        insetFramelessEdgeIfSettled()
        if animated { coverForFrameless(showsSamePage: showsSamePage) }
        ui.clockWaits = animated && usesVerticalBar
        layOutPageForFrameless(now: animated)
        updateFramelessSystemBars(animated: animated)
        if ui.clockWaits { showClockAfterColumn() }
        guard animated else { return completeFramelessReturn() }
        if Motion.playsPaper, ui.fold.progress > 0 {
            takeBar(to: ChromeRest.expanded.progress)
        } else {
            ui.bar = nil
            bringBarBackFromFrameless(animated: true)
        }
        moveFrameless(entering: false, withPaper: withPaper, felt: felt)
        framelessMayHaveSettled()
    }

    /// The bars are back now, whatever of the way back is still to run: another page or a question is about to show.
    func completeFramelessReturn() {
        let ui = framelessUI
        guard ui.phase == .leaving else { return }
        ui.generation += 1
        ui.bar = nil
        dropFramelessMotion(at: 0)
        bringBarBackFromFrameless(animated: false)
        if Motion.prefersCrossfade { chromeGlass.layer.removeAllAnimations() }
        framelessMayHaveSettled()
    }

    /// The window has settled in its new size.
    func framelessWindowResized() {
        // The page still finds its place, which is no scroll of the reader's: the hint has its time again.
        if framelessUI.hintUntil != nil { framelessUI.hintUntil = .now + .seconds(FixedChoices.framelessHintMinimum) }
        if framelessUI.isPaused { askPageForFramelessField() }
        keepFramelessPaper()
    }

    /// The window has another size or another kind of bar (a turn, a fold, a resize): what was measured or
    /// moves for the last one goes, and frameless holds the new bar away as it held the old one.
    func checkFramelessLayout() {
        // A rotation has a safe area of its own.
        if framelessUI.safeTop != nil, framelessUI.safeTopSize != view.bounds.size { framelessUI.safeTop = nil }
        let size = view.bounds.size
        let hasNewBar = framelessUI.barKind.map { $0 != framelessBarKind } ?? false
        if framelessUI.isMoving, framelessUI.movingSize != size || hasNewBar {
            // The column nobody knew of is here: the page's picture stays until its lines are back.
            finishFramelessMotion(keepsCovers: framelessUI.movingSize == size && framelessUI.mayGainColumn && !framelessUI.isOn)
        }
        if let covers = framelessUI.covers, covers.size != size { framelessUI.dropCovers() }
        if let push = framelessUI.push, push.size != size { endFramelessPush() }
        if let kept = framelessUI.verticalBarSize, kept != size, kept != CGSize(width: size.height, height: size.width) {
            framelessUI.verticalBarSize = nil
            if barModeIsStale { updateBarMode() }
        }
        guard framelessUI.isOn else { return }
        if framelessUI.verticalBarSize == nil, !wantsHorizontalBars, let column = FramelessColumns.frame(in: size) {
            framelessUI.verticalBarSize = size
            framelessUI.columnFrame = column
            if barModeIsStale { updateBarMode() }
        }
        // A wider window may bring back a saved split or side pane.
        if framelessState.hasOtherPane { return pauseFrameless(.panes, animated: false) }
        if framelessUI.barKind != framelessBarKind { holdNewBarAway() }
    }

    /// The bars are here and settled: whether the system's vertical bar is one of them, and where.
    func noteVerticalBarColumn() {
        guard !framelessUI.ownsChrome, !duo.isResizing, !barModeIsStale else { return }
        guard usesVerticalBar else { return FramelessColumns.note(nil, in: view.bounds.size) }
        // Before its side of the safe area is there, the ground still stands where the last size had it.
        let column = verticalBarGround.frame
        guard !verticalBarGround.isHidden, column.width > 0, column.height == view.bounds.height,
              column.minX == 0 || column.maxX == view.bounds.width else { return }
        FramelessColumns.note(column, in: view.bounds.size)
    }

    /// The new bar starts where the old one was: away, a top bar as one piece and a bottom one sunk.
    private func holdNewBarAway() {
        let ui = framelessUI
        ui.barKind = framelessBarKind
        ui.mayGainColumn = !chromeOnTop && !usesVerticalBar
        ui.band = nil
        ui.pageTop = nil
        ui.movesPageTop = false
        duo.top.away = chromeOnTop ? 1 : 0
        placeNewBarForFrameless(at: chromeOnTop ? .expanded : .hidden)
        framelessMayHaveSettled()
    }

    /// Asks the rules again, for a change that is no reason by itself (a load, the tab's state).
    func checkFrameless() {
        // The tab on screen has closed and the next one is about to show: no page for a moment is no reason.
        guard currentTab != nil || tabsUI.closingMode == nil else { return }
        let ui = framelessUI
        defer { keepFramelessPaper() }
        if ui.push != nil, !mayGoOnPushing { endFramelessPush() }
        if ui.isOn {
            switch FramelessRules.outcome(framelessState) {
            case .stay: break
            case .pause(let cause): pauseFrameless(cause)
            case .end(let reason): endFrameless(reason)
            }
        } else if ui.isPaused {
            checkFramelessPause()
        } else {
            awaitFramelessTip()
        }
    }

    /// Another page is about to replace the one on screen, or has (`committed`), of whatever site: frameless stays, and
    /// what is told of the last page goes.
    func framelessPageArriving(committed: Bool) {
        cancelFramelessPush()
        let ui = framelessUI
        forgetFramelessField()
        // An open question was put to the document that is gone.
        let asksAgain = committed && ui.fieldQuestion != nil
        if asksAgain {
            ui.fieldQuestion?.cancel()
            ui.fieldQuestion = nil
        }
        if committed {
            // What was drawn was the page that is gone, and so is a picture of it over the way back.
            ui.drawn = nil
            completeFramelessReturn()
            endFramelessTip()
            watchForFramelessPage()
        }
        if asksAgain, ui.isPaused { askPageForFramelessField() }
        #if DEBUG
        FramelessWatch.begin(over: self)
        #endif
    }

    /// The process that draws the page ended: there is nothing to be alone with until it is back.
    func framelessPageLost() {
        forgetFramelessField()
        pauseFrameless(.page, animated: false)
    }

    /// The motion ends where it was going, and nothing of it stays on screen: the window came back from
    /// away, took another size, or goes under the private shield.
    func finishFramelessMotion(keepsCovers: Bool = false) {
        let ui = framelessUI
        guard ui.phase == .entering || ui.phase == .leaving else {
            ui.dropCovers()
            return ui.fold.jump(toFrameless: ui.isOn)
        }
        ui.generation += 1
        dropFramelessMotion(at: ui.isOn ? 1 : 0, keepsCovers: keepsCovers)
        landBar()
        framelessMayHaveSettled()
    }

    private func showClockAfterColumn() {
        let generation = framelessUI.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.framelessClockWait) { [weak self] in
            guard let self, framelessUI.generation == generation else { return }
            framelessUI.clockWaits = false
            updateFramelessSystemBars()
        }
    }

    /// The paper, the pictures and the bars, at an end now.
    private func dropFramelessMotion(at end: CGFloat, keepsCovers: Bool = false) {
        let ui = framelessUI
        ui.isMoving = false
        if ui.clockWaits {
            ui.clockWaits = false
            updateFramelessSystemBars()
        }
        if !keepsCovers { ui.dropCovers() }
        ui.fold.jump(toFrameless: end == 1)
        applyFrameless(end)
        if !Motion.playsPaper { duo.top.band.layer.removeAllAnimations() }
    }

    /// A field of the page took the focus, or lost it.
    func framelessFieldFocus(_ focused: Bool) {
        let ui = framelessUI
        ui.fieldRetry?.cancel()
        ui.isPageFieldFocused = focused
        let isTouched = ui.pageTouch.map { ProcessInfo.processInfo.systemUptime - $0 <= FixedChoices.framelessFieldTouch } ?? false
        ui.isFieldByHand = focused && (ui.isFieldByHand || ui.isKeyboardUp || isTouched)
        checkFrameless()
    }

    /// The keyboard comes up for this window's page, or goes, in whichever window.
    /// `leftField`: false where the keys are in another of Plain's windows, whose field left nothing here.
    func framelessKeyboard(isUp: Bool, leftField: Bool = true) {
        // One that was never this page's says nothing about it by going.
        guard isUp || framelessUI.isKeyboardUp else { return }
        framelessUI.isKeyboardUp = isUp
        if isUp { framelessUI.isFieldByHand = framelessUI.isPageFieldFocused }
        // A field that was taken out of its page never says that it lost the keys. With a keyboard of
        // its own the device still has them there.
        if !isUp, leftField, !Self.hardwareKeyboardAttached() {
            // A fold takes the keyboard away late, and not the field: the page knows.
            if framelessUI.isPaused, framelessUI.isPageFieldFocused { return askPageForFramelessField() }
            framelessUI.isPageFieldFocused = false
        }
        checkFrameless()
    }

    // MARK: The hint

    private static var framelessHint: String { String(localized: "Tap the bottom edge to show controls") }
    private static let framelessHintID = "framelessHint"

    /// Where the way back is, on each entry until it has been read and used once.
    private func showFramelessHint() {
        guard framelessUI.isOn, FramelessHintRecord.mayShow(in: TestIsolation.defaults) else { return }
        // A message with something to do (a finished download) has its time first.
        guard !tabsUI.toast.isBusy, !isUnderPresentation else {
            return tabsUI.waitingToasts.add({ [weak self] in self?.showFramelessHint() }, id: Self.framelessHintID)
        }
        framelessUI.hintUntil = .now + .seconds(FixedChoices.framelessHintMinimum)
        tabsUI.toast.show(Toast(
            Self.framelessHint,
            button: Toast.Button(String(), symbol: "xmark", accessibilityLabel: String(localized: "Close"), identifier: "framelessHint.close"),
            stay: .untilTouched, id: Self.framelessHintID
        ))
        TestIsolation.note("framelessHint")
        readFramelessHint()
    }

    /// The hint can be seen from now: its reading time starts, from the beginning, whenever it comes back
    /// from under a sheet, another message or another app. What covers it stops the time.
    func readFramelessHint() {
        guard framelessUI.isOn, !framelessUI.hintWasRead, tabsUI.toast.message == Self.framelessHint, isInFront else { return }
        framelessUI.hintReading?.cancel()
        framelessUI.hintReading = Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.framelessHintRead))
            // Read only if it is still what the person sees: another toast may have taken its place.
            guard !Task.isCancelled, let self, tabsUI.toast.message == Self.framelessHint, isInFront else { return }
            framelessUI.hintWasRead = true
            TestIsolation.note("framelessHintRead")
        }
    }

    func stopReadingFramelessHint() { framelessUI.hintReading?.cancel() }

    /// Nothing over the page, and Plain in front.
    private var isInFront: Bool {
        !isUnderPresentation && view.window?.windowScene?.activationState == .foregroundActive
    }

    private func hideFramelessHint() {
        framelessUI.hintUntil = nil
        framelessUI.hintReading?.cancel()
        removeToast(Self.framelessHintID)
    }

    /// The page scrolls while frameless: a hint that had its time goes, but not with a page laid out again for
    /// a new size, and an inset that waited for a bounce is applied.
    func framelessPageScrolledUnderIt() {
        if let until = framelessUI.hintUntil, until <= .now, !duo.isResizing { hideFramelessHint() }
        insetFramelessEdgeIfSettled()
    }

    // MARK: The motion

    /// The bars and the paper on one progress; where nothing folds, a crossfade.
    private func moveFrameless(entering: Bool, withPaper: Bool, felt: Bool) {
        let ui = framelessUI
        ui.isMoving = true
        ui.movingSize = view.bounds.size
        if !Motion.playsPaper { ui.covers?.fade() }
        ui.fold.move(
            toFrameless: entering, withPaper: withPaper, felt: felt, crossfading: chromeOnTop ? duo.top.band : ui.fold,
            alongside: { [weak self] in self?.applyFrameless($0) },
            completion: { [weak self] in
                guard let self else { return }
                framelessUI.isMoving = false
                landBar()
                framelessMayHaveSettled()
            }
        )
    }

    /// How much of the way from `since` to `end` is behind `progress`, 0 to 1.
    private static func share(_ progress: CGFloat, since: CGFloat, end: CGFloat) -> CGFloat {
        end == since ? 1 : min(max((progress - since) / (end - since), 0), 1)
    }

    /// The bar goes to `target` with the paper, from where it is.
    private func takeBar(to target: CGFloat) {
        framelessUI.bar = (takeBarForFrameless(to: target), target, framelessUI.fold.progress)
    }

    private func landBar() {
        guard let bar = framelessUI.bar else { return }
        framelessUI.bar = nil
        barLandedForFrameless(at: bar.target)
    }

    /// Pictures of the system's column and of the page, before either changes (`FramelessCovers`).
    private func coverForFrameless(showsSamePage: Bool) {
        let ui = framelessUI, turnsRound = ui.covers?.isShowing == true
        ui.dropCovers()
        // Nothing of a page is pictured under the private shield.
        guard !isUnderPrivateShield else { return }
        guard usesVerticalBar else {
            // A column nobody knew of may come: the page as it was stays over the page until its lines are back.
            guard ui.mayGainColumn, !ui.isOn, showsSamePage else { return }
            return ui.hold(FramelessCovers(
                entering: false, root: view, over: panes.view, columnFrame: .zero, barPicture: UIView(), page: webContainer,
                pageColor: framelessPageColor, turnsRound: turnsRound
            ))
        }
        let look = traitCollection.userInterfaceStyle, isPrivate = currentTab?.isPrivate == true
        if ui.isOn { ui.barPicture = nil }
        // Where the column goes is known for the size it was left in.
        let hasPicture = ui.barPicture?.size == view.bounds.size
        guard let column = ui.isOn ? verticalBarGround.frame : hasPicture ? ui.columnFrame : FramelessColumns.frame(in: view.bounds.size)
        else { return }
        let kept = ui.barPicture.flatMap { hasPicture && $0.look == look && $0.isPrivate == isPrivate ? $0 : nil }
        ui.hold(FramelessCovers(
            entering: ui.isOn, root: view, over: panes.view, columnFrame: column,
            barPicture: kept?.view ?? emptyColumn(column, isPrivate: isPrivate), page: showsSamePage ? webContainer : nil,
            pageColor: framelessPageColor, turnsRound: turnsRound
        ))
        guard ui.isOn, let covers = ui.covers else { return }
        ui.columnFrame = verticalBarGround.frame
        ui.barPicture = (covers.barPicture, view.bounds.size, look, isPrivate)
    }

    /// Where no picture of the column fits (a fold, a new theme): its ground slides in, and the buttons fade in on it.
    private func emptyColumn(_ frame: CGRect, isPrivate: Bool) -> UIView {
        let ground = VerticalBarGround()
        ground.place(column: frame, pageOnLeft: frame.midX > view.bounds.midX)
        ground.setPrivate(isPrivate)
        ground.setPageColor(framelessPageColor)
        return ground
    }

    private var framelessPageColor: UIColor {
        currentTab.flatMap { session.pool.webView(for: $0) }?.underPageBackgroundColor ?? Palette.background
    }

    /// The system's vertical bar and the sidebar give their columns to the page, or take them back.
    /// `now`: in this turn; else with the next layout pass (the caller is inside one).
    private func layOutPageForFrameless(now: Bool = true) {
        let hasColumn = usesVerticalBar
        let hasSidebar = duo.layout?.showsSidebar == true && duo.sidebarRequest != .hidden
        // Asked on each way in and out: off while frameless, on again after, on whichever screen.
        setNeedsUpdateOfVerticalBarConfiguration()
        // A column nobody knew of comes with the way back, some time during it.
        let mayGainColumn = framelessUI.mayGainColumn && !framelessUI.isOn
        guard hasColumn || hasSidebar || mayGainColumn else { return }
        if let tab = currentTab {
            let covers = framelessUI.covers
            session.pool.keepReadingPlace(of: tab, within: mayGainColumn ? FixedChoices.framelessColumnWait : nil) { [weak covers] in covers?.pageIsReady() }
            // A page too busy to answer is shown as it is.
            DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.framelessPageWait) { [weak covers] in covers?.pageIsReady() }
        }
        if hasColumn {
            updateBarMode()
            if now { view.layoutIfNeeded() }
        }
        if hasSidebar { springSidebar(to: framelessUI.isOn ? .hidden : duo.sidebarRequest, flicked: false, animated: now) }
    }

    /// Draws the way in or back at `progress`, 0 the bars, 1 frameless.
    private func applyFrameless(_ progress: CGFloat) {
        let ui = framelessUI
        let end: CGFloat = ui.isOn ? 1 : 0
        let away = !chromeOnTop ? 0 : ui.band.map { $0.from + (end - $0.from) * Self.share(progress, since: $0.since, end: end) } ?? progress
        let moved = duo.top.away != away
        duo.top.away = away
        if let bar = ui.bar {
            placeBarForFrameless(at: bar.from + (bar.target - bar.from) * Self.share(progress, since: bar.since, end: end))
        } else if moved {
            applyCollapse(collapseProgress)
        }
        if let start = ui.pageTop { placePageTop(at: start * (1 - Self.share(progress, since: 0, end: 1))) }
        ui.covers?.apply(progress)
        // The frame has left the screen: the hint comes with its end, and not once everything rests.
        if ui.isOn, !ui.hintAsked, progress >= CGFloat(FixedChoices.framelessFoldClears) {
            ui.hintAsked = true
            showFramelessHint()
        }
    }

    /// The motion or the bar's snap came to rest: the phase ends once both have.
    func framelessMayHaveSettled() {
        let ui = framelessUI
        guard !ui.isMoving, !isChromeSnapping else { return }
        defer { keepFramelessPaper() }
        switch ui.phase {
        case .on: return
        case .off: return awaitFramelessTip()
        case .entering:
            ui.phase = .on
            ui.movesPageTop = false
            ui.pageTop = nil
            if let interval = ui.enterInterval { Signposts.signposter.endInterval(Signposts.framelessEnter, interval, "on") }
            ui.enterInterval = nil
            ui.progressLine.isHidden = false
            if currentTab?.isLoading == true { showFramelessProgress(currentTab?.progress ?? 0) }
        case .leaving:
            ui.phase = .off
            ui.band = nil
            ui.barKind = nil
            ui.movesPageTop = false
            followSystemBarsAgain()
            if let interval = ui.leaveInterval { Signposts.signposter.endInterval(Signposts.framelessLeave, interval) }
            ui.leaveInterval = nil
            updateFramelessEdge()
            ui.barPicture = nil
        }
        ui.covers?.columnRests()
        insetFramelessEdgeIfSettled()
        guard ui.phase == .off else { return }
        // Asked for by something that says nothing when it is over.
        if ui.paused?.cause == .screen { checkFrameless() }
        awaitFramelessTip()
    }

    /// The strip's height joins the page's bottom inset once the way in is over, and leaves it once
    /// the bar is back; never during a bounce, which an inset change would cut short.
    func insetFramelessEdgeIfSettled() {
        let ui = framelessUI
        let wanted = ui.phase == .on
        guard ui.insetsEdge != wanted, ui.phase != .entering, !wanted || isPageWithinItsRange else { return }
        ui.insetsEdge = wanted
        view.setNeedsLayout()
    }

    /// The status items are back once their fade is over, and the system's safe area and vertical bar
    /// with them.
    private func followSystemBarsAgain() {
        let generation = framelessUI.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.statusItemsFade * 3) { [weak self] in
            guard let self, framelessUI.generation == generation else { return }
            framelessUI.safeTop = nil
            framelessUI.verticalBarSize = nil
            framelessUI.mayGainColumn = false
            noteVerticalBarColumn()
            view.setNeedsLayout()
        }
    }

    // MARK: What frameless holds away

    private func updateFramelessSystemBars(animated: Bool = true) {
        let update = {
            self.setNeedsStatusBarAppearanceUpdate()
            self.navigationController?.setNeedsStatusBarAppearanceUpdate()
        }
        if !animated {
            UIView.performWithoutAnimation(update)
        } else if Motion.prefersCrossfade || view.window == nil {
            update()
        } else {
            UIView.animate(
                withDuration: Motion.statusItemsFade, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: update
            )
        }
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        navigationController?.setNeedsUpdateOfHomeIndicatorAutoHidden()
        // The blur that keeps the clock readable goes with the clock.
        if let tab = currentTab { session.pool.scrollView(for: tab)?.showStatusEdgeEffect(showsStatusEdgeEffect) }
        updateStatusGround()
    }

    /// The system's blur under the status items shows: there are status items, over the page.
    var showsStatusEdgeEffect: Bool { pageStatusInset > 0 && !framelessUI.isOn }

    private func updateFramelessEdge() {
        let edgeTap = framelessUI.edgeTap
        edgeTap.isEnabled = framelessUI.ownsChrome || edgeTap.mayGetSecondTap
        // The bars can be back before a second tap's time is up, or its finger is.
        if !framelessUI.ownsChrome, edgeTap.isEnabled {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(FixedChoices.framelessEdgeSecondTap))
                self?.updateFramelessEdge()
            }
        }
        updateRevealEdge()
    }

    // MARK: A load

    func beginFramelessProgress() { framelessUI.progressLine.begin() }

    func showFramelessProgress(_ progress: Double) {
        guard framelessUI.isOn else { return }
        framelessUI.progressLine.setProgress(max(0.1, progress))
    }

    func finishFramelessProgress() { framelessUI.progressLine.finish() }
}

/// The way back's tap: one finger, put down on the strip and lifted soon, nearly where it came down.
/// Anything else there (a scroll, a swipe home or between apps, a long press, a selection's handle) is
/// the page's or the system's, and nothing waits for this one but the page's own taps.
///
/// It acts as the finger lifts, whatever else has a say in the touch: a page that takes every touch
/// (`preventDefault`) holds back every recognizer around its web view, this one's own recognition too.
final class FramelessEdgeTap: UITapGestureRecognizer, UIGestureRecognizerDelegate {
    var onTap: (() -> Void)?
    /// A finger came down here, or is no tap any more.
    var onPress: ((Bool) -> Void)?
    /// A sheet is over the strip, or on its way out: the touch is not for the page's edge.
    var isCovered: (() -> Bool)?
    /// The bars are away. Once they are on their way back, what is on the strip is theirs.
    var isOn: (() -> Bool)?
    private var down: (touch: UITouch, point: CGPoint, time: TimeInterval)?
    /// When the last tap brought the bars back, in the touches' own time.
    private var broughtBack: TimeInterval?
    /// A tap now is the second half of a double tap, or one it took is still down.
    var mayGetSecondTap: Bool { down != nil || isSecondTap(at: ProcessInfo.processInfo.systemUptime) }

    init() {
        super.init(target: nil, action: nil)
        delegate = self
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let view, isCovered?() != true else { return false }
        guard isOn?() == true || isSecondTap(at: touch.timestamp) else { return false }
        return Self.strip(in: view).contains(touch.location(in: view))
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        // A second finger makes it something else.
        if down == nil, touches.count == 1, let touch = touches.first {
            down = (touch, touch.location(in: view), touch.timestamp)
            onPress?(true)
        } else {
            letGo()
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if let down, !isNear(down.point, down.touch) { letGo() }
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        let isTap = isTap(touches)
        // Recognized or failed for the page's own taps, which wait for it.
        super.touchesEnded(touches, with: event)
        guard isTap else { return letGo() }
        down = nil
        guard isOn?() == true else { return }
        broughtBack = touches.first?.timestamp
        onTap?()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        letGo()
        super.touchesCancelled(touches, with: event)
    }

    override func reset() {
        letGo()
        super.reset()
    }

    private func letGo() {
        guard down != nil else { return }
        down = nil
        onPress?(false)
    }

    private func isSecondTap(at time: TimeInterval) -> Bool {
        broughtBack.map { time - $0 <= FixedChoices.framelessEdgeSecondTap } ?? false
    }

    private func isTap(_ touches: Set<UITouch>) -> Bool {
        guard let down, touches.contains(down.touch) else { return false }
        return down.touch.timestamp - down.time <= FixedChoices.framelessEdgeTapTime && isNear(down.point, down.touch)
    }

    private func isNear(_ point: CGPoint, _ touch: UITouch) -> Bool {
        let now = touch.location(in: view)
        return hypot(now.x - point.x, now.y - point.y) <= CGFloat(FixedChoices.framelessEdgeTapReach)
    }

    /// A tap too slow or too far is the page's after all.
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool { down.map { isTap([$0.touch]) } ?? false }

    /// A link under the strip is not followed by the tap that brings the bars back.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other is UITapGestureRecognizer
    }

    /// The bottom of the window between its safe sides; between its corners too where the system keeps
    /// something in one of them (an iPad window's resize handle).
    static func strip(in view: UIView) -> CGRect {
        var sides = view.safeAreaInsets
        if view.edgeInsets(for: .safeArea(cornerAdaptation: .vertical)).bottom > sides.bottom + 0.5 {
            sides = view.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))
        }
        let height = CGFloat(FixedChoices.framelessEdgeHeight)
        return CGRect(
            x: sides.left, y: view.bounds.height - height, width: view.bounds.width - sides.left - sides.right, height: height
        )
    }
}
#endif
