#if os(iOS) && DEBUG
@testable import ShellUI
import QuartzCore
import Testing

/// The pop probe's checks on opacity (Debug builds): the fades as the app asks for them
/// (`DebugFadeCheck`), and the coarse check on what is drawn (`DebugOpacityBackstop`).
@MainActor
struct DebugFadeCheckTests {
    private let ease = DebugFadeCheck.points(CAMediaTimingFunction(name: .easeInEaseOut))

    private func fade(from: CGFloat, to: CGFloat, duration: CFTimeInterval = 0.2) -> DebugFadeCheck.Fade {
        .init(start: nil, from: from, to: to, duration: duration, timing: ease)
    }

    /// A fade asked for at `now`, begun by Core Animation at `begin`.
    private func ask(_ check: inout DebugFadeCheck, _ fade: DebugFadeCheck.Fade, at now: CFTimeInterval, begin: CFTimeInterval? = nil, wanted: Bool, seen: Bool = true) {
        check.rendered()
        check.requested(fade, at: now, wanted: wanted, seen: seen)
        if let begin { check.began(at: begin) }
    }

    /// The 17-motion probe's run (testProbeHeld2, 2026-12-11): one fade in, asked as the state
    /// wants, at 8.6 a second at its steepest. Clean, whatever a frame's sample read.
    @Test func theProbesFadeIsClean() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1), at: 10, begin: 10, wanted: true)
        for _ in 0..<12 { check.frame(wanted: true) }
        #expect(check.issues.isEmpty)
    }

    /// The same fade, the opacity held toward shown across a real reversal (the state wants it
    /// gone, no fade asked for): caught on the second frame.
    @Test func aFadeHeldAcrossAReversalIsCaught() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1), at: 10, begin: 10, wanted: true)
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
        ask(&check, fade(from: 1, to: 0), at: 10, wanted: true)
        #expect(check.issues.first?.hasPrefix("against") == true)
    }

    /// Too short a fade for the limit: 1 over 0.05 s, ease in and out, peaks near 34 a second.
    @Test func aFastFadeIsCaught() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1, duration: 0.05), at: 10, wanted: true)
        #expect(check.issues.first?.hasPrefix("fast") == true)
    }

    /// A turn mid-fade starts where the fade before had it, timed from when Core Animation began
    /// it (here 30 ms after it was asked for: Codex r75): clean. From anywhere else: a jump.
    @Test func aTurnStartsWhereTheFadeWasFromItsBegin() {
        let first = fade(from: 0, to: 1)
        var begun = first
        begun.start = 10.03
        let there = DebugFadeCheck.value(of: begun, at: 10.1)
        #expect(abs(there - 0.5) > 0.2, "a delayed begin is well short of half way at 100 ms")
        var clean = DebugFadeCheck()
        ask(&clean, first, at: 10, begin: 10.03, wanted: true)
        ask(&clean, fade(from: there, to: 0), at: 10.1, wanted: false)
        #expect(clean.issues.isEmpty)
        var jumped = DebugFadeCheck()
        ask(&jumped, first, at: 10, begin: 10.03, wanted: true)
        ask(&jumped, fade(from: 0.5, to: 0), at: 10.1, wanted: false)
        #expect(jumped.issues.first?.hasPrefix("jump") == true)
    }

    /// A fade replaced before Core Animation began it never moved: the turn starts at its start.
    @Test func aFadeReplacedBeforeItBeganStaysWhereItStarted() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1), at: 10, wanted: true)
        ask(&check, fade(from: 0, to: 0), at: 10.005, wanted: false)
        #expect(check.issues.isEmpty)
    }

    /// A fade asked while the app is in the background is not judged for `jump` and starts no
    /// timeline for the first fade asked once the app is back.
    @Test func aFadeAskedInTheBackgroundIsNotJudgedForItsStart() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1), at: 10, begin: 10, wanted: true)
        ask(&check, fade(from: 1, to: 0), at: 10.05, wanted: false, seen: false)
        #expect(check.issues.isEmpty)
        #expect(check.unseen == 1)
        ask(&check, fade(from: 0.2, to: 1), at: 12, wanted: true, seen: true)
        #expect(check.issues.isEmpty)
    }

    /// A fade asked in the background toward what the state does not want is still caught.
    @Test func aFadeAskedInTheBackgroundAgainstTheStateIsStillCaught() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 1, to: 1), at: 10, wanted: false, seen: false)
        #expect(check.issues.count == 1)
        #expect(check.issues.first?.hasPrefix("against") == true)
    }

    /// The drawn backstop: a late sample and its catch-up pass, and so does a fade sampled 50 ms
    /// apart (Codex r75); a flash within a frame does not.
    @Test func theBackstopJudgesByTime() {
        var late = DebugOpacityBackstop()
        let lateSamples: [(CGFloat, CFTimeInterval)] = [(0.48, 0.0), (0.63, 0.017), (0.64, 0.034), (0.86, 0.051)]
        var latePops = 0
        for (opacity, time) in lateSamples {
            if late.add(opacity, at: time) { latePops += 1 }
        }
        #expect(latePops == 0)
        let curve = fade(from: 0, to: 1)
        var begun = curve
        begun.start = 0
        var slow = DebugOpacityBackstop()
        let times: [CFTimeInterval] = [0, 0.05, 0.1, 0.15, 0.2]
        var slowPops = 0
        for time in times {
            if slow.add(DebugFadeCheck.value(of: begun, at: time), at: time) { slowPops += 1 }
        }
        #expect(slowPops == 0)
        var flash = DebugOpacityBackstop()
        let flashSamples: [(CGFloat, CFTimeInterval)] = [(0.0, 0.0), (0.0, 0.017), (1.0, 0.034)]
        var flashPops = 0
        for (opacity, time) in flashSamples {
            if flash.add(opacity, at: time) { flashPops += 1 }
        }
        #expect(flashPops == 1)
    }

    /// A brief drop during an ordinary spring (no opacity animation: Codex SR31): 1 -> 0.5 -> 1
    /// stays under the backstop's 0.75 threshold, so `DebugSteadyOpacity` catches it.
    @Test func aFlashDuringASpringIsCaught() {
        var steady = DebugSteadyOpacity()
        let first = steady.add(1, animated: false, at: 10)
        let dip = steady.add(0.5, animated: false, at: 10 + 1.0 / 60)
        let back = steady.add(1, animated: false, at: 10 + 2.0 / 60)
        #expect(!first)
        #expect(dip)
        #expect(back)
    }

    /// An instantaneous snap with no opacity animation is caught regardless of read delay
    /// (Codex r78: a 100 ms read stall would expire the timed backstop).
    @Test func aSnapReadLateIsCaught() {
        var steady = DebugSteadyOpacity()
        let first = steady.add(0, animated: false, at: 10)
        let snap = steady.add(1, animated: false, at: 10 + 1.0 / 60)
        #expect(!first)
        #expect(snap)
    }

    /// Opacity moving under an opacity animation (and settling once it finishes) is not a snap.
    @Test func anAnimatedFadeIsNotASnap() {
        var steady = DebugSteadyOpacity()
        let samples: [(CGFloat, Bool)] = [(0, true), (0.3, true), (0.6, true), (1, true), (1, false)]
        var snaps = 0
        for (offset, sample) in samples.enumerated() {
            if steady.add(sample.0, animated: sample.1, at: 10 + Double(offset) / 60) { snaps += 1 }
        }
        #expect(snaps == 0)
    }

    /// A fade whose opacity animation disappears early and snaps to its end value is caught (Codex r79).
    @Test func aFadeEndingEarlyIsASnap() {
        var steady = DebugSteadyOpacity()
        let first = steady.add(0.6, animated: true, at: 10)
        let snap = steady.add(1.0, animated: false, at: 10.017)
        #expect(!first)
        #expect(snap)
    }

    /// A fade that finishes on time (within a frame's travel of its end value) is not a snap.
    @Test func aFadeEndingOnTimeIsNoSnap() {
        var steady = DebugSteadyOpacity()
        let first = steady.add(0.97, animated: true, at: 10)
        let end = steady.add(1.0, animated: false, at: 10.017)
        #expect(!first)
        #expect(!end)
    }

    /// Any opacity reversal larger than 0.03 during a fade (same animation id) is caught.
    @Test func aReversalInsideAFadeIsCaught() {
        var reversal = DebugOpacityReversal()
        let first = reversal.add(0.2, animation: "opacity|1")
        let second = reversal.add(0.4, animation: "opacity|1")
        let third = reversal.add(0.6, animation: "opacity|1")
        let fourth = reversal.add(0.5, animation: "opacity|1")
        #expect(!first)
        #expect(!second)
        #expect(!third)
        #expect(fourth)
    }

    /// An opacity reversal with no opacity animation (`nil` id) is caught too.
    @Test func aReversalWithNoAnimationIsCaught() {
        var reversal = DebugOpacityReversal()
        let first = reversal.add(1, animation: nil)
        let dip = reversal.add(0.96, animation: nil)
        let back = reversal.add(1, animation: nil)
        #expect(!first)
        #expect(!dip)
        #expect(back)
    }

    /// A new fade (different animation id) resets the check and may head the other way.
    @Test func aNewFadeMayTurn() {
        var reversal = DebugOpacityReversal()
        let a1 = reversal.add(0.2, animation: "opacity|1")
        let a2 = reversal.add(0.5, animation: "opacity|1")
        let b1 = reversal.add(0.45, animation: "opacity|2")
        let b2 = reversal.add(0.3, animation: "opacity|2")
        #expect(!a1)
        #expect(!a2)
        #expect(!b1)
        #expect(!b2)
    }

    /// Small jitter (<= 0.03 against the direction) is not a reversal.
    @Test func smallJitterIsNoReversal() {
        var reversal = DebugOpacityReversal()
        let first = reversal.add(0.50, animation: "opacity|1")
        let up = reversal.add(0.52, animation: "opacity|1")
        let jitter = reversal.add(0.51, animation: "opacity|1")
        #expect(!first)
        #expect(!up)
        #expect(!jitter)
    }

    /// A fade cut short prematurely (snapping to its end opacity while the curve is still mid-way)
    /// is caught as a `drawn` issue (Codex r79).
    @Test func aFadeCutShortIsCaught() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1, duration: 0.2), at: 10, begin: 10, wanted: true)
        check.frame(wanted: true)
        check.drawn(0.3, at: 10.05)
        #expect(check.issues.isEmpty)
        check.drawn(1.0, at: 10.1)
        #expect(check.issues.count == 1)
        #expect(check.issues.first?.hasPrefix("drawn") == true)
    }

    /// A brief dip during an active fade (e.g. an ancestor dimming) leaves the fade's curve and is
    /// caught once per fade (Codex second round 32).
    @Test func aDipInsideAFadeIsCaught() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0.9, to: 1, duration: 0.2), at: 10, begin: 10, wanted: true)
        check.drawn(0.9, at: 10.0)
        check.drawn(0.45, at: 10.017)
        check.drawn(0.98, at: 10.034)
        #expect(check.issues.count == 1)
        #expect(check.issues.first?.hasPrefix("drawn") == true)
    }

    /// A fade whose drawn opacity follows its curve stays clean through its end.
    @Test func aFadeFollowedAsDrawnIsClean() {
        let curve = fade(from: 0, to: 1, duration: 0.2)
        var begun = curve
        begun.start = 10
        var check = DebugFadeCheck()
        ask(&check, curve, at: 10, begin: 10, wanted: true)
        for k in 0...12 {
            let t = 10 + Double(k) / 60
            check.drawn(DebugFadeCheck.value(of: begun, at: t), at: t)
        }
        #expect(check.issues.isEmpty)
    }

    /// The first fade back from the background has no fade timeline, so it is judged against the
    /// foreground presentation sample drawn before it (Codex r78).
    @Test func theFirstFadeBackFromTheBackgroundIsJudgedAgainstWhatIsDrawn() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1), at: 10, begin: 10, wanted: true)
        ask(&check, fade(from: 1, to: 0), at: 10.1, wanted: false, seen: false)
        check.drawn(0.5, at: 12)
        ask(&check, fade(from: 1, to: 0), at: 12.016, wanted: false)
        #expect(check.issues.count == 1)
        #expect(check.issues.first?.hasPrefix("jump") == true)
    }

    /// Too fast a fade asked in the background is still caught.
    @Test func aFastFadeInTheBackgroundIsStillCaught() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1, duration: 0.01), at: 10, wanted: true, seen: false)
        #expect(check.issues.count == 1)
        #expect(check.issues.first?.hasPrefix("fast") == true)
    }

    /// Once back in the foreground, subsequent fades are checked against the resumed timeline.
    @Test func jumpCheckingResumesAfterTheBackground() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 1, to: 0), at: 10, wanted: false, seen: false)
        ask(&check, fade(from: 0, to: 1), at: 12, begin: 12.03, wanted: true)
        ask(&check, fade(from: 0.5, to: 0), at: 12.1, wanted: false)
        #expect(check.issues.count == 1)
        #expect(check.issues.first?.hasPrefix("jump") == true)
    }

    /// A flash across opacity animation-id changes (1.00 none -> 0.50 A -> 1.00 B -> 1.00 none;
    /// second round 33) is caught by the boundary rule (`DebugOpacityEdges`).
    @Test func aFlashAcrossAnimationChangesIsCaught() {
        var edges = DebugOpacityEdges()
        let first = edges.add(1.00, animation: nil, at: 10.0)
        let drop = edges.add(0.50, animation: "opacity|A", at: 10.0 + 1.0 / 60)
        let back = edges.add(1.00, animation: "opacity|B", at: 10.0 + 2.0 / 60)
        let end = edges.add(1.00, animation: nil, at: 10.0 + 3.0 / 60)
        #expect(!first)
        #expect(drop)
        #expect(back)
        #expect(!end)
    }

    /// A fade starting where opacity already sits (1.00 none -> 0.98 A -> 0.95 A) is no edge pop.
    @Test func aFadeStartingWhereItIsIsNoEdge() {
        var edges = DebugOpacityEdges()
        let first = edges.add(1.00, animation: nil, at: 10.0)
        let start = edges.add(0.98, animation: "opacity|A", at: 10.0 + 1.0 / 60)
        let next = edges.add(0.95, animation: "opacity|A", at: 10.0 + 2.0 / 60)
        #expect(!first)
        #expect(!start)
        #expect(!next)
    }
}
#endif
