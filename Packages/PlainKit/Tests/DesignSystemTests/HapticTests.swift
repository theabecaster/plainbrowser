import CoreGraphics
@testable import DesignSystem
#if canImport(UIKit)
import UIKit
#endif
import XCTest

/// The haptic gates (docs/research/haptics.md §3.1, §6.1): the throttle keeps the first of two
/// plays for one moment, refusals are rate-limited, suppression nests, prepare goes through once
/// per fire, and the threshold latch plays both ways with hysteresis. Platform-free, so these run
/// under `swift test` on macOS as well as on a simulator.
@MainActor
final class HapticTests: XCTestCase {
    private var clock: CFTimeInterval = 100
    private var played: [Haptic] = []

    override func setUp() async throws {
        clock = 100
        played = []
        Haptic.configure(.init())
        Haptic.resetGates()
        Haptic.now = { [unowned self] in clock }
        Haptic.recorder = { [unowned self] in played.append($0) }
    }

    override func tearDown() async throws {
        Haptic.recorder = nil
        Haptic.now = CACurrentMediaTime
        Haptic.resetGates()
    }

    private func play(_ kind: Haptic, after seconds: CFTimeInterval = 0) {
        clock += seconds
        _ = kind.admit()
    }

    func testRecorderSeesEachPlayInOrder() {
        play(.threshold)
        play(.selection, after: 0.2)
        XCTAssertEqual(played, [.threshold, .selection])
    }

    /// The intro's haptic music listens beside the recorder, for plays that passed the gates;
    /// a stale owner's token never removes a newer owner's observer.
    func testObserverSeesAdmittedPlaysAndIsRemovedByItsOwnToken() {
        var first: [Haptic] = [], second: [Haptic] = []
        let old = Haptic.observe { first.append($0) }
        play(.tap)
        play(.selection, after: 0.01)
        Haptic.withoutFeedback { play(.success, after: 1) }
        XCTAssertEqual(first, [.tap], "only plays that passed the throttle and suppression")
        let new = Haptic.observe { second.append($0) }
        Haptic.removeObserver(old)
        play(.close, after: 1)
        XCTAssertEqual(first, [.tap])
        XCTAssertEqual(second, [.close])
        Haptic.removeObserver(new)
        play(.drop, after: 1)
        XCTAssertEqual(second, [.close])
        XCTAssertEqual(played, [.tap, .close, .drop], "the recorder is untouched")
    }

    func testTwoPlaysInsideTheGapAreOneEventAndTheFirstWins() {
        play(.success)
        play(.selection, after: 0.03)
        XCTAssertEqual(played, [.success])
        play(.close, after: 0.031)
        XCTAssertEqual(played, [.success, .close], "61 ms after the first play is a new event")
    }

    func testADroppedPlayDoesNotExtendTheGap() {
        play(.threshold)
        play(.selection, after: 0.05)
        play(.close, after: 0.011)
        XCTAssertEqual(played, [.threshold, .close])
    }

    func testNothingThereIsRateLimitedToOncePerSecond() {
        play(.nothingThere)
        play(.nothingThere, after: 0.5)
        XCTAssertEqual(played, [.nothingThere])
        play(.nothingThere, after: 0.5)
        XCTAssertEqual(played, [.nothingThere, .nothingThere])
    }

    func testOtherKindsStillPlayInsideTheNothingThereGap() {
        play(.nothingThere)
        play(.tap, after: 0.1)
        XCTAssertEqual(played, [.nothingThere, .tap])
    }

    func testWithoutFeedbackSuppressesAndNests() {
        Haptic.withoutFeedback {
            play(.close)
            Haptic.withoutFeedback { play(.success, after: 0.1) }
            play(.tap, after: 0.1)
        }
        XCTAssertEqual(played, [])
        play(.drop, after: 0.1)
        XCTAssertEqual(played, [.drop])
    }

    func testSuppressedPlaysDoNotStartTheGap() {
        Haptic.withoutFeedback { play(.close) }
        play(.tap, after: 0.01)
        XCTAssertEqual(played, [.tap])
    }

    func testConfigureChangesTheGaps() {
        Haptic.configure(.init(minimumGap: 0.2, nothingThereGap: 3))
        play(.tap)
        play(.tap, after: 0.1)
        XCTAssertEqual(played, [.tap])
        Haptic.configure(.init())
    }

    func testEveryKindHasAName() {
        XCTAssertEqual(
            Haptic.allCases.map(\.rawValue),
            ["selection", "tap", "threshold", "drop", "close", "success", "failed", "nothingThere", "figure"]
        )
    }

