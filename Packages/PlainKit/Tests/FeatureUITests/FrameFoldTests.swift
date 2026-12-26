import BrowserCore
import DesignSystem
import Foundation
import ObjectiveC
import Testing
@testable import FeatureUI

/// The paper frame's way (docs/decisions.md, "Frameless: the frame opens"): what a progress draws
/// and what is felt with it. The look is checked in films.
@MainActor @Suite struct FrameFoldTests {
    private func move(from: Double = 0, to: Double, velocity: Double = 0) -> FrameFold.Move {
        FrameFold.Move(from: from, to: to, velocity: velocity, spring: FrameFold.spring(to: to), start: 100)
    }

    @Test func nothingShowsAtEitherEnd() {
        for side in FrameFold.Side.allCases {
            let flat = FrameFold.pose(side, at: 0), gone = FrameFold.pose(side, at: 1)
            #expect(flat == .init(arrived: 0, open: 0, angle: 0, curl: 0, bow: 0))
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
    }

    @Test func theFrameComesAndGoesByMovingAtBothEnds() {
        // At 60 Hz, a tap too fast for the press to help, and the way back: no frame moves a side by
        // more than half its width while it slides.
        for way in [move(to: 1), move(from: 1, to: 0)] {
            let places = (0...60).map { FrameFold.arrived(at: way.value(at: way.start + Double($0) / 60)) }
            #expect(zip(places, places.dropFirst()).allSatisfy { abs($1 - $0) <= 0.5 })
            #expect(places.filter { $0 > 0 && $0 < 1 }.count >= 2)
        }
        // The first side turns before it has come all the way in: one movement, no stop between.
        #expect(FrameFold.pose(.top, at: FixedChoices.framelessFoldArrives.upperBound).open > 0)
        // Off the page within 0.3 s of the tap back.
        #expect((move(from: 1, to: 0).time(passing: FixedChoices.framelessFoldArrives.lowerBound) ?? 9) < 0.33)
    }

    @Test func aPressIsCarriedIntoTheWay() {
        let lead = FixedChoices.framelessFoldPressed
        #expect(FrameFold.ahead(lead, of: 0) == lead && FrameFold.ahead(lead, of: 1) == 1)
        #expect(abs(FrameFold.lead(of: FrameFold.ahead(lead, of: 0.4), over: 0.4) - lead) < 1e-9)
        #expect(FrameFold.lead(of: 1, over: 1) == 0)
        // The first tap is still felt, at once.
        #expect(FrameFold.figure(for: move(from: lead, to: 1))?.taps.map(\.time).first == 0)
    }

    @Test func theSidesLetGoOneAfterAnother() {
        let way = move(to: 1)
        let starts = FrameFold.Side.allCases.map { side in
            way.time(passing: FixedChoices.framelessFoldLifts + FixedChoices.framelessFoldStagger * Double(side.rawValue) + 0.001) ?? 0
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
        // Inside a phone page's usual margin.
        #expect(widths.prefix(4).allSatisfy { $0 <= 12.5 })
    }

    // MARK: Felt

    @Test func theFiguresKeepTheLimits() throws {
        let into = try #require(FrameFold.figure(for: move(to: 1))), back = try #require(FrameFold.figure(for: move(from: 1, to: 0)))
        #expect(into.keepsLimits() && back.keepsLimits())
        #expect(into.taps.map(\.style) == [.medium, .rigid])
        #expect(back.taps.map(\.style) == [.medium])
        for figure in [FrameFold.crossfadeFigure(in: true), FrameFold.crossfadeFigure(in: false)] {
            #expect(figure.taps.count == 1 && figure.keepsLimits())
        }
    }

    @Test func theTapsAreTheMotionsOwnMoments() throws {
        let frame = 1.0 / 120
        let into = move(to: 1), taps = try #require(FrameFold.figure(for: into)).taps
        for (tap, at) in zip(taps, [FixedChoices.framelessFoldLifts, FixedChoices.framelessFoldClears]) {
            #expect(into.value(at: into.start + tap.time) >= at && into.value(at: into.start + tap.time - frame) < at)
        }
        let back = move(from: 1, to: 0), landing = try #require(FrameFold.figure(for: back)?.taps.first)
        #expect(back.value(at: back.start + landing.time) <= FixedChoices.framelessFoldLifts)
        #expect(back.value(at: back.start + landing.time - frame) > FixedChoices.framelessFoldLifts)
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

    #if canImport(UIKit)
    /// Goes with the object it is tied to.
    private final class AtTheEnd: Sendable {
        let act: @Sendable () -> Void
        init(_ act: @escaping @Sendable () -> Void) { self.act = act }
        deinit { act() }
    }

    nonisolated(unsafe) private static var lastHolder: UInt8 = 0
    private static let day = FrameFoldLook(sheet: .day, isFlat: false)

    /// Kept until the look changes or it is given back, and asked for again without making it twice.
    @Test func thePaperIsKeptForItsLook() async {
        let fold = FrameFoldView()
        guard Motion.playsPaper else { return }
        #expect(fold.lacksPaper(private: false))
        fold.prepare(private: false, atIdle: true)
        #expect(!fold.lacksPaper(private: false), "on its way")
        await fold.isReady()
        #expect(fold.isReady && !fold.lacksPaper(private: false))
        fold.prepare(private: false)
        #expect(fold.isReady, "the push finds it")

        #expect(fold.lacksPaper(private: true), "private's is another")
        fold.prepare(private: true, atIdle: true)
        #expect(!fold.isReady, "never the last look's")
        // A push meanwhile: its own goes ahead, and either way there is one paper at the end.
        fold.prepare(private: true)
        await fold.isReady()
        #expect(fold.isReady && !fold.lacksPaper(private: true))

        fold.discard()
        #expect(!fold.isReady && fold.lacksPaper(private: true))
        fold.prepare(private: true)
        fold.discard()
        await fold.isReady()
        #expect(!fold.isReady, "given back while it was being made")
    }

    /// Ending the paper waits for nobody: its thread cleans up and is the last to hold the renderer.
    @Test(.timeLimit(.minutes(1))) func aStoppedPaperGoesByItself() async throws {
        let paper = try #require(await FrameFoldKit.load(Self.day))
        await withCheckedContinuation { gone in
            let renderer = FrameFoldRenderer(paper: paper, scale: 3, drive: .held(0.5))
            objc_setAssociatedObject(renderer, &Self.lastHolder, AtTheEnd { gone.resume() }, .OBJC_ASSOCIATION_RETAIN)
            renderer.layer.drawableSize = CGSize(width: 300, height: 600)
            renderer.start()
            renderer.stop()
        }
    }
    #endif
}
