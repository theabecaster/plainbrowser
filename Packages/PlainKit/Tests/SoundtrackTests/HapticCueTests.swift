import Foundation
import Testing
@testable import BrowserCore
@testable import Soundtrack

/// A haptic cue with an animation (the first-run launch's fold and dive) plays only where the
/// haptic music would: the glyph on, a real engine, not in Low Power Mode, not on a hot phone. Other audio and calls are no reason.
@Suite struct HapticCueTests {
    @Test func cuesFollowTheMusicsRules() {
        #expect(HapticCuePlayer.refusal(mode: .live, on: true, lowPower: false, hot: false) == nil)
        #expect(HapticCuePlayer.refusal(mode: .liveLog, on: true, lowPower: false, hot: false) == nil)
        // The intro's one glyph turns them off too.
        #expect(HapticCuePlayer.refusal(mode: .live, on: false, lowPower: false, hot: false) != nil)
        #expect(HapticCuePlayer.refusal(mode: .live, on: true, lowPower: true, hot: false) != nil)
        #expect(HapticCuePlayer.refusal(mode: .live, on: true, lowPower: false, hot: true) != nil)
        // Isolated test runs (off) and the recorder (fake: no engine on a simulator) have none.
        #expect(HapticCuePlayer.refusal(mode: .off, on: true, lowPower: false, hot: false) != nil)
        #expect(HapticCuePlayer.refusal(mode: .fake, on: true, lowPower: false, hot: false) != nil)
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

    /// A tap with a body is a struck touch: the tap, and a tail that dies within its own length.
    @Test func aBodyIsATailUnderTheTapAndCounts() throws {
        let thump = HapticCue("thump", taps: [.init(time: 0, intensity: 1, sharpness: 0.4, body: 0.06), .init(time: 0.1, intensity: 0.6, sharpness: 0.3)])
        #expect(thump.keepsLimits())
        let touches = thump.pattern.touches
        #expect(touches[0].struck && touches[0].duration == 0.06 && touches[0].decay == 0.06)
        #expect(!touches[1].struck && touches[1].duration == 0)
        #expect((thump.pattern.ahap["Pattern"] as? [Any])?.count == 3)
        #if canImport(CoreHaptics)
        _ = try thump.pattern.coreHapticsPattern()
        #endif
        // Never under the next tap, never held, and in the motor's share of the time.
        func cue(_ body: Double, count: Int = 2, gap: Double) -> HapticCue {
            HapticCue("t", taps: (0..<count).map { .init(time: Double($0) * gap, intensity: 1, sharpness: 0.4, body: body) })
        }
        #expect(!cue(0.12, gap: 0.1).keepsLimits() && !cue(0.25, gap: 1).keepsLimits())
        #expect(cue(0, count: 30, gap: 0.2).keepsLimits() && !cue(0.15, count: 30, gap: 0.2).keepsLimits())
    }

    /// A lost engine (a call can refuse or reset it) is replaced once, while there is something to play.
    @Test func aLostEngineIsReplacedOnce() {
        #expect(HapticCuePlayer.recovery(restarts: 0, suspended: false, left: true) == .restart)
        #expect(HapticCuePlayer.recovery(restarts: 1, suspended: false, left: true) == .giveUp)
        #expect(HapticCuePlayer.recovery(restarts: 0, suspended: true, left: true) == .giveUp)
        #expect(HapticCuePlayer.recovery(restarts: 0, suspended: false, left: false) == .nothingLeft)
    }
}
