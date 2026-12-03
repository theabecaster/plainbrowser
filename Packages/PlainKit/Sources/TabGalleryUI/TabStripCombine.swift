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
        // Which way the finger moves along the row, to know the quarter it came in by.
        if let last = combineLastX, abs(point.x - last) > 0.5 { combineDirection = point.x > last ? 1 : -1 }
        combineLastX = point.x
        // The quarter the finger came in by holds the tab still: a reorder there would slide the
        // tab out from under the finger before it reached the middle (a horizontal row's insert
        // point is the tab's own index, so the tab jumps past). The far quarter reorders past it.
        if entryID != id, dataSource.canOpenInOtherPane, combineTarget?.id != entryID,
           Self.isNearQuarter(x: point.x, of: cell.frame, direction: combineDirection) {
            clearCombineTarget()
            return UICollectionViewDropProposal(operation: .move, intent: .insertIntoDestinationIndexPath)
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

    /// Whether `x` is in the quarter of `frame` (outside its middle band) that a finger moving
    /// `direction` (1 rightward, -1 leftward, 0 not yet known) came in by.
    static func isNearQuarter(x: CGFloat, of frame: CGRect, direction: CGFloat) -> Bool {
        let quarter = frame.width * (1 - CGFloat(FixedChoices.sidebarCombineBand)) / 2
        if direction > 0 { return x < frame.minX + quarter }
        if direction < 0 { return x > frame.maxX - quarter }
        return false
    }

    /// The finger is onto `id`'s tab: after the dwell (`FixedChoices.sidebarCombineDwell`) the tab
    /// arms (a tick and its look) or, for an entry it can't pair with, says no once.
    private func holdCombineTarget(_ id: UUID, refused: Bool, session: any UIDropSession) {
        guard combineTarget?.id != id else {
            combineSession = session
            return
        }
        clearCombineTarget()
        combineSession = session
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
        // The strip may have scrolled under a resting finger (its edge scroll): the tab that was
        // under it is not now, and nothing arms.
        guard isFingerOnto(id), let cell = diffable.indexPath(for: id).flatMap({ collectionView.cellForItem(at: $0) }) else {
            return clearCombineTarget()
        }
        let point = CGPoint(x: cell.frame.midX, y: cell.frame.midY)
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

    /// The drag's finger is still in `id`'s middle band now (held, with its hysteresis), read
    /// from the session rather than the last update: the strip may have scrolled since.
    private func isFingerOnto(_ id: UUID) -> Bool {
        guard let session = combineSession, let indexPath = diffable.indexPath(for: id),
              let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return false }
        let x = session.location(in: collectionView).x
        let intent = SidebarCombine.intent(
            y: x, row: indexPath.item, rowMinY: frame.minX, rowHeight: frame.width, isDragged: false, splitsShow: true,
            pairs: true, isHeld: true
        )
        return intent.row == indexPath.item && frame.insetBy(dx: 0, dy: -frame.height).contains(session.location(in: collectionView))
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
              let indexPath = diffable.indexPath(for: target.id), let drop = coordinator.items.first, isFingerOnto(target.id)
        else { return clearCombineTarget() }
        let cell = collectionView.cellForItem(at: indexPath) as? TabStripCell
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
        // Into the split's right icon where the entry now stands (the dragged tab's place closed,
        // so the entry may have moved and widened), held by the strip itself.
        if drop.previewSize.width > 0, let split = items.values.first(where: { $0.contains(draggedTab.id) }),
           let splitPath = diffable.indexPath(for: split.id), let frame = collectionView.layoutAttributesForItem(at: splitPath)?.frame {
            let icon = SplitStripCell.rightIconFrame(in: CGRect(origin: .zero, size: frame.size), title: split.tabs.first { $0.id == split.primaryTabID }?.compactTitle ?? "",
                                                     onScreen: true, rightToLeft: view.effectiveUserInterfaceLayoutDirection == .rightToLeft)
                .offsetBy(dx: frame.minX, dy: frame.minY)
            if let held = heldLanding, let rest = held.rest, let tile = held.iconFrame, tile.width > 0 {
                // The held tab's own icon lands on the split's right icon, at its size; the plate
                // and the title fade in the flight's first third (`Motion.tabContentLeave`), so
                // the icon carries the landing (design review).
                let scale = icon.width / tile.width
                let center = CGPoint(
                    x: icon.midX - (tile.midX - held.size.width / 2) * scale, y: icon.midY - (tile.midY - held.size.height / 2) * scale
                )
                coordinator.drop(drop.dragItem, to: UIDragPreviewTarget(
                    container: collectionView, center: center, transform: CGAffineTransform(scaleX: scale, y: scale)
                ))
                UIView.animate(withDuration: Motion.tabContentLeave, delay: 0, options: [.curveLinear, .beginFromCurrentState]) {
                    rest.alpha = 0
                }
            } else {
                let scale = icon.width / drop.previewSize.width
                coordinator.drop(drop.dragItem, to: UIDragPreviewTarget(
                    container: collectionView, center: CGPoint(x: icon.midX, y: icon.midY), transform: CGAffineTransform(scaleX: scale, y: scale)
                ))
            }
        }
        heldLanding = nil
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
