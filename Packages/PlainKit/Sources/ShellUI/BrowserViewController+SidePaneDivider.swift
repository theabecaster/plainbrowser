#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import SwiftUI
import UIKit

// MARK: - The divider between the page and the side pane

/// The seam between the page and the side pane, made to be moved (docs/research/resizable-pane.md,
/// docs/decisions.md "The side pane's divider"): drag it and it rests at Narrow, Half or Two Thirds
/// (the ones that fit), drag the pane thin and it closes, drag the page thin and the pane takes the
/// whole width. A flick carries on to the next rest. It ticks at each rest it passes and gives the
/// threshold where closing or taking over arms; a tick when that disarms.
///
/// Performance: the page's web views and the pane's sections never lay out while the divider
/// moves. The pane's column moves (its header follows, its content keeps its width, clipped or
/// with paper beside it), the page keeps its frame under the pane or shows its own background
/// past its edge, and each side gets its new frame once per settle: the side that grows when the
/// settle starts (its new part is under the other side), the side that shrinks when it ends.
@MainActor
final class SidePaneDividerController: NSObject, UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate,
    UIPointerInteractionDelegate {
    private weak var browser: BrowserViewController?
    private weak var pane: SidePaneController?
    /// The strip the divider takes touches and the pointer in, and the handle on the seam.
    private let stripView = SidePaneDividerStrip()
    private let handle = SidePaneDividerHandle()
    /// The page's own background past its frame while the page grows under the finger.
    private let fill = UIView()
    /// Dims the page while a drag would hand the pane the whole width.
    private let veil = UIView()
    private let pan = UIPanGestureRecognizer()
    private let driver = SpringDriver(spring: Motion.sidePaneSettle(flicked: false), restDistance: 0.5)
    private var drag: SidePaneDividerDrag?
    /// The geometry the drag or settle runs on (the layout's when it began).
    private var geometry: SidePaneDividerGeometry?
    /// The column's top and height while it moves.
    private var columnBand: (minY: CGFloat, height: CGFloat) = (0, 0)
    /// What the settle running now still commits when it ends.
    private var pending: Pending?
    /// Whether the bar spans the pane now (the take-over line armed, or the pane has the width).
    private var dragInterval: OSSignpostIntervalState?
    private var settleInterval: OSSignpostIntervalState?
    #if DEBUG
    private var meter: SidePaneDividerMeter?
    #endif

    /// A settle is on its way to the whole width (Full Width, a fling) and has not ended yet.
    var isSettlingToTakeOver: Bool { driver.isRunning && pending?.outcome == .takeOver }

    /// A close is settling (a fling, a release past the close line) and has not ended yet.
    var isSettlingToClose: Bool { driver.isRunning && pending?.outcome == .close }

    private struct Pending {
        var outcome: SidePaneDividerOutcome
        var commitsPage: Bool
        var commitsPane: Bool
    }

    /// The finger's last travel and when it last moved, for a release after a pause.
    private var lastTravel: CGFloat = 0
    private var lastMoveTime: CFTimeInterval = 0

    /// The touches and the pointer the divider takes, in the root view.
    private(set) var strip: CGRect = .null

    /// A finger has the divider, or it is settling.
    var isActive: Bool { drag != nil || driver.isRunning }

    /// The pane has been laid out as the card the move slides (once per move).
    private var isLaidOutAsCard = false
    /// Clips the sliding card to the pages' span.
    private let cardMask: CALayer = {
        let layer = CALayer()
        layer.backgroundColor = UIColor.black.cgColor
        return layer
    }()

    init(browser: BrowserViewController, pane: SidePaneController) {
        self.browser = browser
        self.pane = pane
        super.init()
        let root = browser.view!
        fill.isUserInteractionEnabled = false
        fill.isHidden = true
        veil.isUserInteractionEnabled = false
        veil.backgroundColor = Palette.galleryDim
        veil.alpha = 0
        // On the pane's stage, as big as the root view and at its place: what the switcher puts
        // away goes together.
        let stage = pane.view.superview ?? root
        stage.insertSubview(fill, belowSubview: pane.view)
        stage.insertSubview(veil, belowSubview: pane.view)
        stage.insertSubview(stripView, aboveSubview: pane.view)
        stripView.handle = handle
        stripView.addSubview(handle)
        stripView.isHidden = true
        stripView.addInteraction(UIPointerInteraction(delegate: self))

        pan.addTarget(self, action: #selector(panned(_:)))
        pan.name = "side pane divider"
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        root.addGestureRecognizer(pan)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        handle.addGestureRecognizer(doubleTap)
        handle.addInteraction(UIContextMenuInteraction(delegate: self))
        handle.onAdjust = { [weak self] wider in self?.step(wider: wider, cause: .user) ?? false }
        handle.onHide = { [weak self] in self?.browser?.closeSidePane(animated: true, cause: .user) }
        handle.onToggleFullWidth = { [weak self] in self?.browser?.toggleSidePaneTakeOver(cause: .user) }
    }

    // MARK: Placement (every layout pass)

    /// Puts the strip and the handle on the pane's leading edge, or hides them where the divider
    /// can't move (the pane closed, partly folded, while it opens or closes).
    func place(column: CGRect?, layout: DuoLayout) {
        guard let browser, let column, let divider = layout.sidePaneDivider ?? geometry,
              !browser.sidePaneUI.isAnimating else {
            stripView.isHidden = true
            strip = .null
            return
        }
        let target = CGFloat(FixedChoices.sidePaneDividerTarget)
        // With the whole width the seam is at the pages' leading edge: the strip stays on the pane,
        // off a rail beside it (whose own drag resizes the sidebar), and the grip sits inside it.
        let minX = max(divider.span.lowerBound, column.minX - target / 2)
        let leadingStrip = CGRect(
            x: minX, y: column.minY, width: max(column.minX, minX + target / 2) + target / 2 - minX, height: column.height
        )
        // On the screen: mirrored in a right-to-left layout, as the pane is (`sidePaneScreenRect`).
        strip = browser.sidePaneScreenRect(leadingStrip)
        stripView.frame = strip
        let handleHeight = target * 2
        let grip = max(column.minX, leadingStrip.minX + target / 2)
        let handleX = grip - leadingStrip.minX - target / 2
        handle.frame = CGRect(
            x: browser.sidePaneDirection < 0 ? leadingStrip.width - handleX - target : handleX,
            y: (column.height - handleHeight) / 2, width: target, height: handleHeight
        )
        if !isActive { handle.update(value: valueText(layout: layout), takesOver: layout.sidePaneTakesOver) }
        stripView.isHidden = false
    }

    private func valueText(layout: DuoLayout) -> String {
        guard let browser, let divider = layout.sidePaneDivider else { return "" }
        if layout.sidePaneTakesOver { return String(localized: "Full Width") }
        let rest = divider.rests.count == 1 ? divider.rests[0] : divider.rest(for: browser.sidePaneUI.restWidth)
        let share = Int((rest.paneWidth / max(divider.width, 1) * 100).rounded())
        return divider.rests.count == 1 ? String(localized: "Beside the page, \(share) percent")
            : String(localized: "\(rest.width.title), \(share) percent")
    }

    // MARK: Drag

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard let browser else { return }
        switch pan.state {
        case .began:
            guard begin(cause: .user) else { return }
            lastTravel = travel(pan)
            lastMoveTime = CACurrentMediaTime()
            dragInterval = Signposts.signposter.beginInterval(Signposts.sidePaneDrag, id: Signposts.signposter.makeSignpostID())
            Haptic.selection.prepare(in: browser.view)
            Haptic.threshold.prepare(in: browser.view)
            handle.state = .dragging
            #if DEBUG
            meter = SidePaneDividerMeter(view: browser.view)
            #endif
            move(travel: travel(pan))
        case .changed:
            let travel = self.travel(pan)
            if travel != lastTravel {
                lastTravel = travel
                lastMoveTime = CACurrentMediaTime()
            }
            move(travel: travel)
        case .ended, .cancelled, .failed:
            guard self.drag != nil else { return }
            move(travel: travel(pan))
            guard let drag else { return }
            // A finger that held still before lifting threw nothing: UIKit reports the last move's
            // speed, so a pause would read as a flick (`FixedChoices.sidePaneReleaseStillness`).
            let still = CACurrentMediaTime() - lastMoveTime > FixedChoices.sidePaneReleaseStillness
            let velocityX = pan.state == .ended && !still ? browser.sidePaneDirection * pan.velocity(in: browser.view).x : 0
            let outcome = pan.state == .ended ? drag.outcome(velocity: -velocityX) : restingOutcome()
            if pan.state == .ended, let haptic = drag.releaseHaptic(for: outcome) { haptic.play(in: browser.view) }
            if let dragInterval {
                Signposts.signposter.endInterval(Signposts.sidePaneDrag, dragInterval, "\(Self.name(outcome))")
                self.dragInterval = nil
            }
            self.drag = nil
            let flicked = abs(velocityX) >= CGFloat(FixedChoices.sidePaneDividerFlick)
            settle(to: outcome, velocity: velocityX, flicked: flicked, cause: .user)
        default:
            break
        }
    }

    /// How far the finger moved the divider, toward the pane's trailing edge (the layout's x).
    private func travel(_ pan: UIPanGestureRecognizer) -> CGFloat {
        guard let browser else { return 0 }
        return browser.sidePaneDirection * pan.translation(in: browser.view).x
    }

    /// Takes the divider from where it is (at rest, or mid-settle: the spring stops under the
    /// finger) and readies the sides to move without laying out. Bumps the side-pane intent gate
    /// once when the drag begins (never on live drag frames; F6).
    private func begin(cause: PaneCause) -> Bool {
        guard let browser, let layout = browser.duo.layout else { return false }
        guard browser.sidePaneUI.beginUserWidthDrag(cause: cause) else { return false }
        let x: CGFloat
        if driver.isRunning {
            x = driver.stop()
            if let settleInterval { Signposts.signposter.endInterval(Signposts.sidePaneSettle, settleInterval, "caught") }
            settleInterval = nil
            pending = nil
            browser.sidePaneUI.reconcileWidthChoice()
        } else {
            guard let column = layout.sidePaneColumn, let divider = layout.sidePaneDivider else { return false }
            geometry = divider
            x = column.minX
            columnBand = (column.minY, column.height)
        }
        guard let geometry else { return false }
        prepareMove(layout: layout)
        drag = SidePaneDividerDrag(geometry: geometry, startWidth: geometry.paneWidth(dividerX: x))
        // Desktop or mobile waits for the rest: a page never reloads under a finger still moving.
        browser.session.pool.panesWillChange()
        return true
    }

    /// The sides about to move: the pane's content keeps its width, a page out of sight comes
    /// back under the pane, and the page's background is ready for past its edge.
    private func prepareMove(layout: DuoLayout) {
        guard let browser, let pane else { return }
        if geometry == nil {
            geometry = layout.sidePaneDivider
            if let column = layout.sidePaneColumn { columnBand = (column.minY, column.height) }
        }
        pane.freezeContent()
        if browser.sidePaneUI.takesOver { browser.sidePaneUI.revealsPage = true }
        fill.backgroundColor = browser.sidePanePageBackground
    }

    private func move(travel: CGFloat) {
        guard var drag, let browser else { return }
        let haptic = drag.move(travel: travel)
        self.drag = drag
        if let haptic { haptic.play(in: browser.view) }
        apply(x: drag.geometry.dividerX(paneWidth: drag.paneWidth), closeArmed: drag.isCloseArmed,
              takeOverArmed: drag.isTakeOverArmed)
    }

    /// Puts the divider at `x` this frame: the pane's column, the page's background past its edge,
    /// the bar's lane and the dims. Constants and frames only: the page and the pane's content keep
    /// their frames.
    private func apply(x proposed: CGFloat, closeArmed: Bool = false, takeOverArmed: Bool = false) {
        guard let browser, let geometry else { return }
        #if DEBUG
        let started = CACurrentMediaTime()
        #endif
        let span = geometry.span
        let x = min(span.upperBound, max(span.lowerBound, proposed))
        browser.sidePaneUI.dragColumn = CGRect(x: x, y: columnBand.minY, width: span.upperBound - x, height: columnBand.height)
        // The page's background beyond the frame it keeps, while it grows.
        // In a split the page the pane serves is the first pane; the second is out of sight.
        let covers = browser.duo.layout?.sidePaneCoversSecondPane == true
        let pageEnd = covers ? (browser.duo.layout?.paneFrames.first?.maxX ?? span.lowerBound)
            : browser.sidePaneScreenRect(browser.panes.view.frame).maxX
        if x > pageEnd + 0.5 {
            fill.frame = browser.sidePaneScreenRect(CGRect(x: pageEnd, y: 0, width: x - pageEnd, height: browser.view.bounds.height))
            fill.isHidden = false
        } else if !fill.isHidden {
            fill.isHidden = true
        }
        veil.frame = browser.sidePaneScreenRect(
            CGRect(x: span.lowerBound, y: 0, width: max(0, x - span.lowerBound), height: browser.view.bounds.height)
        )
        #if DEBUG
        if SidePaneDividerMeter.resizesLive, browser.duo.layout?.sidePaneCoversSecondPane == false {
            // The naive way, for the measurement only: the page's web view follows every frame.
            browser.duo.panesTrailing.constant = -(span.upperBound - x)
        }
        #endif
        // Only what moves: the pane's two constants (one incremental solve; its header lays out,
        // its content is frozen), the strip and the handle. The bar, the header's top and the
        // page stay as they are until the divider rests, so the root's own pass does nothing else.
        // The pane: a card as wide as the pages, laid out once when the move began, slid by a
        // transform. No constraint, no layout pass: only the transform and a few frames change.
        if !isLaidOutAsCard {
            isLaidOutAsCard = true
            browser.view.setNeedsLayout()
            browser.view.layoutIfNeeded()
        }
        pane?.view.transform = CGAffineTransform(translationX: browser.sidePaneDirection * (x - span.lowerBound), y: 0)
        // The header keeps to what is in view: expand and close at the trailing edge, the picker
        // as wide as the column allows. Three small controls lay out; nothing else in the pane.
        pane?.setVisibleWidthWhileMoving(span.upperBound - x)
        // The card ends at the pages' span (a Right sidebar lies past it): a mask, no layout.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The part in view is the card's leading part: its left, or its right in right-to-left.
        let shown = max(0, span.upperBound - x)
        let maskX = browser.sidePaneDirection < 0 ? (span.upperBound - span.lowerBound) - shown : 0
        cardMask.frame = CGRect(x: maskX, y: -1000, width: shown, height: 100_000)
        CATransaction.commit()
        if pane?.view.layer.mask !== cardMask { pane?.view.layer.mask = cardMask }
        if let column = browser.sidePaneUI.dragColumn, let layout = browser.duo.layout {
            place(column: column, layout: layout)
            // The bar keeps its lane until the rest: once the column passes the lane's end the
            // header steps under the bar's row, as it rests there, instead of sliding under its
            // buttons; beside the status items it leaves their row as soon as it no longer fits
            // there and comes up to it only at the rest (the content holds its top, so only the
            // header moves; a no-op otherwise).
            if let pane {
                pane.setHeaderPlacement(browser.sidePaneHeaderPlacement(column: column, layout: layout, pane: pane, moving: true), animated: true)
            }
            browser.setSidePaneHoldsStatusItems(browser.sidePaneCoversStatusItems(column))
        }
        setArmed(close: closeArmed, takeOver: takeOverArmed)
        #if DEBUG
        meter?.record(work: CACurrentMediaTime() - started)
        #endif
    }

    private func setLane(_ lane: ClosedRange<CGFloat>) {
        guard let browser else { return }
        let width = lane.upperBound - lane.lowerBound
        if browser.duo.laneLeading.constant != lane.lowerBound { browser.duo.laneLeading.constant = lane.lowerBound }
        if browser.duo.laneWidth.constant != width { browser.duo.laneWidth.constant = width }
    }

    private var armedClose = false
    private var armedTakeOver = false

    /// The side that would go answers: the pane turns see-through, or the page dims, and the
    /// handle takes the accent.
    private func setArmed(close: Bool, takeOver: Bool) {
        guard close != armedClose || takeOver != armedTakeOver, let pane else { return }
        armedClose = close
        armedTakeOver = takeOver
        handle.isArmed = close || takeOver
        Motion.animate(Motion.sidePaneArm, changes: { [veil] in
            pane.view.alpha = close ? 0.55 : 1
            // A light ink veil: the page stays readable as context while the grip carries the state.
            veil.alpha = takeOver ? 0.45 : 0
        })
    }

    /// Where a cancelled drag goes: back to the rest it left.
    private func restingOutcome() -> SidePaneDividerOutcome {
        guard let browser else { return .rest(.narrow) }
        return browser.sidePaneUI.takesOver ? .takeOver : .rest(browser.sidePaneUI.restWidth)
    }

    // MARK: Settle

    /// Moves the divider to `outcome` (a release, a double tap, the menu, a key, VoiceOver, the
    /// expand button): one spring from where it is, with `velocity` (pt/s along x). The growing
    /// side gets its new frame as it starts, the shrinking side as it ends.
    /// `contentFirst`: the pane's content takes its width at the start even when the pane narrows
    /// (a move no finger holds); a drag's release keeps it frozen until the rest.
    @discardableResult
    func settle(
        to outcome: SidePaneDividerOutcome, velocity: CGFloat = 0, flicked: Bool = false, spring chosen: Spring? = nil,
        contentFirst: Bool = false, cause: PaneCause
    ) -> Bool {
        guard let browser, geometry != nil, pane != nil else { return false }
        switch outcome {
        case .close:
            // Closing is one motion: the page takes its width under the leaving pane at once.
            guard browser.sidePaneWillCloseFromDivider(cause: cause) else { return false }
        case .rest(let width):
            let rest: SidePaneWidth? = browser.duo.layout?.sidePaneCoversSecondPane == true ? nil : width
            guard browser.sidePaneUI.chooseWidth(restWidth: rest, takesOver: false, cause: cause) else { return false }
        case .takeOver:
            guard browser.sidePaneUI.chooseWidth(takesOver: true, cause: cause) else { return false }
        }
        runSettle(to: outcome, velocity: velocity, flicked: flicked, spring: chosen, contentFirst: contentFirst)
        return true
    }

    private func runSettle(
        to outcome: SidePaneDividerOutcome, velocity: CGFloat = 0, flicked: Bool = false, spring chosen: Spring? = nil,
        contentFirst: Bool = false
    ) {
        guard let browser, let geometry, let pane else { return }
        // A settle from the menu, a double tap or a key moves the panes too: the desktop or mobile
        // check waits for its rest (`endMove`), as a drag's does.
        browser.session.pool.panesWillChange()
        let signposter = Signposts.signposter
        if let settleInterval { signposter.endInterval(Signposts.sidePaneSettle, settleInterval, "replaced") }
        settleInterval = signposter.beginInterval(Signposts.sidePaneSettle, id: signposter.makeSignpostID(), "\(Self.name(outcome))")
        let span = geometry.span
        let restWidth: CGFloat? = switch outcome {
        case .rest(let width): geometry.rests.count == 1 ? geometry.rests[0].paneWidth : geometry.rest(for: width).paneWidth
        case .close: 0
        case .takeOver: nil
        }
        let targetX = restWidth.map { geometry.dividerX(paneWidth: $0) } ?? span.lowerBound
        let currentX = browser.sidePaneUI.dragColumn?.minX ?? browser.duo.layout?.sidePaneColumn?.minX ?? targetX
        // The page's width after: the span less the pane (a split keeps its panes; with the whole
        // width the page keeps its frame out of sight).
        let pageFrame = browser.panes.view.frame
        let pageAfter: CGFloat? = switch outcome {
        case .close: span.upperBound - span.lowerBound
        case .takeOver: nil
        case .rest: browser.duo.layout?.sidePaneCoversSecondPane == true ? nil : targetX - span.lowerBound
        }
        let pageGrows = pageAfter.map { $0 > pageFrame.width + 0.5 } ?? false
        let paneGrows = span.upperBound - targetX > pane.contentWidthNow + 0.5
        pending = Pending(outcome: outcome, commitsPage: true, commitsPane: true)
        if outcome == .close || pageGrows {
            commitPage(outcome)
        }
        if paneGrows || contentFirst, outcome != .close { commitPane(width: span.upperBound - targetX - pixelInset) }
        handle.state = .resting
        setArmed(close: false, takeOver: outcome == .takeOver && armedTakeOver)
        let spring = chosen ?? Motion.sidePaneSettle(flicked: flicked)
        let finish: () -> Void = { [weak self] in self?.finish() }
        let frame = { [weak self] (x: CGFloat) in
            guard let self else { return }
            apply(x: x, takeOverArmed: outcome == .takeOver)
        }
        if Motion.prefersCrossfade {
            Motion.crossfade(browser.view) { [weak self] in
                self?.driver.jump(to: targetX)
                frame(targetX)
                finish()
            }
            return
        }
        driver.jump(to: currentX)
        driver.animate(to: targetX, velocity: velocity, spring: spring, in: browser.view, onFrame: frame, completion: finish)
    }

    /// The settle reached its rest: what it still owes is committed and the moving parts go.
    private func finish() {
        guard let browser, let pending else { return }
        // What is still owed goes into the one layout of the rest (`endMove`): the window's width
        // for the page, the column for the pane, together, so nothing lays out twice.
        let owesPage = self.pending?.commitsPage == true
        if owesPage { applyToWindow(pending.outcome) }
        if pending.outcome == .close { browser.sidePaneDidCloseFromDivider() }
        self.pending = nil
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(
            Signposts.sidePaneCommit, id: signposter.makeSignpostID(), "\(owesPage ? "page+pane" : "pane")"
        )
        endMove()
        signposter.endInterval(Signposts.sidePaneCommit, interval)
        if let settleInterval {
            Signposts.signposter.endInterval(Signposts.sidePaneSettle, settleInterval)
            self.settleInterval = nil
        }
        if pending.outcome != .close {
            Signposts.signposter.emitEvent(Signposts.sidePaneWidth, "\(Self.name(pending.outcome))")
            UIAccessibility.post(notification: .layoutChanged, argument: nil)
        }
        #if DEBUG
        meter?.report()
        meter = nil
        #endif
    }

    /// The page's frames and the layout take `outcome` (one layout pass for the page's web views).
    private func commitPage(_ outcome: SidePaneDividerOutcome) {
        guard let browser, pending?.commitsPage == true else { return }
        pending?.commitsPage = false
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.sidePaneCommit, id: signposter.makeSignpostID(), "page")
        applyToWindow(outcome)
        browser.updateDuoLayout()
        // One real layout: the bar takes its new lane (gliding), the page its new frame.
        browser.view.setNeedsLayout()
        Motion.animate(Motion.sidePaneArm, changes: { browser.view.layoutIfNeeded() })
        signposter.endInterval(Signposts.sidePaneCommit, interval)
    }

    /// The window's state takes `outcome` (no layout): its width, or the pane over the whole width.
    /// `settle(to:cause:)` has already authorized and recorded the choice on `SidePaneUIState`.
    private func applyToWindow(_ outcome: SidePaneDividerOutcome) {
        guard let browser else { return }
        switch outcome {
        case .rest(let width):
            // A split's one rest is the split line: the window's own width stays as it was.
            let rest: SidePaneWidth? = browser.duo.layout?.sidePaneCoversSecondPane == true ? nil : width
            browser.sidePaneUI.commitSettledWidth(restWidth: rest, takesOver: false)
        case .takeOver:
            browser.sidePaneUI.commitSettledWidth(takesOver: true)
            browser.expandChrome(animated: true)
        case .close:
            break
        }
    }

    /// The pane's content takes the column's width (one layout pass for the section).
    /// `width` given: the content takes its width after the settle now and stays frozen at it
    /// while the column grows (one layout pass at the start); none: it rejoins the column at rest.
    private func commitPane(width: CGFloat? = nil) {
        guard let pane, pending?.commitsPane == true else { return }
        pending?.commitsPane = false
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.sidePaneCommit, id: signposter.makeSignpostID(), "pane")
        if let width { pane.setFrozenContentWidth(width) } else { pane.unfreezeContent() }
        browser?.view.layoutIfNeeded()
        signposter.endInterval(Signposts.sidePaneCommit, interval)
    }

    /// The content sits a hairline in from the column's leading edge (`SidePaneController`).
    private var pixelInset: CGFloat { 1 / max(browser?.traitCollection.displayScale ?? 2, 1) }

    /// The span the running drag or settle works in, nil at rest.
    var activeSpan: ClosedRange<CGFloat>? { isActive || pending != nil ? geometry?.span : nil }

    /// Back to rest: the layout places everything again.
    private func endMove(relayout: Bool = true) {
        guard let browser else { return }
        browser.sidePaneUI.dragColumn = nil
        isLaidOutAsCard = false
        pane?.view.layer.mask = nil
        browser.sidePaneUI.revealsPage = false
        pane?.unfreezeContent()
        pane?.view.alpha = 1
        fill.isHidden = true
        veil.alpha = 0
        armedClose = false
        armedTakeOver = false
        handle.isArmed = false
        handle.state = .resting
        geometry = nil
        if let layout = browser.duo.layout {
            setLane(layout.chromeLane)
            #if DEBUG
            if SidePaneDividerMeter.resizesLive {
                browser.duo.panesTrailing.constant = (layout.sidebarOnRight ? -layout.sidebarDockWidth : 0) - layout.sidePaneDockWidth
            }
            #endif
        }
        browser.view.setNeedsLayout()
        browser.saveSidePaneState()
        // At rest: the page follows its pane's new width once it settles (desktop or mobile). It
        // only schedules, so it is safe inside a layout pass; a fold says so again at its end.
        browser.session.pool.panesDidChange()
        // From inside a layout pass (a fold's regions changed) the pass in progress places it.
        guard relayout else { return }
        // The one real layout of the rest: the bar's lane and the header's place glide to it.
        Motion.animate(Motion.sidePaneArm, changes: { browser.view.layoutIfNeeded() })
        browser.updatePageInsets()
        browser.updateButtons()
    }

    /// The pane was asked for again while its close settles (the window's state says open again,
    /// `BrowserViewController.openSidePane`, which has already authorized `cause` and updated
    /// `SidePaneUIState`): the same spring turns around from where the pane is, at the speed it
    /// has, to the width it rests at, and the page narrows once inside it, as in any opening.
    /// (Codex review, 2026-12-10: cancelling the close first hid the pane, and the open slid it in
    /// again from the edge.)
    func reopen() {
        guard isSettlingToClose, let browser else { return }
        let velocity = driver.velocity
        if let interval = browser.sidePaneUI.closeInterval {
            Signposts.signposter.endInterval(Signposts.sidePaneClose, interval, "reversed")
            browser.sidePaneUI.closeInterval = nil
        }
        let outcome = restingOutcome()
        runSettle(to: outcome, velocity: velocity)
        commitPage(outcome)
    }

    /// The window's scene left the screen with a settle under way (no finger on the divider):
    /// it ends where it was going at once, so nothing is left half way or lands in one frame on
    /// return, as the pane's own slide does (`settleSidePane`).
    func settleNow() {
        guard drag == nil, driver.isRunning else { return }
        driver.complete()
    }

    #if DEBUG
    var isSettlingForTest: Bool { drag == nil && driver.isRunning }
    #endif

    /// The pane is closed while a settle to a width runs (a double tap, a key, the menu): the
    /// same spring turns toward the edge from where the pane is, at the speed it has, instead of
    /// jumping to the width first. false when no such settle runs or `cause` is stale.
    func closeWhileSettling(cause: PaneCause) -> Bool {
        guard driver.isRunning, drag == nil, let outcome = pending?.outcome, outcome != .close else { return false }
        return settle(to: .close, velocity: driver.velocity, cause: cause)
    }

    /// Stops a drag or settle where it is and puts everything at the window's state at once: the
    /// pane closing, a fold or a rotation.
    func cancel(relayout: Bool = true) {
        guard isActive || pending != nil else { return }
        // A close still under way finishes its bookkeeping (the pane hides, its signpost ends).
        let closing = pending?.outcome == .close
        if drag != nil {
            drag = nil
            pan.isEnabled = false
            pan.isEnabled = true
            if let dragInterval { Signposts.signposter.endInterval(Signposts.sidePaneDrag, dragInterval, "cancelled") }
            dragInterval = nil
        }
        driver.stop()
        if let settleInterval { Signposts.signposter.endInterval(Signposts.sidePaneSettle, settleInterval, "cancelled") }
        settleInterval = nil
        pending = nil
        browser?.sidePaneUI.reconcileWidthChoice()
        #if DEBUG
        meter = nil
        #endif
        if closing { browser?.sidePaneDidCloseFromDivider() }
        endMove(relayout: relayout)
    }

    // MARK: Taps, menu, keys, VoiceOver

    /// Double tap on the handle: back to the opening width (AppKit's double click on a split's
    /// divider restores the ideal width). Already there, nothing to do.
    @objc private func doubleTapped() {
        guard let browser, browser.sidePaneDividerMayAct, let layout = browser.duo.layout,
              let divider = layout.sidePaneDivider else { return }
        let atDefault = !layout.sidePaneTakesOver && (divider.rests.count == 1 || browser.sidePaneUI.restWidth == .narrow)
        if atDefault {
            Haptic.nothingThere.play(in: handle)
            handle.bump()
            return
        }
        move(to: .rest(divider.rests.count == 1 ? divider.rests[0].width : .narrow), cause: .user)
    }

    /// Moves to `outcome` from rest, without a finger (the menu, a key, VoiceOver, the button).
    /// `spring`: the settle's spring when the move is part of another (a link from a thread makes
    /// way for its page on `Motion.surfaceArriveSpring`); the divider's own otherwise.
    @discardableResult
    func move(to outcome: SidePaneDividerOutcome, spring: Spring? = nil, cause: PaneCause) -> Bool {
        guard let browser, let layout = browser.duo.layout, layout.sidePaneDivider != nil else { return false }
        // Authorize `cause` BEFORE stopping any running spring (a stale `.late` call must never
        // interrupt a user's running Full Width spring; F6).
        guard browser.sidePaneUI.allows(cause) else { return false }
        if driver.isRunning {
            driver.stop()
            pending = nil
            browser.sidePaneUI.reconcileWidthChoice()
        } else {
            geometry = nil
        }
        prepareMove(layout: layout)
        if outcome == .takeOver { setArmed(close: false, takeOver: true) }
        // Not a finger: the content takes its new width at the start and rides the move, so
        // nothing lays out again once it rests (design review, 2026-12-07: a link from a thread
        // narrowed the pane, then the conversation snapped to Narrow ~0.5 s after it).
        return settle(to: outcome, spring: spring, contentFirst: true, cause: cause)
    }

    /// One step wider or narrower (VoiceOver's adjust, the keyboard). false at the end or if stale.
    @discardableResult
    func step(wider: Bool, cause: PaneCause) -> Bool {
        guard let browser, browser.sidePaneDividerMayAct, let divider = browser.duo.layout?.sidePaneDivider,
              let next = SidePaneDividerStep.step(
                  from: browser.sidePaneUI.restWidth, takesOver: browser.sidePaneUI.takesOver, wider: wider, geometry: divider
              ) else { return false }
        return Haptic.withoutFeedback { move(to: next.takesOver ? .takeOver : .rest(next.width), cause: cause) }
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let browser, browser.sidePaneDividerMayAct, let layout = browser.duo.layout,
              let divider = layout.sidePaneDivider else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self, weak browser] _ in
            guard let browser else { return nil }
            var items: [UIMenuElement] = []
            let takesOver = layout.sidePaneTakesOver
            if divider.rests.count > 1 {
                let shown = divider.rest(for: browser.sidePaneUI.restWidth).width
                for rest in divider.rests {
                    let item = UIAction(title: rest.width.title) { [weak self] _ in
                        self?.move(to: .rest(rest.width), cause: .user)
                    }
                    item.state = !takesOver && rest.width == shown ? .on : .off
                    item.accessibilityIdentifier = "menu.sidePaneWidth.\(rest.width.rawValue)"
                    items.append(item)
                }
            } else {
                let beside = UIAction(title: String(localized: "Beside the Page")) { [weak self] _ in
                    self?.move(to: .rest(divider.rests[0].width), cause: .user)
                }
                beside.state = takesOver ? .off : .on
                beside.accessibilityIdentifier = "menu.sidePaneWidth.beside"
                items.append(beside)
            }
            let full = UIAction(title: String(localized: "Full Width")) { [weak self] _ in
                self?.move(to: .takeOver, cause: .user)
            }
            full.state = takesOver ? .on : .off
            full.accessibilityIdentifier = "menu.sidePaneWidth.full"
            items.append(full)
            let hide = UIAction(title: String(localized: "Hide Side Pane"), image: UIImage(systemName: "sidebar.trailing")) {
                [weak browser] _ in browser?.closeSidePane(animated: true, cause: .user)
            }
            hide.accessibilityIdentifier = "menu.sidePaneWidth.hide"
            return UIMenu(children: [UIMenu(options: .displayInline, children: items), hide])
        }
    }

    // MARK: Pointer (iPad, a trackpad or mouse)

    func pointerInteraction(
        _ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest, defaultRegion: UIPointerRegion
    ) -> UIPointerRegion? {
        guard browser?.sidePaneDividerMayAct == true || isActive else { return nil }
        return UIPointerRegion(rect: stripView.bounds, identifier: "sidePane.divider")
    }

    /// A short vertical beam held to the seam: the pointer reads as the divider's grip.
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        UIPointerStyle(shape: .verticalBeam(length: 32), constrainedAxes: .horizontal)
    }

    func pointerInteraction(
        _ interaction: UIPointerInteraction, willEnter region: UIPointerRegion, animator: any UIPointerInteractionAnimating
    ) {
        animator.addAnimations { [handle] in handle.isHovered = true }
    }

    func pointerInteraction(
        _ interaction: UIPointerInteraction, willExit region: UIPointerRegion, animator: any UIPointerInteractionAnimating
    ) {
        animator.addAnimations { [handle] in handle.isHovered = false }
    }

    // MARK: Gesture rules

    /// Only touches that start on the strip, while the divider may move (or is settling).
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let browser, !strip.isNull, strip.contains(touch.location(in: browser.view)) else { return false }
        // Under the search sheet (it lets this touch through): the sheet closes as the touch
        // starts, and the divider takes it, as the pane's own controls do (`SidePaneTouchWatcher`).
        if browser.isEditingAddress, browser.sidePaneDividerMayActOnceSearchCloses {
            browser.dismissSearchSheet(.messages)
        }
        return browser.sidePaneDividerMayAct || driver.isRunning
    }

    /// Sideways only: a page or list scrolled up or down near the seam still scrolls.
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let browser else { return false }
        let velocity = pan.velocity(in: browser.view)
        return abs(velocity.x) > abs(velocity.y)
    }

    /// The page's and the pane's own pans that start on the strip wait for the divider to decide:
    /// in the pane that includes its stack's edge swipe back, whose edge is the strip (Messages'
    /// conversation goes back from anywhere else in the pane, by its full-width swipe).
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        guard let browser, other !== pan, other is UIPanGestureRecognizer,
              let view = other.view, view.isDescendant(of: browser.view) else { return false }
        let inPane = browser.sidePaneUI.controller.map { view.isDescendant(of: $0.view) } ?? false
        guard inPane || !(other is UIScreenEdgePanGestureRecognizer) else { return false }
        return strip.contains(other.location(in: browser.view))
    }

    private static func name(_ outcome: SidePaneDividerOutcome) -> String {
        switch outcome {
        case .rest(let width): width.rawValue
        case .takeOver: "full"
        case .close: "close"
        }
    }
}

