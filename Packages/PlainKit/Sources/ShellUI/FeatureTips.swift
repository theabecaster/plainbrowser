#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import os
import PerfSignposts
import TipKit
import UIKit

/// The one-time tips that teach a newer gesture to someone who never saw it in the intro (an
/// update) or forgot it: each at the moment it helps, never as a what's-new screen
/// (docs/state-rules.md, "Teaching gestures"). They share TipKit's store with `TabsMenuTip`, and
/// at most one tip of any kind shows per launch.
enum FeatureTips {
    /// A tip showed in this process: no second one until the next launch.
    @MainActor private(set) static var shownThisLaunch = false

    /// Claims this launch's one tip. False when one already showed.
    @MainActor static func claimLaunchSlot() -> Bool {
        guard !shownThisLaunch else { return false }
        shownThisLaunch = true
        return true
    }

    /// TipKit's store, once per process (the tabs tip's presenter and these share it). `options`:
    /// the tests' own store.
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
        // The intro already taught the pinch on this phone: the tip would repeat it.
        if IntroTaught.pinchToSummarize { PinchToSummarizeTip().invalidate(reason: .actionPerformed) }
        // TipKit works out a tip's eligibility on its own time: a tip read for the first time in a
        // launch is still pending, so its answer is followed from here and read when it counts.
        Task { for await shows in PinchToSummarizeTip().shouldDisplayUpdates { pinchTipDue = shows } }
        Task { for await shows in SplitDragTip().shouldDisplayUpdates { splitTipDue = shows } }
    }

    /// TipKit's latest answer for each tip (`shouldDisplayUpdates`).
    @MainActor static var pinchTipDue = false
    @MainActor static var splitTipDue = false

    @MainActor private static var configured = false

    static let logger = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "tips")

    #if DEBUG
    /// `-PlainShowTip <name>`: the tip a capture forces (pinch or split), else nil.
    nonisolated static func forcedTip(_ arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: "-PlainShowTip"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
    #endif
}

/// Summarize Page chosen from the menu a few times: the pinch does the same from the page.
struct PinchToSummarizeTip: Tip {
    /// Summarize Page chosen from the page menu.
    static let summarizedFromMenu = Tips.Event(id: "summarizedFromMenu")

    var title: Text { Text("Pinch to Summarize") }
    var message: Text? { Text("Pinch in on a page to summarize it.") }
    var image: Image? { Image(systemName: "hand.pinch") }

    /// `FixedChoices.pinchTipMenuSummaries` earlier summaries from the menu (a literal: TipKit's
    /// rule takes no variable).
    var rules: [Rule] {
        [#Rule(Self.summarizedFromMenu) { $0.donations.count >= 2 }]
    }

    var options: [any TipOption] { [MaxDisplayCount(1)] }

    /// The pinch summarized a page: the tip's lesson is learned.
    static func pinchUsed() {
        let tip = PinchToSummarizeTip()
        guard TabsMenuTip.isEnabled, tip.status != .invalidated(.actionPerformed) else { return }
        Signposts.signposter.emitEvent(Signposts.tipRetire, "pinchToSummarize used")
        tip.invalidate(reason: .actionPerformed)
    }

    /// Summarize Page from the menu: the tip to show in its sheet, when its time has come and no
    /// other tip showed this launch; then one more step toward it.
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

/// Tabs moved by dragging in the strip or the sidebar, where a split can show: dropping one on
/// another makes a split.
struct SplitDragTip: Tip {
    /// A tab dragged to a new place in the strip or the sidebar, where a split can show.
    static let tabDragged = Tips.Event(id: "tabDraggedWhereSplitCanShow")

    var title: Text { Text("Drop a Tab on Another") }
    var message: Text? { Text("Hold it over a tab to show the two side by side.") }
    var image: Image? { Image(systemName: "rectangle.split.2x1") }

    /// `FixedChoices.splitTipDrags` drags (a literal: TipKit's rule takes no variable).
    var rules: [Rule] {
        [#Rule(Self.tabDragged) { $0.donations.count >= 3 }]
    }

    var options: [any TipOption] { [MaxDisplayCount(1)] }

    /// Two tabs became a split by a drag: the tip's lesson is learned.
    static func splitByDrag() {
        let tip = SplitDragTip()
        guard TabsMenuTip.isEnabled, tip.status != .invalidated(.actionPerformed) else { return }
        Signposts.signposter.emitEvent(Signposts.tipRetire, "splitDrag used")
        tip.invalidate(reason: .actionPerformed)
    }
}

/// Shows `SplitDragTip` over the strip or the sidebar right after a tab drag lands there, once
/// TipKit says its time has come.
@MainActor final class SplitTipPresenter {
    private weak var popover: UIViewController?

    /// A tab drag landed in `list` (the strip's or the sidebar's view): one more step, and the
    /// tip if this was the one that made it due.
    func tabDragged(in list: UIView?, browser: BrowserViewController) {
        // Only where a drop could make a split now: the shown tab has another to join.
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
        // Closed by hand or retired by a split: the popover goes (TipKit leaves that to the app).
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
