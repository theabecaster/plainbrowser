#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import UIKit

// The sidebar's split gestures (owner, 2026-12-02: "the sidebar mode should allow me to hover a
// tab over another one and make them one split session as well as some other gesture to split
// them back into individuals"). A tab dragged onto the middle of another tab's row becomes one
// split with it; a pinch apart on a split's row separates it. The row's menu (Open in Other Pane,
// Separate Tabs) and VoiceOver's actions stay the always-there ways.

/// The row a dragged tab is onto: armed once the finger has rested there
/// (`FixedChoices.sidebarCombineDwell`), refused when the two can't be one split.
struct SidebarCombineTarget {
    let id: UUID
    let isRefused: Bool
    var isArmed = false
    var timer: Timer?
}

/// A pinch spreading a split's row apart.
struct SidebarSeparatePinch {
    let split: UUID
    /// The fingers' distance when the pinch began; nil for a trackpad's pinch (a scale only).
    let startSpan: CGFloat?
    var isArmed = false
    let interval: OSSignpostIntervalState
}

extension SideTabsViewController {
    // MARK: Combine: a tab dragged onto another's row

    /// The proposal while the dragged tab is onto a row's middle (`SidebarCombine.intent`): a
    /// move into that row, whose rows hold still, or no drop on a row it can't pair with. Nil
    /// between rows: the reorder decides, as before.
    func combineProposal(for session: any UIDropSession, dragged id: UUID) -> UICollectionViewDropProposal? {
        let point = session.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: point), let rowID = diffable.itemIdentifier(for: indexPath),
              let cell = collectionView.cellForItem(at: indexPath), let dragged = items[id], let target = items[rowID]
        else {
            clearCombineTarget()
            return nil
        }
        let pairs = dragged.tabs.count == 1 && target.tabs.count == 1
        let intent = SidebarCombine.intent(
            y: point.y, row: indexPath.item, rowMinY: cell.frame.minY, rowHeight: cell.frame.height, isDragged: rowID == id,
            splitsShow: dataSource.canOpenInOtherPane, pairs: pairs, isHeld: combineTarget?.id == rowID
        )
        switch intent {
        case .between:
            clearCombineTarget()
            return nil
        case .combine:
            holdCombineTarget(rowID, refused: false)
            return UICollectionViewDropProposal(operation: .move, intent: .insertIntoDestinationIndexPath)
        case .refuse:
            holdCombineTarget(rowID, refused: true)
            return UICollectionViewDropProposal(operation: .forbidden)
        }
    }

    /// The finger is onto `id`'s row: after the dwell the row arms (a light tick and the row's
    /// look) or, for a row it can't pair with, says no once.
    private func holdCombineTarget(_ id: UUID, refused: Bool) {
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
        // The row's tile: at its left end, or its right end in right-to-left (`SideTabMetrics.placed`).
        let point = cell.map { row in
            let tile = row.sideRowPlaced(SideTabMetrics.tileFrame(rowHeight: row.bounds.height))
            return CGPoint(x: row.convert(tile, to: collectionView).midX, y: row.frame.midY)
        }
        if target.isRefused {
            Signposts.signposter.emitEvent(Signposts.sidebarCombine, "refused")
            Haptic.nothingThere.play(in: collectionView, at: point)
        } else {
            target.isArmed = true
            Signposts.signposter.emitEvent(Signposts.sidebarCombine, "arm")
            Haptic.selection.play(in: collectionView, at: point)
            (cell as? SideTabCell)?.setCombineArmed(true)
        }
        combineTarget = target
    }

    /// The finger left the row (or the drag ended): its look goes back.
    func clearCombineTarget() {
        guard let target = combineTarget else { return }
        target.timer?.invalidate()
        combineTarget = nil
        guard target.isArmed, let indexPath = diffable.indexPath(for: target.id) else { return }
        (collectionView.cellForItem(at: indexPath) as? SideTabCell)?.setCombineArmed(false)
    }

    /// A drop onto a row: an armed row becomes one split with the dragged tab, the lifted row
    /// landing in the slot its icon takes. Before the row armed (or on a row it can't pair
    /// with), nothing changes and the row flies back to its place.
    func performCombine(_ coordinator: any UICollectionViewDropCoordinator, dragged id: UUID) {
        guard let target = combineTarget, target.isArmed, !target.isRefused,
              case .tab(let targetTab) = items[target.id], case .tab(let draggedTab) = items[id],
              let indexPath = diffable.indexPath(for: target.id), let drop = coordinator.items.first
        else { return clearCombineTarget() }
        if let cell = collectionView.cellForItem(at: indexPath) as? SideTabCell {
            coordinator.drop(drop.dragItem, intoItemAt: indexPath, rect: cell.joinSlotFrame)
        }
        // The row keeps its armed look: it already shows the split's row it becomes.
        target.timer?.invalidate()
        combineTarget = nil
        // Where the dragged row stood: the rows under it close its gap.
        let gapY = diffable.indexPath(for: id).flatMap { collectionView.layoutAttributesForItem(at: $0) }?.frame.minY
        // The armed row already shows the split's joined icons, so the split's row takes its place
        // as is, with no fade (the host reloads the list as the split shows); only the rows under
        // the dragged one move, up into its place. Under Reduce Motion the list cross-fades.
        let moves = gapY != nil && !Motion.prefersCrossfade
        rowsMoveThemselves = moves
        let combined = dataSource.combine(draggedTab.id, onto: targetTab.id)
        if combined { reloadTabs() }
        rowsMoveThemselves = false
        guard combined else {
            (collectionView.cellForItem(at: indexPath) as? SideTabCell)?.setCombineArmed(false)
            Haptic.nothingThere.play(in: view)
            return
        }
        Haptic.drop.play(in: view)
        guard moves, let gapY else { return }
        collectionView.layoutIfNeeded()
        let moved = collectionView.visibleCells.filter { $0.frame.minY >= gapY }
        for row in moved { row.transform = CGAffineTransform(translationX: 0, y: row.frame.height) }
        Motion.animate(Motion.reflow) { for row in moved { row.transform = .identity } }
    }

    // MARK: VoiceOver: Split With…

    /// The tabs `id` can become one split with, as a list to pick from: VoiceOver's and Switch
    /// Control's way to the drag onto a row. The pick is the dragged one's target: it keeps its
    /// place on the left, and `id` joins it, focused.
    func offerSplitWith(_ id: UUID) {
        let candidates = dataSource.combineCandidates(for: id).compactMap { candidate -> TabGalleryItem? in
            if case .tab(let item) = items[candidate] { return item }
            return nil
        }
        guard !candidates.isEmpty, presentedViewController == nil else {
            Haptic.nothingThere.play(in: view)
            return
        }
        let sheet = UIAlertController(title: String(localized: "Split with…"), message: nil, preferredStyle: .actionSheet)
        for item in candidates {
            sheet.addAction(UIAlertAction(title: TabListEntries.menuTitle(item), style: .default) { [weak self] _ in
                guard let self, dataSource.combine(id, onto: item.id) else { return }
                reloadTabs()
                if let split = items.values.first(where: { $0.contains(id) && $0.tabs.count == 2 }),
                   let indexPath = diffable.indexPath(for: split.id), let cell = collectionView.cellForItem(at: indexPath) {
                    UIAccessibility.post(notification: .layoutChanged, argument: cell)
                }
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            let cell = diffable.indexPath(for: id).flatMap { collectionView.cellForItem(at: $0) }
            popover.sourceView = cell ?? view
            popover.sourceRect = cell.map { $0.sideRowPlaced(SideTabMetrics.tileFrame(rowHeight: $0.bounds.height)) } ?? view.bounds
        }
        present(sheet, animated: true)
    }

    // MARK: Separate: a pinch apart on a split's row

    /// Separates the split whose row the pinch spread, handing its two icons to the two rows: the
    /// left tab's row takes the split's place with its tile growing from the joined left icon,
    /// the right tab's row comes in under it with its tile from where the fingers left the right
    /// icon, and the rows below move down one. One picture of each tab the whole way, no fade.
    /// Under Reduce Motion the list cross-fades.
    private func separate(_ split: UUID, from cell: SplitSideCell?) {
        guard case .split(_, let left, let right) = items[split] else { return }
        // Where the two icons stand now, in the list's coordinates.
        let icons = cell.map { $0.iconFrames(in: collectionView) }
        let below = cell.map(\.frame.maxY) ?? 0
        guard let icons, !Motion.prefersCrossfade else {
            Motion.crossfadeMode(collectionView) {
                self.dataSource.separateSplit(split)
                self.reloadTabs()
            }
            return
        }
        // The host may read the list again as the panes change: that pass takes the rows at once too.
        rowsMoveThemselves = true
        dataSource.separateSplit(split)
        reloadTabs()
        rowsMoveThemselves = false
        collectionView.layoutIfNeeded()
        let rightRow = diffable.indexPath(for: right.id).flatMap { collectionView.cellForItem(at: $0) }
        var moved: [UIView] = []
        for case let row as SideTabCell in collectionView.visibleCells {
            if row === rightRow || row.frame.minY < below { continue }
            // Rows under the new one were a row higher a moment ago.
            row.transform = CGAffineTransform(translationX: 0, y: -row.frame.height)
            moved.append(row)
        }
        let leftRow = diffable.indexPath(for: left.id).flatMap { collectionView.cellForItem(at: $0) } as? SideTabCell
        leftRow?.setTileStart(collectionView.convert(icons.left, to: leftRow))
        (rightRow as? SideTabCell)?.setTileStart(collectionView.convert(icons.right, to: rightRow))
        Motion.animate(Motion.reflow) {
            for row in moved { row.transform = .identity }
            leftRow?.setTileStart(nil)
            (rightRow as? SideTabCell)?.setTileStart(nil)
        }
    }

    func installSeparatePinch() {
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(separatePinched(_:)))
        // It begins only on a split's row.
        let gate = SeparatePinchGate { [weak self] pinch in
            guard let self else { return false }
            return splitRow(at: pinch.location(in: collectionView)) != nil
        }
        separatePinchGate = gate
        pinch.delegate = gate
        collectionView.addGestureRecognizer(pinch)
    }

    private func splitRow(at point: CGPoint) -> (id: UUID, cell: SplitSideCell)? {
        guard let indexPath = collectionView.indexPathForItem(at: point), let id = diffable.itemIdentifier(for: indexPath),
              case .split = items[id], let cell = collectionView.cellForItem(at: indexPath) as? SplitSideCell else { return nil }
        return (id, cell)
    }

    private func splitCell(_ id: UUID) -> SplitSideCell? {
        diffable.indexPath(for: id).flatMap { collectionView.cellForItem(at: $0) } as? SplitSideCell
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
            guard let row = splitRow(at: pinch.location(in: collectionView)) else { return }
            let signposter = Signposts.signposter
            separatePinch = SidebarSeparatePinch(
                split: row.id, startSpan: Self.span(of: pinch),
                interval: signposter.beginInterval(Signposts.sidebarSeparatePinch, id: signposter.makeSignpostID())
            )
            // Two fingers held on a row past half a second would also lift it for a drag (and
            // its menu): neither takes the touches from the pinch.
            collectionView.isScrollEnabled = false
            collectionView.dragInteractionEnabled = false
            Haptic.threshold.prepare(in: collectionView)
        case .changed:
            guard var state = separatePinch, let cell = splitCell(state.split) else { return }
            let armed: Bool
            let progress: CGFloat
            if let start = state.startSpan {
                // A finger lifting first leaves one touch: the pinch keeps where the two left it.
                guard let span = Self.span(of: pinch) else { return }
                let travel = span - start
                armed = SidebarCombine.separateArmed(travel: travel, wasArmed: state.isArmed)
                progress = SidebarCombine.spread(travel: travel) / CGFloat(FixedChoices.sidebarSeparateTravel)
            } else {
                armed = SidebarCombine.separateArmed(scale: pinch.scale, wasArmed: state.isArmed)
                let arm = CGFloat(FixedChoices.sidebarSeparateTrackpadScale) - 1
                let travel = max(0, pinch.scale - 1) / arm * CGFloat(FixedChoices.sidebarSeparateTravel)
                progress = SidebarCombine.spread(travel: travel) / CGFloat(FixedChoices.sidebarSeparateTravel)
            }
            // The icons follow the fingers; under Reduce Motion they stay, and the tick and the
            // release say it.
            if !Motion.prefersCrossfade { cell.setSeparation(progress) }
            if armed != state.isArmed {
                cell.setSeparateArmed(armed)
                // As every threshold: `threshold` crossing in, `selection` crossing back.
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
            Signposts.signposter.endInterval(Signposts.sidebarSeparatePinch, state.interval, "\(separates ? "separate" : "cancelled")")
            let cell = splitCell(state.split)
            guard separates else {
                cell?.setSeparateArmed(false)
                Motion.animate(Motion.cardReturn, changes: { cell?.setSeparation(0) })
                return
            }
            // No haptic: the threshold said it while the fingers were down (one per outcome).
            separate(state.split, from: cell)
        default:
            break
        }
    }
}

/// The separate pinch's delegate: it begins only on a split's row. The sidebar's resize drag
/// takes one finger only, so two never start it.
final class SeparatePinchGate: NSObject, UIGestureRecognizerDelegate {
    private let mayBegin: @MainActor (UIPinchGestureRecognizer) -> Bool

    init(mayBegin: @escaping @MainActor (UIPinchGestureRecognizer) -> Bool) {
        self.mayBegin = mayBegin
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pinch = gestureRecognizer as? UIPinchGestureRecognizer else { return false }
        return MainActor.assumeIsolated { mayBegin(pinch) }
    }

    /// Two fingers on a split's row: the list's own recognizers (the scroll, the drag's lift)
    /// may hold the touches too; the pinch turns scrolling off once it begins.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }
}
#endif
