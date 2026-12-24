#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import os
import PerfSignposts
import PlainShared
import UIKit
import WebEngine

/// Why a call is changing side-pane state (is the pane / Messages open, which section, width or
/// Full Width).
///
/// Every mutator that can change side-pane state requires a `PaneCause` with no default so the
/// compiler forces every caller to choose: immediate user input (`.user`), or deferred work
/// carrying the ticket captured when it started (`.late`).
public enum PaneCause: Sendable {
    /// Immediate user input (a tap, gesture, menu action, or keyboard shortcut). Applies and bumps
    /// the side-pane intent gate.
    case user
    /// Deferred work completing after a wait (an app-link check, sheet dismissal, async drop load,
    /// queued launch command, notification wait, or animation end). Applies only if `ticket` is
    /// still current; otherwise leaves pane state unchanged and signposts `door`.
    case late(IntentGate.Ticket, door: StaticString)

    var isUser: Bool {
        if case .user = self { return true }
        return false
    }

    var ticket: IntentGate.Ticket? {
        if case .late(let ticket, _) = self { return ticket }
        return nil
    }
}

/// The side pane's state in one window: whether the user opened it, what it shows, its width / Full
/// Width choice, its constraints and the edge swipe. One stored property on `BrowserViewController`.
///
/// `isRequested` and `section` are the window's one answer to "what is open at the side", and
/// so to "is Messages open" (`BrowserViewController.isMessagesOpen`): the bar's Messages button,
/// the pane and Messages' full-screen surface are all drawn from them, and nothing else stores
/// it (docs/state-rules.md, principle 9; docs/decisions.md, "A control never stores the state it
/// shows"). They and the user width / Full Width choice (`restWidth`, `takesOver`, `widthChoice`)
/// change only through `SidePaneUIState` mutators taking `PaneCause`, which bump `intents` on
/// every real change and tell the window at once.
final class SidePaneUIState {
    /// The window's user-chosen width and Full Width record, owned here so a divider drag start,
    /// width preset, or Full Width choice bumps `intents` through the owner (F6).
    struct WidthChoice: Equatable, Sendable {
        var restWidth: SidePaneWidth = .narrow
        var takesOver = false
    }

    var controller: SidePaneController?
    /// Holds everything the pane draws (itself, its divider): the switcher puts the pane away by
    /// moving and hiding this alone (`+SidePaneAway`), and the pane's own state, layout and
    /// motion never know. Made with the controller.
    var stage: SidePaneStage?
    /// The user opened it (More, the edge swipe, History, Find on Page, the Messages button). It
    /// shows where the layout allows (`DuoLayout.sidePaneColumn`), and comes back there after a
    /// fold. On Messages, where the pane cannot show, Messages fills the window instead.
    private(set) var isRequested = false
    private(set) var section: SidePaneSection = .reader
    /// The window's monotonic side-pane intent gate, bumped inside `SidePaneUIState`'s mutators on
    /// every real change of `isRequested`, `section`, or width / Full Width choice. Deferred work
    /// captures a ticket when it starts and passes `.late(ticket, door:)`, so a late completion
    /// never undoes a newer pane choice (its content still opens).
    private(set) var intents = IntentGate()
    /// The window draws what follows from the state (the bar, Messages' surface), in the same
    /// turn as the change. Set by the window.
    var onChange: () -> Void = {}

    /// Captures the current side-pane intent generation for work that finishes after a wait.
    func ticket() -> IntentGate.Ticket {
        intents.ticket()
    }

    /// True while `ticket` is still current; otherwise emits the stale-intent signpost for `door`
    /// and returns false without changing state or bumping `intents`.
    @discardableResult
    func checkCurrent(_ ticket: IntentGate.Ticket, door: StaticString) -> Bool {
        if intents.isCurrent(ticket) { return true }
        Signposts.signposter.emitEvent(Signposts.staleIntentDropped, "\(door, privacy: .public)")
        return false
    }

    /// True when `cause` may mutate side-pane state now. For `.late`, checks the ticket and emits
    /// the stale-intent signpost if it has been superseded.
    @discardableResult
    func allows(_ cause: PaneCause) -> Bool {
        switch cause {
        case .user: return true
        case .late(let ticket, let door): return checkCurrent(ticket, door: door)
        }
    }

    /// The one way `isRequested`, `section`, `restWidth`, and `takesOver` change together, so
    /// nothing ever sees half a change (a pane asked for on Reader never passes through "open on
    /// Messages"). `.user` applies and bumps `intents` on any real change. `.late` applies and
    /// bumps only if its ticket is still current; otherwise leaves pane state and `intents`
    /// unchanged, signposts `door`, and returns false.
    @discardableResult
    func set(
        requested: Bool? = nil, section: SidePaneSection? = nil,
        restWidth: SidePaneWidth? = nil, takesOver: Bool? = nil,
        cause: PaneCause
    ) -> Bool {
        guard allows(cause) else { return false }
        let requested = requested ?? isRequested
        let section = section ?? self.section
        let restWidth = restWidth ?? self.restWidth
        let takesOver = takesOver ?? self.takesOver
        let requestChanged = requested != isRequested || section != self.section
        let widthChanged = restWidth != self.restWidth || takesOver != self.takesOver
        let choiceChanged = restWidth != widthChoice.restWidth || takesOver != widthChoice.takesOver
        guard requestChanged || widthChanged || choiceChanged else { return true }
        isRequested = requested
        self.section = section
        self.restWidth = restWidth
        self.takesOver = takesOver
        widthChoice = WidthChoice(restWidth: restWidth, takesOver: takesOver)
        intents.request()
        if requestChanged { onChange() }
        return true
    }

    /// Records a width or Full Width choice synchronously when a move or settle begins (before the
    /// spring commits `restWidth`/`takesOver`), bumping `intents` through the owner so late work
    /// answering mid-spring cannot undo the choice (F6).
    @discardableResult
    func chooseWidth(restWidth: SidePaneWidth? = nil, takesOver: Bool? = nil, cause: PaneCause) -> Bool {
        guard allows(cause) else { return false }
        let next = WidthChoice(
            restWidth: restWidth ?? widthChoice.restWidth,
            takesOver: takesOver ?? widthChoice.takesOver
        )
        guard next != widthChoice else { return true }
        widthChoice = next
        intents.request()
        return true
    }

    /// Marks the start of a user divider drag (called once on `.began`, never on live `.changed`
    /// frames), bumping `intents` through the owner so late work answering mid-drag cannot alter
    /// the pane (F6).
    @discardableResult
    func beginUserWidthDrag(cause: PaneCause) -> Bool {
        guard allows(cause) else { return false }
        intents.request()
        return true
    }

    /// Commits `restWidth` and `takesOver` at the end of a divider settle whose choice was already
    /// authorized and recorded through `chooseWidth` or `beginUserWidthDrag`.
    func commitSettledWidth(restWidth: SidePaneWidth? = nil, takesOver: Bool? = nil) {
        if let restWidth { self.restWidth = restWidth }
        if let takesOver { self.takesOver = takesOver }
        widthChoice = WidthChoice(restWidth: self.restWidth, takesOver: self.takesOver)
    }

    /// Reconciles `widthChoice` with the committed `restWidth` and `takesOver` when a divider
    /// settle is cancelled before committing, so a repeated choice (such as Full Width) bumps
    /// `intents` instead of looking unchanged.
    func reconcileWidthChoice() {
        widthChoice = WidthChoice(restWidth: restWidth, takesOver: takesOver)
    }

    /// Restores saved scene state once at launch (`restoreSidePaneIfNeeded`), before interactive
    /// commands run. Does not bump `intents` so a cold-launch link's ticket stays valid.
    func restore(
        requested: Bool? = nil, section: SidePaneSection? = nil,
        restWidth: SidePaneWidth? = nil, takesOver: Bool? = nil
    ) {
        if let restWidth { self.restWidth = restWidth }
        if let takesOver { self.takesOver = takesOver }
        widthChoice = WidthChoice(restWidth: self.restWidth, takesOver: self.takesOver)
        let newRequested = requested ?? isRequested
        let newSection = section ?? self.section
        let requestChanged = newRequested != isRequested || newSection != self.section
        isRequested = newRequested
        self.section = newSection
        if requestChanged { onChange() }
    }

