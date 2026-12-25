#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine

// MARK: - State rules: describe the state, apply what ControlRules answers

extension BrowserViewController {
    /// The screen's state in the terms of docs/state-rules.md §2. Reads the tab store once per
    /// call (a pass over the open tabs), so hot paths use the cached `rules` instead.
    var chromeState: ChromeState {
        let tabs = session.tabs
        var state = ChromeState()
        state.usesVerticalBar = usesVerticalBar
        state.usesTopBar = chromeOnTop
        state.isNarrowWindow = view.bounds.width > 0 && Double(view.bounds.width) < FixedChoices.phoneBarForwardMinWidth
        state.isEditing = isEditingAddress
        state.hasDownloads = !session.pool.downloads.downloads.isEmpty
        state.sideTabs = duo.layout?.showsSidebar ?? false
        state.canSplit = canSplit
        state.isSplit = isSplit
        state.canShowSidePane = duo.layout?.sidePaneAvailable ?? false
        state.isSidePaneOpen = isSidePaneShown
        state.hasClosed = tabs.canReopenClosedTab
        state.hasArchived = tabs.hasArchivedTabs
        state.offersImport = offersImport
        state.offersMessages = offersMessages
        // Both from the one state (`isMessagesOpen`); which of the two is the layout's to say.
        state.isMessagesInPane = isMessagesOpen && messagesShowsInPane
        state.isMessagesSurfaceOpen = isMessagesSurfaceOpen
        state.usesAssistiveTech = UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
        state.isAIAvailable = session.summaries.isAvailable
        state.queryIsSearch = isEditingAddress && Self.isSearch(pill.textField.text ?? "")
        guard let tab = currentTab else {
            state.others = tabs.otherTabCount(besides: nil) + tabs.otherProfilesTabCount
            // An empty pane beside a private page is in the window's private mode.
            state.isPrivate = showsPrivateMode
            // The last tab's picture stands in until the restored session is in.
            if let hint = launchUI.placeholder { placeholderState(hint, into: &state) }
            return state
        }
        state.hasTab = true
        state.isFallback = tabs.isFallback(tab.id)
        state.isPrivate = tab.isPrivate
        state.hasPage = !tabs.isEmpty(tab.id)
        state.hasCommentThread = hasCommentThread(tab)
        if engineUI.crashedTabs.contains(tab.id) {
            state.condition = .crashed
        } else if tab.isAwaitingResubmit {
            state.condition = .awaitingResubmit
        } else if tab.loadError != nil, !tab.isLoading {
            state.condition = .failed
        } else {
            // A load still waiting to start (`Tab.askedURL`) is loading: Stop drops it.
            state.condition = tab.isLoading || tab.askedURL != nil ? .loading : .loaded
        }
        state.canGoBack = canGoBack
        state.canGoForward = tab.canGoForward
        state.isReaderOpen = isShowingReader
        state.isFindOpen = isFindOpen
        state.isHidingItems = isHidingItems
        // Tabs of other profiles count: the switcher is the way to them.
        state.others = tabs.otherTabCount(besides: tab.id) + tabs.otherProfilesTabCount
        // The list the bar swipe moves through: every tab of the on-screen tab's list.
        let list = tabs.entries(private: tab.isPrivate)
        state.listCount = list.count
        // What the tabs menu's Close All Tabs would close (TabStore.closeAllTabs).
        state.closableInList = tab.isPrivate
            ? list.count : list.count { !(FixedChoices.closeAllKeepsPinnedTabs && $0.isPinned) }
        // What Close Other Tabs would close (`TabStore.otherTabs(closedByCloseOthersOn:)`): the
        // rest of this list, besides the tabs it keeps and pinned tabs. A count over `list`.
        let kept = tabs.store.tabsKept(byCloseOthersOn: tab.id)
        state.closableOthers = list.count {
            !kept.contains($0.id) && !(FixedChoices.closeAllKeepsPinnedTabs && $0.isPinned)
        }
        let neighbours = tabs.neighbours(of: tab.id)
        state.hasPrevious = neighbours.previous != nil
        state.hasNext = neighbours.next != nil
        state.isSwitchingTabs = tabsUI.swipe.isSwitchingTabs
        state.isPostFrame = tab.showsPostFrame
        if let url = pageAddress {
            let scheme = url.scheme?.lowercased()
            // A post frame is Plain's page around an embed: the controls that act on a web page
            // (Reader, Translate, Hide Items, the site's settings) have nothing to act on.
            state.isWebPage = (scheme == "http" || scheme == "https") && !tab.showsPostFrame
            state.isRecordable = LiveAddressBarData.isRecordable(url)
            state.isCookieBannersOff = session.cookieBanners.isOff(for: url, isPrivate: tab.isPrivate)
            state.hiddenItemCount = session.pool.hiddenItemCount(for: tab)
        }
        state.isPDF = tab.isPDF
        state.isForeignLanguage = tab.translationTarget != nil
        if let language = tab.pageLanguage {
            state.isUnreadLanguage = !PageLanguage.isRead(language.maximalIdentifier, preferred: Locale.preferredLanguages)
            state.isSummaryLanguage = session.summaries.supports(language) != false
        }
        state.isTranslated = tab.translation != .original
        state.darkPages = tab.darkPages.page
        if let site = tab.siteKey {
            let choices = tab.pageAppearanceChoices
            state.pageAppearance = choices.appearance(for: site)
            state.pageAppearanceIsOwn = choices.hasOwnChoice(site)
        }
        if let page = session.pool.webView(for: tab) {
            state.isReaderAvailable = session.reader.isAvailable(in: page) == true
        }
        return state
    }

