import CoreGraphics
import Foundation
import Testing
@testable import BrowserCore
@testable import FeatureUI
@testable import Soundtrack
import simd

/// The first-run launch's fold before the dive (docs/decisions.md, "Launch splash: the fold
/// first"): its timing, its pictures and what is felt with it. The motion itself is checked in a
/// frame strip on a simulator.
@Suite struct SplashFoldTests {
    // MARK: Timing

    @Test func theFoldAddsUnderHalfASecond() {
        #expect(SplashFold.added >= 0.35 && SplashFold.added <= 0.5)
        // The renderer swaps in during the beat, never inside the dive.
        #expect(SplashFold.settle >= FixedChoices.splashRendererLead)
    }

    @Test func theTurnFollowsItsCurve() {
        #expect(SplashFold.progress(at: 0) == 0)
        #expect(abs(SplashFold.progress(at: SplashFold.duration) - 1) < 1e-6)
        var last = 0.0
        for step in 0...100 {
            let p = SplashFold.progress(at: SplashFold.duration * Double(step) / 100)
            #expect(p >= last - 1e-9)
            last = p
        }
        // Eased at both ends and even through the middle, so the roll is seen travelling.
        #expect(SplashFold.progress(at: SplashFold.duration * 0.2) < 0.15)
        #expect(abs(SplashFold.progress(at: SplashFold.duration * 0.5) - 0.5) < 0.01)
        // It lands late in the turn, as the intro's mark does (0.40 of 0.46 s).
        #expect(SplashFold.landTime / SplashFold.duration > 0.8 && SplashFold.landTime / SplashFold.duration < 0.95)
        #expect(abs(SplashFold.progress(at: SplashFold.landTime) - SplashFold.landedProgress) < 1e-4)
        // The resting shadow has taken over by the landing, and is not there before the flap is.
        #expect(SplashFold.resting(0.6) == 0 && SplashFold.resting(SplashFold.landedProgress) > 0.999)
    }

    // MARK: The bend

    private let unit = SplashLayout.unit

    @Test func theCornerStartsFlatAndLandsAsTheFold() {
        let u = Float(unit), crease = Float(StemGeometry.creaseDistance) * u, tip = Float(StemGeometry.outer) * u
        let flat = SplashFold.shape(0, unit: unit), landed = SplashFold.shape(1, unit: unit)
        for paper in stride(from: Float(SplashFold.bendsFrom) * u, through: tip, by: 0.25) {
            let before = flat.place(paper), after = landed.place(paper)
            #expect(before.height == 0 && abs(before.along - paper) < 1e-3)
            // Mirrored over the crease, lying on the ring.
            #expect(abs(after.along - (paper > crease ? 2 * crease - paper : paper)) < 0.01 && after.height < 0.01, "\(paper)")
        }
        // Midway it is well up off the ring.
        #expect(SplashFold.shape(0.5, unit: unit).place(tip).height > 6)
        #expect(MemoryLayout<SplashFoldUniforms>.stride == 13 * 16)
    }

