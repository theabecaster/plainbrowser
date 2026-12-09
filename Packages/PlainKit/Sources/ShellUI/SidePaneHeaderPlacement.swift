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
/// top bar's row (`TopChromeGeometry`) and the status items' corner.
struct SidePaneHeaderPlacement: Equatable {
    enum Arrangement: String, Equatable {
        /// Nothing over the column: the header on the top bar's row.
        case barRow
        /// The status items over the column's trailing end: the whole header on their row (the
        /// bar's row), ending `TopChromeGeometry.cornerGap` before them.
        case statusLine
        /// The room beside the status items holds the two buttons but not the picker: the buttons
        /// on the status line just before the items, the picker on its own row under them, the
        /// header's whole width.
        case buttonsOnStatusLine
        /// No room beside the status items even for the buttons: the header under them.
        case underStatusItems
        /// The top bar is over the column (the pane with the whole width, or the divider dragged
        /// past the page's minimum): the header under its row.
        case underBar

        /// The status items sit over the column, beside or above the header.
        var isBesideStatusItems: Bool { self == .statusLine || self == .buttonsOnStatusLine || self == .underStatusItems }
    }

    var arrangement: Arrangement
    /// The header's top (the picker's row), from the column's top.
    var top: CGFloat
    /// The two buttons' row top: the header's, or the status line's.
    var buttonsTop: CGFloat
    /// How far the header's trailing end (`statusLine`) or the buttons' (`buttonsOnStatusLine`)
    /// keep in from the column's trailing edge, past where they would sit without the status items.
    var trailingClearance: CGFloat
    /// From the column's leading edge to the buttons' trailing end on the status line
    /// (`buttonsOnStatusLine`): the column's width less `trailingClearance`. 0 otherwise.
    var buttonsEnd: CGFloat = 0

    /// The placement for a column shown at `shown` (screen coordinates, physical left to right)
    /// under the bar described by `geometry`.
    /// - Parameters:
    ///   - barOverColumn: the top bar's lane reaches over the column.
    ///   - rightToLeft: the layout runs right to left (the column's trailing edge is its left).
    ///   - headerWidth: the header's width with the picker's glyphs at full size (no word) and the
    ///     buttons beside them, plus the column's margins (`SidePaneController.headerRoom`).
    ///   - buttonsWidth: the same for the buttons alone, with the column's leading margin.
    static func make(
        geometry: TopChromeGeometry, shown: CGRect, barOverColumn: Bool, rightToLeft: Bool,
        headerWidth: CGFloat, buttonsWidth: CGFloat
    ) -> SidePaneHeaderPlacement {
        if barOverColumn {
            let top = geometry.rowBottom + TopChromeGeometry.gap
            return Self(arrangement: .underBar, top: top, buttonsTop: top, trailingClearance: 0)
        }
        guard let corner = geometry.corner, corner.maxX > shown.minX, corner.minX < shown.maxX else {
            return Self(arrangement: .barRow, top: geometry.rowTop, buttonsTop: geometry.rowTop, trailingClearance: 0)
        }
        let under = max(geometry.rowBottom, corner.maxY) + TopChromeGeometry.gap
        let fallback = Self(arrangement: .underStatusItems, top: under, buttonsTop: under, trailingClearance: 0)
        // The items keep to the column's trailing end (its right, or its left in right-to-left);
        // over its leading end (the seam) nothing on the line would read as the pane's.
        let onRight = corner.midX >= shown.midX
        guard onRight != rightToLeft else { return fallback }
        let clearance = max(0, onRight
            ? shown.maxX - corner.minX + TopChromeGeometry.cornerGap
            : corner.maxX - shown.minX + TopChromeGeometry.cornerGap)
        let room = shown.width - clearance
        if room >= headerWidth {
            return Self(arrangement: .statusLine, top: geometry.rowTop, buttonsTop: geometry.rowTop, trailingClearance: clearance)
        }
        if room >= buttonsWidth {
            return Self(
                arrangement: .buttonsOnStatusLine, top: under, buttonsTop: geometry.rowTop, trailingClearance: clearance,
                buttonsEnd: room
            )
        }
        return fallback
    }
}
