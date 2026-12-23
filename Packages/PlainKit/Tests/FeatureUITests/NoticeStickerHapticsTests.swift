@testable import FeatureUI
import Soundtrack
import Testing
import simd

/// The sticker's press is felt on its own frames (docs/research/haptics.md, "In-app notices").
@Suite struct NoticeStickerHapticsTests {
    /// SE, iPhone 17, the widest card, and the largest text.
    private static let sheets: [SIMD2<Float>] = [SIMD2(359, 65), SIMD2(386, 65), SIMD2(420, 85), SIMD2(386, 160)]

    private func motion(_ sheet: SIMD2<Float>, _ seed: UInt64) -> NoticeStickerMotion {
        NoticeStickerMotion(area: SIMD2(402, 330), sheet: sheet, radius: 22, middle: .zero, seed: seed)
    }

    @Test(arguments: sheets, 1...30 as ClosedRange<UInt64>) func twoTapsWithinTheLimits(sheet: SIMD2<Float>, seed: UInt64) {
        let cue = NoticeStickerHaptics.press(motion(sheet, seed))
        #expect(cue.taps.count == 2)
        #expect(cue.keepsLimits())
        #expect(cue.taps[1].sharpness > cue.taps[0].sharpness)
        #expect(cue.taps[1].intensity < cue.taps[0].intensity)
        #expect(cue.taps[1].time <= NoticeStickerMotion.pressed)
    }

    /// The first on the frame it touches: in the air a frame before, on the page then.
    @Test(arguments: 1...30 as ClosedRange<UInt64>) func theFirstTapIsTheTouch(seed: UInt64) {
        let motion = motion(SIMD2(386, 65), seed), time = NoticeStickerHaptics.press(motion).taps[0].time
        #expect(motion.uniforms(.press(time - 1.0 / 120), age: 0).row2.w > 1)
        #expect(abs(motion.uniforms(.press(time), age: 0).row2.w) < 0.001)
    }

    /// The second as the last corner lies flat: the drawn front reaches it then, not a frame before.
    @Test(arguments: sheets, 1...30 as ClosedRange<UInt64>) func theSecondTapIsTheLastEdge(sheet: SIMD2<Float>, seed: UInt64) {
        let motion = motion(sheet, seed), time = NoticeStickerHaptics.press(motion).taps[1].time
        func isFlat(at time: Double) -> Bool {
            let press = motion.uniforms(.press(time), age: 0).press
            let corners = [SIMD2<Float>(1, 1), SIMD2(1, -1), SIMD2(-1, 1), SIMD2(-1, -1)].map { $0 * sheet * 0.5 }
            return corners.allSatisfy { simd_distance($0, SIMD2(press.x, press.y)) <= press.z + 0.1 }
        }
        #expect(isFlat(at: time))
        #expect(!isFlat(at: time - 1.0 / 120))
    }
}
