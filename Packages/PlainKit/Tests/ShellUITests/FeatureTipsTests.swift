#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
@testable import ShellUI
import Testing
import TipKit

/// TipKit's own rules, unforced, against a store of the tests' own. The rules repeat
/// `FixedChoices.pinchTipMenuSummaries` and `splitTipDrags` as literals (TipKit takes no variable):
/// these tests keep the two the same. The presenter reads the split tip before it counts the drag
/// at hand, so it shows on the one after.
@MainActor
@Suite(.serialized)
struct FeatureTipsTests {
    /// TipKit configures once per process. The intro's pinch lesson, which retires the pinch tip,
    /// is not given.
    private static func configure() throws {
        let store = FileManager.default.temporaryDirectory
            .appending(path: "FeatureTipsTests-\(ProcessInfo.processInfo.processIdentifier)")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        TestIsolation.defaults.removeObject(forKey: IntroTaught.pinchKey)
        try #require(TabsMenuTip.isEnabled, "tips are off in this process")
        FeatureTips.configureOnce([.datastoreLocation(.url(store))])
    }

    /// TipKit counts a donation and works out eligibility on its own time.
    private static let settle = Duration.seconds(1)

    /// TipKit's answer reaches `FeatureTips` on the main actor, which the other suites in this
    /// process share: under load it can take more than 15 s. The wait is on TipKit, outside Plain,
    /// so it gets the 60 s guard (docs/testing.md).
    private func eventually(_ condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let end = clock.now + .seconds(60)
        while clock.now < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test func thePinchTipShowsOnTheThirdSummaryFromTheMenu() async throws {
        try Self.configure()
        for summary in 1...FixedChoices.pinchTipMenuSummaries {
            #expect(PinchToSummarizeTip.forMenuSummary() == nil, "summary \(summary) from the menu shows no tip")
            try await Task.sleep(for: Self.settle)
        }
        #expect(await eventually { FeatureTips.pinchTipDue }, "due after \(FixedChoices.pinchTipMenuSummaries) summaries")
        #expect(PinchToSummarizeTip.forMenuSummary() != nil, "the next summary from the menu shows the tip")
        #expect(!FeatureTips.claimLaunchSlot(), "it took this launch's one tip")
    }

    @Test func theSplitTipIsDueAfterThreeDrags() async throws {
        try Self.configure()
        for _ in 1..<FixedChoices.splitTipDrags { await SplitDragTip.tabDragged.donate() }
        try await Task.sleep(for: Self.settle)
        #expect(!FeatureTips.splitTipDue, "not due after \(FixedChoices.splitTipDrags - 1) drags")
        await SplitDragTip.tabDragged.donate()
        #expect(await eventually { FeatureTips.splitTipDue }, "due after \(FixedChoices.splitTipDrags) drags")
    }
}
#endif
