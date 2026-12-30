#if canImport(UIKit)
import BrowserCore
import Foundation
import PerfSignposts
import TipKit
import UIKit

/// The one-time hint that the tabs slot has a long-press menu (docs/state-rules.md §3, "Teaching the long press").
struct TabsMenuTip: Tip {
    static let galleryOpenedByTap = Tips.Event(id: "galleryOpenedByTap")

    /// The phone bar has no "+": there the menu's first item is the bar's New Tab, so the tip names it.
    var namesNewTab = false

    var title: Text { Text(namesNewTab ? "Touch and Hold for New Tab and More" : "Touch and Hold for More") }
    var message: Text? {
        namesNewTab
            ? Text("New tab, new private tab, closed tabs and archived tabs are a long press on Tabs away.")
            : Text("New private tab, closed tabs and archived tabs are a long press on Tabs away.")
    }
    var image: Image? { Image(systemName: "hand.tap") }

    /// `FixedChoices.tabsTipOpens`, repeated: TipKit's event rule takes only a literal count.
    var rules: [Rule] {
        [#Rule(Self.galleryOpenedByTap) { $0.donations.count >= 2 }]
    }

    var options: [any TipOption] { [MaxDisplayCount(FixedChoices.tabsTipDisplays)] }

    static func menuOpened() {
        let tip = TabsMenuTip()
        guard tip.status != .invalidated(.actionPerformed) else { return }
        if isEnabled { Signposts.signposter.emitEvent(Signposts.tipRetire, "tabsMenu used") }
        tip.invalidate(reason: .actionPerformed)
    }

    /// Off under UI tests and perf runs, where a popover would cover the buttons the tests tap. Debug builds take `-PlainShowTip pinch|split`:
    /// that one tip shows whenever its moment comes, in an isolated store.
    static var isEnabled: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        #if DEBUG
        if FeatureTips.forcedTip(arguments) != nil, TestIsolation.mode(for: arguments) != .off { return true }
        #endif
        return !arguments.contains { $0.hasPrefix("-Plain") }
    }

    /// In an isolated test run a temporary folder, so a test never uses up the user's tip.
    static var configuration: [Tips.ConfigurationOption] {
        guard let folder = TestIsolation.folder("Tips") else { return [] }
        // TipKit refuses a datastore folder that isn't there yet.
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return [.datastoreLocation(.url(folder))]
    }
}

/// Waits while the search field, the gallery or a sheet is up.
final class TabsTipPresenter {
    private var task: Task<Void, Never>?
    private var wantsToShow = false
    private weak var popover: UIViewController?
    private var didShow = false

    /// Once, after launch.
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
                    // Closed by hand or its one display used up. The long press retiring it says so itself (`menuOpened`).
                    if didShow, TabsMenuTip().status != .invalidated(.actionPerformed) {
                        didShow = false
                        Signposts.signposter.emitEvent(Signposts.tipRetire, "tabsMenu dismissed")
                    }
                    popover?.dismiss(animated: true)
                }
            }
        }
    }

    func galleryOpenedByTap() {
        guard task != nil else { return }
        Task { await TabsMenuTip.galleryOpenedByTap.donate() }
    }

    /// Call when the screen settles.
    func showIfPossible(in browser: BrowserViewController) {
        guard wantsToShow, popover == nil, browser.presentedViewController == nil, !browser.isShowingGallery,
              !browser.isEditingAddress, browser.rules.tabsSlot == .tabs, browser.view.window != nil,
              !browser.framelessUI.ownsChrome,
              !browser.rules.barRestsForMessages,
              // The phone bar's grabber has no button to point at.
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
