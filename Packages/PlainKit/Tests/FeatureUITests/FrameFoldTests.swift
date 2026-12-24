import BrowserCore
import DesignSystem
import Foundation
import Testing
@testable import FeatureUI

/// The paper frame's way (docs/decisions.md, "Frameless: the frame opens"): what a progress draws
/// and what is felt with it. The look is checked in films.
@MainActor @Suite struct FrameFoldTests {
    private func move(from: Double = 0, to: Double, velocity: Double = 0) -> FrameFold.Move {
        FrameFold.Move(from: from, to: to, velocity: velocity, spring: FrameFold.spring(to: to), start: 100)
    }

    @Test func nothingShowsAtEitherEnd() {
        #expect(FrameFold.opacity(at: 0) == 0)
        #expect(FrameFold.opacity(at: 1) == 1)
        for side in FrameFold.Side.allCases {
            let flat = FrameFold.pose(side, at: 0), gone = FrameFold.pose(side, at: 1)
            #expect(flat == .init(open: 0, angle: 0, curl: 0, bow: 0))
            // Past edge-on for an eye 1.5 long sides away: off the screen.
            #expect(gone.open == 1 && gone.angle > .pi / 2)
            #expect(abs(gone.curl) < 1e-9 && abs(gone.bow) < 1e-9)
        }
    }

    @Test func theWayIsOneNumberAndNeverJumps() {
        for side in FrameFold.Side.allCases {
            var last = FrameFold.pose(side, at: 0)
            for step in 1...500 {
                let pose = FrameFold.pose(side, at: Double(step) / 500)
                #expect(pose.angle >= last.angle)
                #expect(abs(pose.angle - last.angle) < 0.01 && abs(pose.curl - last.curl) < 0.02 && abs(pose.bow - last.bow) < 0.01)
                // The hinge never lifts below the page, and the paper gives without folding over.
                #expect(pose.curl <= 2 * pose.angle && pose.bow <= pose.angle && pose.curl < .pi / 4)
                last = pose
            }
        }
    }

    @Test func aProgressPastItsEndsDrawsTheEnds() {
        #expect(FrameFold.pose(.top, at: -0.1) == FrameFold.pose(.top, at: 0))
        #expect(FrameFold.pose(.bottom, at: 1.1) == FrameFold.pose(.bottom, at: 1))
        #expect(FrameFold.opacity(at: -0.1) == 0 && FrameFold.opacity(at: 1.1) == 1)
    }

    @Test func theSidesLetGoOneAfterAnother() {
        let way = move(to: 1)
        let starts = FrameFold.Side.allCases.map { side in
            way.time(passing: FixedChoices.framelessFoldStagger * Double(side.rawValue) + 0.001) ?? 0
        }
        for (first, next) in zip(starts, starts.dropFirst()) { #expect(next - first > 0.005 && next - first < 0.05) }
    }

    @Test func bothWaysAreShortAndTheWayBackIsNoLonger() {
        let into = move(to: 1).time(passing: 0.99) ?? 9, back = move(from: 1, to: 0).time(passing: 0.01) ?? 9
        #expect(into <= 0.5)
        #expect(back <= into)
        // Seen to turn, and off the screen soon.
        let clears = move(to: 1).time(passing: FixedChoices.framelessFoldClears) ?? 9
        #expect(clears > 0.18 && clears < 0.3)
    }

    @Test func theWidthFitsEveryWindow() {
        let widths = [CGSize(width: 320, height: 480), CGSize(width: 375, height: 667), CGSize(width: 440, height: 956),
                      CGSize(width: 956, height: 440), CGSize(width: 951, height: 669), CGSize(width: 1376, height: 1032)].map(FrameFold.width)
        #expect(widths.allSatisfy { FixedChoices.framelessFoldWidths.contains($0) })
        #expect(widths[2] == widths[3])
    }

    // MARK: Felt

    @Test func theFiguresKeepTheLimits() throws {
        let into = try #require(FrameFold.figure(for: move(to: 1))), back = try #require(FrameFold.figure(for: move(from: 1, to: 0)))
        #expect(into.keepsLimits() && back.keepsLimits())
        #expect(into.taps.map(\.style) == [.soft, .rigid])
        #expect(back.taps.map(\.style) == [.soft])
        for figure in [FrameFold.crossfadeFigure(in: true), FrameFold.crossfadeFigure(in: false)] {
            #expect(figure.taps.count == 1 && figure.keepsLimits())
        }
    }

    @Test func theTapsAreTheMotionsOwnMoments() throws {
        let frame = 1.0 / 120
        let into = move(to: 1), taps = try #require(FrameFold.figure(for: into)).taps
        for (tap, at) in zip(taps, [FixedChoices.framelessFoldAppears, FixedChoices.framelessFoldClears]) {
            #expect(into.value(at: into.start + tap.time) >= at && into.value(at: into.start + tap.time - frame) < at)
        }
        let back = move(from: 1, to: 0), landing = try #require(FrameFold.figure(for: back)?.taps.first)
        #expect(back.value(at: back.start + landing.time) <= FixedChoices.framelessFoldLands)
        #expect(back.value(at: back.start + landing.time - frame) > FixedChoices.framelessFoldLands)
    }

    @Test func turnedBackMidwayOnlyWhatIsAheadIsFelt() throws {
        #expect(FrameFold.figure(for: move(from: 0.05, to: 0)) == nil)
        #expect(try #require(FrameFold.figure(for: move(from: 0.5, to: 0, velocity: 4))).taps.count == 1)
        #expect(try #require(FrameFold.figure(for: move(from: 0.5, to: 1, velocity: -3))).taps.map(\.style) == [.rigid])
    }

    @Test func aTurnGoesOnFromWhereItIsAtItsSpeed() {
        let into = move(to: 1), time = 100.1, value = into.value(at: time)
        let speed = (into.value(at: time + 1e-4) - value) / 1e-4
        let back = FrameFold.Move(from: value, to: 0, velocity: speed, spring: FrameFold.spring(to: 0), start: time)
        #expect(back.value(at: time) == value)
        #expect(abs((back.value(at: time + 1e-4) - value) / 1e-4 - speed) < 0.1)
    }
}
