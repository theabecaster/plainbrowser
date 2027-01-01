#if canImport(UIKit)
import BrowserCore
import DesignSystem
import GameController
import PerfSignposts
import UIKit
import WebEngine
import WebKit

// MARK: - Keyboard shortcuts and the system's undo

final class GestureUIState {
    /// The system's undo for a hand close (shake, three-finger swipe, ⌘Z). One step, the last close.
    let closeUndo: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 1
        return manager
    }()
    var pinch: UIPinchGestureRecognizer?
    var pinchDelegate: PinchToSummarize?
    /// As last applied, so a pass changes them only when they change.
    var historyMenus: (back: Bool, forward: Bool, forwardInBack: Bool) = (false, false, false)
    /// While an undo or redo runs: the page that was on screen before it.
    var pageBeforeUndo: UUID??
    var keyHandOffPending = false
    var keyClaimWaitsForMenu = false
    weak var keyHandOffFrom: UIView?
}

/// See BrowserCore's `KeyShortcut`.
enum ShortcutCommands {
    /// One listed command per shortcut, its other keys hidden from the ⌘ overlay. The search sheet's keys
    /// (`searchKeyCommands`) own ⌘L always, and Escape while it is open.
    static let browsing = all.filter { $0.propertyList as? String != KeyShortcut.openLocation.identifier }
    static let whileEditing = browsing.filter { $0.propertyList as? String != KeyShortcut.dismiss.identifier }
    /// The same keys over the tab switcher, named for what they do there (⌘F: Search Tabs).
    static let overSwitcher = commands(overSwitcher: true)
        .filter { $0.propertyList as? String != KeyShortcut.openLocation.identifier }

    static let all: [UIKeyCommand] = commands(overSwitcher: false)

    static func commands(overSwitcher: Bool) -> [UIKeyCommand] {
        KeyShortcut.all.flatMap { shortcut in commands(for: shortcut, overSwitcher: overSwitcher) }
    }

    private static func commands(for shortcut: KeyShortcut, overSwitcher: Bool) -> [UIKeyCommand] {
        shortcut.keys.enumerated().map { index, key in
            let title = shortcut.title(overSwitcher: overSwitcher)
            let command = UIKeyCommand(
                title: title, action: #selector(BrowserViewController.performShortcut(_:)),
                input: key.input, modifierFlags: key.modifiers.uiKit, propertyList: shortcut.identifier
            )
            command.discoverabilityTitle = title
            if index > 0 || !shortcut.isListed { command.attributes = .hidden }
            // A page's own keys (a web app's ⌘L or ⌘F) never shadow the browser's. A key the browser has no use for
            // right now still goes back to the page, as `canPerformAction` says no.
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }
}

extension KeyModifiers {
    var uiKit: UIKeyModifierFlags {
        var flags: UIKeyModifierFlags = []
        if contains(.command) { flags.insert(.command) }
        if contains(.shift) { flags.insert(.shift) }
        if contains(.control) { flags.insert(.control) }
        if contains(.option) { flags.insert(.alternate) }
        return flags
    }
}

extension BrowserViewController {
    /// With the search sheet's own (`searchKeyCommands`), so each key has one command.
    override public var keyCommands: [UIKeyCommand]? {
        let own = isEditingAddress ? ShortcutCommands.whileEditing
            : isShowingGallery ? ShortcutCommands.overSwitcher : ShortcutCommands.browsing
        return own + (searchKeyCommands ?? [])
    }

    /// So a shortcut and the system's undo reach the browser when nothing else holds the keys.
    override public var canBecomeFirstResponder: Bool { true }

    /// The field and a page's form keep their own; everything else gets the last tab close. While a text field of
    /// Plain's is typing it gets the window's manager, so its typing never lands in, or pushes out, the close.
    override public var undoManager: UndoManager? {
        let focused = KeyFocusProbe.current()
        if focused is UITextField || focused is UITextView { return super.undoManager }
        return gestureUI.closeUndo
    }

