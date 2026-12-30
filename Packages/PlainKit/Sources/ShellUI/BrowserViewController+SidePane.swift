#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import os
import PerfSignposts
import PlainShared
import UIKit
import WebEngine

/// Every mutator of side-pane state requires a cause, with no default, so every caller chooses.
public enum PaneCause: Sendable {
    /// Immediate user input. Applies and bumps the side-pane intent gate.
    case user
    /// Work completing after a wait. Applies only if `ticket` is still current; otherwise signposts `door`.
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

/// The side pane's state in one window.
///
/// `isRequested` and `section` are the window's one answer to "is Messages open" (docs/decisions.md, "A control never
/// stores the state it shows"). They and the width choice change only through mutators taking `PaneCause`, which bump
/// `intents` on every real change and tell the window at once.
final class SidePaneUIState {
    struct WidthChoice: Equatable, Sendable {
        var restWidth: SidePaneWidth = .narrow
        var takesOver = false
    }

    var controller: SidePaneController?
    /// Holds everything the pane draws: the switcher puts the pane away by moving and hiding this alone
    /// (`+SidePaneAway`).
    var stage: SidePaneStage?
    /// The user opened it. It shows where the layout allows, and comes back there after a fold. On Messages, where the
    /// pane cannot show, Messages fills the window instead.
    private(set) var isRequested = false
    private(set) var section: SidePaneSection = .reader
    /// Deferred work captures a ticket when it starts and passes `.late(ticket, door:)`, so a late completion never undoes
    /// a newer pane choice (its content still opens).
    private(set) var intents = IntentGate()
    /// In the same turn as the change. Set by the window.
    var onChange: () -> Void = {}

    func ticket() -> IntentGate.Ticket {
        intents.ticket()
    }

    /// False when stale: signposts `door`, changes nothing.
    @discardableResult
    func checkCurrent(_ ticket: IntentGate.Ticket, door: StaticString) -> Bool {
        if intents.isCurrent(ticket) { return true }
        Signposts.signposter.emitEvent(Signposts.staleIntentDropped, "\(door, privacy: .public)")
        return false
    }

    /// For `.late`, checks the ticket and signposts a stale one.
    @discardableResult
    func allows(_ cause: PaneCause) -> Bool {
        switch cause {
        case .user: return true
        case .late(let ticket, let door): return checkCurrent(ticket, door: door)
        }
    }

    /// The one way these change together, so nothing ever sees half a change. False for a stale `.late`.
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

    /// Recorded when a settle begins, before the spring commits it, so late work answering mid-spring cannot undo the
    /// choice.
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

    /// Once on `.began`, never on `.changed`: late work answering mid-drag cannot alter the pane.
    @discardableResult
    func beginUserWidthDrag(cause: PaneCause) -> Bool {
        guard allows(cause) else { return false }
        intents.request()
        return true
    }

    /// The choice was already recorded through `chooseWidth` or `beginUserWidthDrag`.
    func commitSettledWidth(restWidth: SidePaneWidth? = nil, takesOver: Bool? = nil) {
        if let restWidth { self.restWidth = restWidth }
        if let takesOver { self.takesOver = takesOver }
        widthChoice = WidthChoice(restWidth: self.restWidth, takesOver: self.takesOver)
    }

    /// After a settle cancelled before committing, so the same choice made again does not look unchanged.
    func reconcileWidthChoice() {
        widthChoice = WidthChoice(restWidth: restWidth, takesOver: takesOver)
    }

    /// Once at launch. Does not bump `intents`, so a cold-launch link's ticket stays valid.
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

    /// Takes no `PaneCause`: never for deferred work.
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

    /// Always runs `content`; runs `pane` only if the ticket is still current.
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

    /// For stateful work, such as an arrival that may time out.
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

