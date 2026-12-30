#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import UIKit

final class SearchSheetUIState: NSObject, UIGestureRecognizerDelegate {
    /// Begun on the field itself: the pill floats over the card.
    let fieldPan = UIPanGestureRecognizer()
    var fieldPanMayBegin: (UIPanGestureRecognizer) -> Bool = { _ in false }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        return fieldPanMayBegin(pan)
    }

    /// 0 closed (the resting pill), 1 open. While `rendered` plays, as of the last main-thread frame
    /// (`SpringDriver.catchUp` brings it to now).
    let driver: SpringDriver = {
        let driver = SpringDriver(spring: Motion.searchSheet, restDistance: 0.001)
        driver.frameRates = SpringDriver.fullFrameRateRange
        return driver
    }()
    /// The render server plays the open and the close, on `driver`'s clock: the keyboard starts in the middle of the open
    /// and holds the main thread for frames on end.
    let rendered = RenderedMotion()
    /// The views then stand at the motion's end.
    var isPlaying: Bool { rendered.isOn && driver.isRunning }
    /// A change of it mid-way makes the rest of the motion again.
    var playedPlace: [CGRect] = []
    /// From the first frame of an open to the last frame of a close.
    var isLaidOutOpen = false
    var panelMidX: CGFloat?
    /// The resting pill's frame, in the root view. Nil until the resting layout was seen (a launch straight into search).
    var rest: CGRect?
    /// The root view's size `rest` was measured in: another size mid-way measures again.
    var restMeasuredIn: CGSize?
    var open = CGRect.zero
    var style = SheetPlacement.Style.sheet
    /// How far the sheet rides (`.sheet`).
    var travel: CGFloat = 0
    /// The bar's shape held while the sheet has the pill: the one it had at rest, then the one it will rest in. Nil at
    /// rest.
    var barBeside: Bool?
    var isMeasuring = false
    var dragStart: CGFloat = 1
    var dragInterval: OSSignpostIntervalState?
    var morphInterval: OSSignpostIntervalState?
    /// Progress per second.
    var releaseVelocity: CGFloat?
    /// A new tab's start screen is made with the first frame that shows it; the sheet comes
    /// `FixedChoices.newTabSheetDelay` after that (`+StartMaking`).
    var waitsForMaking = false
    /// Media time, unless the sheet is asked for (`bringSheetNow`).
    var notBefore: TimeInterval?
    /// So only the newest Reduce Motion crossfade finishes a close.
    var crossfades = 0
    /// A touch began on an editable text input in the side pane while the search sheet was open.
    var paneTouchPending = false
    /// Held so the lift can verify it took focus.
    weak var pendingPaneTextInput: UIView?
    #if DEBUG
    /// For unit tests.
    var debugLastDismissal: SearchSheet.Dismissal?
    #endif
}

// MARK: - The search sheet: the pill grows into it

/// One spring, one progress value. The bottom bar's pill rides up to the sheet's top and becomes the field; under a
/// top bar the pill stays in the bar and the card grows down from it. Everything is laid out open before the first
/// frame; the progress only moves, scales and fades.
extension BrowserViewController {
    /// From the root view's top (`.sheet`).
    var searchFieldTop: CGFloat {
        SearchSheetGeometry.sheetTop(height: view.bounds.height, safeTop: view.safeAreaInsets.top)
            + SearchSheetGeometry.fieldInset
    }

    /// Whatever its transform.
    private var pillLayoutFrame: CGRect { pillFrameGuide.layoutFrame }

