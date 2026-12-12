#if canImport(UIKit)
import BrowserCore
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
/// Every content-sized UIKit sheet goes through here. Sheets with a `.large` detent (Messages'
/// Info, Send in Plain, a person's card) grow to the whole screen by design and keep UIKit's form.
extension UISheetPresentationController {
    static let fittedIdentifier = Detent.Identifier("fitted")

    /// Sizes the sheet to `height()` (the content's height at the sheet's width, or nil while
    /// unknown: then the most the screen allows).
    func fitContent(_ height: @escaping @MainActor () -> CGFloat?) {
        prefersGrabberVisible = true
        detents = [.custom(identifier: Self.fittedIdentifier) { context in
            var room = context.maximumDetentValue
            if context.containerTraitCollection.verticalSizeClass == .compact {
                room *= FixedChoices.compactHeightSheetFraction
            }
            guard let height = height() else { return room }
            return min(height, room)
        }]
        prefersScrollingExpandsWhenScrolledToEdge = false
        prefersEdgeAttachedInCompactHeight = true
    }
}
#endif