/// Who asked for the page that is about to show (`BrowserViewController.givePageItsRoom`).
enum PageAsk: Equatable {
    /// From outside the page on screen: another app, a widget, Shortcuts, Spotlight, Handoff, a
    /// notification, New Tab or a search from outside, a new window's page, a link's menu, a
    /// toast's Show, a comment's link.
    case outside
    /// A page link that brought Plain forward from outside the app: another app's link (Plain
    /// the default browser), a universal link, the share extension's Open in Plain, a widget's
    /// or Shortcuts' page. As `.outside`, and Messages in every form goes: a side pane on Messages
    /// closes too, so no message shows over or beside the link's page (owner, 2026-12-18: "when I
    /// click a link my messages aren't exposed").
    case linkFromOutside
    /// An ordinary link tapped in Messages, once its tab opens: as `.linkFromOutside` (owner,
    /// 2026-12-26: "should open a new tab with that link and dismiss messages").
    case chat
    /// A place on the page that a Plain Team card shows: the chat stays beside it.
    case place
    /// A post's viewer takes the page area beside the chat, or becomes a tab: the viewer is the
    /// page, and stays.
    case post
    /// Something in the side pane itself: a Find match, a link in its Reader, a History row.
    case pane
    /// A page in a split's other pane.
    case otherPane
    /// One of this window's tabs another window asked to show (Switch to Window), already in its
    /// pane: as `.outside`, and a split's covered half closes the side pane. (Other doors make
    /// room before their tab has a pane, so they cannot tell.)
    case requestedTab
}

