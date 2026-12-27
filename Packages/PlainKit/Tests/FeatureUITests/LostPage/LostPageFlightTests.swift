@testable import FeatureUI
import Foundation
import Testing

/// The error page's small game, as numbers: the same run at every frame rate, and kind to someone
/// who has never played it.
@Suite struct LostPageFlightTests {
    typealias Rule = LostPageFlight.Rule

    /// The field on every kind of screen, in the flight's units: a phone, a small one, a phone on its
    /// side, both Duo screens, an iPad.
    static let fields: [(width: Double, height: Double)] = [(350, 598), (415, 598), (1090, 375), (582, 595), (1160, 598), (465, 598)]

    private struct Chance {
        var state: UInt64
        mutating func unit() -> Double {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Double(state >> 11) / Double(1 << 53)
        }

        mutating func normal() -> Double { (-2 * log(max(1e-12, unit()))).squareRoot() * cos(2 * .pi * unit()) }
    }

    /// Plays one run as a person does: a tap comes `delay` seconds after it is decided, for where the
    /// plane will be by then, `aim` units and `timing` seconds off (one spread).
    private func score(_ field: (width: Double, height: Double), seed: UInt64, delay: Double, aim: Double, timing: Double) -> Int {
        var flight = LostPageFlight(width: field.width, height: field.height, seed: seed)
        var chance = Chance(state: seed &* 7919 &+ 13), due: Double?, time = 0.0
        let share = flight.share
        var miss = chance.normal() * aim * share
        while flight.phase == .flying, flight.score < 300 {
            if let tap = due, time >= tap {
                flight.puff()
                due = nil
                miss = chance.normal() * aim * share
            }
            if due == nil, let next = flight.strips.first(where: { !$0.isPassed }) {
                let y = flight.y + flight.velocity * delay - Rule.gravity * share * delay * delay / 2
                let speed = flight.velocity - Rule.gravity * share * delay
                if y < next.gapY - 26 * share + miss, speed < 60 * share { due = time + max(0.02, delay + chance.normal() * timing) }
            }
            _ = flight.advance(by: 1 / 120)
            time += 1 / 120
        }
        return flight.score
    }

    @Test func theSameRunAt60And120() {
        // Taps at fixed times, on both rates' frames.
        func run(_ rate: Int) -> LostPageFlight {
            var flight = LostPageFlight(width: 344, seed: 5)
            for frame in 1 ... rate * 3 {
                _ = flight.advance(by: 1 / Double(rate))
                if frame % (rate / 2) == 0 { flight.puff() }
            }
            return flight
        }
        let slow = run(60), fast = run(120)
        #expect(abs(slow.shownY - fast.shownY) < 0.01)
        #expect(abs(slow.travelled - fast.travelled) < 0.01)
        #expect(slow.phase == fast.phase)
        #expect(slow.score == fast.score)
    }

    /// A field with no strip near the plane.
    private func clear(height: Double = Rule.fullHeight) -> LostPageFlight {
        LostPageFlight(width: 344, height: height, firstStrip: 3000, seed: 1)
    }

    /// The first kick, from the ground: up at once, high enough to look ahead, and no loss.
    @Test func theRunStartsFromTheGround() {
        var flight = clear(), top = 0.0
        #expect(flight.y == Rule.liesAt)
        #expect(!flight.advance(by: 1 / 120).ended)
        #expect(flight.y > Rule.liesAt + 5)
        while flight.velocity > 0 {
            _ = flight.advance(by: 1 / 120)
            top = max(top, flight.y)
        }
        #expect(flight.phase == .flying)
        #expect(abs(top - Rule.takeOff) < 3)
    }

    /// The same kick whatever came before: at once, and its top after 0.29 s. Then a fall that speeds
    /// up, with the nose after it.
    @Test(arguments: [Rule.fullHeight, 375]) func aTapKicksAndTheFallHasWeight(height: Double) {
        var flight = clear(height: height)
        let share = height / Rule.fullHeight
        while flight.velocity > -200 * share { _ = flight.advance(by: 1 / 120) }
        #expect(flight.tilt < 15)
        let from = flight.y
        flight.puff()
        _ = flight.advance(by: 1 / 120)
        #expect(flight.y - from > 2 * share, "the very next frame")
        for _ in 0 ..< 7 { _ = flight.advance(by: 1 / 120) }
        #expect(flight.tilt > 18, "the nose is up within a few frames")
        var time = 8.0 / 120, top = flight.y
        while flight.velocity > 0 {
            _ = flight.advance(by: 1 / 120)
            time += 1 / 120
            top = max(top, flight.y)
        }
        #expect(abs((top - from) / height - 0.085) < 0.005, "the same share of what is seen on every screen")
        #expect(abs(time - 0.29) < 0.02)
        #expect(flight.tilt > 15, "it holds")
        var speeds: [Double] = []
        while flight.phase == .flying {
            speeds.append(-flight.velocity)
            _ = flight.advance(by: 1 / 120)
        }
        #expect(zip(speeds, speeds.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @Test func aLongFallIsADive() {
        #expect(LostPageFlight.nose(at: Rule.kick) == Rule.noseUp)
        #expect(LostPageFlight.nose(at: 0) == Rule.noseUp)
        #expect(LostPageFlight.nose(at: Rule.fallLimit) <= -70)
        #expect(LostPageFlight.nose(at: Rule.fallLimit * 0.5, share: 0.5) <= -70)
    }

