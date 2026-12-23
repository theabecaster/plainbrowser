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
        let u = motion(seed).uniforms(.press(NoticeStickerMotion.stuck), age: 0)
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
            let time = Double(n) / 120, u = motion.uniforms(.press(time), age: 0)
            let loose = u.curl.w > 0 ? 193 - u.curl.z : 0
            #expect(loose <= last + 0.01)
            last = loose
            if time >= 0.30 { #expect(loose < 193) }
        }
        #expect(last == 0)
        #expect(NoticeStickerMotion.stuck <= 0.5)
    }

    /// It only ever gets older, is as old as it gets before it goes, and most of the time nothing
    /// is drawn.
    @Test(arguments: 1...40) func itAgesInAFewShortGives(seed: UInt64) {
        let motion = motion(seed)
        var last: Float = 0, drawn = 0
        for n in 0..<400 {
            let time = Double(n) / 100, age = motion.age(at: time, of: 4)
            #expect(age >= last)
            last = age
            if motion.nextChange(after: time, of: 4) == time { drawn += 1 }
        }
        #expect(abs(motion.age(at: 4, of: 4) - NoticeStickerMotion.oldest) < 0.001)
        #expect(motion.nextChange(after: 4, of: 4) == nil)
        #expect(drawn < 160)
    }

    /// The gaps say truly when it next changes.
    @Test func nothingChangesBetweenGives() throws {
        let motion = motion(11)
        let next = try #require(motion.nextChange(after: 0, of: 4))
        #expect(next > 0)
        #expect(motion.age(at: next - 0.001, of: 4) == motion.age(at: 0, of: 4))
        #expect(motion.age(at: next + 0.1, of: 4) > 0)
    }

    /// The fall starts where rest ended.
    @Test(arguments: 1...20) func theFallStartsWhereItLay(seed: UInt64) {
        let motion = motion(seed), rest = motion.uniforms(.rest, age: 0.6), start = motion.uniforms(.fall(0), age: 0.6)
        for (a, b) in [(rest.row0, start.row0), (rest.row1, start.row1), (rest.row2, start.row2), (rest.curl, start.curl)] {
            #expect(simd_distance(a, b) < 0.01)
        }
    }

    /// It falls past the bottom edge, all of it, solid to the end and never slower: on a phone, the
    /// open Duo both ways up and an iPad, short and tall.
    @Test(arguments: [SIMD2(402, 874), SIMD2(951, 669), SIMD2(669, 951), SIMD2(1032, 1376), SIMD2(320, 568)] as [SIMD2<Float>], [65, 160] as [Float])
    func itFallsOffTheBottom(window: SIMD2<Float>, height: Float) {
        let width = min(window.x - 16, 420)
        for seed in 1...20 as ClosedRange<UInt64> {
            let motion = NoticeStickerMotion(area: window, sheet: SIMD2(width, height), radius: 22, middle: SIMD2(0, 66 + height / 2 - window.y / 2), seed: seed)
            func highest(_ t: Double) -> Float {
                let u = motion.uniforms(.fall(t), age: 0.6)
                #expect(u.light.w == 1, "solid")
                // Its corners as the shader puts them on the screen; what curls up curls inward.
                return [SIMD3(-1, -1, 0), SIMD3(1, -1, 0), SIMD3(-1, 1, 0), SIMD3(1, 1, 0)].map { (c: SIMD3<Float>) in
                    let p = c * SIMD3(width / 2, height / 2, 0)
                    let y = simd_dot(SIMD3(u.row1.x, u.row1.y, u.row1.z), p) + u.row1.w, z = simd_dot(SIMD3(u.row2.x, u.row2.y, u.row2.z), p) + u.row2.w
                    return y * 900 / (900 - z)
                }.min()!
            }
            #expect(highest(motion.fallTime) > window.y / 2)
            var last = highest(0.3), step: Float = 0
            for n in 1... {
                let t = 0.3 + Double(n) / 60
                guard t < motion.fallTime else { break }
                let now = highest(t)
                #expect(now - last > step - 1.5)
                (last, step) = (now, now - last)
            }
        }
        // The way there decides, not a clock.
        #expect(motion(1).fallTime < 0.75)
    }

    /// The area grows for the fall: nothing drawn moves.
    @Test func aTallerAreaMovesNothing() {
        var motion = motion(11)
        let before = motion.uniforms(.rest, age: 0.6)
        motion.fit(SIMD2(402, 874))
        let after = motion.uniforms(.rest, age: 0.6)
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