    /// The rules for the state right now (fresh, not the cached `rules`).
    func currentRules() -> ControlRules {
        ControlRules(chromeState)
    }

    /// The address the tab on screen is about: its page, or the one a failed load tried.
    var pageAddress: URL? {
        guard let tab = currentTab else { return launchUI.placeholder?.url }
        if let error = tab.loadError, !tab.isLoading, let tried = error.url { return tried }
        return tab.url
    }

    /// The system find bar shows over the page or the reader.
    var isFindOpen: Bool { findInteraction?.isFindNavigatorVisible == true || findBarLostTheKeys }

    var findInteraction: UIFindInteraction? {
        (engineUI.reader.webView ?? currentTab.flatMap { session.pool.webView(for: $0) })?.findInteraction
    }

    /// The find bar is on screen and the system says it is not: a keyboard that connects as it opens
    /// (one that wakes with Command-F) makes UIKit rebuild the keyboard's area, which holds the bar, and
    /// its field loses the keys. Its own Close does nothing then (iOS 27.2). `watchFindBar` mends it.
    var findBarLostTheKeys: Bool {
        guard let field = engineUI.findField, let window = field.window,
              window.bounds.intersects(field.convert(field.bounds, to: nil)) else { return false }
        return findInteraction?.isFindNavigatorVisible != true
    }

    /// Find is open, or was asked for and is on its way (`watchFindBar`).
    var isFinding: Bool { isFindOpen || engineUI.findWatch != nil }

