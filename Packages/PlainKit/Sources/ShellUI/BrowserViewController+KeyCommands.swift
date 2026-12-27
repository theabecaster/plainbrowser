#if canImport(UIKit)
import BrowserCore
import DesignSystem
import GameController
import PerfSignposts
import UIKit
import WebEngine
import WebKit

// MARK: - Keyboard shortcuts and the system's undo

/// What the keys and the system's undo need in one window: one stored property on
/// `BrowserViewController`.
final class GestureUIState {
    /// The system's undo for a hand close ("Undo Close Tab": shake, three-finger swipe, ⌘Z). One
    /// step, the last close, as the Reopen toast (`FixedChoices.undoReopensClosedTab`).
    let closeUndo: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 1
        return manager
    }()
    /// The pinch in on a page that summarizes it (`+Gestures`).
    var pinch: UIPinchGestureRecognizer?
    var pinchDelegate: PinchToSummarize?
    /// The Back and Forward menus as last applied, so a pass changes them only when they change.
    var historyMenus: (back: Bool, forward: Bool, forwardInBack: Bool) = (false, false, false)
    /// While an undo or redo runs: the page that was on screen before it (`browserUndoDidAct`).
    var pageBeforeUndo: UUID??
    /// A tab switch's key hand-off waits for its turn (`passKeysOn`).
    var keyHandOffPending = false
    /// A claim of the keys waits for an open menu to go (`claimKeyFocusIfFree`).
    var keyClaimWaitsForMenu = false
    /// The page that held the keys when that switch took it off screen.
    weak var keyHandOffFrom: UIView?
}

/// The UIKit side of the shortcut table (BrowserCore `KeyShortcut`).
enum ShortcutCommands {
    /// Built once: one listed command per shortcut, the other keys of each hidden from the ⌘
    /// overlay so it reads one line per action.
    /// The search sheet's keys (`searchKeyCommands`) own ⌘L always, and Escape while it is open.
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
            // A page's own keys (a web app's ⌘L or ⌘F) never shadow the browser's, as in Safari;
            // Escape included: the field would swallow it otherwise. Validation still hands every
            // key the browser has no use for right now back to the page (fullscreen video, a web
            // app's dialog), as `canPerformAction` says no.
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
    /// Safari's shortcuts, with the search sheet's own (⌘L, and Escape and ⌘. while it is open:
    /// `searchKeyCommands`), so each key has one command.
    override public var keyCommands: [UIKeyCommand]? {
        let own = isEditingAddress ? ShortcutCommands.whileEditing
            : isShowingGallery ? ShortcutCommands.overSwitcher : ShortcutCommands.browsing
        return own + (searchKeyCommands ?? [])
    }

    /// The browser can hold the keys when nothing else does (`claimKeyFocusIfFree`), so a shortcut
    /// and the system's undo reach it after a tab closes or the field goes away.
    override public var canBecomeFirstResponder: Bool { true }