    /// An older run's end does nothing.
    var motionGeneration = 0
    var leading: NSLayoutConstraint?
    var width: NSLayoutConstraint?
    /// Layout passes leave the pane's transform to the running spring.
    var isAnimating = false
    /// The value is the pane's offset from its column toward the trailing edge, in points. It lands within half a point:
    /// the spring's sub-point tail would keep the slide running about 0.4 s after the eye sees it stop, and the bar takes
    /// only the starting control's taps until the slide ends.
    let slideDriver = SpringDriver(spring: Motion.sidebarSettleSpring(flicked: false), restDistance: 0.5)
    /// Ended early if the slide is turned around.
    var slideCompletion: (() -> Void)?
    /// Keeps the page wide under an opening pane until the rest.
    var heldPanesTrailing: CGFloat?
    /// The pool still owes a `panesDidChange()` once the page gets its rest frame.
    var slideOwesPanesDidChange = false
    /// The bar's lane as drawn at `fromOffset` and as laid out at `toOffset`, while a slide drives it per frame.
    var slideLane: (from: ClosedRange<CGFloat>, fromOffset: CGFloat, to: ClosedRange<CGFloat>, toOffset: CGFloat)?
    /// If either moves mid-slide without a bounds change, the slide settles first.
    var slideStartLayout: (column: CGRect?, lane: ClosedRange<CGFloat>)?
    /// A resize mid-slide settles first.
    var slideBoundsSize: CGSize = .zero
    /// The next `updateDuoLayout` after the slide applies the deferred lane and page edge even when
    /// `layout == previous`.
    var slideDeferredLayout = false
    #if DEBUG
    /// For `-PlainMeasureDivider`.
    var slideMeter: SidePaneDividerMeter?
    /// For `-PlainStallSlide`.
    var slideStallFrames = 0
    var slideMeterFrame = 0
    #endif
    let edgePan = UIScreenEdgePanGestureRecognizer()
    var dragColumn: CGRect?
    var gestures: SidePaneGestures?
    /// Watches touches on the side pane while the search sheet is open; owned by the pane's view.
    weak var touchWatcher: SidePaneTouchWatcher?
    var openInterval: OSSignpostIntervalState?
    var closeInterval: OSSignpostIntervalState?
    var didRestore = false
    /// This launch opens a page link from outside: a pane left on Messages comes back closed, so the chat never shows
    /// before the link's page.
    var restoresMessagesClosed = false
    private(set) var restWidth: SidePaneWidth = .narrow
    private(set) var takesOver = false
    /// Set before a spring commits `restWidth`/`takesOver`.
    private(set) var widthChoice = WidthChoice()
    /// The page shows although the layout has the pane take over: a drag or a settle is giving the width back.
    var revealsPage = false
    /// The pane lies over all the pages.
    var hidesPages = false
    /// The status items sit over the open pane: they take its paper's style.
    var holdsStatusItems = false
    var divider: SidePaneDividerController?
}

// MARK: - The side pane (Reader, Find, History next to the page)

/// In a split the side pane takes the second pane's place; partly folded the page and the pane take one side of the
/// fold each. Opening narrows the page once, inside the pane's spring.
extension BrowserViewController {
    var isSidePaneShown: Bool { sidePaneUI.isRequested && duo.layout?.sidePaneColumn != nil }

    /// 1, or -1 in a right-to-left layout. The side pane works in the layout's x, from the leading edge; what it sets by
    /// hand (transforms, frames, touches) goes through this and `sidePaneScreenRect(_:)`.
    var sidePaneDirection: CGFloat { view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1 }

