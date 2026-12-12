#if os(iOS) && DEBUG
@testable import ShellUI
import QuartzCore
import Testing

/// The pop probe's checks on opacity (Debug builds): the fades as the app asks for them
/// (`DebugFadeCheck`), and the coarse check on what is drawn (`DebugOpacityBackstop`).
@MainActor
struct DebugFadeCheckTests {
    private let ease = DebugFadeCheck.points(CAMediaTimingFunction(name: .easeInEaseOut))

    private func fade(at start: CFTimeInterval, from: CGFloat, to: CGFloat, duration: CFTimeInterval = 0.2) -> DebugFadeCheck.Fade {
        .init(start: start, from: from, to: to, duration: duration, timing: ease)
    }

    /// The 17-motion probe's run (testProbeHeld2, 2026-12-11): one fade in, asked as the state
    /// wants, at 8.6 a second at its steepest. Clean, whatever a frame's sample read.
    @Test func theProbesFadeIsClean() {
        var check = DebugFadeCheck()
        check.rendered()
        check.requested(fade(at: 10, from: 0, to: 1), wanted: true)
        for _ in 0..<12 { check.frame(wanted: true) }
        #expect(check.issues.isEmpty)
    }

    /// The same fade, the opacity held toward shown across a real reversal (the state wants it
    /// gone, no fade asked for): caught on the second frame.
    @Test func aFadeHeldAcrossAReversalIsCaught() {
        var check = DebugFadeCheck()
        check.rendered()
        check.requested(fade(at: 10, from: 0, to: 1), wanted: true)
        check.frame(wanted: true)
        check.frame(wanted: false)
        #expect(check.issues.isEmpty, "one frame is the turn's own")
        check.frame(wanted: false)
        #expect(check.issues.count == 1)
        #expect(check.issues.first?.hasPrefix("against") == true)
    }

    /// A fade asked for toward what the state does not want.
    @Test func aFadeAgainstTheStateIsCaught() {
        var check = DebugFadeCheck()
        check.rendered()
        check.requested(fade(at: 10, from: 1, to: 0), wanted: true)
        #expect(check.issues.first?.hasPrefix("against") == true)
    }

    /// Too short a fade for the limit: 1 over 0.05 s, ease in and out, peaks near 34 a second.
    @Test func aFastFadeIsCaught() {
        var check = DebugFadeCheck()
        check.rendered()
        check.requested(fade(at: 10, from: 0, to: 1, duration: 0.05), wanted: true)
        #expect(check.issues.first?.hasPrefix("fast") == true)
    }

    /// A turn mid-fade starts where the fade before had it: clean. From anywhere else: a jump.
    @Test func aTurnStartsWhereTheFadeWas() {
        let first = fade(at: 10, from: 0, to: 1)
        let midway = DebugFadeCheck.value(of: first, at: 10.1)
        #expect(abs(midway - 0.5) < 0.01)
        var clean = DebugFadeCheck()
        clean.rendered()
        clean.requested(first, wanted: true)
        clean.rendered()
        clean.requested(fade(at: 10.1, from: midway, to: 0), wanted: false)
        #expect(clean.issues.isEmpty)
        var jumped = DebugFadeCheck()
        jumped.rendered()
        jumped.requested(first, wanted: true)
        jumped.rendered()
        jumped.requested(fade(at: 10.1, from: 0, to: 0), wanted: false)
        #expect(jumped.issues.first?.hasPrefix("jump") == true)
    }

    /// The drawn backstop: a late sample and its catch-up pass; a flash does not.
    @Test func theBackstopLetsALateSampleThroughButNotAFlash() {
        var late = DebugOpacityBackstop()
        #expect([0.48, 0.63, 0.64, 0.86].filter { late.add($0) }.isEmpty)
        var flash = DebugOpacityBackstop()
        #expect([0, 0, 1].filter { flash.add($0) }.count == 1)
    }
}
#endif