    /// The system's undo asks the responder chain: the field and a page's form keep their own
    /// (typing is undone there), everything else gets the last tab close. A text field of Plain's
    /// (the search field, the side pane's Find) asks up the chain too, so while one is typing it
    /// gets the window's manager: its typing never lands in, or pushes out, the close.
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
        // The side pane's keys, also in the menu bar (`BrowserCommands`): only while they are on.
        if action == #selector(sidePaneKeyToggle) || action == #selector(sidePaneKeyWider)
            || action == #selector(sidePaneKeyNarrower) {
            return sidePaneKeyCommands().contains { $0.action == action }
        }
        return super.canPerformAction(action, withSender: sender)
    }

    /// The tab list ⌘1 to ⌘9 pick from: the on-screen tab's own list, every tab of it.
    private var shortcutTabList: [TabID] {
        guard let tab = currentTab else { return [] }
        return session.tabs.entries(private: tab.isPrivate).map(\.id)
    }

    /// The rule for `shortcut` now. A sheet over the browser owns the keys; over the gallery only
    /// opening a tab, the overview key and Escape (back to the page) act.
    func allowsShortcut(_ shortcut: KeyShortcut) -> Bool {
        guard presentedViewController == nil else { return false }
        // Messages over the window (its full-window surface) owns the keys the page's controls
        // would take, as a sheet does: a key never acts on a page out of sight. A key that asks
        // for a page or the tabs is a page asked for: Messages gives way to it (`perform`;
        // second round 11: ⌘2 changed the tab under Messages).
        // The switcher over Messages (`presentGallery`) has the keys, as over a page.
        if messagesOwnsTheKeys, !isShowingGallery, !shortcut.asksForAPage { return false }
        if isShowingGallery {
            switch shortcut {
            case .newTab, .newPrivateTab, .showAllTabs, .dismiss: return true
            // Over the switcher ⌘F searches its tabs (Search Tabs), where More offers it.
            case .find: return tabsUI.gallery?.canSearchTabs == true
            default: return false
            }
        }
        // Escape brings the bars back; without them it is the page's.
        if shortcut == .dismiss, framelessUI.isOn { return true }
        // Rarely one to redo: the rules are not read for it.
        if shortcut == .redoTabChange, !gestureUI.closeUndo.canRedo { return false }
        let rules = currentRules()
        switch shortcut {
        case .undoCloseTab:
            // Only with a close to undo, and never over a page's form that has typing of its own
            // to undo (the web view's undo manager comes first there).
            guard rules.allows(shortcut), gestureUI.closeUndo.canUndo else { return false }
            let focused = KeyFocusProbe.current()?.undoManager
            return focused == nil || focused === gestureUI.closeUndo || focused?.canUndo != true
        case .redoTabChange:
            guard rules.allows(shortcut) else { return false }
            return TabUndoOffer.redoes(own: gestureUI.closeUndo, focused: KeyFocusProbe.current()?.undoManager)
        case .findNext, .findPrevious:
            // The find bar's matches, or the side pane's Find list beside the page.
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
        // Keys play no haptic (docs/ui-reference.md, "Haptics": a keyboard means a desk or stand).
        Haptic.withoutFeedback { perform(shortcut) }
    }

    /// Does what the control the shortcut stands for does, through the same path.
    func perform(_ shortcut: KeyShortcut) {
        if shortcut == .newPrivateTab, unlocksFirst(then: { [weak self] in
            Haptic.withoutFeedback { self?.perform(shortcut) }
        }) { return }
        // ⌘Z and ⇧⌘Z give way only if they bring a page (`browserUndoDidAct`).
        // Show All Tabs opens the switcher over Messages and comes back to it, as Tabs does
        // (design lead, 2026-12-18); under the switcher a tab it opens gives the page its room.
        if messagesOwnsTheKeys, !isShowingGallery, shortcut.asksForAPage, shortcut != .undoCloseTab,
           shortcut != .redoTabChange, shortcut != .showAllTabs {
            givePageItsRoom(for: .outside, cause: .user)
        }
        switch shortcut {
        case .newTab, .newPrivateTab:
            if isShowingGallery, let shown = tabsUI.galleryTabs {
                // The list the overview shows, as its own +: its privacy and its profile.
                let isPrivate = shortcut == .newPrivateTab || shown.isShowingPrivateTabs
                _ = galleryNewTab(private: isPrivate, profile: shown.shownProfile)
            } else {
                // The window's mode, as the bar's "+": ⌘T in a private tab stays private, and so
                // does ⌘T in an empty pane beside a private page (that pane is private).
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
                // The pill's own door, straight to the field even from a collapsed bar.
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
            saveForLater(tab, url: url)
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
            // Escape closes what is open first.
            if framelessUI.isOn { return isFinding ? closeFind() : endFrameless(.escape) }
            // The open search sheet's Escape is its own (`searchKeyCommands`); here the overview.
            if isShowingGallery { tabsButtonTapped() }
            if isHidingItems { endHidingItems(keep: false) }
        }
    }

    // MARK: Key focus

    /// Gives the keys a home when nothing holds them: the page (so Space, the arrows and ⌘↑ ⌘↓
    /// scroll it, which WebKit does itself) while a hardware keyboard is attached, else the
    /// browser (so the system's undo finds the last close). Never takes them from a field, a
    /// page's form or a sheet. Runs on the next turn, after UIKit has settled who has them.
    /// The browser holding them counts as free: it is only their home while no page can have
    /// them (Messages, a post's viewer or the switcher over the page took them). Each of those
    /// gives them back by coming here when it goes, whichever way it goes (Codex r65, second
    /// round 24: a viewer closed by a tab switch or Open as Tab left them on the browser).
    /// Never the page while Messages owns the keys or a post's viewer covers it: a key would act
    /// on a page out of sight (second round 23: Space scrolled the page under a widened viewer),
    /// nor while Post View shows over it (second round 25: its page stays attached under the
    /// post); the browser keeps them then.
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
                // UI tests read it: a page got the keys by a claim (GestureTests).
                TestIsolation.note("keysClaimedByPage")
                #if DEBUG
                KeyHandoff.lastBrowser = self
                #endif
                return
            }
            // A menu still up (a sidebar row's, as its tab is dropped to make a split) lets neither
            // take the keys, and once it goes nothing holds them: asked again then.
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

    /// A hardware keyboard connected while a page was already open: the page takes the keys the
    /// browser held for want of one, by the same claim and its same limits.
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
            // A field with the focus has somebody typing now.
            self?.checkFrameless()
            // UI tests read it: the claim above, on the next turn, has run.
            DispatchQueue.main.async { TestIsolation.note("keyboardConnected") }
        }
    }

    /// A field with the focus and no keyboard at all has nobody typing: the page may be alone again.
    @objc nonisolated private func hardwareKeyboardDisconnected() {
        DispatchQueue.main.async { [weak self] in self?.checkFrameless() }
    }

    /// A tab switch took off screen the page that held the keys, still holding them, hidden
    /// (`WebViewPool.detach(_:keepingKeys:)`). Passing the keys on costs WebKit and UIKit about
    /// 45 ms of the main thread on the simulator whichever way it is done, so it waits until the
    /// switch is over (`handOffKeys`, the next turn), out of the swipe's hand-off. Meanwhile no key
    /// can reach the page that left: `KeyHandoff.settleBeforeKey`, from the app's `sendEvent`
    /// before UIKit picks a key's responder, runs the hand-off first. When the switch opens the
    /// field next (New Tab), the field takes the keys from the page at once and the caller lets
    /// the old page go (perf pass 2026-12-18).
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

    /// The hand-off `passKeysOn` put off. The keys still where the switch left them (on a page
    /// that left, hidden or back beside as the other pane, on the browser, or nowhere): the page
    /// on screen takes them where the claim would give it them, else the browser, at once. Keys
    /// that found another holder meanwhile (a field, a sheet, the page on screen) stay. Then the
    /// hidden page leaves the window. Returns whether a hand-off was waiting.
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

    /// `tab`'s page (its web view) holds the keys now.
    func pageHoldsTheKeys(_ tab: Tab) -> Bool {
        guard let page = session.pool.webView(for: tab), let holder = KeyFocusProbe.current() as? UIView else { return false }
        return holder.isDescendant(of: page)
    }

    /// A hardware keyboard is attached (GameController's, read only here). UI tests stand one in.
    static func hardwareKeyboardAttached() -> Bool {
        #if DEBUG
        if let standIn = KeyboardStandIn.isAttached {
            // The test fails without it (GestureTests), rather than take a missing keyboard for a
            // wrong hand-off.
            if standIn { TestIsolation.note("hardwareKeyboard") }
            return standIn
        }
        #endif
        return GCKeyboard.coalesced != nil
    }

    /// Nothing over the focused page: the one test of whether a key may reach it
    /// (`claimKeyFocusIfFree`). Over it can be the switcher, Messages (its surface, Back's zoom
    /// into a chat), a post's viewer, or Post View (the post over the page it was tapped on,
    /// which stays attached). The side pane with the whole width, or over a split's second
    /// half, keeps the page out of sight by the state rules' design: that case belongs to the
    /// "Show the page" follow-up (docs/feedback.md), not here.
    var pageIsInSight: Bool {
        !isShowingGallery && !messagesOwnsTheKeys && !isShowingPostViewer && currentTab?.showsPostFrame != true
    }

    /// Messages has taken the window (its full-window surface, or Back's zoom into a chat), or a
    /// post's viewer the page area: a web page under it that holds the keys (the page, its Reader) gives them to the browser,
    /// so a key never acts on a page out of sight (Codex r61: Return on a page's focused link
    /// opened it under Messages). Only the browser's page: a field asked for meanwhile (⌘L
    /// during Back's zoom, second round 22), one inside Messages and a post's viewer, which
    /// stays on screen with Messages (its form, second round 23), keep them. Messages gone,
    /// the page gets them back (`claimKeyFocusIfFree`).
    func messagesTakesTheKeys() {
        guard let holder = KeyFocusProbe.current() as? UIView,
              sequence(first: holder, next: \.superview).contains(where: { $0 is WKWebView }) else { return }
        if let viewer = messagesUI.viewer.view, holder.isDescendant(of: viewer) { return }
        becomeFirstResponder()
    }

    // MARK: Undo Close Tab

    /// A hand close that made a batch: the system's undo brings exactly that batch back, as the
    /// Reopen toast does.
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

    /// The window's undo manager is about to undo or redo (a tab's close, a split's change),
    /// however it was asked: ⌘Z (`perform`), the Edit menu, a shake, three fingers. The page on
    /// screen now is noted, to tell afterwards what the undo did (`browserUndoDidAct`).
    @objc func browserUndoWillAct() {
        gestureUI.pageBeforeUndo = .some(currentTab?.id)
    }

    /// The undo is done. If it put another page on screen, that page is a page asked for, so
    /// Messages over the window gives way, as it does for a key that asks for a page. Judged by
    /// what the undo did, not by the way it was asked: the keys' gate alone let a shake's Undo
    /// Close Tab reopen the tab under Messages (second round 21), and an undo that brings
    /// nothing here (private, another profile's close, a card back in the switcher's other
    /// list) leaves Messages where it is (Codex r61).
    @objc func browserUndoDidAct() {
        guard let before = gestureUI.pageBeforeUndo else { return }
        gestureUI.pageBeforeUndo = nil
        if messagesOwnsTheKeys, currentTab?.id != before { givePageItsRoom(for: .outside, cause: .user) }
    }

    /// A shake while a web view holds the keys: its own undo manager (empty outside a form) is
    /// the one the system asks, so no "Undo Close Tab" would show. The browser offers it then,
    /// in the system's words; after an undone split change, its redo.
    override public func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        super.motionEnded(motion, with: event)
        guard motion == .motionShake, UIApplication.shared.applicationSupportsShakeToEdit,
              presentedViewController == nil, !isEditingAddress, !showsPrivateMode else { return }
        let own = gestureUI.closeUndo
        guard let offer = TabUndoOffer.onShake(own: own, focused: KeyFocusProbe.current()?.undoManager) else { return }
        let undoes = offer == .undo
        // A split's redo acts on the pages, out of sight under the switcher, as ⇧⌘Z there.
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
        // In the switcher it acts on the list shown; elsewhere only a close of the window's
        // profile comes back (F14 of the tab model): another's stays in its Reopen Closed Tab.
        let profile = galleryListedProfile
        // Another profile's list in the switcher (shake, the system's undo): its card comes back
        // there, unseen, as its Reopen toast does, and the switcher stays (owner, 2026-12-01). It
        // leaves the screen alone, so it holds in private too.
        if let profile, profile != session.tabs.activeProfile {
            guard galleryReopen(batch: batch) != nil else { return }
            tabsUI.gallery?.hideToast()
            tabsUI.gallery?.reloadTabs(animated: true)
            return
        }
        // Tab undo is off in private: it would leave private for a regular tab
        // (`ControlRules.offersTabUndo`). The system's own undo menu can still ask.
        guard !showsPrivateMode else { return Haptic.nothingThere.play(in: view) }
        if isShowingGallery { dismissGalleryFading() }
        fillingFallback {
            guard !session.tabs.reopenClosed(batch, profile: profile).isEmpty, let tab = session.tabs.selected else {
                // The bump is for shake and the three-finger swipe; ⌘Z runs inside
                // `Haptic.withoutFeedback` and stays silent.
                return Haptic.nothingThere.play(in: view)
            }
            tabsUI.toast.hideOffer()
            endAddressEditing()
            showPicked(tab)
        }
    }
}

