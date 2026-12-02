import BrowserCore
import CoreGraphics
import Foundation
import Testing
@testable import TabGalleryUI

/// A split card in the wide grid (docs/research/tab-model-2026-11-30.md, section 6.1): its two
/// halves share a row, two units wide, at a seam.
@MainActor
struct SplitCardLayoutTests {
    /// The iPad Pro 13-inch in landscape: four columns.
    let grid = TabGalleryMetrics(
        width: 1366, height: 1024, safeTop: 24, safeBottom: 20, isCompactWidth: false, titleLineHeight: 18, bottomChrome: 68,
        tabCount: 9
    )

    @Test func withoutSplitsEachCardHasItsIndex() {
        #expect(TabGalleryMetrics.entrySlots(count: 5, rightHalves: []) == [0, 1, 2, 3, 4])
    }

    @Test func aSplitsHalvesShareOneSlot() {
        // Cards 1 and 2 are a split, and 4 and 5.
        #expect(TabGalleryMetrics.entrySlots(count: 6, rightHalves: [2, 5]) == [0, 1, 1, 2, 3, 3])
        // A right half with no card before it is a card of its own.
        #expect(TabGalleryMetrics.entrySlots(count: 2, rightHalves: [0]) == [0, 1])
    }

    @Test func theHalvesFillOneCardAtTheSeam() {
        let width = grid.splitHalfWidth * 2 + CGFloat(FixedChoices.switcherSplitSeam)
        #expect(abs(width - grid.cardWidth) <= 1, "two halves and the seam are one card's width")
        #expect(abs(grid.splitHalfOffset - (grid.cardWidth - grid.splitHalfWidth) / 2) < 0.001)
    }
}
