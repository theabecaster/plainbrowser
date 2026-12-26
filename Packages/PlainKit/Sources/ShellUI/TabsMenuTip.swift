#if canImport(UIKit)
import BrowserCore
import Foundation
import PerfSignposts
import TipKit
import UIKit

/// The one-time hint that the tabs slot has a long-press menu (docs/state-rules.md §3, "Teaching
/// the long press"). Every item in that menu is also in More, so the long press is a shortcut;
/// the tip teaches it once, to someone who already uses the Tabs button, then never again.
struct TabsMenuTip: Tip {
    /// The gallery opened from a tap on the Tabs button.
    static let galleryOpenedByTap = Tips.Event(id: "galleryOpenedByTap")

    /// The phone bar has no "+" (`ControlRules.usesPhoneBar`): there the menu's first item is the
    /// bar's New Tab, so the tip names it. One tip either way (the same identity and count).
    var namesNewTab = false

    var title: Text { Text(namesNewTab ? "Touch and Hold for New Tab and More" : "Touch and Hold for More") }
    var message: Text? {
        namesNewTab
            ? Text("New tab, new private tab, closed tabs and archived tabs are a long press on Tabs away.")
            : Text("New private tab, closed tabs and archived tabs are a long press on Tabs away.")
    }
    var image: Image? { Image(systemName: "hand.tap") }

    /// `FixedChoices.tabsTipOpens` taps on Tabs. TipKit's event rule takes only a literal count,
    /// so the value is repeated here; keep the two the same.
    var rules: [Rule] {
        [#Rule(Self.galleryOpenedByTap) { $0.donations.count >= 2 }]
    }

    var options: [any TipOption] { [MaxDisplayCount(FixedChoices.tabsTipDisplays)] }

    /// The menu opened: the tip has done its job, or was never needed. Retires it once: later
    /// opens find it invalidated already and say nothing.
    static func menuOpened() {
        let tip = TabsMenuTip()
        guard tip.status != .invalidated(.actionPerformed) else { return }
        if isEnabled { Signposts.signposter.emitEvent(Signposts.tipRetire, "tabsMenu used") }
        tip.invalidate(reason: .actionPerformed)
    }

    /// Tips stay off under UI tests and perf runs (any `-Plain…` launch argument), where a popover
    /// would cover the buttons the tests tap.
    /// Debug builds take `-PlainShowTip pinch|split`: that one tip shows whenever its moment
    /// comes, in an isolated store, for the captures.
    static var isEnabled: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        #if DEBUG
        if FeatureTips.forcedTip(arguments) != nil, TestIsolation.mode(for: arguments) != .off { return true }
        #endif
        return !arguments.contains { $0.hasPrefix("-Plain") }
    }

    /// TipKit's datastore: the app's own normally; in an isolated test run a temporary folder, so
    /// a test that ever turns tips on never counts toward, or uses up, the owner's tip.
    static var configuration: [Tips.ConfigurationOption] {
        guard let folder = TestIsolation.folder("Tips") else { return [] }
        // TipKit refuses a datastore folder that isn't there yet.
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return [.datastoreLocation(.url(folder))]
    }
}

/// Shows `TabsMenuTip` over the tabs slot when TipKit says it should, waiting while the search
/// field, the gallery or a sheet is up.
final class TabsTipPresenter {
    private var task: Task<Void, Never>?
    private var wantsToShow = false
    private weak var popover: UIViewController?
    /// The tip showed this launch: its retirement is worth a signpost.
    private var didShow = false

    /// Starts listening, once, after launch.
    func start(in browser: BrowserViewController) {
        guard task == nil, TabsMenuTip.isEnabled else { return }
        FeatureTips.configureOnce()
        task = Task { [weak self, weak browser] in
            for await shouldDisplay in TabsMenuTip().shouldDisplayUpdates {
                guard let self, let browser else { return }
                wantsToShow = shouldDisplay
                if shouldDisplay {
                    showIfPossible(in: browser)
                } else {
                    // Shown, then no longer offered: closed by hand or its one display used up.
                    // The long press retiring it says so itself (`menuOpened`).
                    if didShow, TabsMenuTip().status != .invalidated(.actionPerformed) {
                        didShow = false
                        Signposts.signposter.emitEvent(Signposts.tipRetire, "tabsMenu dismissed")
                    }
                    popover?.dismiss(animated: true)
                }
            }
        }
    }

    /// The gallery opened from a tap on Tabs: one step toward the tip.
    func galleryOpenedByTap() {
        guard task != nil else { return }
        Task { await TabsMenuTip.galleryOpenedByTap.donate() }
    }

    /// Call when the screen settles (the gallery or a sheet closed, the buttons changed).
    func showIfPossible(in browser: BrowserViewController) {
        guard wantsToShow, popover == nil, browser.presentedViewController == nil, !browser.isShowingGallery,
              !browser.isEditingAddress, browser.rules.tabsSlot == .tabs, browser.view.window != nil,
              // Never at a Tabs that frameless holds off the screen.
              !browser.framelessUI.ownsChrome,
              // Never at a Tabs that rests beside Messages.
              !browser.rules.barRestsForMessages,
              // The phone bar's grabber has no button to point at, and the tip's words would be
              // new ones: there the grabber, the sheet's Show All Tabs and the taught motion teach
              // the way (lead, 2026-12-11).
              !browser.rules.tabsSlotIsGrabber,
              FeatureTips.claimLaunchSlot() else { return }
        let source: any UIPopoverPresentationControllerSourceItem = browser.usesVerticalBar
            ? (browser.barItems[.tabs] ?? browser.buttonBar.button(.tabs))
            : browser.buttonBar.button(.tabs)
        let controller = TipUIPopoverViewController(TabsMenuTip(namesNewTab: browser.rules.usesPhoneBar), sourceItem: source)
        popover = controller
        didShow = true
        Signposts.signposter.emitEvent(Signposts.tipShow, "tabsMenu")
        browser.present(controller, animated: true)
    }
}
#endif
