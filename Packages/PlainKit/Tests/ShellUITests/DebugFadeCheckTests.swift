#if os(iOS) && DEBUG
@testable import ShellUI
import QuartzCore
import Testing

/// Debug builds: the fades as the app asks for them (`DebugFadeCheck`), and the coarse check on
/// what is drawn (`DebugOpacityBackstop`).
@MainActor
struct DebugFadeCheckTests {
    private let ease = DebugFadeCheck.points(CAMediaTimingFunction(name: .easeInEaseOut))

    private func fade(from: CGFloat, to: CGFloat, duration: CFTimeInterval = 0.2) -> DebugFadeCheck.Fade {
        .init(start: nil, from: from, to: to, duration: duration, timing: ease)
    }

    private func ask(_ check: inout DebugFadeCheck, _ fade: DebugFadeCheck.Fade, at now: CFTimeInterval, begin: CFTimeInterval? = nil, wanted: Bool, seen: Bool = true) {
        check.rendered()
        check.requested(fade, at: now, wanted: wanted, seen: seen)
        if let begin { check.began(at: begin) }
    }

    /// 8.6 a second at its steepest. Clean, whatever a frame's sample read.
    @Test func theProbesFadeIsClean() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1), at: 10, begin: 10, wanted: true)
        for _ in 0..<12 { check.frame(wanted: true) }
        #expect(check.issues.isEmpty)
    }

    /// The state wants it gone and no fade is asked for: caught on the second frame.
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

    @Test func aFadeAgainstTheStateIsCaught() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 1, to: 0), at: 10, wanted: true)
        #expect(check.issues.first?.hasPrefix("against") == true)
    }

    /// 1 over 0.05 s, ease in and out, peaks near 34 a second.
    @Test func aFastFadeIsCaught() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1, duration: 0.05), at: 10, wanted: true)
        #expect(check.issues.first?.hasPrefix("fast") == true)
    }

    /// Timed from when Core Animation began the fade before (here 30 ms after it was asked for).
    /// From anywhere else it is a jump.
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

    /// It never moved: the turn starts at its start.
    @Test func aFadeReplacedBeforeItBeganStaysWhereItStarted() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1), at: 10, wanted: true)
        ask(&check, fade(from: 0, to: 0), at: 10.005, wanted: false)
        #expect(check.issues.isEmpty)
    }

    /// It starts no timeline for the first fade asked once the app is back.
    @Test func aFadeAskedInTheBackgroundIsNotJudgedForItsStart() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1), at: 10, begin: 10, wanted: true)
        ask(&check, fade(from: 1, to: 0), at: 10.05, wanted: false, seen: false)
        #expect(check.issues.isEmpty)
        #expect(check.unseen == 1)
        ask(&check, fade(from: 0.2, to: 1), at: 12, wanted: true, seen: true)
        #expect(check.issues.isEmpty)
    }

    @Test func aFadeAskedInTheBackgroundAgainstTheStateIsStillCaught() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 1, to: 1), at: 10, wanted: false, seen: false)
        #expect(check.issues.count == 1)
        #expect(check.issues.first?.hasPrefix("against") == true)
    }

    /// A late sample and its catch-up pass, and so does a fade sampled 50 ms apart.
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

    /// 1 -> 0.5 -> 1 with no opacity animation stays under the backstop's 0.75 threshold, so
    /// `DebugSteadyOpacity` catches it.
    @Test func aFlashDuringASpringIsCaught() {
        var steady = DebugSteadyOpacity()
        let first = steady.add(1, animated: false, at: 10)
        let dip = steady.add(0.5, animated: false, at: 10 + 1.0 / 60)
        let back = steady.add(1, animated: false, at: 10 + 2.0 / 60)
        #expect(!first)
        #expect(dip)
        #expect(back)
    }

    @Test func aSnapReadLateIsCaught() {
        var steady = DebugSteadyOpacity()
        let first = steady.add(0, animated: false, at: 10)
        let snap = steady.add(1, animated: false, at: 10 + 1.0 / 60)
        #expect(!first)
        #expect(snap)
    }

    @Test func anAnimatedFadeIsNotASnap() {
        var steady = DebugSteadyOpacity()
        let samples: [(CGFloat, Bool)] = [(0, true), (0.3, true), (0.6, true), (1, true), (1, false)]
        var snaps = 0
        for (offset, sample) in samples.enumerated() {
            if steady.add(sample.0, animated: sample.1, at: 10 + Double(offset) / 60) { snaps += 1 }
        }
        #expect(snaps == 0)
    }

    @Test func aFadeEndingEarlyIsASnap() {
        var steady = DebugSteadyOpacity()
        let first = steady.add(0.6, animated: true, at: 10)
        let snap = steady.add(1.0, animated: false, at: 10.017)
        #expect(!first)
        #expect(snap)
    }

    /// Within a frame's travel of its end value.
    @Test func aFadeEndingOnTimeIsNoSnap() {
        var steady = DebugSteadyOpacity()
        let first = steady.add(0.97, animated: true, at: 10)
        let end = steady.add(1.0, animated: false, at: 10.017)
        #expect(!first)
        #expect(!end)
    }

    /// Larger than 0.03, under the same animation id.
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

    @Test func aReversalWithNoAnimationIsCaught() {
        var reversal = DebugOpacityReversal()
        let first = reversal.add(1, animation: nil)
        let dip = reversal.add(0.96, animation: nil)
        let back = reversal.add(1, animation: nil)
        #expect(!first)
        #expect(!dip)
        #expect(back)
    }

    /// A different animation id.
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

    @Test func smallJitterIsNoReversal() {
        var reversal = DebugOpacityReversal()
        let first = reversal.add(0.50, animation: "opacity|1")
        let up = reversal.add(0.52, animation: "opacity|1")
        let jitter = reversal.add(0.51, animation: "opacity|1")
        #expect(!first)
        #expect(!up)
        #expect(!jitter)
    }

    /// Snapping to its end while the curve is still mid-way: a `drawn` issue.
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

    /// Such as an ancestor dimming. Caught once per fade.
    @Test func aDipInsideAFadeIsCaught() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0.9, to: 1, duration: 0.2), at: 10, begin: 10, wanted: true)
        check.drawn(0.9, at: 10.0)
        check.drawn(0.45, at: 10.017)
        check.drawn(0.98, at: 10.034)
        #expect(check.issues.count == 1)
        #expect(check.issues.first?.hasPrefix("drawn") == true)
    }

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

    /// It has no fade timeline, so it is judged against the foreground presentation sample drawn
    /// before it.
    @Test func theFirstFadeBackFromTheBackgroundIsJudgedAgainstWhatIsDrawn() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1), at: 10, begin: 10, wanted: true)
        ask(&check, fade(from: 1, to: 0), at: 10.1, wanted: false, seen: false)
        check.drawn(0.5, at: 12)
        ask(&check, fade(from: 1, to: 0), at: 12.016, wanted: false)
        #expect(check.issues.count == 1)
        #expect(check.issues.first?.hasPrefix("jump") == true)
    }

    @Test func aFastFadeInTheBackgroundIsStillCaught() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 0, to: 1, duration: 0.01), at: 10, wanted: true, seen: false)
        #expect(check.issues.count == 1)
        #expect(check.issues.first?.hasPrefix("fast") == true)
    }

    @Test func jumpCheckingResumesAfterTheBackground() {
        var check = DebugFadeCheck()
        ask(&check, fade(from: 1, to: 0), at: 10, wanted: false, seen: false)
        ask(&check, fade(from: 0, to: 1), at: 12, begin: 12.03, wanted: true)
        ask(&check, fade(from: 0.5, to: 0), at: 12.1, wanted: false)
        #expect(check.issues.count == 1)
        #expect(check.issues.first?.hasPrefix("jump") == true)
    }

    /// 1.00 none -> 0.50 A -> 1.00 B -> 1.00 none: the boundary rule (`DebugOpacityEdges`).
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

    /// 1.00 none -> 0.98 A -> 0.95 A.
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
