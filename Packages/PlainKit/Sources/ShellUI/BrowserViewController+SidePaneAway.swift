#if canImport(UIKit)
import DesignSystem
import TabGalleryUI
import UIKit

/// The view the side pane and its divider sit on, as big as the window. Touches pass through it
/// where the pane is not.
final class SidePaneStage: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

// MARK: - The side pane while the switcher shows

/// The switcher has the whole window: nothing stands beside it (owner, 2026-12-22). The side pane
/// is put away, not closed. Its state (`SidePaneUIState`), its layout, the page's frame beside it
/// and what is saved stay as they are; only its stage leaves toward its edge with the zoom and
/// comes back with it. Whether it is put away is read from the switcher, never stored.
extension BrowserViewController {
    /// The switcher shows and the pane is out beside it. Not a pane the switcher opened over (the
    /// whole width): that one stays under it, as the page does.
    var isSidePanePutAway: Bool {
        guard let gallery = tabsUI.gallery else { return false }
        return !gallery.leavesToWhatItCovered
    }

    /// The pane takes the second page's place in the split on screen, which then draws nothing.
    var sidePaneCoversSplitHalf: Bool {
        sidePaneUI.isRequested && duo.layout?.sidePaneCoversSecondPane == true
    }

    /// Before the switcher opens: the pane rests where its state says, so the zoom starts from
    /// the page's true frame, and nothing in the pane keeps the keyboard (a draft stays).
    func settleSidePaneForGallery() {
        guard let stage = sidePaneUI.stage else { return }
        sidePaneUI.divider?.settleNow()
        sidePaneUI.divider?.cancel()
        if sidePaneUI.isAnimating { settleSidePane() }
        // An edge swipe still under the finger (Show All Tabs on a keyboard meanwhile): it goes
        // back, and its release opens nothing under the switcher.
        if sidePaneUI.dragColumn != nil, !sidePaneUI.isRequested, let controller = sidePaneUI.controller {
            UIView.performWithoutAnimation { finishEdgeSwipeSlideBack(controller) }
        }
        stage.endEditing(true)
    }

    /// The page keeps its narrower frame under the switcher, so where the pane or the sidebar stood
    /// the blur showed a strip of another shade, as if something still stood there. The page's own
    /// color fills the window under the blur instead, as far as the switcher is in (`progress`).
    /// Not where the switcher fades in over the whole pane: that is one even ground already.
    func placeSwitcherGround(_ progress: CGFloat) {
        guard let gallery = tabsUI.gallery else {
            tabsUI.switcherGround?.removeFromSuperview()
            tabsUI.switcherGround = nil
            return
        }
        if tabsUI.switcherGround == nil {
            let hasNeighbour = (sidePaneUI.isRequested && duo.layout?.sidePaneColumn != nil) || duo.layout?.showsSidebar == true
            guard hasNeighbour, !gallery.leavesToWhatItCovered else { return }
            UIView.performWithoutAnimation {
                let ground = UIView(frame: view.bounds)
                ground.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                ground.isUserInteractionEnabled = false
                ground.alpha = 0
                view.insertSubview(ground, belowSubview: gallery.view)
                tabsUI.switcherGround = ground
                colorSwitcherGround()
            }
        }
        tabsUI.switcherGround?.alpha = min(max(progress, 0), 1)
    }

    /// The page's own color; Pine for a private tab, whose page is most often white: that showed
    /// where the pane stood while the private switcher came and went.
    private func colorSwitcherGround() {
        guard let ground = tabsUI.switcherGround else { return }
        let isPrivate = currentTab?.isPrivate == true
        ground.setPrivateLook(isPrivate)
        if isPrivate {
            Paper.apply(to: ground, private: true)
        } else {
            ground.backgroundColor = sidePanePageBackground
        }
    }

    /// Puts the pane at `progress` of the way out: 0 in its column, 1 past the window's edge (the
    /// switcher's progress, from a finger or a run). Under Reduce Motion it fades in place.
    func placeSidePane(away progress: CGFloat) {
        guard let stage = sidePaneUI.stage else { return }
        // Nothing in it takes a touch or the keyboard's focus while the switcher shows, also
        // under it with the whole width.
        stage.isUserInteractionEnabled = !isShowingGallery
        let away = isSidePanePutAway ? min(max(progress, 0), 1) : 0
        if away < 1 { stage.isHidden = false }
        let fades = Motion.prefersCrossfade
        stage.alpha = fades ? 1 - away : 1
        let column = sidePaneUI.isRequested ? duo.layout?.sidePaneColumn : nil
        let travel = fades ? 0 : column.map(sidePaneTravelOut) ?? 0
        stage.transform = away * travel == 0
            ? .identity : CGAffineTransform(translationX: sidePaneDirection * away * travel, y: 0)
    }

    /// How far the pane goes to be past the window's edge: a tab rail on the right stands between
    /// its column and that edge.
    func sidePaneTravelOut(_ column: CGRect) -> CGFloat {
        let beyond = sidePaneDirection > 0 ? view.bounds.maxX - column.maxX : column.minX - view.bounds.minX
        return sidePaneTravel(column) + max(0, beyond)
    }

    /// The same as a motion of its own, on the zoom's spring, from where the pane shows.
    func slideSidePane(away target: CGFloat) {
        // Made before the motion, so it comes in with it.
        if target > 0, tabsUI.switcherGround == nil { placeSwitcherGround(0) }
        if tabsUI.switcherGround != nil {
            // On the way out it is the picked tab's, which can be of the other mode.
            if target == 0 { UIView.performWithoutAnimation { colorSwitcherGround() } }
            // With the backdrop over it, which leaves late (`galleryBackdropLeave`).
            Motion.animate(target > 0 ? Motion.galleryZoom : Motion.galleryBackdropLeave, changes: { self.placeSwitcherGround(target) })
        }
        guard let stage = sidePaneUI.stage else { return }
        // Back from out of sight: from the edge of the column it returns to (the window may have
        // changed size meanwhile).
        if stage.isHidden {
            UIView.performWithoutAnimation { placeSidePane(away: 1) }
            stage.isHidden = false
        }
        if Motion.prefersCrossfade {
            UIView.animate(
                withDuration: Motion.crossfadeDuration, delay: 0,
                options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction],
                animations: { self.placeSidePane(away: target) }
            )
        } else {
            Motion.animate(spring: Motion.galleryZoomSpring, changes: { self.placeSidePane(away: target) })
        }
    }

    /// The switcher has come to rest: a pane put away is hidden, so neither VoiceOver, a keyboard
    /// nor a layout pass (an unfold) brings anything of it beside the cards.
    func restSidePaneAway() {
        guard isSidePanePutAway else { return }
        sidePaneUI.stage?.isHidden = true
    }

    /// The moving page goes under the pane, which leaves and comes back over it.
    func keepSidePaneOver(_ transition: TabGalleryTransition) {
        guard isSidePanePutAway, sidePaneUI.isRequested, let stage = sidePaneUI.stage else { return }
        transition.moveBelow(stage)
    }
}
#endif
