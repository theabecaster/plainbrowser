#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

// The main actions in the iPad's menu bar (iPadOS 26 and later; the Command-key overlay elsewhere).
// The keyboard's shortcuts are the browser's own table (BrowserCore `KeyShortcut`, `+KeyCommands`):
// each menu item is that shortcut's command, with the same action (`performShortcut(_:)`), key and
// property list, so a key has one definition and one rule (`allowsShortcut`, from ControlRules).
// The menu adds only what has no key there yet: New Window and Settings. docs/decisions.md,
// "iPad: the Duo's inner screen".

/// The browser's commands for the app's main menu (`UIApplicationDelegate.buildMenu(with:)`).
public enum BrowserCommands {
    /// Adds Plain's commands to the system's menus: File (tabs, windows, the address), Edit (Find),
    /// View (the page, the reader, all tabs, zoom), History, Bookmarks and Window (the tabs in
    /// turn), and Settings in the app menu.
    public static func build(_ builder: any UIMenuBuilder) {
        guard builder.system == .main else { return }
        // The system's own New, text size and Settings items take keys Plain's items use (⌘N,
        // ⌘+ ⌘−, ⌘,): Plain's replace them, so a key means one thing. New Window here asks for
        // Plain's window activity; Zoom is the page's text size.
        builder.remove(menu: .newItem)
        builder.remove(menu: .textSize)
        builder.remove(menu: .preferences)

        builder.insertChild(UIMenu(options: .displayInline, children: [
            command(.newTab), command(.newPrivateTab),
            own(String(localized: "New Window"), "n", .command, #selector(BrowserWindow.commandNewWindow)),
            command(.openLocation),
        ]), atStartOfMenu: .file)
        // Close Tab takes ⌘W, as in Safari. The system's Close Window had it: it moves to ⇧⌘W.
        let tabCommands: [UIMenuElement] = [command(.closeTab), command(.closeOtherTabs), command(.reopenClosedTab)]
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

        // Find on Page takes the system's Find menu (⌘F, ⌘G, ⇧⌘G).
        let find: [UIMenuElement] = [command(.find), command(.findNext), command(.findPrevious)]
        var foundFind = false
        builder.replaceChildren(ofMenu: .find) { _ in
            foundFind = true
            return find
        }
        if !foundFind {
            builder.insertChild(UIMenu(options: .displayInline, children: find), atEndOfMenu: .edit)
        }

        builder.insertChild(UIMenu(options: .displayInline, children: [
            command(.reload), command(.stop), command(.reader), command(.showAllTabs),
        ]), atStartOfMenu: .view)
        // The side pane's own keys (`sidePaneKeyCommands`), the same actions.
        builder.insertChild(UIMenu(options: .displayInline, children: [
            own(String(localized: "Show Side Pane"), "s", [.control, .command], #selector(BrowserViewController.sidePaneKeyToggle)),
            own(String(localized: "Wider Side Pane"), "]", [.control, .command], #selector(BrowserViewController.sidePaneKeyWider)),
            own(String(localized: "Narrower Side Pane"), "[", [.control, .command], #selector(BrowserViewController.sidePaneKeyNarrower)),
        ]), atEndOfMenu: .view)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command(.zoomIn), command(.zoomOut), command(.actualSize),
        ]), atEndOfMenu: .view)
        let history = UIMenu(title: String(localized: "History"), identifier: UIMenu.Identifier("dev.abrahamgonzalez.plainbrowser.history"), children: [
            command(.back), command(.forward),
            UIMenu(options: .displayInline, children: [command(.history)]),
        ])
        builder.insertSibling(history, afterMenu: .view)
        let bookmarks = UIMenu(title: String(localized: "Bookmarks"), identifier: UIMenu.Identifier("dev.abrahamgonzalez.plainbrowser.bookmarks"), children: [
            command(.addFavorite), command(.readLater),
        ])
        builder.insertSibling(bookmarks, afterMenu: history.identifier)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            command(.previousTab), command(.nextTab),
            UIMenu(options: .displayInline, children: (1...9).map { command(.selectTab($0)) }),
        ]), atStartOfMenu: .window)
        builder.insertChild(UIMenu(options: .displayInline, children: [
            own(String(localized: "Settings…"), ",", .command, #selector(BrowserWindow.commandSettings)),
        ]), atEndOfMenu: .application)
    }

    /// The browser's shortcut as a menu item: its first key, the action and property list of its
    /// key command (`ShortcutCommands`).
    private static func command(_ shortcut: KeyShortcut) -> UIKeyCommand {
        let key = shortcut.keys[0]
        let command = UIKeyCommand(
            title: shortcut.title, action: #selector(BrowserViewController.performShortcut(_:)), input: key.input,
            modifierFlags: key.modifiers.uiKit, propertyList: shortcut.identifier
        )
        // A page's own keys (a web app's ⌘L or ⌘F) never shadow the browser's, as in Safari.
        command.wantsPriorityOverSystemBehavior = true
        return command
    }

    /// A menu item of the menu's own (no shortcut in the browser's table).
    private static func own(_ title: String, _ input: String, _ modifiers: UIKeyModifierFlags, _ action: Selector) -> UIKeyCommand {
        let command = UIKeyCommand(title: title, action: action, input: input, modifierFlags: modifiers)
        command.wantsPriorityOverSystemBehavior = true
        return command
    }

    /// The browser `window` shows: its root, or the first child of its navigation controller.
    static func browser(in window: UIWindow) -> BrowserViewController? {
        let root = window.rootViewController
        return root as? BrowserViewController ?? root?.children.lazy.compactMap { $0 as? BrowserViewController }.first
    }
}