    /// `rect` is in the layout's leading-based x.
    func sidePaneScreenRect(_ rect: CGRect) -> CGRect {
        guard sidePaneDirection < 0, !rect.isNull else { return rect }
        return CGRect(x: view.bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
    }

    var sidePaneEdge: UIRectEdge { sidePaneDirection < 0 ? .left : .right }

    func installSidePane() {
        let gestures = SidePaneGestures(browser: self)
        sidePaneUI.gestures = gestures
        let pan = sidePaneUI.edgePan
        pan.edges = sidePaneEdge
        registerForTraitChanges([UITraitLayoutDirection.self]) { (controller: BrowserViewController, _) in
            controller.sidePaneUI.edgePan.edges = controller.sidePaneEdge
        }
        pan.name = "side pane edge"
        pan.delegate = gestures
        pan.addTarget(gestures, action: #selector(SidePaneGestures.edgePanned(_:)))
        view.addGestureRecognizer(pan)
        session.reader.onAvailability = { [weak self] webView, _ in
            guard let self, let tab = currentTab, session.pool.webView(for: tab) === webView else { return }
            sidePanePageDidChange()
        }
    }

    /// Still unknown while the page loads: Reader stays offered.
    var sidePaneReaderUnusable: Bool {
        guard let tab = currentTab, tab.url != nil, let page = session.pool.webView(for: tab) else { return true }
        return session.reader.isAvailable(in: page) == false
    }

    /// Find on a page, else History.
    var sidePaneReaderStandIn: SidePaneSection {
        let hasPage = currentTab.map { $0.url != nil && session.pool.webView(for: $0) != nil } ?? false
        return hasPage ? .find : .history
    }

    /// On `section`, or what it showed last.
    @discardableResult
    func openSidePane(_ section: SidePaneSection? = nil, focus: Bool = false, cause: PaneCause) -> Bool {
        guard sidePaneUI.allows(cause) else { return false }
        guard duo.layout?.sidePaneAvailable == true else {
            if cause.isUser { Haptic.nothingThere.play() }
            return false
        }
        let controller = makeSidePaneIfNeeded()
        // The switcher leaves first, so the pane never opens out of sight or beside it.
        if isShowingGallery { dismissGalleryFading() }
        // A close by the divider still settling turns around where the pane is, on the divider's own spring.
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
        let opened = setSidePane(open: true, section: section, takesOver: false, flicked: false, cause: cause)
        if opened, focus { controller.focusSection() }
        return opened
    }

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
        return setSidePane(open: false, takesOver: false, flicked: flicked, animated: animated, cause: cause) {
            signposter.endInterval(Signposts.sidePaneClose, interval)
        }
    }

    @discardableResult
    func toggleSidePane(cause: PaneCause) -> Bool {
        sidePaneUI.isRequested ? closeSidePane(animated: true, cause: cause) : openSidePane(cause: cause)
    }

    @discardableResult
    func showSidePaneSection(_ section: SidePaneSection, cause: PaneCause) -> Bool {
        guard sidePaneUI.allows(cause) else { return false }
        let changed = sidePaneUI.section != section
        if changed {
            Signposts.signposter.emitEvent(Signposts.sidePaneSection, "\(section.rawValue)")
            sidePaneUI.controller?.paneWillHide()
        }
        // Messages picked in the moment before its service exists.
        if section == .messages, messagesModel == nil { MessagesEntry.makeService?() }
        guard sidePaneUI.set(section: section, cause: cause) else { return false }
        sidePaneUI.controller?.show(section)
        saveSidePaneState()
        return true
    }

    func sidePanePageDidChange() {
        guard isSidePaneShown else { return }
        sidePaneUI.controller?.pageDidChange()
    }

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
            hide.state = .on
            return [hide]
        }
    }

    // MARK: Layout

