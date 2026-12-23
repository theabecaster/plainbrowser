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

    /// The fall starts where rest ended, and ends with nothing showing.
    @Test(arguments: 1...20) func theFallStartsWhereItLay(seed: UInt64) {
        let motion = motion(seed), rest = motion.uniforms(.rest, age: 0.6), start = motion.uniforms(.fall(0), age: 0.6)
        for (a, b) in [(rest.row0, start.row0), (rest.row1, start.row1), (rest.row2, start.row2), (rest.curl, start.curl)] {
            #expect(simd_distance(a, b) < 0.01)
        }
        #expect(motion.uniforms(.fall(NoticeStickerMotion.fallTime), age: 0.6).light.w == 0)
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
