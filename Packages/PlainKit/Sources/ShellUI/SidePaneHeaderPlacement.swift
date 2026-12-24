import BrowserCore
import CoreGraphics
import Foundation

// Where the side pane's header sits against the top bar and the system's status items, as plain
// values free of UIKit so `swift test` checks every width on macOS. Owner, 2026-12-09, the Duo's
// inner screen in landscape with the pane open: "the side pane top bar wastes too much space; it
// should be on the same line as the address bar on top and have the phone status icons work with
// our design". The header shares the bar's row with the status items, ending before them, wherever
// the room beside them holds it; docs/decisions.md, "The side pane's header on the status line".

/// The side pane's header: the picker and its two buttons (expand and close), placed against the
/// top bar's row (`TopChromeGeometry`) and the status items' corner. One row, never split: where
/// it does not fit beside the items it sits under them, whole (design review, 2026-12-09: expand
/// and close alone beside the clock read as the system's and left the picker under them).
struct SidePaneHeaderPlacement: Equatable {
    enum Arrangement: String, Equatable {
        /// Nothing over the column: the header on the top bar's row.
        case barRow
        /// The status items over the column's trailing end: the whole header on their row (the
        /// bar's row), ending `FixedChoices.sidePaneStatusItemsGap` before them.
        case statusLine
        /// No room beside the status items for the picker's glyphs and both buttons: the header
        /// under them.
        case underStatusItems
        /// The top bar is over the column (the pane with the whole width, or the divider dragged
        /// past the page's minimum): the header under its row.
        case underBar
    }

    var arrangement: Arrangement
    /// The header's top, from the column's top.
    var top: CGFloat
    /// How far the header's trailing end keeps in from the column's trailing edge on the status
    /// line, clear of the items; 0 elsewhere.
    var trailingClearance: CGFloat

    /// Between the header's end (the close button's target) and the status items: more than the
    /// bar's own `cornerGap`, so the pane's close reads as the pane's, not the clock's.
    static var statusItemsGap: CGFloat { CGFloat(FixedChoices.sidePaneStatusItemsGap) }

    /// The placement for a column shown at `shown` (screen coordinates, physical left to right)
    /// under the bar described by `geometry`.
    /// - Parameters:
    ///   - barOverColumn: the top bar's lane reaches over the column.
    ///   - rightToLeft: the layout runs right to left (the column's trailing edge is its left).
    ///   - headerWidth: the header's width with the picker's glyphs at full size (no word) and
    ///     both buttons, from the column's leading edge (`SidePaneController.headerRoom`).
    ///   - holdsBelow: the divider is moving and the header is under the items: it stays there
    ///     until the pane rests, so a drag across the line moves it once, at the rest, not back
    ///     and forth; a drag that narrows still takes it down as soon as it no longer fits.
    static func make(
        geometry: TopChromeGeometry, shown: CGRect, barOverColumn: Bool, rightToLeft: Bool,
        headerWidth: CGFloat, holdsBelow: Bool = false
    ) -> SidePaneHeaderPlacement {
        if barOverColumn {
            return Self(arrangement: .underBar, top: geometry.rowBottom + TopChromeGeometry.gap, trailingClearance: 0)
        }
        guard let corner = geometry.corner, corner.maxX > shown.minX, corner.minX < shown.maxX else {
            return Self(arrangement: .barRow, top: geometry.rowTop, trailingClearance: 0)
        }
        let under = Self(
            arrangement: .underStatusItems, top: max(geometry.rowBottom, corner.maxY) + TopChromeGeometry.gap, trailingClearance: 0
        )
        // The items keep to the column's trailing end (its right, or its left in right-to-left);
        // over its leading end (the seam) nothing on the line would read as the pane's.
        let onRight = corner.midX >= shown.midX
        guard onRight != rightToLeft, !holdsBelow else { return under }
        let clearance = max(0, onRight
            ? shown.maxX - corner.minX + statusItemsGap
            : corner.maxX - shown.minX + statusItemsGap)
        guard shown.width - clearance >= headerWidth else { return under }
        return Self(arrangement: .statusLine, top: geometry.rowTop, trailingClearance: clearance)
    }
}
