@testable import DesignSystem
@testable import FeatureUI
import Testing
import simd

/// The sticker is felt on its own frames as it is put on (docs/research/haptics.md, "In-app notices").
@MainActor
@Suite struct NoticeStickerHapticsTests {
    private let figure = NoticeStickerHaptics.press

    private func motion(_ seed: UInt64) -> NoticeStickerMotion {
        NoticeStickerMotion(area: SIMD2(402, 330), sheet: SIMD2(386, 65), radius: 22, middle: .zero, seed: seed)
    }

    @Test func twoTapsWithinTheLimits() {
        #expect(figure.taps.map(\.style) == [.soft, .rigid])
        #expect(figure.keepsLimits())
        #expect(figure.taps[1].intensity < figure.taps[0].intensity)
    }

    /// The first as its edge touches: in the air a frame before, on the page then.
    @Test(arguments: 1...30 as ClosedRange<UInt64>) func theFirstTapIsTheTouch(seed: UInt64) {
        let motion = motion(seed), time = figure.taps[0].time
        #expect(motion.uniforms(.press(time - 1.0 / 60), age: 0).row2.w > 1)
        #expect(abs(motion.uniforms(.press(time), age: 0).row2.w) < 0.001)
    }

    /// The second as the last corner lies down: some of it stands off just before, none then.
    @Test(arguments: 1...30 as ClosedRange<UInt64>) func theSecondTapIsTheLastCorner(seed: UInt64) {
        let motion = motion(seed), time = figure.taps[1].time
        #expect(motion.uniforms(.press(time - 2.0 / 60), age: 0).curl.w > 0)
        #expect(motion.uniforms(.press(time), age: 0).curl.w == 0)
    }
}