// MARK: - The browser's side

extension BrowserViewController {
    /// The expand button (and the handle's VoiceOver action): the pane takes the whole width, or
    /// gives the page back beside it at the window's width.
    @discardableResult
    func toggleSidePaneTakeOver(cause: PaneCause) -> Bool {
        // Full Width tapped under the search (its button acts before the search closes,
        // `SidePaneTouchWatcher.onControlLift`): the search ends first, as the tap asks.
        if cause.isUser, isEditingAddress { dismissSearchSheet(.messages) }
        guard sidePaneDividerMayAct, let divider = sidePaneUI.divider else { return false }
        return divider.move(to: sidePaneUI.takesOver ? .rest(sidePaneUI.restWidth) : .takeOver, cause: cause)
    }

    /// A page someone asked for is about to show: the one way any of them gets its room
    /// (`PageAsk` says who asked). Whatever covers the page gives way, decided here from the
    /// state, whatever is moving at the time:
    /// - a post's viewer (over Messages or in the page area) closes, except for `.post`, where
    ///   the viewer is the page;
    /// - Messages over the page (its full-screen surface) closes: the state says so, the button
    ///   with it, and the surface goes down as the page comes in, one move;
    /// - beside the page, a pane with the whole width (or settling to it) gives the page back:
    ///   the divider springs it there when it can move, else the state ends Full Width now and
    ///   the layout draws it (mid-resize the resize's own layout, no spring of its own);
    /// - a post from a chat (or a Plain Team place) also steps the pane down to Narrow, and the
    ///   page comes out from under it (owner, 2026-12-07);
    /// - a page asked for in a split's other pane closes the side pane, which covers it;
    /// - a link from outside Plain (`.linkFromOutside`) or from a chat (`.chat`) closes a side pane
    ///   on Messages too.
    ///
    /// Inside the window, Messages' own coverings need no other door: the surface covers every
    /// control that could ask and owns the keys (`allowsShortcut`; one that asks for a page comes
    /// here), as does the window's undo when it brings a page (`browserUndoDidAct`: a shake, the
    /// Edit menu), and the post viewer goes with any other tab (`show`) or address (`load`).
    /// The newest intent owns the screen: a page asked for before Messages opened that ends after
    /// it (a slow load, Reader still reading, a popup's Open, a post's link waiting on iOS) comes
    /// in under Messages, as any load does; opening Messages was the later ask.
    /// A tab the user picks or an address typed comes into view too (owner, 2026-12-10, "Show the
    /// page"): `showPicked` and the address field's submit call this with `.requestedTab`.
    ///
    /// Owner, 2026-12-09: "it stays on the Messages sheet; it should dismiss then and just show
    /// me the link I clicked in a tab." Not for a page that stays inside Messages (the post viewer
    /// opening over a chat), a tab opened behind the one on screen, or a tab that changes under
    /// Messages by itself (one closed): those never call this. Messages keeps its place: opened
    /// again, it is on the same chat, where it was. (Each way in once made room its own way, and
    /// each in-between state was found one entry at a time: rounds SR4 to SR7.)
    @discardableResult
    func givePageItsRoom(for ask: PageAsk, animated: Bool = true, cause: PaneCause) -> Bool {
        guard sidePaneUI.allows(cause) else { return false }
        // Back's zoom into a chat's card is the other way: it puts Messages on screen, so the
        // page asked for meanwhile gets its room when that zoom lands (`messagesBackEnded`).
        // (The post viewer's own zoom does not hold it: the viewer goes, below.)
        if ask != .post, messagesUI.isZoomingBack, !isShowingPostViewer {
            messagesUI.pageAskedDuringBack = (ask, animated, cause.ticket ?? sidePaneUI.ticket())
            return true
        }
        if ask != .post {
            dismissPostViewer()
            if isMessagesSurfaceOpen {
                hideMessagesSurface(animated: animated, cause: cause)
            }
        }
        guard sidePaneUI.isRequested else { return true }
        // A link from outside or from a chat never opens beside the chat: the pane on Messages closes with the
        // page's arrival, and keeps its place (which chat, its scroll, the draft) for next time.
        if ask == .linkFromOutside || ask == .chat, sidePaneUI.section == .messages {
            return closeSidePane(animated: animated, cause: cause)
        }
        if ask == .otherPane {
            // In a split the pane covers the second page (`DuoLayout.sidePaneCoversSecondPane`),
            // and with the whole width both: the page would open out of sight (second round 7).
            return closeSidePane(animated: animated, cause: cause)
        }
        // A page that lands in a split's second pane, which the pane covers there (Switch to
        // Window to that half): the pane closes for it, as for `.otherPane` (second round 11).
        if ask == .requestedTab, session.tabs.shownSplit != nil, session.tabs.focusedPane == 1,
           duo.layout?.sidePaneCoversSecondPane == true {
            return closeSidePane(animated: animated, cause: cause)
        }
        let fromChat = (ask == .place || ask == .post) && isMessagesInPane
        let narrowed = sidePaneGivesPageItsWidth(narrowing: fromChat && FixedChoices.messagesLinkNarrowsPane, cause: cause)
        guard fromChat else { return true }
        if narrowed {
            Signposts.signposter.emitEvent(Signposts.messagesLinkBeside, "narrowed")
        } else {
            Signposts.signposter.emitEvent(Signposts.messagesLinkBeside, "arrival")
        }
        pageArrivesFromPane()
        return true
    }

