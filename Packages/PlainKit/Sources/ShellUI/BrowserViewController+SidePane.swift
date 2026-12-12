#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import UIKit
import WebEngine

/// The side pane's state in one window: whether the user opened it, what it shows, its
/// constraints and the edge swipe. One stored property on `BrowserViewController`.
///
/// `isRequested` and `section` are the window's one answer to "what is open at the side", and
/// so to "is Messages open" (`BrowserViewController.isMessagesOpen`): the bar's Messages button,
/// the pane and Messages' full-screen surface are all drawn from them, and nothing else stores
/// it (docs/state-rules.md, principle 9; docs/decisions.md, "A control never stores the state it
/// shows"). They change only through `set(requested:section:)` (or its gated form
/// `set(requested:section:ifCurrent:door:)`), which bumps `intents` on every real change and
/// tells the window at once.
final class SidePaneUIState {
    var controller: SidePaneController?
    /// The user opened it (More, the edge swipe, History, Find on Page, the Messages button). It
    /// shows where the layout allows (`DuoLayout.sidePaneColumn`), and comes back there after a
    /// fold. On Messages, where the pane cannot show, Messages fills the window instead.
    private(set) var isRequested = false
    private(set) var section: SidePaneSection = .reader
    /// The window's monotonic side-pane intent gate, bumped inside `set(requested:section:)` on
    /// every real change of `isRequested` or `section`. Deferred work captures a ticket when it
    /// starts and changes the pane only through `set(requested:section:ifCurrent:door:)`, so a
    /// late completion never undoes a newer pane choice (its content still opens).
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

    /// The one way the state changes for user-input paths: both values at once, so nothing ever
    /// sees half a change (a pane asked for on Reader never passes through "open on Messages").
    /// Every real change bumps `intents`, invalidating tickets captured before it.
    func set(requested: Bool? = nil, section: SidePaneSection? = nil) {
        let requested = requested ?? isRequested
        let section = section ?? self.section
        guard requested != isRequested || section != self.section else { return }
        isRequested = requested
        self.section = section
        intents.request()
        onChange()
    }

    /// The gated form for deferred work: applies (and bumps `intents` on a real change) only if
    /// `ticket` is still current. Otherwise leaves the pane and `intents` unchanged, signposts
    /// the drop, and returns false.
    @discardableResult
    func set(requested: Bool? = nil, section: SidePaneSection? = nil, ifCurrent ticket: IntentGate.Ticket, door: StaticString) -> Bool {
        guard checkCurrent(ticket, door: door) else { return false }
        set(requested: requested, section: section)
        return true
    }

    /// The newest open or close of the pane: an older run's end does nothing (`setSidePane`).
    var motionGeneration = 0
    var leading: NSLayoutConstraint?
    var width: NSLayoutConstraint?
    /// The open and close spring is running: layout passes leave the pane's transform to it.
    var isAnimating = false
    /// The edge swipe that opens it, and the column it is dragging the pane into.
    let edgePan = UIScreenEdgePanGestureRecognizer()
    var dragColumn: CGRect?
    var gestures: SidePaneGestures?
    var openInterval: OSSignpostIntervalState?
    var closeInterval: OSSignpostIntervalState?
    /// The state was read from the scene once.
    var didRestore = false
    /// The width the divider rests at in this window, and whether the pane has the whole width.
    /// What the layout is decided from: a drag changes them when it commits
    /// (`SidePaneDividerController`), and they come back with the scene.
    var restWidth: SidePaneWidth = .narrow
    var takesOver = false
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
        pan.delegate = gestures
        pan.addTarget(gestures, action: #selector(SidePaneGestures.edgePanned(_:)))
        view.addGestureRecognizer(pan)
        // The reader check reports after a load: the pane's Reader may have an article now.
        session.reader.onAvailability = { [weak self] webView, _ in
            guard let self, let tab = currentTab, session.pool.webView(for: tab) === webView else { return }
            sidePanePageDidChange()
        }
    }

