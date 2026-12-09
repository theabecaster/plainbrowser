import BrowserCore
import CoreGraphics
@testable import ShellUI
import Testing

/// The side pane's header against the top bar's row and the status items (owner, 2026-12-09, the
/// Duo's inner screen in landscape: "the side pane top bar wastes too much space; it should be on
/// the same line as the address bar on top"). The device's numbers: the status items' region
/// x 807–951 (landscape) or 525–669 (portrait), y 0–82, as Device Hub's simulator reports it.
@MainActor
struct SidePaneHeaderPlacementTests {
    static func bar(width: CGFloat) throws -> TopChromeGeometry {
        let region = StatusCorner.Region(frame: CGRect(x: width - 144, y: 0, width: 144, height: 82))
        let corner = try #require(StatusCorner.statusRegion(in: [region], width: width, safeTop: 82))
        return TopChromeGeometry(width: width, safeTop: 82, corner: corner, stripHeight: 0)
    }

    /// What `SidePaneController.headerRoom` gives with four sections and a 20 pt glyph.
    static let margin = CGFloat(FixedChoices.sidePaneMargin)
    static let header = margin + max(
        CGFloat(FixedChoices.sidePaneMinimumWidth) - margin - CGFloat(FixedChoices.sidePaneHeaderTrailing),
        SidePanePickerLayout.glyphsWidth(count: 4, glyph: 20) - CGFloat(FixedChoices.sidePanePickerOverlap)
            + 2 * 44 - CGFloat(FixedChoices.sidePaneHeaderButtonOverlap)
    )
    static let gap = SidePaneHeaderPlacement.statusItemsGap

    static func place(
        _ bar: TopChromeGeometry, column: CGRect, barOver: Bool = false, rightToLeft: Bool = false, holdsBelow: Bool = false
    ) -> SidePaneHeaderPlacement {
        SidePaneHeaderPlacement.make(
            geometry: bar, shown: column, barOverColumn: barOver, rightToLeft: rightToLeft, headerWidth: header,
            holdsBelow: holdsBelow
        )
    }

    @Test func halfInLandscapeSharesTheStatusItemsRow() throws {
        let bar = try Self.bar(width: 951)
        let half = CGRect(x: 475.5, y: 0, width: 475.5, height: 669)
        let placement = Self.place(bar, column: half)
        #expect(placement.arrangement == .statusLine)
        #expect(placement.top == bar.rowTop, "level with the address bar's row")
        // The header ends the pane's gap before the status items, wider than the bar's own.
        let corner = try #require(bar.corner)
        let headerEnd = half.maxX - placement.trailingClearance
        #expect(abs(corner.minX - headerEnd - Self.gap) < 0.01)
        #expect(Self.gap > TopChromeGeometry.cornerGap)
        #expect(half.width - placement.trailingClearance >= Self.header, "the picker's glyphs and both buttons fit")
    }

    @Test func narrowAndUprightKeepTheWholeHeaderUnderTheItems() throws {
        // Landscape Narrow (30%, 285 pt) and upright (250 pt): no room for the whole header
        // beside the items, so all of it goes under them, one row, as before.
        for (width, paneWidth) in [(CGFloat(951), CGFloat(285.5)), (669, 250)] {
            let bar = try Self.bar(width: width)
            let corner = try #require(bar.corner)
            let column = CGRect(x: width - paneWidth, y: 0, width: paneWidth, height: 600)
            let placement = Self.place(bar, column: column)
            #expect(placement.arrangement == .underStatusItems, "\(width)")
            #expect(placement.top == max(bar.rowBottom, corner.maxY) + TopChromeGeometry.gap, "\(width)")
            #expect(placement.trailingClearance == 0, "\(width): the header to the column's edge")
        }
    }

    @Test func theThresholdIsTheHeadersRoom() throws {
        let bar = try Self.bar(width: 951)
        let corner = try #require(bar.corner)
        let clearance = 951 - corner.minX + Self.gap
        let fits = CGRect(x: 951 - clearance - Self.header, y: 0, width: clearance + Self.header, height: 600)
        #expect(Self.place(bar, column: fits).arrangement == .statusLine)
        let short = CGRect(x: fits.minX + 1, y: 0, width: fits.width - 1, height: 600)
        #expect(Self.place(bar, column: short).arrangement == .underStatusItems)
    }

    @Test func aMovingDividerHoldsTheHeaderUnderTheItemsUntilTheRest() throws {
        // Widening past the line while the divider moves keeps the header under the items; the
        // rest brings it up. Narrowing takes it down as soon as it no longer fits.
        let bar = try Self.bar(width: 951)
        let half = CGRect(x: 475.5, y: 0, width: 475.5, height: 669)
        #expect(Self.place(bar, column: half, holdsBelow: true).arrangement == .underStatusItems)
        #expect(Self.place(bar, column: half, holdsBelow: false).arrangement == .statusLine)
        let narrow = CGRect(x: 665.5, y: 0, width: 285.5, height: 669)
        #expect(Self.place(bar, column: narrow).arrangement == .underStatusItems)
    }

    @Test func nothingOverTheColumnKeepsTheBarsRow() throws {
        // Right-to-left the pane sits at the left edge, away from the items at the right.
        let bar = try Self.bar(width: 951)
        let left = CGRect(x: 0, y: 0, width: 475.5, height: 669)
        let placement = Self.place(bar, column: left, rightToLeft: true)
        #expect(placement.arrangement == .barRow)
        #expect(placement.top == bar.rowTop)
        #expect(placement.trailingClearance == 0)
        // A status bar across the width (an iPad): no corner, the bar's row.
        let iPad = TopChromeGeometry(width: 1376, safeTop: 24, corner: nil, stripHeight: 0)
        let column = CGRect(x: 963, y: 0, width: 413, height: 1000)
        #expect(Self.place(iPad, column: column).arrangement == .barRow)
        #expect(Self.place(iPad, column: column).top == iPad.rowTop)
    }

    @Test func underTheBarWhereItSpansTheColumn() throws {
        let bar = try Self.bar(width: 951)
        let full = CGRect(x: 0, y: 0, width: 951, height: 669)
        let placement = Self.place(bar, column: full, barOver: true)
        #expect(placement.arrangement == .underBar)
        #expect(placement.top == bar.rowBottom + TopChromeGeometry.gap)
    }

    @Test func itemsAtTheColumnsLeadingEndDropTheHeaderUnderThem() throws {
        // Right-to-left with the items over the column's leading end (the seam side): nothing
        // on the line would read as the pane's, so the header goes under them.
        let bar = try Self.bar(width: 951)
        let column = CGRect(x: 600, y: 0, width: 351, height: 669)
        #expect(Self.place(bar, column: column, rightToLeft: true).arrangement == .underStatusItems)
    }
}
