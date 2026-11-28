import CoreGraphics
@testable import ShellUI
import Testing

/// The tab strip under a top bar collapses with the address field, on the field's own progress,
/// and tucks under the row band's line (docs/research/strip-collapse.md).
@MainActor
struct StripTuckTests {
    static let strip = TopChromeGeometryTests.strip
    /// The Duo's inner screen (status zone), a full-width status bar (the simulator's window) and
    /// an iPad Pro 13" in landscape, each with a strip.
    nonisolated static let screens = ["duo", "simulator", "ipad"]

    static func geometry(_ screen: String) -> TopChromeGeometry {
        switch screen {
        case "duo": TopChromeGeometryTests.device(strip: strip)
        case "simulator": TopChromeGeometryTests.simulator(strip: strip)
        default: TopChromeGeometry(width: 1376, safeTop: 24, stripHeight: strip)
        }
    }

    @Test func followsTheFieldExactlyWhileUnlatched() {
        var tuck = StripTuck()
        for step in 0...20 {
            let p = CGFloat(step) / 20
            // From the page's top down the page's own share runs out sooner than the field's
            // collapse: the strip still follows the field, not the page.
            let reveal = max(0, 1 - p * 1.3)
            let strip = tuck.update(collapse: p, reveal: reveal)
            #expect(abs(strip - p) < 0.0001)
        }
        #expect(tuck.isLatched, "fully collapsed with the page's top out of view")
    }

    @Test func latchKeepsTheStripTuckedMidPageAndReleasesAtTheTop() {
        var tuck = StripTuck()
        #expect(tuck.update(collapse: 1, reveal: 1) == 1)
        #expect(!tuck.isLatched, "collapsed at the page's top: no header to keep clear of")
        _ = tuck.update(collapse: 1, reveal: 0.2)
        #expect(tuck.isLatched)
        // The bar comes back mid-page: the strip stays under, then comes out with the page's top.
        #expect(tuck.update(collapse: 0.4, reveal: 0) == 1)
        #expect(tuck.update(collapse: 0, reveal: 0) == 1)
        #expect(abs(tuck.update(collapse: 0, reveal: 0.25) - 0.75) < 0.0001)
        #expect(tuck.update(collapse: 0, reveal: 1) == 0)
        #expect(!tuck.isLatched)
        // The next collapse from the top follows the field again.
        #expect(tuck.update(collapse: 0.3, reveal: 0.5) == 0.3)
    }

    @Test func releaseFromCollapsedHasNoJumpAndStaysReleased() {
        var tuck = StripTuck()
        _ = tuck.update(collapse: 0.5, reveal: 0)
        _ = tuck.update(collapse: 1, reveal: 0)
        #expect(tuck.isLatched)
        // A tap on the slim band releases it at p = 1: the strip starts from tucked...
        tuck.release(current: 1, collapse: 1)
        #expect(tuck.update(collapse: 1, reveal: 0) == 1, "and the next frame at 1 does not latch it again")
        #expect(!tuck.isLatched)
        // ...and rides out with the bar's spring.
        #expect(tuck.update(collapse: 0.5, reveal: 0) == 0.5)
        #expect(tuck.update(collapse: 0, reveal: 0) == 0)
        // Reading again latches it again.
        _ = tuck.update(collapse: 1, reveal: 0)
        #expect(tuck.isLatched)
    }

    @Test func releasePartWayStartsWhereTheStripIs() {
        // Latched, the bar part way back (the band still the address at 0.75): released there, the
        // strip starts tucked and arrives out with the field, never ahead of where it was.
        var tuck = StripTuck()
        _ = tuck.update(collapse: 0.9, reveal: 0)
        _ = tuck.update(collapse: 1, reveal: 0)
        let before = tuck.update(collapse: 0.75, reveal: 0)
        #expect(before == 1)
        tuck.release(current: before, collapse: 0.75)
        #expect(tuck.update(collapse: 0.75, reveal: 0) == 1)
        var last: CGFloat = 1
        for index in stride(from: 15, through: 0, by: -1) {
            let step = CGFloat(index) / 20
            let strip = tuck.update(collapse: CGFloat(step), reveal: 0)
            #expect(strip <= last + 0.0001 && strip >= CGFloat(step) - 0.0001)
            last = strip
        }
        #expect(last < 0.0001)
        #expect(tuck.update(collapse: 0, reveal: 0) == 0, "out with the field")
    }

