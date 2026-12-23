#if canImport(UIKit)
import DesignSystem
import os
import PerfSignposts
import UIKit

/// A change of mode moving as paper (`PaperFold`; docs/decisions.md, "Private folds").
final class ModeFoldUIState {
    fileprivate(set) var fold: PaperFold?
    /// The change under way moves as paper: nothing of the bars fades with it.
    fileprivate(set) var folds = false
    /// The mode is on its way into the bars: they keep the colours and the address of the mode left
    /// until the page's edge passes them, then change in one step (`settleModeChrome`).
    fileprivate(set) var holdsChrome = false
    /// The clock keeps its color until the edge passes it.
    fileprivate(set) var holdsClock = false
    /// Drawn over the system's own choice, which reads the color behind the clock and takes it off
    /// the screen to change it. On the wide screen's band it stays as long as private does.
    fileprivate(set) var clockStyle: UIStatusBarStyle?
    /// The new page's address, for the pill as it changes mode.
    fileprivate var address: (url: URL?, notSecure: Bool)?
    /// What the bars show until the edge passes them: the tab row left, over the live one, and the
    /// page's top under the band's glass. They go in the bars' one step.
    fileprivate(set) var held: [UIView] = []
    fileprivate var covered: [UIView] = []
    /// The fold, felt.
    let haptics = PaperHaptics()
    /// The picture on screen is a private page's.
    var picturesPrivate = false
    /// Bumped by every change, so a step of an earlier one does nothing.
    fileprivate(set) var generation = 0
    fileprivate var interval: OSSignpostIntervalState?
}

extension BrowserViewController {
    /// Called as a mode change starts, with its page's picture: whether the page will fold. The
    /// field opening with the change (`fieldFollows`) rises from the pill in the new mode, so the
    /// bars change with the first frame then.
    func prepareModeFold(cover: UIView?, fieldFollows: Bool) {
        // The step still to come was the change before this one's.
        modeFoldUI.generation += 1
        modeFoldUI.address = nil
        modeFoldUI.folds = cover != nil && Motion.playsPaper
        modeFoldUI.holdsChrome = modeFoldUI.folds && !fieldFollows && !isEditingAddress
        modeFoldUI.holdsClock = false
        if cover == nil { endModeFold() }
        guard modeFoldUI.holdsChrome else { return dropHeldBars() }
        // Turned back before the edge reached the bars: they still show this mode's pictures.
        guard modeFoldUI.held.isEmpty else { return }
        for list in [duo.strip?.view, duo.sidebar?.view].compactMap({ $0 }) where !list.isHidden && list.alpha > 0 {
            guard let host = list.superview, let picture = list.snapshotView(afterScreenUpdates: false) else { continue }
            hold(picture, of: list.frame, in: host, over: list)
            // Out of sight, and still the one that is touched and read aloud.
            list.layer.mask = CALayer()
            modeFoldUI.covered.append(list)
        }
        let top = pageUnderBand
        if top > 0 {
            let area = CGRect(x: 0, y: 0, width: panes.view.bounds.width, height: top)
            if let picture = panes.view.resizableSnapshotView(from: area, afterScreenUpdates: false, withCapInsets: .zero) {
                hold(picture, of: panes.view.convert(area, to: view), in: view, over: panes.view)
            }
        }
    }

    private func hold(_ picture: UIView, of frame: CGRect, in host: UIView, over sibling: UIView) {
        picture.frame = frame
        picture.isUserInteractionEnabled = false
        picture.accessibilityElementsHidden = true
        host.insertSubview(picture, aboveSubview: sibling)
        modeFoldUI.held.append(picture)
    }

    private func dropHeldBars() {
        for list in modeFoldUI.covered { list.layer.mask = nil }
        for picture in modeFoldUI.held { picture.removeFromSuperview() }
        modeFoldUI.covered = []
        modeFoldUI.held = []
    }

    /// How much of the page area's top lies under the wide screen's band.
    private var pageUnderBand: CGFloat {
        guard duo.topGeometry != nil else { return 0 }
        let band = duo.top.band
        return max(0, band.convert(band.glass.frame, to: panes.view).maxY)
    }

