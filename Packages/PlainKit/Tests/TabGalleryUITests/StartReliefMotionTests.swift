import BrowserCore
import Foundation
import Testing
@testable import DesignSystem
@testable import TabGalleryUI

/// The start screen into the paper and out of it: its poses, its times and a change of mind.
@Suite struct StartReliefMotionTests {
    typealias Motion = StartReliefMotion

    @Test func atRestIsTheLiveView() {
        #expect(Motion.pose(1) == Motion.Pose(relief: 0, cover: 1, settled: 1, words: 1))
        for rank in [0.58, 0.75, 1] { #expect(Motion.through(1, rank: rank) == 1) }
    }

    @Test func underThePaperNothingShows() {
        #expect(Motion.pose(0) == Motion.Pose(relief: 0, cover: 0, settled: 0, words: 0))
        for rank in [0.58, 0.75, 1] { #expect(Motion.through(0, rank: rank) == 0) }
    }

    @Test func aShapeStandsBlankBeforeItsColorAndItsWordsComeLast() {
        let blank = Motion.pose(Motion.blank)
        #expect(blank.relief > 0.8)
        #expect(blank.cover == 0)
        for share in stride(from: 0.0, through: 1, by: 0.01) {
            let pose = Motion.pose(share)
            #expect((0...1.0001).contains(pose.relief))
            #expect(pose.words == 0 || pose.cover > 0.8)
            #expect(pose.settled <= pose.cover)
        }
    }

    /// The highest places first: the fold before the ring before the sky.
    @Test func colorComesFromTheTop() {
        #expect(Motion.through(0.2, rank: 1) > Motion.through(0.2, rank: 0.85))
        for cover in [0.2, 0.4, 0.6] {
            #expect(Motion.through(cover, rank: 1) >= Motion.through(cover, rank: 0.85))
            #expect(Motion.through(cover, rank: 0.85) >= Motion.through(cover, rank: 0.58))
        }
    }

    @Test func theWayBackEndsInTimeAndTheWayInBeforeTheSheetIsThere() {
        for part in Motion.Part.allCases {
            #expect(Motion.Leg(part, up: true, from: 0, start: 0).ends <= 0.45)
            #expect(Motion.Leg(part, up: false, from: 1, start: 0).ends <= 0.125)
            let made = Motion.Leg(part, up: true, from: 0, start: 0, pace: Motion.making).ends
            #expect(made <= 0.8)
        }
        #expect((0.6...0.8).contains(Motion.Leg(.captions, up: true, from: 0, start: 0, pace: Motion.making).ends))
    }

    @Test func theTapsAreOnTheMotionsOwnMoments() {
        let sinks = Motion.Leg(.shortcuts, up: false, from: 1, start: 0), rises = Motion.Leg(.shortcuts, up: true, from: 0, start: 0)
        #expect(abs(Motion.pose(sinks.share(at: Motion.goingFelt)).cover - 0.5) < 0.01)
        #expect(abs(Motion.pose(rises.share(at: Motion.comingFelt)).cover - 0.5) < 0.01)
    }

    /// Turned back anywhere, each part goes on from the share on screen, and part of the way takes
    /// that part of the time.
    @Test func aTurnBackHasNoJump() {
        for part in Motion.Part.allCases {
            for moment in stride(from: 0.0, through: 0.44, by: 0.02) {
                let up = Motion.Leg(part, up: true, from: 0, start: 10)
                let now = 10 + moment
                let down = Motion.Leg(part, up: false, from: up.share(at: now), start: now)
                #expect(abs(down.share(at: now) - up.share(at: now)) < 1e-9)
                #expect(down.share(at: down.ends) == 0)
                #expect(down.length <= Motion.clock(part).under + 1e-9)
            }
        }
    }

    @Test func aFingerUncoversOnlyBlankPaper() {
        for uncovered in stride(from: 0.0, through: 1, by: 0.05) {
            for part in Motion.Part.allCases {
                let share = Motion.held(part, uncovered: uncovered)
                #expect(part.isShape || share == 0)
                #expect(Motion.pose(share).cover == 0)
            }
            #expect(Motion.held(.mark, uncovered: uncovered) >= Motion.held(.shortcuts, uncovered: uncovered))
        }
        #expect(Motion.held(.shortcuts, uncovered: 1) == Motion.blank)
    }

    /// A new tab: made slowly, and bound for the sheet before it is all there. One way, no jump, and
    /// its points say the same as the way itself.
    @Test func aPartIsMadeAndThenGoesUnderWithNoJump() {
        for part in Motion.Part.allCases {
            var way = Motion.Way(resting: 0)
            way.turn(part, up: true, at: 10, now: 10, pace: Motion.making)
            way.turn(part, up: false, at: 10.5, now: 10)
            #expect(way.stretches.count == 3 || way.stretches.count == 2)
            #expect(way.leg.to == 0)
            var last = way.share(at: 10)
            for moment in stride(from: 10.0, through: 10.7, by: 0.001) {
                let share = way.share(at: moment)
                #expect(abs(share - last) < 0.025, "\(part) at \(moment)")
                last = share
            }
            let points = way.points(step: 1 / 60)
            #expect(zip(points, points.dropFirst()).allSatisfy { $0.time <= $1.time })
            // None: words whose turn had not come when the sheet did.
            #expect((points.last?.share ?? 0) == 0)
            for point in points { #expect(abs(way.share(at: point.time) - point.share) < 1e-6) }
        }
    }

    /// A key at 0.2 s: the sheet that was to come at 0.5 s comes now, and what was planned is off.
    @Test func aKeyBringsTheSheetFromWhereThePartsAre() {
        var way = Motion.Way(resting: 0)
        way.turn(.mark, up: true, at: 10, now: 10, pace: Motion.making)
        way.turn(.mark, up: false, at: 10.5, now: 10)
        let there = way.share(at: 10.2)
        way.turn(.mark, up: false, at: 10.2, now: 10.2)
        #expect(there > 0 && there < 1)
        #expect(way.share(at: 10.2) == there)
        #expect(way.leg.ends < 10.5)
        #expect(way.share(at: 11) == 0)
    }

    @Test func aNewTabIsFeltAsItsMarkAndItsLastShapeComeUp() throws {
        let mark = try #require(Motion.felt(on: .init(.mark, up: true, from: 0, start: 0, pace: Motion.making)))
        let last = try #require(Motion.felt(on: .init(.shortcuts, up: true, from: 0, start: 0, pace: Motion.making)))
        #expect(abs(mark - 0.256) < 0.001)
        #expect(abs(last - 0.464) < 0.001)
        #expect(last < FixedChoices.newTabSheetDelay)
        #expect(Motion.felt(on: .init(.shortcuts, up: true, from: 0.9, start: 0)) == nil, "past it already")
        #expect(abs((Motion.felt(on: .init(.shortcuts, up: false, from: 1, start: 0)) ?? 0) - Motion.goingFelt) < 1e-9)
        #expect(abs((Motion.felt(on: .init(.shortcuts, up: true, from: 0, start: 0)) ?? 0) - Motion.comingFelt) < 1e-9)
    }
}