    func installSearchSheetGestures() {
        let ui = sheetUI
        ui.fieldPan.delegate = ui
        ui.fieldPan.addTarget(self, action: #selector(fieldPanned(_:)))
        ui.fieldPanMayBegin = { [weak self] pan in
            guard let self, self.isEditingAddress, self.sheetUI.style == .sheet else { return false }
            let velocity = pan.velocity(in: self.view)
            return velocity.y > 0 && velocity.y > abs(velocity.x)
        }
        pill.addGestureRecognizer(ui.fieldPan)
    }

    @objc private func fieldPanned(_ pan: UIPanGestureRecognizer) {
        searchSheetPanned(pan)
    }

    // MARK: Open and close

    /// The bar's gestures and the taught swipe up wait for the close's last frames.
    var closingSearchSheet: Bool { sheetUI.isLaidOutOpen && !isEditingAddress }

    /// Called with the mode already switched.
    func openSearchSheet(animated: Bool) {
        let ui = sheetUI
        ui.releaseVelocity = nil
        clearPendingPaneTouch()
        sheet.isHidden = false
        sheet.isUserInteractionEnabled = true
        tabsUI.toast.hide(animated: animated)
        if !ui.isLaidOutOpen {
            // The resting pill as it is on screen now.
            ui.rest = view.window == nil || view.bounds.isEmpty ? nil : pillLayoutFrame
            ui.barBeside = buttonBar.isBesidePill
            setPillOpenRoom()
            ui.isLaidOutOpen = true
            ui.driver.jump(to: 0)
            updatePillRestConstraint()
            placeLowToast()
            view.setNeedsLayout()
            // Before the first frame of the motion.
            if view.window != nil {
                UIView.performWithoutAnimation { view.layoutIfNeeded() }
            }
        }
        driveSearchSheet(to: 1, animated: animated && ui.rest != nil)
        #if DEBUG
        debugSheetPaneTapOnOpen(animated: animated && ui.rest != nil)
        #endif
    }

    /// The field ends at once, with no shrink of its own, so the page zooms into its card as from rest.
    func closeFieldForSwitcher() {
        clearPendingPaneTouch()
        applyEditingLayout(false, animated: false)
        pill.textField.resignFirstResponder()
    }

    func closeSearchSheet(animated: Bool) {
        let ui = sheetUI
        makeStartScreenNow()
        ui.notBefore = nil
        sheet.isUserInteractionEnabled = false
        // A finger still on the sheet does not move it: the close owns the motion now.
        if let interval = ui.dragInterval {
            Signposts.signposter.endInterval(Signposts.searchSheetDrag, interval, "closed")
            ui.dragInterval = nil
        }
        guard ui.isLaidOutOpen else {
            sheet.endFades()
            sheet.isHidden = true
            return
        }
        guard animated, view.window != nil else {
            ui.driver.jump(to: 0)
            finishClosingSearchSheet()
            return
        }
        // The page, the bar's shape or the screen may have changed while the sheet was open.
        measureRestingPill()
        placeLowToast()
        let velocity = ui.releaseVelocity
        ui.releaseVelocity = nil
        driveSearchSheet(to: 0, animated: true, velocity: velocity)
    }

    private func driveSearchSheet(to target: CGFloat, animated: Bool, velocity: CGFloat? = nil) {
        let ui = sheetUI
        let signposter = Signposts.signposter
        if let interval = ui.morphInterval {
            signposter.endInterval(Signposts.searchSheetMorph, interval, "retargeted")
            ui.morphInterval = nil
        }
        ui.crossfades += 1
        takeOverSheetMotion()
        if target == 1 { pill.borderComes() } else { pill.borderLeaves(from: ui.driver.value) }
        let finish = { [weak self] in
            guard let self else { return }
            // Its own, not the one above: the driver keeps this closure, and that would keep both.
            let ui = self.sheetUI
            if let interval = ui.morphInterval {
                signposter.endInterval(Signposts.searchSheetMorph, interval)
                ui.morphInterval = nil
            }
            // Only a close that was not turned around ends the open layout.
            if target == 0, !self.isEditingAddress { self.finishClosingSearchSheet() }
            if target == 1, self.isEditingAddress { self.searchSheetDidSettleOpen() }
        }
        guard animated, view.window != nil else {
            ui.driver.jump(to: target)
            applyFocusProgress(target)
            if target == 1 { tabsUI.start.sinkAtOnce() }
            finish()
            return
        }
        let direction = target == 1 ? "open" : "close"
        ui.morphInterval = signposter.beginInterval(
            Signposts.searchSheetMorph, id: signposter.makeSignpostID(), "\(direction, privacy: .public)"
        )
        if Motion.prefersCrossfade {
            let crossfade = ui.crossfades
            ui.driver.jump(to: target)
            // A transition animates what its changes move, and the sheet would ride up after all.
            Motion.crossfade(view, changes: { UIView.performWithoutAnimation { self.applyFocusProgress(target) } }, completion: {
                guard crossfade == ui.crossfades else { return }
                finish()
            })
            return
        }
        // From rest it starts with the keyboard (`startHeldSheet`).
        let held = target == 1 && ui.driver.value == 0 && (!sheet.keyboardIsUp || ui.waitsForMaking)
        ui.driver.animate(to: target, velocity: velocity, held: held, in: view, onFrame: { [weak self] progress in
            guard let self else { return }
            if self.sheetUI.driver.isHeld {
                self.makeStartScreenNow()
                return self.startHeldSheet(after: Motion.searchSheetLongestWait)
            }
            guard !self.sheetUI.driver.isRunning else { return }
            self.endSheetMotion()
            self.applyFocusProgress(progress)
        }, completion: finish)
        guard !held else { return }
        // Turned around on its way down, by a new tab: no frame at rest is left to make its start screen on.
        if target == 1 { ui.waitsForMaking = false }
        playSheetMotion()
        // Not at the end of this turn: the keyboard starts (or leaves) in this same turn, and the motion would wait
        // for it.
        if UIView.inheritedAnimationDuration == 0 { CATransaction.flush() }
    }

    /// Starts the sheet that waits at rest, `delay` from the first frame after the tap. The render server gets it with
    /// its start time, so nothing the main thread does next can put it off.
    func startHeldSheet(after delay: TimeInterval = 0) {
        let driver = sheetUI.driver, now = CACurrentMediaTime()
        guard !sheetUI.waitsForMaking, driver.isRunning, driver.isHeld || driver.startsAt > now else { return }
        driver.release(after: max(delay, (sheetUI.notBefore ?? now) - now))
        playSheetMotion()
    }

    private func playSheetMotion() {
        let ui = sheetUI
        guard ui.driver.isRunning, !ui.driver.isHeld else { return }
        let start = max(CACurrentMediaTime(), ui.driver.startsAt)
        let target = ui.driver.target
        let layers = [launchUI.frost.layer, buttonBar.layer] + sheet.movingLayers + pill.movingLayers
        ui.playedPlace = sheetPlace
        let play = {
            ui.rendered.play(
                layers, sized: self.pill.borderLayers, along: ui.driver.curve(from: start), from: start,
                place: { self.placeSheet($0, moving: true, sizes: false) }, size: { self.placeSheet($0, moving: true) },
                settle: { self.placeSheet(target, moving: true) }
            )
        }
        // Inside someone else's animation (the keyboard's) the places read here are not to animate.
        if UIView.inheritedAnimationDuration > 0 { UIView.performWithoutAnimation(play) } else { play() }
        if target == 1 { tabsUI.start.sink(at: start) }
        // The glass's inside is UIKit's: its animator plays the same spring from the same moment.
        if let motion = ui.driver.timing(from: start) {
            let rest = ui.rest ?? ui.open
            func share(_ value: CGFloat) -> CGSize {
                SearchSheetGeometry.scale(open: ui.open, rest: rest, progress: value)
            }
            let wait = max(0, start - CACurrentMediaTime())
            pill.playMorph(
                from: share(motion.value), to: share(target), restWidth: rest.width, spring: motion.spring,
                after: wait
            )
            // With a wait UIKit's start is not a time until it is committed. Only a frame's own turn starts one that waits
            // (`startHeldSheet`), so nothing half done is committed.
            if wait > 0 {
                if target == 1 { pill.growBorder(at: start, withGlass: false) }
                CATransaction.flush()
            }
            // UIKit starts it some milliseconds late: at full speed the border would stand off its end.
            if let (motion, layer) = pill.glassMotion {
                ui.rendered.start(with: motion, of: layer)
                ui.driver.follow(from: start) { [weak pill] in pill?.glassStart }
            }
        }
        if target == 1 { pill.growBorder(at: start) }
    }

    /// A finger, or a motion the other way, goes on from where the sheet is on screen.
    private func takeOverSheetMotion() {
        let ui = sheetUI
        guard ui.isPlaying else { return endSheetMotion() }
        ui.driver.catchUp()
        endSheetMotion()
        placeSheet(ui.driver.value, moving: ui.driver.isRunning)
    }

    /// The views show what they are placed at.
    private func endSheetMotion() {
        sheetUI.rendered.end()
        pill.endMorph()
    }

    private var sheetPlace: [CGRect] {
        let ui = sheetUI
        return [ui.open, ui.rest ?? ui.open, sheet.placedCard, CGRect(x: ui.style == .sheet ? 0 : 1, y: ui.travel, width: 0, height: 0)]
    }

    private func searchSheetDidSettleOpen() {
        coverStartScreen()
        noteDefaultAskInSight()
        pill.holdSelectionHighlight(false)
        if let opened = focusUI.pendingSelection {
            focusUI.pendingSelection = nil
            if pill.textField.text == opened { pill.textField.selectAll(nil) }
        }
        showWaitingMicrophone()
    }

    /// The pill goes back to the resting layout, exactly where the motion left it.
    private func finishClosingSearchSheet() {
        let ui = sheetUI
        guard ui.isLaidOutOpen else { return }
        endSheetMotion()
        ui.isLaidOutOpen = false
        ui.driver.jump(to: 0)
        sheet.setProgress(0)
        sheet.endFades()
        sheet.isHidden = true
        showPendingToast()
        // The next open has nothing of this search to crossfade from.
        sheet.clear()
        launchUI.frost.alpha = 0
        pill.setFocusProgress(0)
        pill.transform = .identity
        pill.setMorphScale(x: 1, y: 1, restWidth: nil)
        buttonBar.transform = .identity
        updatePillRestConstraint()
        placeLowToast()
        view.setNeedsLayout()
        UIView.performWithoutAnimation {
            view.layoutIfNeeded()
            restoreChromePlacement()
        }
        // The bar's shape may have changed during the close: it reflows now.
        ui.barBeside = nil
        updateBarShapeIfNeeded()
        noteDefaultAskInSight()
    }

    /// Lays the resting chrome out once and the open one again, in one turn, with nothing shown in between.
    private func measureRestingPill() {
        let ui = sheetUI
        takeOverSheetMotion()
        guard ui.isLaidOutOpen, view.window != nil else { return }
        ui.isMeasuring = true
        ui.barBeside = restingBarBeside
        UIView.performWithoutAnimation {
            ui.isLaidOutOpen = false
            updatePillRestConstraint()
            view.setNeedsLayout()
            view.layoutIfNeeded()
            ui.rest = pillLayoutFrame
            ui.restMeasuredIn = view.bounds.size
            ui.isLaidOutOpen = true
            updatePillRestConstraint()
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
        ui.isMeasuring = false
        layOutSearchSheet()
    }

    // MARK: Layout

    /// Runs after every layout pass while the sheet is open (a rotation, a fold, the keyboard).
    func layOutSearchSheet() {
        let ui = sheetUI
        guard ui.isLaidOutOpen, !ui.isMeasuring, !view.bounds.isEmpty else { return }
        if ui.driver.isRunning, ui.driver.target == 0, let size = ui.restMeasuredIn, size != view.bounds.size {
            return UIView.performWithoutAnimation {
                measureRestingPill()
                playSheetMotion()
            }
        }
        let open = pillLayoutFrame
        let bounds = view.bounds
        let placement: SheetPlacement
        if chromeOnTop {
            // Cancel stands beside the field where the row has room for it.
            let margin = SearchSheet.dropdownMargin
            let lane = duo.chromeLane.layoutFrame
            let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let clearance = isRTL
                ? (duo.topGeometry?.rowClearance.leading ?? 0)
                : (duo.topGeometry?.rowClearance.trailing ?? 0)
            let available: CGFloat
            if isRTL {
                let limit = max(lane.minX + Spacing.m, clearance)
                available = open.minX - margin - limit
            } else {
                let limit = min(lane.maxX - Spacing.m, bounds.width - clearance)
                available = limit - open.maxX - margin
            }
            let cancel = sheet.cancelWidth
            let showsCancel = cancel <= available + 0.5
            let trailing = showsCancel ? cancel : 0
            let top = max(0, open.minY - margin)
            let cardX = isRTL ? open.minX - margin - trailing : open.minX - margin
            placement = SheetPlacement(
                style: .dropdown,
                card: CGRect(
                    x: cardX, y: top, width: open.width + 2 * margin + trailing,
                    height: bounds.height - top
                ),
                field: open, travel: 0, closedHeight: open.maxY + margin - top,
                showsCancel: showsCancel
            )
            ui.travel = 0
            // From a sheet (an unfold while open): nothing of its move stays on the bar.
            if ui.style == .sheet, buttonBar.superview != nil { restoreTopBarButtons() }
        } else {
            let row = chromeRow.layoutFrame
            let top = open.minY - SearchSheetGeometry.fieldInset
            let rest = ui.rest ?? open
            ui.travel = max(0, rest.minY - open.minY)
            placement = SheetPlacement(
                style: .sheet,
                card: CGRect(x: row.minX - Spacing.m, y: top, width: row.width + 2 * Spacing.m, height: bounds.height - top),
                field: open, travel: ui.travel, closedHeight: 0, showsCancel: false
            )
        }
        ui.open = open
        ui.style = placement.style
        ui.panelMidX = placement.card.midX
        centerToast()
        sheet.place(placement)
        sheet.layoutIfNeeded()
        applyFocusProgress(ui.driver.value)
    }

    /// `progress` 0 is the resting pill, 1 the open sheet. While the render server has the sheet a layout pass changes
    /// nothing, and a new place (a rotation, a fold) makes the rest of the motion again.
    func applyFocusProgress(_ progress: CGFloat) {
        guard sheetUI.isPlaying else { return placeSheet(progress) }
        if sheetPlace != sheetUI.playedPlace { playSheetMotion() }
    }

    /// Transform and alpha only. `moving`: the pill keeps its look of the morph at either end too. `sizes` false: the
    /// pill's glass is left as it is (`RenderedMotion` draws it between the two ends).
    private func placeSheet(_ progress: CGFloat, moving: Bool = false, sizes: Bool = true) {
        #if DEBUG
        defer { noteChromeSet() }
        #endif
        let ui = sheetUI
        guard ui.isLaidOutOpen else { return }
        let p = min(max(progress, 0), 1)
        #if DEBUG
        if isEditingAddress, ui.morphInterval != nil, p > 0.2, p < 0.8, focusUI.dictation.answerInMotion() {
            if case .options(.some, _, _) = pill.accessory { assertionFailure("the microphone popped into a moving field") }
        }
        #endif
        sheet.setProgress(p)
        launchUI.frost.alpha = p
        // The size first: the border is drawn on it.
        pill.transform = SearchSheetGeometry.transform(open: ui.open, rest: ui.rest ?? ui.open, progress: p)
        if sizes {
            applyPillMorphScale(p, moving: moving)
        } else {
            pill.setMorphGround(SearchSheetGeometry.scale(open: ui.open, rest: ui.rest ?? ui.open, progress: p))
        }
        pill.setFocusProgress(p, moving: moving)
        pill.alpha = 1
        pill.isCompact = false
        let barAlpha = SearchSheetGeometry.barAlpha(progress: p)
        switch ui.style {
        case .dropdown:
            if buttonBar.superview != nil { buttonBar.alpha = barAlpha }
            pill.grabber.setFade(barAlpha)
        case .sheet:
            guard buttonBar.superview != nil else { return }
            buttonBar.transform = CGAffineTransform(translationX: 0, y: -ui.travel * p)
            buttonBar.alpha = barAlpha
            pill.grabber.setFade(SearchSheetGeometry.handles(progress: p).bar)
        }
    }

    private func applyPillMorphScale(_ progress: CGFloat, moving: Bool) {
        let ui = sheetUI
        let rest = ui.rest ?? ui.open
        let scale = SearchSheetGeometry.scale(open: ui.open, rest: rest, progress: progress)
        // Closing: the pill lands as it will rest from the close's first frame.
        pill.setMorphScale(x: scale.width, y: scale.height, restWidth: rest.width, landing: moving || !isEditingAddress)
    }

    /// By the rules without the open field: editing never has a bar shape of its own.
    var restingBarBeside: Bool {
        var state = rules.state
        state.isEditing = false
        return !chromeOnTop && ControlRules(state).barBesidePill && buttonBar.superview != nil
    }

    private func restoreTopBarButtons() {
        buttonBar.transform = .identity
    }

    // MARK: Dismissing

    /// So a touch there reaches the pane instead of counting as an outside tap. `point` is in `sheet`'s coordinates.
    func searchSheetPassesTouchToSidePane(at point: CGPoint) -> Bool {
        // The divider's handle sits outside the pane's view.
        if isEditingAddress, sidePaneDividerMayActOnceSearchCloses, let divider = sidePaneUI.divider,
           !divider.strip.isNull, divider.strip.contains(view.convert(point, from: sheet)) {
            return true
        }
        guard isEditingAddress,
              let paneView = sidePaneUI.controller?.viewIfLoaded,
              paneView.window != nil,
              !paneView.isHidden,
              paneView.alpha > 0.01 else { return false }
        let paneFrame = sheet.convert(paneView.bounds, from: paneView)
        return SearchSheetGeometry.passesToPane(point, paneFrame: paneFrame)
    }

    /// Focus reached a control, or VoiceOver activated one: inside the side pane the sheet closes, so the control acts
    /// with the sheet gone, as after a touch.
    @objc func paneControlActivatesWithoutTouch(_ note: Notification) {
        sidePaneTookFocus(note.object as? UIView)
    }

    func sidePaneTookFocus(_ item: UIFocusItem?) {
        guard isEditingAddress, let item, let pane = sidePaneUI.controller?.viewIfLoaded, !pane.isHidden else { return }
        var environment: UIFocusEnvironment? = item
        while let current = environment {
            if (current as? UIView) === pane { return dismissSearchSheet(.messages) }
            if (current as? UIViewController)?.viewIfLoaded === pane { return dismissSearchSheet(.messages) }
            environment = current.parentFocusEnvironment
        }
    }

    func clearPendingPaneTouch() {
        sheetUI.paneTouchPending = false
        sheetUI.pendingPaneTextInput = nil
    }

    /// Touches that are not on text close the sheet at once, so pane controls checking `isEditingAddress` can act in the
    /// same tap; a touch on an editable text input waits for its lift, so it can take first responder without dropping
    /// the keyboard.
    func paneTouchDidBegin(on view: UIView?) {
        guard isEditingAddress else { return }
        if let input = SidePaneTouchWatcher.editableTextInput(for: view) {
            sheetUI.paneTouchPending = true
            sheetUI.pendingPaneTextInput = input
        } else {
            dismissSearchSheet(.messages)
        }
    }

    func paneTouchDidCancel() {
        clearPendingPaneTouch()
    }

    /// If the sheet is still open (the input did not take focus), close it now; if editing already ended, record
    /// `.messages` only when the remembered input holds first responder.
    @objc func paneTouchedWhileSearching() {
        guard sheetUI.paneTouchPending else { return }
        let input = sheetUI.pendingPaneTextInput
        clearPendingPaneTouch()
        if isEditingAddress {
            dismissSearchSheet(.messages)
        } else if input?.isFirstResponder == true {
            recordSearchSheetDismissal(.messages)
        }
    }

    func dismissSearchSheet(_ how: SearchSheet.Dismissal) {
        guard isEditingAddress else { return }
        // A tap on a new tab whose sheet is still to come asks for the sheet.
        if how == .outside, bringSheetNow() { return }
        // So the touch's lift cannot emit a second signpost for the same close.
        clearPendingPaneTouch()
        recordSearchSheetDismissal(how)
        endEditing()
    }

    private func recordSearchSheetDismissal(_ how: SearchSheet.Dismissal) {
        #if DEBUG
        sheetUI.debugLastDismissal = how
        #endif
        Signposts.signposter.emitEvent(Signposts.searchSheetDismiss, "\(how.rawValue, privacy: .public)")
    }

    /// The release collapses the sheet or springs it back, with the finger's speed.
    func searchSheetPanned(_ pan: UIPanGestureRecognizer) {
        let ui = sheetUI
        let signposter = Signposts.signposter
        switch pan.state {
        case .began:
            guard isEditingAddress, ui.style == .sheet else { return }
            takeOverSheetMotion()
            ui.driver.stop()
            ui.crossfades += 1
            if let interval = ui.morphInterval {
                signposter.endInterval(Signposts.searchSheetMorph, interval, "grabbed")
                ui.morphInterval = nil
            }
            measureRestingPill()
            pill.borderLeaves(from: ui.driver.value, held: true)
            tabsUI.start.stand()
            updateStatusBarForStart()
            ui.dragStart = ui.driver.value
            ui.dragInterval = signposter.beginInterval(Signposts.searchSheetDrag, id: signposter.makeSignpostID())
        case .changed:
            guard ui.dragInterval != nil, isEditingAddress else { return }
            let progress = SearchSheetGeometry.progress(
                start: ui.dragStart, translation: pan.translation(in: view).y, travel: ui.travel
            )
            ui.driver.jump(to: progress)
            applyFocusProgress(progress)
        case .ended, .cancelled, .failed:
            guard let interval = ui.dragInterval, isEditingAddress else { return }
            ui.dragInterval = nil
            let velocity = pan.velocity(in: view).y
            let collapses = pan.state == .ended && ui.travel > 0
                && SearchSheetGeometry.collapses(progress: ui.driver.value, velocity: velocity)
            let outcome = collapses ? "collapsed" : "kept"
            signposter.endInterval(Signposts.searchSheetDrag, interval, "\(outcome, privacy: .public)")
            let progressVelocity = ui.travel > 0 ? -velocity / ui.travel : 0
            if collapses {
                ui.releaseVelocity = progressVelocity
                dismissSearchSheet(.swipe)
            } else {
                driveSearchSheet(to: 1, animated: true, velocity: progressVelocity)
            }
        default:
            break
        }
    }

    // MARK: The field's options

    /// Copy on the page's own address, the empty field's options, or Clear while typing.
    func updateFieldAccessory() {
        let text = pill.textField.text ?? ""
        let untouched = isEditingAddress && focusUI.intent == .pageAddress && !text.isEmpty
            && text == focusUI.openedAddress
        pill.textField.accessibilityHint = !untouched ? nil : focusUI.selectsAllOnOpen
            ? String(localized: "Type to search or go to another address; edit to change this one")
            : String(localized: "Edit to change this page's address")
        guard isEditingAddress else { return pill.setAccessory(.none) }
        if untouched { return pill.setAccessory(.copy) }
        let dictation = focusUI.dictation
        let browse = session.summaries.isAvailable
        if !browse { focusUI.browseArmed = false }
        // Listening: both options keep their places whatever was heard so far.
        if dictation.isListening {
            return pill.setAccessory(.options(mic: .listening, browse: browse, armed: focusUI.browseArmed))
        }
        // Browse for Me stays in the field while typing, so what Return does is in sight.
        guard text.isEmpty || focusUI.browseArmed else { return pill.setAccessory(.clear) }
        let mic = dictation.isAvailable && text.isEmpty && !focusUI.microphoneWaits
        guard mic || browse else { return pill.setAccessory(.none) }
        pill.setAccessory(.options(mic: mic ? .resting : nil, browse: browse, armed: focusUI.browseArmed))
    }

    /// Wires the microphone once and finds out whether dictation can run here.
    func prepareDictation() {
        let dictation = focusUI.dictation
        dictation.onChange = { [weak self] in
            guard let self else { return }
            if focusUI.dictation.isListening { bringSheetNow() }
            updateFieldAccessory()
            if focusUI.dictation.isListening { dropDefaultAskRow() }
        }
        dictation.onAvailable = { [weak self] in
            guard let self, isEditingAddress else { return }
            focusUI.microphoneWaits = true
            showWaitingMicrophone()
        }
        dictation.onText = { [weak self] text in
            guard let self, self.isEditingAddress else { return }
            self.pill.textField.text = text
            self.queryChanged()
        }
        dictation.onNotice = { [weak self] in self?.showNotice($0, haptic: .nothingThere) }
        dictation.keyboardIsUp = { [weak self] in self?.sheet.keyboardIsUp == true }
        dictation.onNudge = { [weak self] in
            guard let self else { return }
            Signposts.signposter.emitEvent(Signposts.fieldOption, "micNudge")
            pill.nudgeMicrophone()
            Haptic.tap.play(in: view)
        }
        dictation.onEnded = { [weak self] in
            // Nothing over a call or Siri, which took the microphone and the screen.
            guard let self, view.window?.windowScene?.activationState == .foregroundActive else { return }
            Signposts.signposter.emitEvent(Signposts.fieldOption, "micEnd")
            Haptic.close.play(in: view)
            Self.sayDictationStopped()
        }
        // A change by hand (typed, pasted, cleared) wins over what is heard next.
        pill.textField.addTarget(self, action: #selector(fieldChangedByHand), for: .editingChanged)
        // Plain may play audio in the background, and must not listen there.
        NotificationCenter.default.addObserver(
            self, selector: #selector(dictationSceneDidEnterBackground(_:)), name: UIScene.didEnterBackgroundNotification, object: nil
        )
        dictation.onAllowed = { [weak self] in self?.reopenFieldForDictation() }
        #if DEBUG
        if dictation.script != nil { scriptDictationPermissions() }
        #endif
        dictation.prepare()
    }

    /// Called as the sheet's motion, a finger, a rotation or a fold ends.
    func showWaitingMicrophone() {
        guard focusUI.microphoneWaits, sheetUI.morphInterval == nil, sheetUI.dragInterval == nil, !duo.isResizing
        else { return }
        focusUI.microphoneWaits = false
        guard pill.textField.text?.isEmpty != false else { return }
        updateFieldAccessory()
    }

    @objc private func fieldChangedByHand() { focusUI.dictation.stop() }

    @objc private func dictationSceneDidEnterBackground(_ notification: Notification) {
        guard let scene = view.window?.windowScene, (notification.object as? UIScene) === scene else { return }
        focusUI.dictation.stop()
    }

    /// The microphone VoiceOver stood on may be gone.
    private static func sayDictationStopped() {
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Dictation stopped"))
    }

    /// A field that closed under the system's question opens again, where nothing else is in front.
    func reopenFieldForDictation() {
        guard view.window?.windowScene?.activationState == .foregroundActive else { return focusUI.dictation.stop() }
        guard !isEditingAddress else { return }
        if !isShowingGallery, presentedViewController == nil { beginAddressEditing(text: "") }
        if !isEditingAddress { focusUI.dictation.stop() }
    }

    #if DEBUG
    /// With `-PlainTestDictation` iOS allows everything `-PlainSystemAccess` doesn't take away; `-PlainTestDictationAsks`
    /// keeps the system's own questions, and closes the field under them, as a phone does.
    private func scriptDictationPermissions() {
        let asks = ProcessInfo.processInfo.arguments.contains("-PlainTestDictationAsks")
        let monitor = session.pool.systemAccess
        if asks {
            focusUI.dictation.permissions.ask = { [weak self] feature in
                self?.endAddressEditing()
                return await FieldDictation.Permissions.system.ask(feature)
            }
        }
        focusUI.dictation.permissions.status = { feature in
            if asks { return await FieldDictation.Permissions.system.status(feature) }
            let access = monitor.access(feature)
            return access.isBlocked ? access : .allowed
        }
    }
    #endif

    func toggleDictation() {
        let dictation = focusUI.dictation
        let option = dictation.isListening ? "micStop" : "mic"
        Signposts.signposter.emitEvent(Signposts.fieldOption, "\(option, privacy: .public)")
        let listened = dictation.isListening
        dictation.toggle()
        if listened, !dictation.isListening { Self.sayDictationStopped() }
    }

    /// Armed, Return browses for what is typed instead of searching.
    func toggleBrowseArmed() {
        focusUI.browseArmed.toggle()
        if focusUI.browseArmed { focusUI.completion?.reset() }
        let option = focusUI.browseArmed ? "browseArm" : "browseDisarm"
        Signposts.signposter.emitEvent(Signposts.fieldOption, "\(option, privacy: .public)")
        updateFieldAccessory()
    }
}
#endif