/// Finds the first responder, if any, with an action sent to it (UIKit has no public getter).
@MainActor
enum KeyFocusProbe {
    fileprivate static var found: UIResponder?

    /// The first responder, or nil when nothing holds the keys (a window counts as nothing).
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
    /// The key brings a page or the tabs to the screen (rather than acting on the page there).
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
/// The windows whose key hand-off still waits (`BrowserViewController.passKeysOn`). The app runs
/// them before it dispatches a key (`PlainApplication.sendEvent`): UIKit picks the key's responder
/// as it dispatches, too late for a window's own `sendEvent`.
@MainActor public enum KeyHandoff {
    private static var browsers: [WeakBrowser] = []
    #if DEBUG
    /// Isolated test runs only (`-PlainTestSlowKeyHandoff`): the hand-off waits this long, so a UI
    /// test can type a key while it still waits.
    static let debugDelay: TimeInterval? =
        TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainTestSlowKeyHandoff") ? 8 : nil
    #endif

    private struct WeakBrowser { weak var browser: BrowserViewController? }

    #if DEBUG
    /// The window whose switch last passed a page's keys on, or whose page last claimed them: isolated
    /// test runs say where each key goes from there (`noteKeyHolder`).
    fileprivate(set) static weak var lastBrowser: BrowserViewController?
    #endif

