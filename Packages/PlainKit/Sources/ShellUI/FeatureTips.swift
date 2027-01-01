#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import os
import PerfSignposts
import TipKit
import UIKit

/// The one-time tips that teach a newer gesture (docs/state-rules.md, "Teaching gestures"). They share TipKit's store with `TabsMenuTip`,
/// and at most one tip of any kind shows per launch.
enum FeatureTips {
    @MainActor private(set) static var shownThisLaunch = false

    /// False when a tip already showed.
    @MainActor static func claimLaunchSlot() -> Bool {
        guard !shownThisLaunch else { return false }
        shownThisLaunch = true
        return true
    }

    /// Once per process. `options`: the tests' own store.
    @MainActor static func configureOnce(_ options: [Tips.ConfigurationOption]? = nil) {
        guard !configured, TabsMenuTip.isEnabled else { return }
        configured = true
        #if DEBUG
        // Before `configure`: TipKit reads its testing overrides as it starts.
        switch forcedTip(ProcessInfo.processInfo.arguments) {
        case "pinch": Tips.showTipsForTesting([PinchToSummarizeTip.self])
        case "split": Tips.showTipsForTesting([SplitDragTip.self])
        default: break
        }
        #endif
        do {
            try Tips.configure(options ?? TabsMenuTip.configuration)
        } catch {
            logger.error("TipKit configure failed: \(String(describing: error), privacy: .public)")
        }
        if IntroTaught.pinchToSummarize { PinchToSummarizeTip().invalidate(reason: .actionPerformed) }
        // A tip read for the first time in a launch is still pending, so its answer is followed from here.
        Task { for await shows in PinchToSummarizeTip().shouldDisplayUpdates { pinchTipDue = shows } }
        Task { for await shows in SplitDragTip().shouldDisplayUpdates { splitTipDue = shows } }
    }

    /// TipKit's latest answer (`shouldDisplayUpdates`).
    @MainActor static var pinchTipDue = false
    @MainActor static var splitTipDue = false

    @MainActor private static var configured = false

    static let logger = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "tips")

    #if DEBUG
    /// `-PlainShowTip <name>`, for captures.
    nonisolated static func forcedTip(_ arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: "-PlainShowTip"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
    #endif
}

/// After Summarize Page was chosen from the menu a few times.
struct PinchToSummarizeTip: Tip {
    static let summarizedFromMenu = Tips.Event(id: "summarizedFromMenu")

    var title: Text { Text("Pinch to Summarize") }
    var message: Text? { Text("Pinch in on a page to summarize it.") }
    var image: Image? { Image(systemName: "hand.pinch") }

    /// `FixedChoices.pinchTipMenuSummaries` as a literal: TipKit's rule takes no variable.
    var rules: [Rule] {
        [#Rule(Self.summarizedFromMenu) { $0.donations.count >= 2 }]
    }

    var options: [any TipOption] { [MaxDisplayCount(1)] }

    static func pinchUsed() {
        let tip = PinchToSummarizeTip()
        guard TabsMenuTip.isEnabled, tip.status != .invalidated(.actionPerformed) else { return }
        Signposts.signposter.emitEvent(Signposts.tipRetire, "pinchToSummarize used")
        tip.invalidate(reason: .actionPerformed)
    }

    /// The tip to show in the summary's sheet, when it is due and no other tip showed this launch; then one more step toward it.
    @MainActor static func forMenuSummary() -> PinchToSummarizeTip? {
        guard TabsMenuTip.isEnabled else { return nil }
        FeatureTips.configureOnce()
        let tip = PinchToSummarizeTip()
        let shows = FeatureTips.pinchTipDue && FeatureTips.claimLaunchSlot()
        Task { await summarizedFromMenu.donate() }
        guard shows else { return nil }
        Signposts.signposter.emitEvent(Signposts.tipShow, "pinchToSummarize")
        return tip
    }
}

/// After tabs were moved by dragging.
struct SplitDragTip: Tip {
    static let tabDragged = Tips.Event(id: "tabDraggedWhereSplitCanShow")

    var title: Text { Text("Drop a Tab on Another") }
    var message: Text? { Text("Hold it over a tab to show the two side by side.") }
    var image: Image? { Image(systemName: "rectangle.split.2x1") }

    /// `FixedChoices.splitTipDrags` as a literal: TipKit's rule takes no variable.
    var rules: [Rule] {
        [#Rule(Self.tabDragged) { $0.donations.count >= 3 }]
    }

    var options: [any TipOption] { [MaxDisplayCount(1)] }

    static func splitByDrag() {
        let tip = SplitDragTip()
        guard TabsMenuTip.isEnabled, tip.status != .invalidated(.actionPerformed) else { return }
        Signposts.signposter.emitEvent(Signposts.tipRetire, "splitDrag used")
        tip.invalidate(reason: .actionPerformed)
    }
}

@MainActor final class SplitTipPresenter {
    private weak var popover: UIViewController?

    /// One more step, and the tip if this drag made it due.
    func tabDragged(in list: UIView?, browser: BrowserViewController) {
        // Only where a drop could make a split now.
        guard TabsMenuTip.isEnabled, browser.canSplit, let tab = browser.currentTab?.id,
              !browser.combineCandidates(for: tab).isEmpty else { return }
        FeatureTips.configureOnce()
        let tip = SplitDragTip()
        let due = FeatureTips.splitTipDue
        Task { await SplitDragTip.tabDragged.donate() }
        guard due, popover == nil, let list, list.window != nil, browser.presentedViewController == nil,
              !browser.isShowingGallery, !browser.isEditingAddress, FeatureTips.claimLaunchSlot() else { return }
        let controller = TipUIPopoverViewController(tip, sourceItem: list)
        popover = controller
        Signposts.signposter.emitEvent(Signposts.tipShow, "splitDrag")
        browser.present(controller, animated: true)
        // TipKit leaves closing the popover to the app.
        watch?.cancel()
        watch = Task { [weak self] in
            for await shows in tip.shouldDisplayUpdates where !shows {
                self?.popover?.dismiss(animated: true)
                return
            }
        }
    }

    private var watch: Task<Void, Never>?
}
#endif
