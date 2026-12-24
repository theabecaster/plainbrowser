#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

// MARK: - Safari's other gestures: history lists, pinch to summarize, Close All, VoiceOver

/// The page's history from a long press on Back or Forward, the tabs button's Close All Tabs, the
/// pinch in that summarizes the page (Arc Search's), and the bar's gestures as VoiceOver actions
/// (docs/research/gestures.md). Each follows the rule of the control it stands for.
extension BrowserViewController {
    /// Called once from `viewDidLoad`, after the buttons are built.
    func installGestures() {
        let delegate = PinchToSummarize(browser: self)
        let pinch = UIPinchGestureRecognizer(target: delegate, action: #selector(PinchToSummarize.pinched(_:)))
        pinch.name = "pinch to summarize"
        pinch.delegate = delegate
        // It only watches: WebKit's own pinch zoom gets every touch, as before.
        pinch.cancelsTouchesInView = false
        pinch.delaysTouchesEnded = false
        panes.view.addGestureRecognizer(pinch)
        gestureUI.pinch = pinch
        gestureUI.pinchDelegate = delegate
    }

    /// Applies what changed with the rules: the history menus and the bar's VoiceOver actions.
    /// From `updateButtons`; each assignment happens only on a change.
    func updateGestureMenus() {
        updateHistoryMenus()
        updatePillAccessibilityActions()
    }

    // MARK: Back and Forward: the history list

    /// A long press on Back or Forward lists the pages it can reach, as in Safari. Only while the
    /// page has history that way: Back to an opener or out of the reader has no list.
    private func updateHistoryMenus() {
        let tab = currentTab
        let forward = tab?.canGoForward == true && rules.forward.isEnabled
        // A narrow phone's bar has no Forward: Back's long press lists the pages forward too.
        let forwardInBack = forward && usesSingleRow && !rules.forwardInPhoneBar
        let back = (tab?.canGoBack == true && rules.back.isEnabled) || forwardInBack
        let state = (back: back, forward: forward, forwardInBack: forwardInBack)
        guard state != gestureUI.historyMenus else { return }
        gestureUI.historyMenus = state
        for (kind, hasList) in [(PageButton.back, back), (.forward, forward)] {
            let menu = hasList ? (kind == .forward ? historyMenu(forward: true) : backMenu(withForward: forwardInBack)) : nil
            barGate.apply(.buttonMenu(kind)) { [buttonBar] in buttonBar.button(kind).menu = menu }
            if let item = barItems[kind] { barGate.apply(.menu(kind)) { item.menu = menu } }
        }
    }

    /// Back's long press: the pages back, nearest first; with Forward off the bar, the pages
    /// forward too, in their own section after them, each with Forward's chevron.
    private func backMenu(withForward: Bool) -> UIMenu {
        guard withForward else { return historyMenu(forward: false) }
        return UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                guard let self, let tab = currentTab else { return completion([]) }
                Signposts.signposter.emitEvent(Signposts.historyMenu, "back+forward")
                let back = tab.historySteps(forward: false).map { historyAction($0, in: tab) }
                let forward = tab.historySteps(forward: true).map { step in
                    let action = historyAction(step, in: tab)
                    action.image = UIImage(systemName: "chevron.forward")
                    return action
                }
                completion(back + [UIMenu(title: String(localized: "Forward"), options: .displayInline, children: forward)])
            },
        ])
    }

    /// Built when it opens, from the tab on screen then: nearest page first, which UIKit puts next
    /// to the finger.
    private func historyMenu(forward: Bool) -> UIMenu {
        UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                guard let self, let tab = currentTab else { return completion([]) }
                Signposts.signposter.emitEvent(Signposts.historyMenu, "\(forward ? "forward" : "back", privacy: .public)")
                completion(tab.historySteps(forward: forward).map { historyAction($0, in: tab) })
            },
        ])
    }

    private func historyAction(_ step: HistoryStep, in tab: Tab) -> UIAction {
        let host = step.url.host().map(Self.siteName)
        let title = step.title.isEmpty ? host ?? step.url.absoluteString : step.title
        let action = UIAction(title: title, subtitle: step.title.isEmpty ? nil : host) { [weak self, weak tab] _ in
            guard let self, let tab, tab === currentTab else { return }
            // Jumping in history under the user's action drops any running tab slide and its queue.
            tabsUI.swipe.cancel()
            Signposts.signposter.emitEvent(Signposts.historyJump, "\(step.offset)")
            // Over a chat filling the window the page comes forward first (design lead, 2026-12-18).
            bringPageForwardForItsBar()
            if isShowingReader { closeReader(animated: false) }
            dropLaunchCover(animated: true)
            tab.go(to: step)
        }
        action.accessibilityIdentifier = "history.\(step.offset)"
        return action
    }

    // MARK: Close All Tabs from the tabs button

    /// The tabs menu's Close All, in both modes: "Close All 5 Tabs" on a regular tab, "Close All 3
    /// Private Tabs" on a private one. It acts on the mode and the profile on screen only (owner,
    /// 2026-11-30; private has no profile: every private tab of the window, D10) and asks first,
    /// the same question as the switcher's (owner D8 = A; docs/ui-reference.md, "Confirmations").
    func closeAllTabsAction(_ rules: ControlRules) -> UIAction? {
        let isPrivate = rules.state.isPrivate
        guard isPrivate ? rules.menuCloseAllPrivateTabs : rules.menuCloseAllTabs else { return nil }
        let count = rules.state.closableInList
        let action = UIAction(
            title: CloseAllWording.title(count: count, isPrivate: isPrivate),
            image: UIImage(symbol: isPrivate ? Glyph.leavePrivate.rawValue : "xmark.square"), attributes: .destructive
        ) { [weak self] _ in
            self?.confirmCloseAllTabs(count: count)
        }
        action.accessibilityIdentifier = isPrivate ? "menu.closeAllPrivateTabs" : "menu.closeAllTabs"
        return action
    }

    /// The tabs menu's Close Other Tabs on the tab on screen ("Close 4 Other Tabs"); it asks
    /// first when it closes more than one (`CloseOthersPrompt`, the same question as a card's).
    func closeOtherTabsAction(_ rules: ControlRules) -> UIAction? {
        guard let tab = currentTab else { return nil }
        // What the item counts is what it closes (`closeOtherTabs(besides:confirmed:...)`).
        let targets = session.tabs.closeOthersTargets(keeping: tab.id)
        return CloseOthersPrompt.action(count: targets.count, isPrivate: tab.isPrivate) { [weak self, weak tab] in
            guard let tab else { return }
            self?.confirmCloseOtherTabs(tab, targets: targets, source: "menu")
        }
    }

    /// Close Other Tabs on the tab on screen, from the tabs menu or ⌥⌘W: asks first with more than
    /// one to close, from the tabs button.
    func confirmCloseOtherTabs(_ tab: Tab, targets: [TabID], source: String) {
        CloseOthersPrompt.confirm(count: targets.count, isPrivate: tab.isPrivate, from: self, source: nil, sourceItem: tabsSlotSourceItem) {
            [weak self, weak tab] in
            guard let self, let tab else { return }
            closeOtherTabs(besides: tab, confirmed: targets, offer: .toast, source: source)
        }
    }

    /// Where the tabs menu's confirmations point from: the tabs slot as it shows, the Duo's
    /// vertical bar item, More where the phone bar's grabber stands for Tabs (its hold is the tabs
    /// menu; lead, 2026-12-11), or the bar's Tabs button.
    var tabsSlotSourceItem: any UIPopoverPresentationControllerSourceItem {
        if usesVerticalBar, let item = barItems[.tabs] { return item }
        if rules.tabsSlotIsGrabber, usesSingleRow { return buttonBar.button(.more) }
        return buttonBar.button(.tabs)
    }

    private func confirmCloseAllTabs(count: Int) {
        guard let tab = currentTab, presentedViewController == nil else { return }
        let isPrivate = tab.isPrivate
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        let close = UIAlertAction(title: CloseAllWording.title(count: count, isPrivate: isPrivate), style: .destructive) {
            [weak self] _ in
            self?.closeAllTabs(private: isPrivate)
        }
        close.accessibilityIdentifier = "confirm.closeAllTabs"
        sheet.addAction(close)
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let popover = sheet.popoverPresentationController { popover.sourceItem = tabsSlotSourceItem }
        present(sheet, animated: true)
    }

    /// Closes the on-screen tab's list (pinned tabs stay), then shows what is left: a pinned tab,
    /// else the list's fallback at rest, with no tabs, in the same mode (`galleryCloseAll`).
    /// Reopen and the system's undo bring a regular batch back; private tabs never come back.
    private func closeAllTabs(private isPrivate: Bool) {
        // Once for the batch, on the destructive choice (haptics plan, §4: Close All).
        Haptic.close.play(in: view)
        let before = session.tabs.lastClosedBatchID
        galleryCloseAll(private: isPrivate, profile: session.tabs.activeProfile)
        // Nothing left of the list but its fallback: its start screen with no tabs, at rest, as
        // after the last tab (owner, 2026-12-07).
        if let batch = session.tabs.lastClosedBatchID, batch != before {
            offerReopen(batch, message: String(localized: "Tabs closed"))
        } else {
            // An earlier offer must not read as this close's undo.
            tabsUI.toast.hideOffer()
        }
        updateButtons()
    }

    // MARK: Pinch in: summarize the page

    /// The page a pinch in would summarize, or nil: on every screen (owner, 2026-12-02), wherever
    /// Summarize Page is in the menu, with the page on screen at its smallest zoom so WebKit's own
    /// zoom keeps every other pinch, and nothing over it. In a split, only the focused pane's
    /// page: `touches` (in this view) must all be on it.
    func pinchSummaryTarget(touches: [CGPoint]) -> TabID? {
        guard !isEditingAddress, !isShowingGallery, presentedViewController == nil, let tab = currentTab,
              let scroll = pageScrollView, scroll.window != nil,
              scroll.zoomScale <= scroll.minimumZoomScale * 1.01 else { return nil }
        let frame = scroll.convert(scroll.bounds, to: view)
        guard !touches.isEmpty, touches.allSatisfy({ frame.contains($0) }), currentRules().summarizePage else { return nil }
        return tab.id
    }

    /// The pinch closed past the line and lifted, on the same page it started on.
    func pinchSummarizes(_ tab: TabID) {
        guard currentTab?.id == tab, rules.summarizePage, presentedViewController == nil, !isEditingAddress,
              !isShowingGallery else { return }
        Signposts.signposter.emitEvent(Signposts.summaryPinch)
        summarizePage(from: .pinch)
    }

    // MARK: VoiceOver and Switch Control

    /// The bar's gestures as actions on the pill (swipe for Previous and Next Tab, up for the
    /// overview, past the last tab for New Tab), with the same rules as the gestures.
    private func updatePillAccessibilityActions() {
        let rules = self.rules
        var actions: [PillAction] = []
        if rules.acceptsBarGestures, rules.barSwipeSwitchesTabs {
            if rules.menuPreviousTab.isEnabled { actions.append(.previousTab) }
            if rules.menuNextTab.isEnabled { actions.append(.nextTab) }
            if rules.offersNewTabCard { actions.append(.newTab) }
        }
        if rules.menuShowAllTabs { actions.append(.showAllTabs) }
        let names = actions.map(\.name)
        guard names != (pill.accessibilityCustomActions ?? []).map(\.name) else { return }
        pill.accessibilityCustomActions = actions.map { action in
            UIAccessibilityCustomAction(name: action.name) { [weak self] _ in
                guard let self else { return false }
                switch action {
                case .previousTab:
                    Signposts.signposter.emitEvent(Signposts.pillAccessibilitySwitch, "previous")
                    tabsUI.swipe.switchTab(side: -1)
                case .nextTab:
                    Signposts.signposter.emitEvent(Signposts.pillAccessibilitySwitch, "next")
                    tabsUI.swipe.switchTab(side: 1)
                case .newTab: openNewTab(private: showsPrivateMode)
                case .showAllTabs: presentGallery(source: "accessibility")
                }
                return true
            }
        }
    }

    /// The two-finger scrub (VoiceOver's Escape) closes the search field or the overview.
    override public func accessibilityPerformEscape() -> Bool {
        if isEditingAddress {
            dismissSearchSheet(.escape)
            return true
        }
        if isShowingGallery {
            tabsButtonTapped()
            return true
        }
        return false
    }
}