    /// Full Width (or the step to Narrow for a chat's post) ends: see `givePageItsRoom`. True
    /// when the pane steps down to Narrow for it.
    @discardableResult
    private func sidePaneGivesPageItsWidth(narrowing: Bool, cause: PaneCause) -> Bool {
        guard sidePaneUI.allows(cause) else { return false }
        // Full Width still on its way counts: the page asked for now must not end covered.
        let toWhole = sidePaneUI.takesOver || sidePaneUI.widthChoice.takesOver || sidePaneUI.divider?.isSettlingToTakeOver == true
        let geometry = duo.layout?.sidePaneDivider
        // A sheet, the switcher or the address field the page replaces may still be leaving:
        // they do not hold the pane. Its own open or close and a resize do.
        let mayMove = geometry != nil && sidePaneUI.divider != nil && !sidePaneUI.isAnimating && !duo.isResizing
        var target: SidePaneDividerOutcome?
        var narrowed = false
        if toWhole { target = .rest(sidePaneUI.restWidth) }
        if narrowing, let geometry, geometry.rests.count > 1 || toWhole {
            let narrowest = geometry.rests.count > 1 ? SidePaneWidth.narrow : geometry.rests[0].width
            if toWhole || geometry.rest(for: sidePaneUI.restWidth).width > .narrow {
                target = .rest(narrowest)
                narrowed = true
            }
        }
        guard let target else { return false }
        if mayMove {
            guard sidePaneUI.divider?.move(to: target, spring: narrowing ? Motion.surfaceArriveSpring : nil, cause: cause) == true else {
                return false
            }
            return narrowed
        }
        // The divider cannot move now: the state gives the page its room, and the layout draws
        // it (mid-resize, the resize's own layout; during the pane's own open, one glide).
        let rest: SidePaneWidth? = if case .rest(let width) = target, duo.layout?.sidePaneCoversSecondPane != true { width } else { nil }
        guard sidePaneUI.set(restWidth: rest, takesOver: false, cause: cause) else { return false }
        saveSidePaneState()
        guard !duo.isResizing else { return narrowed }
        updateDuoLayout()
        view.setNeedsLayout()
        Motion.animate(Motion.sidePaneArm, changes: { self.view.layoutIfNeeded() })
        return narrowed
    }

