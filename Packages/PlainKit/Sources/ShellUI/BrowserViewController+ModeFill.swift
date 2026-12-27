#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import os
import PerfSignposts
import UIKit

/// A change of mode as ink over the whole window (`InkFillView`; docs/decisions.md, "Private pours in as
/// ink").
final class ModeFillUIState {
    fileprivate(set) var ink: InkFillView?
    /// The change under way is ink's: nothing under it fades, the bars and the lists change at once.
    fileprivate(set) var fills = false
    /// The search field opens with the change under way.
    fileprivate(set) var fieldFollows = false
    /// The clock keeps its color until the surface passes it.
    fileprivate(set) var holdsClock = false
    /// Drawn over the system's own choice, which reads the color behind the clock and takes it off
    /// the screen to change it. On the wide screen's band it stays as long as private does.
    fileprivate(set) var clockStyle: UIStatusBarStyle?
    /// The ink, felt.
    let haptics = InkHaptics()
    /// The picture on screen is a private page's.
    var picturesPrivate = false
    /// Bumped by every change, so a step of an earlier one does nothing.
    fileprivate(set) var generation = 0
    fileprivate var interval: OSSignpostIntervalState?
}

/// The screen a change of mode leaves.
enum ModeCover {
    /// The whole window, for ink that is on its way already and turns round.
    case window(UIView)
    /// The ink has it, and has started.
    case ink
    /// The page area, in the browser's view already, for the crossfade.
    case page(UIView)
}

extension BrowserViewController {
    // MARK: Before the change

    /// The screen as it is now, before a change of mode, and how the change will go: as ink over the whole
    /// window, or as the crossfade of the page area where nothing pours (Reduce Motion, Low Power Mode, a
    /// hot phone, the GPU's part not ready). Pictures of the render server's (`afterScreenUpdates: false`):
    /// nothing is drawn on the main thread. Nil where nothing is seen to change: before the launch is done,
    /// off screen, under the switcher, whose own motion takes the screen, and under the private shield.
    /// `fieldFollows`: the search field opens with it, and rises in the new mode.
    func beginModeChange(fieldFollows: Bool) -> ModeCover? {
        modeFillUI.generation += 1
        modeFillUI.fieldFollows = fieldFollows || isEditingAddress
        modeFillUI.fills = false
        // The clock of a wide band this window has no more.
        if modeFillUI.ink == nil, duo.topGeometry == nil { setClock(nil) }
        // Into locked private nothing pours: unlocking has its own motion.
        let locked = !showsPrivateMode && privateLock.isLocked
        guard tabsUI.isLaunchDone, let window = view.window, !isShowingGallery, !panes.view.isHidden, !isUnderPrivateShield, !locked else {
            endModeFill()
            return nil
        }
        if let picture = inkPicture(in: window) {
            // Before anything of the new mode asks for its own.
            modeFillUI.holdsClock = true
            return startInk(picture, toPrivate: !showsPrivateMode) ? .ink : .window(picture)
        }
        endModeFill()
        guard let cover = panes.view.snapshotView(afterScreenUpdates: false) else { return nil }
        cover.bounds = panes.view.bounds
        cover.center = panes.view.center
        cover.transform = panes.view.transform
        cover.isUserInteractionEnabled = false
        cover.tag = Self.modeCoverTag
        cover.accessibilityElementsHidden = true
        view.insertSubview(cover, aboveSubview: panes.view)
        return .page(cover)
    }

    /// The window as it is, without the ink that may be over it and without what is presented (a sheet or a
    /// menu on its way out stays over the ink and goes by itself). Nil where nothing pours.
    private func inkPicture(in window: UIWindow) -> UIView? {
        guard Motion.playsPaper else { return nil }
        guard InkFillView.isReady else {
            InkFillView.warm(now: true)
            return nil
        }
        let parts = windowParts(of: window)
        // Each picture waits for the render server, 6 ms on the test iPhone: one for all, where nothing is left out.
        if parts.count == window.subviews.count {
            guard let whole = window.snapshotView(afterScreenUpdates: false) else { return nil }
            modeFillUI.fills = true
            return whole
        }
        let picture = UIView(frame: window.bounds)
        for part in parts where !part.isHidden && part.alpha > 0 {
            guard let copy = part.snapshotView(afterScreenUpdates: false) else { return nil }
            copy.frame = part.frame
            picture.addSubview(copy)
        }
        modeFillUI.fills = true
        return picture
    }

