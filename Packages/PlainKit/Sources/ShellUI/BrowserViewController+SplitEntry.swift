#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

// MARK: - A split as one tab entry (docs/research/split-tab-entry.md)

extension BrowserViewController {
    /// Separate Tabs, from a split's entry in the strip or the sidebar: its two tabs are tabs of
    /// their own again. When the split is on screen, the focused page takes the window.
    func separateSplit(_ id: UUID) {
        Signposts.signposter.emitEvent(Signposts.splitSeparate)
        if isEditingAddress { endAddressEditing() }
        let collapse = beginPaneCollapse()
        session.tabs.separate(id)
        settlePanesWithStore()
        updatePageInsets()
        tabsDidChange()
        collapse?()
    }

    /// Call before a change that may end the split on screen (a half closing, Separate Tabs);
    /// run what it returns after the panes follow the store. If the split then no longer shows,
    /// the page left widens from its pane to the window while a picture of the other pane closes
    /// toward its own edge, in one short spring. Nil when no split is on screen; under Reduce
    /// Motion the picture only fades.
    func beginPaneCollapse() -> (() -> Void)? {
        guard duo.layout?.splitShown == true, view.window != nil, !isShowingGallery, panes.shown.count == 2 else { return nil }
        let host = panes.view
        var frames: [TabID: CGRect] = [:]
        var pictures: [TabID: UIView] = [:]
        for index in panes.shown {
            guard let id = duo.slotTabs[index] ?? session.tabs.panes[index] else { continue }
            let slot = panes.slots[index].view!
            frames[id] = slot.convert(slot.bounds, to: host)
            pictures[id] = slot.snapshotView(afterScreenUpdates: false)
        }
        return { [weak self] in
            guard let self, duo.layout?.splitShown == false, let stays = currentTab?.id, let from = frames[stays],
                  let gone = frames.keys.first(where: { $0 != stays }), let goneFrame = frames[gone], let picture = pictures[gone]
            else { return }
            let slot = panes.slots[session.tabs.focusedPane].view!
            guard let container = slot.superview else { return }
            let rest = slot.frame
            picture.frame = goneFrame
            picture.isUserInteractionEnabled = false
            host.addSubview(picture)
            // The picture closes toward the edge its pane was on.
            let towardLeading = goneFrame.minX < from.minX
            let closed = CGRect(x: towardLeading ? goneFrame.minX : goneFrame.maxX, y: goneFrame.minY, width: 0, height: goneFrame.height)
            if Motion.prefersCrossfade {
                Motion.animate(Motion.quick, changes: { picture.alpha = 0 }) { picture.removeFromSuperview() }
                return
            }
            UIView.performWithoutAnimation { slot.frame = host.convert(from, to: container) }
            Motion.animate(Motion.reflow, changes: {
                slot.frame = rest
                picture.frame = closed
                picture.alpha = 0
            }) { picture.removeFromSuperview() }
        }
    }

    /// Swap Sides, from a split's entry: the panes trade pages when the split is on screen, else
    /// only the entry's halves trade places.
    func swapSplit(_ id: UUID) {
        if session.tabs.shownSplit?.id == id, canSplit {
            swapPanes()
        } else {
            Signposts.signposter.emitEvent(Signposts.splitSwap)
            session.tabs.swapSplit(id)
            tabsDidChange()
        }
    }

    /// Makes the panes on screen match the store after it changed them on its own: a split ended
    /// (a half closed, Separate Tabs), went off screen for another tab, or came back. The layout
    /// shows the store's panes, the focused page sits in the focused pane's slot (its web view
    /// changes parent, no reload), and pages no pane shows leave the screen. Cheap when nothing
    /// changed: the layout compares, and the slots already match.
    func settlePanesWithStore() {
        guard isViewLoaded else { return }
        // Every change of the store comes here (a title, a load's progress): a pass only when the
        // panes changed in what the layout reads.
        if needsPaneLayout { updateDuoLayout() }
        // A split the store brought back by itself (the tab a closed tab handed its pane to was
        // a half of one): its focused half is the page the bar acts on.
        if session.tabs.isSessionLoaded, session.tabs.shownSplit != nil, let id = session.tabs.selectedID,
           currentTab?.id != id {
            show(session.tabs.tab(id))
        }
        let focused = session.tabs.focusedPane
        if let current = currentTab, session.tabs.selectedID == current.id, duo.slotTabs[focused] != current.id {
            session.pool.attach(current, to: webContainer)
            record(current.id, inSlot: focused)
            updatePageState()
            updatePageInsets()
            focusDidChange()
        }
        syncPanes()
    }
}
#endif
