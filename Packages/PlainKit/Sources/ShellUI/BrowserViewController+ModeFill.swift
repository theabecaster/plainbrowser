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
    /// Nothing under the ink fades: the bars and the lists change at once.
    fileprivate(set) var fills = false
    fileprivate(set) var fieldFollows = false
    fileprivate(set) var holdsClock = false
    /// Drawn over the system's own choice, which reads the color behind the clock and takes it off the screen to
    /// change it.
    fileprivate(set) var clockStyle: UIStatusBarStyle?
    let haptics = InkHaptics()
    var picturesPrivate = false
    /// Bumped by every change, so a step of an earlier one does nothing.
    fileprivate(set) var generation = 0
    fileprivate var interval: OSSignpostIntervalState?
}

enum ModeCover {
    /// For ink that is on its way already and turns round.
    case window(UIView)
    case ink
    /// For the crossfade; in the browser's view already.
    case page(UIView)
}

extension BrowserViewController {
    // MARK: Before the change

    /// The screen before a change of mode: ink over the whole window, or a crossfade of the page area where nothing
    /// pours (Reduce Motion, Low Power Mode, a hot phone, the GPU's part not ready). The pictures are the render
    /// server's: nothing is drawn on the main thread. Nil where no change is seen (before the launch is done, off
    /// screen, under the switcher or the private shield).
    func beginModeChange(fieldFollows: Bool) -> ModeCover? {
        modeFillUI.generation += 1
        modeFillUI.fieldFollows = fieldFollows || isEditingAddress
        modeFillUI.fills = false
        if modeFillUI.ink == nil, duo.topGeometry == nil { setClock(nil) }
        // Unlocking has its own motion.
        let locked = !showsPrivateMode && privateLock.isLocked
        guard tabsUI.isLaunchDone, let window = view.window, !isShowingGallery, !panes.view.isHidden, !isUnderPrivateShield, !locked else {
            endModeFill()
            return nil
        }
        if let picture = inkPicture(in: window) {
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

    /// Without the ink that may be over the window and without what is presented. Nil where nothing pours.
    private func inkPicture(in window: UIWindow) -> UIView? {
        guard Motion.playsPaper else { return nil }
        guard InkFillView.isReady else {
            InkFillView.warm(now: true)
            return nil
        }
        let parts = windowParts(of: window)
        // Each picture waits for the render server, about 6 ms: one for all, where nothing is left out.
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

    /// Up to the browser's own part, bottom to top.
    private func windowParts(of window: UIWindow) -> [UIView] {
        window.subviews.prefix { $0 !== modeFillUI.ink } .filter { view.isDescendant(of: $0) || !(isPresentation($0) || isMenu($0)) }
    }

    /// The menu the change was chosen from closes over the ink by itself: pictured, it would stand still until the
    /// surface had passed it. The system gives no other sign of it than its name; without that it is pictured.
    private func isMenu(_ part: UIView) -> Bool {
        String(describing: type(of: part)).contains("ContextMenu")
    }

    private func isPresentation(_ part: UIView) -> Bool {
        guard let presented = (navigationController ?? self).presentedViewController?.viewIfLoaded else { return false }
        return presented.isDescendant(of: part)
    }

    /// Puts the ink on the screen before the tap's work, which takes some 60 ms. Nothing under it is seen until
    /// `showUnderInk`. False: ink is on its way already and turns round, or leaving locks private and there is no
    /// picture to dim.
    private func startInk(_ picture: UIView, toPrivate: Bool) -> Bool {
        guard modeFillUI.ink?.superview == nil, toPrivate || !privateLock.closes(leaving: self) else { return false }
        pour(picture: picture, toPrivate: toPrivate, holds: true)
        CATransaction.flush()
        return true
    }

    /// `locks`: nothing of the page left is in a picture.
    private func showUnderInk(toPrivate: Bool, locks: Bool) {
        guard let ink = modeFillUI.ink, !isUnderPrivateShield else { return endModeFill() }
        holdClock(toPrivate: toPrivate)
        ink.screenIsReady(ground: toPrivate ? pageGround() : nil, keepsPicture: !locks)
        // One not laid out yet has no start: it turns the clock as it gets one.
        if toPrivate, ink.isUnderWay { turnClock(with: ink) }
    }

    // MARK: The change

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

    /// `change` puts the switcher's other list on screen, under the ink. False: nothing was changed, and the caller
    /// fades.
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
        UIView.performWithoutAnimation(change)
        let locks = !toPrivate && privateLock.closesOnLeaving
        modeFillUI.picturesPrivate = !toPrivate && !locks
        pour(picture: locks ? nil : picture, toPrivate: toPrivate)
        return true
    }

    /// `holds`: the new mode is not under the ink yet (`startInk`).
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
        let isFelt = !Haptic.isSuppressed
        let plays = ink.play(toPrivate: toPrivate, picture: picture, ground: toPrivate && !holds ? pageGround() : nil, holds: holds, started: { [weak self, weak ink] in
            guard let self, let ink, modeFillUI.ink === ink else { return }
            if isFelt { modeFillUI.haptics.play(with: ink, in: view) }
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

    /// Under the bars and the search sheet. Nil where the ground is private's own black: the start screen.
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

    func forgetModeChange() {
        modeFillUI.generation += 1
        modeFillUI.picturesPrivate = false
    }

    /// Reduce Motion: the one tap that says the mode changed, halfway through the crossfade.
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

    /// The clock turns once at most, as the surface passes it. What it turns to is said outright: the system would
    /// follow the ink itself, there and back.
    private func holdClock(toPrivate: Bool) {
        // Not over the switcher: its ground says it, and the system follows.
        guard !isShowingGallery else { return modeFillUI.holdsClock = false }
        modeFillUI.holdsClock = true
        guard modeFillUI.clockStyle == nil else { return }
        if duo.topGeometry != nil {
            setClock(bandClock(inPrivate: !toPrivate))
        } else if !toPrivate {
            // Over a page nobody knows the color behind the clock, and the ink is there at once: the new mode's from
            // the first frame.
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

    /// In its corner of the wide band (the band's own middle is lower), else of the status bar.
    func clockMiddle(in ink: InkFillView) -> CGFloat {
        guard let top = duo.topGeometry else { return view.safeAreaInsets.top / 2 }
        if let corner = top.corner { return ink.convert(CGPoint(x: 0, y: corner.midY), from: view).y }
        return ink.convert(CGPoint(x: 0, y: duo.top.band.bounds.midY), from: duo.top.band).y
    }

    private func settleModeClock() {
        guard modeFillUI.holdsClock else { return }
        modeFillUI.holdsClock = false
        // In one step with what is behind it: a fade takes it off the screen on the way.
        updateStatusBarForStart()
        setClock(duo.topGeometry == nil ? clockAfterChange() : bandClock(inPrivate: showsPrivateMode))
    }

    /// Off the wide band; nil beside a bar of its own, which the system reads.
    private func clockAfterChange() -> UIStatusBarStyle? {
        guard !usesVerticalBar else { return nil }
        if !tabsUI.start.isHidden { return bandClock(inPrivate: tabsUI.start.isPrivate) }
        let ground = currentTab.flatMap { session.pool.webView(for: $0) }?.underPageBackgroundColor ?? Palette.background
        var white: CGFloat = 0
        guard ground.resolvedColor(with: traitCollection).getWhite(&white, alpha: nil) else { return nil }
        return white < 0.5 ? .lightContent : .darkContent
    }

    private func bandClock(inPrivate isPrivate: Bool) -> UIStatusBarStyle {
        isPrivate || traitCollection.userInterfaceStyle == .dark ? .lightContent : .darkContent
    }

    /// Nil leaves the clock to the system again.
    func setClock(_ style: UIStatusBarStyle?) {
        guard modeFillUI.clockStyle != style else { return }
        modeFillUI.clockStyle = style
        setNeedsStatusBarAppearanceUpdate()
    }

    // MARK: The end

    /// `isReplaced`: another takes over, and the clock keeps its color until that one's surface.
    func endModeFill(isReplaced: Bool = false) {
        let heldClock = modeFillUI.holdsClock
        modeFillUI.holdsClock = isReplaced && heldClock
        // The band stays dark while private does: left to the system there, the clock goes black before it comes
        // back light.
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
