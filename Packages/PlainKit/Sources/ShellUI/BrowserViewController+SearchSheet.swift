#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import UIKit

/// The search sheet's open and close (docs/research/arc-address-expand.md).
final class SearchSheetUIState: NSObject, UIGestureRecognizerDelegate {
    /// The same drag, begun on the field itself (the pill floats over the card).
    let fieldPan = UIPanGestureRecognizer()
    var fieldPanMayBegin: (UIPanGestureRecognizer) -> Bool = { _ in false }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        return fieldPanMayBegin(pan)
    }

    /// 0 closed (the resting pill), 1 open. What is on screen; while `rendered` plays, as of the
    /// last main-thread frame (`SpringDriver.catchUp` brings it to now).
    let driver: SpringDriver = {
        let driver = SpringDriver(spring: Motion.searchSheet, restDistance: 0.001)
        driver.frameRates = SpringDriver.fullFrameRateRange
        return driver
    }()
    /// The open and the close as the render server plays them, on `driver`'s clock: the keyboard
    /// starts in the middle of the open and holds the main thread for frames on end.
    let rendered = RenderedMotion()
    /// Whether `rendered` places the sheet now. The views then stand at the motion's end.
    var isPlaying: Bool { rendered.isOn && driver.isRunning }
    /// What the playing motion was made for: a change of it mid-way makes the rest again.
    var playedPlace: [CGRect] = []
    /// The pill is laid out as the open sheet's field (and the sheet is in the view): from the
    /// first frame of an open to the last frame of a close.
    var isLaidOutOpen = false
    /// The middle of the open search's card.
    var panelMidX: CGFloat?
    /// The resting pill's frame, in the root view: where the field comes from and goes back to.
    /// Nil until the resting layout was seen (a launch straight into search).
    var rest: CGRect?
    /// The root view's size `rest` was measured in for a close: another size mid-way measures again.
    var restMeasuredIn: CGSize?
    /// The open field's frame, as last laid out.
    var open = CGRect.zero
    var style = SheetPlacement.Style.sheet
    /// How far the sheet rides (`.sheet`): the field's travel between rest and open.
    var travel: CGFloat = 0
    /// The bar's shape (beside the pill or under it) held while the sheet has the pill: the shape
    /// it had at rest when the sheet opened, then the one it will rest in, measured when a close
    /// or a drag starts. Nil at rest.
    var barBeside: Bool?
    /// True while the resting layout is being measured (two passes, nothing shown).
    var isMeasuring = false
    /// The progress when a finger took the sheet.
    var dragStart: CGFloat = 1
    var dragInterval: OSSignpostIntervalState?
    var morphInterval: OSSignpostIntervalState?
    /// A release's velocity (progress per second) for the close it started.
    var releaseVelocity: CGFloat?
    /// A new tab's start screen waits to be made with the first frame that shows it; the sheet comes
    /// `FixedChoices.newTabSheetDelay` after that (`+StartMaking`).
    var waitsForMaking = false
    /// The sheet starts no sooner than this (media time), unless it is asked for (`bringSheetNow`).
    var notBefore: TimeInterval?
    /// Counts Reduce Motion crossfades, so only the newest one finishes a close.
    var crossfades = 0
    /// A touch began on an editable text input in the visible side pane while the search sheet was
    /// open (`SidePaneTouchWatcher`). Consumed once on lift, cancel, reset or another close; lift
    /// records `.messages` after editing ended only when `pendingPaneTextInput` holds first
    /// responder.
    var paneTouchPending = false
    /// The editable text input in the side pane that the pending touch began on, held weakly so
    /// lift can verify it took focus.
    weak var pendingPaneTextInput: UIView?
    #if DEBUG
    /// The last dismissal reason recorded by `recordSearchSheetDismissal(_:)`, for unit tests.
    var debugLastDismissal: SearchSheet.Dismissal?
    #endif
}

// MARK: - The search sheet: the pill grows into it

