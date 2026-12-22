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
#endif
