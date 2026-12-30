#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The lifted tab of the strip and the sidebar (docs/decisions.md, "The lifted tab").
///
/// Left to itself UIKit lifts the whole cell, an opaque rectangle the size of the touch target. The
/// lifted tab is the tab's plate alone, in its own rounded shape, on a solid fill of the list's own
/// ground, so it reads as one object above any page.
///
/// Once the tab moves, the finger holds a picture of it without its close button. The × is hidden
/// for that one drawing only; the cell on screen keeps it.
enum TabDragPreview {
    /// `plate` in the cell's coordinates; `ground`, the list's, resolved for `traits`.
    static func parameters(plate: CGRect, ground: UIColor, traits: UITraitCollection) -> UIDragPreviewParameters {
        let parameters = UIDragPreviewParameters()
        // The plates' own corner (`Radius.large`, continuous): UIKit's rounded rect is continuous too.
        parameters.visiblePath = UIBezierPath(roundedRect: plate, cornerRadius: Radius.large)
        parameters.backgroundColor = ground.resolvedColor(with: traits)
        return parameters
    }

    /// The preview of an opaque plate with a ring: cut a little past the ring
    /// (`FixedChoices.liftedTabRingRoom`) on a clear ground. UIKit cuts a lifted view to its own
    /// rounding of the visible path, not the layer's, so a cut on the ring's outer edge thins the
    /// ring around each corner into a second edge.
    static func parameters(ringedPlate plate: CGRect) -> UIDragPreviewParameters {
        let parameters = UIDragPreviewParameters()
        let room = CGFloat(FixedChoices.liftedTabRingRoom)
        parameters.visiblePath = UIBezierPath(roundedRect: plate.insetBy(dx: -room, dy: -room), cornerRadius: Radius.large + room)
        parameters.backgroundColor = .clear
        return parameters
    }

    /// From the layout when the cell is off screen (a drop after the list scrolled), so the preview
    /// never falls back to UIKit's whole rectangle.
    static func cell(_ collectionView: UICollectionView, _ indexPath: IndexPath) -> (CGRect, UITraitCollection)? {
        if let cell = collectionView.cellForItem(at: indexPath) { return (cell.bounds, cell.traitCollection) }
        guard let attributes = collectionView.layoutAttributesForItem(at: indexPath) else { return nil }
        return (CGRect(origin: .zero, size: attributes.size), collectionView.traitCollection)
    }

    /// The tab as the finger holds it once it moves (`UIDragItem.previewProvider`, which UIKit asks
    /// for after the lift). Drawn at `itemsForBeginning`, while the cell is on screen; the close
    /// button is hidden only for that drawing, inside one transaction, so the screen never shows it
    /// gone.
    ///
    /// A cell with a `landingIcon` also gets a picture of that icon alone: armed over a tab to
    /// combine, the held tab becomes its icon, which then lands in the split's (`TabStripCombine`).
    /// A drag's preview is a picture UIKit takes, so a change mid-flight has to be a new preview.
    static func held(_ cell: UICollectionViewCell?, _ parameters: UIDragPreviewParameters?) -> HeldTab? {
        guard let cell, let parameters, cell.bounds.width > 0, cell.bounds.height > 0 else { return nil }
        let closes = (cell as? TabDragHeldCell)?.closeControls ?? []
        let wasHidden = closes.map(\.layer.isHidden)
        // The icon whole in both pictures, even when a cut edge had faded it.
        let landing = (cell as? TabDragHeldCell)?.landingIcon
        let landingAlpha = landing?.layer.opacity ?? 1
        let format = UIGraphicsImageRendererFormat(for: cell.traitCollection)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for close in closes { close.layer.isHidden = true }
        landing?.layer.opacity = 1
        let image = UIGraphicsImageRenderer(bounds: cell.bounds, format: format).image { cell.layer.render(in: $0.cgContext) }
        let iconImage = landing.map { icon in
            UIGraphicsImageRenderer(bounds: icon.bounds, format: format).image { icon.layer.render(in: $0.cgContext) }
        }
        for (close, hidden) in zip(closes, wasHidden) { close.layer.isHidden = hidden }
        landing?.layer.opacity = landingAlpha
        CATransaction.commit()
        let whole: () -> UIDragPreview? = { UIDragPreview(view: UIImageView(image: image), parameters: parameters) }
        guard let icon = landing, let iconImage, !icon.isHidden, icon.bounds.width > 0 else {
            return HeldTab(whole: whole, icon: nil)
        }
        let iconParameters = UIDragPreviewParameters()
        let corner = (icon.bounds.width * CGFloat(FixedChoices.siteIconCornerShare)).rounded()
        iconParameters.visiblePath = UIBezierPath(roundedRect: icon.bounds, cornerRadius: corner)
        iconParameters.backgroundColor = .clear
        return HeldTab(whole: whole) { UIDragPreview(view: UIImageView(image: iconImage), parameters: iconParameters) }
    }

    /// The same shape for the menu a long press opens before the drag, so the tab lifts once.
    static func targeted(_ cell: UICollectionViewCell?, _ parameters: UIPreviewParameters) -> UITargetedPreview? {
        cell.map { UITargetedPreview(view: $0, parameters: parameters) }
    }
}

struct HeldTab {
    let whole: () -> UIDragPreview?
    let icon: (() -> UIDragPreview?)?
}

/// A strip or sidebar cell with close buttons, which the tab held in a drag leaves out.
protocol TabDragHeldCell: UICollectionViewCell {
    var closeControls: [UIView] { get }
    /// The site icon that carries a combine's landing on its own; nil draws the held tab as one
    /// picture.
    var landingIcon: UIView? { get }
}

extension TabDragHeldCell {
    var landingIcon: UIView? { nil }
}

extension TabStripViewController {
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

    /// 30 pt high in the middle of the 44 pt cell. The strip is drawn dark while private; its
    /// ground is then Coal.
    private func liftedTab(at indexPath: IndexPath) -> UIDragPreviewParameters? {
        guard let (bounds, traits) = TabDragPreview.cell(collectionView, indexPath) else { return nil }
        let plate = bounds.insetBy(dx: 0, dy: max(0, (bounds.height - Self.tabHeight) / 2))
        if (collectionView.cellForItem(at: indexPath) as? TabStripCell)?.showsOpaquePlate == true {
            return TabDragPreview.parameters(ringedPlate: plate)
        }
        let ground = view.overrideUserInterfaceStyle == .dark ? Palette.coal : Palette.background
        return TabDragPreview.parameters(plate: plate, ground: ground, traits: traits)
    }
}

extension SideTabsViewController {
    func heldTab(at indexPath: IndexPath) -> (() -> UIDragPreview?)? {
        TabDragPreview.held(collectionView.cellForItem(at: indexPath), liftedTab(at: indexPath))?.whole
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

    /// The row's selection mark, as wide as the sidebar shows the row, so a rail lifts the tile's
    /// square and Expanded the whole row.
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