    override public func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(performShortcut(_:)) {
            guard let command = sender as? UIKeyCommand, let id = command.propertyList as? String,
                  let shortcut = KeyShortcut(identifier: id) else { return false }
            return allowsShortcut(shortcut)
        }
        // The side pane's keys: only while they are on.
        if action == #selector(sidePaneKeyToggle) || action == #selector(sidePaneKeyWider)
            || action == #selector(sidePaneKeyNarrower) {
            return sidePaneKeyCommands().contains { $0.action == action }
        }
        return super.canPerformAction(action, withSender: sender)
    }

    private var shortcutTabList: [TabID] {
        guard let tab = currentTab else { return [] }
        return session.tabs.entries(private: tab.isPrivate).map(\.id)
    }

    /// A sheet over the browser owns the keys; over the gallery only opening a tab, the overview key and Escape act.
    func allowsShortcut(_ shortcut: KeyShortcut) -> Bool {
        guard presentedViewController == nil else { return false }
        // Messages over the window owns the keys, as a sheet does. A key that asks for a page or the tabs makes
        // it give way (`perform`).
        if messagesOwnsTheKeys, !isShowingGallery, !shortcut.asksForAPage { return false }
        if isShowingGallery {
            switch shortcut {
            case .newTab, .newPrivateTab, .showAllTabs, .dismiss: return true
            case .find: return tabsUI.gallery?.canSearchTabs == true
            default: return false
            }
        }
        if shortcut == .dismiss, framelessUI.isOn { return true }
        // Rarely one to redo: the rules are not read for it.
        if shortcut == .redoTabChange, !gestureUI.closeUndo.canRedo { return false }
        let rules = currentRules()
        switch shortcut {
        case .undoCloseTab:
            // Never over a page's form that has typing of its own to undo.
            guard rules.allows(shortcut), gestureUI.closeUndo.canUndo else { return false }
            let focused = KeyFocusProbe.current()?.undoManager
            return focused == nil || focused === gestureUI.closeUndo || focused?.canUndo != true
        case .redoTabChange:
            guard rules.allows(shortcut) else { return false }
            return TabUndoOffer.redoes(own: gestureUI.closeUndo, focused: KeyFocusProbe.current()?.undoManager)
        case .findNext, .findPrevious:
            return rules.allows(shortcut) || (isSidePaneShown && sidePaneUI.controller?.findHasMatches == true)
        case .nextTab, .previousTab:
            // Read live: a tab slide may have started without a button update refreshing `rules`.
            return tabsUI.swipe.isSwitchingTabs || rules.allows(shortcut, tabsInList: shortcutTabList.count)
        default:
            return rules.allows(shortcut, tabsInList: shortcutTabList.count)
        }
    }

    @objc func performShortcut(_ command: UIKeyCommand) {
        guard let id = command.propertyList as? String, let shortcut = KeyShortcut(identifier: id),
              allowsShortcut(shortcut) else { return }
        Signposts.signposter.emitEvent(Signposts.keyShortcut, "\(id, privacy: .public)")
        notePersonAction()
        Haptic.withoutFeedback { perform(shortcut) }
    }

    /// Through the same path as the control the shortcut stands for.
    func perform(_ shortcut: KeyShortcut) {
        if shortcut == .newPrivateTab, unlocksFirst(then: { [weak self] in
            Haptic.withoutFeedback { self?.perform(shortcut) }
        }) { return }
        // ⌘Z and ⇧⌘Z make Messages give way only if they bring a page (`browserUndoDidAct`). Show All Tabs
        // opens the switcher over it.
        if messagesOwnsTheKeys, !isShowingGallery, shortcut.asksForAPage, shortcut != .undoCloseTab,
           shortcut != .redoTabChange, shortcut != .showAllTabs {
            givePageItsRoom(for: .outside, cause: .user)
        }
        switch shortcut {
        case .newTab, .newPrivateTab:
            if isShowingGallery, let shown = tabsUI.galleryTabs {
                let isPrivate = shortcut == .newPrivateTab || shown.isShowingPrivateTabs
                _ = galleryNewTab(private: isPrivate, profile: shown.shownProfile)
            } else {
                // Also in an empty pane beside a private page: that pane is private.
                openNewTab(private: shortcut == .newPrivateTab || showsPrivateMode)
            }
        case .undoCloseTab:
            gestureUI.closeUndo.undo()
        case .redoTabChange:
            gestureUI.closeUndo.redo()
        case .closeTab:
            guard let tab = currentTab else { return }
            closeTab(tab, offer: .toast)
        case .closeOtherTabs:
            guard let tab = currentTab else { return }
            confirmCloseOtherTabs(tab, targets: session.tabs.closeOthersTargets(keeping: tab.id), source: "key")
        case .reopenClosedTab:
            reopenLastClosed(source: "key")
        case .openLocation:
            if isEditingAddress {
                pill.textField.selectAll(nil)
            } else {
                expandChrome(animated: false)
                pillTapped()
            }
        case .reload:
            reloadPage()
        case .reloadFromOrigin:
            reloadPageFromOrigin()
        case .stop:
            currentTab?.stopLoading()
        case .back:
            framelessKeyPressed()
            goBack()
        case .forward:
            goForward()
        case .find:
            if isShowingGallery {
                tabsUI.gallery?.searchTabs(source: "key")
            } else {
                findOnPage(cause: .user)
            }
        case .findNext, .findPrevious:
            let delta = shortcut == .findNext ? 1 : -1
            if !isFindOpen, isSidePaneShown, let pane = sidePaneUI.controller {
                pane.findStep(by: delta)
                return
            }
            let page = engineUI.reader.webView ?? currentTab.flatMap { session.pool.webView(for: $0) }
            if delta > 0 { page?.findInteraction?.findNext() } else { page?.findInteraction?.findPrevious() }
        case .addFavorite:
            guard let url = pageAddress else { return }
            setFavorite(true, url: url, title: currentTab?.title)
            tabsUI.toast.show(String(localized: "Added to Favorites"))
        case .readLater:
            guard let tab = currentTab, let url = pageAddress else { return }
            saveForLater(tab, url: url, title: tab.title)
        case .nextTab:
            tabsUI.swipe.switchTab(side: 1)
        case .previousTab:
            tabsUI.swipe.switchTab(side: -1)
        case .selectTab(let number):
            let list = shortcutTabList
            guard let id = number == 9 ? list.last : list[safe: number - 1], id != currentTab?.id else { return }
            sideTabsSelect(id)
        case .showAllTabs:
            if isShowingGallery { tabsButtonTapped() } else { presentGallery(source: "key") }
        case .reader:
            guard isShowingReader else { return openReader() }
            framelessKeyPressed()
            readerClosedByHand()
            closeReader(animated: true)
        case .zoomIn:
            currentTab?.zoomIn()
        case .zoomOut:
            currentTab?.zoomOut()
        case .actualSize:
            currentTab?.resetZoom()
        case .history:
            showHistory(cause: .user)
        case .dismiss:
            if framelessUI.isOn { return isFinding ? closeFind() : endFrameless(.escape) }
            // The open search sheet's Escape is its own (`searchKeyCommands`).
            if isShowingGallery { tabsButtonTapped() }
            if isHidingItems { endHidingItems(keep: false) }
        }
    }

    // MARK: Key focus

    /// Gives the keys a home when nothing holds them: the page (so Space and the arrows scroll it) while a hardware
    /// keyboard is attached, else the browser (so the system's undo finds the last close). Never takes them from a
    /// field, a page's form or a sheet, and never the page while something covers it (`pageIsInSight`). Runs on the
    /// next turn, after UIKit has settled who has them.
    func claimKeyFocusIfFree() {
        DispatchQueue.main.async { [weak self] in
            // The find bar's field is in a window of the system's: its keys look free.
            guard let self, view.window?.isKeyWindow == true, presentedViewController == nil,
                  !isEditingAddress, !isFinding else { return }
            let holder = KeyFocusProbe.current()
            guard holder == nil || holder === self else { return }
            if Self.hardwareKeyboardAttached(), pageIsInSight, let tab = currentTab, !session.tabs.isEmpty(tab.id),
               let page = engineUI.reader.webView ?? session.pool.webView(for: tab), page.window != nil,
               page.becomeFirstResponder() {
                // UI tests read it.
                TestIsolation.note("keysClaimedByPage")
                #if DEBUG
                KeyHandoff.lastBrowser = self
                #endif
                return
            }
            // A menu still up lets neither take the keys: asked again once it goes.
            if !becomeFirstResponder(), MenuPresence.isOpen, !gestureUI.keyClaimWaitsForMenu {
                gestureUI.keyClaimWaitsForMenu = true
                Task { [weak self] in
                    await MenuPresence.untilClosed()
                    self?.gestureUI.keyClaimWaitsForMenu = false
                    self?.claimKeyFocusIfFree()
                }
            }
        }
    }

    /// The page takes the keys the browser held for want of a keyboard.
    func claimKeysWhenAKeyboardConnects() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(hardwareKeyboardConnected), name: .GCKeyboardDidConnect, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(hardwareKeyboardDisconnected), name: .GCKeyboardDidDisconnect, object: nil
        )
        #if DEBUG
        KeyboardStandIn.connectsWhenAsked()
        #endif
    }

    /// GameController promises no thread for its notification.
    @objc nonisolated private func hardwareKeyboardConnected() {
        DispatchQueue.main.async { [weak self] in
            self?.engineUI.find?.keyboardConnected()
            self?.claimKeyFocusIfFree()
            self?.checkFrameless()
            // UI tests read it, after the claim above has run.
            DispatchQueue.main.async { TestIsolation.note("keyboardConnected") }
        }
    }

    /// With no keyboard at all nobody is typing in a focused field: the page may be alone again.
    @objc nonisolated private func hardwareKeyboardDisconnected() {
        DispatchQueue.main.async { [weak self] in self?.checkFrameless() }
    }

    /// A tab switch took off screen the page that held the keys, still holding them, hidden
    /// (`WebViewPool.detach(_:keepingKeys:)`). Passing the keys on costs the main thread about 45 ms, so it waits for
    /// the turn after the switch (`handOffKeys`); `KeyHandoff.settleBeforeKey` runs it before any key. When the field
    /// opens next it takes the keys at once and the caller lets the old page go.
    func passKeysOn(fieldFollows: Bool, from page: UIView?) {
        if fieldFollows { return }
        gestureUI.keyHandOffFrom = page
        guard !gestureUI.keyHandOffPending else { return }
        gestureUI.keyHandOffPending = true
        KeyHandoff.waiting(self)
        #if DEBUG
        if let delay = KeyHandoff.debugDelay {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.handOffKeys() }
            return
        }
        #endif
        DispatchQueue.main.async { [weak self] in self?.handOffKeys() }
    }

    /// Keys still where the switch left them go to the page on screen where the claim would give it them, else to
    /// the browser. Keys that found another holder stay. Then the hidden page leaves the window. Returns whether a
    /// hand-off was waiting.
    @discardableResult
    func handOffKeys() -> Bool {
        guard gestureUI.keyHandOffPending else { return false }
        gestureUI.keyHandOffPending = false
        let left = gestureUI.keyHandOffFrom
        gestureUI.keyHandOffFrom = nil
        let pool = session.pool
        defer { pool.releaseKeyHolders() }
        let page = currentTab.flatMap { tab in session.tabs.isEmpty(tab.id) ? nil : engineUI.reader.webView ?? pool.webView(for: tab) }
        let holder = KeyFocusProbe.current()
        if let holder = holder as? UIView {
            if let page, holder.isDescendant(of: page) { return true }
            guard pool.isHiddenKeyHolder(holder) || left.map({ holder.isDescendant(of: $0) }) == true else { return true }
        } else if holder != nil, holder !== self {
            return true
        }
        guard view.window?.isKeyWindow == true, presentedViewController == nil, !isEditingAddress else { return true }
        if Self.hardwareKeyboardAttached(), pageIsInSight, let page, page.window != nil, page.becomeFirstResponder() {
            return true
        }
        becomeFirstResponder()
        return true
    }

    func pageHoldsTheKeys(_ tab: Tab) -> Bool {
        guard let page = session.pool.webView(for: tab), let holder = KeyFocusProbe.current() as? UIView else { return false }
        return holder.isDescendant(of: page)
    }

    /// UI tests stand one in.
    static func hardwareKeyboardAttached() -> Bool {
        #if DEBUG
        if let standIn = KeyboardStandIn.isAttached {
            if standIn { TestIsolation.note("hardwareKeyboard") }
            return standIn
        }
        #endif
        return GCKeyboard.coalesced != nil
    }

    /// Nothing over the focused page: the one test of whether a key may reach it. A side pane with the whole width,
    /// or over a split's second half, is not counted here.
    var pageIsInSight: Bool {
        !isShowingGallery && !messagesOwnsTheKeys && !isShowingPostViewer && currentTab?.showsPostFrame != true
    }

    /// A web page under Messages that holds the keys gives them to the browser. Only the browser's page: the search
    /// field, one inside Messages and a post's viewer keep them. Messages gone, the page gets them back
    /// (`claimKeyFocusIfFree`).
    func messagesTakesTheKeys() {
        guard let holder = KeyFocusProbe.current() as? UIView,
              sequence(first: holder, next: \.superview).contains(where: { $0 is WKWebView }) else { return }
        if let viewer = messagesUI.viewer.view, holder.isDescendant(of: viewer) { return }
        becomeFirstResponder()
    }

    // MARK: Undo Close Tab

    /// The system's undo brings back exactly that batch.
    func registerUndoClose(_ batch: UUID) {
        guard FixedChoices.undoReopensClosedTab else { return }
        let undo = gestureUI.closeUndo
        undo.removeAllActions()
        undo.registerUndo(withTarget: self) { browser in
            MainActor.assumeIsolated { browser.undoClose(batch) }
        }
        undo.setActionName(String(localized: "Close Tab"))
        claimKeyFocusIfFree()
    }

    /// However it was asked: ⌘Z, the Edit menu, a shake, three fingers.
    @objc func browserUndoWillAct() {
        gestureUI.pageBeforeUndo = .some(currentTab?.id)
    }

    /// If the undo put another page on screen, Messages over the window gives way. Judged by what the undo did, not
    /// by how it was asked.
    @objc func browserUndoDidAct() {
        guard let before = gestureUI.pageBeforeUndo else { return }
        gestureUI.pageBeforeUndo = nil
        if messagesOwnsTheKeys, currentTab?.id != before { givePageItsRoom(for: .outside, cause: .user) }
    }

    /// While a web view holds the keys the system asks the web view's own undo manager (empty outside a form), so no
    /// "Undo Close Tab" would show: the browser offers it, in the system's words.
    override public func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        super.motionEnded(motion, with: event)
        guard motion == .motionShake, UIApplication.shared.applicationSupportsShakeToEdit,
              presentedViewController == nil, !isEditingAddress, !showsPrivateMode else { return }
        let own = gestureUI.closeUndo
        guard let offer = TabUndoOffer.onShake(own: own, focused: KeyFocusProbe.current()?.undoManager) else { return }
        let undoes = offer == .undo
        guard undoes || !isShowingGallery else { return }
        let alert = UIAlertController(
            title: undoes ? own.undoMenuItemTitle : own.redoMenuItemTitle, message: nil, preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        // The system's own word for Redo, in its language.
        let action = undoes ? String(localized: "Undo") : TabUndoOffer.redoWord
        alert.addAction(UIAlertAction(title: action, style: .default) { [weak self] _ in
            guard let own = self?.gestureUI.closeUndo else { return }
            if undoes { own.undo() } else { own.redo() }
        })
        present(alert, animated: true)
    }

    private func undoClose(_ batch: UUID) {
        Signposts.signposter.emitEvent(Signposts.undoCloseTab)
        // In the switcher it acts on the list shown; elsewhere only on closes of the window's profile.
        let profile = galleryListedProfile
        // Another profile's card comes back in the switcher and leaves the screen alone, so it holds in private
        // too.
        if let profile, profile != session.tabs.activeProfile {
            guard galleryReopen(batch: batch) != nil else { return }
            tabsUI.gallery?.hideToast()
            tabsUI.gallery?.reloadTabs(animated: true)
            return
        }
        // Off in private: it would leave private for a regular tab. The system's own undo menu can still ask.
        guard !showsPrivateMode else { return Haptic.nothingThere.play(in: view) }
        if isShowingGallery { dismissGalleryFading() }
        fillingFallback {
            guard !session.tabs.reopenClosed(batch, profile: profile).isEmpty, let tab = session.tabs.selected else {
                // For shake and the three-finger swipe; ⌘Z runs inside `Haptic.withoutFeedback`.
                return Haptic.nothingThere.play(in: view)
            }
            tabsUI.toast.hideOffer()
            endAddressEditing()
            showPicked(tab)
        }
    }
}