    /// What stands for the page left while the mode changes. Leaving locks private: the page is gone
    /// with the tap, and bare private ground takes its picture's place. With the lock off it is only
    /// the page the user was looking at, and its picture stays until it is covered.
    func pictureLeft(_ cover: UIView) -> UIView {
        modeFoldUI.picturesPrivate = !showsPrivateMode
        guard modeFoldUI.picturesPrivate, privateLock.closesOnLeaving else { return cover }
        modeFoldUI.picturesPrivate = false
        // Its address too: an empty private tab's pill, until the edge brings the next page's.
        // Whole, Reload with it.
        if modeFoldUI.holdsChrome { UIView.performWithoutAnimation { pill.display(url: nil) } }
        // And its tabs' titles: the new mode's row shows at once, folding or crossfading.
        dropHeldBars()
        endTabListCrossfades()
        let ground = UIView()
        ground.bounds = cover.bounds
        ground.center = cover.center
        ground.transform = cover.transform
        ground.tag = cover.tag
        ground.isUserInteractionEnabled = false
        ground.accessibilityElementsHidden = true
        ground.overrideUserInterfaceStyle = .dark
        ground.backgroundColor = Paper.privateBackground
        cover.superview?.insertSubview(ground, aboveSubview: cover)
        cover.removeFromSuperview()
        return ground
    }

    /// The tab row and the sidebar change to the new mode's tabs at once.
    func endTabListCrossfades() {
        for list in [duo.strip?.view, duo.sidebar?.view] { list?.layer.endTransitions() }
    }

    /// The change is over before its time: nothing of it is still to come, and no picture is left.
    func forgetModeChange() {
        modeFoldUI.generation += 1
        modeFoldUI.picturesPrivate = false
    }

    /// The new mode is on screen under `cover`: the page folds away to show it, or back over it.
    /// False: it crossfades (the page area took another size with the mode, too). A second change
    /// takes over from where the first one is; its own pictures replace the first one's, so there
    /// are never two pages in the air.
    func playModeFold(_ cover: UIView) -> Bool {
        defer { modeFoldUI.folds = false }
        guard modeFoldUI.folds, !isUnderPrivateShield, cover.superview != nil, cover.frame == panes.view.frame else {
            endModeFold()
            settleModeChrome()
            return false
        }
        let toPrivate = showsPrivateMode
        let share = modeFoldUI.fold?.shareOnScreen
        endModeFold(isReplaced: true)
        let fold = PaperFold(
            picture: cover, toPrivate: toPrivate, mirrored: view.effectiveUserInterfaceLayoutDirection == .rightToLeft,
            under: pageUnderBand
        )
        view.insertSubview(fold, aboveSubview: panes.view)
        modeFoldUI.fold = fold
        modeFoldUI.interval = Signposts.signposter.beginInterval(Signposts.privateModeSwitch, "\(toPrivate ? "in" : "out")")
        fold.play(from: share) { [weak self, weak fold] in
            guard let self, let fold, modeFoldUI.fold === fold else { return }
            endModeFold()
            settleModeChrome()
            modeFoldUI.picturesPrivate = false
        }
        // Turned back before it was drawn: it is over already.
        guard modeFoldUI.fold === fold else { return true }
        modeFoldUI.haptics.play(with: fold, in: view)
        // The bars and the clock each turn as the edge passes them, whole.
        let bars: UIView = duo.topGeometry != nil ? duo.top.band : pill
        let onFold = { (point: CGPoint, from: UIView) in fold.convert(point, from: from) }
        let barsMiddle = onFold(CGPoint(x: bars.bounds.midX, y: bars.bounds.midY), bars)
        // The clock on a phone stands on the page, at its leading top.
        let isMirrored = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let clock = duo.topGeometry != nil ? barsMiddle
            : CGPoint(x: fold.bounds.width * (isMirrored ? 0.8 : 0.2), y: view.safeAreaInsets.top / 2)
        modeFoldUI.holdsClock = true
        if !toPrivate, !modeFoldUI.picturesPrivate, duo.topGeometry == nil, !usesVerticalBar {
            // Over the bare private ground from the first frame.
            setClock(.lightContent)
        }
        let generation = modeFoldUI.generation
        if duo.topGeometry != nil {
            // Said outright from the first frame, as it already looks: a clock still on the system's
            // own choice (private entered under the lock) faded out and in at the band's step.
            if modeFoldUI.clockStyle == nil { setClock(bandClock(inPrivate: !toPrivate)) }
            // The clock stands on the band: it goes first in the band's own step. Asked a turn later,
            // the system had seen the new ground and was fading the clock itself (0.2 s).
            step(at: fold.time(passing: barsMiddle), of: generation) {
                $0.settleModeClock()
                $0.settleModeChrome()
            }
        } else {
            step(at: fold.time(passing: barsMiddle), of: generation) { $0.settleModeChrome() }
            step(at: fold.time(passing: clock), of: generation) { $0.settleModeClock() }
        }
        return true
    }