    /// A touch: a small knock, then it drops straight down.
    @Test func aHitDropsThePlane() {
        var flight = LostPageFlight(width: 344, seed: 3), high = 0.0
        while flight.phase == .flying {
            if flight.y < 300, flight.velocity < 0 { flight.puff() }
            _ = flight.advance(by: 1 / 120)
            if flight.travelled > 3000 { break }
        }
        #expect(flight.phase == .falling)
        let from = flight.y, there = flight.travelled
        while flight.phase == .falling {
            _ = flight.advance(by: 1 / 120)
            high = max(high, flight.y)
        }
        #expect(high - from < 8)
        #expect(flight.travelled == there, "the world stands still")
        #expect(flight.y == Rule.liesAt)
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
            let height = seed.isMultiple(of: 2) ? Rule.leastHeight : Rule.fullHeight, share = height / Rule.fullHeight
            let strips = LostPageFlight(width: 1800, height: height, seed: UInt64(seed)).strips
            for (one, next) in zip(strips, strips.dropFirst()) {
                #expect(abs(one.gapY - next.gapY) <= Rule.gapStep * share + 0.001)
                #expect(next.gapY - next.gap / 2 >= Rule.gapMargin * share - 0.001)
                #expect(next.gapY + next.gap / 2 <= height - Rule.gapMargin * share + 0.001)
            }
        }
    }

    /// The strips may still be drawn when a run starts: the plane has clear air for them.
    @Test(arguments: fields.indices) func aNewRunHasClearAirForASecond(field: Int) {
        let (width, height) = Self.fields[field]
        var flight = LostPageFlight(width: width, height: height, seed: 7)
        _ = flight.advance(by: 1 / 120)
        #expect(flight.isOffTheGround)
        for _ in 0 ..< 120 {
            if flight.velocity < 0 { flight.puff() }
            #expect(flight.isClear)
            _ = flight.advance(by: 1 / 120)
        }
    }

    /// From every gap there is a way through the next, on every screen: all that a player could do,
    /// a tap or none thirty times a second, always leaves many ways open.
    @Test(arguments: fields.indices) func everyGapCanBePassedFromTheOneBefore(field: Int) {
        let (width, height) = Self.fields[field], share = height / Rule.fullHeight
        // The last gaps are the narrowest and the fastest: a run that reaches them all.
        var least = Int.max
        var states = [LostPageFlight(width: width, height: height, seed: 7)]
        while let one = states.first, one.score < 32 {
            var seen = Set<Int>(), next: [LostPageFlight] = []
            for state in states {
                for taps in [false, true] {
                    var flight = state
                    if taps { flight.puff() }
                    _ = flight.advance(by: 1 / 30)
                    guard flight.phase == .flying else { continue }
                    // Near enough to another one is the same one.
                    let key = Int(flight.y / (12 * share)) * 1000 + Int((flight.velocity / share + 1000) / 90)
                    if seen.insert(key).inserted { next.append(flight) }
                }
            }
            states = next
            if one.score > 0 { least = min(least, states.count) }
        }
        #expect(!states.isEmpty && least > 15, "\(least) ways open")
    }

    /// Someone new gets a few points, someone at home in it more, nobody goes on for ever; and it is
    /// as hard on every screen.
    @Test func aPersonGetsSomePointsButNotEndlessOnes() {
        for field in Self.fields {
            func scores(_ delay: Double, _ aim: Double, _ timing: Double) -> [Int] {
                (1 ... 60).map { score(field, seed: $0, delay: delay, aim: aim, timing: timing) }.sorted()
            }
            let new = scores(0.25, 26, 0.06), used = scores(0.2, 14, 0.035)
            print("lost page \(Int(field.width))x\(Int(field.height)): new p50 \(new[30]), used p10 \(used[6]) p50 \(used[30]) p90 \(used[54]) most \(used[59])")
            #expect((2 ... 8).contains(new[30]))
            #expect(used[6] >= 2)
            #expect((9 ... 30).contains(used[30]))
            #expect(used[59] < 150)
        }
    }

    /// A fold or a turn in a run: the strips reach the new edge, and the plane stays in the world.
    @Test func aRunGoesOnInAnotherSize() {
        var flight = LostPageFlight(width: 350, height: 596, seed: 3)
        flight.setField(width: 820, height: 340, planeX: 200)
        #expect((flight.strips.last?.x ?? 0) >= 820)
        _ = flight.advance(by: 1 / 60)
        #expect(flight.y <= 340)
        #expect(flight.phase == .flying)
    }
}