/// Finds the first responder with an action sent to it: UIKit has no public getter.
@MainActor
enum KeyFocusProbe {
    fileprivate static var found: UIResponder?

    /// Nil when nothing holds the keys (a window counts as nothing).
    static func current() -> UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(UIResponder.plainReportKeyFocus(_:)), to: nil, from: nil, for: nil)
        defer { found = nil }
        return found is UIWindow ? nil : found
    }
}

extension UIResponder {
    @objc fileprivate func plainReportKeyFocus(_ sender: Any?) {
        KeyFocusProbe.found = self
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
private extension KeyShortcut {
    /// Rather than acting on the page there.
    var asksForAPage: Bool {
        switch self {
        case .newTab, .newPrivateTab, .reopenClosedTab, .undoCloseTab, .redoTabChange, .openLocation, .nextTab,
             .previousTab, .selectTab, .showAllTabs:
            true
        case .closeTab, .closeOtherTabs, .reload, .stop, .reloadFromOrigin, .back, .forward, .find, .findNext,
             .findPrevious, .addFavorite, .readLater, .reader, .zoomIn, .zoomOut, .actualSize, .history, .dismiss:
            false
        }
    }
}
/// The windows whose key hand-off still waits (`passKeysOn`). The app runs them before it dispatches a key
/// (`PlainApplication.sendEvent`): a window's own `sendEvent` is too late.
@MainActor public enum KeyHandoff {
    private static var browsers: [WeakBrowser] = []
    #if DEBUG
    /// `-PlainTestSlowKeyHandoff` (isolated test runs): a UI test can type a key while the hand-off still waits.
    static let debugDelay: TimeInterval? =
        TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainTestSlowKeyHandoff") ? 8 : nil
    #endif

    private struct WeakBrowser { weak var browser: BrowserViewController? }

    #if DEBUG
    /// For `noteKeyHolder` in isolated test runs.
    fileprivate(set) static weak var lastBrowser: BrowserViewController?
    #endif

    static func waiting(_ browser: BrowserViewController) {
        browsers.removeAll { $0.browser == nil || $0.browser === browser }
        browsers.append(WeakBrowser(browser: browser))
        #if DEBUG
        lastBrowser = browser
        #endif
    }

    /// Cheap when none waits.
    public static func settleBeforeKey() {
        #if DEBUG
        defer { noteKeyHolder() }
        #endif
        guard !browsers.isEmpty else { return }
        let waiting = browsers
        browsers = []
        for entry in waiting where entry.browser?.handOffKeys() == true {
            TestIsolation.note("keyHandoffBeforeKey")
        }
    }

    /// Isolated Debug runs: where a key is about to go. The simulator delivers no typed key to a page's own scripts.
    #if DEBUG
    private static func noteKeyHolder() {
        guard TestIsolation.isActive, let browser = lastBrowser,
              let holder = KeyFocusProbe.current() as? UIView else { return }
        let pool = browser.session.pool
        if pool.isHiddenKeyHolder(holder) || holder.window == nil {
            TestIsolation.note("keyToPageLeft")
        } else if let tab = browser.currentTab, let page = pool.webView(for: tab), holder.isDescendant(of: page) {
            TestIsolation.note("keyToPageOnScreen")
        }
    }
    #endif
}

#if DEBUG
/// Isolated test runs only: a hardware keyboard attached whatever GameController says, as XCTest's own keyboard
/// comes and goes around each typed text. `-PlainTestHardwareKeyboard` attaches it from launch on;
/// `-PlainTestKeyboardConnects` when the test posts the Darwin notification `connects`.
@MainActor enum KeyboardStandIn {
    private static let waits = has("-PlainTestKeyboardConnects")
    /// Nil without either argument: the real keyboard counts.
    private(set) static var isAttached: Bool? = has("-PlainTestHardwareKeyboard") ? true : waits ? false : nil
    private static let connects = "com.theabecaster.plain.test.keyboardConnects"

    private static func has(_ argument: String) -> Bool {
        TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains(argument)
    }

    private static var isListening = false

    static func connectsWhenAsked() {
        guard waits, !isListening else { return }
        isListening = true
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in
                Task { @MainActor in
                    let connects = KeyboardStandIn.isAttached != true
                    KeyboardStandIn.isAttached = connects
                    NotificationCenter.default.post(name: connects ? .GCKeyboardDidConnect : .GCKeyboardDidDisconnect, object: nil)
                }
            },
            connects as CFString, nil, .deliverImmediately
        )
    }
}
#endif
#endif
