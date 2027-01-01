#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// A bottom sheet sized to its content, for every content-sized UIKit sheet. On a phone on its side it takes at most
/// `FixedChoices.compactHeightSheetFraction` of the room: UIKit draws a sheet full screen in compact height unless
/// `prefersEdgeAttachedInCompactHeight` is set.
///
/// Upright, a sheet that would fill the room stops `FixedChoices.fittedSheetTopGap` short of its top, clear of the strip where iOS
/// starts its own pull-down, and below the clock and battery where they stand in a side column (iOS draws them over the sheet).
extension UISheetPresentationController {
    static let fittedIdentifier = Detent.Identifier("fitted")

    /// `height` gets the most the sheet may have; nil while unknown: then the most the screen allows.
    func fitContent(_ height: @escaping @MainActor (_ room: CGFloat) -> CGFloat?) {
        prefersGrabberVisible = true
        detents = [.custom(identifier: Self.fittedIdentifier) { [weak self] context in
            let most = Self.fittedHeight(
                content: nil, room: context.maximumDetentValue,
                compactHeight: context.containerTraitCollection.verticalSizeClass == .compact,
                belowSystemItems: Self.roomBelowSystemItems(in: self?.containerView?.window)
            )
            return min(height(most) ?? most, most)
        }]
        prefersScrollingExpandsWhenScrolledToEdge = false
        prefersEdgeAttachedInCompactHeight = true
    }

    /// UIKit does not watch what a detent reads, so the sheet's controller asks for the detent again when this changes
    /// (`PageSheetController`).
    static func roomBelowSystemItems(in window: UIWindow?) -> CGFloat? {
        guard let window else { return nil }
        return roomBelowSystemItems(
            windowHeight: window.bounds.height, safeBottom: window.safeAreaInsets.bottom,
            regions: window.occlusions
        )
    }

    /// The detent whose sheet starts where the lowest of the system's `regions` in the window's top half ends; nil without one. UIKit adds
    /// the bottom safe area to a detent and floats the sheet `FixedChoices.floatingSheetInset` above the window's edge.
    nonisolated static func roomBelowSystemItems(windowHeight: CGFloat, safeBottom: CGFloat, regions: [CGRect]) -> CGFloat? {
        regions.filter { $0.midY < windowHeight / 2 }.map(\.maxY).max().map {
            windowHeight - $0 - safeBottom - FixedChoices.floatingSheetInset
        }
    }

    nonisolated static func fittedHeight(
        content: CGFloat?, room: CGFloat, compactHeight: Bool, belowSystemItems: CGFloat? = nil
    ) -> CGFloat {
        let most = compactHeight
            ? room * FixedChoices.compactHeightSheetFraction
            : min(room - FixedChoices.fittedSheetTopGap, belowSystemItems ?? .infinity)
        return max(0, min(content ?? most, most))
    }
}
#endif
