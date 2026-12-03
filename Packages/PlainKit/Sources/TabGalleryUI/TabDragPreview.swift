#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The lifted tab of the strip and the sidebar: what the finger holds while it moves a tab along
/// its list, out over the page, to the other pane or to the screen's edge for a new window.
///
/// Left to itself UIKit lifts the whole cell, an opaque rectangle the size of the 44 pt touch
/// target, square, with the plate floating inside it (owner, 2026-11-29: "weird black
/// backgrounds as I drag"). The lifted tab is the tab's plate alone: its own rounded shape, the
/// system's lift and shadow following that shape, on a solid fill of the list's own ground
/// (Paper, Deep Lagoon by night, Night while private), so a tab not on screen, a veil on the
/// glass at rest, reads as one object held above any page rather than a see-through plate. The
/// drop and the cancel settle back into the list in the same shape, so nothing jumps on the
/// hand-over. The menu a long press opens lifts the same shape (docs/decisions.md, "The lifted tab").
///
/// Once the tab moves, the finger holds a picture of it without its close button: a held tab has
/// nothing to close, and an × under the finger reads as a live control. The picture is drawn when
/// the drag is asked for, the × hidden for that one drawing only; the cell on screen keeps it, so
/// the × is there at rest, in the lift and the menu's lift, and where the drop or the cancel
/// settles the tab back, however the drag ends.
enum TabDragPreview {
    /// The preview of a tab whose plate is `plate` (in the cell's coordinates) on a list whose
    /// ground is `ground`, resolved for `traits` (dark, private, Increase Contrast).
    static func parameters(plate: CGRect, ground: UIColor, traits: UITraitCollection) -> UIDragPreviewParameters {
        let parameters = UIDragPreviewParameters()
        // The plates' own corner (`Radius.large`, continuous): UIKit's rounded rect is continuous too.
        parameters.visiblePath = UIBezierPath(roundedRect: plate, cornerRadius: Radius.large)
        parameters.backgroundColor = ground.resolvedColor(with: traits)
        return parameters
    }

    /// The preview of an opaque plate with a ring (the strip's tab on screen): cut a little past
    /// the ring (`FixedChoices.liftedTabRingRoom`) on a clear ground. UIKit cuts a lifted view to
    /// its own rounding of the visible path, not the layer's, so a cut on the ring's outer edge
    /// thinned the ring around each corner into a second edge (two rings on a dark strip). Cut
    /// outside it, the ring is the plate's edge as drawn, and the clear room shows nothing; the
    /// plate is opaque, so it needs no ground.
    static func parameters(ringedPlate plate: CGRect) -> UIDragPreviewParameters {
        let parameters = UIDragPreviewParameters()
        let room = CGFloat(FixedChoices.liftedTabRingRoom)
        parameters.visiblePath = UIBezierPath(roundedRect: plate.insetBy(dx: -room, dy: -room), cornerRadius: Radius.large + room)
        parameters.backgroundColor = .clear
        return parameters
    }

    /// The cell's own bounds and traits, from the layout when the cell is off screen (a drop
    /// after the list scrolled), so the preview never falls back to UIKit's whole rectangle.
    static func cell(_ collectionView: UICollectionView, _ indexPath: IndexPath) -> (CGRect, UITraitCollection)? {
        if let cell = collectionView.cellForItem(at: indexPath) { return (cell.bounds, cell.traitCollection) }
        guard let attributes = collectionView.layoutAttributesForItem(at: indexPath) else { return nil }
        return (CGRect(origin: .zero, size: attributes.size), collectionView.traitCollection)
    }