    /// What the window holds up to the browser's own part, bottom to top.
    private func windowParts(of window: UIWindow) -> [UIView] {
        window.subviews.prefix { $0 !== modeFillUI.ink } .filter { view.isDescendant(of: $0) || !(isPresentation($0) || isMenu($0)) }
    }

    /// The menu the change was chosen from. It closes over the ink by itself: pictured, it stood still with
    /// its dimmed page until the surface had passed it. The system gives no other sign of it than its name;
    /// one it does not have any more is pictured again.
    private func isMenu(_ part: UIView) -> Bool {
        String(describing: type(of: part)).contains("ContextMenu")
    }

    private func isPresentation(_ part: UIView) -> Bool {
        guard let presented = (navigationController ?? self).presentedViewController?.viewIfLoaded else { return false }
        return presented.isDescendant(of: part)
    }

    /// The ink is on the screen before the tap's work, which takes some 60 ms: a pour rises, a drain's picture
    /// dims. Nothing under it is seen until `showUnderInk`. False: ink is on its way, and turns round with
    /// the new screen; or leaving locks private, and there is no picture to dim: only ink, which would stand
    /// black until the new screen is there.
    private func startInk(_ picture: UIView, toPrivate: Bool) -> Bool {
        guard modeFillUI.ink?.superview == nil, toPrivate || !privateLock.closes(leaving: self) else { return false }
        pour(picture: picture, toPrivate: toPrivate, holds: true)
        CATransaction.flush()
        return true
    }

    /// The new mode is there. `locks`: nothing of the page left is in a picture.
    private func showUnderInk(toPrivate: Bool, locks: Bool) {
        // Taken off since: the change is over.
        guard let ink = modeFillUI.ink, !isUnderPrivateShield else { return endModeFill() }
        holdClock(toPrivate: toPrivate)
        ink.screenIsReady(ground: toPrivate ? pageGround() : nil, keepsPicture: !locks)
        // One not laid out yet has no start: it turns the clock as it gets one.
        if toPrivate, ink.isUnderWay { turnClock(with: ink) }
    }

    // MARK: The change

    /// The new mode is on screen under `cover`.
    func endModeChange(_ cover: ModeCover) {
        defer { modeFillUI.fills = false }
        // Leaving locks private: the page is gone with the tap, and nothing of it is in a picture.
        let locks = !showsPrivateMode && privateLock.closesOnLeaving
        if locks { endTabListCrossfades() }
        modeFillUI.picturesPrivate = !showsPrivateMode && !locks
        switch cover {
        case let .page(page): crossfadeMode(from: locks ? privateGround(for: page) : page)
        case let .window(picture): pour(picture: locks ? nil : picture, toPrivate: showsPrivateMode)
        case .ink: showUnderInk(toPrivate: showsPrivateMode, locks: locks)
        }
    }

    /// The switcher turns to its other side: `change` puts the other list on screen, under the ink. False:
    /// nothing pours, nothing was changed, and the caller fades.
    func galleryPours(toPrivate: Bool, _ change: () -> Void) -> Bool {
        guard isShowingGallery, !isUnderPrivateShield, let window = view.window, let picture = inkPicture(in: window) else {
            // Leaving locks private: its cards go with the tap, in no crossfade either.
            guard !toPrivate, privateLock.closesOnLeaving else { return false }
            UIView.performWithoutAnimation(change)
            Haptic.selection.play(in: view)
            return true
        }
        defer { modeFillUI.fills = false }
        modeFillUI.generation += 1
        modeFillUI.fieldFollows = false
        // The cards take half the time of a page: the ink waits for them (`startInk`), and no frame is late.
        UIView.performWithoutAnimation(change)
        let locks = !toPrivate && privateLock.closesOnLeaving
        modeFillUI.picturesPrivate = !toPrivate && !locks
        pour(picture: locks ? nil : picture, toPrivate: toPrivate)
        return true
    }

