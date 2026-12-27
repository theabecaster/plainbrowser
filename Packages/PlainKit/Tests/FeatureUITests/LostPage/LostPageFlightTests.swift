@testable import FeatureUI
import Testing

/// The error page's small game, as numbers: the same run at every frame rate, and kind to someone
/// who has never played it.
@Suite struct LostPageFlightTests {
    typealias Rule = LostPageFlight.Rule

    /// Plays one run at `rate` frames a second. The player looks at where the plane was `delay`
    /// seconds ago and taps when it is under the next gap's middle, give or take `sloppiness`.
    private func play(rate: Double, seed: UInt64, delay: Double, sloppiness: Double, height: Double = 596, seconds: Double = 90) -> LostPageFlight {
        var flight = LostPageFlight(width: 350, height: height, seed: seed)
        var seen: [(time: Double, y: Double, aim: Double)] = []
        var noise = seed &* 31 &+ 7, error = 0.0, sinceTap = 0.0, time = 0.0
        while time < seconds, flight.phase == .flying {
            _ = flight.advance(by: 1 / rate)
            time += 1 / rate
            sinceTap += 1 / rate
            let next = flight.strips.first { $0.x + Rule.stripWidth / 2 > flight.planeX - 20 }
            seen.append((time, flight.y, (next?.gapY ?? 120) - 16))
            guard let then = seen.last(where: { $0.time <= time - delay }) else { continue }
            if then.y < then.aim + error, sinceTap > 0.22 {
                flight.puff()
                sinceTap = 0
                // One misjudgement for each tap, not one for each frame.
                noise = noise &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                error = (Double(noise >> 33) / Double(1 << 31) * 2 - 1) * sloppiness
            }
        }
        return flight
    }

    @Test func theSameRunAt60And120() {
        // Taps at fixed times, on both rates' frames.
        func run(_ rate: Int) -> LostPageFlight {
            var flight = LostPageFlight(width: 344, seed: 5)
            for frame in 1 ... rate * 2 {
                _ = flight.advance(by: 1 / Double(rate))
                if frame % (rate / 2) == 0 { flight.puff() }
            }
            return flight
        }
        let slow = run(60), fast = run(120)
        #expect(abs(slow.shownY - fast.shownY) < 2)
        #expect(abs(slow.travelled - fast.travelled) < 1)
        #expect(slow.phase == fast.phase)
        #expect(slow.score == fast.score)
    }

    @Test func aTapLiftsAndTheNoseFollows() {
        var flight = LostPageFlight(width: 344, seed: 1)
        let start = flight.y
        _ = flight.advance(by: 0.05)
        _ = flight.advance(by: 0.05)
        #expect(flight.y > start)
        #expect(flight.tilt > 5)
        for _ in 0 ..< 12 { _ = flight.advance(by: 0.05) }
        #expect(flight.tilt < 0)
        #expect(flight.velocity >= Rule.sinkLimit)
    }

    @Test func aLostRunEndsOnceAndLiesOnTheFloor() {
        var flight = LostPageFlight(width: 344, seed: 1)
        var ended = 0
        for _ in 0 ..< 600 { if flight.advance(by: 1 / 60).ended { ended += 1 } }
        #expect(ended == 1)
        #expect(flight.phase == .down)
        #expect(flight.y == Rule.liesAt)
        let rest = flight
        #expect(flight.advance(by: 1) == .init())
        #expect(flight == rest)
        flight.puff()
        #expect(flight == rest)
    }

    @Test func aLongPauseIsNotCaughtUp() {
        var flight = LostPageFlight(width: 344, seed: 1)
        _ = flight.advance(by: 30)
        #expect(flight.phase == .flying)
        #expect(flight.travelled <= Rule.speed.first * Rule.longestFrame + 0.001)
    }

    @Test func everyGapCanBeReached() {
        for seed in 0 ..< 200 {
            let height = seed.isMultiple(of: 2) ? Rule.leastHeight : 760
            let strips = LostPageFlight(width: 1800, height: height, seed: UInt64(seed)).strips
            for (one, next) in zip(strips, strips.dropFirst()) {
                #expect(abs(one.gapY - next.gapY) <= Rule.gapStep + 0.001)
                #expect(next.gapY - next.gap / 2 >= Rule.gapMargin - 0.001)
                #expect(next.gapY + next.gap / 2 <= height - Rule.gapMargin + 0.001)
            }
        }
    }

    /// Someone slow and unsure still passes a few gaps; someone steady is not stopped by the game.
    @Test func aFirstTimePlayerPassesAFewGaps() {
        func runs(_ delay: Double, _ sloppiness: Double) -> (worstTenth: Int, median: Int) {
            let scores = (0 ..< 200).map { play(rate: 60, seed: UInt64($0 + 1), delay: delay, sloppiness: sloppiness).score }.sorted()
            print("flight delay \(delay) sloppiness \(sloppiness): p10 \(scores[20]) p50 \(scores[100]) p90 \(scores[180])")
            return (scores[20], scores[100])
        }
        let unsure = runs(0.20, 24)
        #expect(unsure.worstTenth >= 1)
        #expect(unsure.median >= 3)
        #expect(runs(0.12, 10).median >= 15)
    }

    /// A phone on its side has a low world; the run is as kind there.
    @Test func aLowWorldIsNoHarder() {
        let scores = (0 ..< 100).map {
            play(rate: 60, seed: UInt64($0 + 1), delay: 0.20, sloppiness: 24, height: Rule.leastHeight).score
        }.sorted()
        #expect(scores[10] >= 1)
        #expect(scores[50] >= 3)
    }

    /// A fold or a turn in a run: the strips reach the new edge, and the plane stays in the world.
    @Test func aRunGoesOnInAnotherSize() {
        var flight = LostPageFlight(width: 350, height: 596, seed: 3)
        flight.setField(width: 820, height: 240)
        #expect((flight.strips.last?.x ?? 0) >= 820)
        _ = flight.advance(by: 1 / 60)
        #expect(flight.y <= 240)
        #expect(flight.phase == .flying)
    }
}