    /// The tab as the finger holds it once it moves (`UIDragItem.previewProvider`, which UIKit
    /// asks for after the lift): the cell drawn as it is when the drag is asked for
    /// (`itemsForBeginning`), its close button left out, in the lifted tab's shape and fill.
    /// Drawn then, while the cell is on screen; the close button is hidden only for that drawing,
    /// inside one transaction, so the screen never shows it gone.
    ///
    /// A cell with a site icon that can land on its own (`TabDragHeldCell.landingIcon`, the strip's
    /// tab) is drawn in two parts: the icon, and the rest (plate, title and the list's ground,
    /// drawn into the picture rather than by UIKit), so a combine's landing can fade the rest and
    /// let the icon carry it into the split's icon (`TabStripViewController.performCombine`).
    static func held(_ cell: UICollectionViewCell?, _ parameters: UIDragPreviewParameters?) -> HeldTab? {
        guard let cell, let parameters, cell.bounds.width > 0, cell.bounds.height > 0 else { return nil }
        let closes = (cell as? TabDragHeldCell)?.closeControls ?? []
        let icon = (cell as? TabDragHeldCell)?.landingIcon
        let left = closes + [icon].compactMap { $0 }
        let wasHidden = left.map(\.layer.isHidden)
        let format = UIGraphicsImageRendererFormat(for: cell.traitCollection)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for view in left { view.layer.isHidden = true }
        let image = UIGraphicsImageRenderer(bounds: cell.bounds, format: format).image { cell.layer.render(in: $0.cgContext) }
        for (view, hidden) in zip(left, wasHidden) { view.layer.isHidden = hidden }
        CATransaction.commit()
        guard let icon, !icon.layer.isHidden, icon.bounds.width > 0 else {
            return HeldTab(rest: nil, iconFrame: nil) { UIDragPreview(view: UIImageView(image: image), parameters: parameters) }
        }
        // Whole, even when a cut edge had faded it (`StripDividing.setEdgeFade`).
        let iconAlpha = icon.layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        icon.layer.opacity = 1
        let iconImage = UIGraphicsImageRenderer(bounds: icon.bounds, format: format).image { icon.layer.render(in: $0.cgContext) }
        icon.layer.opacity = iconAlpha
        CATransaction.commit()
        let view = UIView(frame: cell.bounds)
        let rest = UIView(frame: view.bounds)
        view.addSubview(rest)
        // The list's ground, which UIKit would draw behind the whole picture, goes in the rest:
        // it fades with the plate.
        let own = parameters.copy() as? UIDragPreviewParameters ?? parameters
        if let ground = parameters.backgroundColor, ground.cgColor.alpha > 0 {
            let fill = UIView(frame: parameters.visiblePath.bounds)
            fill.backgroundColor = ground
            fill.layer.cornerRadius = Radius.large
            fill.layer.cornerCurve = .continuous
            rest.addSubview(fill)
            own.backgroundColor = .clear
        }
        rest.addSubview(UIImageView(image: image))
        let iconView = UIImageView(image: iconImage)
        iconView.frame = icon.convert(icon.bounds, to: cell)
        view.addSubview(iconView)
        return HeldTab(rest: rest, iconFrame: iconView.frame, size: view.bounds.size) { UIDragPreview(view: view, parameters: own) }
    }

    /// The same shape for the menu a long press opens before the drag: the tab lifts once, in
    /// its own shape, whether it then shows its menu or moves.
    static func targeted(_ cell: UICollectionViewCell?, _ parameters: UIPreviewParameters) -> UITargetedPreview? {
        cell.map { UITargetedPreview(view: $0, parameters: parameters) }
    }
}

/// The tab a drag holds: its preview, and when drawn in two parts (`TabDragPreview.held`) the
/// part around its icon, which a landing fades, and the icon's frame in the preview.
struct HeldTab {
    let rest: UIView?
    let iconFrame: CGRect?
    var size: CGSize = .zero
    let provider: () -> UIDragPreview?
}

/// A strip or sidebar cell with close buttons (a split's entry has one per half), which the tab
/// held in a drag leaves out.
protocol TabDragHeldCell: UICollectionViewCell {
    var closeControls: [UIView] { get }
    /// The site icon that carries a combine's landing on its own (the strip's tab); nil draws the
    /// held tab as one picture.
    var landingIcon: UIView? { get }
}

extension TabDragHeldCell {
    var landingIcon: UIView? { nil }
}