/// One spring, one progress value. On a phone (and the Duo's outer screen) the bottom bar grows
/// into a sheet: the pill rides up to the sheet's top and becomes the field, the card rides with
/// it, the bar's buttons ride up and fade, the page stays sharp and dims. Under a top bar (the
/// Duo's inner screen) the pill stays in the bar and the card grows down from it. Everything is
/// laid out open before the first frame; the progress only moves, scales and fades.
extension BrowserViewController {
    /// The open field's top, from the root view's top (`.sheet`).
    var searchFieldTop: CGFloat {
        SearchSheetGeometry.sheetTop(height: view.bounds.height, safeTop: view.safeAreaInsets.top)
            + SearchSheetGeometry.fieldInset
    }

    /// The pill's frame as laid out, whatever its transform, in the root view (`pillFrameGuide`).
    private var pillLayoutFrame: CGRect { pillFrameGuide.layoutFrame }

    /// The sheet's drag also starts on the field: a swipe down from the pill closes it too.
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

    /// The field has ended but the sheet is still shrinking into the pill (the close's last
    /// frames): the bar's gestures wait for it (`acceptsBarGestures`), and so does the taught swipe up.
    var closingSearchSheet: Bool { sheetUI.isLaidOutOpen && !isEditingAddress }

    /// Lays the sheet out open and grows it from the pill. Called with the mode already switched.
    func openSearchSheet(animated: Bool) {
        let ui = sheetUI
        ui.releaseVelocity = nil
        clearPendingPaneTouch()
        sheet.isHidden = false
        sheet.isUserInteractionEnabled = true
        // A toast would sit over the sheet's rows (Reopen over the closed tabs it offers).
        tabsUI.toast.hide(animated: animated)
        if !ui.isLaidOutOpen {
            // The resting pill as it is on screen now: where the field starts from.
            ui.rest = view.window == nil || view.bounds.isEmpty ? nil : pillLayoutFrame
            // The bar keeps its resting shape while it rides up and fades.
            ui.barBeside = buttonBar.isBesidePill
            setPillOpenRoom()
            ui.isLaidOutOpen = true
            ui.driver.jump(to: 0)
            updatePillRestConstraint()
            placeLowToast()
            view.setNeedsLayout()
            // Before the first frame of the motion: the field, the card and the rows in place.
            if view.window != nil {
                UIView.performWithoutAnimation { view.layoutIfNeeded() }
            }
        }
        driveSearchSheet(to: 1, animated: animated && ui.rest != nil)
        #if DEBUG
        debugSheetPaneTapOnOpen(animated: animated && ui.rest != nil)
        #endif
    }

    /// The switcher opens over the open field (⌘⇧\, or Tabs beside a wide top bar's field): the
    /// field ends at once, with no shrink of its own, so the page (or the resting start screen)
    /// zooms into its card as from rest while the keyboard leaves. Ends editing as any other way
    /// out but the user's own close: a New Tab stays, a card.
    func closeFieldForSwitcher() {
        clearPendingPaneTouch()
        applyEditingLayout(false, animated: false)
        pill.textField.resignFirstResponder()
    }

