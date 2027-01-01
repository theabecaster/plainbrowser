#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

// MARK: - Safari's other gestures: history lists, pinch to summarize, Close All, VoiceOver

/// Long presses, the pinch that summarizes, and the bar's gestures as VoiceOver actions. Each follows the rule
/// of the control it stands for.
extension BrowserViewController {
    /// Called once from `viewDidLoad`, after the buttons are built.
    func installGestures() {
        let delegate = PinchToSummarize(browser: self)
        let pinch = UIPinchGestureRecognizer(target: delegate, action: #selector(PinchToSummarize.pinched(_:)))
        pinch.name = "pinch to summarize"
        pinch.delegate = delegate
        // It only watches: WebKit's own pinch zoom gets every touch.
        pinch.cancelsTouchesInView = false
        pinch.delaysTouchesEnded = false
        panes.view.addGestureRecognizer(pinch)
        gestureUI.pinch = pinch
        gestureUI.pinchDelegate = delegate
    }

    /// Each assignment happens only on a change.
    func updateGestureMenus() {
        updateHistoryMenus()
        updatePillAccessibilityActions()
    }

    // MARK: Back and Forward: the history list

    /// Only while the page has history that way: Back to an opener or out of the reader has no list.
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

    /// Nearest first; the pages forward follow in their own section.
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

    /// Built when it opens. Nearest page first, which UIKit puts next to the finger.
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
            tabsUI.swipe.cancel()
            Signposts.signposter.emitEvent(Signposts.historyJump, "\(step.offset)")
            bringPageForwardForItsBar()
            if isShowingReader { closeReader(animated: false) }
            dropLaunchCover(animated: true)
            tab.go(to: step)
        }
        action.accessibilityIdentifier = "history.\(step.offset)"
        return action
    }

    // MARK: Close All Tabs from the tabs button

    /// Acts on the mode and the profile on screen only (private has no profile: every private tab of the window)
    /// and asks first (docs/ui-reference.md, "Confirmations").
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

    /// Asks first when it closes more than one.
    func closeOtherTabsAction(_ rules: ControlRules) -> UIAction? {
        guard let tab = currentTab else { return nil }
        // What the item counts is what it closes (`closeOtherTabs(besides:confirmed:...)`).
        let targets = session.tabs.closeOthersTargets(keeping: tab.id)
        return CloseOthersPrompt.action(count: targets.count, isPrivate: tab.isPrivate) { [weak self, weak tab] in
            guard let tab else { return }
            self?.confirmCloseOtherTabs(tab, targets: targets, source: "menu")
        }
    }

    func confirmCloseOtherTabs(_ tab: Tab, targets: [TabID], source: String) {
        CloseOthersPrompt.confirm(count: targets.count, isPrivate: tab.isPrivate, from: self, source: nil, sourceItem: tabsSlotSourceItem) {
            [weak self, weak tab] in
            guard let self, let tab else { return }
            closeOtherTabs(besides: tab, confirmed: targets, offer: .toast, source: source)
        }
    }

    /// Where the tabs menu's confirmations point from: the tabs slot as it shows.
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

    /// Pinned tabs stay. Reopen and the system's undo bring a regular batch back; private tabs never come back.
    private func closeAllTabs(private isPrivate: Bool) {
        Haptic.close.play(in: view)
        let before = session.tabs.lastClosedBatchID
        galleryCloseAll(private: isPrivate, profile: session.tabs.activeProfile)
        if let batch = session.tabs.lastClosedBatchID, batch != before {
            offerReopen(batch, message: String(localized: "Tabs closed"))
        } else {
            // An earlier offer must not read as this close's undo.
            tabsUI.toast.hideOffer()
        }
        updateButtons()
    }

    // MARK: Pinch in: summarize the page

    /// The page a pinch in would summarize, or nil. Only at the page's smallest zoom, so WebKit's own zoom keeps
    /// every other pinch. In a split, `touches` (in this view) must all be on the focused pane's page.
    func pinchSummaryTarget(touches: [CGPoint]) -> TabID? {
        guard !isEditingAddress, !isShowingGallery, presentedViewController == nil, let tab = currentTab,
              let scroll = pageScrollView, scroll.window != nil,
              scroll.zoomScale <= scroll.minimumZoomScale * 1.01 else { return nil }
        let frame = scroll.convert(scroll.bounds, to: view)
        guard !touches.isEmpty, touches.allSatisfy({ frame.contains($0) }), currentRules().summarizePage else { return nil }
        return tab.id
    }

    func pinchSummarizes(_ tab: TabID) {
        guard currentTab?.id == tab, rules.summarizePage, presentedViewController == nil, !isEditingAddress,
              !isShowingGallery else { return }
        Signposts.signposter.emitEvent(Signposts.summaryPinch)
        summarizePage(from: .pinch)
    }

    // MARK: VoiceOver and Switch Control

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

/// Watches two fingers for the pinch in that summarizes the page. It never takes touches from WebKit, whose own
/// bounce below the smallest zoom is the page shrinking under the fingers. It ticks as the pinch closes past
/// the line and again, lighter, if it opens back, and decides when the fingers lift.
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

/// Looked up once: the list is compared at every refresh of the bar.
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
