import CoreGraphics
import Foundation
import Testing
@testable import BrowserCore
@testable import FeatureUI
import Soundtrack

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

    @Test func theTurnFollowsTheIntroMarksCurve() {
        #expect(SplashFold.progress(at: 0) == 0)
        #expect(abs(SplashFold.progress(at: SplashFold.duration) - 1) < 1e-6)
        var last = 0.0
        for step in 0...100 {
            let p = SplashFold.progress(at: SplashFold.duration * Double(step) / 100)
            #expect(p >= last - 1e-9)
            last = p
        }
        // Slow out of the start (ease in), most of the turn in the middle.
        #expect(SplashFold.progress(at: SplashFold.duration * 0.2) < 0.1)
        #expect(SplashFold.progress(at: SplashFold.duration * 0.6) > 0.7)
        // It lands late in the turn, as the intro's mark does (0.40 of 0.46 s).
        #expect(SplashFold.landTime / SplashFold.duration > 0.8 && SplashFold.landTime / SplashFold.duration < 0.95)
        #expect(abs(SplashFold.progress(at: SplashFold.landTime) - SplashFold.landedProgress) < 1e-4)
        let angles = SplashFold.angles
        #expect(angles.count == SplashFold.steps + 1 && angles.first == 0 && abs((angles.last ?? 0) - .pi) < 1e-12)
        #expect(SplashFold.shadowFrom < SplashFold.landTime / SplashFold.duration)
    }

    // MARK: Haptics

    @Test func theFoldIsOneCrispTapAsItLands() {
        let cue = SplashHaptics.fold()
        #expect(cue.taps.count == 1)
        #expect(cue.taps.first?.time == SplashFold.landTime)
        #expect((cue.taps.first?.sharpness ?? 0) >= 0.6)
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
                        || flapEdge < edge { continue }
                    let mark = art.mark.pixel(x: px, y: py)
                    if SplashGeometry.flapContains(q) {
                        // The coral back, where the corner lay before its half turn.
                        let k = 2 * (StemGeometry.creaseDistance - a)
                        let lay = CGPoint(x: q.x + g.normal.x * k, y: q.y + g.normal.y * k)
                        let back = pixel(lay, in: fold.back, frame: cap)
                        #expect(back.a == 255 && mark.a == 255, "\(choice) flap at \(q)")
                        #expect(abs(back.r - mark.r) + abs(back.g - mark.g) + abs(back.b - mark.b) <= 9, "\(choice) flap \(back) mark \(mark)")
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
            let inside = CGPoint(x: g.creasePoint.x - g.normal.x * 6 + g.axis.x * 60, y: g.creasePoint.y - g.normal.y * 6 + g.axis.y * 60)
            let front = pixel(lay, in: fold.front, frame: cap), ring = pixel(inside, in: fold.base, frame: tile)
            #expect(front.a == 255 && ring.a == 255)
            #expect(abs(front.r - ring.r) + abs(front.g - ring.g) + abs(front.b - ring.b) < 12, "\(choice): \(front) \(ring)")
        }
    }
}