extension BrowserViewController {
    /// Show Side Pane reads Hide Side Pane while the pane is open, as its key command does.
    override public func validate(_ command: UICommand) {
        super.validate(command)
        // The menu bar's Find reads Search Tabs over the switcher, as its key does there.
        if command.action == #selector(performShortcut(_:)), let key = command as? UIKeyCommand,
           key.propertyList as? String == KeyShortcut.find.identifier {
            command.title = KeyShortcut.find.title(overSwitcher: isShowingGallery)
        }
        if command.action == #selector(sidePaneKeyToggle) {
            command.title = sidePaneUI.isRequested ? String(localized: "Hide Side Pane") : String(localized: "Show Side Pane")
        }
    }
}

/// The browser's window. The menu's own items (New Window, Settings) land here, at the end of the
/// window's responder chain, and act on this window's browser. A shortcut sent while nothing in
/// the window is first responder starts here too, past the browser: the window hands it to its
/// own browser, so it acts in the window it was sent to.
public final class BrowserWindow: UIWindow {
    private var browser: BrowserViewController? { BrowserCommands.browser(in: self) }
    private var noticeCheckScheduled = false

    /// Every modal presentation in this window (sheets, alerts, popovers, system pickers, the
    /// Passport) removes its transition view from the window when dismissal finishes, interactive
    /// swipes included. O(1) when no notice toast retry is owed.
    override public func willRemoveSubview(_ subview: UIView) {
        super.willRemoveSubview(subview)
        guard let browser, browser.isNoticeRetryOwed, !noticeCheckScheduled else { return }
        noticeCheckScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.noticeCheckScheduled = false
            self.browser?.noticePageMayBeFree()
        }
    }

    #if DEBUG
    /// Isolated Debug test runs only (set by the app's test marker): called for each key event that
    /// reaches a browser window, so a UI test can tell a key the simulator never delivered from a
    /// key Plain got and ignored (docs/decisions.md, "⌘-key UI tests on the Duo simulator").
    public static var keyEventReached: (@MainActor () -> Void)?
    /// Isolated Debug test runs only (set by the app's test marker): called when a tab switch
    /// (a swipe, or Next Tab / Previous Tab and the presses queued behind it) starts or ends.
    public static var tabSwitchChanged: (@MainActor (Bool) -> Void)?
    /// Isolated Debug test runs only: called when a Next Tab / Previous Tab press waits its turn
    /// behind a running switch.
    public static var tabSwitchQueued: (@MainActor () -> Void)?
    #endif

    // MARK: The launch's touches and keys (docs/research/update-intro.md §3.1)

    /// Set while an update intro may still come in at launch; nothing below is recorded otherwise.
    public var watchesLaunchInput = false {
        didSet { if !watchesLaunchInput { liftWaiters = [] } }
    }
    /// A touch reached this window. The launch splash keeps the touch that ends it, so that one
    /// never sets this.
    public private(set) var hasBeenTouched = false
    /// A hardware key reached this window: the person is at work (a key command, or typing).
    public private(set) var hasBeenPressed = false
    /// A finger is on this window now.
    public private(set) var isTouching = false
    private var liftWaiters: [() -> Void] = []
    /// Counts the person's keys in this window (`PersonActivityWatcher.watch`).
    weak var activityWatcher: PersonActivityWatcher?

    /// A finger is on this window now, at any time (`isTouching` is the launch's own, kept only
    /// while `watchesLaunchInput`).
    public private(set) var fingersDown = false
    /// The touches on this window now, by kind (`StaleTouches`).
    private var knownTouches = WindowTouches()
    private var fingerLiftWaiters: [() -> Void] = []

    /// An update intro tried again on a return to Plain watches from now: what came before (the
    /// launch's touches and keys) no longer counts.
    public func restartLaunchInputWatch() {
        hasBeenTouched = false
        hasBeenPressed = false
        isTouching = fingersDown
        watchesLaunchInput = true
    }

    /// Calls `body` once no finger is on this window: now, or after the event the last one lifts
    /// in. Kept whatever the launch does (`QuietMoment`).
    public func whenFingersLift(_ body: @escaping () -> Void) {
        guard fingersDown else { return body() }
        fingerLiftWaiters.append(body)
    }

    /// Calls `body` once no finger is on this window: now, or when the last one lifts.
    public func whenTouchesLift(_ body: @escaping () -> Void) {
        guard isTouching else { return body() }
        liftWaiters.append(body)
    }

    override public func sendEvent(_ event: UIEvent) {
        #if DEBUG
        if Self.losesASwipesEnd, losesEnd(of: event) { return }
        #endif
        // Background work that holds the main thread waits for touches to stop (`MainThreadQuiet`).
        if event.type == .touches {
            MainThreadQuiet.lastTouch = CACurrentMediaTime()
            noteTouches(event)
            if watchesLaunchInput { noteLaunchTouches(event) }
        }
        if let presses = event as? UIPressesEvent {
            if watchesLaunchInput { hasBeenPressed = true }
            // A key the person pressed, whatever has the keys, for a mention's tap waiting meanwhile.
            activityWatcher?.notePresses(presses)
        }
        #if DEBUG
        // A hardware key comes as a `UIPressesEvent` whose `type` is not always `.presses`.
        if event is UIPressesEvent, let reached = Self.keyEventReached { reached() }
        #endif
        super.sendEvent(event)
    }

    #if DEBUG
    /// Isolated test runs only (`-PlainTestLoseSwipeEnd`): the end of the first drag one of the
    /// browser's view's own pans follows (an edge swipe, the side pane's divider, Reader's swipe)
    /// never reaches the window, as a touch the system loses.
    private static var losesASwipesEnd =
        TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainTestLoseSwipeEnd")

    private func losesEnd(of event: UIEvent) -> Bool {
        guard event.type == .touches, event.allTouches?.contains(where: { $0.phase == .ended }) == true,
              browser?.view.gestureRecognizers?.contains(where: { $0 is UIPanGestureRecognizer && $0.state == .changed }) == true
        else { return false }
        Self.losesASwipesEnd = false
        TestIsolation.note("swipeEndLost")
        return true
    }
    #endif

    func noteTouches(_ event: UIEvent) {
        let touches = knownTouches.follow(event, in: self)
        fingersDown = touches.isDown
        fingersMayHaveLifted()
        if touches.begins { StaleTouches.touchesBegan(in: event, of: self, known: knownTouches) }
    }

    /// The window is off the screen: no finger is on it, whatever end never came (`StaleTouches`).
    func forgetFingers() {
        knownTouches.forget()
        fingersDown = false
        fingersMayHaveLifted()
        isTouching = false
        launchTouchesMayHaveLifted()
    }

    private func fingersMayHaveLifted() {
        guard !fingersDown, !fingerLiftWaiters.isEmpty else { return }
        let waiters = fingerLiftWaiters
        fingerLiftWaiters = []
        // After this event is delivered: the lift's own tap acts first.
        DispatchQueue.main.async { waiters.forEach { $0() } }
    }

    private func noteLaunchTouches(_ event: UIEvent) {
        hasBeenTouched = true
        isTouching = event.allTouches?.contains { $0.phase != .ended && $0.phase != .cancelled } ?? false
        launchTouchesMayHaveLifted()
    }

    private func launchTouchesMayHaveLifted() {
        guard !isTouching, !liftWaiters.isEmpty else { return }
        let waiters = liftWaiters
        liftWaiters = []
        // After this event is delivered: the lift's own tap acts first.
        DispatchQueue.main.async { waiters.forEach { $0() } }
    }

    override public func target(forAction action: Selector, withSender sender: Any?) -> Any? {
        if action == #selector(BrowserViewController.performShortcut(_:)), let browser,
           browser.canPerformAction(action, withSender: sender) {
            return browser
        }
        return super.target(forAction: action, withSender: sender)
    }

    override public func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        guard let browser else { return super.canPerformAction(action, withSender: sender) }
        switch action {
        case #selector(commandNewWindow): return browser.presentedViewController == nil && browser.canOpenNewWindow
        case #selector(commandSettings): return browser.presentedViewController == nil && browser.sheets.isReady
        default: return super.canPerformAction(action, withSender: sender)
        }
    }

    // Keyboard and menu commands make no haptics (the app-wide haptics plan).
    @objc func commandNewWindow() {
        guard let browser else { return }
        Signposts.signposter.emitEvent(Signposts.command, "newWindow")
        Haptic.withoutFeedback { browser.openNewWindow(nil, isPrivate: browser.currentTab?.isPrivate ?? false) }
    }

    @objc func commandSettings() {
        guard let browser else { return }
        Signposts.signposter.emitEvent(Signposts.command, "settings")
        Haptic.withoutFeedback {
            if browser.isShowingGallery { browser.dismissGalleryFading() }
            browser.showSettings()
        }
    }
}
#endif
