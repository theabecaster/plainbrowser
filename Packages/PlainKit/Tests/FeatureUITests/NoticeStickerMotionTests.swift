@testable import FeatureUI
import Testing
import simd

/// The notice sticker's life as a function of time (docs/research/in-app-notices.md, "The sticker").
@Suite struct NoticeStickerMotionTests {
    private func motion(_ seed: UInt64) -> NoticeStickerMotion {
        NoticeStickerMotion(area: SIMD2(402, 330), sheet: SIMD2(386, 65), radius: 22, middle: SIMD2(0, -66), seed: seed)
    }

    /// Level and in its place once stuck: under 3 pt from end to end, so the words read straight.
    @Test(arguments: 1...40) func itLiesLevelOnceStuck(seed: UInt64) {
        let u = motion(seed).uniforms(.press(NoticeStickerMotion.stuck))
        #expect(abs(u.row1.x) * 386 < 3)
        #expect(abs(u.row0.w) < 0.01 && abs(u.row1.w + 66) < 0.01 && abs(u.row2.w) < 0.01)
        #expect(u.light.w == 1)
    }

    /// It is smoothed on in one go: what is still loose only gets less, the words' first half is
    /// down before a third of a second, and it is still within half of one.
    @Test(arguments: 1...40) func itIsSmoothedOnFromOneEdge(seed: UInt64) {
        let motion = motion(seed)
        var last = Float.infinity
        for n in 0...60 {
            let time = Double(n) / 120, u = motion.uniforms(.press(time))
            let loose = u.curl.w > 0 ? 193 - u.curl.z : 0
            #expect(loose <= last + 0.01)
            last = loose
            if time >= 0.30 { #expect(loose < 193) }
        }
        #expect(last == 0)
        #expect(NoticeStickerMotion.stuck <= 0.5)
    }

    /// The drawn area grows down for the fall, and the sticker stays where it is.
    @Test func aTallerAreaMovesNothing() {
        var motion = motion(11)
        let before = motion.uniforms(.rest)
        motion.fit(SIMD2(402, 874))
        let after = motion.uniforms(.rest)
        #expect(after.view.y == 874)
        #expect(abs((before.row1.w + 165) - (after.row1.w + 437)) < 0.001)
        #expect(before.row0 == after.row0)
    }

    /// The edge being peeled stays with the finger, up and aside, all the way.
    @Test(arguments: [65, 85, 386] as [Float]) func theEdgeStaysUnderTheFinger(whole: Float) {
        for travel in [10, 24, 60, 90] as [Float] {
            let up = NoticeStickerMotion.rolled(for: travel, of: whole)
            let carried = max(travel - NoticeStickerMotion.moved(up: whole), 0)
            #expect(abs(NoticeStickerMotion.moved(up: up) + carried - travel) < 0.5)
        }
    }
}
