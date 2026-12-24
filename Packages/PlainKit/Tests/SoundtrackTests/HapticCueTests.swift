import Foundation
import Testing
@testable import BrowserCore
@testable import Soundtrack

/// A haptic cue with an animation (the first-run launch's fold and dive) plays only where the
/// haptic music would: the glyph on, a real engine, not in Low Power Mode, not on a hot phone.
@Suite struct HapticCueTests {
    @Test func cuesFollowTheMusicsRules() {
        #expect(HapticCuePlayer.allowed(mode: .live, on: true, lowPower: false, hot: false))
        #expect(HapticCuePlayer.allowed(mode: .liveLog, on: true, lowPower: false, hot: false))
        // The intro's one glyph turns them off too.
        #expect(!HapticCuePlayer.allowed(mode: .live, on: false, lowPower: false, hot: false))
        #expect(!HapticCuePlayer.allowed(mode: .live, on: true, lowPower: true, hot: false))
        #expect(!HapticCuePlayer.allowed(mode: .live, on: true, lowPower: false, hot: true))
        // Isolated test runs (off) and the recorder (fake: no engine on a simulator) have none.
        #expect(!HapticCuePlayer.allowed(mode: .off, on: true, lowPower: false, hot: false))
        #expect(!HapticCuePlayer.allowed(mode: .fake, on: true, lowPower: false, hot: false))
    }

    @Test func limitsAreTheMusics() {
        let close = HapticCue("close", taps: [.init(time: 0, intensity: 1, sharpness: 0.5), .init(time: 0.05, intensity: 1, sharpness: 0.5)])
        #expect(!close.keepsLimits())
        let apart = HapticCue("apart", taps: [.init(time: 0, intensity: 1, sharpness: 0.5), .init(time: 0.06, intensity: 1, sharpness: 0.5)])
        #expect(apart.keepsLimits())
        #expect(!apart.keepsLimits(after: -0.03))
        let tooStrong = HapticCue("strong", taps: [.init(time: 0, intensity: 1.2, sharpness: 0.5)])
        #expect(!tooStrong.keepsLimits())
        // The pattern Core Haptics gets is the cue's taps, as transients.
        #expect(apart.pattern.touches.map(\.time) == [0, 0.06])
        #expect(apart.pattern.touches.allSatisfy { $0.duration == 0 })
    }

    /// An engine that is late, or an owner that has stopped (the splash was tapped away).
    @Test func aWholeFigureIsNeverCutShort() {
        let taps: [HapticCue.Tap] = [.init(time: 0, intensity: 0.3, sharpness: 1), .init(time: 0.02, intensity: 0.4, sharpness: 1)]
        let whole = HapticCue("crackle", taps: taps, whole: true), loose = HapticCue("taps", taps: taps)
        #expect(whole.left(late: -0.1).touches.count == 2 && whole.left(late: 0.01).touches.isEmpty)
        #expect(loose.left(late: 0.01).touches.count == 1)
        #expect(whole.left(late: -0.1, stopped: true).touches.isEmpty && loose.left(late: -0.1, stopped: true).touches.isEmpty)
    }
}