    /// Layout-only reconciliation (`messagesFollowLayout`, where a narrow window cannot show
    /// Messages over the gallery/sheet or an unfolded post viewer needs the page area back): does
    /// not take a `PaneCause` because it reconciles presentation constraints to the current layout,
    /// never deferred work.
    func reconcileForLayout(requested: Bool? = nil, takesOver: Bool? = nil) {
        var requestChanged = false
        if let requested, requested != isRequested {
            isRequested = requested
            requestChanged = true
        }
        if let takesOver {
            self.takesOver = takesOver
            widthChoice.takesOver = takesOver
        }
        if requestChanged { onChange() }
    }

    /// Runs one-shot deferred work through `LateWork`: always runs `content`, and runs `pane` only
    /// if `work.ticket` is still current on `intents` (otherwise signposts `door`).
    @discardableResult
    func finish(
        _ work: LateWork,
        door: StaticString,
        content: () -> Void,
        pane: () -> Void
    ) -> Bool {
        var mutable = work
        return mutable.finish(gate: intents, content: content, pane: pane, door: door) { dropped in
            Signposts.signposter.emitEvent(Signposts.staleIntentDropped, "\(dropped, privacy: .public)")
        }
    }

    /// Runs stateful deferred work (`inout LateWork`, such as an arrival that may time out) through
    /// `LateWork.finish`.
    @discardableResult
    func finish(
        work: inout LateWork,
        door: StaticString,
        content: () -> Void,
        pane: () -> Void
    ) -> Bool {
        work.finish(gate: intents, content: content, pane: pane, door: door) { dropped in
            Signposts.signposter.emitEvent(Signposts.staleIntentDropped, "\(dropped, privacy: .public)")
        }
    }

    /// Runs a timeout fallback through `LateWork.timeOut`.
    @discardableResult
    func timeOut(
        work: inout LateWork,
        door: StaticString,
        content: () -> Void,
        pane: () -> Void
    ) -> Bool {
        work.timeOut(gate: intents, content: content, pane: pane, door: door) { dropped in
            Signposts.signposter.emitEvent(Signposts.staleIntentDropped, "\(dropped, privacy: .public)")
        }
    }

    /// The newest open or close of the pane: an older run's end does nothing (`setSidePane`).
    var motionGeneration = 0
    var leading: NSLayoutConstraint?
    var width: NSLayoutConstraint?
    /// The open and close spring is running: layout passes leave the pane's transform to it.
    var isAnimating = false
    /// Drives the open and close slide frame by frame: its value is the pane's offset from its
    /// column toward the trailing edge, in points (0 = in place). It lands on its rest once it is
    /// within half a point and moves less than that a frame, as the divider's settle does: the
    /// spring's sub-point tail would otherwise keep the slide running about 0.4 s after the eye
    /// sees it stop, and the bar takes only the starting control's taps until the slide ends.
    let slideDriver = SpringDriver(spring: Motion.sidebarSettleSpring(flicked: false), restDistance: 0.5)
    /// The caller's completion for the running open or close slide, ended early if turned around.
    var slideCompletion: (() -> Void)?
    /// While an opening slides, the pages' trailing constant it keeps so the page stays wide under
    /// the pane until the rest.
    var heldPanesTrailing: CGFloat?
    /// An opening slide held the page wide while `duo.layout` narrowed: the pool still owes a
    /// `panesDidChange()` once the page gets its rest frame.
    var slideOwesPanesDidChange = false
    /// The chrome lane's endpoints for the running slide: what is drawn at `fromOffset` when the
    /// slide starts or turns around, and the new layout's lane at `toOffset`. Set while a slide
    /// drives the bar's lane per frame.
    var slideLane: (from: ClosedRange<CGFloat>, fromOffset: CGFloat, to: ClosedRange<CGFloat>, toOffset: CGFloat)?
    /// The pane's column and chrome lane right after the start layout: if either moves mid-slide
    /// without a bounds change, the slide settles first.
    var slideStartLayout: (column: CGRect?, lane: ClosedRange<CGFloat>)?
    /// The root view's bounds size when `slideLane` was captured: a resize mid-slide settles first.
    var slideBoundsSize: CGSize = .zero
    /// A slide deferred the bar's lane or the page's trailing edge while `duo.layout` updated; the
    /// next `updateDuoLayout` after the slide ends flushes both even when `layout == previous`.
    var slideDeferredLayout = false
    #if DEBUG
    /// Frame and work timing for the running open or close slide (`-PlainMeasureDivider`).
    var slideMeter: SidePaneDividerMeter?
    /// Frames placed in the running animated slide (`-PlainStallSlide`).
    var slideStallFrames = 0
    /// Frame number recorded by `slideMeter` during the running slide.
    var slideMeterFrame = 0
    #endif
    /// The edge swipe that opens it, and the column it is dragging the pane into.
    let edgePan = UIScreenEdgePanGestureRecognizer()
    var dragColumn: CGRect?
    var gestures: SidePaneGestures?
    /// Watches touches on the side pane while the search sheet is open; owned by the pane's view
    /// as one of its gesture recognizers.
    weak var touchWatcher: SidePaneTouchWatcher?
    var openInterval: OSSignpostIntervalState?
    var closeInterval: OSSignpostIntervalState?
    /// The state was read from the scene once.
    var didRestore = false
    /// This launch opens a page link from outside (`launchWillOpen`): a pane left on Messages
    /// comes back closed, so the chat never shows before the link's page, not even for a frame.
    var restoresMessagesClosed = false
    /// The width the divider rests at in this window, and whether the pane has the whole width.
    /// What the layout is decided from: mutated only through `SidePaneUIState` methods (F6), and
    /// they come back with the scene.
    private(set) var restWidth: SidePaneWidth = .narrow
    private(set) var takesOver = false
    /// The latest width/Full Width choice the person asked for (updated synchronously before a
    /// spring commits `restWidth`/`takesOver`).
    private(set) var widthChoice = WidthChoice()
    /// The page shows although the layout has the pane take over: a drag or a settle is giving
    /// the width back.
    var revealsPage = false
    /// The status items sit over the open pane (its header shares their row or sits under them):
    /// they take the pane's paper's style, not the dark private start screen's light one.
    var holdsStatusItems = false
    /// The divider between the page and the pane: its handle, drag, settle and keys.
    var divider: SidePaneDividerController?
}

// MARK: - The side pane (Reader, Find, History next to the page)

/// On a wide screen (the top bar's screens: the Duo's inner screen) the side pane shows the page's
/// article, Find's matches or History in a column beside the page: 30% of the pages' width, at
/// least 250 pt, on the trailing side. In a split it takes the second pane's place; partly folded
/// the page and the pane take one side of the fold each. More's Show Side Pane, a swipe in from the
/// trailing edge, History and Find on Page open it; its close button, a swipe toward the edge and
/// More's Hide Side Pane close it. Opening narrows the page once, inside the pane's spring.
extension BrowserViewController {
    /// The side pane is open and on screen.
    var isSidePaneShown: Bool { sidePaneUI.isRequested && duo.layout?.sidePaneColumn != nil }

    /// The side pane works in the layout's x, measured from the leading edge: `DuoLayout`'s frames
    /// reach the pane, the pages and the bar through leading and trailing constraints, so in a
    /// right-to-left layout the pane sits at the left and mirrors as a whole, header and seam
    /// included. What the pane sets by hand (transforms, frames, touches, the edge it slides from)
    /// goes through these: 1 or -1 for a distance along x, and a frame on the screen.
    var sidePaneDirection: CGFloat { view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1 }

