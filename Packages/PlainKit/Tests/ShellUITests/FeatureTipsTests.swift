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

    /// Returns as soon as the condition holds; the deadline only bounds a hang. TipKit works on
    /// its own tasks and store, outside Plain: on the 3-core runners the whole test process
    /// stood still 9 to 25 s at a time while TipKit worked (CI runs of 2026-12-10), and the 5 s
    /// that was here ran out on a pass.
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