    /// Applies the rules to the bar: each control shown, dimmed or hidden in place, and the tabs
    /// slot's face. Called whenever the tab on screen or the tab list changes.
    func updateButtons() {
        // Picking ends as Done once its page is no longer the one on screen.
        endHidingItemsIfLeft()
        endAutoFillIfLeft()
        rules = currentRules()
        // The reader follows the page's translation (Translate Page acts on both).
        syncReaderTranslation()
        // The pill names the page's mode (Reader, Translated) where it says Not Secure: Translated
        // once translated text is on screen (the sheet's tile says "Translating…" before).
        pill.setMode(
            reader: rules.state.isReaderOpen, translated: currentTab?.translation == .translated, postView: rules.state.isPostFrame
        )
        // Reload, or Stop while loading, at the pill's trailing end (state rules §3).
        pill.setReload(rules.pillReload)
        // A state that no longer lets the bar hide (a load, an error, VoiceOver) brings it back.
        chromeRulesChanged()
        // Under the gallery the page's own buttons rest; Tabs goes back to the page.
        let onPage = !isShowingGallery
        // The phone bar draws the tabs slot as its grabber, not a button (`applyGrabber`).
        let tabsSlot = rules.tabsButton
        // Beside the Duo's vertical bar, Messages filling the window rests the page's buttons, dim
        // in their places (`ControlRules.barRestsForMessages`).
        let visibility: [PageButton: ControlVisibility] = [
            .back: rules.resting(rules.back),
            .forward: rules.resting(rules.forward),
            .messages: rules.messagesButton,
            .tabs: rules.resting(tabsSlot),
            .newTab: rules.resting(rules.newTab),
            .more: rules.resting(rules.more),
        ]
        let phoneBar = usesSingleRow
        var forwardInBar = ControlVisibility.hidden
        for (kind, rule) in visibility {
            let applied = onPage || kind == .tabs ? rule : (rule.isVisible ? .dimmed : .hidden)
            if kind == .forward, phoneBar {
                // The phone bar places Forward itself, after the others (`placeForward`); a narrow
                // phone's bar has no room for it (Back's long press and the page sheet have it).
                forwardInBar = rules.forwardInPhoneBar ? applied : .hidden
            } else {
                barGate.apply(.buttonVisibility(kind)) { [buttonBar] in buttonBar.setVisibility(applied, for: kind) }
            }
            if applied.isVisible { shownBarItems.insert(kind) } else { shownBarItems.remove(kind) }
            guard let item = barItems[kind] else { continue }
            // Set only when it changes, and never under a press or an open menu (`BarItemGate`).
            barGate.update(.enabled(kind), current: { item.isEnabled }, to: applied.isEnabled) { item.isEnabled = $0 }
        }
        if phoneBar {
            // Not through the bars' gate: the phone bar's Forward has its own wait for the finger
            // (`placeForward`, `barTouches`), and the phone bar must stay as it is.
            placeForward(forwardInBar)
            updateSingleRowPillInsets()
        }
        applyTabsFace()
        applyGrabber(onPage: onPage)
        applySidebarToggle()
        updateGestureMenus()
        updateVerticalBarGround()
        // One New Tab button on screen (principle 8): the sidebar's only while the bar has none.
        duo.sidebar?.setNewTabShown(rules.menuNewTab && !rules.newTab.isVisible)
        if !tabsUI.start.isHidden { applyStartShortcuts() }
        applyToolbarItems()
        updateBarShapeIfNeeded()
        let indicator = onPage ? rules.pageAppearanceIndicator : .hidden
        let menu = indicator == .hidden ? nil : currentTab.flatMap { pageAppearanceMenu(for: $0, source: "indicator") }
        pill.setPageAppearance(indicator, isOwn: rules.state.pageAppearanceIsOwn, menu: menu, animated: true)
        // Site Comments' glyph in the pill, then Messages' glyph beside it, More's dot and the
        // start screen's count.
        pill.setComments(onPage && rules.pillComments)
        // The package glyph beside it, on a carrier's tracking page (`+PagePackage`).
        applyPagePackage(onPage: onPage)
        applyMessagesEntry()
        // Listen's glyph while the voice reads; a tab it read that closed stops it (`+Listen`).
        applyListen()
        // The suggestion gives way to the gallery, the reader, Find and the search field.
        if darkPagesUI.suggestion?.isShowing == true || darkPagesUI.pending != nil,
           isShowingGallery || isShowingReader || isFindOpen || isEditingAddress {
            hideDarkPagesSuggestion()
        }
    }