    /// The page comes out from under the pane and up from a dim, on `Motion.surfaceArrive`.
    private func pageArrivesFromPane() {
        let page = webContainer
        guard page.window != nil, !isShowingGallery else { return }
        // Toward the pane: the page comes out from under it.
        let fromPane = (view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1) * CGFloat(FixedChoices.messagesPageArrivalTravel)
        page.alpha = CGFloat(FixedChoices.messagesPageArrivalDim)
        if !Motion.prefersCrossfade { page.transform = CGAffineTransform(translationX: fromPane, y: 0) }
        let arrive = {
            page.alpha = 1
            page.transform = .identity
        }
        // Reduce Motion: only the dim lifts.
        guard !Motion.prefersCrossfade else {
            return UIView.animate(
                withDuration: Motion.crossfadeDuration, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: arrive
            )
        }
        Motion.animate(Motion.even(Motion.surfaceArriveSpring), changes: arrive)
    }

    /// A link in the pane's Reader or a History row: it opens in the page, which comes back
    /// beside the pane if the pane had the whole width.
    func openFromSidePane(_ url: URL, cause: PaneCause) {
        givePageItsRoom(for: .pane, cause: cause)
        load(url)
    }

    /// What shows past the page's edge while it grows under the divider: its own background (what
    /// WebKit shows past the page's end), else paper.
    var sidePanePageBackground: UIColor {
        guard let tab = currentTab, let webView = session.pool.webView(for: tab) else { return Palette.background }
        return webView.underPageBackgroundColor ?? webView.backgroundColor ?? Palette.background
    }