    /// Called on every Duo layout pass, before the guard that skips unchanged layouts: the row and the status corner move
    /// on their own.
    func applySidePaneLayout(_ layout: DuoLayout) {
        guard let controller = sidePaneUI.controller else { return }
        // The pages' span changed under a drag or settle, with no size transition: it stops at the window's width.
        if sidePaneUI.isRequested, let span = sidePaneUI.divider?.activeSpan, layout.sidePaneDivider?.span != span {
            sidePaneUI.divider?.cancel(relayout: false)
        }
        let column = sidePaneUI.dragColumn ?? (sidePaneUI.isRequested ? layout.sidePaneColumn : nil)
        guard let column else {
            setSidePaneHoldsStatusItems(false)
            if !sidePaneUI.isAnimating { controller.view.isHidden = true }
            panes.slots[1].view.isHidden = false
            sidePaneUI.hidesPages = false
            updatePagesAccessibility()
            sidePaneUI.divider?.place(column: nil, layout: layout)
            return
        }
        // A section asked for while the pane was out of sight is set before it shows. Not Messages while the surface
        // still holds it (an unfold): `messagesFollowLayout` lands the surface's chat in the pane first, so the pane's
        // older chat is never marked read.
        if sidePaneUI.isRequested, controller.asked != sidePaneUI.section || controller.section != sidePaneUI.section,
           !(sidePaneUI.section == .messages && messagesSurfaceHoldsMessages) {
            controller.show(sidePaneUI.section)
        }
        controller.view.isHidden = false
        updateSidePaneStatusGround()
        if let span = sidePaneUI.divider?.activeSpan, sidePaneUI.dragColumn != nil {
            // The divider is moving: the pane is a card as wide as the pages, slid by a transform.
            setConstant(sidePaneUI.leading, span.lowerBound)
            setConstant(sidePaneUI.width, span.upperBound - span.lowerBound)
            controller.view.transform = CGAffineTransform(translationX: sidePaneDirection * (column.minX - span.lowerBound), y: 0)
        } else {
            if !sidePaneUI.isAnimating, controller.view.transform != .identity, sidePaneUI.dragColumn == nil {
                controller.view.transform = .identity
            }
            // Partly folded, the pane's paper runs across the fold, or the gap reads as a blank column. Its content keeps
            // to the column.
            let acrossFold = foldBefore(column)
            setConstant(sidePaneUI.leading, column.minX - acrossFold)
            setConstant(sidePaneUI.width, column.width + acrossFold)
            controller.setLeadingInset(acrossFold)
            let placement = sidePaneHeaderPlacement(column: column, layout: layout, pane: controller)
            controller.setHeaderPlacement(placement)
            setSidePaneHoldsStatusItems(sidePaneUI.isRequested && sidePaneCoversStatusItems(column))
        }
        controller.setSeparatorHidden(false)
        if sidePaneUI.isRequested { controller.setTakeOver(available: layout.sidePaneDivider != nil, active: layout.sidePaneTakesOver) }
        // A covered page keeps its frame, out of sight.
        panes.slots[1].view.isHidden = sidePaneUI.isRequested && layout.sidePaneCoversSecondPane
        // The pages stay drawn under the opaque pane: a hidden web view stops painting and comes back blank for a
        // moment. Only VoiceOver leaves them.
        sidePaneUI.hidesPages = sidePaneUI.isRequested && layout.sidePaneTakesOver && !sidePaneUI.revealsPage
        updatePagesAccessibility()
        darkPagesFollowCover()
        sidePaneUI.divider?.place(column: sidePaneUI.isRequested ? column : nil, layout: layout)
    }

    /// The one place that hides the pages from VoiceOver: under a pane with the whole width, or behind the open search
    /// sheet. A post in the page's place follows them.
    func updatePagesAccessibility() {
        let hidden = sidePaneUI.hidesPages || isEditingAddress
        if panes.view.accessibilityElementsHidden != hidden { panes.view.accessibilityElementsHidden = hidden }
        updatePostViewerAccessibility()
    }

    /// On the top bar's row beside it, under it where the bar is over the column, or on the status items' row if the room
    /// beside them holds the whole header, else under them. `moving`: a header under the items stays there until the rest.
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

    func sidePaneCoversStatusItems(_ column: CGRect) -> Bool {
        guard let corner = makeTopGeometry(stripHeight: 0).corner else { return false }
        let shown = sidePaneScreenRect(column)
        return corner.maxX > shown.minX && corner.minX < shown.maxX
    }

    /// An iPad's status bar runs over the page's end and the pane's, in one color. In private Coal runs on across the
    /// pane's top: left to the system the clock often turns black on Coal.
    func updateSidePaneStatusGround() {
        guard let pane = sidePaneUI.controller else { return }
        let shows = pill.isPrivateTint && duo.topGeometry != nil && makeTopGeometry(stripHeight: 0).corner == nil
        pane.setStatusGround(height: view.safeAreaInsets.top, shown: shows)
    }

    /// Over the pane's paper the private start screen's light style would vanish.
    func setSidePaneHoldsStatusItems(_ holds: Bool) {
        guard sidePaneUI.holdsStatusItems != holds else { return }
        sidePaneUI.holdsStatusItems = holds
        setNeedsStatusBarAppearanceUpdate()
    }

    /// An active fold that ends where `column` starts, else 0.
    func foldBefore(_ column: CGRect) -> CGFloat {
        guard let division = view.reservedRegions(kind: .division, options: .includeInactive).first, division.isActive,
              let fold = DuoLayout.verticalFold(division.frame), abs(column.minX - fold.maxX) < 0.5 else { return 0 }
        return fold.width
    }

