import BrowserCore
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

    @Test func aDragDuringTheReleasesSpringTakesOverFromWhereTheStripIs() {
        // Mid-page, the bar out and the strip latched all the way under; another tab shown
        // releases it with the field out: its own spring (the carry) brings it out.
        var tuck = StripTuck()
        _ = tuck.update(collapse: 1, reveal: 0)
        #expect(tuck.update(collapse: 0, reveal: 0) == 1)
        tuck.release(current: 1, collapse: 0)
        tuck.releaseCarry = 1
        #expect(tuck.update(collapse: 0, reveal: 1) == 1, "the release starts where the strip is")
        tuck.releaseCarry = 0.6
        #expect(abs(tuck.update(collapse: 0, reveal: 1) - 0.6) < 0.0001, "and is the spring's on screen")
        // A drag starts collapsing the field while the spring is still running: the strip never
        // jumps toward the field, and once the field passes the spring it follows the field.
        var last: CGFloat = 0.6
        for step in 1...20 {
            let p = CGFloat(step) / 20
            tuck.releaseCarry = max(0, 0.6 - CGFloat(step) * 0.05)
            let strip = tuck.update(collapse: p, reveal: 1)
            #expect(abs(strip - last) <= 0.1 + 0.0001, "no step")
            #expect(strip >= p - 0.0001 && strip >= tuck.releaseCarry - 0.0001)
            last = strip
        }
        tuck.releaseCarry = 0
        #expect(tuck.update(collapse: 0, reveal: 1) == 0, "out once the spring is done and the field is out")
    }

    @Test func aCollapsedBarWhosePageLeavesItsTopLatches() {
        // Collapsed with the page's top still in view (a short scroll), then reading on.
        var tuck = StripTuck()
        #expect(tuck.update(collapse: 1, reveal: 1) == 1)
        #expect(!tuck.isLatched)
        _ = tuck.update(collapse: 1, reveal: 0.4)
        #expect(tuck.isLatched)
    }

    @Test func aPageThatArrivesScrolledWithTheBarOutTucksTheStrip() {
        // Back to a page left mid-page, or a reload that keeps its place: the bar is out (a new
        // page), the page's top is not there, and nobody asked for the strip.
        var tuck = StripTuck()
        #expect(tuck.update(collapse: 0, reveal: 1, pageAlone: true) == 0)
        #expect(tuck.update(collapse: 0, reveal: 0, pageAlone: true) == 1, "tucked: it would cover the page's header")
        #expect(tuck.isLatched)
        #expect(tuck.update(collapse: 0, reveal: 0, pageAlone: true) == 1)
        // The page's top brings it back, 1:1.
        #expect(abs(tuck.update(collapse: 0, reveal: 0.5, pageAlone: true) - 0.5) < 0.0001)
        #expect(tuck.update(collapse: 0, reveal: 1, pageAlone: true) == 0)
        #expect(!tuck.isLatched)
    }

    @Test func aPageThatScrollsItselfAwayFromItsTopTakesTheStripUnderWithIt() {
        // The page scrolls itself (a link within the page, its own script) with the bar out: the
        // strip goes under with the page's top, from the first point, without a jump.
        var tuck = StripTuck()
        _ = tuck.update(collapse: 0, reveal: 1, pageAlone: true)
        var last: CGFloat = 0
        for step in 1...10 {
            let strip = tuck.update(collapse: 0, reveal: 1 - CGFloat(step) / 10, pageAlone: true)
            #expect(abs(strip - CGFloat(step) / 10) < 0.0001 && strip - last < 0.1001)
            last = strip
        }
        #expect(last == 1)
    }

    @Test func aStripAskedForStaysOutMidPageUntilReadingResumes() {
        var tuck = StripTuck()
        _ = tuck.update(collapse: 1, reveal: 0)
        tuck.release(current: 1, collapse: 1)
        _ = tuck.update(collapse: 0.5, reveal: 0)
        #expect(tuck.update(collapse: 0, reveal: 0) == 0)
        // Resting out mid-page, the page moving under it (another tab shown there, a jump).
        #expect(tuck.update(collapse: 0, reveal: 0, pageAlone: true) == 0)
        tuck.release(current: 0, collapse: 0)
        #expect(tuck.update(collapse: 0, reveal: 0.6, pageAlone: true) == 0)
        #expect(tuck.update(collapse: 0, reveal: 0.2, pageAlone: true) == 0, "asked for: it stays")
        #expect(!tuck.isLatched)
        // Reading again takes it under with the field and latches it.
        #expect(tuck.update(collapse: 0.5, reveal: 0) == 0.5)
        #expect(tuck.update(collapse: 1, reveal: 0) == 1)
        #expect(tuck.isLatched)
        // The bar back mid-page: tucked, and no longer asked for.
        #expect(tuck.update(collapse: 0, reveal: 0) == 1)
    }

    @Test func aNudgeLetGoNearTheTopLeavesTheStripWhereItIs() {
        // A short drag from the top that the bar's snap undoes: the field springs back out with
        // the page a little off its top. The strip stays where the finger left it (part under,
        // as the page's top is part gone), it does not come back out over the page.
        var tuck = StripTuck()
        _ = tuck.update(collapse: 0, reveal: 1)
        #expect(tuck.update(collapse: 0.3, reveal: 0.6) == 0.3)
        for p in [0.2, 0.1, 0, 0] as [CGFloat] {
            #expect(tuck.update(collapse: p, reveal: 0.6, pageAlone: true) == 0.3)
        }
        // The page moves on down without the field: the strip goes under with it from there,
        // never in one step.
        var last: CGFloat = 0.3
        for reveal in [0.5, 0.4, 0.3, 0.2, 0.1, 0] as [CGFloat] {
            let strip = tuck.update(collapse: 0, reveal: reveal, pageAlone: true)
            #expect(strip >= last && strip - last < 0.2)
            last = strip
        }
        #expect(last == 1)
        // And comes back with the page's top, all out at the top.
        #expect(abs(tuck.update(collapse: 0, reveal: 0.5) - 0.5) < 0.0001)
        #expect(tuck.update(collapse: 0, reveal: 1) == 0)
    }

    @Test func nudgeAfterNudgeEndsTuckedNeverOutMidPage() {
        // Short drags, each let go at rest before the field is half way (it springs back each
        // time), add up to more than the strip's height: the strip goes under step by step and
        // stays under, it never ends out over the page (Codex code review 6).
        var tuck = StripTuck()
        _ = tuck.update(collapse: 0, reveal: 1, pageAlone: true)
        var offset: CGFloat = 0, field: CGFloat = 0, last: CGFloat = 0
        for _ in 0..<3 {
            for _ in 0..<11 {
                offset += 2
                let reveal = max(0, 1 - offset / 44)
                // As the scroll callback does: the page's position first, then the field's.
                _ = tuck.update(collapse: field, reveal: reveal)
                field = min(1, field + 2 / 56)
                let strip = tuck.update(collapse: field, reveal: reveal)
                #expect(strip >= last - 0.0001 && strip - last < 0.1)
                last = strip
            }
            #expect(field < 0.5)
            for p in [field * 0.5, 0, 0] {
                let strip = tuck.update(collapse: p, reveal: max(0, 1 - offset / 44), pageAlone: true)
                #expect(abs(strip - last) < 0.0001, "the snap back leaves the strip where it is")
            }
            field = 0
        }
        #expect(last == 1 && tuck.isLatched)
    }

    @Test func aCoastWhileTheFieldSnapsBackTakesTheStripUnderFromWhereItIs() {
        // A slow nudge from the top, let go: the field springs back out while the page coasts on
        // past the strip's height. The strip goes under from where it was, never out and back.
        var tuck = StripTuck()
        _ = tuck.update(collapse: 0, reveal: 1)
        var last = tuck.update(collapse: 0.4, reveal: 0.5)
        #expect(last == 0.4)
        for (p, reveal) in [(0.3, 0.4), (0.2, 0.3), (0.1, 0.15), (0, 0.05), (0, 0)] as [(CGFloat, CGFloat)] {
            let strip = tuck.update(collapse: p, reveal: reveal, pageAlone: true)
            #expect(strip >= last && strip - last < 0.3)
            last = strip
        }
        #expect(last == 1 && tuck.isLatched)
        // Back at the top it is all out again, 1:1 with the page from tucked.
        #expect(abs(tuck.update(collapse: 0, reveal: 0.5, pageAlone: true) - 0.5) < 0.0001)
        #expect(tuck.update(collapse: 0, reveal: 1, pageAlone: true) == 0)
    }

    @Test func aDragReversedAndLetGoMidPageFinishesTheTuckWithTheFieldsWayOut() {
        // Past the strip's height without collapsing the field all the way, then let go moving
        // up: the field springs back out, the page stays mid-page. The strip goes the rest of the
        // way under as the field comes out, it does not stay as a sliver (Codex code review 7).
        var tuck = StripTuck()
        _ = tuck.update(collapse: 0, reveal: 1)
        var last = tuck.update(collapse: 0.85, reveal: 0)
        #expect(last == 0.85 && !tuck.isLatched)
        for p in [0.7, 0.5, 0.2, 0, 0] as [CGFloat] {
            let strip = tuck.update(collapse: p, reveal: 0, pageAlone: true)
            #expect(strip >= last && strip - last < 0.1)
            last = strip
        }
        #expect(last == 1 && tuck.isLatched)
        // The same with nothing sliding (Reduce Motion feeds the bar's rest, 0 all along).
        var still = StripTuck()
        _ = still.update(collapse: 0, reveal: 1)
        #expect(still.update(collapse: 0, reveal: 0) == 0)
        #expect(still.update(collapse: 0, reveal: 0, pageAlone: true) == 1)
    }

    @Test func underTheFingerThePageNeverTakesTheStripAheadOfTheField() {
        // A drag from the top: the page's position is fed before the field's progress in each
        // frame. The strip waits for the field (it must not go back to following the page).
        var tuck = StripTuck()
        _ = tuck.update(collapse: 0, reveal: 1, pageAlone: true)
        #expect(tuck.update(collapse: 0, reveal: 0.8) == 0)
        #expect(tuck.update(collapse: 0.15, reveal: 0.8) == 0.15)
        #expect(tuck.update(collapse: 0.15, reveal: 0.5) == 0.15)
        #expect(!tuck.isLatched)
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

    @Test func softensBeforeTheLastOfItGoesUnder() {
        #expect(TopChromeGeometry.stripAlpha(visible: 1) == 1)
        #expect(TopChromeGeometry.stripAlpha(visible: 0.6) == 1)
        #expect(TopChromeGeometry.stripAlpha(visible: 0) == 0)
        // Gone while a sixth of it still shows: no cut fragment of a tab under the pill.
        #expect(TopChromeGeometry.stripAlpha(visible: 1.0 / 6) == 0)
        let middle = TopChromeGeometry.stripAlpha(visible: (1.0 / 6 + 0.6) / 2)
        #expect(middle > 0.49 && middle < 0.51)
        var last: CGFloat = 0
        for step in 0...20 {
            let alpha = TopChromeGeometry.stripAlpha(visible: CGFloat(step) / 20)
            #expect(alpha >= last)
            last = alpha
        }
    }

    @Test func pageRoomGivenBackWhileReading() {
        // The Duo's inner screen: the page starts at 117 at its top, at the slim band (73) while
        // reading; the strip's 44 pt pocket is the page's.
        let duo = TopChromeGeometryTests.device(strip: Self.strip)
        #expect(duo.expandedInset == 117 && duo.obscuredInset == TopChromeGeometryTests.slim)
        #expect(duo.stripClipTop == 73, "the status row's bottom: the strip never shows over the clock")
        // iPad Pro 13" (a 24 pt status bar across the width): 112 at the top, 54 while reading.
        let iPad = TopChromeGeometry(width: 1376, safeTop: 24, stripHeight: Self.strip)
        #expect(iPad.expandedInset == 112 && iPad.obscuredInset == 54)
        #expect(iPad.stripClipTop == 74, "under the row")
    }

    /// The bar coming back mid-page pushes the page down by what the band grows over it, frame by
    /// frame, so the first visible line stays just under the band; nothing moves when it goes.
    @Test(arguments: screens) func theBandComingBackPushesThePageByItsGrowth(_ screen: String) {
        let bar = Self.geometry(screen)
        let row = bar.rowBandBottom - bar.collapsedBandBottom
        // Frame by frame over a reveal: the pushes add up to the row's part of the band.
        var total: CGFloat = 0
        var last: CGFloat = 1
        for index in stride(from: 20, through: 0, by: -1) {
            let step = CGFloat(index) / 20
            total += bar.bandGrowth(from: last, to: step)
            last = step
        }
        #expect(abs(total - row) < 0.001)
        // The first line under the band stays under it: its distance below the band's bottom
        // never shrinks at any frame.
        let bandBottom = { (p: CGFloat) in bar.expandedBandBottom + bar.bandTranslation(reading: p, strip: 1) }
        var offset: CGFloat = 900
        let start = -bar.expandedInset
        let line: CGFloat = 1000 // the line's place in the page
        last = 1
        for index in stride(from: 10, through: 0, by: -1) {
            let step = CGFloat(index) / 10
            offset = TopChromeGeometry.pushedOffset(offset, start: start, growth: bar.bandGrowth(from: last, to: step))
            last = step
            #expect((line - offset) - bandBottom(step) >= (line - 900) - bandBottom(1) - 0.001)
        }
        // Going away it never pulls the page; nor past the page's top; nor a page at its top.
        #expect(bar.bandGrowth(from: 0, to: 1) == 0)
        #expect(TopChromeGeometry.pushedOffset(start + 5, start: start, growth: 20) == start)
        #expect(TopChromeGeometry.pushedOffset(start, start: start, growth: 20) == start)
    }

    /// A move up mid-page (owner, 2026-12-18), the shell's own sequence frame by frame
    /// (`followUpwardDrag`): the field follows the finger 1:1 over 56 pt; after 8 pt up the strip
    /// joins where it is drawn, and from there the band's bottom moves exactly with the page under
    /// the finger (`strip(forBandBottom:reading:)`), never ahead of it, with no jump at the join. A
    /// turn back down takes the strip back under with the finger, and the field arriving collapsed
    /// latches it again; up again, the strip comes all the way out and stays out at the top end.
    @Test(arguments: screens) func aMoveUpMidPageBringsTheStripWithTheFinger(_ screen: String) {
        let bar = Self.geometry(screen)
        let distance = CGFloat(FixedChoices.chromeCollapseDistance)
        let join = CGFloat(FixedChoices.stripRevealDragTravel)
        var tuck = StripTuck()
        _ = tuck.update(collapse: 0.5, reveal: 0)
        var strip = tuck.update(collapse: 1, reveal: 0)
        #expect(tuck.isLatched)
        var field: CGFloat = 1
        var travel: CGFloat = 0
        var target: CGFloat?
        func drawn() -> CGFloat { bar.expandedBandBottom + bar.bandTranslation(reading: field, strip: strip) }
        // One scroll callback: the field's step, then the strip's part, then one draw.
        func step(_ delta: CGFloat) {
            let before = drawn()
            let underFinger = target != nil
            field = min(max(field + delta / distance, 0), 1)
            if let bottom = target {
                if tuck.isLatched || tuck.fingerStrip == nil {
                    target = nil
                } else {
                    let s = bar.strip(forBandBottom: bottom - delta, reading: field)
                    target = bar.expandedBandBottom + bar.bandTranslation(reading: field, strip: s)
                    tuck.follow(finger: s)
                }
            } else if delta < 0 {
                let was = travel
                travel -= delta
                if was < join, travel >= join, tuck.isLatched {
                    target = drawn()
                    tuck.follow(finger: strip)
                }
            } else {
                travel = 0
            }
            strip = tuck.update(collapse: field, reveal: 0)
            // The band never runs ahead of the page under the finger and never grows on a move
            // down. Under the finger it shrinks no faster than the collapse itself does (where the
            // field passes the strip, the field leads, as in any collapse: that only uncovers).
            let moved = drawn() - before
            if delta < 0 {
                #expect(moved <= -delta + 0.01 && moved >= -0.01, "band \(moved) for a \(-delta) pt move up")
            } else {
                #expect(moved <= 0.01, "band \(moved) for a \(delta) pt move down")
                let collapseRate = (bar.expandedBandBottom - bar.collapsedBandBottom) / distance
                if underFinger { #expect(moved >= -delta * collapseRate - 0.01, "band \(moved) under the finger for a \(delta) pt move down") }
            }
        }
        // Up 6 pt: the field moves, the strip stays under.
        for _ in 0..<4 { step(-1.5) }
        #expect(strip == 1 && tuck.isLatched)
        // On up: joined, then out with the finger.
        for _ in 0..<80 { step(-1.5) }
        #expect(field == 0 && strip == 0 && !tuck.isLatched)
        // Further up past the end: nothing kept, so a turn answers at once.
        for _ in 0..<20 { step(-1.5) }
        step(1.5)
        #expect(strip > 0, "the turn takes the strip back under at once")
        // Down until the field is collapsed and the strip under (the band follows the finger, so
        // the strip arrives after the field): it latches again.
        for _ in 0..<80 { step(1.5) }
        #expect(field == 1 && strip == 1 && tuck.isLatched)
        // The lift with the strip part way out toward an expanded bar: release rides the field.
        travel = 0
        for _ in 0..<20 { step(-1.5) }
        #expect(strip < 1 && strip > 0)
        tuck.release(current: strip, collapse: field)
        var last = strip
        while field > 0 {
            field = max(0, field - 0.05)
            let s = tuck.update(collapse: field, reveal: 0)
            #expect(s <= last + 0.0001)
            last = s
        }
        #expect(last == 0)
        strip = last
        target = nil
        // Up and joined again from collapsed, then lifted toward the collapsed bar: the strip's
        // own spring (`tuckFingerStrip`) takes the finger's strip to 1 beside the field's snap,
        // never jumping, and it latches once both are there.
        for _ in 0..<60 { step(1.5) }
        #expect(tuck.isLatched)
        travel = 0
        for _ in 0..<16 { step(-1.5) }
        #expect(field < 1 && strip < 1 && !tuck.isLatched)
        last = strip
        var finger = tuck.fingerStrip ?? 1
        while field < 1 || finger < 1 {
            field = min(1, field + 0.05)
            finger = min(1, finger + 0.04)
            tuck.follow(finger: finger)
            let s = tuck.update(collapse: field, reveal: 0)
            #expect(s >= last - 0.0001 && s - last <= 0.06)
            last = s
        }
        #expect(last == 1 && tuck.isLatched && tuck.fingerStrip == nil)
    }

    /// The strip coming out mid-page pushes the page by its part of the band, as the row does:
    /// the pushes over a whole reveal add up to the strip's height and its gap, and going under
    /// pulls nothing.
    @Test(arguments: screens) func theStripComingBackPushesThePageByItsGrowth(_ screen: String) {
        let bar = Self.geometry(screen)
        let part = bar.expandedBandBottom - bar.rowBandBottom
        #expect(part > 0)
        var total: CGFloat = 0
        var last: CGFloat = 1
        for index in stride(from: 20, through: 0, by: -1) {
            let step = CGFloat(index) / 20
            total += bar.stripGrowth(from: last, to: step)
            last = step
        }
        #expect(abs(total - part) < 0.001)
        #expect(bar.stripGrowth(from: 0, to: 1) == 0)
        // Row and strip together are the band's whole growth from the slim band to the expanded.
        let whole = bar.bandGrowth(from: 1, to: 0) + bar.stripGrowth(from: 1, to: 0)
        #expect(abs(whole - (bar.expandedBandBottom - bar.collapsedBandBottom)) < 0.001)
        // No strip, nothing to push.
        #expect(TopChromeGeometry(width: 1376, safeTop: 24, stripHeight: 0).stripGrowth(from: 1, to: 0) == 0)
    }

    /// The page's obscured top is the band's visible bottom at every step (owner, 2026-12-02): a
    /// fixed header sits just under the bar collapsing, regrowing mid-page with the strip tucked,
    /// and with the whole bar out; never above the slim band, never below the expanded bar.
    @Test(arguments: screens) func thePagesObscuredTopIsTheBandsVisibleBottom(_ screen: String) {
        let bar = Self.geometry(screen)
        for index in 0...20 {
            let p = CGFloat(index) / 20
            for strip in [p, 1] {
                let drawn = bar.expandedBandBottom + bar.bandTranslation(reading: p, strip: strip)
                #expect(abs(bar.pageObscuredTop(reading: p, strip: strip) - drawn) < 0.001)
            }
        }
        #expect(bar.pageObscuredTop(reading: 0, strip: 0) == bar.expandedBandBottom)
        #expect(bar.pageObscuredTop(reading: 0, strip: 1) == bar.rowBandBottom, "mid-page, the strip tucked: the row's band")
        #expect(bar.pageObscuredTop(reading: 1, strip: 1) == bar.obscuredInset, "reading: the slim band")
        #expect(bar.pageObscuredTop(reading: 1.4, strip: 1) == bar.obscuredInset)
    }
}