    /// The divider closes the pane: the window's state says closed, Find's marks come off, and the
    /// page takes its width under the leaving pane (`SidePaneDividerController.settle`).
    @discardableResult
    func sidePaneWillCloseFromDivider(cause: PaneCause) -> Bool {
        guard sidePaneUI.allows(cause) else { return false }
        let signposter = Signposts.signposter
        sidePaneUI.closeInterval = signposter.beginInterval(Signposts.sidePaneClose, id: signposter.makeSignpostID(), "divider")
        sidePaneUI.controller?.paneWillHide()
        // The divider moves the pane out itself; the bar draws itself from the state at once.
        guard sidePaneUI.set(requested: false, takesOver: false, cause: cause) else { return false }
        saveSidePaneState()
        return true
    }

    /// The pane has left: it hides, and the bar and the page menu follow.
    func sidePaneDidCloseFromDivider() {
        if let interval = sidePaneUI.closeInterval {
            Signposts.signposter.endInterval(Signposts.sidePaneClose, interval)
            sidePaneUI.closeInterval = nil
        }
        // Asked for again meanwhile: the pane stays (the state decides, not this run's end).
        guard !sidePaneUI.isRequested else { return }
        sidePaneUI.controller?.view.isHidden = true
        sidePaneUI.controller?.view.alpha = 1
        // Hidden at the column it would open into, so the next open slides in from the edge as
        // it does after any close (the move left it laid out as a card).
        if let column = sidePaneColumnIfOpened() {
            sidePaneUI.leading?.constant = column.minX
            sidePaneUI.width?.constant = column.width
        }
        sidePaneUI.controller?.view.transform = .identity
    }

