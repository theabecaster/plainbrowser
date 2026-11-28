#if canImport(UIKit)
import BrowserCore
import PerfSignposts
import UIKit

// The main actions as menu bar commands with their keyboard shortcuts (iPadOS's menu bar, the
// Command-key overlay, a hardware keyboard on any iPhone): the same actions the buttons and menus
// run, through the responder chain to the window's browser, each shown only where it applies
// (`BrowserWindow`, `BrowserViewController.allowsCommand`, from the same ControlRules the menus follow). The
// shortcuts are Safari's, so nothing new to learn (docs/decisions.md, "iPad: the Duo's inner
// screen").

/// The browser's commands for the app's main menu (`UIApplicationDelegate.buildMenu(with:)`).
public enum BrowserCommands {
    /// Adds Plain's commands to the system's menus: File (tabs and windows), View (reload, reader,
    /// zoom, all tabs), History (Back, Forward, History) and Window (previous and next tab), and
    /// Settings in the app menu.
    public static func build(_ builder: any UIMenuBuilder) {
        guard builder.system == .main else { return }
        // The system's own New Window, text size and Settings items take the keys Plain's
        // commands use (⌘N, ⌘+ ⌘−, ⌘,): Plain's commands replace them, so a key means one thing.
        // New Window here asks for Plain's window activity; Zoom is the page's text size.
        builder.remove(menu: .newItem)
        builder.remove(menu: .textSize)
        builder.remove(menu: .preferences)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command("New Tab", "t", .command, #selector(BrowserWindow.commandNewTab)),
            command("New Private Tab", "n", [.command, .shift], #selector(BrowserWindow.commandNewPrivateTab)),
            command("New Window", "n", .command, #selector(BrowserWindow.commandNewWindow)),
            command("Open Location…", "l", .command, #selector(BrowserWindow.commandOpenLocation)),
        ]), atStartOfMenu: .file)
        // Close Tab takes Command-W, as in Safari. The system's Close Window had it: it moves to
        // Shift-Command-W, so one key never means two things.
        let tabCommands: [UIMenuElement] = [
            command("Close Tab", "w", .command, #selector(BrowserWindow.commandCloseTab)),
            command("Reopen Closed Tab", "t", [.command, .shift], #selector(BrowserWindow.commandReopenClosedTab)),
        ]
        var placed = false
        builder.replaceChildren(ofMenu: .close) { children in
            placed = true
            let rebound = children.map { element -> UIMenuElement in
                guard let key = element as? UIKeyCommand, key.input == "w", key.modifierFlags == .command, let action = key.action else {
                    return element
                }
                return UIKeyCommand(
                    title: key.title, image: key.image, action: action, input: "w", modifierFlags: [.command, .shift],
                    propertyList: key.propertyList
                )
            }
            return tabCommands + rebound
        }
        if !placed {
            builder.insertChild(UIMenu(options: .displayInline, children: tabCommands), atEndOfMenu: .file)
        }
        // Find on Page takes the system's Find menu (⌘F); WebKit's find bar handles Find Next and
        // Previous itself while it is open.
        let find = command("Find on Page…", "f", .command, #selector(BrowserWindow.commandFind))
        var foundFind = false
        builder.replaceChildren(ofMenu: .find) { _ in
            foundFind = true
            return [find]
        }
        if !foundFind {
            builder.insertChild(UIMenu(options: .displayInline, children: [find]), atEndOfMenu: .edit)
        }
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command("Reload Page", "r", .command, #selector(BrowserWindow.commandReload)),
            command("Show Reader", "r", [.command, .shift], #selector(BrowserWindow.commandToggleReader)),
            command("Show All Tabs", "\\", [.command, .shift], #selector(BrowserWindow.commandShowAllTabs)),
        ]), atStartOfMenu: .view)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command("Zoom In", "+", .command, #selector(BrowserWindow.commandZoomIn)),
            command("Zoom Out", "-", .command, #selector(BrowserWindow.commandZoomOut)),
            command("Actual Size", "0", .command, #selector(BrowserWindow.commandActualSize)),
        ]), atEndOfMenu: .view)
        let history = UIMenu(title: "History", identifier: UIMenu.Identifier("dev.abrahamgonzalez.plainbrowser.history"), children: [
            command("Back", "[", .command, #selector(BrowserWindow.commandBack)),
            command("Forward", "]", .command, #selector(BrowserWindow.commandForward)),
            UIMenu(options: .displayInline, children: [
                command("Show History", "y", .command, #selector(BrowserWindow.commandShowHistory)),
            ]),
        ])
        builder.insertSibling(history, afterMenu: .view)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command("Show Previous Tab", "\t", [.control, .shift], #selector(BrowserWindow.commandPreviousTab)),
            command("Show Next Tab", "\t", .control, #selector(BrowserWindow.commandNextTab)),
        ]), atStartOfMenu: .window)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command("Settings…", ",", .command, #selector(BrowserWindow.commandSettings)),
        ]), atEndOfMenu: .application)
    }

    /// The browser `window` shows: its root, or the first child of its navigation controller.
    static func browser(in window: UIWindow) -> BrowserViewController? {
        let root = window.rootViewController
        return root as? BrowserViewController ?? root?.children.lazy.compactMap { $0 as? BrowserViewController }.first
    }

    private static func command(_ title: String, _ input: String, _ modifiers: UIKeyModifierFlags, _ action: Selector) -> UIKeyCommand {
        let command = UIKeyCommand(title: title, action: action, input: input, modifierFlags: modifiers)
        // A page's own keys (a web app's ⌘L or ⌘F) never shadow the browser's, as in Safari.
        command.wantsPriorityOverSystemBehavior = true
        return command
    }
}

/// One menu bar command: what it does, whether it applies now.
enum BrowserCommand: String {
    case newTab, newPrivateTab, newWindow, openLocation, closeTab, reopenClosedTab, find, reload, reader
    case allTabs, zoomIn, zoomOut, actualSize, back, forward, history, previousTab, nextTab, settings
}

/// The browser's window: the menu bar's commands land here, at the end of the window's responder
/// chain, whatever is first responder in it (the field, a page, nothing at all), and act on this
/// window's browser. The browser itself overrides nothing for them, so its own key commands
/// (`keyCommands`, `canPerformAction`) stay its own.
public final class BrowserWindow: UIWindow {
    private var browser: BrowserViewController? { BrowserCommands.browser(in: self) }

    private static let commands: [Selector: BrowserCommand] = [
        #selector(commandNewTab): .newTab, #selector(commandNewPrivateTab): .newPrivateTab,
        #selector(commandNewWindow): .newWindow, #selector(commandOpenLocation): .openLocation,
        #selector(commandCloseTab): .closeTab, #selector(commandReopenClosedTab): .reopenClosedTab,
        #selector(commandFind): .find, #selector(commandReload): .reload, #selector(commandToggleReader): .reader,
        #selector(commandShowAllTabs): .allTabs, #selector(commandZoomIn): .zoomIn, #selector(commandZoomOut): .zoomOut,
        #selector(commandActualSize): .actualSize, #selector(commandBack): .back, #selector(commandForward): .forward,
        #selector(commandShowHistory): .history, #selector(commandPreviousTab): .previousTab,
        #selector(commandNextTab): .nextTab, #selector(commandSettings): .settings,
    ]

    /// A command applies only where the browser's menus would offer it now.
    override public func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        guard let command = Self.commands[action] else { return super.canPerformAction(action, withSender: sender) }
        return browser?.allowsCommand(command) ?? false
    }

    /// Show Reader reads Hide Reader while the reader is open.
    override public func validate(_ command: UICommand) {
        super.validate(command)
        if command.action == #selector(commandToggleReader), let browser {
            command.title = browser.currentRules().reader == .hide ? "Hide Reader" : "Show Reader"
        }
    }

    private func run(_ action: Selector) {
        guard let command = Self.commands[action], let browser, browser.allowsCommand(command) else { return }
        browser.runCommand(command)
    }

    @objc func commandNewTab() { run(#selector(commandNewTab)) }
    @objc func commandNewPrivateTab() { run(#selector(commandNewPrivateTab)) }
    @objc func commandNewWindow() { run(#selector(commandNewWindow)) }
    @objc func commandOpenLocation() { run(#selector(commandOpenLocation)) }
    @objc func commandCloseTab() { run(#selector(commandCloseTab)) }
    @objc func commandReopenClosedTab() { run(#selector(commandReopenClosedTab)) }
    @objc func commandFind() { run(#selector(commandFind)) }
    @objc func commandReload() { run(#selector(commandReload)) }
    @objc func commandToggleReader() { run(#selector(commandToggleReader)) }
    @objc func commandShowAllTabs() { run(#selector(commandShowAllTabs)) }
    @objc func commandZoomIn() { run(#selector(commandZoomIn)) }
    @objc func commandZoomOut() { run(#selector(commandZoomOut)) }
    @objc func commandActualSize() { run(#selector(commandActualSize)) }
    @objc func commandBack() { run(#selector(commandBack)) }
    @objc func commandForward() { run(#selector(commandForward)) }
    @objc func commandShowHistory() { run(#selector(commandShowHistory)) }
    @objc func commandPreviousTab() { run(#selector(commandPreviousTab)) }
    @objc func commandNextTab() { run(#selector(commandNextTab)) }
    @objc func commandSettings() { run(#selector(commandSettings)) }
}

extension BrowserViewController {
    /// `command` applies now: nothing covers the browser (a sheet, the tab gallery) and the
    /// current state allows it (ControlRules, as in the menus).
    func allowsCommand(_ command: BrowserCommand) -> Bool {
        guard presentedViewController == nil else { return false }
        let rules = currentRules()
        let tab = currentTab
        switch command {
        case .newTab, .newPrivateTab: return true
        case .openLocation: return canOpenLocation
        case .newWindow: return canOpenNewWindow
        case .allTabs: return !isShowingGallery && rules.menuShowAllTabs
        case .reopenClosedTab: return rules.menuReopenClosedTab
        case .settings, .history: return !isShowingGallery && sheets.isReady
        default: break
        }
        guard !isShowingGallery else { return false }
        switch command {
        case .closeTab: return rules.menuCloseTab && tab != nil
        case .find: return rules.findOnPage
        case .reload: return rules.reload == .reload
        case .reader: return rules.reader != .hidden
        case .zoomIn: return rules.zoom && tab?.canZoomIn == true
        case .zoomOut: return rules.zoom && tab?.canZoomOut == true
        case .actualSize: return rules.zoom && tab.map { $0.zoomPercent != 100 } == true
        case .back: return rules.back.isEnabled
        case .forward: return rules.forward.isEnabled
        case .previousTab: return rules.menuPreviousTab.isEnabled
        case .nextTab: return rules.menuNextTab.isEnabled
        default: return false
        }
    }

    /// Does what the button or menu item for `command` does, through the same path.
    // Keyboard commands make no haptics (the app-wide haptics plan): the actions they share with
    // buttons and menus still play theirs (Back at its limit, a close), so this is to run inside
    // `Haptic.withoutFeedback { }` once the haptics lane adds it.
    // haptics plan: withoutFeedback
    func runCommand(_ command: BrowserCommand) {
        Signposts.signposter.emitEvent(Signposts.command, "\(command.rawValue, privacy: .public)")
        switch command {
        case .newTab: openNewTab(private: false)
        case .newPrivateTab: openNewTab(private: true)
        case .newWindow: openNewWindow(nil, isPrivate: currentTab?.isPrivate ?? false)
        case .openLocation: openLocationPressed()
        case .closeTab:
            if let tab = currentTab { closeTab(tab, offerReopen: true) }
        case .reopenClosedTab: reopenLastClosed(source: "key")
        case .find: findOnPage()
        case .reload: reloadPage()
        case .reader: isShowingReader ? closeReader(animated: true) : openReader()
        case .allTabs: _ = presentGallery(source: "key")
        case .zoomIn: currentTab?.zoomIn()
        case .zoomOut: currentTab?.zoomOut()
        case .actualSize: currentTab?.resetZoom()
        case .back: goBack()
        case .forward: goForward()
        case .history: showHistory()
        case .previousTab: tabsUI.swipe.switchTab(side: -1)
        case .nextTab: tabsUI.swipe.switchTab(side: 1)
        case .settings: showSettings()
        }
    }
}
#endif