    // MARK: Figures

    func testAFigureIsAFewTapsApartInOrder() {
        func figure(_ times: [Double], intensity: Double = 0.5) -> HapticFigure {
            HapticFigure("test", taps: times.map { .init(time: $0, style: .soft, intensity: intensity) })
        }
        XCTAssertTrue(figure([0, 0.06, 0.4]).keepsLimits())
        XCTAssertFalse(figure([0, 0.05]).keepsLimits(), "two that close are one")
        XCTAssertFalse(figure([0.4, 0]).keepsLimits())
        XCTAssertFalse(figure([0, 0.1, 0.2, 0.3]).keepsLimits(), "a buzz")
        XCTAssertFalse(figure([0], intensity: 1.1).keepsLimits())
    }

    /// A figure's taps pass the gates of every haptic, both ways.
    func testAFiguresTapSharesTheGapWithTheOtherKinds() {
        play(.close)
        play(.figure, after: 0.03)
        play(.figure, after: 0.05)
        play(.selection, after: 0.03)
        Haptic.withoutFeedback { play(.figure, after: 1) }
        XCTAssertEqual(played, [.close, .figure])
    }

    #if canImport(UIKit) && DEBUG
    /// Late is dropped, not felt late; what was still ahead of a cancel never comes.
    func testALateTapAndACancelledOneAreNotPlayed() async throws {
        let view = UIView()
        var asked = 0
        Haptic.asked = { kind, asking in if asking === view, kind == .figure { asked += 1 } }
        defer { Haptic.asked = nil }
        let player = HapticFigurePlayer()
        var sent: [String?] = []
        player.recorder = { sent.append($0?.name) }
        let tap = HapticFigure.Tap(time: 0, style: .soft, intensity: 0.3)
        player.play(HapticFigure("late", taps: [tap]), in: view, from: CACurrentMediaTime() - 1)
        await Task.yield()
        player.play(HapticFigure("ahead", taps: [tap]), in: view, from: CACurrentMediaTime() + 3600)
        player.cancel()
        player.cancel()
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(sent.suffix(2), ["ahead", nil], "cancelled once")
    }
    #endif

    // MARK: prepare

    func testPrepareGoesThroughOnceUntilAFire() {
        var flag = PrepareFlag()
        XCTAssertTrue(flag.shouldPrepare(at: 0))
        XCTAssertFalse(flag.shouldPrepare(at: 0.016))
        XCTAssertFalse(flag.shouldPrepare(at: 1.5))
        flag.fired()
        XCTAssertTrue(flag.shouldPrepare(at: 1.6))
    }

    func testPrepareGoesThroughAgainAfterTheEngineIdles() {
        var flag = PrepareFlag()
        XCTAssertTrue(flag.shouldPrepare(at: 0))
        XCTAssertTrue(flag.shouldPrepare(at: PrepareFlag.lifetime))
    }

    // MARK: ThresholdLatch

    func testLatchArmsOnceAndDisarmsPastTheHysteresis() {
        var latch = ThresholdLatch(threshold: 80, hysteresis: 10)
        let frames: [CGFloat] = [10, 60, 79, 80, 95, 75, 71, 70, 69.5, 60, 80, 81]
        let haptics = frames.map { latch.update($0) }
        XCTAssertEqual(haptics, [nil, nil, nil, .threshold, nil, nil, nil, nil, .selection, nil, .threshold, nil])
        XCTAssertTrue(latch.isArmed)
    }

    func testLatchRestingOnTheLineNeverChatters() {
        var latch = ThresholdLatch(threshold: 0.5, hysteresis: 0.03)
        var haptics: [Haptic] = []
        for value in stride(from: 0.4, through: 0.6, by: 0.01) { if let h = latch.update(value) { haptics.append(h) } }
        for _ in 0..<20 {
            for value: CGFloat in [0.49, 0.51, 0.48, 0.5] { if let h = latch.update(value) { haptics.append(h) } }
        }
        XCTAssertEqual(haptics, [.threshold])
    }

    func testLatchResetStartsUnarmed() {
        var latch = ThresholdLatch(threshold: 10, hysteresis: 2)
        XCTAssertEqual(latch.update(20), .threshold)
        latch.reset()
        XCTAssertFalse(latch.isArmed)
        XCTAssertEqual(latch.update(20), .threshold)
    }

    func testLatchFollowsAMovingThreshold() {
        var latch = ThresholdLatch(threshold: 100, hysteresis: 10)
        XCTAssertNil(latch.update(90))
        latch.threshold = 80
        XCTAssertEqual(latch.update(90), .threshold)
    }
}