    /// The ink over the window, from its foot or from where it stands.
    /// `holds`: the new mode is not under it yet (`startInk`).
    private func pour(picture: UIView?, toPrivate: Bool, holds: Bool = false) {
        guard !isUnderPrivateShield, let window = view.window else { return endModeFill() }
        modeFillUI.haptics.cancel()
        let ink: InkFillView
        if let running = modeFillUI.ink, running.superview === window {
            ink = running
        } else {
            endModeFill(isReplaced: true)
            guard let made = InkFillView(
                frame: window.bounds, toPrivate: toPrivate, scale: traitCollection.displayScale,
                mirrored: view.effectiveUserInterfaceLayoutDirection == .rightToLeft
            ) else { return endModeFill() }
            ink = made
            // Over all of the browser, the system's bar beside it too; under what is presented and an open menu.
            if let top = windowParts(of: window).last { window.insertSubview(ink, aboveSubview: top) } else { window.addSubview(ink) }
            modeFillUI.ink = ink
            modeFillUI.interval = Signposts.signposter.beginInterval(Signposts.privateModeSwitch, "\(toPrivate ? "in" : "out", privacy: .public)")
        }
        if !holds { holdClock(toPrivate: toPrivate) }
        // A key command is felt nowhere, and is over when the motion starts.
        let isFelt = !Haptic.isSuppressed
        let plays = ink.play(toPrivate: toPrivate, picture: picture, ground: toPrivate && !holds ? pageGround() : nil, holds: holds, started: { [weak self, weak ink] in
            guard let self, let ink, modeFillUI.ink === ink else { return }
            if isFelt { modeFillUI.haptics.play(with: ink, in: view) }
            // Which color it turns to is known with the new screen.
            if !ink.holds { turnClock(with: ink) }
        }, finished: { [weak self, weak ink] in
            guard let self, let ink, modeFillUI.ink === ink else { return }
            endModeFill()
            modeFillUI.picturesPrivate = false
        })
        // Turned back before it was drawn: it is over already.
        guard plays else {
            modeFillUI.picturesPrivate = false
            return endModeFill()
        }
    }

    /// Ink on the pages a pour comes to, or on the switcher's cards, under the bars and the search sheet. Nil
    /// where the ground is private's own black: the start screen.
    private func pageGround() -> UIView? {
        // By the tab: the start screen itself may still be on its way out.
        let showsStart = currentTab.map { session.tabs.isEmpty($0.id) } ?? true
        guard isShowingGallery || !showsStart || isSplit else { return nil }
        let ground = UIView(frame: panes.view.bounds)
        ground.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        ground.isUserInteractionEnabled = false
        ground.accessibilityElementsHidden = true
        ground.backgroundColor = Palette.coal
        if isShowingGallery, let gallery = tabsUI.gallery { gallery.coverCards(with: ground) } else { panes.view.addSubview(ground) }
        return ground
    }

    /// Bare private ground in the place of the page area's picture, for the crossfade.
    private func privateGround(for page: UIView) -> UIView {
        let ground = UIView()
        ground.bounds = page.bounds
        ground.center = page.center
        ground.transform = page.transform
        ground.tag = page.tag
        ground.isUserInteractionEnabled = false
        ground.accessibilityElementsHidden = true
        ground.overrideUserInterfaceStyle = .dark
        ground.backgroundColor = Paper.privateBackground
        page.superview?.insertSubview(ground, aboveSubview: page)
        page.removeFromSuperview()
        return ground
    }

    /// The change is over before its time: nothing of it is still to come, and no picture is left.
    func forgetModeChange() {
        modeFillUI.generation += 1
        modeFillUI.picturesPrivate = false
    }

