import Foundation
import Testing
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
}