    /// Reduce Motion: no figure, and the one tap that says the mode changed, halfway through the
    /// crossfade.
    func tickModeCrossfade() {
        guard Motion.prefersCrossfade, !Haptic.isSuppressed else { return }
        let generation = modeFoldUI.generation
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Motion.modeChangeDuration / 2))
            guard let self, modeFoldUI.generation == generation, !isUnderPrivateShield else { return }
            Haptic.selection.play(in: view)
        }
    }

    private func step(at time: TimeInterval?, of generation: Int, _ change: @escaping (BrowserViewController) -> Void) {
        guard var time, time > 0 else { return change(self) }
        #if DEBUG
        // Frame strips: the window's Core Animation runs at this share of its speed.
        time /= SpringDriver.debugTimeScale
        #endif
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(time))
            guard let self, modeFoldUI.generation == generation else { return }
            change(self)
        }
    }

    /// The bars take the colours of the mode on screen, whole and at once.
    func settleModeChrome() {
        guard modeFoldUI.holdsChrome else { return }
        modeFoldUI.holdsChrome = false
        dropHeldBars()
        let isPrivate = showsPrivateMode
        UIView.performWithoutAnimation {
            setChromeLook(private: isPrivate)
            if let address = modeFoldUI.address { pill.display(url: address.url, notSecure: address.notSecure) }
        }
        modeFoldUI.address = nil
    }

    /// The page's address in the pill. While a page folds it waits for the bars' colours, so an
    /// address never stands beside the other mode's mark.
    func displayAddress(_ url: URL?, notSecure: Bool) {
        guard !modeFoldUI.holdsChrome else { return modeFoldUI.address = (url, notSecure) }
        pill.display(url: url, notSecure: notSecure)
    }

    private func settleModeClock() {
        guard modeFoldUI.holdsClock else { return }
        modeFoldUI.holdsClock = false
        // In one step with what is behind it: a fade took it off the screen on the way.
        updateStatusBarForStart()
        guard duo.topGeometry != nil else { return setClock(nil) }
        setClock(bandClock(inPrivate: showsPrivateMode))
    }

    /// The clock on the wide screen's band.
    private func bandClock(inPrivate isPrivate: Bool) -> UIStatusBarStyle {
        isPrivate || traitCollection.userInterfaceStyle == .dark ? .lightContent : .darkContent
    }

    /// `style` over the system's own choice; nil leaves it to the system again.
    func setClock(_ style: UIStatusBarStyle?) {
        guard modeFoldUI.clockStyle != style else { return }
        modeFoldUI.clockStyle = style
        setNeedsStatusBarAppearanceUpdate()
    }

    /// The fold ends now, with its picture; what is under it is already the new mode.
    /// `isReplaced`: another takes over from it, and the clock keeps its color until that one's edge.
    func endModeFold(isReplaced: Bool = false) {
        modeFoldUI.holdsClock = false
        // The band stays dark while private does: left to the system there, the clock went black and
        // out before it came back light. Said again here: a fold dropped before its edge reached the
        // band still has the clock of the mode left.
        if !isReplaced { setClock(showsPrivateMode && duo.topGeometry != nil ? .lightContent : nil) }
        guard let fold = modeFoldUI.fold else { return }
        modeFoldUI.fold = nil
        modeFoldUI.haptics.cancel()
        fold.removeFromSuperview()
        if !isReplaced { updateStatusBarForStart() }
        if let interval = modeFoldUI.interval {
            modeFoldUI.interval = nil
            Signposts.signposter.endInterval(Signposts.privateModeSwitch, interval)
        }
    }
}
#endif