    /// Opens the pane on `section` (or what it showed last), animated.
    func openSidePane(_ section: SidePaneSection? = nil, focus: Bool = false) {
        applyOpenSidePane(section, focus: focus, gate: nil)
    }

    /// Gated form of `openSidePane` for deferred work: opens only while `ticket` is still current.
    @discardableResult
    func openSidePane(_ section: SidePaneSection? = nil, focus: Bool = false, ifCurrent ticket: IntentGate.Ticket, door: StaticString) -> Bool {
        applyOpenSidePane(section, focus: focus, gate: (ticket, door))
    }

    @discardableResult
    private func applyOpenSidePane(
        _ section: SidePaneSection?, focus: Bool, gate: (ticket: IntentGate.Ticket, door: StaticString)?
    ) -> Bool {
        if let gate, !sidePaneUI.checkCurrent(gate.ticket, door: gate.door) { return false }
        guard duo.layout?.sidePaneAvailable == true else {
            if gate == nil { Haptic.nothingThere.play() }
            return false
        }
        let controller = makeSidePaneIfNeeded()
        // A close by the divider still settling turns around where the pane is, on the divider's
        // own spring: the state says open, then the spring heads back to the rest.
        if !sidePaneUI.isRequested, let divider = sidePaneUI.divider, divider.isSettlingToClose {
            let section = section ?? sidePaneUI.section
            sidePaneUI.takesOver = false
            controller.show(section)
            if let gate {
                guard sidePaneUI.set(requested: true, section: section, ifCurrent: gate.ticket, door: gate.door) else { return false }
            } else {
                sidePaneUI.set(requested: true, section: section)
            }
            saveSidePaneState()
            divider.reopen()
            if isSplit, session.tabs.focusedPane != 0 { focusPane(0) }
            if focus { controller.focusSection() }
            return true
        }
        // Anything else the divider is doing (a finger on it) ends now, and the pane opens from there.
        sidePaneUI.divider?.cancel()
        if sidePaneUI.isRequested {
            let shown: Bool
            if let gate {
                shown = showSidePaneSection(section ?? sidePaneUI.section, ifCurrent: gate.ticket, door: gate.door)
            } else {
                showSidePaneSection(section ?? sidePaneUI.section)
                shown = true
            }
            if shown, focus { controller.focusSection() }
            return shown
        }
        let section = section ?? sidePaneUI.section
        // The pane opens beside the page at the window's width, never over it.
        sidePaneUI.takesOver = false
        let signposter = Signposts.signposter
        if let interval = sidePaneUI.openInterval { signposter.endInterval(Signposts.sidePaneOpen, interval) }
        sidePaneUI.openInterval = signposter.beginInterval(
            Signposts.sidePaneOpen, id: signposter.makeSignpostID(), "\(section.rawValue)"
        )
        controller.show(section)
        // In a split the pane takes the second pane's place: the first is the page it serves.
        if isSplit, session.tabs.focusedPane != 0 { focusPane(0) }
        let opened: Bool
        if let gate {
            opened = setSidePane(open: true, section: section, flicked: false, ifCurrent: gate.ticket, door: gate.door)
        } else {
            setSidePane(open: true, section: section, flicked: false)
            opened = true
        }
        if opened, focus { controller.focusSection() }
        return opened
    }

    /// Closes the pane; the page gets its width back inside the same spring.
    func closeSidePane(animated: Bool, flicked: Bool = false) {
        applyCloseSidePane(animated: animated, flicked: flicked, gate: nil)
    }

    /// Gated form of `closeSidePane` for deferred work: closes only while `ticket` is still current.
    @discardableResult
    func closeSidePane(animated: Bool, flicked: Bool = false, ifCurrent ticket: IntentGate.Ticket, door: StaticString) -> Bool {
        applyCloseSidePane(animated: animated, flicked: flicked, gate: (ticket, door))
    }