extension TabStripViewController {
    /// The tab the finger holds once it moves: the strip's plate without its close button, its
    /// icon apart for a combine's landing.
    func heldTab(at indexPath: IndexPath) -> HeldTab? {
        TabDragPreview.held(collectionView.cellForItem(at: indexPath), liftedTab(at: indexPath))
    }

    public func collectionView(
        _ collectionView: UICollectionView, dragPreviewParametersForItemAt indexPath: IndexPath
    ) -> UIDragPreviewParameters? {
        liftedTab(at: indexPath)
    }

    public func collectionView(
        _ collectionView: UICollectionView, dropPreviewParametersForItemAt indexPath: IndexPath
    ) -> UIDragPreviewParameters? {
        liftedTab(at: indexPath)
    }

    public func collectionView(
        _ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
        highlightPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
        liftedTab(at: indexPath).flatMap { TabDragPreview.targeted(collectionView.cellForItem(at: indexPath), $0) }
    }

    public func collectionView(
        _ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
        liftedTab(at: indexPath).flatMap { TabDragPreview.targeted(collectionView.cellForItem(at: indexPath), $0) }
    }

    /// The strip's plate: 30 pt high in the middle of the 44 pt cell (`TabStripCell`). The strip
    /// is drawn dark while private (`setPrivate`); its ground is then Night.
    private func liftedTab(at indexPath: IndexPath) -> UIDragPreviewParameters? {
        guard let (bounds, traits) = TabDragPreview.cell(collectionView, indexPath) else { return nil }
        let plate = bounds.insetBy(dx: 0, dy: max(0, (bounds.height - Self.tabHeight) / 2))
        if (collectionView.cellForItem(at: indexPath) as? TabStripCell)?.showsOpaquePlate == true {
            return TabDragPreview.parameters(ringedPlate: plate)
        }
        let ground = view.overrideUserInterfaceStyle == .dark ? Palette.night : Palette.background
        return TabDragPreview.parameters(plate: plate, ground: ground, traits: traits)
    }
}

extension SideTabsViewController {
    /// The tab the finger holds once it moves: the row's mark without its close button.
    func heldTab(at indexPath: IndexPath) -> (() -> UIDragPreview?)? {
        TabDragPreview.held(collectionView.cellForItem(at: indexPath), liftedTab(at: indexPath))?.provider
    }

    public func collectionView(
        _ collectionView: UICollectionView, dragPreviewParametersForItemAt indexPath: IndexPath
    ) -> UIDragPreviewParameters? {
        liftedTab(at: indexPath)
    }

    public func collectionView(
        _ collectionView: UICollectionView, dropPreviewParametersForItemAt indexPath: IndexPath
    ) -> UIDragPreviewParameters? {
        liftedTab(at: indexPath)
    }

    public func collectionView(
        _ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
        highlightPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
        liftedTab(at: indexPath).flatMap { TabDragPreview.targeted(collectionView.cellForItem(at: indexPath), $0) }
    }

    public func collectionView(
        _ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
        liftedTab(at: indexPath).flatMap { TabDragPreview.targeted(collectionView.cellForItem(at: indexPath), $0) }
    }

    /// The sidebar's plate: the row's selection mark, as wide as the sidebar shows the row
    /// (`SideTabMetrics.markFrame`), so a rail lifts the tile's square and Expanded the whole row.
    /// The column is drawn dark while private (`setPrivate`); its ground is then its own.
    private func liftedTab(at indexPath: IndexPath) -> UIDragPreviewParameters? {
        guard let (bounds, traits) = TabDragPreview.cell(collectionView, indexPath) else { return nil }
        let plate = SideTabMetrics.placed(
            SideTabMetrics.markFrame(rowHeight: bounds.height, visibleWidth: visibleWidth), inRowWidth: bounds.width,
            rightToLeft: collectionView.effectiveUserInterfaceLayoutDirection == .rightToLeft
        )
        let ground = view.overrideUserInterfaceStyle == .dark ? Palette.privateBackground : Palette.background
        return TabDragPreview.parameters(plate: plate, ground: ground, traits: traits)
    }
}
#endif
