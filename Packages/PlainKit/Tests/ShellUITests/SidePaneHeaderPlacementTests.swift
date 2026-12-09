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
    static let buttons = 2 * 44 - CGFloat(FixedChoices.sidePaneHeaderButtonOverlap)
    static let header = margin + max(
        CGFloat(FixedChoices.sidePaneMinimumWidth) - margin - CGFloat(FixedChoices.sidePaneHeaderTrailing),
        SidePanePickerLayout.glyphsWidth(count: 4, glyph: 20) - CGFloat(FixedChoices.sidePanePickerOverlap) + buttons
    )

    static func place(
        _ bar: TopChromeGeometry, column: CGRect, barOver: Bool = false, rightToLeft: Bool = false
    ) -> SidePaneHeaderPlacement {
        SidePaneHeaderPlacement.make(
            geometry: bar, shown: column, barOverColumn: barOver, rightToLeft: rightToLeft,
            headerWidth: header, buttonsWidth: margin + buttons
        )
    }

    @Test func halfInLandscapeSharesTheStatusItemsRow() throws {
        let bar = try Self.bar(width: 951)
        let half = CGRect(x: 475.5, y: 0, width: 475.5, height: 669)
        let placement = Self.place(bar, column: half)
        #expect(placement.arrangement == .statusLine)
        #expect(placement.top == bar.rowTop, "level with the address bar's row")
        #expect(placement.buttonsTop == bar.rowTop)
        // The header ends the bar's own gap before the status items, as the bar's buttons do.
        let headerEnd = half.maxX - placement.trailingClearance
        let corner = try #require(bar.corner)
        #expect(abs(corner.minX - headerEnd - TopChromeGeometry.cornerGap) < 0.01)
        #expect(half.width - placement.trailingClearance >= Self.header, "the picker's glyphs and both buttons fit")
    }

    @Test func narrowPutsTheButtonsOnTheStatusLineAndThePickerUnderThem() throws {
        for (width, paneWidth) in [(CGFloat(951), CGFloat(285.5)), (669, 250)] {
            let bar = try Self.bar(width: width)
            let column = CGRect(x: width - paneWidth, y: 0, width: paneWidth, height: 600)
            let placement = Self.place(bar, column: column)
            #expect(placement.arrangement == .buttonsOnStatusLine, "\(width): no room for the picker beside the items")
            #expect(placement.buttonsTop == bar.rowTop, "\(width): expand and close on the status line")
            let corner = try #require(bar.corner)
            #expect(placement.top == max(bar.rowBottom, corner.maxY) + TopChromeGeometry.gap, "\(width): the picker under the items")
            let buttonsEnd = column.maxX - placement.trailingClearance
            #expect(abs(column.minX + placement.buttonsEnd - buttonsEnd) < 0.01, "\(width): measured from the column's leading edge")
            #expect(buttonsEnd - Self.buttons >= column.minX + Self.margin, "\(width): the buttons inside the column")
            #expect(buttonsEnd <= corner.minX - TopChromeGeometry.cornerGap + 0.01, "\(width): clear of the status items")
        }
    }

    @Test func theThresholdIsTheHeadersRoom() throws {
        let bar = try Self.bar(width: 951)
        let corner = try #require(bar.corner)
        let clearance = 951 - corner.minX + TopChromeGeometry.cornerGap
        let fits = CGRect(x: 951 - clearance - Self.header, y: 0, width: clearance + Self.header, height: 600)
        #expect(Self.place(bar, column: fits).arrangement == .statusLine)
        let short = fits.insetBy(dx: 0.5, dy: 0).offsetBy(dx: 0.5, dy: 0)
        #expect(Self.place(bar, column: short).arrangement == .buttonsOnStatusLine)
        let tiny = CGRect(x: 951 - clearance - Self.margin - Self.buttons + 1, y: 0, width: clearance + Self.margin + Self.buttons - 1, height: 600)
        #expect(Self.place(bar, column: tiny).arrangement == .underStatusItems, "not even the buttons: under the items")
    }

    @Test func aDragThinnerThanTheMinimumKeepsTheButtonsClearOfTheItems() throws {
        // The divider holds the pane at 230 pt (under its 250 pt minimum, short of closing): the
        // buttons still end before the status items, wherever the header's own width stops.
        let bar = try Self.bar(width: 951)
        let corner = try #require(bar.corner)
        let column = CGRect(x: 951 - 230, y: 0, width: 230, height: 669)
        let placement = Self.place(bar, column: column)
        #expect(placement.arrangement == .buttonsOnStatusLine)
        #expect(column.minX + placement.buttonsEnd <= corner.minX - TopChromeGeometry.cornerGap + 0.01)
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
        #expect(!placement.arrangement.isBesideStatusItems)
    }

    @Test func itemsAtTheColumnsLeadingEndDropTheHeaderUnderThem() throws {
        // Right-to-left with the items over the column's leading end (the seam side): nothing
        // on the line would read as the pane's, so the header goes under them.
        let bar = try Self.bar(width: 951)
        let column = CGRect(x: 600, y: 0, width: 351, height: 669)
        let placement = Self.place(bar, column: column, rightToLeft: true)
        #expect(placement.arrangement == .underStatusItems)
        #expect(placement.arrangement.isBesideStatusItems)
    }
}
