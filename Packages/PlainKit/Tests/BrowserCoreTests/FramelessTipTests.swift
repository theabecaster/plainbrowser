import Foundation
import Testing
@testable import BrowserCore

/// The lesson of the push: how often, when, and the way the address goes (docs/state-rules.md, "Frameless").
@Suite struct FramelessTipTests {
    @Test func threeTimesInAllAndNeverOnceItWasPushed() throws {
        let suite = "FramelessTipTests"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var record = FramelessTipRecord.load(from: defaults)
        for _ in 1..<FixedChoices.framelessTipShows {
            record.didShow()
            #expect(!record.isRetired)
        }
        record.save(to: defaults)
        record = .load(from: defaults)
        record.didShow()
        #expect(record.isRetired, "kept from launch to launch")

        var pushed = FramelessTipRecord()
        pushed.pushed()
        pushed.save(to: defaults)
        #expect(FramelessTipRecord.load(from: defaults).isRetired)
    }

    @Test func onceInALaunchUnlessNobodyCouldReadIt() {
        let read = FixedChoices.framelessTipRead
        var launch = FramelessTipLaunch()
        launch.begin()
        #expect(!launch.mayShow, "one window at a time")
        #expect(launch.ended(after: read) && !launch.mayShow)

        launch = FramelessTipLaunch()
        for _ in 1...FixedChoices.framelessTipTries {
            #expect(launch.mayShow)
            launch.begin()
            #expect(!launch.ended(after: read - 0.1), "too short to count")
        }
        #expect(!launch.mayShow)

        launch = FramelessTipLaunch()
        launch.begin()
        launch.closed()
        #expect(!launch.ended(after: 0.5) && !launch.mayShow, "its × is an answer, however quick")
    }

    @Test func itComesToAStillScreenOnly() {
        #expect(FramelessTipMoment().isStill)
        let changes: [(inout FramelessTipMoment) -> Void] = [
            { $0.mayHide = false }, { $0.isCovered = true }, { $0.hasWholeBar = false }, { $0.hasOtherLesson = true }, { $0.screensToScroll = 0.5 },
        ]
        for change in changes {
            var moment = FramelessTipMoment()
            change(&moment)
            #expect(!moment.isStill && !moment.isRight, "\(moment)")
        }
        var moment = FramelessTipMoment()
        moment.isMoving = true
        #expect(!moment.isStill && moment.isRight, "a scroll keeps it from coming, and does not end it by itself")
    }

    @Test func theRestStartsOverWithEveryChange() {
        var wait = FramelessTipWait<Int>()
        let start = ContinuousClock.now
        func look(_ page: Int?, _ seconds: Double) -> Bool { wait.look(page, at: start + .seconds(seconds)) }
        #expect(!look(1, 0) && !look(1, 0.9))
        #expect(!look(nil, 1), "something moved")
        #expect(!look(1, 1.1) && !look(2, 2), "another page")
        #expect(!look(2, 2.9) && look(2, 3))
    }

    /// From rest to rest, twice as far as it goes, and never a jump on the way.
    @Test func theDipBeginsAndEndsAtRest() {
        let steps = Int(FramelessDip.duration * 120)
        let way = (0...steps).map { FramelessDip.share(at: FramelessDip.duration * Double($0) / Double(steps)) }
        #expect(way.first == 0 && way.last == 0)
        #expect(way.allSatisfy { (0...1).contains($0) })
        let moves = zip(way, way.dropFirst()).map { $1 - $0 }
        #expect(moves.allSatisfy { abs($0) < 0.05 }, "under a point in a frame")
        #expect(abs(moves.first ?? 1) < 0.002 && abs(moves.last ?? 1) < 0.004)
        #expect(zip(way.dropFirst(), zip(way, way.dropFirst(2))).filter { $0 > 0.98 && $0 >= $1.0 && $0 > $1.1 }.count == 2, "two dips")
    }
}