    @Test func aCollapsedBarWhosePageLeavesItsTopLatches() {
        // Collapsed with the page's top still in view (a short scroll), then reading on.
        var tuck = StripTuck()
        #expect(tuck.update(collapse: 1, reveal: 1) == 1)
        #expect(!tuck.isLatched)
        _ = tuck.update(collapse: 1, reveal: 0.4)
        #expect(tuck.isLatched)
    }

    @Test(arguments: screens) func ridesOnTheBandsBottomEdge(_ screen: String) {
        let bar = Self.geometry(screen)
        // Following the field, latched under a returning row, and in between: the strip's bottom
        // is the band's bottom less the gap at every frame, so no page shows between them and the
        // strip never hangs below the glass.
        for (readingScale, stripOffset) in [(1.0, 0.0), (0.0, 1.0), (0.5, 0.5)] {
            for step in 0...20 {
                let t = CGFloat(step) / 20
                let reading = t * readingScale
                let strip = min(1, t + stripOffset)
                let band = bar.expandedBandBottom + bar.bandTranslation(reading: reading, strip: strip)
                let stripBottom = bar.stripTop + bar.stripHeight + bar.stripTranslation(reading: reading, strip: strip)
                #expect(abs(band - TopChromeGeometry.gap - stripBottom) < 0.0001)
            }
        }
    }

    @Test(arguments: screens) func allUnderTheLineWhenTuckedAllOutWhenNot(_ screen: String) {
        let bar = Self.geometry(screen)
        #expect(bar.stripVisibleFraction(reading: 0, strip: 0) == 1)
        #expect(bar.stripVisibleTop(reading: 0, strip: 0) == bar.stripTop)
        #expect(bar.stripVisibleFraction(reading: 1, strip: 1) == 0)
        #expect(bar.stripVisibleFraction(reading: 0, strip: 1) == 0, "latched under an expanded row")
        var last: CGFloat = 1
        for step in 0...20 {
            let p = CGFloat(step) / 20
            let visible = bar.stripVisibleFraction(reading: p, strip: p)
            #expect(visible <= last + 0.0001, "it only ever shrinks on the way in")
            last = visible
            // Nothing of it is ever drawn above the row band's line (over the row or the clock).
            #expect(bar.stripVisibleTop(reading: p, strip: p) >= bar.stripClipTop)
        }
    }

    @Test func softensOnlyAsTheLastOfItGoesUnder() {
        #expect(TopChromeGeometry.stripAlpha(visible: 1) == 1)
        #expect(TopChromeGeometry.stripAlpha(visible: 0.5) == 1)
        #expect(TopChromeGeometry.stripAlpha(visible: 0) == 0)
        #expect(TopChromeGeometry.stripAlpha(visible: 0.175) > 0.49 && TopChromeGeometry.stripAlpha(visible: 0.175) < 0.51)
    }

    @Test func pageRoomGivenBackWhileReading() {
        // The Duo's inner screen: the page starts at 117 at its top, at the slim band (73) while
        // reading; the strip's 44 pt pocket is the page's.
        let duo = TopChromeGeometryTests.device(strip: Self.strip)
        #expect(duo.expandedInset == 117 && duo.obscuredInset == 73)
        #expect(duo.stripClipTop == 73, "the status row's bottom: the strip never shows over the clock")
        // iPad Pro 13" (a 24 pt status bar across the width): 112 at the top, 54 while reading.
        let iPad = TopChromeGeometry(width: 1376, safeTop: 24, stripHeight: Self.strip)
        #expect(iPad.expandedInset == 112 && iPad.obscuredInset == 54)
        #expect(iPad.stripClipTop == 74, "under the row")
    }
}