    /// A hardware keyboard (any iPhone, the iPad): Control-Command-S shows or hides the pane,
    /// Control-Command-] and -[ step its width (Narrow, Half, Two Thirds, Full Width and back).
    /// Keys play no haptics (docs/ui-reference.md, "Haptics", rule 8).
    func sidePaneKeyCommands() -> [UIKeyCommand] {
        guard duo.layout?.sidePaneAvailable == true, !isEditingAddress, !isShowingGallery,
              presentedViewController == nil else { return [] }
        let title = sidePaneUI.isRequested ? String(localized: "Hide Side Pane") : String(localized: "Show Side Pane")
        var commands = [UIKeyCommand(title: title, action: #selector(sidePaneKeyToggle), input: "s", modifierFlags: [.control, .command])]
        if sidePaneDividerMayAct {
            commands.append(UIKeyCommand(
                title: String(localized: "Wider Side Pane"), action: #selector(sidePaneKeyWider), input: "]",
                modifierFlags: [.control, .command]
            ))
            commands.append(UIKeyCommand(
                title: String(localized: "Narrower Side Pane"), action: #selector(sidePaneKeyNarrower), input: "[",
                modifierFlags: [.control, .command]
            ))
        }
        return commands
    }

    @objc func sidePaneKeyToggle() {
        Haptic.withoutFeedback { toggleSidePane(cause: .user) }
    }

    @objc func sidePaneKeyWider() {
        sidePaneUI.divider?.step(wider: true, cause: .user)
    }

    @objc func sidePaneKeyNarrower() {
        sidePaneUI.divider?.step(wider: false, cause: .user)
    }
}

// MARK: - The strip and the handle

/// The strip on the seam: touches pass through it (the root view's pan takes them there) except
/// on the handle, and the pointer stops on it.
final class SidePaneDividerStrip: UIView {
    weak var handle: UIView?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, self.point(inside: point, with: event) else { return nil }
        if let handle, handle.frame.contains(point) { return handle }
        return event?.type == .hover ? self : nil
    }
}

/// The divider's handle: a short ink capsule on the seam's hairline, inside a 44 x 88 pt target.
/// It grows under the pointer and the finger, and takes the accent where letting go would close
/// the pane or hand it the whole width. VoiceOver adjusts it (wider, narrower) and reads the width.
final class SidePaneDividerHandle: UIView {
    enum State { case resting, dragging }

    private let pill = UIView()
    var onAdjust: ((Bool) -> Bool)?
    var onHide: (() -> Void)?
    var onToggleFullWidth: (() -> Void)?
    private var takesOver = false