/// Watches two fingers on the page for the pinch in that summarizes it. It never takes touches
/// from WebKit: it recognizes alongside every other gesture, and WebKit's own bounce below the
/// smallest zoom is the page shrinking under the fingers. It ticks when the pinch closes past
/// the line (armed) and again, lighter, if it opens back (disarmed), and decides when the
/// fingers lift. Per frame it compares one number; it begins only at the smallest zoom, so a
/// pinch that starts zoomed in stays WebKit's zoom all the way through.
final class PinchToSummarize: NSObject, UIGestureRecognizerDelegate {
    private weak var browser: BrowserViewController?
    /// The page the pinch began on: it summarizes only that one.
    private var target: TabID?
    private var armed = false

    init(browser: BrowserViewController) {
        self.browser = browser
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let browser else { return false }
        let touches = (0..<gestureRecognizer.numberOfTouches).map { gestureRecognizer.location(ofTouch: $0, in: browser.view) }
        target = browser.pinchSummaryTarget(touches: touches)
        armed = false
        return target != nil
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }

    @objc func pinched(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .changed:
            if !armed, pinch.scale < CGFloat(FixedChoices.pagePinchArmScale) {
                armed = true
                Haptic.threshold.play(in: pinch.view)
            } else if armed, pinch.scale > CGFloat(FixedChoices.pagePinchDisarmScale) {
                armed = false
                Haptic.selection.play(in: pinch.view)
            }
        case .ended:
            defer { target = nil; armed = false }
            guard armed, let target else { return }
            browser?.pinchSummarizes(target)
        case .cancelled, .failed:
            target = nil
            armed = false
        default:
            break
        }
    }
}
#endif

/// The pill's VoiceOver actions. Their names are looked up once: the list is compared at every
/// refresh of the bar.
private enum PillAction {
    case previousTab, nextTab, newTab, showAllTabs

    var name: String {
        switch self {
        case .previousTab: Self.previousName
        case .nextTab: Self.nextName
        case .newTab: Self.newName
        case .showAllTabs: Self.showAllName
        }
    }

    private static let previousName = String(localized: "Previous Tab")
    private static let nextName = String(localized: "Next Tab")
    private static let newName = String(localized: "New Tab")
    private static let showAllName = String(localized: "Show All Tabs")
}