    /// Reduce Motion: no figure, and the one tap that says the mode changed, halfway through the
    /// crossfade.
    func tickModeCrossfade() {
        guard Motion.prefersCrossfade, !Haptic.isSuppressed else { return }
        let generation = modeFillUI.generation
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Motion.modeChangeDuration / 2))
            guard let self, modeFillUI.generation == generation, !isUnderPrivateShield else { return }
            Haptic.selection.play(in: view)
        }
    }

    // MARK: The clock

    /// The clock turns once at most, whole, as the surface passes it. What it turns to is said outright: the
    /// system reads the color behind the clock and would follow the ink itself, there and back.
    private func holdClock(toPrivate: Bool) {
        // Not over the switcher: its ground says it, and the system follows.
        guard !isShowingGallery else { return modeFillUI.holdsClock = false }
        modeFillUI.holdsClock = true
        guard modeFillUI.clockStyle == nil else { return }
        if duo.topGeometry != nil {
            // As it already looks: a clock still on the system's own choice (private entered under the
            // lock) faded out and in at the band's step.
            setClock(bandClock(inPrivate: !toPrivate))
        } else if !toPrivate {
            // The private start screen's is light until the surface passes. Over a page nobody knows
            // which it is, and the ink is behind it at once: the new one's from the first frame.
            setClock(tabsUI.prefersLightStatusBar ? .lightContent : clockAfterChange())
        }
    }

    private func turnClock(with ink: InkFillView) {
        guard modeFillUI.holdsClock else { return }
        let generation = modeFillUI.generation
        guard let time = ink.time(passing: clockMiddle(in: ink)) else { return settleModeClock() }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, time - CACurrentMediaTime())), tolerance: .zero)
            guard let self, modeFillUI.generation == generation else { return }
            #if DEBUG
            Self.clockLogger.log("clock turned \((CACurrentMediaTime() - time) * 1000, format: .fixed(precision: 1), privacy: .public) ms after the surface")
            #endif
            settleModeClock()
        }
    }

    #if DEBUG
    private static let clockLogger = Logger(subsystem: Signposts.subsystem, category: "ink")
    #endif

    /// The middle of the clock, down the ink: in its corner of the wide band (the band's own middle is lower,
    /// between its rows), else of the status bar.
    func clockMiddle(in ink: InkFillView) -> CGFloat {
        guard let top = duo.topGeometry else { return view.safeAreaInsets.top / 2 }
        if let corner = top.corner { return ink.convert(CGPoint(x: 0, y: corner.midY), from: view).y }
        return ink.convert(CGPoint(x: 0, y: duo.top.band.bounds.midY), from: duo.top.band).y
    }

    private func settleModeClock() {
        guard modeFillUI.holdsClock else { return }
        modeFillUI.holdsClock = false
        // In one step with what is behind it: a fade took it off the screen on the way.
        updateStatusBarForStart()
        setClock(duo.topGeometry == nil ? clockAfterChange() : bandClock(inPrivate: showsPrivateMode))
    }

    /// The clock that reads on the live screen, off the wide band; nil beside a bar of its own, which the
    /// system reads.
    private func clockAfterChange() -> UIStatusBarStyle? {
        guard !usesVerticalBar else { return nil }
        if !tabsUI.start.isHidden { return bandClock(inPrivate: tabsUI.start.isPrivate) }
        let ground = currentTab.flatMap { session.pool.webView(for: $0) }?.underPageBackgroundColor ?? Palette.background
        var white: CGFloat = 0
        guard ground.resolvedColor(with: traitCollection).getWhite(&white, alpha: nil) else { return nil }
        return white < 0.5 ? .lightContent : .darkContent
    }

    /// The clock on the wide screen's band.
    private func bandClock(inPrivate isPrivate: Bool) -> UIStatusBarStyle {
        isPrivate || traitCollection.userInterfaceStyle == .dark ? .lightContent : .darkContent
    }

    /// `style` over the system's own choice; nil leaves it to the system again.
    func setClock(_ style: UIStatusBarStyle?) {
        guard modeFillUI.clockStyle != style else { return }
        modeFillUI.clockStyle = style
        setNeedsStatusBarAppearanceUpdate()
    }

    // MARK: The end

    /// The ink ends now, with its picture; what is under it is already the new mode.
    /// `isReplaced`: another takes over from it, and the clock keeps its color until that one's surface.
    func endModeFill(isReplaced: Bool = false) {
        let heldClock = modeFillUI.holdsClock
        modeFillUI.holdsClock = isReplaced && heldClock
        // The band stays dark while private does: left to the system there, the clock went black and
        // out before it came back light. Said again here: ink dropped before its surface reached the
        // band still has the clock of the mode left.
        if !isReplaced { setClock(showsPrivateMode && duo.topGeometry != nil ? .lightContent : nil) }
        let ink = modeFillUI.ink
        modeFillUI.ink = nil
        modeFillUI.haptics.cancel()
        ink?.removeFromSuperview()
        if !isReplaced {
            tabsUI.start.isBare = false
            modeFillUI.picturesPrivate = false
        }
        if !isReplaced, heldClock || ink != nil { updateStatusBarForStart() }
        guard let ink else { return }
        if let interval = modeFillUI.interval {
            modeFillUI.interval = nil
            Signposts.signposter.endInterval(Signposts.privateModeSwitch, interval, "\(ink.drawn, privacy: .public)")
        }
    }
}
#endif
