#if canImport(UIKit)
import BrowserCore
import UIKit

// The main actions as menu bar commands with their keyboard shortcuts (iPadOS's menu bar, the
// Command-key overlay, a hardware keyboard on any iPhone): the same actions the buttons and menus
// run, through the responder chain to the window's browser, each shown only where it applies
// (`BrowserViewController.canPerformAction`, from the same ControlRules the menus follow). The
// shortcuts are Safari's, so nothing new to learn (docs/decisions.md, "iPad: the Duo's inner
// screen").

/// The browser's commands for the app's main menu (`UIApplicationDelegate.buildMenu(with:)`).
public enum BrowserCommands {
    /// Adds Plain's commands to the system's menus: File (tabs and windows), View (reload, reader,
    /// zoom, all tabs), History (Back, Forward, History) and Window (previous and next tab), and
    /// Settings in the app menu.
    public static func build(_ builder: any UIMenuBuilder) {
        guard builder.system == .main else { return }
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command("New Tab", "t", .command, #selector(BrowserViewController.commandNewTab)),
            command("New Private Tab", "n", [.command, .shift], #selector(BrowserViewController.commandNewPrivateTab)),
            command("New Window", "n", .command, #selector(BrowserViewController.commandNewWindow)),
            command("Open Location…", "l", .command, #selector(BrowserViewController.commandOpenLocation)),
        ]), atStartOfMenu: .file)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command("Close Tab", "w", .command, #selector(BrowserViewController.commandCloseTab)),
            command("Reopen Closed Tab", "t", [.command, .shift], #selector(BrowserViewController.commandReopenClosedTab)),
        ]), atEndOfMenu: .file)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command("Find on Page…", "f", .command, #selector(BrowserViewController.commandFind)),
        ]), atEndOfMenu: .edit)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command("Reload Page", "r", .command, #selector(BrowserViewController.commandReload)),
            command("Show Reader", "r", [.command, .shift], #selector(BrowserViewController.commandToggleReader)),
            command("Show All Tabs", "\\", [.command, .shift], #selector(BrowserViewController.commandShowAllTabs)),
        ]), atStartOfMenu: .view)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command("Zoom In", "+", .command, #selector(BrowserViewController.commandZoomIn)),
            command("Zoom Out", "-", .command, #selector(BrowserViewController.commandZoomOut)),
            command("Actual Size", "0", .command, #selector(BrowserViewController.commandActualSize)),
        ]), atEndOfMenu: .view)
        let history = UIMenu(title: "History", identifier: UIMenu.Identifier("dev.abrahamgonzalez.plainbrowser.history"), children: [
            command("Back", "[", .command, #selector(BrowserViewController.commandBack)),
            command("Forward", "]", .command, #selector(BrowserViewController.commandForward)),
            UIMenu(options: .displayInline, children: [
                command("Show History", "y", .command, #selector(BrowserViewController.commandShowHistory)),
            ]),
        ])
        builder.insertSibling(history, afterMenu: .view)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command("Show Previous Tab", "\t", [.control, .shift], #selector(BrowserViewController.commandPreviousTab)),
            command("Show Next Tab", "\t", .control, #selector(BrowserViewController.commandNextTab)),
        ]), atStartOfMenu: .window)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command("Settings…", ",", .command, #selector(BrowserViewController.commandSettings)),
        ]), atEndOfMenu: .application)
    }

    /// The browser of the window the user is in, for a command sent while nothing in it is first
    /// responder (a page shown, nothing focused): the chain then runs from the window to the app
    /// delegate, past the browser. Nil for other actions, or where the browser can't do it now.
    public static func browser(for action: Selector, sender: Any?) -> UIResponder? {
        guard actions.contains(action) else { return nil }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        let scene = scenes.first { $0.keyWindow?.isKeyWindow == true } ?? scenes.first
        // The browser is the window's root, or the first child of its navigation controller.
        let browser = scene?.windows.lazy.compactMap { window -> BrowserViewController? in
            let root = window.rootViewController
            return root as? BrowserViewController ?? root?.children.lazy.compactMap { $0 as? BrowserViewController }.first
        }.first
        return browser.flatMap { $0.canPerformAction(action, withSender: sender) ? $0 : nil }
    }

    private static func command(_ title: String, _ input: String, _ modifiers: UIKeyModifierFlags, _ action: Selector) -> UIKeyCommand {
        UIKeyCommand(title: title, action: action, input: input, modifierFlags: modifiers)
    }

    /// The commands' actions, for `canPerformAction`.
    static let actions: Set<Selector> = [
        #selector(BrowserViewController.commandNewTab), #selector(BrowserViewController.commandNewPrivateTab),
        #selector(BrowserViewController.commandNewWindow), #selector(BrowserViewController.commandOpenLocation),
        #selector(BrowserViewController.commandCloseTab), #selector(BrowserViewController.commandReopenClosedTab),
        #selector(BrowserViewController.commandFind), #selector(BrowserViewController.commandReload),
        #selector(BrowserViewController.commandToggleReader), #selector(BrowserViewController.commandShowAllTabs),
        #selector(BrowserViewController.commandZoomIn), #selector(BrowserViewController.commandZoomOut),
        #selector(BrowserViewController.commandActualSize), #selector(BrowserViewController.commandBack),
        #selector(BrowserViewController.commandForward), #selector(BrowserViewController.commandShowHistory),
        #selector(BrowserViewController.commandPreviousTab), #selector(BrowserViewController.commandNextTab),
        #selector(BrowserViewController.commandSettings),
    ]
}

