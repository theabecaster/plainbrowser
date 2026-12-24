#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
@testable import ShellUI
import Testing
import TipKit

/// The feature tips' real thresholds, unforced: TipKit's own rules against a store of the tests'
/// own. The pinch tip shows in the sheet of the third summary from the menu
/// (`FixedChoices.pinchTipMenuSummaries` earlier ones); the split tip is due once
/// `FixedChoices.splitTipDrags` drags were counted, so the presenter, which reads it before it
/// counts the drag at hand, shows it on the fourth. The rules repeat those numbers as literals
/// (TipKit takes no variable): these tests keep the two the same.
@MainActor
@Suite(.serialized)
struct FeatureTipsTests {
    /// TipKit configures once per process: a fresh store in a temporary folder, with the intro's
    /// pinch lesson (which retires the pinch tip) not given.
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
    /// process share: under load a 50 ms poll there took 10 s, and the pinch tip's answer came
    /// 17.5 s into the wait (2026-12-10; the old 5 s deadline failed). The wait is on TipKit,
    /// outside Plain, so it gets the 60 s guard (docs/testing.md); a pass returns at once.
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