    var state: State = .resting { didSet { if state != oldValue { restyle(animated: true) } } }
    var isHovered = false { didSet { if isHovered != oldValue { restyle(animated: false) } } }
    var isArmed = false { didSet { if isArmed != oldValue { restyle(animated: true) } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        pill.isUserInteractionEnabled = false
        pill.layer.cornerCurve = .continuous
        // A paper edge keeps the ink readable over the page as well as the pane.
        pill.layer.borderColor = Palette.background.cgColor
        pill.layer.borderWidth = 1
        addSubview(pill)
        isAccessibilityElement = true
        accessibilityIdentifier = "sidePane.divider"
        accessibilityLabel = String(localized: "Side Pane Width")
        accessibilityTraits = .adjustable
        restyle(animated: false)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.pill.layer.borderColor = Palette.background.resolvedColor(with: self.traitCollection).cgColor
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        placePill()
    }

    func update(value: String, takesOver: Bool) {
        if accessibilityValue != value { accessibilityValue = value }
        self.takesOver = takesOver
    }

    private var pillSize: CGSize {
        if isArmed || state == .dragging { return CGSize(width: 6, height: 52) }
        if isHovered { return CGSize(width: 6, height: 44) }
        return CGSize(width: 5, height: 40)
    }

    private func placePill() {
        let size = pillSize
        pill.bounds = CGRect(origin: .zero, size: size)
        pill.center = CGPoint(x: bounds.midX, y: bounds.midY)
        pill.layer.cornerRadius = size.width / 2
    }

    private func restyle(animated: Bool) {
        // Secondary ink at rest (tertiary read as a hairline on the paper, design review 1), the
        // label's ink under the pointer or the finger, the accent once a line is armed.
        let color: UIColor = isArmed ? Palette.accent : (state == .dragging || isHovered ? .label : .secondaryLabel)
        let changes = { [self] in
            pill.backgroundColor = color
            placePill()
        }
        if animated { Motion.animate(Motion.quick, changes: changes) } else { changes() }
    }

    /// Nothing to do (a double tap at the opening width): the pill gives a little and comes back.
    func bump() {
        guard !Motion.prefersCrossfade else { return }
        UIView.animate(Motion.quick, changes: { self.pill.transform = CGAffineTransform(scaleX: 1.5, y: 0.8) }, completion: Motion.ensured(Motion.quickSpring) {
            UIView.animate(Motion.sidebarSettle(flicked: true)) { self.pill.transform = .identity }
        })
    }

    override func accessibilityIncrement() { _ = onAdjust?(true) }
    override func accessibilityDecrement() { _ = onAdjust?(false) }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            [
                UIAccessibilityCustomAction(name: takesOver ? String(localized: "Show Page") : String(localized: "Full Width")) {
                    [weak self] _ in
                    self?.onToggleFullWidth?()
                    return true
                },
                UIAccessibilityCustomAction(name: String(localized: "Hide Side Pane")) { [weak self] _ in
                    self?.onHide?()
                    return true
                },
            ]
        }
        set {}
    }
}

#if DEBUG
// MARK: - Measuring the drag and slide (Debug builds, `-PlainMeasureDivider`)

/// Frame times while the divider or side pane moves, and the main thread's work per frame, logged
/// as `[plain-measure]` lines for the perf proof (docs/research/resizable-pane.md, "Measured").
/// `-PlainDividerLive` instead resizes the page's web view every frame, the way this avoids.
@MainActor
final class SidePaneDividerMeter {
    /// Per-part wall times and main-thread CPU time for one slide frame, in milliseconds.
    struct Parts: Sendable {
        var transformMs: Double
        var laneMs: Double
        var layoutMs: Double
        var wallMs: Double
        var cpuMs: Double
        var frame: Int
    }

    private static let isOnByArgument = ProcessInfo.processInfo.arguments.contains("-PlainMeasureDivider")
    static var isOnForTests = false
    static var isOn: Bool { isOnByArgument || isOnForTests }
    static let resizesLive = ProcessInfo.processInfo.arguments.contains("-PlainDividerLive")
    private(set) static var lastReport: (workP95Ms: Double, workMaxMs: Double, frames: Int)?
    private(set) static var lastWorks: [Double] = []
    private(set) static var lastWorstParts: Parts?
    /// The main thread's CPU time for each slide frame that recorded its parts, in milliseconds:
    /// the frame's own work, without the time a busy Mac kept the thread waiting.
    private(set) static var lastCPUs: [Double] = []
    private static let logger = Logger(subsystem: Signposts.subsystem, category: "measure")
    let name: String
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var intervals: [CFTimeInterval] = []
    private var work: [CFTimeInterval] = []
    private var workParts: [Parts?] = []
    private var nominal: CFTimeInterval = 1 / 120

    /// The current thread's CPU time in seconds, to tell our work from host preemption.
    static func threadCPUSeconds() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9
    }

    init?(view: UIView, name: String = "divider") {
        guard Self.isOn else { return nil }
        self.name = name
        let link = CADisplayLink(target: Proxy(self), selector: #selector(Proxy.tick(_:)))
        link.preferredFrameRateRange = SpringDriver.frameRateRange
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    fileprivate func tick(_ link: CADisplayLink) {
        nominal = max(link.targetTimestamp - link.timestamp, 1 / 120)
        if last > 0 { intervals.append(link.timestamp - last) }
        last = link.timestamp
    }

    func record(work seconds: CFTimeInterval) {
        work.append(seconds)
        workParts.append(nil)
    }

    func record(work seconds: CFTimeInterval, parts: Parts) {
        work.append(seconds)
        workParts.append(parts)
    }

    func cancel() {
        link?.invalidate()
        link = nil
    }

    func report() {
        link?.invalidate()
        link = nil
        guard !intervals.isEmpty else { return }
        let long = intervals.filter { $0 > nominal * 1.5 }.count
        let maxFrame = (intervals.max() ?? 0) * 1000
        let sortedWork = work.sorted()
        let p95 = sortedWork.isEmpty ? 0 : sortedWork[min(sortedWork.count - 1, Int(Double(sortedWork.count) * 0.95))] * 1000
        let maxWork = (sortedWork.last ?? 0) * 1000
        let worstParts = work.indices.max { work[$0] < work[$1] }.flatMap { workParts[$0] }
        let mode = Self.resizesLive ? "live" : "frozen"
        Self.lastReport = (workP95Ms: p95, workMaxMs: maxWork, frames: intervals.count)
        Self.lastWorks = work.map { $0 * 1000 }
        Self.lastWorstParts = worstParts
        Self.lastCPUs = workParts.compactMap { $0?.cpuMs }
        let partsSuffix = worstParts.map { parts in
            " worstFrame #\(parts.frame) transformMs \(String(format: "%.2f", parts.transformMs)) "
                + "laneMs \(String(format: "%.2f", parts.laneMs)) layoutMs \(String(format: "%.2f", parts.layoutMs)) "
                + "wallMs \(String(format: "%.2f", parts.wallMs)) cpuMs \(String(format: "%.2f", parts.cpuMs))"
        } ?? ""
        Self.logger.notice("""
            [plain-measure] \(self.name, privacy: .public) \(mode, privacy: .public) frames \(self.intervals.count) long \(long) \
            maxFrameMs \(String(format: "%.1f", maxFrame), privacy: .public) \
            workP95Ms \(String(format: "%.2f", p95), privacy: .public) workMaxMs \(String(format: "%.2f", maxWork), privacy: .public) \
            nominalMs \(String(format: "%.1f", self.nominal * 1000), privacy: .public)\(partsSuffix, privacy: .public)
            """)
    }

    static func resetLastReport() {
        lastReport = nil
        lastWorks = []
        lastWorstParts = nil
        lastCPUs = []
    }

    private final class Proxy: NSObject {
        weak var meter: SidePaneDividerMeter?
        init(_ meter: SidePaneDividerMeter) { self.meter = meter }
        @objc func tick(_ link: CADisplayLink) { meter?.tick(link) }
    }
}
#endif
#endif
