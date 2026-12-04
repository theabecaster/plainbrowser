@testable import Soundtrack
import Foundation
import Testing

/// The scheduler's arithmetic, the clock other consumers follow, and the update intros' ladder.
@Suite struct SoundtrackMathTests {
    private let eighth: Int64 = 15_000

    @Test func theNextEighthIsNeverInsideTheLead() {
        // On a line with no lead: that line.
        #expect(SoundtrackMath.nextGridFrame(after: 30_000, lead: 0, grid: eighth) == 30_000)
        // Just past a line: the next one.
        #expect(SoundtrackMath.nextGridFrame(after: 30_001, lead: 0, grid: eighth) == 45_000)
        // The lead pushes past a line that is too close.
        #expect(SoundtrackMath.nextGridFrame(after: 29_000, lead: 1_440, grid: eighth) == 45_000)
        #expect(SoundtrackMath.nextGridFrame(after: 28_000, lead: 1_440, grid: eighth) == 30_000)
        // Before the players start (negative frames): the first line at or after.
        #expect(SoundtrackMath.nextGridFrame(after: -2_400, lead: 1_440, grid: eighth) == 0)
        #expect(SoundtrackMath.nextGridFrame(after: -20_000, lead: 1_440, grid: eighth) == -15_000)
        // Everywhere: on the grid, at least the lead away, under one grid step more.
        for frame in stride(from: Int64(-40_000), to: 1_000_000, by: 777) {
            let target = SoundtrackMath.nextGridFrame(after: frame, lead: 1_440, grid: eighth)
            #expect(target % eighth == 0)
            #expect(target - frame >= 1_440)
            #expect(target - frame < 1_440 + eighth)
        }
    }

    @Test func stingersKeepTwoBeatsApart() {
        let gap: Int64 = 60_000
        #expect(SoundtrackMath.playsStinger(at: 15_000, lastStinger: nil, gap: gap))
        #expect(!SoundtrackMath.playsStinger(at: 60_000, lastStinger: 15_000, gap: gap))
        #expect(SoundtrackMath.playsStinger(at: 75_000, lastStinger: 15_000, gap: gap))
    }

    @Test func rampsMoveSmoothlyAndRetargetFromWhereTheyAre() {
        var ramp = SoundtrackRamp(0)
        #expect(ramp.value(at: 0) == 0)
        #expect(!ramp.isRunning(at: 0))
        ramp.move(to: 1, at: 1_000, over: 4_800)
        #expect(ramp.value(at: 0) == 0)
        #expect(ramp.value(at: 1_000) == 0)
        #expect(abs(ramp.value(at: 3_400) - 0.5) < 1e-9)
        #expect(ramp.value(at: 5_800) == 1)
        #expect(ramp.isRunning(at: 3_400))
        #expect(!ramp.isRunning(at: 5_800))
        // Never outside its ends, never backwards.
        var last = 0.0
        for frame in stride(from: Int64(1_000), through: 5_800, by: 100) {
            let value = ramp.value(at: frame)
            #expect(value >= last && value <= 1)
            last = value
        }
        // A new target mid-ramp starts from the value there: no jump.
        let before = ramp.value(at: 3_400)
        ramp.move(to: 0, at: 3_400, over: 2_400)
        #expect(ramp.value(at: 3_400) == before)
        #expect(ramp.value(at: 5_800) == 0)
        // A move over no time is a set.
        ramp.move(to: 0.3, at: 6_000, over: 0)
        #expect(ramp.value(at: 6_000) == 0.3)
        #expect(!ramp.isRunning(at: 6_000))
    }

    @Test func theTimelineConvertsBeatsAndHostTimesBothWays() {
        let start = HostClock.now
        let timeline = SoundtrackTimeline(generation: 3, beatZeroHostTime: start, bpm: 96, loopBeats: 32, outputLatency: 0.02, hasAudio: true)
        #expect(timeline.hostTime(ofBeat: 0) == start)
        // A beat at 96 BPM is 625 ms.
        let oneBeat = timeline.hostTime(ofBeat: 1) - start
        #expect(abs(HostClock.seconds(forTicks: oneBeat) - 0.625) < 1e-6)
        for beat in [0.0, 0.5, 1, 31.5, 32, 100.25, 2_000] {
            #expect(abs(timeline.beat(atHostTime: timeline.hostTime(ofBeat: beat)) - beat) < 1e-6)
        }
        // Before beat 0.
        #expect(abs(timeline.beat(atHostTime: timeline.hostTime(ofBeat: -0.5)) + 0.5) < 1e-6)
        // The loop's position.
        #expect(timeline.loopBeat(33.5) == 1.5)
        #expect(timeline.loopBeat(32) == 0)
        #expect(timeline.loopBeat(-0.5) == 31.5)
    }

    @Test func updateIntrosClimbTheLadderForAnySlideCount() {
        func rungs(_ count: Int) -> [Int] { (0 ..< count).map { SoundtrackCue.updateRung(slide: $0, of: count) } }
        #expect(rungs(1) == [4])
        #expect(rungs(2) == [1, 5])
        #expect(rungs(3) == [1, 3, 5])
        #expect(rungs(4) == [1, 2, 4, 5])
        #expect(rungs(5) == [1, 2, 3, 4, 5])
        #expect(rungs(8) == [1, 2, 2, 3, 3, 4, 4, 5])
        for count in 2 ... 12 {
            let ladder = rungs(count)
            #expect(ladder.first == 1 && ladder.last == 5)
            #expect(ladder == ladder.sorted())
            #expect(ladder.allSatisfy { (1 ... 5).contains($0) })
            // Never a skipped rung once there are five slides.
            if count >= 5 { #expect(Set(ladder) == [1, 2, 3, 4, 5]) }
        }
        // Out of range is held to the ends.
        #expect(SoundtrackCue.updateRung(slide: -1, of: 3) == 1)
        #expect(SoundtrackCue.updateRung(slide: 9, of: 3) == 5)
        #expect(SoundtrackCue.update(slide: 1, of: 3).scene == "update-3")
    }

    @Test func isolatedRunsAreOffUnlessAskedToRunSilently() {
        #expect(Soundtrack.launchMode(arguments: ["Plain"]) == .on)
        #expect(Soundtrack.launchMode(arguments: ["Plain", "-PlainInMemoryStore"]) == .off)
        #expect(Soundtrack.launchMode(arguments: ["Plain", "-PlainTestStore", "-PlainSoundtrack", "silent"]) == .silent)
        // The argument does nothing outside an isolated run, and nothing else turns sound on in one.
        #expect(Soundtrack.launchMode(arguments: ["Plain", "-PlainSoundtrack", "silent"]) == .on)
        #expect(Soundtrack.launchMode(arguments: ["Plain", "-PlainInMemoryStore", "-PlainSoundtrack", "on"]) == .off)
        #expect(Soundtrack.launchMode(arguments: ["Plain", "-PlainInMemoryStore", "-PlainSoundtrack"]) == .off)
    }
}
