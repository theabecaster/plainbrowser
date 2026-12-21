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

    @Test func onItsSideOnlyTheShareCounts() {
        let most: CGFloat = room * FixedChoices.compactHeightSheetFraction
        #expect(height(2000, compact: true) == most)
        #expect(height(nil, compact: true) == most)
        #expect(height(most - 1, compact: true) == most - 1)
    }
}
#endif