    /// The pane's width, the fold its paper crosses, and a little more for its shadowless edge.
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
        // Made while the switcher shows (an unfold): over it, and out of sight until it leaves.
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

    /// The state changes first (the bar draws itself from it in the same turn), then the layout is laid out once inside
    /// the spring; the page insets follow when the pane rests.
    ///
    /// A call while an earlier one still moves turns the pane around from where it is. Only the newest run's end does the
    /// rest work, reading the state as it is then.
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
            // No pane was ever made here: only the state changes.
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

    /// Without changing the state or `intents`: when a window resize moves Messages between surface and side pane, and when
    /// the scene enters the background.
    func reconcileSidePanePresentation(open: Bool, animated: Bool = false) {
        guard let controller = sidePaneUI.controller else { return }
        animateSidePanePresentation(controller: controller, open: open, flicked: false, animated: animated, completion: nil)
    }

    @objc func sidePaneSceneDidEnterBackground(_ notification: Notification) {
        guard let scene = view.window?.windowScene, (notification.object as? UIScene) === scene else { return }
        // A stuck gesture takes its cancelled path before the settles put everything at rest.
        dropStaleTouches()
        // The divider first: while it settles the pane's settle leaves the pane to it.
        sidePaneUI.divider?.settleNow()
        settleSidePane()
        settleMessagesSurface()
    }

    /// Puts a sliding pane where the state says.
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
            // An edge swipe sliding back out: its completion must do nothing.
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

    /// Every path that ends a slide calls it, or the bar stays dead.
    func clearSlideLane() {
        sidePaneUI.slideLane = nil
        sidePaneUI.slideStartLayout = nil
        barRow.slideStarter = nil
    }

    /// Allows a bounce past the end, never back past where the slide started.
    private static let slideLaneProgressBounds: ClosedRange<CGFloat> = 0...1.25