    /// One sheet: nowhere does the paper tear, stretch or turn a corner, at any moment.
    @Test func thePaperIsOneSmoothSheet() {
        let u = Float(unit), from = Float(SplashFold.bendsFrom) * u, tip = Float(StemGeometry.outer) * u
        for step in 0...60 {
            let shape = SplashFold.shape(Double(step) / 60, unit: unit)
            #expect(shape.start >= from - 1e-4)
            var last = shape.place(from)
            #expect(last.height == 0)
            var paper = from
            while paper < tip {
                paper += 0.05
                let next = shape.place(paper)
                #expect(hypot(next.along - last.along, next.height - last.height) < 0.0505)
                #expect(next.turned >= last.turned - 1e-5 && next.height >= -1e-4)
                // Its slope changes little by little while the paper is up.
                if step <= 45 { #expect(next.turned - last.turned < 0.1) }
                last = next
            }
        }
    }

    /// The corner moves one way, never back, and not in jumps.
    @Test func theCornerTurnsEvenly() {
        let tip = Float(StemGeometry.outer) * Float(unit)
        var last = SplashFold.shape(0, unit: unit).place(tip)
        for step in 1...100 {
            let next = SplashFold.shape(Double(step) / 100, unit: unit).place(tip)
            #expect(next.along <= last.along + 0.02, "\(step)")
            #expect(hypot(next.along - last.along, next.height - last.height) < 1.6, "\(step)")
            last = next
        }
    }

    // MARK: Every splash (owner, 2026-12-07: "All should do this")

    @Test func everySplashFoldsAndIsFelt() {
        for firstRun in [true, false] {
            let plan = SplashPlan(firstRun: firstRun, reduceMotion: false)
            #expect(plan.folds, "firstRun \(firstRun)")
            #expect(plan.haptics, "firstRun \(firstRun)")
        }
    }

    /// Only the first run's first frame waits for the pictures; a normal launch never does, and
    /// goes on without them (no splash, or no fold) if they are late.
    @Test func onlyTheFirstRunWaitsForThePictures() {
        #expect(SplashPlan(firstRun: true, reduceMotion: false).firstFrameWait == FixedChoices.splashFirstRunWait)
        #expect(SplashPlan(firstRun: false, reduceMotion: false).firstFrameWait == 0)
        #expect(FixedChoices.splashFirstRunWait <= 0.35)
    }

    /// The fold starts once the system's fade is over, sooner than the dive alone would, and the
    /// dive still starts after the fade and no sooner than the minimum time.
    @Test func theFoldStartsAfterTheSystemsFade() {
        for elapsed in [0.1, 0.25, 0.4, 0.8, 2.0] {
            let fold = SplashPlan.stillHold(elapsed: elapsed, folds: true)
            let dive = SplashPlan.stillHold(elapsed: elapsed, folds: false)
            #expect(fold >= FixedChoices.splashFoldHandoff && fold <= dive, "elapsed \(elapsed)")
            #expect(fold + SplashFold.added >= FixedChoices.splashHandoff)
            #expect(elapsed + fold + SplashFold.added >= FixedChoices.splashMinimumTime - 1e-9)
            // The fold adds at most its own length to the dive's start.
            #expect(fold + SplashFold.added - dive <= SplashFold.added + 1e-9)
        }
        #expect(FixedChoices.splashFoldHandoff < FixedChoices.splashHandoff)
        #expect(FixedChoices.splashFoldHandoff >= 0.17)
    }

    /// Reduce Motion: the folded mark and a crossfade, no turn and no taps, and nothing waits.
    @Test func reduceMotionHasNoFoldAndNoTaps() {
        for firstRun in [true, false] {
            let plan = SplashPlan(firstRun: firstRun, reduceMotion: true)
            #expect(!plan.folds && !plan.haptics && plan.firstFrameWait == 0, "firstRun \(firstRun)")
        }
    }

    // MARK: Haptics

    @Test func theFoldIsOneCrispTapAsItLands() {
        let cue = SplashHaptics.fold()
        #expect(cue.taps.count == 1)
        #expect(cue.taps.first?.time == SplashFold.landTime)
        #expect((cue.taps.first?.sharpness ?? 0) >= 0.6)
        #expect((cue.taps.first?.intensity ?? 0) >= 0.9 && cue.taps.first?.body == 0)
        // Slow motion slows the feel with the sight.
        #expect(SplashHaptics.fold(slow: 6).taps.first?.time == SplashFold.landTime * 6)
    }

    @Test func theDiveBuildsUpToItsEnd() {
        let cue = SplashHaptics.dive()
        let taps = cue.taps
        #expect(taps.count == FixedChoices.splashDiveHapticTaps)
        #expect(taps.first?.time == SplashTimeline.diveStart)
        #expect(abs((taps.last?.time ?? 0) - SplashTimeline.duration) < 1e-9)
        // Closer together, stronger and sharper each time; the last at the full motor.
        let gaps = zip(taps.dropFirst(), taps).map { $0.time - $1.time }
        #expect(zip(gaps.dropFirst(), gaps).allSatisfy { $0 < $1 })
        #expect(zip(taps.dropFirst(), taps).allSatisfy { $0.intensity > $1.intensity && $0.sharpness > $1.sharpness })
        #expect(taps.last?.intensity == FixedChoices.introHapticsPeakIntensity)
        // Felt from its first tap, and in even steps.
        let steps = zip(taps.dropFirst(), taps).map { $0.intensity - $1.intensity }
        #expect((taps.first?.intensity ?? 0) >= 0.5 && steps.allSatisfy { abs($0 - steps[0]) < 1e-9 })
        // The fold's tap is felt alone: under the dive's peak.
        #expect((SplashHaptics.fold().taps.first?.intensity ?? 1) < (taps.last?.intensity ?? 0))
    }

    /// The motor's spacing and duty limits hold across both cues, on the dive's clock.
    @Test func bothCuesKeepTheMusicsLimits() {
        let fold = SplashHaptics.fold(), dive = SplashHaptics.dive()
        #expect(fold.keepsLimits())
        // The fold's tap, on the dive's clock (the dive starts `added` after the fold).
        #expect(dive.keepsLimits(after: SplashFold.landTime - SplashFold.added))
        let both = HapticCue("both", taps: fold.taps + dive.taps.map { var tap = $0; tap.time += SplashFold.added; return tap })
        #expect(both.keepsLimits())
        // Slower is never closer.
        #expect(SplashHaptics.dive(slow: 6).keepsLimits())
    }

    // MARK: Pictures

    /// Once the corner has landed, the fold's pictures are the mark's own: the base and the
    /// contact shadow are the mark outside the flap, and the coral back, turned over the crease,
    /// is the mark's flap. So the swap to the mark (and the renderer's first frame) never shows.
    @Test func theLandedFoldIsTheMark() throws {
        let scale: CGFloat = 2
        for choice in AppIconChoice.allCases {
            let theme = SplashTheme.theme(for: choice)
            let art = try #require(SplashArt.draw(theme: theme, scale: scale))
            let fold = try #require(SplashFoldArt.draw(theme: theme, scale: scale))
            let tile = SplashLayout.tileFrame(scale: scale), cap = SplashFoldArt.capFrame(scale: scale)
            #expect(fold.base.width == art.mark.width && fold.base.height == art.mark.height)
            let g = StemGeometry()
            func canvas(_ px: Int, _ py: Int, in frame: CGRect) -> CGPoint {
                let p = CGPoint(x: frame.minX + (CGFloat(px) + 0.5) / scale, y: frame.minY + (CGFloat(py) + 0.5) / scale)
                let box = StemGeometry.box
                return CGPoint(x: box.minX + p.x / SplashLayout.unit, y: box.minY + p.y / SplashLayout.unit)
            }
            func pixel(_ q: CGPoint, in bitmap: SplashBitmap, frame: CGRect) -> (r: Int, g: Int, b: Int, a: Int) {
                let p = SplashLayout.point(q)
                return bitmap.pixel(x: Int(((p.x - frame.minX) * scale).rounded(.down)), y: Int(((p.y - frame.minY) * scale).rounded(.down)))
            }
            let cell = SplashFoldArt.stripCell(unit: SplashLayout.unit, pixel: 1 / scale)
            /// One of the level pictures where the paper at `q` is.
            func strip(_ part: Int, at q: CGPoint) -> (r: Int, g: Int, b: Int, a: Int) {
                let d = q - StemGeometry.center, u = SplashLayout.unit
                let x = (d.x * g.axis.x + d.y * g.axis.y) * u, y = (d.x * g.normal.x + d.y * g.normal.y) * u
                let row = fold.strips.height / 4, height = row - SplashFoldArt.stripGap
                return fold.strips.pixel(x: Int((x + cell.half) / (2 * cell.half) * CGFloat(fold.strips.width)),
                                         y: part * row + Int((cell.to - y) / (cell.to - cell.from) * CGFloat(height)))
            }
            var checked = 0, flap = 0
            for py in stride(from: 1, to: art.mark.height - 1, by: 7) {
                for px in stride(from: 1, to: art.mark.width - 1, by: 7) {
                    let q = canvas(px, py, in: tile)
                    // Away from the edges, where a pixel is part one shape and part another.
                    let edge: CGFloat = 4
                    let r = hypot(q.x - StemGeometry.center.x, q.y - StemGeometry.center.y)
                    let a = SplashGeometry.along(q)
                    let m = CGPoint(x: StemGeometry.center.x + g.normal.x * 2 * StemGeometry.creaseDistance,
                                    y: StemGeometry.center.y + g.normal.y * 2 * StemGeometry.creaseDistance)
                    let flapEdge = abs(hypot(q.x - m.x, q.y - m.y) - StemGeometry.outer)
                    if abs(r - StemGeometry.inner) < edge || abs(r - StemGeometry.outer) < edge || abs(a - StemGeometry.creaseDistance) < edge
                        || (a > SplashFold.bendsFrom - edge && a < StemGeometry.creaseDistance)
                        || flapEdge < edge { continue }
                    let mark = art.mark.pixel(x: px, y: py)
                    if SplashGeometry.flapContains(q) {
                        // The coral underside, where the corner lay before its half turn.
                        let k = 2 * (StemGeometry.creaseDistance - a)
                        let lay = CGPoint(x: q.x + g.normal.x * k, y: q.y + g.normal.y * k)
                        let back = strip(1, at: lay)
                        #expect(back.a == 255 && mark.a == 255, "\(choice) flap at \(q)")
                        // Within a pixel's step of the gradient: the two pictures' pixels do not line up.
                        #expect(abs(back.r - mark.r) + abs(back.g - mark.g) + abs(back.b - mark.b) <= 16, "\(choice) flap \(back) mark \(mark)")
                        flap += 1
                    } else {
                        // Base, then the contact shadow over it.
                        let b = fold.base.pixel(x: px, y: py), s = fold.shadow.pixel(x: px, y: py)
                        func over(_ top: Int, _ under: Int) -> Int { top + under * (255 - s.a) / 255 }
                        let sum = abs(over(s.r, b.r) - mark.r) + abs(over(s.g, b.g) - mark.g) + abs(over(s.b, b.b) - mark.b)
                            + abs(over(s.a, b.a) - mark.a)
                        #expect(sum <= 9, "\(choice) at \(q): base \(b) shadow \(s) mark \(mark)")
                    }
                    checked += 1
                }
            }
            #expect(checked > 1000 && flap > 20, "\(choice): \(checked) \(flap)")
            // The corner's paper side is the ring's paper, where it continues past the crease.
            let lay = CGPoint(x: g.creasePoint.x + g.normal.x * 6 + g.axis.x * 60, y: g.creasePoint.y + g.normal.y * 6 + g.axis.y * 60)
            let inside = CGPoint(x: g.creasePoint.x - g.normal.x * 14 + g.axis.x * 70, y: g.creasePoint.y - g.normal.y * 14 + g.axis.y * 70)
            let front = pixel(lay, in: fold.front, frame: cap), ring = pixel(inside, in: fold.base, frame: tile), level = strip(0, at: lay)
            #expect(front.a == 255 && ring.a == 255)
            #expect(abs(front.r - ring.r) + abs(front.g - ring.g) + abs(front.b - ring.b) < 12, "\(choice): \(front) \(ring)")
            #expect(level.a == 255 && abs(front.r - level.r) + abs(front.g - level.g) + abs(front.b - level.b) < 6, "\(choice): \(front) \(level)")
        }
    }
}