    @discardableResult
    private func applyCloseSidePane(
        animated: Bool, flicked: Bool, gate: (ticket: IntentGate.Ticket, door: StaticString)?
    ) -> Bool {
        if let gate, !sidePaneUI.checkCurrent(gate.ticket, door: gate.door) { return false }
        guard sidePaneUI.isRequested else { return true }
        // A width change by the divider still settling turns toward the edge where the pane is.
        if animated, let divider = sidePaneUI.divider, divider.closeWhileSettling() { return true }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.sidePaneClose, id: signposter.makeSignpostID())
        sidePaneUI.divider?.cancel()
        sidePaneUI.controller?.paneWillHide()
        // Closing gives the page back; the next open is beside it again.
        sidePaneUI.takesOver = false
        if let gate {
            return setSidePane(open: false, flicked: flicked, animated: animated, ifCurrent: gate.ticket, door: gate.door) {
                signposter.endInterval(Signposts.sidePaneClose, interval)
            }
        }
        setSidePane(open: false, flicked: flicked, animated: animated) {
            signposter.endInterval(Signposts.sidePaneClose, interval)
        }
        return true
    }

    func toggleSidePane() {
        sidePaneUI.isRequested ? closeSidePane(animated: true) : openSidePane()
    }

    /// The segmented control (or History, Find on Page) picked `section`.
    func showSidePaneSection(_ section: SidePaneSection) {
        applyShowSidePaneSection(section, gate: nil)
    }

    /// Gated form of `showSidePaneSection` for deferred work.
    @discardableResult
    func showSidePaneSection(_ section: SidePaneSection, ifCurrent ticket: IntentGate.Ticket, door: StaticString) -> Bool {
        applyShowSidePaneSection(section, gate: (ticket, door))
    }

    @discardableResult
    private func applyShowSidePaneSection(
        _ section: SidePaneSection, gate: (ticket: IntentGate.Ticket, door: StaticString)?
    ) -> Bool {
        if let gate, !sidePaneUI.checkCurrent(gate.ticket, door: gate.door) { return false }
        let changed = sidePaneUI.section != section
        if changed {
            Signposts.signposter.emitEvent(Signposts.sidePaneSection, "\(section.rawValue)")
            sidePaneUI.controller?.paneWillHide()
        }
        // Messages picked in the moment before its service exists: made now, as the pill's tap does.
        if section == .messages, messagesModel == nil { MessagesEntry.makeService?() }
        // The bar follows the state by itself (`sideRequestDidChange`).
        if let gate {
            guard sidePaneUI.set(section: section, ifCurrent: gate.ticket, door: gate.door) else { return false }
        } else {
            sidePaneUI.set(section: section)
        }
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
            let show = UIAction(title: "Show Side Pane", image: UIImage(systemName: "sidebar.trailing")) { [weak self] _ in
                self?.openSidePane()
            }
            show.accessibilityIdentifier = "menu.sidePane"
            return [show]
        case .hide:
            let hide = UIAction(title: "Hide Side Pane", image: UIImage(systemName: "sidebar.trailing")) { [weak self] _ in
                self?.closeSidePane(animated: true)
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
        if sidePaneUI.isRequested, controller.section != sidePaneUI.section,
           !(sidePaneUI.section == .messages && messagesSurfaceHoldsMessages) {
            controller.show(sidePaneUI.section)
        }
        controller.view.isHidden = false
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
        sidePaneUI.divider?.place(column: sidePaneUI.isRequested ? column : nil, layout: layout)
    }

    /// Where the pane's header sits (`SidePaneHeaderPlacement`): on the top bar's row beside it;
    /// under the row where the bar is over the column (the pane with the whole width, or dragged
    /// past the page's minimum); where the status items sit over the column (the Duo's clock and
    /// battery in the top-trailing corner), on their row too, ending before them, wherever the
    /// room beside them holds the whole header, else under them. `moving`: the divider is moving,
    /// and a header under the items stays there until the rest.
    func sidePaneHeaderPlacement(
        column: CGRect, layout: DuoLayout, pane: SidePaneController, moving: Bool = false
    ) -> SidePaneHeaderPlacement {
        let laneEnd = duo.laneLeading.constant + duo.laneWidth.constant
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
    private func sidePaneTravel(_ column: CGRect) -> CGFloat {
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
        view.insertSubview(controller.view, aboveSubview: pageAreaTopView)
        let leading = controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        let width = controller.view.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            leading, width,
            controller.view.topAnchor.constraint(equalTo: view.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        controller.didMove(toParent: self)
        controller.view.isHidden = true
        let swipe = UISwipeGestureRecognizer(target: sidePaneUI.gestures, action: #selector(SidePaneGestures.paneSwiped(_:)))
        swipe.direction = sidePaneDirection < 0 ? .left : .right
        swipe.delegate = sidePaneUI.gestures
        controller.view.addGestureRecognizer(swipe)
        sidePaneUI.controller = controller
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
    func setSidePane(open: Bool, section: SidePaneSection? = nil, flicked: Bool, animated: Bool = true, completion: (() -> Void)? = nil) {
        applySidePane(open: open, section: section, flicked: flicked, animated: animated, gate: nil, completion: completion)
    }

    /// Gated form of `setSidePane` for deferred work: applies only while `ticket` is still current.
    @discardableResult
    func setSidePane(
        open: Bool, section: SidePaneSection? = nil, flicked: Bool, animated: Bool = true,
        ifCurrent ticket: IntentGate.Ticket, door: StaticString, completion: (() -> Void)? = nil
    ) -> Bool {
        applySidePane(open: open, section: section, flicked: flicked, animated: animated, gate: (ticket, door), completion: completion)
    }

    @discardableResult
    private func applySidePane(
        open: Bool, section: SidePaneSection?, flicked: Bool, animated: Bool,
        gate: (ticket: IntentGate.Ticket, door: StaticString)?, completion: (() -> Void)?
    ) -> Bool {
        if let gate, !sidePaneUI.checkCurrent(gate.ticket, door: gate.door) {
            completion?()
            return false
        }
        guard let controller = sidePaneUI.controller else {
            // No pane was ever made here: only the state changes (never left open with nothing
            // to close).
            if !open {
                if let gate {
                    sidePaneUI.set(requested: false, ifCurrent: gate.ticket, door: gate.door)
                } else {
                    sidePaneUI.set(requested: false)
                }
                saveSidePaneState()
            }
            completion?()
            return true
        }
        // Still on its way out (or in) from an earlier call: it turns around from there.
        let inFlight = sidePaneUI.isAnimating && !controller.view.isHidden
        sidePaneUI.motionGeneration += 1
        let generation = sidePaneUI.motionGeneration
        sidePaneUI.isAnimating = true
        if let gate {
            sidePaneUI.set(requested: open, section: section, ifCurrent: gate.ticket, door: gate.door)
        } else {
            sidePaneUI.set(requested: open, section: section)
        }
        saveSidePaneState()
        // The column it opens into (the divider may have left the constraint at another width).
        let offset = (open ? sidePaneColumnIfOpened().map { sidePaneTravel($0) } : nil) ?? (sidePaneUI.width?.constant ?? 0) + Spacing.s
        if open {
            controller.view.isHidden = false
            if sidePaneUI.dragColumn == nil, !inFlight {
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
                        controller.view.layoutIfNeeded()
                    }
                }
            }
        }
        sidePaneUI.dragColumn = nil
        let changes = { [self] in
            updateDuoLayout()
            view.layoutIfNeeded()
            let width = sidePaneUI.width?.constant ?? offset
            controller.view.transform = open ? .identity : CGAffineTransform(translationX: sidePaneDirection * (width + Spacing.s), y: 0)
        }
        let done = { [weak self] in
            completion?()
            // A newer open or close took over: its own end does the rest.
            guard let self, generation == sidePaneUI.motionGeneration else { return }
            sidePaneUI.isAnimating = false
            let isOpen = sidePaneUI.isRequested
            if !isOpen {
                controller.view.isHidden = true
                controller.view.transform = .identity
            }
            updateDuoLayout()
            updatePageInsets()
            updateButtons()
            if isOpen { sidePaneUI.controller?.pageDidChange() }
            if let interval = sidePaneUI.openInterval {
                Signposts.signposter.endInterval(Signposts.sidePaneOpen, interval)
                sidePaneUI.openInterval = nil
            }
        }
        guard animated else {
            // An open or close still sliding stops where the state puts it, not after its own end.
            controller.view.layer.removeAllAnimations()
            changes()
            done()
            return true
        }
        // Reduce Motion: a 0.2 s crossfade of the window's content, as the side tabs do; the
        // pane never cuts in or out (docs/ui-motion.md, rule 5).
        Motion.animate(Motion.sidebarSettle(flicked: flicked), crossfading: view, changes: changes, completion: done)
        return true
    }

    #if DEBUG
    /// `-PlainSidePane reader|find|history` (and `-PlainFind <text>` for Find), Debug builds: the
    /// pane open after launch's pages have loaded, for captures of states a test reaches by touch.
    /// `-PlainSidePaneWidth narrow|half|wide|full` opens it at that width (not saved).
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
            if let width, let rest = SidePaneWidth(rawValue: width) { sidePaneUI.restWidth = rest }
            openSidePane(section)
            if width == "full" {
                for _ in 0..<50 where !sidePaneDividerMayAct { try? await Task.sleep(for: .milliseconds(100)) }
                toggleSidePaneTakeOver()
            }
            if let find, section == .find {
                try? await Task.sleep(for: .seconds(0.6))
                sidePaneUI.controller?.debugFind(find)
            }
            if let walk = BrowserViewController.debugNumber("-PlainPaneWalk") {
                try? await Task.sleep(for: .seconds(walk))
                await sidePaneUI.controller?.debugWalkPicker()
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
        if parts.count > 2, let width = SidePaneWidth(rawValue: parts[2]) { sidePaneUI.restWidth = width }
        // A launch never opens Messages over the whole window by itself: where no pane can show
        // (a phone, the Duo closed), a pane left open on Messages comes back closed.
        let opensMessagesOverWindow = (section ?? sidePaneUI.section) == .messages && !DuoLayout(layoutInput()).sidePaneAvailable
        guard parts.first == "open", !opensMessagesOverWindow else { return sidePaneUI.set(section: section) }
        sidePaneUI.takesOver = parts.count > 3 && parts[3] == "full"
        sidePaneUI.set(requested: true, section: section)
        makeSidePaneIfNeeded().show(sidePaneUI.section)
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
        sidePaneUI.isRequested && duo.layout?.sidePaneDivider != nil && !isEditingAddress && !isShowingGallery
            && presentedViewController == nil && !sidePaneUI.isAnimating && !duo.isResizing
    }

    /// The column the pane would take if it opened now.
    func sidePaneColumnIfOpened() -> CGRect? {
        guard duo.layout != nil else { return nil }
        var input = layoutInput()
        input.sidePaneOpen = true
        return DuoLayout(input).sidePaneColumn
    }

    func sidePaneEdgePanChanged(_ pan: UIScreenEdgePanGestureRecognizer) {
        let travel = max(0, -sidePaneDirection * pan.translation(in: view).x)
        switch pan.state {
        case .began:
            sidePaneUI.divider?.cancel()
            sidePaneUI.takesOver = false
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
                setSidePane(open: true, flicked: velocity > flick)
            } else {
                sidePaneUI.isAnimating = true
                sidePaneUI.motionGeneration += 1
                let generation = sidePaneUI.motionGeneration
                Motion.animate(Motion.sidebarSettle(flicked: false), crossfading: view, changes: {
                    controller.view.transform = CGAffineTransform(
                        translationX: self.sidePaneDirection * self.sidePaneTravel(column), y: 0
                    )
                }, completion: { [weak self] in
                    // The pane was opened while it slid back out: that open's end decides.
                    guard let self, generation == sidePaneUI.motionGeneration else { return }
                    sidePaneUI.isAnimating = false
                    sidePaneUI.dragColumn = nil
                    // The swipe built the section to show it: it lets go of what it holds.
                    controller.paneWillHide()
                    controller.view.transform = .identity
                    if let layout = duo.layout { applySidePaneLayout(layout) }
                })
            }
        default:
            break
        }
    }
}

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
        browser?.closeSidePane(animated: true, flicked: true)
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
