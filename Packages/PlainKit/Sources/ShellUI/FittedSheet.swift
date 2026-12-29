#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// A bottom sheet sized to its content: one detent at the content's height (never past the
/// screen's room; the content scrolls beyond it), the grabber, and the same form on a phone on its
/// side, where it takes at most `FixedChoices.compactHeightSheetFraction` of the room so the page
/// shows above it. UIKit draws a sheet full screen in compact height unless it prefers the edge
/// (`prefersEdgeAttachedInCompactHeight`, default false): the page sheet then covered the whole
/// window with paper on an iPhone on its side, its rows at the top, and a tap outside it landed on
/// it (fix-page-sheet-landscape, 2026-12-11). Edge-attached, it keeps its height, its grabber, the
/// swipe down and the tap outside, as upright.
///
/// Upright, a sheet that would fill the room stops `FixedChoices.fittedSheetTopGap` short of its
/// top, so its handle sits clear of the strip where iOS starts its own pull-down
/// (sheet-handle-room, 2026-12-21). It also stays below the system's clock and battery ring where
/// they stand in a side column (the Duo's outer screen): iOS draws them over the sheet, and on a
/// tall one they hid Reload (duo-ax-layout, 2026-12-21).
///
/// Every content-sized UIKit sheet goes through here. Sheets with a `.large` detent (Messages'
/// Info, Send in Plain, a person's card) grow to the whole screen by design and keep UIKit's form.
extension UISheetPresentationController {
    static let fittedIdentifier = Detent.Identifier("fitted")

    /// Sizes the sheet to `height()` (the content's height at the sheet's width, or nil while
    /// unknown: then the most the screen allows), asked with the most the sheet may have.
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

    /// The most a sheet's detent may be in `window` with its top below what the system draws there.
    /// The sheet's controller reads it in its layout pass too and asks for the detent again when it
    /// changes (`PageSheetController`): UIKit does not watch what a detent reads.
    static func roomBelowSystemItems(in window: UIWindow?) -> CGFloat? {
        guard let window else { return nil }
        return roomBelowSystemItems(
            windowHeight: window.bounds.height, safeBottom: window.safeAreaInsets.bottom,
            regions: window.occlusions
        )
    }

    /// The detent whose sheet starts where the lowest of the system's `regions` in the window's top
    /// half ends; nil without one. UIKit adds the bottom safe area to a detent and floats the sheet
    /// `FixedChoices.floatingSheetInset` above the window's edge.
    nonisolated static func roomBelowSystemItems(windowHeight: CGFloat, safeBottom: CGFloat, regions: [CGRect]) -> CGFloat? {
        regions.filter { $0.midY < windowHeight / 2 }.map(\.maxY).max().map {
            windowHeight - $0 - safeBottom - FixedChoices.floatingSheetInset
        }
    }

    /// The fitted detent: the content's height, up to the room less what stays clear above it.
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
