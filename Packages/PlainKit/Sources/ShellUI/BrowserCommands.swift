#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

// The iPad's menu bar (the Command-key overlay elsewhere). Each item is a command of the browser's own shortcut table (BrowserCore
// `KeyShortcut`), with the same action, key and property list, so a key has one definition. Only New Window and Settings are the menu's own
// (docs/decisions.md, "iPad: the Duo's inner screen").

/// For `UIApplicationDelegate.buildMenu(with:)`.
public enum BrowserCommands {
    public static func build(_ builder: any UIMenuBuilder) {
        guard builder.system == .main else { return }
        // The system's own New, text size and Settings items take keys Plain's items use (⌘N, ⌘+ ⌘−, ⌘,).
        builder.remove(menu: .newItem)
        builder.remove(menu: .textSize)
        builder.remove(menu: .preferences)

        builder.insertChild(UIMenu(options: .displayInline, children: [
            command(.newTab), command(.newPrivateTab),
            own(String(localized: "New Window"), "n", .command, #selector(BrowserWindow.commandNewWindow)),
            command(.openLocation),
        ]), atStartOfMenu: .file)
        // Close Tab takes ⌘W, as in Safari; Close Window moves to ⇧⌘W.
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

        // In place of the system's Find menu.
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

    private static func own(_ title: String, _ input: String, _ modifiers: UIKeyModifierFlags, _ action: Selector) -> UIKeyCommand {
        let command = UIKeyCommand(title: title, action: action, input: input, modifierFlags: modifiers)
        command.wantsPriorityOverSystemBehavior = true
        return command
    }

    /// Its root, or the first child of its navigation controller.
    static func browser(in window: UIWindow) -> BrowserViewController? {
        let root = window.rootViewController
        return root as? BrowserViewController ?? root?.children.lazy.compactMap { $0 as? BrowserViewController }.first
    }
}

extension BrowserViewController {
    override public func validate(_ command: UICommand) {
        super.validate(command)
        // Find reads Search Tabs over the switcher.
        if command.action == #selector(performShortcut(_:)), let key = command as? UIKeyCommand,
           key.propertyList as? String == KeyShortcut.find.identifier {
            command.title = KeyShortcut.find.title(overSwitcher: isShowingGallery)
        }
        if command.action == #selector(sidePaneKeyToggle) {
            command.title = sidePaneUI.isRequested ? String(localized: "Hide Side Pane") : String(localized: "Show Side Pane")
        }
    }
}

/// The end of the responder chain: the menu's own items, and a shortcut sent while nothing in the window is first responder, act on this
/// window's browser.
public final class BrowserWindow: UIWindow {
    private var browser: BrowserViewController? { BrowserCommands.browser(in: self) }
    private var noticeCheckScheduled = false

    /// Every modal presentation removes its transition view here when its dismissal finishes, interactive swipes included.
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
    /// Isolated Debug test runs only, as the two below: called for each key event that reaches a browser window, so a UI test can tell a key the
    /// simulator never delivered from one Plain ignored (docs/decisions.md, "⌘-key UI tests on the Duo simulator").
    public static var keyEventReached: (@MainActor () -> Void)?
    /// A tab switch starts or ends.
    public static var tabSwitchChanged: (@MainActor (Bool) -> Void)?
    /// A Next Tab / Previous Tab press waits behind a running switch.
    public static var tabSwitchQueued: (@MainActor () -> Void)?
    #endif

    // MARK: The launch's touches and keys (docs/research/update-intro.md §3.1)

    /// While an update intro may still come in at launch; nothing below is recorded otherwise.
    public var watchesLaunchInput = false {
        didSet { if !watchesLaunchInput { liftWaiters = [] } }
    }
    /// The launch splash keeps the touch that ends it.
    public private(set) var hasBeenTouched = false
    public private(set) var hasBeenPressed = false
    public private(set) var isTouching = false
    private var liftWaiters: [() -> Void] = []
    weak var activityWatcher: PersonActivityWatcher?

    /// At any time (`isTouching` is the launch's own, kept only while `watchesLaunchInput`).
    public private(set) var fingersDown = false
    private var knownTouches = WindowTouches()
    private var fingerLiftWaiters: [() -> Void] = []

    /// For an update intro tried again on a return to Plain: what came before does not count.
    public func restartLaunchInputWatch() {
        hasBeenTouched = false
        hasBeenPressed = false
        isTouching = fingersDown
        watchesLaunchInput = true
    }

    /// Now, or after the event the last finger lifts in. Kept whatever the launch does.
    public func whenFingersLift(_ body: @escaping () -> Void) {
        guard fingersDown else { return body() }
        fingerLiftWaiters.append(body)
    }

    /// Now, or when the last finger lifts.
    public func whenTouchesLift(_ body: @escaping () -> Void) {
        guard isTouching else { return body() }
        liftWaiters.append(body)
    }

    override public func sendEvent(_ event: UIEvent) {
        #if DEBUG
        if Self.losesASwipesEnd, losesEnd(of: event) { return }
        #endif
        // Background work that holds the main thread waits for touches to stop.
        if event.type == .touches {
            MainThreadQuiet.lastTouch = CACurrentMediaTime()
            noteTouches(event)
            if watchesLaunchInput { noteLaunchTouches(event) }
        }
        if let presses = event as? UIPressesEvent {
            if watchesLaunchInput { hasBeenPressed = true }
            // Whatever has the keys.
            activityWatcher?.notePresses(presses)
        }
        #if DEBUG
        // Its `type` is not always `.presses`.
        if event is UIPressesEvent, let reached = Self.keyEventReached { reached() }
        #endif
        super.sendEvent(event)
    }

    #if DEBUG
    /// Isolated test runs only (`-PlainTestLoseSwipeEnd`): the end of the first drag one of the browser's view's own pans follows never reaches
    /// the window, as a touch the system loses.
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

    /// The window is off the screen: no finger is on it.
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
        // The lift's own tap acts first.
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
        // The lift's own tap acts first.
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

    // Keyboard and menu commands make no haptics.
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