extension BrowserViewController {
    /// Plain's commands apply only while nothing covers the browser (a sheet, the tab gallery)
    /// and the current state allows them (ControlRules, as in the menus).
    override public func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        guard BrowserCommands.actions.contains(action) else { return super.canPerformAction(action, withSender: sender) }
        guard presentedViewController == nil else { return false }
        let rules = currentRules()
        let tab = currentTab
        switch action {
        case #selector(commandNewTab), #selector(commandNewPrivateTab), #selector(commandOpenLocation):
            return true
        case #selector(commandNewWindow):
            return canOpenNewWindow
        case #selector(commandShowAllTabs):
            return !isShowingGallery && rules.menuShowAllTabs
        case #selector(commandReopenClosedTab):
            return rules.menuReopenClosedTab
        case #selector(commandSettings), #selector(commandShowHistory):
            return !isShowingGallery && sheets.isReady
        default:
            break
        }
        guard !isShowingGallery else { return false }
        switch action {
        case #selector(commandCloseTab): return rules.menuCloseTab && tab != nil
        case #selector(commandFind): return rules.findOnPage
        case #selector(commandReload): return rules.reload == .reload
        case #selector(commandToggleReader): return rules.reader != .hidden
        case #selector(commandZoomIn): return rules.zoom && tab?.canZoomIn == true
        case #selector(commandZoomOut): return rules.zoom && tab?.canZoomOut == true
        case #selector(commandActualSize): return rules.zoom && tab.map { $0.zoomPercent != 100 } == true
        case #selector(commandBack): return rules.back.isEnabled
        case #selector(commandForward): return rules.forward.isEnabled
        case #selector(commandPreviousTab): return rules.menuPreviousTab.isEnabled
        case #selector(commandNextTab): return rules.menuNextTab.isEnabled
        default: return false
        }
    }

    /// Show Reader reads Hide Reader while the reader is open.
    override public func validate(_ command: UICommand) {
        super.validate(command)
        if command.action == #selector(commandToggleReader) {
            command.title = currentRules().reader == .hide ? "Hide Reader" : "Show Reader"
        }
    }

    @objc func commandNewTab() { openNewTab(private: false) }
    @objc func commandNewPrivateTab() { openNewTab(private: true) }
    @objc func commandNewWindow() { openNewWindow(nil, isPrivate: currentTab?.isPrivate ?? false) }
    @objc func commandOpenLocation() {
        if isShowingGallery { dismissGalleryFading() }
        if !isEditingAddress { beginAddressEditing() }
    }
    @objc func commandCloseTab() {
        guard let tab = currentTab else { return }
        closeTab(tab, offerReopen: true)
    }
    @objc func commandReopenClosedTab() { reopenLastClosed(source: "key") }
    @objc func commandFind() { findOnPage() }
    @objc func commandReload() { reloadPage() }
    @objc func commandToggleReader() {
        isShowingReader ? closeReader(animated: true) : openReader()
    }
    @objc func commandShowAllTabs() { _ = presentGallery(source: "key") }
    @objc func commandZoomIn() { currentTab?.zoomIn() }
    @objc func commandZoomOut() { currentTab?.zoomOut() }
    @objc func commandActualSize() { currentTab?.resetZoom() }
    @objc func commandBack() { goBack() }
    @objc func commandForward() { goForward() }
    @objc func commandShowHistory() { showHistory() }
    @objc func commandPreviousTab() { tabsUI.swipe.switchTab(side: -1) }
    @objc func commandNextTab() { tabsUI.swipe.switchTab(side: 1) }
    @objc func commandSettings() { showSettings() }
}
#endif