    /// `rect`, in the layout's leading-based x, where it is on the screen (the root view).
    func sidePaneScreenRect(_ rect: CGRect) -> CGRect {
        guard sidePaneDirection < 0, !rect.isNull else { return rect }
        return CGRect(x: view.bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
    }

    /// The pane's trailing edge on the screen: where it slides in from and where its swipe goes.
    var sidePaneEdge: UIRectEdge { sidePaneDirection < 0 ? .left : .right }

    /// Sets up the edge swipe. Called once from `viewDidLoad`.
    func installSidePane() {
        let gestures = SidePaneGestures(browser: self)
        sidePaneUI.gestures = gestures
        let pan = sidePaneUI.edgePan
        pan.edges = sidePaneEdge
        // The edge follows the layout's direction (`sidePaneEdge`), set again if it changes.
        registerForTraitChanges([UITraitLayoutDirection.self]) { (controller: BrowserViewController, _) in
            controller.sidePaneUI.edgePan.edges = controller.sidePaneEdge
        }
        pan.name = "side pane edge"
        pan.delegate = gestures
        pan.addTarget(gestures, action: #selector(SidePaneGestures.edgePanned(_:)))
        view.addGestureRecognizer(pan)
        // The reader check reports after a load: the pane's Reader may have an article now.
        session.reader.onAvailability = { [weak self] webView, _ in
            guard let self, let tab = currentTab, session.pool.webView(for: tab) === webView else { return }
            sidePanePageDidChange()
        }
    }

    /// Reader cannot work for the focused page: none is open, or its check said it has no article.
    /// (Still unknown while it loads: Reader stays offered.)
    var sidePaneReaderUnusable: Bool {
        guard let tab = currentTab, tab.url != nil, let page = session.pool.webView(for: tab) else { return true }
        return session.reader.isAvailable(in: page) == false
    }

    /// What shows in Reader's place while it cannot work for the page: Find on a page, else
    /// History (docs/state-rules.md: every control earns its place).
    var sidePaneReaderStandIn: SidePaneSection {
        let hasPage = currentTab.map { $0.url != nil && session.pool.webView(for: $0) != nil } ?? false
        return hasPage ? .find : .history
    }

    /// Opens the pane on `section` (or what it showed last), animated.
    @discardableResult
    func openSidePane(_ section: SidePaneSection? = nil, focus: Bool = false, cause: PaneCause) -> Bool {
        guard sidePaneUI.allows(cause) else { return false }
        guard duo.layout?.sidePaneAvailable == true else {
            if cause.isUser { Haptic.nothingThere.play() }
            return false
        }
        let controller = makeSidePaneIfNeeded()
        // Asked for from outside the switcher (a message's notice, a link): the switcher leaves
        // first, so the pane never opens out of sight or beside it.
        if isShowingGallery { dismissGalleryFading() }
        // A close by the divider still settling turns around where the pane is, on the divider's
        // own spring: the state says open, then the spring heads back to the rest.
        if !sidePaneUI.isRequested, let divider = sidePaneUI.divider, divider.isSettlingToClose {
            let section = section ?? sidePaneUI.section
            controller.show(section)
            guard sidePaneUI.set(requested: true, section: section, takesOver: false, cause: cause) else { return false }
            saveSidePaneState()
            divider.reopen()
            if isSplit, session.tabs.focusedPane != 0 { focusPane(0) }
            if focus { controller.focusSection() }
            return true
        }
        // Anything else the divider is doing (a finger on it) ends now, and the pane opens from there.
        sidePaneUI.divider?.cancel()
        if sidePaneUI.isRequested {
            let shown = showSidePaneSection(section ?? sidePaneUI.section, cause: cause)
            if shown, focus { controller.focusSection() }
            return shown
        }
        let section = section ?? sidePaneUI.section
        let signposter = Signposts.signposter
        if let interval = sidePaneUI.openInterval { signposter.endInterval(Signposts.sidePaneOpen, interval) }
        sidePaneUI.openInterval = signposter.beginInterval(
            Signposts.sidePaneOpen, id: signposter.makeSignpostID(), "\(section.rawValue)"
        )
        controller.show(section)
        // In a split the pane takes the second pane's place: the first is the page it serves.
        if isSplit, session.tabs.focusedPane != 0 { focusPane(0) }
        // The pane opens beside the page at the window's width, never over it.
        let opened = setSidePane(open: true, section: section, takesOver: false, flicked: false, cause: cause)
        if opened, focus { controller.focusSection() }
        return opened
    }

    /// Closes the pane; the page gets its width back inside the same spring.
    @discardableResult
    func closeSidePane(animated: Bool, flicked: Bool = false, cause: PaneCause) -> Bool {
        guard sidePaneUI.allows(cause) else { return false }
        guard sidePaneUI.isRequested else { return true }
        // A width change by the divider still settling turns toward the edge where the pane is.
        if animated, let divider = sidePaneUI.divider, divider.closeWhileSettling(cause: cause) { return true }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.sidePaneClose, id: signposter.makeSignpostID())
        sidePaneUI.divider?.cancel()
        sidePaneUI.controller?.paneWillHide()
        // Closing gives the page back; the next open is beside it again.
        return setSidePane(open: false, takesOver: false, flicked: flicked, animated: animated, cause: cause) {
            signposter.endInterval(Signposts.sidePaneClose, interval)
        }
    }

    @discardableResult
    func toggleSidePane(cause: PaneCause) -> Bool {
        sidePaneUI.isRequested ? closeSidePane(animated: true, cause: cause) : openSidePane(cause: cause)
    }

    /// The segmented control (or History, Find on Page) picked `section`.
    @discardableResult
    func showSidePaneSection(_ section: SidePaneSection, cause: PaneCause) -> Bool {
        guard sidePaneUI.allows(cause) else { return false }
        let changed = sidePaneUI.section != section
        if changed {
            Signposts.signposter.emitEvent(Signposts.sidePaneSection, "\(section.rawValue)")
            sidePaneUI.controller?.paneWillHide()
        }
        // Messages picked in the moment before its service exists: made now, as the pill's tap does.
        if section == .messages, messagesModel == nil { MessagesEntry.makeService?() }
        // The bar follows the state by itself (`sideRequestDidChange`).
        guard sidePaneUI.set(section: section, cause: cause) else { return false }
        sidePaneUI.controller?.show(section)
        saveSidePaneState()
        return true
    }

    /// The focused page changed: the pane's section follows it.
    func sidePanePageDidChange() {
        guard isSidePaneShown else { return }
        sidePaneUI.controller?.pageDidChange()
    }

    /// The page sheet's window chip: Show or Hide Side Pane where the pane can show.
    func sidePaneMenuItems(_ rules: ControlRules) -> [UIMenuElement] {
        switch rules.sidePane {
        case .hidden:
            return []
        case .show:
            let show = UIAction(title: String(localized: "Show Side Pane"), image: UIImage(systemName: "sidebar.trailing")) { [weak self] _ in
                self?.openSidePane(cause: .user)
            }
            show.accessibilityIdentifier = "menu.sidePane"
            return [show]
        case .hide:
            let hide = UIAction(title: String(localized: "Hide Side Pane"), image: UIImage(systemName: "sidebar.trailing")) { [weak self] _ in
                self?.closeSidePane(animated: true, cause: .user)
            }
            hide.accessibilityIdentifier = "menu.sidePane"
            // On: the page sheet's Side Pane chip shows in the accent while the pane is open.
            hide.state = .on
            return [hide]
        }
    }

    // MARK: Layout

    /// Places the pane in its column (or out of sight), under the top bar's row and clear of the
    /// status corner. Called on every Duo layout pass, before the guard that skips unchanged
    /// layouts, since the row and the corner move on their own.
    func applySidePaneLayout(_ layout: DuoLayout) {
        guard let controller = sidePaneUI.controller else { return }
        // A fold's regions or the pages' span changed under a drag or settle (book pose arriving
        // through `updateViewConstraints`, with no size transition): it stops at the window's
        // width, and this pass places everything.
        if sidePaneUI.isRequested, let span = sidePaneUI.divider?.activeSpan, layout.sidePaneDivider?.span != span {
            sidePaneUI.divider?.cancel(relayout: false)
        }
        // A divider drag or settle places the pane itself (`dragColumn`), as the edge swipe does.
        let column = sidePaneUI.dragColumn ?? (sidePaneUI.isRequested ? layout.sidePaneColumn : nil)
        guard let column else {
            setSidePaneHoldsStatusItems(false)
            if !sidePaneUI.isAnimating { controller.view.isHidden = true }
            panes.slots[1].view.isHidden = false
            if panes.view.accessibilityElementsHidden { panes.view.accessibilityElementsHidden = false }
            sidePaneUI.divider?.place(column: nil, layout: layout)
            return
        }
        // What the pane shows is the state's section: a section asked for while the pane was out
        // of sight (Messages opened on the folded phone) is the one it comes back on. Before it
        // shows, so it is simply there.
        // Not Messages while the surface still holds it (an unfold, before Messages follows the
        // layout): `messagesFollowLayout` lands the surface's chat in the pane first, then shows
        // it, so the chat the pane held before the fold is never marked on screen, nor read.
        if sidePaneUI.isRequested, controller.asked != sidePaneUI.section || controller.section != sidePaneUI.section,
           !(sidePaneUI.section == .messages && messagesSurfaceHoldsMessages) {
            controller.show(sidePaneUI.section)
        }
        controller.view.isHidden = false
        updateSidePaneStatusGround()
        if let span = sidePaneUI.divider?.activeSpan, sidePaneUI.dragColumn != nil {
            // The divider is moving: the pane is a card as wide as the pages, laid out once and slid
            // into the column by a transform (`SidePaneDividerController.apply`); its header and
            // content are frozen, so no frame inside it changes per frame.
            setConstant(sidePaneUI.leading, span.lowerBound)
            setConstant(sidePaneUI.width, span.upperBound - span.lowerBound)
            controller.view.transform = CGAffineTransform(translationX: sidePaneDirection * (column.minX - span.lowerBound), y: 0)
        } else {
            if !sidePaneUI.isAnimating, controller.view.transform != .identity, sidePaneUI.dragColumn == nil {
                controller.view.transform = .identity
            }
            // Partly folded, the fold lies between the page and the pane's column: the pane's
            // paper runs from the page's edge across it (the gap read as a blank column), and its
            // header and content keep to the column, off the fold.
            let acrossFold = foldBefore(column)
            setConstant(sidePaneUI.leading, column.minX - acrossFold)
            setConstant(sidePaneUI.width, column.width + acrossFold)
            controller.setLeadingInset(acrossFold)
            let placement = sidePaneHeaderPlacement(column: column, layout: layout, pane: controller)
            controller.setHeaderPlacement(placement)
            setSidePaneHoldsStatusItems(sidePaneUI.isRequested && sidePaneCoversStatusItems(column))
        }
        // The hairline shows wherever the pane's paper meets the page.
        controller.setSeparatorHidden(false)
        if sidePaneUI.isRequested { controller.setTakeOver(available: layout.sidePaneDivider != nil, active: layout.sidePaneTakesOver) }
        // A covered second pane keeps its page, out of sight (no touches, no drawing); with the
        // whole width every page does, at the frame it keeps for coming back.
        panes.slots[1].view.isHidden = sidePaneUI.isRequested && layout.sidePaneCoversSecondPane
        // The pages stay drawn under the opaque pane (a hidden web view stops painting and comes
        // back blank for a moment); only VoiceOver leaves them.
        let hidesPages = sidePaneUI.isRequested && layout.sidePaneTakesOver && !sidePaneUI.revealsPage
        if panes.view.accessibilityElementsHidden != hidesPages { panes.view.accessibilityElementsHidden = hidesPages }
        // The pane with the whole width covers the page: the page's card follows (`isPageCovered`).
        darkPagesFollowCover()
        sidePaneUI.divider?.place(column: sidePaneUI.isRequested ? column : nil, layout: layout)
    }

    /// Where the pane's header sits (`SidePaneHeaderPlacement`): on the top bar's row beside it;
    /// under the row where the bar is over the column (the pane with the whole width, or dragged
    /// past the page's minimum); where the status items sit over the column (the Duo's clock and
    /// battery in the top-trailing corner), on their row too, ending before them, wherever the
    /// room beside them holds the whole header, else under them. `moving`: the divider is moving,
    /// and a header under the items stays there until the rest.
    func sidePaneHeaderPlacement(
        column: CGRect, layout: DuoLayout, pane: SidePaneController, moving: Bool = false, laneEnd: CGFloat? = nil
    ) -> SidePaneHeaderPlacement {
        let laneEnd = laneEnd ?? sidePaneUI.slideLane?.to.upperBound ?? (duo.laneLeading.constant + duo.laneWidth.constant)
        return SidePaneHeaderPlacement.make(
            geometry: makeTopGeometry(stripHeight: 0), shown: sidePaneScreenRect(column),
            barOverColumn: layout.chromeOnTop && laneEnd > column.minX + 1, rightToLeft: sidePaneDirection < 0,
            headerWidth: pane.headerRoom, holdsBelow: moving && pane.headerArrangement == .underStatusItems
        )
    }

    /// The status items' corner lies over `column` (on screen): the pane's opaque paper is under
    /// them, whatever its header does (beside them, under them, or under the bar's row while the
    /// pane has the whole width: the pane sits over the bar's band, under its controls).
    func sidePaneCoversStatusItems(_ column: CGRect) -> Bool {
        guard let corner = makeTopGeometry(stripHeight: 0).corner else { return false }
        let shown = sidePaneScreenRect(column)
        return corner.maxX > shown.minX && corner.minX < shown.maxX
    }

    /// An iPad's status bar runs over the page's end and the pane's, in one color. In private it is light on
    /// Pine, so Pine runs on across the pane's top (left to the system, which reads each end's ground, the
    /// clock often turned black on Pine). The Duo's stands whole over one of the two.
    @discardableResult
    func updateSidePaneStatusGround() -> Bool {
        guard let pane = sidePaneUI.controller else { return false }
        let shows = pill.isPrivateTint && duo.topGeometry != nil && makeTopGeometry(stripHeight: 0).corner == nil
        pane.setStatusGround(height: view.safeAreaInsets.top, shown: shows)
        return shows
    }

    /// The clock and battery over the pane's paper take the system's style (dark on Paper in light
    /// mode), even over a private start screen's tab, whose light style would vanish on it.
    func setSidePaneHoldsStatusItems(_ holds: Bool) {
        guard sidePaneUI.holdsStatusItems != holds else { return }
        sidePaneUI.holdsStatusItems = holds
        setNeedsStatusBarAppearanceUpdate()
    }

    /// The width of an active fold that ends where `column` starts (book pose: the page on one
    /// side, the pane's column on the other), else 0.
    func foldBefore(_ column: CGRect) -> CGFloat {
        guard let division = view.reservedRegions(kind: .division, options: .includeInactive).first, division.isActive,
              let fold = DuoLayout.verticalFold(division.frame), abs(column.minX - fold.maxX) < 0.5 else { return 0 }
        return fold.width
    }

    /// How far the pane travels between its column and out of sight past the trailing edge: its
    /// width, the fold its paper crosses, and a little more for its shadowless edge.
    func sidePaneTravel(_ column: CGRect) -> CGFloat {
        column.width + foldBefore(column) + Spacing.s
    }

    private func setConstant(_ constraint: NSLayoutConstraint?, _ value: CGFloat) {
        guard let constraint, constraint.constant != value else { return }
        constraint.constant = value
    }

    func makeSidePaneIfNeeded() -> SidePaneController {
        if let controller = sidePaneUI.controller { return controller }
        let controller = SidePaneController()
        controller.browser = self
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        // Over the pages, the sidebar and the strip; under the chrome, the toast and the search sheet.
        let stage = SidePaneStage(frame: view.bounds)
        stage.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(stage, aboveSubview: pageAreaTopView)
        stage.addSubview(controller.view)
        sidePaneUI.stage = stage
        // Made while the switcher shows (an unfold): over it, as a pane it opened beside is, and
        // out of sight until it leaves.
        if isSidePanePutAway, let gallery = tabsUI.gallery { view.insertSubview(stage, aboveSubview: gallery.view) }
        placeSidePane(away: 1)
        restSidePaneAway()
        let leading = controller.view.leadingAnchor.constraint(equalTo: stage.leadingAnchor)
        let width = controller.view.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            leading, width,
            controller.view.topAnchor.constraint(equalTo: stage.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
        ])
        controller.didMove(toParent: self)
        controller.view.isHidden = true
        let swipe = UISwipeGestureRecognizer(target: sidePaneUI.gestures, action: #selector(SidePaneGestures.paneSwiped(_:)))
        swipe.direction = sidePaneDirection < 0 ? .left : .right
        swipe.delegate = sidePaneUI.gestures
        controller.view.addGestureRecognizer(swipe)
        let touchWatcher = SidePaneTouchWatcher(target: self, action: #selector(paneTouchedWhileSearching))
        touchWatcher.shouldTrack = { [weak self] in self?.isEditingAddress ?? false }
        touchWatcher.onTextInputBegin = { [weak self] input in self?.paneTouchDidBegin(on: input) }
        touchWatcher.onNonTextBegin = { [weak self] in self?.paneTouchDidBegin(on: nil) }
        touchWatcher.onControlLift = { [weak self] in self?.paneTouchDidBegin(on: nil) }
        touchWatcher.onCancel = { [weak self] in self?.paneTouchDidCancel() }
        controller.view.addGestureRecognizer(touchWatcher)
        sidePaneUI.controller = controller
        sidePaneUI.touchWatcher = touchWatcher
        sidePaneUI.leading = leading
        sidePaneUI.width = width
        sidePaneUI.divider = SidePaneDividerController(browser: self, pane: controller)
        return controller
    }

    /// Opens or closes the pane: the state changes first (the bar draws itself from it in the
    /// same turn), then the layout is decided for it and laid out once inside the spring (each
    /// web view gets one new frame), the pane slides in from or out to the trailing edge, and the
    /// page insets follow when it rests.
    ///
    /// A call while an earlier one still moves turns the pane around from where it is: the spring
    /// retargets from the place on screen, and only the newest run's end does the rest work,
    /// reading the state as it is then, never what its own call asked for. (Before 2026-12-09
    /// every run's end acted on its own `open`, and a reopen first threw the pane back off screen.)
    @discardableResult
    func setSidePane(
        open: Bool, section: SidePaneSection? = nil, takesOver: Bool? = nil, flicked: Bool, animated: Bool = true,
        cause: PaneCause, completion: (() -> Void)? = nil
    ) -> Bool {
        guard sidePaneUI.allows(cause) else {
            completion?()
            return false
        }
        guard let controller = sidePaneUI.controller else {
            // No pane was ever made here: only the state changes (never left open with nothing
            // to close).
            if !open {
                sidePaneUI.set(requested: false, takesOver: takesOver, cause: cause)
                saveSidePaneState()
            }
            completion?()
            return true
        }
        guard sidePaneUI.set(requested: open, section: section, takesOver: takesOver, cause: cause) else {
            completion?()
            return false
        }
        saveSidePaneState()
        animateSidePanePresentation(controller: controller, open: open, flicked: flicked, animated: animated, completion: completion)
        return true
    }

    /// Reconciles the side pane's visible presentation to the CURRENT `sidePaneUI.isRequested`
    /// without changing `isRequested`, `section`, or `intents`. Called by `messagesFollowLayout`
    /// when a window resize moves Messages between surface and side pane, and by `settleSidePane`
    /// when its scene enters the background.
    func reconcileSidePanePresentation(open: Bool, animated: Bool = false) {
        guard let controller = sidePaneUI.controller else { return }
        animateSidePanePresentation(controller: controller, open: open, flicked: false, animated: animated, completion: nil)
    }

    /// This window's scene left the screen: settle any side-pane slide in flight.
    @objc func sidePaneSceneDidEnterBackground(_ notification: Notification) {
        guard let scene = view.window?.windowScene, (notification.object as? UIScene) === scene else { return }
        // A stuck gesture takes its cancelled path before the settles put everything at rest.
        dropStaleTouches()
        // The divider's settle first: while it runs the pane's settle leaves the pane to it.
        sidePaneUI.divider?.settleNow()
        settleSidePane()
        settleMessagesSurface()
    }

    /// Settles a side-pane slide in flight (the scene left the screen or the window changed size),
    /// putting the pane where the state says.
    func settleSidePane() {
        guard let controller = sidePaneUI.controller, sidePaneUI.isAnimating,
              sidePaneUI.divider?.isActive != true else {
            clearSlideLane()
            sidePaneUI.heldPanesTrailing = nil
            if sidePaneUI.slideOwesPanesDidChange {
                if sidePaneUI.slideDeferredLayout {
                    updateDuoLayout()
                    UIView.performWithoutAnimation { view.layoutIfNeeded() }
                }
                if sidePaneUI.slideOwesPanesDidChange {
                    sidePaneUI.slideOwesPanesDidChange = false
                    session.pool.panesDidChange()
                }
            }
            return
        }
        if sidePaneUI.dragColumn != nil {
            guard !sidePaneUI.isRequested else { return }
            // An edge swipe sliding back out: stop it now so its completion does nothing.
            sidePaneUI.slideDriver.stop()
            clearSlideLane()
            sidePaneUI.heldPanesTrailing = nil
            sidePaneUI.motionGeneration += 1
            controller.view.layer.removeAllAnimations()
            UIView.performWithoutAnimation { finishEdgeSwipeSlideBack(controller) }
            if sidePaneUI.slideOwesPanesDidChange {
                sidePaneUI.slideOwesPanesDidChange = false
                session.pool.panesDidChange()
            }
            return
        }
        clearSlideLane()
        sidePaneUI.heldPanesTrailing = nil
        reconcileSidePanePresentation(open: sidePaneUI.isRequested, animated: false)
    }

    /// Ends the slide's hold on the bar and the page: the lane, the start layout and the bar's starter.
    /// Every path that ends a slide calls it (rest, snap, settle, edge swipe), so the bar never stays dead.
    func clearSlideLane() {
        sidePaneUI.slideLane = nil
        sidePaneUI.slideStartLayout = nil
        barRow.slideStarter = nil
    }

    /// Bounds for the chrome lane's slide progress: allows a bounce past the end (up to a quarter
    /// of the travel), never back past where the slide started.
    private static let slideLaneProgressBounds: ClosedRange<CGFloat> = 0...1.25

    /// Places the pane at `offset` points past its column toward the trailing edge, and while a
    /// slide drives the bar (`slideLane`), moves the chrome lane along the same clock.
    func placeSidePaneSlide(_ controller: SidePaneController, at offset: CGFloat) {
        #if DEBUG
        let start = CACurrentMediaTime()
        let cpuStart = SidePaneDividerMeter.threadCPUSeconds()
        let transformStart = CACurrentMediaTime()
        #endif
        controller.view.transform = offset == 0
            ? .identity
            : CGAffineTransform(translationX: sidePaneDirection * offset, y: 0)
        #if DEBUG
        let transformDuration = CACurrentMediaTime() - transformStart
        var laneDuration: CFTimeInterval = 0
        var layoutDuration: CFTimeInterval = 0
        #endif
        if let lane = sidePaneUI.slideLane {
            // A bounce past the end (up to a quarter of the travel) keeps the bar joined to the
            // pane; the lane never moves back past where the slide started, so a turn-around that
            // still carries the old speed cannot push the bar past its first place. Under a point
            // left puts the lane at its end.
            let span = lane.fromOffset - lane.toOffset
            let progress: CGFloat
            if abs(span) < 1 {
                progress = 1
            } else {
                let raw = (lane.fromOffset - offset) / span
                let bounds = Self.slideLaneProgressBounds
                progress = min(max(raw, bounds.lowerBound), bounds.upperBound)
            }
            let lower = lane.from.lowerBound + (lane.to.lowerBound - lane.from.lowerBound) * progress
            let upper = lane.from.upperBound + (lane.to.upperBound - lane.from.upperBound) * progress
            let width = max(0, upper - lower)
            #if DEBUG
            let laneStart = CACurrentMediaTime()
            #endif
            if duo.laneLeading.constant != lower { duo.laneLeading.constant = lower }
            if duo.laneWidth.constant != width { duo.laneWidth.constant = width }
            #if DEBUG
            let layoutStart = CACurrentMediaTime()
            laneDuration = layoutStart - laneStart
            #endif
            view.layoutIfNeeded()
            #if DEBUG
            layoutDuration = CACurrentMediaTime() - layoutStart
            #endif
        }
        #if DEBUG
        let cpu = SidePaneDividerMeter.threadCPUSeconds() - cpuStart
        let wall = CACurrentMediaTime() - start
        if let meter = sidePaneUI.slideMeter {
            let frame = sidePaneUI.slideMeterFrame
            sidePaneUI.slideMeterFrame += 1
            meter.record(
                work: wall,
                parts: SidePaneDividerMeter.Parts(
                    transformMs: transformDuration * 1000,
                    laneMs: laneDuration * 1000,
                    layoutMs: layoutDuration * 1000,
                    wallMs: wall * 1000,
                    cpuMs: cpu * 1000,
                    frame: frame
                )
            )
        }
        if sidePaneUI.slideLane != nil {
            sidePaneUI.slideStallFrames += 1
            if sidePaneUI.slideStallFrames == 3, let stall = Self.debugSlideStall {
                // Debug frame strips only; a stall in the middle of the slide shows it pausing and
                // going on from where it was, never jumping.
                let end = CACurrentMediaTime() + stall
                while CACurrentMediaTime() < end {}
            }
        }
        #endif
    }

    private func animateSidePanePresentation(
        controller: SidePaneController, open: Bool, flicked: Bool, animated: Bool, completion: (() -> Void)?
    ) {
        // A run that is turned around ends its caller's wait at once.
        let priorCompletion = sidePaneUI.slideCompletion
        sidePaneUI.slideCompletion = nil
        priorCompletion?()
        sidePaneUI.slideCompletion = completion
        // Nothing is drawn in the background; a slide started there would come back already over,
        // in one frame.
        // Nor under the switcher, which has put the pane away.
        let animated = animated && view.window?.windowScene?.activationState != .background
            && sidePaneUI.stage?.isHidden != true
        // Still on its way out (or in) from an earlier call: it turns around from there.
        let inFlight = sidePaneUI.isAnimating && !controller.view.isHidden
        let wasDragging = sidePaneUI.dragColumn != nil
        sidePaneUI.motionGeneration += 1
        let generation = sidePaneUI.motionGeneration
        sidePaneUI.isAnimating = true
        // The column it opens into (the divider may have left the constraint at another width).
        let offset = (open ? sidePaneColumnIfOpened().map { sidePaneTravel($0) } : nil)
            ?? (sidePaneUI.width?.constant ?? 0) + Spacing.s
        if open {
            controller.view.isHidden = false
            if !wasDragging, !inFlight {
                controller.view.transform = CGAffineTransform(translationX: sidePaneDirection * offset, y: 0)
                // Its content laid out at the open width before the spring, so only the slide
                // moves: laid out inside it, from the closed pane's zero width, the picker and
                // the rows flew in from the corner over the bar (owner, 2026-12-07: "the show
                // side pane button transition also stutters").
                if let column = sidePaneColumnIfOpened(), column.width > 0 {
                    UIView.performWithoutAnimation {
                        // Bounds and center, not frame: the slide's transform is already set.
                        controller.view.bounds = CGRect(x: 0, y: 0, width: column.width, height: view.bounds.height)
                        controller.view.center = CGPoint(x: column.midX, y: view.bounds.midY)
                        // In private the Pine over its header is there from the first frame: a pane that
                        // was never open yet grew both from its top edge during the slide, over the battery.
                        if updateSidePaneStatusGround() {
                            let layout = DuoLayout(layoutInput())
                            controller.setHeaderPlacement(sidePaneHeaderPlacement(
                                column: column, layout: layout, pane: controller, laneEnd: layout.chromeLane.upperBound
                            ))
                        }
                        controller.view.layoutIfNeeded()
                    }
                }
            }
        }
        sidePaneUI.dragColumn = nil
        let shown = sidePaneDirection * controller.view.transform.tx
        if !sidePaneUI.slideDriver.isRunning {
            sidePaneUI.slideDriver.jump(to: shown)
        }
        let target: CGFloat = open ? 0 : (sidePaneUI.width?.constant ?? offset) + Spacing.s
        let done = { [weak self] in
            // A newer open or close took over: its own end does the rest.
            guard let self, generation == sidePaneUI.motionGeneration else { return }
            let finish = sidePaneUI.slideCompletion
            sidePaneUI.slideCompletion = nil
            #if DEBUG
            sidePaneUI.slideMeter?.report()
            sidePaneUI.slideMeter = nil
            #endif
            clearSlideLane()
            sidePaneUI.heldPanesTrailing = nil
            sidePaneUI.isAnimating = false
            let isOpen = sidePaneUI.isRequested
            if !isOpen {
                controller.view.isHidden = true
                controller.view.transform = .identity
            }
            // Puts the page at its rest width under the pane (one re-wrap, at the rest) and the
            // bar's lane at the layout's lane.
            updateDuoLayout()
            UIView.performWithoutAnimation { view.layoutIfNeeded() }
            if sidePaneUI.slideOwesPanesDidChange {
                sidePaneUI.slideOwesPanesDidChange = false
                session.pool.panesDidChange()
            }
            updatePageInsets()
            updateButtons()
            if isOpen { sidePaneUI.controller?.pageDidChange() }
            if let interval = sidePaneUI.openInterval {
                Signposts.signposter.endInterval(Signposts.sidePaneOpen, interval)
                sidePaneUI.openInterval = nil
            }
            finish?()
        }
        let snap = { [self] in
            // An open or close still sliding stops where the state puts it, not after its own end.
            sidePaneUI.slideDriver.stop()
            controller.view.layer.removeAllAnimations()
            #if DEBUG
            sidePaneUI.slideMeter?.cancel()
            sidePaneUI.slideMeter = nil
            #endif
            sidePaneUI.heldPanesTrailing = nil
            clearSlideLane()
            UIView.performWithoutAnimation {
                updateDuoLayout()
                view.layoutIfNeeded()
                sidePaneUI.slideDriver.jump(to: target)
                placeSidePaneSlide(controller, at: target)
            }
            if sidePaneUI.slideOwesPanesDidChange {
                sidePaneUI.slideOwesPanesDidChange = false
                session.pool.panesDidChange()
            }
        }
        guard animated else {
            snap()
            done()
            return
        }
        // Reduce Motion: a 0.2 s crossfade of the window's content, as the side tabs do; the
        // pane never cuts in or out (docs/ui-motion.md, rule 5).
        if Motion.prefersCrossfade {
            Motion.crossfade(view, changes: snap, completion: done)
            return
        }
        let wasHeld = sidePaneUI.heldPanesTrailing != nil
        if open {
            if sidePaneUI.heldPanesTrailing == nil {
                sidePaneUI.heldPanesTrailing = duo.panesTrailing.constant
                session.pool.panesWillChange()
                // Pair the hold's panesWillChange with panesDidChange at rest, snap or settle
                // (even at Full Width), so content-mode checks never stay paused.
                sidePaneUI.slideOwesPanesDidChange = true
            }
        } else {
            sidePaneUI.heldPanesTrailing = nil
        }
        let spring = Motion.sidebarSettleSpring(flicked: flicked)
        let fromLeading = duo.laneLeading.constant
        let fromLane = fromLeading...(fromLeading + max(0, duo.laneWidth.constant))
        let initialToLane = DuoLayout(layoutInput()).chromeLane
        // Record the pane's drawn leading x before the start layout: if a turn-around moves the
        // column, the driver shifts so what is drawn stays put and keeps its speed.
        let oldLeading = (inFlight || wasDragging) ? sidePaneUI.leading?.constant : nil
        let drawnX = oldLeading.map { $0 + sidePaneDirection * controller.view.transform.tx }
        sidePaneUI.slideStartLayout = nil
        sidePaneUI.slideLane = (
            from: fromLane,
            fromOffset: sidePaneUI.slideDriver.value,
            to: initialToLane,
            toOffset: target
        )
        barRow.slideStarter = barRow.armedStarter
        sidePaneUI.slideBoundsSize = view.bounds.size
        sidePaneUI.slideDeferredLayout = true
        let noted = !open && !wasHeld ? widenPanesForSidePaneClose() : false
        applyDuoLayout(noteSizes: !noted)
        if let oldLeading, let drawnX, let newLeading = sidePaneUI.leading?.constant, newLeading != oldLeading {
            let shifted = drawnX - newLeading
            sidePaneUI.slideDriver.shift(to: shifted)
            let paneRect = sidePaneScreenRect(
                CGRect(x: newLeading, y: 0, width: sidePaneUI.width?.constant ?? 0, height: view.bounds.height)
            )
            UIView.performWithoutAnimation {
                controller.view.bounds = CGRect(origin: .zero, size: paneRect.size)
                controller.view.center = CGPoint(x: paneRect.midX, y: paneRect.midY)
                controller.view.transform = shifted == 0
                    ? .identity
                    : CGAffineTransform(translationX: sidePaneDirection * shifted, y: 0)
                controller.view.layoutIfNeeded()
            }
        }
        let startLayout = duo.layout ?? DuoLayout(layoutInput())
        let toLane = startLayout.chromeLane
        sidePaneUI.slideLane = (
            from: fromLane,
            fromOffset: sidePaneUI.slideDriver.value,
            to: toLane,
            toOffset: target
        )
        sidePaneUI.slideStartLayout = (column: startLayout.sidePaneColumn, lane: toLane)
        // Core Animation carries the parts that are not the pane, the page edge or the bar (such
        // as the sidebar going to its rail). The lane constants are skipped above and the page
        // edge stays wide under the pane.
        Motion.animate(spring: spring, changes: { self.view.layoutIfNeeded() })
        #if DEBUG
        sidePaneUI.slideMeter?.cancel()
        sidePaneUI.slideMeter = SidePaneDividerMeter(view: view, name: "slide")
        sidePaneUI.slideStallFrames = 0
        sidePaneUI.slideMeterFrame = 0
        #endif
        // One clock for the pane, the page's edge and the bar, as the Messages surface does. It
        // starts at the first frame drawn, and a late frame moves it on by two frames at most
        // instead of catching up by the wall clock (the pane held at 946 then jumped to 836 on
        // the Duo's inner screen under load).
        sidePaneUI.slideDriver.animate(
            to: target, spring: spring, fromFirstFrame: true, in: view,
            onFrame: { [weak self] offset in self?.placeSidePaneSlide(controller, at: offset) },
            completion: done
        )
    }

    #if DEBUG
    /// `-PlainSidePane reader|find|history` (and `-PlainFind <text>` for Find), Debug builds: the
    /// pane open after launch's pages have loaded, for captures of states a test reaches by touch.
    /// `-PlainSidePaneWidth narrow|half|wide|full` opens it at that width (not saved).
    /// `-PlainSidePaneCloseAfter <seconds>` closes the pane after that delay (Debug, for frame
    /// strips of the close).
    public func debugSidePane(_ value: String?, find: String?) {
        guard let value, let section = SidePaneSection(rawValue: value) else { return }
        let arguments = ProcessInfo.processInfo.arguments
        let width = arguments.firstIndex(of: "-PlainSidePaneWidth").flatMap { index in
            arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            for _ in 0..<100 where self?.duo.layout?.sidePaneAvailable != true {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self else { return }
            if let width, let rest = SidePaneWidth(rawValue: width) { sidePaneUI.set(restWidth: rest, cause: .user) }
            openSidePane(section, cause: .user)
            if width == "full" {
                for _ in 0..<50 where !sidePaneDividerMayAct { try? await Task.sleep(for: .milliseconds(100)) }
                toggleSidePaneTakeOver(cause: .user)
            }
            if let find, section == .find {
                try? await Task.sleep(for: .seconds(0.6))
                sidePaneUI.controller?.debugFind(find)
            }
            if let walk = BrowserViewController.debugNumber("-PlainPaneWalk") {
                try? await Task.sleep(for: .seconds(walk))
                await sidePaneUI.controller?.debugWalkPicker()
            }
            if let closeAfter = BrowserViewController.debugNumber("-PlainSidePaneCloseAfter") {
                try? await Task.sleep(for: .seconds(closeAfter))
                _ = closeSidePane(animated: true, cause: .user)
            }
        }
    }
    #endif

    // MARK: Per window

    /// The pane's state comes back with the window (`SceneState`).
    func restoreSidePaneIfNeeded() {
        guard !sidePaneUI.didRestore, let scene = view.window?.windowScene else { return }
        sidePaneUI.didRestore = true
        guard let raw = SceneState.string(forKey: Self.sidePaneKey, in: scene.session) else { return }
        // "open|closed:<section>[:<width>[:full]]" (the width since the divider; an older value
        // has none and opens Narrow).
        let parts = raw.split(separator: ":").map(String.init)
        let section = parts.count > 1 ? SidePaneSection(rawValue: parts[1]) : nil
        let restWidth = parts.count > 2 ? SidePaneWidth(rawValue: parts[2]) : nil
        // A launch never opens Messages over the whole window by itself: where no pane can show
        // (a phone, the Duo closed), a pane left open on Messages comes back closed.
        let onMessages = (section ?? sidePaneUI.section) == .messages
        let opensMessagesOverWindow = onMessages && !DuoLayout(layoutInput()).sidePaneAvailable
        // Nor beside a link from outside that launched Plain (`PageAsk.linkFromOutside`): the
        // section and width stay, so Messages opens again where it was.
        let hidesForLink = onMessages && sidePaneUI.restoresMessagesClosed
        guard parts.first == "open", !opensMessagesOverWindow, !hidesForLink else {
            sidePaneUI.restore(section: section, restWidth: restWidth)
            // Kept closed, as the link's warm arrival would have left it: a later launch without
            // a link does not bring the chat back unasked.
            if hidesForLink { saveSidePaneState() }
            return
        }
        let takesOver = parts.count > 3 && parts[3] == "full"
        sidePaneUI.restore(requested: true, section: section, restWidth: restWidth, takesOver: takesOver)
        makeSidePaneIfNeeded().show(sidePaneUI.section)
    }

    /// The commands this launch opens, before the first layout: a page link from outside keeps a
    /// pane left on Messages closed (`restoreSidePaneIfNeeded`).
    public func launchWillOpen(_ commands: [PlainCommand]) {
        // Commands that arrive later in the launch (an intent from the inbox) add to it; the
        // state is read once, at the first layout.
        sidePaneUI.restoresMessagesClosed = sidePaneUI.restoresMessagesClosed || commands.contains { command in
            guard case .open(let url, _) = command, let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return false }
            // A Passport's or a comment's link opens Plain's own screens, not a page.
            return !PassportLink.isPassportLink(url) && SiteCommentLink.target(of: url) == nil
        }
    }

    func saveSidePaneState() {
        guard let scene = view.window?.windowScene else { return }
        // Messages over the whole window is not a pane to bring back: only the pane's own state
        // is kept (`restoreSidePaneIfNeeded`).
        let open = sidePaneUI.isRequested && !isMessagesSurfaceOpen
        var value = "\(open ? "open" : "closed"):\(sidePaneUI.section.rawValue):\(sidePaneUI.restWidth.rawValue)"
        if open, sidePaneUI.takesOver { value += ":full" }
        SceneState.set(value, forKey: Self.sidePaneKey, in: scene.session)
    }

    private static let sidePaneKey = "plain.sidePane"

    // MARK: The edge swipe

    /// The swipe in from the trailing edge may begin: the pane can show and is closed, nothing
    /// else holds the screen, and the page has nowhere forward to go: there the edge is WebKit's
    /// swipe forward, as in every browser (`FixedChoices.forwardSwipeBeforeSidePane`).
    var sidePaneSwipeMayBegin: Bool {
        duo.layout?.sidePaneAvailable == true && !sidePaneUI.isRequested && !isEditingAddress && !isShowingGallery
            && presentedViewController == nil && !sidePaneUI.isAnimating && !edgeSwipeGoesForward && !isMessagesSurfaceOpen
    }

    /// The pane's section has a screen to go back from (a conversation over Messages' list).
    var sidePaneCanGoBack: Bool {
        (sidePaneUI.controller?.messages)?.canGoBack == true && sidePaneUI.controller?.section == .messages
    }

    /// The trailing edge swipe is the page's swipe forward now: it has a page forward and shows it
    /// (not the reader over it).
    var edgeSwipeGoesForward: Bool {
        FixedChoices.forwardSwipeBeforeSidePane && currentTab?.canGoForward == true && !isShowingReader
    }

    /// The divider may take a drag, a tap or a key: the pane is open beside the page (or over it)
    /// with nothing over the screen and no fold or rotation running.
    var sidePaneDividerMayAct: Bool {
        sidePaneDividerMayActOnceSearchCloses && !isEditingAddress
    }

    /// As `sidePaneDividerMayAct`, the search sheet aside: a touch on the divider's handle under
    /// the sheet closes it and the divider takes the same touch, as a touch on the pane does.
    var sidePaneDividerMayActOnceSearchCloses: Bool {
        sidePaneUI.isRequested && duo.layout?.sidePaneDivider != nil && !isShowingGallery
            && presentedViewController == nil && !sidePaneUI.isAnimating && !duo.isResizing
    }

    /// The column the pane would take if it opened now.
    func sidePaneColumnIfOpened() -> CGRect? {
        guard duo.layout != nil else { return nil }
        return DuoLayout(layoutInput(sidePaneOpen: true)).sidePaneColumn
    }

    func sidePaneEdgePanChanged(_ pan: UIScreenEdgePanGestureRecognizer) {
        let travel = max(0, -sidePaneDirection * pan.translation(in: view).x)
        switch pan.state {
        case .began:
            if sidePaneUI.slideDriver.isRunning || sidePaneUI.slideLane != nil {
                sidePaneUI.slideDriver.stop()
                sidePaneUI.isAnimating = false
                clearSlideLane()
                sidePaneUI.heldPanesTrailing = nil
                #if DEBUG
                sidePaneUI.slideMeter?.cancel()
                sidePaneUI.slideMeter = nil
                #endif
                let priorCompletion = sidePaneUI.slideCompletion
                sidePaneUI.slideCompletion = nil
                priorCompletion?()
                if sidePaneUI.slideDeferredLayout {
                    updateDuoLayout()
                    UIView.performWithoutAnimation { view.layoutIfNeeded() }
                }
                if sidePaneUI.slideOwesPanesDidChange {
                    sidePaneUI.slideOwesPanesDidChange = false
                    session.pool.panesDidChange()
                }
            }
            sidePaneUI.divider?.cancel()
            sidePaneUI.set(takesOver: false, cause: .user)
            guard let column = sidePaneColumnIfOpened() else { return }
            let controller = makeSidePaneIfNeeded()
            controller.show(sidePaneUI.section)
            sidePaneUI.dragColumn = column
            if let layout = duo.layout { applySidePaneLayout(layout) }
            view.layoutIfNeeded()
            controller.view.transform = CGAffineTransform(translationX: sidePaneDirection * (sidePaneTravel(column) - travel), y: 0)
        case .changed:
            guard let column = sidePaneUI.dragColumn, let controller = sidePaneUI.controller else { return }
            // Past the column it moves at a quarter of the finger's speed.
            let reach = sidePaneTravel(column)
            let moved = travel <= reach ? travel : reach + (travel - reach) * CGFloat(FixedChoices.sidePaneOverdragFactor)
            controller.view.transform = CGAffineTransform(translationX: sidePaneDirection * (reach - moved), y: 0)
        case .ended, .cancelled, .failed:
            guard let column = sidePaneUI.dragColumn, let controller = sidePaneUI.controller else { return }
            let velocity = -sidePaneDirection * pan.velocity(in: view).x
            let flick = CGFloat(FixedChoices.sidePaneFlickVelocity)
            let opens = pan.state == .ended && velocity > -flick / 2
                && (travel > column.width * CGFloat(FixedChoices.sidePaneOpenFraction) || velocity > flick)
            if opens {
                let signposter = Signposts.signposter
                sidePaneUI.openInterval = signposter.beginInterval(
                    Signposts.sidePaneOpen, id: signposter.makeSignpostID(), "swipe \(self.sidePaneUI.section.rawValue)"
                )
                if isSplit, session.tabs.focusedPane != 0 { focusPane(0) }
                setSidePane(open: true, takesOver: false, flicked: velocity > flick, cause: .user)
            } else {
                sidePaneUI.isAnimating = true
                sidePaneUI.motionGeneration += 1
                let generation = sidePaneUI.motionGeneration
                let target = sidePaneTravel(column)
                let shown = sidePaneDirection * controller.view.transform.tx
                sidePaneUI.slideDriver.jump(to: shown)
                let finish = { [weak self] in
                    // The pane was opened while it slid back out: that open's end decides.
                    guard let self, generation == sidePaneUI.motionGeneration else { return }
                    finishEdgeSwipeSlideBack(controller)
                }
                if Motion.prefersCrossfade {
                    Motion.crossfade(view, changes: { [self] in
                        sidePaneUI.slideDriver.jump(to: target)
                        placeSidePaneSlide(controller, at: target)
                    }, completion: finish)
                } else {
                    sidePaneUI.slideDriver.animate(
                        to: target, spring: Motion.sidebarSettleSpring(flicked: false), fromFirstFrame: true,
                        in: view,
                        onFrame: { [weak self] offset in self?.placeSidePaneSlide(controller, at: offset) },
                        completion: finish
                    )
                }
            }
        default:
            break
        }
    }

    func finishEdgeSwipeSlideBack(_ controller: SidePaneController) {
        sidePaneUI.isAnimating = false
        sidePaneUI.dragColumn = nil
        // The swipe built the section to show it: it lets go of what it holds.
        controller.paneWillHide()
        sidePaneUI.slideDriver.jump(to: 0)
        controller.view.transform = .identity
        if let layout = duo.layout { applySidePaneLayout(layout) }
    }
}

#if DEBUG
extension BrowserViewController {
    /// `-PlainStallSlide <ms>`: Debug frame strips only; a stall in the middle of the slide shows
    /// it pausing and going on from where it was, never jumping.
    static let debugSlideStall: TimeInterval? = debugNumber("-PlainStallSlide").map { $0 / 1000 }
}
#endif

/// The side pane's gestures: the swipe in from the trailing edge opens it, a swipe toward the edge
/// on the pane closes it. The edge swipe takes the trailing edge only where the pane can open and
/// the page has nothing forward; with a page forward it never begins and WebKit's swipe forward
/// runs, as Back's edge does (the opener swipe takes over only without history).
final class SidePaneGestures: NSObject, UIGestureRecognizerDelegate {
    private weak var browser: BrowserViewController?

    init(browser: BrowserViewController) {
        self.browser = browser
    }

    @objc func edgePanned(_ pan: UIScreenEdgePanGestureRecognizer) {
        browser?.sidePaneEdgePanChanged(pan)
    }

    @objc func paneSwiped(_ swipe: UISwipeGestureRecognizer) {
        guard swipe.state == .ended else { return }
        browser?.closeSidePane(animated: true, flicked: true, cause: .user)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // The swipe toward the edge on the pane: not while the divider is moving it.
        // A conversation in the pane goes back to its list first, as the edge swipe in any stack:
        // only from the list does the swipe close the pane.
        if gestureRecognizer is UISwipeGestureRecognizer {
            return browser?.sidePaneUI.divider?.isActive != true && browser?.sidePaneCanGoBack != true
        }
        return browser?.sidePaneSwipeMayBegin ?? false
    }

    /// A touch on the divider's strip is the divider's, not the pane's swipe toward the edge. A
    /// touch on a list's row is the row's: its swipe toward the edge shows the row's leading
    /// actions (Messages' Pin and Read). It closed the whole pane instead (final batch,
    /// 2026-12-06, the Duo's inner screen).
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer is UISwipeGestureRecognizer, let browser, let divider = browser.sidePaneUI.divider else {
            return true
        }
        if Self.isOnListRow(touch.view) { return false }
        if let pane = browser.sidePaneUI.controller?.view, Self.listRow(at: touch.location(in: pane), in: pane) { return false }
        return !divider.strip.contains(touch.location(in: browser.view))
    }

    /// The view is in a list's row, whose swipes are its own.
    static func isOnListRow(_ view: UIView?) -> Bool {
        var view = view
        while let current = view {
            if current is UICollectionViewListCell || current is UITableViewCell { return true }
            view = current.superview
        }
        return false
    }

    /// A list's row is under `point` (in `view`'s coordinates), whatever view the touch landed
    /// on: a row whose actions were just put away sits under the list's own swipe views for a
    /// moment, and the capture's swipe one way, a tap, then the other way still closed the pane.
    static func listRow(at point: CGPoint, in view: UIView) -> Bool {
        for subview in view.subviews where !subview.isHidden && subview.alpha > 0.01 {
            let local = subview.convert(point, from: view)
            guard subview.bounds.contains(local) else { continue }
            if let list = subview as? UICollectionView, let indexPath = list.indexPathForItem(at: local),
               list.cellForItem(at: indexPath) is UICollectionViewListCell {
                return true
            }
            if let table = subview as? UITableView, table.indexPathForRow(at: local) != nil { return true }
            if listRow(at: local, in: subview) { return true }
        }
        return false
    }

    /// WebKit's own edge swipe (forward, from the right edge) waits for this one to fail.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        // The hidden sidebar's own edge swipe goes first (`SidebarEdgeSwipe`): never the reverse.
        guard let browser, let edge = other as? UIScreenEdgePanGestureRecognizer, edge !== gestureRecognizer,
              edge !== browser.tabsUI.sidebarSwipe.pan,
              edge.edges.contains(browser.sidePaneEdge), let view = edge.view else { return false }
        return view.isDescendant(of: browser.view)
    }
}
#endif