    /// Shrinks the sheet back into the pill, then gives the pill back to the resting layout.
    func closeSearchSheet(animated: Bool) {
        let ui = sheetUI
        // Closed before the first frame: a new tab's start screen is made without its sheet.
        makeStartScreenNow()
        ui.notBefore = nil
        sheet.isUserInteractionEnabled = false
        // A finger still on the sheet no longer moves it: the close owns the motion now.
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
        // Where the pill will rest now: the page, the bar's shape or the screen may have changed
        // while the sheet was open.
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
            // Reduce Motion: the sheet crossfades to its place instead of growing.
            let crossfade = ui.crossfades
            ui.driver.jump(to: target)
            // At once inside the fade: a transition animates what its changes move, and the sheet
            // rode up after all.
            Motion.crossfade(view, changes: { UIView.performWithoutAnimation { self.applyFocusProgress(target) } }, completion: {
                guard crossfade == ui.crossfades else { return }
                finish()
            })
            return
        }
        // From rest it starts with the keyboard (`startHeldSheet`); turned around, or with a keyboard
        // up, it goes at once.
        let held = target == 1 && ui.driver.value == 0 && (!sheet.keyboardIsUp || ui.waitsForMaking)
        ui.driver.animate(to: target, velocity: velocity, held: held, in: view, onFrame: { [weak self] progress in
            guard let self else { return }
            if self.sheetUI.driver.isHeld {
                self.makeStartScreenNow()
                return self.startHeldSheet(after: Motion.searchSheetLongestWait)
            }
            // The render server draws the frames; the last one hands the views back.
            guard !self.sheetUI.driver.isRunning else { return }
            self.endSheetMotion()
            self.applyFocusProgress(progress)
        }, completion: finish)
        guard !held else { return }
        // Turned around on its way down, by a new tab: no frame at rest is left to make its start screen on.
        if target == 1 { ui.waitsForMaking = false }
        playSheetMotion()
        // On its way now, not at the end of this turn: the keyboard starts (or leaves) next, in
        // this same turn, and the motion would wait for it.
        if UIView.inheritedAnimationDuration == 0 { CATransaction.flush() }
    }

    /// Starts the sheet that waits at rest: now, as the keyboard is on its way, or `delay` from the
    /// first frame after the tap. The render server gets it with its start time, so nothing the
    /// main thread does next can put it off.
    func startHeldSheet(after delay: TimeInterval = 0) {
        let driver = sheetUI.driver, now = CACurrentMediaTime()
        // A new tab's start screen is made first, and its first frame says when.
        guard !sheetUI.waitsForMaking, driver.isRunning, driver.isHeld || driver.startsAt > now else { return }
        driver.release(after: max(delay, (sheetUI.notBefore ?? now) - now))
        playSheetMotion()
    }

    /// Hands what is left of the running spring to the render server.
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
        // The start screen goes into the paper with the sheet's own start.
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
            // With a wait UIKit's start is not a time until it is committed. Only a frame's own turn
            // starts one that waits (`startHeldSheet`), so nothing half done goes with it: the border
            // runs already, or this commit would show it whole for a frame.
            if wait > 0 {
                if target == 1 { pill.growBorder(at: start, withGlass: false) }
                CATransaction.flush()
            }
            // UIKit starts it some milliseconds late: at full speed the border stood 5 pt off its end.
            if let (motion, layer) = pill.glassMotion {
                ui.rendered.start(with: motion, of: layer)
                ui.driver.follow(from: start) { [weak pill] in pill?.glassStart }
            }
        }
        if target == 1 { pill.growBorder(at: start) }
    }

    /// Gives the sheet back to the main thread where it is on screen now: a finger, or a motion
    /// the other way, goes on from there.
    private func takeOverSheetMotion() {
        let ui = sheetUI
        guard ui.isPlaying else { return endSheetMotion() }
        ui.driver.catchUp()
        endSheetMotion()
        placeSheet(ui.driver.value, moving: ui.driver.isRunning)
    }

    /// Takes the motion off the render server: the views show what they are placed at.
    private func endSheetMotion() {
        sheetUI.rendered.end()
        pill.endMorph()
    }

    /// Everything a sheet motion is computed from.
    private var sheetPlace: [CGRect] {
        let ui = sheetUI
        return [ui.open, ui.rest ?? ui.open, sheet.placedCard, CGRect(x: ui.style == .sheet ? 0 : 1, y: ui.travel, width: 0, height: 0)]
    }

    /// The open is over: the field is at rest, so its text is selected now (during the motion a
    /// keystroke replaced it all the same) and the caret shows.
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

    /// The close is over: the pill goes back to the resting layout, exactly where the motion
    /// left it, and the sheet leaves the screen.
    private func finishClosingSearchSheet() {
        let ui = sheetUI
        guard ui.isLaidOutOpen else { return }
        endSheetMotion()
        ui.isLaidOutOpen = false
        ui.driver.jump(to: 0)
        sheet.setProgress(0)
        sheet.endFades()
        sheet.isHidden = true
        // One that stays (a closed account) comes back over the page.
        showPendingToast()
        // The next open starts from an empty list: its rows are there on its first frame, with
        // nothing of this search to crossfade from.
        sheet.clear()
        launchUI.frost.alpha = 0
        pill.setFocusProgress(0)
        pill.transform = .identity
        pill.setMorphScale(x: 1, y: 1, restWidth: nil)
        buttonBar.transform = .identity
        // The resting layout as measured, so nothing moves in this frame.
        updatePillRestConstraint()
        placeLowToast()
        view.setNeedsLayout()
        UIView.performWithoutAnimation {
            view.layoutIfNeeded()
            restoreChromePlacement()
        }
        // The bar's shape changed since (a page committed during the close): it reflows now.
        ui.barBeside = nil
        updateBarShapeIfNeeded()
        noteDefaultAskInSight()
    }

    /// Reads where the pill rests now by laying the resting chrome out once and the open one
    /// again, in one turn, with nothing shown in between.
    private func measureRestingPill() {
        let ui = sheetUI
        takeOverSheetMotion()
        guard ui.isLaidOutOpen, view.window != nil else { return }
        ui.isMeasuring = true
        // The shape the bar rests in, by the rules without the field (`restingBarBeside`).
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

    /// Places the open sheet for the bounds, the lane and the pill as just laid out. Runs after
    /// every layout pass while the sheet is open (a rotation, a fold, the keyboard).
    func layOutSearchSheet() {
        let ui = sheetUI
        guard ui.isLaidOutOpen, !ui.isMeasuring, !view.bounds.isEmpty else { return }
        if ui.driver.isRunning, ui.driver.target == 0, let size = ui.restMeasuredIn, size != view.bounds.size {
            // Rotated or folded while closing: the pill rests somewhere else now.
            return UIView.performWithoutAnimation {
                measureRestingPill()
                playSheetMotion()
            }
        }
        let open = pillLayoutFrame
        let bounds = view.bounds
        let placement: SheetPlacement
        if chromeOnTop {
            // The card around the field, down to the bottom edge; Cancel beside the field where the
            // row has room for it (the bar's trailing buttons have faded).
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

    /// Places everything for `progress` (0 the resting pill, 1 the open sheet), unless the render
    /// server has the sheet: then a layout pass (the keyboard brings several) changes nothing, and
    /// a new place (a rotation, a fold) makes the rest of the motion again.
    func applyFocusProgress(_ progress: CGFloat) {
        guard sheetUI.isPlaying else { return placeSheet(progress) }
        if sheetPlace != sheetUI.playedPlace { playSheetMotion() }
    }

    /// Transform and alpha only. `moving`: the pill keeps its look of the morph at either end too,
    /// while a motion's ends are read or it stands there for the render server. `sizes` false: the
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
            // The field widens in its row, from the pill between the bar's buttons.
            if buttonBar.superview != nil { buttonBar.alpha = barAlpha }
            // The pill's grabber goes with the capsules: the field it becomes has none.
            pill.grabber.setFade(barAlpha)
        case .sheet:
            guard buttonBar.superview != nil else { return }
            // The bar's buttons ride up with the sheet and fade (Arc Search).
            buttonBar.transform = CGAffineTransform(translationX: 0, y: -ui.travel * p)
            buttonBar.alpha = barAlpha
            pill.grabber.setFade(SearchSheetGeometry.handles(progress: p).bar)
        }
    }

    /// The pill's glass at its size for `progress`, its text and glyphs in place (`setMorphScale`).
    private func applyPillMorphScale(_ progress: CGFloat, moving: Bool) {
        let ui = sheetUI
        let rest = ui.rest ?? ui.open
        let scale = SearchSheetGeometry.scale(open: ui.open, rest: rest, progress: progress)
        // Closing (Go, Cancel): the pill lands as it will rest from the close's first frame.
        pill.setMorphScale(x: scale.width, y: scale.height, restWidth: rest.width, landing: moving || !isEditingAddress)
    }

    /// Whether the bar rests beside the pill (the start screen's shape), by the rules without the
    /// open field: editing never has a bar shape of its own.
    var restingBarBeside: Bool {
        var state = rules.state
        state.isEditing = false
        return !chromeOnTop && ControlRules(state).barBesidePill && buttonBar.superview != nil
    }

    /// The bar's buttons back at their top bar place (the sheet's ride no longer applies).
    private func restoreTopBarButtons() {
        buttonBar.transform = .identity
    }

    // MARK: Dismissing

    /// Whether `point` (in `sheet`'s coordinates) lies over the visible side pane, so `sheet`
    /// lets the touch through to the pane instead of taking it as an outside tap.
    func searchSheetPassesTouchToSidePane(at point: CGPoint) -> Bool {
        // The divider's handle sits outside the pane's view: a touch there goes through too.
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

    /// Focus (Full Keyboard Access, a keyboard's Tab) reached `item`: inside the side pane while
    /// the search sheet is open, the sheet closes, so the control focused there acts with the
    /// sheet gone, as after a touch. Elsewhere nothing happens.
    /// A control acting on VoiceOver's own activation (`plainActivatesWithoutTouch`): inside the
    /// side pane, as focus moving in.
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

    /// Clears any pending side-pane text-input touch state.
    func clearPendingPaneTouch() {
        sheetUI.paneTouchPending = false
        sheetUI.pendingPaneTextInput = nil
    }

    /// A touch began on `view` inside the visible side pane while the search sheet may be open.
    /// Non-text touches close the sheet at once so pane controls checking `isEditingAddress` can
    /// act in the same tap; touches on an editable text input wait for lift so that input can take
    /// first responder without dropping the keyboard.
    func paneTouchDidBegin(on view: UIView?) {
        guard isEditingAddress else { return }
        if let input = SidePaneTouchWatcher.editableTextInput(for: view) {
            sheetUI.paneTouchPending = true
            sheetUI.pendingPaneTextInput = input
        } else {
            dismissSearchSheet(.messages)
        }
    }

    /// A tracked touch on a side-pane text input cancelled or reset without lifting.
    func paneTouchDidCancel() {
        clearPendingPaneTouch()
    }

    /// A tracked touch on a side-pane text input lifted. If the sheet is still open (the input did
    /// not take focus), close it now; if editing already ended, record `.messages` only when the
    /// remembered text input holds first responder.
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

    /// The sheet was asked to close without going anywhere.
    func dismissSearchSheet(_ how: SearchSheet.Dismissal) {
        guard isEditingAddress else { return }
        // A tap on a new tab whose sheet is still to come asks for the sheet.
        if how == .outside, bringSheetNow() { return }
        // Any explicit dismissal consumes a pending pane touch so its lift cannot emit a second
        // signpost for the same close.
        clearPendingPaneTouch()
        recordSearchSheetDismissal(how)
        // Only the field closes: a New Tab stays on its start screen, untouched or not (owner,
        // 2026-11-30, "It stays"; until then an untouched New Tab went back to its page).
        endEditing()
    }

    /// Emits the search-sheet dismissal signpost once for `how`.
    private func recordSearchSheetDismissal(_ how: SearchSheet.Dismissal) {
        #if DEBUG
        sheetUI.debugLastDismissal = how
        #endif
        Signposts.signposter.emitEvent(Signposts.searchSheetDismiss, "\(how.rawValue, privacy: .public)")
    }

    /// A finger on the sheet: the progress follows it down, and the release collapses the sheet
    /// or springs it back, with the finger's speed.
    func searchSheetPanned(_ pan: UIPanGestureRecognizer) {
        let ui = sheetUI
        let signposter = Signposts.signposter
        switch pan.state {
        case .began:
            guard isEditingAddress, ui.style == .sheet else { return }
            // Take the sheet from where it is on screen.
            takeOverSheetMotion()
            ui.driver.stop()
            // The end of a crossfaded open (Reduce Motion) is not the finger's.
            ui.crossfades += 1
            if let interval = ui.morphInterval {
                signposter.endInterval(Signposts.searchSheetMorph, interval, "grabbed")
                ui.morphInterval = nil
            }
            measureRestingPill()
            pill.borderLeaves(from: ui.driver.value, held: true)
            // Whole before the finger uncovers any of it.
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
                // No haptic: the sheet's own motion says it collapsed.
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

    /// What sits at the field's trailing end now: Copy on the page's own address, the empty
    /// field's options (dictation, Browse for Me), or Clear while typing.
    func updateFieldAccessory() {
        let text = pill.textField.text ?? ""
        let untouched = isEditingAddress && focusUI.intent == .pageAddress && !text.isEmpty
            && text == focusUI.openedAddress
        // VoiceOver reads the address as the field's value, then what typing does.
        pill.textField.accessibilityHint = !untouched ? nil : focusUI.selectsAllOnOpen
            ? String(localized: "Type to search or go to another address; edit to change this one")
            : String(localized: "Edit to change this page's address")
        guard isEditingAddress else { return pill.setAccessory(.none) }
        if untouched { return pill.setAccessory(.copy) }
        let dictation = focusUI.dictation
        let browse = session.summaries.isAvailable
        if !browse { focusUI.browseArmed = false }
        // Listening: both options keep their places whatever was heard so far, the microphone in
        // its listening look, and Browse for Me still arms and disarms.
        if dictation.isListening {
            return pill.setAccessory(.options(mic: .listening, browse: browse, armed: focusUI.browseArmed))
        }
        // Armed, Browse for Me stays in the field while typing, so what Return does is in sight.
        guard text.isEmpty || focusUI.browseArmed else { return pill.setAccessory(.clear) }
        let mic = dictation.isAvailable && text.isEmpty && !focusUI.microphoneWaits
        guard mic || browse else { return pill.setAccessory(.none) }
        pill.setAccessory(.options(mic: mic ? .resting : nil, browse: browse, armed: focusUI.browseArmed))
    }

    /// The field's microphone: wires it once and finds out whether dictation can run here.
    func prepareDictation() {
        let dictation = focusUI.dictation
        dictation.onChange = { [weak self] in
            guard let self else { return }
            if focusUI.dictation.isListening { bringSheetNow() }
            updateFieldAccessory()
            // The field is in use: the default-browser ask gives way, as to typing.
            if focusUI.dictation.isListening { dropDefaultAskRow() }
        }
        dictation.onAvailable = { [weak self] in
            // Closed: the next opening shows it from its first frame.
            guard let self, isEditingAddress else { return }
            focusUI.microphoneWaits = true
            showWaitingMicrophone()
        }
        dictation.onText = { [weak self] text in
            guard let self, self.isEditingAddress else { return }
            self.pill.textField.text = text
            self.queryChanged()
        }
        // The user's own tap: it is always answered.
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
        // Locked, or Plain left: Plain may play audio in the background, and must not listen there.
        NotificationCenter.default.addObserver(
            self, selector: #selector(dictationSceneDidEnterBackground(_:)), name: UIScene.didEnterBackgroundNotification, object: nil
        )
        dictation.onAllowed = { [weak self] in self?.reopenFieldForDictation() }
        #if DEBUG
        if dictation.script != nil { scriptDictationPermissions() }
        #endif
        dictation.prepare()
    }

    /// The microphone fades into the empty field once nothing moves it: the sheet's own motion, a
    /// finger, a rotation or a fold. Called as each of them ends. The field keeps its size: its
    /// options are the text's own business within it.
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

    /// VoiceOver hears the end: the microphone it stood on may be gone.
    private static func sayDictationStopped() {
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Dictation stopped"))
    }

    /// The user allowed it in the system's question: a field that closed under it opens again,
    /// empty as it was. Where it can't (another window is in front, the switcher or a sheet is up),
    /// there is nothing to dictate into.
    func reopenFieldForDictation() {
        guard view.window?.windowScene?.activationState == .foregroundActive else { return focusUI.dictation.stop() }
        guard !isEditingAddress else { return }
        if !isShowingGallery, presentedViewController == nil { beginAddressEditing(text: "") }
        if !isEditingAddress { focusUI.dictation.stop() }
    }

    #if DEBUG
    /// With `-PlainTestDictation` iOS allows everything `-PlainSystemAccess` doesn't take away;
    /// `-PlainTestDictationAsks` keeps the system's own questions,
    /// and closes the field under them, as was seen on a phone (a simulator leaves it open).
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
        // The haptic is the button's own, with its circle (`OnCircle`).
        let listened = dictation.isListening
        dictation.toggle()
        if listened, !dictation.isListening { Self.sayDictationStopped() }
    }

    /// Browse for Me in the empty field: armed, Return browses for what is typed instead of
    /// searching; a second tap takes it back.
    func toggleBrowseArmed() {
        focusUI.browseArmed.toggle()
        // Armed, Return browses: no completion may say otherwise.
        if focusUI.browseArmed { focusUI.completion?.reset() }
        let option = focusUI.browseArmed ? "browseArm" : "browseDisarm"
        Signposts.signposter.emitEvent(Signposts.fieldOption, "\(option, privacy: .public)")
        updateFieldAccessory()
    }
}
#endif