    /// `offset` points past its column toward the trailing edge; moves the chrome lane along on the same clock.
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
            // A bounce past the end keeps the bar joined to the pane. A turn-around that still carries the old speed
            // cannot push the bar past its first place.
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
                let end = CACurrentMediaTime() + stall
                while CACurrentMediaTime() < end {}
            }
        }
        #endif
    }

    private func animateSidePanePresentation(
        controller: SidePaneController, open: Bool, flicked: Bool, animated: Bool, completion: (() -> Void)?
    ) {
        let priorCompletion = sidePaneUI.slideCompletion
        sidePaneUI.slideCompletion = nil
        priorCompletion?()
        sidePaneUI.slideCompletion = completion
        // A slide started in the background would come back already over. Nor under the switcher, which has put the
        // pane away.
        let animated = animated && view.window?.windowScene?.activationState != .background
            && sidePaneUI.stage?.isHidden != true
        let inFlight = sidePaneUI.isAnimating && !controller.view.isHidden
        let wasDragging = sidePaneUI.dragColumn != nil
        sidePaneUI.motionGeneration += 1
        let generation = sidePaneUI.motionGeneration
        sidePaneUI.isAnimating = true
        // The divider may have left the constraint at another width.
        let offset = (open ? sidePaneColumnIfOpened().map { sidePaneTravel($0) } : nil)
            ?? (sidePaneUI.width?.constant ?? 0) + Spacing.s
        if open {
            controller.view.isHidden = false
            if !wasDragging, !inFlight {
                controller.view.transform = CGAffineTransform(translationX: sidePaneDirection * offset, y: 0)
                // Laid out at the open width before the spring: inside it, from the closed pane's zero width, the picker and
                // the rows fly in from the corner.
                if let column = sidePaneColumnIfOpened(), column.width > 0 {
                    UIView.performWithoutAnimation {
                        // Bounds and center, not frame: the slide's transform is already set.
                        controller.view.bounds = CGRect(x: 0, y: 0, width: column.width, height: view.bounds.height)
                        controller.view.center = CGPoint(x: column.midX, y: view.bounds.midY)
                        // In place from the first frame: in a pane that was never open they would come down during the slide.
                        updateSidePaneStatusGround()
                        let layout = DuoLayout(layoutInput())
                        controller.setHeaderPlacement(sidePaneHeaderPlacement(
                            column: column, layout: layout, pane: controller, laneEnd: layout.chromeLane.upperBound
                        ))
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
            // One re-wrap of the page, at the rest.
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
        if Motion.prefersCrossfade {
            Motion.crossfade(view, changes: snap, completion: done)
            return
        }
        let wasHeld = sidePaneUI.heldPanesTrailing != nil
        if open {
            if sidePaneUI.heldPanesTrailing == nil {
                sidePaneUI.heldPanesTrailing = duo.panesTrailing.constant
                session.pool.panesWillChange()
                // Pairs with `panesDidChange` at rest, snap or settle, so content-mode checks never stay paused.
                sidePaneUI.slideOwesPanesDidChange = true
            }
        } else {
            sidePaneUI.heldPanesTrailing = nil
        }
        let spring = Motion.sidebarSettleSpring(flicked: flicked)
        let fromLeading = duo.laneLeading.constant
        let fromLane = fromLeading...(fromLeading + max(0, duo.laneWidth.constant))
        let initialToLane = DuoLayout(layoutInput()).chromeLane
        // If a turn-around moves the column, the driver shifts so what is drawn stays put and keeps its speed.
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
        // Core Animation carries the parts that are not the pane, the page edge or the bar.
        Motion.animate(spring: spring, changes: { self.view.layoutIfNeeded() })
        #if DEBUG
        sidePaneUI.slideMeter?.cancel()
        sidePaneUI.slideMeter = SidePaneDividerMeter(view: view, name: "slide")
        sidePaneUI.slideStallFrames = 0
        sidePaneUI.slideMeterFrame = 0
        #endif
        // One clock for the pane, the page's edge and the bar. A late frame moves it on by two frames at most:
        // catching up by the wall clock makes the pane jump under load.
        sidePaneUI.slideDriver.animate(
            to: target, spring: spring, fromFirstFrame: true, in: view,
            onFrame: { [weak self] offset in self?.placeSidePaneSlide(controller, at: offset) },
            completion: done
        )
    }

    #if DEBUG
    /// `-PlainSidePane reader|find|history` (Debug builds), for captures, with `-PlainFind <text>`,
    /// `-PlainSidePaneWidth narrow|half|wide|full` (not saved) and `-PlainSidePaneCloseAfter <seconds>`.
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

    func restoreSidePaneIfNeeded() {
        guard !sidePaneUI.didRestore, let scene = view.window?.windowScene else { return }
        sidePaneUI.didRestore = true
        guard let raw = SceneState.string(forKey: Self.sidePaneKey, in: scene.session) else { return }
        // "open|closed:<section>[:<width>[:full]]"; without a width it opens Narrow.
        let parts = raw.split(separator: ":").map(String.init)
        let section = parts.count > 1 ? SidePaneSection(rawValue: parts[1]) : nil
        let restWidth = parts.count > 2 ? SidePaneWidth(rawValue: parts[2]) : nil
        // A launch never opens Messages over the whole window by itself.
        let onMessages = (section ?? sidePaneUI.section) == .messages
        let opensMessagesOverWindow = onMessages && !DuoLayout(layoutInput()).sidePaneAvailable
        // Nor beside a link from outside that launched Plain.
        let hidesForLink = onMessages && sidePaneUI.restoresMessagesClosed
        guard parts.first == "open", !opensMessagesOverWindow, !hidesForLink else {
            sidePaneUI.restore(section: section, restWidth: restWidth)
            // Kept closed: a later launch without a link does not bring the chat back unasked.
            if hidesForLink { saveSidePaneState() }
            return
        }
        let takesOver = parts.count > 3 && parts[3] == "full"
        sidePaneUI.restore(requested: true, section: section, restWidth: restWidth, takesOver: takesOver)
        makeSidePaneIfNeeded().show(sidePaneUI.section)
    }

    /// Call before the first layout.
    public func launchWillOpen(_ commands: [PlainCommand]) {
        // Commands that arrive later in the launch add to it; the state is read once, at the first layout.
        sidePaneUI.restoresMessagesClosed = sidePaneUI.restoresMessagesClosed || commands.contains { command in
            guard case .open(let url, _) = command, let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return false }
            return !PassportLink.isPassportLink(url) && SiteCommentLink.target(of: url) == nil
        }
    }

    func saveSidePaneState() {
        guard let scene = view.window?.windowScene else { return }
        // Messages over the whole window is not a pane to bring back.
        let open = sidePaneUI.isRequested && !isMessagesSurfaceOpen
        var value = "\(open ? "open" : "closed"):\(sidePaneUI.section.rawValue):\(sidePaneUI.restWidth.rawValue)"
        if open, sidePaneUI.takesOver { value += ":full" }
        SceneState.set(value, forKey: Self.sidePaneKey, in: scene.session)
    }

    private static let sidePaneKey = "plain.sidePane"

    // MARK: The edge swipe

    /// Not with a page forward: there the edge is WebKit's swipe forward (`FixedChoices.forwardSwipeBeforeSidePane`).
    var sidePaneSwipeMayBegin: Bool {
        duo.layout?.sidePaneAvailable == true && !sidePaneUI.isRequested && !isEditingAddress && !isShowingGallery
            && presentedViewController == nil && !sidePaneUI.isAnimating && !edgeSwipeGoesForward && !isMessagesSurfaceOpen
            && !framelessUI.ownsChrome
    }

    var sidePaneCanGoBack: Bool {
        (sidePaneUI.controller?.messages)?.canGoBack == true && sidePaneUI.controller?.section == .messages
    }

    /// The tab has a page forward and shows its page, not the reader over it.
    var edgeSwipeGoesForward: Bool {
        FixedChoices.forwardSwipeBeforeSidePane && currentTab?.canGoForward == true && !isShowingReader
    }

    var sidePaneDividerMayAct: Bool {
        sidePaneDividerMayActOnceSearchCloses && !isEditingAddress
    }

    /// As `sidePaneDividerMayAct`, the search sheet aside: a touch on the divider's handle closes the sheet and the
    /// divider takes the same touch.
    var sidePaneDividerMayActOnceSearchCloses: Bool {
        sidePaneUI.isRequested && duo.layout?.sidePaneDivider != nil && !isShowingGallery
            && presentedViewController == nil && !sidePaneUI.isAnimating && !duo.isResizing
    }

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
    /// `-PlainStallSlide <ms>` (Debug builds): stalls the slide in its middle.
    static let debugSlideStall: TimeInterval? = debugNumber("-PlainStallSlide").map { $0 / 1000 }
}
#endif

/// The swipe in from the trailing edge opens the pane, a swipe toward the edge on it closes it.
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
        // A conversation in the pane goes back to its list first: only from the list does the swipe close the pane.
        if gestureRecognizer is UISwipeGestureRecognizer {
            return browser?.sidePaneUI.divider?.isActive != true && browser?.sidePaneCanGoBack != true
        }
        return browser?.sidePaneSwipeMayBegin ?? false
    }

    /// A touch on the divider's strip is the divider's. A touch on a list's row is the row's: its swipe shows the row's
    /// leading actions, and would otherwise close the whole pane.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer is UISwipeGestureRecognizer, let browser, let divider = browser.sidePaneUI.divider else {
            return true
        }
        if Self.isOnListRow(touch.view) { return false }
        if let pane = browser.sidePaneUI.controller?.view, Self.listRow(at: touch.location(in: pane), in: pane) { return false }
        return !divider.strip.contains(touch.location(in: browser.view))
    }

    static func isOnListRow(_ view: UIView?) -> Bool {
        var view = view
        while let current = view {
            if current is UICollectionViewListCell || current is UITableViewCell { return true }
            view = current.superview
        }
        return false
    }

    /// Whatever view the touch landed on: a row whose actions were just put away sits under the list's own swipe views for
    /// a moment.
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

    /// WebKit's own edge swipe waits for this one to fail.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        // The hidden sidebar's own edge swipe goes first: never the reverse.
        guard let browser, let edge = other as? UIScreenEdgePanGestureRecognizer, edge !== gestureRecognizer,
              edge !== browser.tabsUI.sidebarSwipe.pan,
              edge.edges.contains(browser.sidePaneEdge), let view = edge.view else { return false }
        return view.isDescendant(of: browser.view)
    }
}
#endif
