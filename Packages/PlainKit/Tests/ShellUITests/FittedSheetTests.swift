#if canImport(UIKit)
import BrowserCore
import Testing
import UIKit
@testable import ShellUI

/// The height of a content-sized sheet (`fitContent`): its content's, up to the room less what
/// stays clear above it.
struct FittedSheetTests {
    private let room: CGFloat = 647  // an iPhone SE upright
    private var gap: CGFloat { FixedChoices.fittedSheetTopGap }

    private func height(_ content: CGFloat?, compact: Bool = false) -> CGFloat {
        UISheetPresentationController.fittedHeight(content: content, room: room, compactHeight: compact)
    }

    @Test func aShorterSheetKeepsItsContentsHeight() {
        #expect(height(515) == 515)
        #expect(height(room - gap) == room - gap)
    }

    @Test func aSheetThatWouldFillTheRoomStopsShortOfTheTop() {
        #expect(height(room - gap + 1) == room - gap)
        #expect(height(room) == room - gap)
        #expect(height(2000) == room - gap)
    }

    @Test func anUnknownHeightGetsTheSameLimit() {
        #expect(height(nil) == room - gap)
    }

    /// The bug: too small a gap leaves the handle where iOS starts its own pull-down (above y 40
    /// on the SE). This is the sheet's top drawn full width, on the window's bottom edge; floating,
    /// UIKit puts it lower.
    @Test func theGapPutsTheHandleBelowTheSystemsPullDown() {
        #expect(667 - height(2000) >= 45)
    }

    @Test func aTinyRoomIsNeverNegative() {
        #expect(UISheetPresentationController.fittedHeight(content: 500, room: 5, compactHeight: false) == 0)
    }

    /// The Duo's outer screen (466 x 678): the system's column reports the camera and the clock and
    /// battery ring, down to y 174. A taller sheet put its Reload button under the ring.
    @Test func aTallSheetStartsBelowTheSystemsSideItems() throws {
        let regions = [CGRect(x: 399.7, y: 29.3, width: 37, height: 37), CGRect(x: 382, y: 0, width: 84, height: 174)]
        let below = try #require(UISheetPresentationController.roomBelowSystemItems(windowHeight: 678, safeBottom: 34, regions: regions))
        func top(_ content: CGFloat) -> CGFloat {
            let detent = UISheetPresentationController.fittedHeight(content: content, room: 636, compactHeight: false, belowSystemItems: below)
            return 678 - FixedChoices.floatingSheetInset - 34 - detent
        }
        #expect(top(537) == 174)
        #expect(top(894) == 174)
        #expect(top(461) == 175, "an article's sheet at the default text size keeps its height")
    }

    @Test func aRegionLowInTheWindowOrNoneChangesNothing() {
        let low = [CGRect(x: 0, y: 500, width: 84, height: 100)]
        #expect(UISheetPresentationController.roomBelowSystemItems(windowHeight: 678, safeBottom: 34, regions: low) == nil)
        #expect(UISheetPresentationController.roomBelowSystemItems(windowHeight: 678, safeBottom: 34, regions: []) == nil)
        #expect(height(2000) == room - gap)
    }

    @Test func onItsSideOnlyTheShareCounts() {
        let most: CGFloat = room * FixedChoices.compactHeightSheetFraction
        #expect(height(2000, compact: true) == most)
        #expect(height(nil, compact: true) == most)
        #expect(height(most - 1, compact: true) == most - 1)
    }
}

/// The space between the page sheet's rows (`PageSheetSpacing`), the popover's and the bottom
/// sheet's: regular where it fits, closed up as far as needed, never under its minimum.
@MainActor struct PageSheetSpacingTests {
    private let rows: CGFloat = 422  // seven rows: a foreign article's menu on the Duo's outer screen
    private let gaps = 6
    private var regular: CGFloat { PageSheetSpacing.regular.height(rows: rows, gaps: gaps) }

    private func popover(_ room: CGFloat) -> PageSheetSpacing { .popover(rows: rows, gaps: gaps, room: room) }
    private func sheet(_ height: CGFloat) -> PageSheetSpacing { .sheet(rows: rows, gaps: gaps, height: height) }

    @Test func rowsThatFitKeepTheRegularSpacing() {
        #expect(regular == 534)
        #expect(PageSheetSpacing.regular.gap == 12)
        for room in [regular, 1000] {
            #expect(popover(room) == .regular)
            #expect(sheet(room) == .regular)
        }
    }

    @Test func aPopoverALittleTooShortClosesUpAsFarAsNeeded() {
        for (room, gap) in [(520, 11), (500, 8), (475, 4)] as [(CGFloat, CGFloat)] {
            #expect(popover(room).gap == gap)
            expectNoCloserThanNeeded(popover(room), in: room)
        }
    }

    @Test func aPopoverFarTooShortStopsAtTheMinimumAndScrolls() {
        #expect(popover(463).gap == 4)
        #expect(popover(200) == popover(463))
        #expect(popover(200).height(rows: rows, gaps: gaps) == 474)
    }

    /// Closed up, the last row ends 16 pt above the sheet's edge, as far as the rows are from its
    /// sides, or less than a point per gap more.
    @Test func aSheetClosesUpAsFarAsNeeded() {
        for (height, gap) in [(525, 11), (497, 7), (478, 4)] as [(CGFloat, CGFloat)] {
            #expect(sheet(height).gap == gap)
            #expect(sheet(height).bottom == 16)
            expectNoCloserThanNeeded(sheet(height), in: height)
        }
    }

    /// A phone on its side: the last row is cut either way.
    @Test func aSheetThatScrollsAnywayKeepsTheRegularSpacing() {
        #expect(sheet(477) == .regular, "a point short")
        #expect(sheet(300) == .regular)
    }

    @Test func aLoneRowHasNoGapToClose() {
        #expect(PageSheetSpacing.popover(rows: 60, gaps: 0, room: 50).gap >= 4)
        #expect(PageSheetSpacing.sheet(rows: 60, gaps: 0, height: 50) == .regular)
    }

    private func expectNoCloserThanNeeded(_ spacing: PageSheetSpacing, in room: CGFloat) {
        let height = spacing.height(rows: rows, gaps: gaps)
        #expect(height <= room, "every row shows")
        #expect(height + CGFloat(gaps) > room, "no closer than needed")
    }
}
#endif
