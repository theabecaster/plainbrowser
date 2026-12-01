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
        #expect(grid.gridSlots(count: 5, splitStarts: []) == [0, 1, 2, 3, 4])
    }

    @Test func aSplitThatWouldStraddleARowLeavesAHole() throws {
        try #require(grid.columns == 4)
        // Cards 3 and 4 are a split: 3 would take the row's last column.
        #expect(grid.gridSlots(count: 6, splitStarts: [3]) == [0, 1, 2, 4, 5, 6])
        // A split that fits its row moves nothing.
        #expect(grid.gridSlots(count: 6, splitStarts: [1]) == [0, 1, 2, 3, 4, 5])
        // Two splits in a row of four.
        #expect(grid.gridSlots(count: 4, splitStarts: [0, 2]) == [0, 1, 2, 3])
    }

    @Test func theHalvesMeetAtTheSeam() {
        #expect(grid.splitHalfShift == (TabGalleryMetrics.spacing - 4) / 2)
    }

    @Test func theCascadeHasNoSplitCards() {
        let phone = TabGalleryMetrics(width: 402, height: 874, isCompactWidth: true, titleLineHeight: 20)
        #expect(phone.gridSlots(count: 4, splitStarts: [0]) == [0, 1, 2, 3])
    }
}