    /// Forward in the phone bar: it joins Back's capsule only while there is somewhere forward, and
    /// the pill gives it 44 pt. Back, Tabs and More never move. The change is one spring, Forward
    /// fading in as the capsule grows toward the pill, and it waits while a finger is on the bar
    /// (`ControlRules.forwardHeld`), so nothing changes width under a touch.
    private func placeForward(_ rule: ControlVisibility) {
        let isPlaced = buttonBar.button(.forward).isUserInteractionEnabled
        let applied = ControlRules.forwardHeld(rule, isPlaced: isPlaced, fingerOnBar: barTouches.isDown)
        forwardWaitsForLift = applied != rule
        if forwardWaitsForLift { BarLog.record("held") }
        // In step at once: before the first layout, under an animation already running (a
        // rotation, the bar's own reshaping) and while the bar is away (editing, collapsed).
        let moves = applied.isVisible != isPlaced && view.window != nil && UIView.inheritedAnimationDuration == 0
            && !isEditingAddress && !sheetUI.isLaidOutOpen && collapseProgress == 0
        guard moves else {
            buttonBar.setVisibility(applied, for: .forward)
            return
        }
        // Only this change moves: anything else pending lays out first, unanimated.
        view.layoutIfNeeded()
        if applied.isVisible { buttonBar.prepareArrival(of: .forward) }
        BarLog.record(applied.isVisible ? "in" : "out")
        Signposts.signposter.emitEvent(Signposts.barForward, "\(applied.isVisible ? "in" : "out", privacy: .public)")
        Motion.animate(Motion.reflow) {
            self.buttonBar.setVisibility(applied, for: .forward, animatesAlpha: false)
            self.updateSingleRowPillInsets()
            self.view.layoutIfNeeded()
        }
    }

    /// The last finger left the phone bar: a Forward that waited takes its place. After the
    /// touch's own action (a tap on the pill lands where the pill was).
    func barTouchesLifted() {
        guard forwardWaitsForLift else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.forwardWaitsForLift, !self.barTouches.isDown else { return }
            self.updateButtons()
        }
    }

    /// The system's vertical bar (Duo) holds the page buttons only where the bar shows (state
    /// rules: hidden while editing, the gallery has its own). It empties rather than hides, so its
    /// column keeps its width and nothing under it lays out again.
    ///
    /// A button that does not show is not in the bar, and never an item with `isHidden`: an item
    /// unhidden while the bar still draws its first buttons (a link that opens Plain: the bar comes,
    /// Tabs 0.15 s later with the page) kept the system's blue, and so did its neighbour, until the
    /// bar was next filled (iOS 27.2, measured 2026-12-23).
    func applyToolbarItems() {
        // Kept in step in either bar mode, so a switch to the vertical bar finds them right.
        // A card growing into its page brings the page's buttons back with it, not after it.
        let galleryUp = isShowingGallery && tabsUI.galleryTransition?.destination != .page
        let items = rules.barShown && !galleryUp ? PageButton.allCases.filter(shownBarItems.contains).compactMap { barItems[$0] } : []
        barGate.update(.toolbarItems, current: { [weak self] in self?.toolbarItems ?? [] }, to: items) { [weak self] items in
            guard let self else { return }
            // The buttons coming back (editing ended: Return, Cancel, a suggestion picked) are
            // ready at once, never gliding in: a press the moment the page shows lands on a
            // button, not on one still being made (lead ruling, 2026-12-16: b86, b88 lost the
            // tabs menu on the Duo; a rebuild 200 ms into a press took it). Going away still fades.
            let returning = (self.toolbarItems ?? []).isEmpty && !items.isEmpty
            self.setToolbarItems(items, animated: !returning)
        }
    }

    /// The tabs slot's face: always Tabs where it shows; the long press is the tabs menu.
    /// VoiceOver hears how many tabs are open and, with two or more profiles, the window's
    /// profile ("3 tabs, Work"; no badge).
    private func applyTabsFace() {
        let open = rules.state.others + (rules.state.hasTab ? 1 : 0)
        let count = open == 1 ? String(localized: "1 tab") : String(localized: "\(open) tabs")
        let value = shownProfileName.map { "\(count), \($0)" } ?? count
        // Set only when it changes (b88: set again on every update, under the finger too).
        let tabs = buttonBar.button(.tabs)
        barGate.update(.buttonValue(.tabs), current: { tabs.accessibilityValue }, to: value) { tabs.accessibilityValue = $0 }
        if let item = barItems[.tabs] {
            barGate.update(.value(.tabs), current: { item.accessibilityValue }, to: value) { item.accessibilityValue = $0 }
        }
        // The phone bar's grabber stands for Tabs: the address carries the count.
        let onPhoneBar = rules.tabsSlotIsGrabber && rules.tabsSlot == .tabs && usesSingleRow
        pill.tabCountValue = onPhoneBar ? value : nil
    }
}
#endif
