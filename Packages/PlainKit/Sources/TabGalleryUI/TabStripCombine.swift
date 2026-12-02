#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

// The strip's split gestures, the sidebar's (`SideTabsCombine`) turned horizontal (owner,
// 2026-12-02: "hover a tab over another one and make them one split session as well as some other
// gesture to split them back into individuals"). A tab dragged onto the middle half of another
// tab and rested there arms it; let go, and the two are one split. A pinch apart on a split's
// entry separates it. The same rule (`SidebarCombine`), values and haptics as the sidebar; the
// menus (Open in Other Pane, Separate Tabs) stay the always-there ways.

extension TabStripViewController {
    // MARK: Combine: a tab dragged onto another's middle

    /// The proposal while the dragged tab is onto a tab's middle: a move into that tab, whose
    /// neighbours hold still, or no drop on an entry it can't pair with. Nil between tabs: the
    /// reorder decides, as before. The sidebar's rule along x: a tab's middle half is onto it.
    func combineProposal(for session: any UIDropSession, dragged id: UUID) -> UICollectionViewDropProposal? {
        let point = session.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: point), let entryID = diffable.itemIdentifier(for: indexPath),
              let cell = collectionView.cellForItem(at: indexPath), let dragged = items[id], let target = items[entryID]
        else {
            clearCombineTarget()
            return nil
        }
        let intent = SidebarCombine.intent(
            y: point.x, row: indexPath.item, rowMinY: cell.frame.minX, rowHeight: cell.frame.width, isDragged: entryID == id,
            splitsShow: dataSource.canOpenInOtherPane, pairs: dragged.tabs.count == 1 && target.tabs.count == 1,
            isHeld: combineTarget?.id == entryID
        )
        switch intent {
        case .between:
            clearCombineTarget()
            return nil
        case .combine:
            holdCombineTarget(entryID, refused: false, session: session)
            return UICollectionViewDropProposal(operation: .move, intent: .insertIntoDestinationIndexPath)
        case .refuse:
            holdCombineTarget(entryID, refused: true, session: session)
            return UICollectionViewDropProposal(operation: .forbidden)
        }
    }

    /// The finger is onto `id`'s tab: after the dwell (`FixedChoices.sidebarCombineDwell`) the tab
    /// arms (a tick and its look) or, for an entry it can't pair with, says no once.
    private func holdCombineTarget(_ id: UUID, refused: Bool, session: any UIDropSession) {
        combineSession = session
        guard combineTarget?.id != id else { return }
        clearCombineTarget()
        var target = SidebarCombineTarget(id: id, isRefused: refused)
        let timer = Timer(timeInterval: FixedChoices.sidebarCombineDwell, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.dwellEnded(on: id) }
        }
        RunLoop.main.add(timer, forMode: .common)
        target.timer = timer
        combineTarget = target
    }

    private func dwellEnded(on id: UUID) {
        guard var target = combineTarget, target.id == id, !target.isArmed else { return }
        target.timer = nil
        let cell = diffable.indexPath(for: id).flatMap { collectionView.cellForItem(at: $0) }
        // The strip may have scrolled under a resting finger (its edge scroll): the tab that was
        // under it is not now, and nothing arms.
        if let cell, let session = combineSession, !cell.frame.contains(session.location(in: collectionView)) {
            return clearCombineTarget()
        }
        let point = cell.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
        if target.isRefused {
            Signposts.signposter.emitEvent(Signposts.stripCombine, "refused")
            Haptic.nothingThere.play(in: collectionView, at: point)
        } else {
            target.isArmed = true
            Signposts.signposter.emitEvent(Signposts.stripCombine, "arm")
            Haptic.selection.play(in: collectionView, at: point)
            (cell as? TabStripCell)?.setCombineArmed(true)
        }
        combineTarget = target
    }

    /// The finger left the tab (or the drag ended): its look goes back.
    func clearCombineTarget() {
        guard let target = combineTarget else {
            combineSession = nil
            return
        }
        target.timer?.invalidate()
        combineTarget = nil
        combineSession = nil
        guard target.isArmed, let indexPath = diffable.indexPath(for: target.id) else { return }
        (collectionView.cellForItem(at: indexPath) as? TabStripCell)?.setCombineArmed(false)
    }

    /// A drop onto a tab: an armed tab becomes one split with the dragged one, the lifted tab
    /// landing in the slot its icon takes. The target keeps its place as the left pane and the
    /// dragged tab joins as the right, focused (`TabStore.pair`). Before the tab armed (or on an
    /// entry it can't pair with) nothing changes and the tab flies back.
    func performCombine(_ coordinator: any UICollectionViewDropCoordinator, dragged id: UUID) {
        guard let target = combineTarget, target.isArmed, !target.isRefused,
              case .tab(let targetTab) = items[target.id], case .tab(let draggedTab) = items[id],
              let indexPath = diffable.indexPath(for: target.id), let drop = coordinator.items.first
        else { return clearCombineTarget() }
        let cell = collectionView.cellForItem(at: indexPath) as? TabStripCell
        if let cell, drop.previewSize.width > 0 {
            // Into the slot, held by the strip itself: the target's cell gives way to the split's
            // as the strip reloads.
            let slot = cell.convert(cell.joinSlotFrame, to: collectionView)
            let scale = slot.width / drop.previewSize.width
            coordinator.drop(drop.dragItem, to: UIDragPreviewTarget(
                container: collectionView, center: CGPoint(x: slot.midX, y: slot.midY), transform: CGAffineTransform(scaleX: scale, y: scale)
            ))
        }
        // The cell keeps its armed look: it already shows the split it becomes.
        target.timer?.invalidate()
        combineTarget = nil
        combineSession = nil
        // The split's entry takes the target's place in one cross-fade (the host may reload the
        // strip as the split shows, so it is set first); the dragged tab's place closes.
        crossfadeEntry = (old: targetTab.id, tab: targetTab.id)
        let combined = dataSource.combine(draggedTab.id, onto: targetTab.id)
        if combined { reloadTabs() }
        crossfadeEntry = nil
        guard combined else {
            cell?.setCombineArmed(false)
            Haptic.nothingThere.play(in: view)
            return
        }
        Haptic.drop.play(in: view)
    }

    // MARK: Separate: a pinch apart on a split's entry

    /// Separates `split` in place: its left tab takes the entry's place in one cross-fade and the
    /// right one comes in beside it, as a tab opened does. The menu's Separate Tabs too.
    func separateInPlace(_ split: UUID) {
        guard case .split(_, let left, _) = items[split] else { return }
        crossfadeEntry = (old: split, tab: left.id)
        dataSource.separateSplit(split)
        reloadTabs()
        crossfadeEntry = nil
    }

    func installSeparatePinch() {
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(separatePinched(_:)))
        // It begins only on a split's entry.
        let gate = SeparatePinchGate { [weak self] pinch in
            guard let self else { return false }
            return splitEntry(at: pinch.location(in: collectionView)) != nil
        }
        separatePinchGate = gate
        pinch.delegate = gate
        collectionView.addGestureRecognizer(pinch)
    }

    private func splitEntry(at point: CGPoint) -> UUID? {
        guard let indexPath = collectionView.indexPathForItem(at: point), let id = diffable.itemIdentifier(for: indexPath),
              case .split = items[id], collectionView.cellForItem(at: indexPath) is SplitStripCell else { return nil }
        return id
    }

    private func splitCell(_ id: UUID) -> SplitStripCell? {
        diffable.indexPath(for: id).flatMap { collectionView.cellForItem(at: $0) } as? SplitStripCell
    }

    private static func span(of pinch: UIPinchGestureRecognizer) -> CGFloat? {
        guard pinch.numberOfTouches >= 2 else { return nil }
        let a = pinch.location(ofTouch: 0, in: pinch.view)
        let b = pinch.location(ofTouch: 1, in: pinch.view)
        return hypot(a.x - b.x, a.y - b.y)
    }

    @objc private func separatePinched(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began:
            guard let id = splitEntry(at: pinch.location(in: collectionView)) else { return }
            let signposter = Signposts.signposter
            separatePinch = SidebarSeparatePinch(
                split: id, startSpan: Self.span(of: pinch),
                interval: signposter.beginInterval(Signposts.stripSeparatePinch, id: signposter.makeSignpostID())
            )
            // Two fingers held past the lift's wait would also lift the entry for a drag; the row
            // would scroll under them.
            collectionView.isScrollEnabled = false
            collectionView.dragInteractionEnabled = false
            Haptic.threshold.prepare(in: collectionView)
        case .changed:
            guard var state = separatePinch, let cell = splitCell(state.split) else { return }
            let armed: Bool
            let travel: CGFloat
            if let start = state.startSpan {
                guard let span = Self.span(of: pinch) else { return }
                travel = span - start
                armed = SidebarCombine.separateArmed(travel: travel, wasArmed: state.isArmed)
            } else {
                armed = SidebarCombine.separateArmed(scale: pinch.scale, wasArmed: state.isArmed)
                let arm = CGFloat(FixedChoices.sidebarSeparateTrackpadScale) - 1
                travel = max(0, pinch.scale - 1) / arm * CGFloat(FixedChoices.sidebarSeparateTravel)
            }
            // The icons part with the fingers; under Reduce Motion they stay, and the tick and
            // the release say it.
            if !Motion.prefersCrossfade { cell.setSeparation(SidebarCombine.spread(travel: travel)) }
            if armed != state.isArmed {
                (armed ? Haptic.threshold : Haptic.selection).play(in: collectionView, at: pinch.location(in: collectionView))
                state.isArmed = armed
            }
            separatePinch = state
        case .ended, .cancelled, .failed:
            guard let state = separatePinch else { return }
            separatePinch = nil
            collectionView.isScrollEnabled = true
            collectionView.dragInteractionEnabled = !TestIsolation.disablesMenuDrag
            let separates = pinch.state == .ended && state.isArmed
            Signposts.signposter.endInterval(Signposts.stripSeparatePinch, state.interval, "\(separates ? "separate" : "cancelled")")
            guard separates else {
                let cell = splitCell(state.split)
                Motion.animate(Motion.cardReturn, changes: { cell?.setSeparation(0) })
                return
            }
            // No haptic: the threshold said it while the fingers were down.
            separateInPlace(state.split)
        default:
            break
        }
    }
}
#endif