    static func waiting(_ browser: BrowserViewController) {
        browsers.removeAll { $0.browser == nil || $0.browser === browser }
        browsers.append(WeakBrowser(browser: browser))
        #if DEBUG
        lastBrowser = browser
        #endif
    }

    /// Runs every waiting hand-off now. Cheap when none waits.
    public static func settleBeforeKey() {
        #if DEBUG
        defer { noteKeyHolder() }
        #endif
        guard !browsers.isEmpty else { return }
        let waiting = browsers
        browsers = []
        for entry in waiting where entry.browser?.handOffKeys() == true {
            // UI tests read it: the key itself ran the hand-off (GestureTests).
            TestIsolation.note("keyHandoffBeforeKey")
        }
    }

    /// Isolated Debug runs: where a key is about to go, as UIKit dispatches it after this (the
    /// page on screen, or a page a switch took off screen). The simulator delivers no typed key
    /// to a page's own scripts, so the UI tests read this instead (GestureTests).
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
/// Isolated test runs only: a hardware keyboard that is attached whatever GameController says.
/// XCTest's own keyboard comes and goes around each typed text, so the app often sees none at the
/// moment a test needs one. `-PlainTestHardwareKeyboard` attaches it from launch on;
/// `-PlainTestKeyboardConnects` when the test posts the Darwin notification `connects`, and until
/// then none is attached.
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
                    // The next one takes it away again.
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
