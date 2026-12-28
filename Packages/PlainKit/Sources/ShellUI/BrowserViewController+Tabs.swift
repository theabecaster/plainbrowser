#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import os
import PerfSignposts
import Storage
import TabGalleryUI
import UIKit
import WebEngine

// MARK: - Tabs: the tabs button, its menu, bar swipe hand-offs, archive, link menu

extension BrowserViewController {
    /// The bar's gestures (swipe between tabs, swipe up to the gallery) apply: the bar is expanded
    /// and nothing covers it.
    var acceptsBarGestures: Bool { !isChromeCollapsed && isBarFree }

    /// Nothing covers the bar, collapsed or not.
    var isBarFree: Bool {
        // Not while the search sheet still holds the pill (the last frames of its close).
        !isEditingAddress && !sheetUI.isLaidOutOpen && !isShowingGallery && presentedViewController == nil
            && currentRules().acceptsBarGestures
    }

    /// The tabs slot (docs/state-rules.md §3): the gallery whenever it has a card, one page tab
    /// included, as the swipe up. Pressed while the gallery is up, it goes back to the page.
    func tabsButtonTapped() {
        // With side tabs, the button shows and hides the sidebar; the gallery stays in the menu.
        if !isShowingGallery, toggleSidebar() { return }
        if isShowingGallery {
            // Over a Full Width pane the switcher goes back to what it covered (`presentGallery`).
            if tabsUI.gallery?.leavesToWhatItCovered == true { return leaveGalleryWithoutChoice() }
            if let id = currentTab?.id, tabsUI.galleryTabs?.isShowingPrivateTabs == currentTab?.isPrivate {
                galleryOpenTab(id, picked: false)
            } else {
                leaveGalleryWithoutChoice()
            }
            return
        }
        switch currentRules().tabsSlot {
        case .tabs:
            if presentGallery(source: "button") != nil || isShowingGallery { tabsUI.tip.galleryOpenedByTap() }
        case .hidden: Haptic.nothingThere.play()
        }
    }

    private static let tabsMenuIdentifier = UIMenu.Identifier("dev.abrahamgonzalez.plainbrowser.tabs")

    /// The tabs button's menu (a long press), built when it opens. Every bar gesture has its item
    /// here, and the item names the gesture (docs/ui-reference.md).
    func tabsMenu() -> UIMenu {
        UIMenu(identifier: Self.tabsMenuIdentifier, children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                completion(self?.tabsMenuElements() ?? [])
            },
        ])
    }

    /// A tab switch started or the slide and its queue finished: refresh cached rules, controls,
    /// and every tabs menu holder (button bar, vertical toolbar, sidebar) so Previous/Next Tab
    /// agree with the keyboard shortcuts.
    func tabSwitchStateDidChange() {
        updateButtons()
        refreshTabsMenu(.buttonMenu(.tabs), interactions: [buttonBar.button(.tabs).contextMenuInteraction].compactMap { $0 }) { [weak self] in
            guard let self else { return }
            buttonBar.button(.tabs).menu = tabsMenu()
        }
        // The phone bar: More's hold is the tabs menu where the grabber stands for Tabs.
        let more = buttonBar.button(.more)
        if more.menu != nil {
            var visible = false
            more.contextMenuInteraction?.updateVisibleMenu { menu in
                guard menu.identifier == Self.tabsMenuIdentifier else { return menu }
                visible = true
                return menu.replacingChildren(tabsMenuElements(recordingOpen: false))
            }
            if !visible { applyMoreMenu(refresh: true) }
        }
        refreshTabsMenu(.menu(.tabs), interactions: Self.contextMenuInteractions(in: navigationController?.toolbar)) { [weak self] in
            guard let self else { return }
            barItems[.tabs]?.menu = tabsMenu()
        }
        if let sidebar = duo.sidebar {
            refreshTabsMenu(.sidebarMenu, interactions: [sidebar.allTabsMenuInteraction].compactMap { $0 }) { [weak self] in
                guard let self else { return }
                sidebar.allTabsMenu = tabsMenu()
            }
        }
        #if DEBUG
        onMenusRefreshedForTests?()
        #endif
    }

    /// Updates a visible tabs menu in place on `interactions`; when none of them is showing the
    /// tabs menu, runs `reassign` so the next opening builds a fresh menu.
    private func refreshTabsMenu(_ key: BarItemGate.Key, interactions: [UIContextMenuInteraction], reassign: @escaping () -> Void) {
        var visible = false
        for interaction in interactions {
            interaction.updateVisibleMenu { menu in
                guard menu.identifier == Self.tabsMenuIdentifier else { return menu }
                visible = true
                return menu.replacingChildren(tabsMenuElements(recordingOpen: false))
            }
        }
        // Never under a press or an open menu (`BarItemGate`): the menu is built when it opens, so
        // a held reassignment loses nothing.
        if !visible { barGate.apply(key, reassign) }
    }

    /// Context menu interactions in `view`'s subtree (used for the system vertical toolbar, whose
    /// `UIBarButtonItem` owns its button view internally).
    private static func contextMenuInteractions(in view: UIView?) -> [UIContextMenuInteraction] {
        guard let view else { return [] }
        var found = view.interactions.compactMap { $0 as? UIContextMenuInteraction }
        for subview in view.subviews {
            found += contextMenuInteractions(in: subview)
        }
        return found
    }

    /// The tabs menu, item by item from `ControlRules` (docs/state-rules.md §5).
    func tabsMenuElements(recordingOpen: Bool = true) -> [UIMenuElement] {
        if recordingOpen { TabsMenuTip.menuOpened() }
        let rules = currentRules()
        if recordingOpen, rules.menuNewPrivateTab || showsPrivateMode { modeFillUI.haptics.prepare(in: view) }
        var opening: [UIMenuElement] = []
        if rules.menuNewTab {
            let newTab = UIAction(title: String(localized: "New Tab"), image: UIImage(systemName: "plus")) { [weak self] _ in
                self?.openNewTab(private: false)
            }
            newTab.accessibilityIdentifier = "menu.newTab"
            opening.append(newTab)
        }
        if rules.menuNewPrivateTab {
            let newPrivate = UIAction(title: String(localized: "New Private Tab"), image: UIImage(glyph: .privateBrowsing)) { [weak self] _ in
                self?.openNewTab(private: true)
            }
            newPrivate.accessibilityIdentifier = "menu.newPrivateTab"
            opening.append(newPrivate)
        }
        var moves: [UIMenuElement] = []
        if rules.menuPreviousTab.isVisible {
            let previous = UIAction(
                title: String(localized: "Previous Tab"), subtitle: String(localized: "Or swipe the bar right"), image: UIImage(systemName: "chevron.backward.square"),
                attributes: rules.menuPreviousTab.isEnabled ? [] : .disabled
            ) { [weak self] _ in
                Signposts.signposter.emitEvent(Signposts.tabsMenuSwitch, "previous")
                self?.tabsUI.swipe.switchTab(side: -1)
            }
            previous.accessibilityIdentifier = "menu.previousTab"
            moves.append(previous)
        }
        if rules.menuNextTab.isVisible {
            let next = UIAction(
                title: String(localized: "Next Tab"), subtitle: String(localized: "Or swipe the bar left"), image: UIImage(systemName: "chevron.forward.square"),
                attributes: rules.menuNextTab.isEnabled ? [] : .disabled
            ) { [weak self] _ in
                Signposts.signposter.emitEvent(Signposts.tabsMenuSwitch, "next")
                self?.tabsUI.swipe.switchTab(side: 1)
            }
            next.accessibilityIdentifier = "menu.nextTab"
            moves.append(next)
        }
        if rules.menuShowAllTabs {
            let all = UIAction(
                title: String(localized: "Show All Tabs"), subtitle: String(localized: "Or swipe up on the bar"), image: UIImage(systemName: "square.grid.2x2")
            ) { [weak self] _ in self?.presentGallery(source: "menu") }
            all.accessibilityIdentifier = "menu.allTabs"
            moves.append(all)
        }
        var later: [UIMenuElement] = []
        if rules.menuReopenClosedTab { later.append(reopenClosedTabAction()) }
        if rules.menuArchivedTabs { later.append(archivedTabsAction()) }
        // New Window and the app's other windows, where windows exist (`+Windows`).
        let windows = windowMenuItems()
        var sections = [opening, moves, windows, later].filter { !$0.isEmpty }.map {
            UIMenu(options: .displayInline, children: $0) as UIMenuElement
        }
        // Tabs on the user's other devices (iCloud sync), its own titled section when any.
        sections.append(otherDevicesMenuElement())
        var closes: [UIMenuElement] = []
        if rules.menuCloseTab, let tab = currentTab {
            let close = UIAction(title: String(localized: "Close Tab"), image: UIImage(systemName: "xmark"), attributes: .destructive) { [weak self] _ in
                Motion.afterDebugCloseDelay { [weak self] in self?.closeTab(tab, offer: .toast) }
            }
            close.accessibilityIdentifier = "menu.closeTab"
            closes.append(close)
        }
        // Close Other Tabs between them, as in Safari's tab menus: the rest of this list.
        if rules.menuCloseOtherTabs, let others = closeOtherTabsAction(rules) { closes.append(others) }
        // Safari's tabs button holds Close All too, under Close Tab, in both modes (`+Gestures`).
        if let closeAll = closeAllTabsAction(rules) { closes.append(closeAll) }
        if !closes.isEmpty { sections.append(UIMenu(options: .displayInline, children: closes)) }
        return sections
    }

    /// Leave Private, in the page sheet on every private tab, a page too (owner D2 = B): an empty
    /// regular tab shows with its field (the regular fallback when it is the tab seen last), an
    /// empty private tab left goes with no trace, a private page stays in its list. New Private
    /// Tab, Reopen Closed Tab and Archived Tabs live with the tabs they act on: the switcher, the
    /// tabs menu and the start screen (docs/decisions.md, "The page sheet, simplified").
    func leavePrivateAction() -> UIAction {
        // The sheet with it opens now.
        modeFillUI.haptics.prepare(in: view)
        let action = UIAction(title: String(localized: "Leave Private"), image: UIImage(glyph: .leavePrivate)) { [weak self] _ in
            self?.leavePrivate()
        }
        action.accessibilityIdentifier = "more.leavePrivate"
        return action
    }

    /// New Tab, first among the page sheet's places, where the bar has no "+" (the phone bar,
    /// `ControlRules.moreNewTab`): a tab of the kind on screen, as the bar's "+" opens on the Duo.
    func newTabItemForMore(_ rules: ControlRules) -> [UIAction] {
        guard rules.moreNewTab else { return [] }
        let newTab = UIAction(title: String(localized: "New Tab"), image: UIImage(systemName: "plus")) { [weak self] _ in
            guard let self else { return }
            Signposts.signposter.emitEvent(Signposts.barNewTab, "sheet")
            self.openNewTab(private: self.showsPrivateMode)
        }
        newTab.accessibilityIdentifier = "more.newTab"
        return [newTab]
    }

    /// Show All Tabs beside New Tab in the page sheet, where the tabs slot is the phone bar's
    /// grabber (`ControlRules.moreShowAllTabs`): the way to the switcher that needs neither the
    /// swipe nor the grabber's band (lead, 2026-12-11). The tabs menu's words.
    func showAllTabsItemForMore(_ rules: ControlRules) -> [UIAction] {
        guard rules.moreShowAllTabs else { return [] }
        let all = UIAction(title: String(localized: "Show All Tabs"), image: UIImage(systemName: "square.grid.2x2")) { [weak self] _ in
            self?.presentGallery(source: "sheet")
        }
        all.accessibilityIdentifier = "more.allTabs"
        return [all]
    }

    private func reopenClosedTabAction() -> UIAction {
        let action = UIAction(title: String(localized: "Reopen Closed Tab"), image: UIImage(systemName: "arrow.uturn.backward")) { [weak self] _ in
            self?.reopenLastClosed(source: "menu")
        }
        action.accessibilityIdentifier = "menu.reopenClosedTab"
        return action
    }

    private func archivedTabsAction() -> UIAction {
        let action = UIAction(title: String(localized: "Archived Tabs"), image: UIImage(systemName: "archivebox")) { [weak self] _ in
            self?.showArchive()
        }
        action.accessibilityIdentifier = "menu.archivedTabs"
        if !sheets.isReady { action.attributes = .disabled }
        return action
    }

    /// Reopen Closed Tab from a menu or the start screen: the last closed batch, on screen, with a
    /// light tap (haptics plan, §4.11). ⌘⇧T comes here inside `Haptic.withoutFeedback`: silent.
    func reopenLastClosed(source: StaticString) {
        fillingFallback {
            let ids = session.tabs.reopenLastClosed()
            guard !ids.isEmpty, let tab = session.tabs.selected else { return Haptic.nothingThere.play() }
            Haptic.tap.play(in: view)
            endAddressEditing()
            showPicked(tab)
        }
    }

    /// New Tab and New Private Tab: a new empty tab, straight to the search field. Always a new
    /// tab, from an empty tab too: as many as the user wants (owner, 2026-11-29; state rules,
    /// principle 7).
    /// `cause`: the door's own (a command from outside comes with its gate's ticket).
    func openNewTab(private isPrivate: Bool, keepingSwipeQueue: Bool = false, cause: PaneCause = .user) {
        // From outside the app private comes up locked, as on a launch.
        if isPrivate, cause.isUser, unlocksFirst(then: { [weak self] in self?.openNewTab(private: true) }) { return }
        OpenIntervals.begin(Signposts.newTabReady, until: UIResponder.keyboardDidShowNotification)
        OpenIntervals.begin(Signposts.newTabKeyboardStart, until: UIResponder.keyboardWillShowNotification)
        if isShowingGallery { dismissGalleryFading() }
        // The window's fallback on screen stands for "nothing open" (principle 1 of the tab
        // model): a New Tab of its mode is that tab, now the user's; one of the other mode takes
        // its place, and the fallback goes with no trace (as Leave Private drops an empty private
        // tab), so neither adds an empty tab beside it.
        let fallback = currentTab.flatMap { session.tabs.isFallback($0.id) ? $0 : nil }
        switch NewTabRule.newTab(isPrivate: isPrivate, fallbackOnScreenIsPrivate: fallback?.isPrivate) {
        case .takeFallback:
            guard let fallback else { return }
            // Opening a new tab directly takes over from any running slide and its queued presses.
            if !keepingSwipeQueue { tabsUI.swipe.cancel() }
            session.tabs.takeFallback(fallback.id)
            // The tab and its row come in with the field, in one movement.
            tabsDidChange()
            givePageItsRoom(for: .requestedTab, cause: cause)
            beginAddressEditing()
        case .addTab(let dropsFallback):
            // The new tab stays whatever its field does next: closing the field untouched leaves it
            // on its start screen (owner, 2026-11-30: "It stays"). A list with no tab but its
            // fallback, off screen, gets that one as the new tab, so no empty tab is left beside it.
            let tab: Tab
            if let lone = offscreenLoneFallback(private: isPrivate, profile: nil) {
                session.tabs.takeFallback(lone.id)
                tab = lone
            } else {
                tab = session.tabs.newTab(isPrivate: isPrivate)
            }
            showPicked(tab, keepingSwipeQueue: keepingSwipeQueue, keysGoToField: true, cause: cause)
            openField(on: keepingSwipeQueue ? .swipe : .newTab)
            // The field has the keys now, from the page that left: it goes (`passKeysOn`).
            session.pool.releaseKeyHolders()
            if dropsFallback, let fallback { dropEmptyTab(fallback) }
            // Another tab the person made (its field open: the moment will see the keyboard).
            switcherHint.personOpenedTab(.inFront)
        }
    }

    /// Leave Private (More on every private tab, the private start screen's shortcut): an empty
    /// regular tab shows, with the field open (the regular fallback when it is the tab seen last,
    /// else a new one). An empty private tab left behind goes with no trace, so leaving from it
    /// adds no tab (state rules §3); a private page stays in the private list as it was.
    func leavePrivate() {
        Signposts.signposter.emitEvent(Signposts.privateMode, "leave")
        let left = currentTab.flatMap { $0.isPrivate && session.tabs.isEmpty($0.id) ? $0 : nil }
        if let id = session.tabs.mostRecent(private: false), session.tabs.isFallback(id) {
            if isShowingGallery { dismissGalleryFading() }
            showPicked(session.tabs.tab(id))
            openField(on: .newTab)
        } else {
            openNewTab(private: false)
        }
        if let left { dropEmptyTab(left) }
    }

    /// The bar's New Tab button: a tab of the kind on screen, like the swipe past the last tab, so
    /// a private page's "+" stays private. No haptic: the result is on screen (haptics plan, rule 1).
    func newTabButtonTapped() {
        Signposts.signposter.emitEvent(Signposts.barNewTab, "tap")
        openNewTab(private: showsPrivateMode)
    }

    /// The New Tab button's long press: the other kind, the one a tap does not open.
    func newTabButtonMenu() -> UIMenu {
        UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                let isPrivate = self?.showsPrivateMode ?? false
                self?.modeFillUI.haptics.prepare(in: self?.view)
                let other = UIAction(
                    title: isPrivate ? String(localized: "New Tab") : String(localized: "New Private Tab"), image: UIImage(symbol: isPrivate ? "plus" : Glyph.privateBrowsing.rawValue)
                ) { [weak self] _ in
                    Signposts.signposter.emitEvent(Signposts.barNewTab, "menu")
                    self?.openNewTab(private: !isPrivate)
                }
                other.accessibilityIdentifier = isPrivate ? "newTabMenu.regular" : "newTabMenu.private"
                completion([other])
            },
        ])
    }

    /// A bar swipe past the last tab let go on the New Tab card.
    func openNewTabFromSwipe() {
        openNewTab(private: showsPrivateMode, keepingSwipeQueue: true)
    }

    /// A bar swipe landed on `tab`: it takes the page. `cover`, the picture that stood in for a tab
    /// without a web view, stays over the page until the restored page has loaded.
    func completeTabSwipe(to tab: Tab, cover: UIView?) {
        showPicked(tab, keepingSwipeQueue: true)
        guard let cover else { return }
        holdCover(cover, over: tab)
    }

    /// Keeps `cover`, a picture of `tab`, over the page while the tab on screen restores, then
    /// fades it.
    func holdCover(_ cover: UIView, over tab: Tab) {
        cover.transform = .identity
        cover.frame = webContainer.bounds
        webContainer.addSubview(cover)
        Task { [weak self, weak tab, weak cover] in
            // Up to 1.5 s: long enough for most restores, short enough never to look stuck.
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(50))
                guard let tab, self?.currentTab === tab else { break }
                if !tab.isLoading, tab.tier == .live, tab.url != nil { break }
            }
            guard let cover else { return }
            Motion.animate(Motion.quick, changes: { cover.alpha = 0 }, completion: Motion.ensured(Motion.quickSpring) { cover.removeFromSuperview() })
        }
    }

    // MARK: Neighbour previews

    /// A picture of a tab without a web view: the 2x snapshot or thumbnail kept for neighbours,
    /// pinned to the top; the paper where there is none. An empty tab shows its start screen (its
    /// own picture, else its mode's), on Coal when private: a bar swipe onto it lands on what
    /// moved in.
    func tabPicture(for id: TabID, size: CGSize) -> UIView {
        let view = UIView(frame: CGRect(origin: .zero, size: size))
        let isPrivate = session.tabs.entry(id)?.isPrivate ?? false
        // Private is drawn dark in a light app too, as its start screen is.
        if isPrivate { view.setPrivateLook(true) }
        Paper.apply(to: view, private: isPrivate)
        let empty = session.tabs.isEmpty(id)
        let picture = empty ? tabsUI.previews[id] ?? startPicture(for: id)
            : tabsUI.previews[id] ?? session.pool.thumbnails.cachedThumbnail(for: id)
        // A start screen picture leaves out the strip a floating bar covers, as a thumbnail does:
        // it sits that far down, where the live start screen shows the same.
        // Only a full-screen preview starts at the top; a thumbnail kept as a preview does not.
        let top = empty && !tabsUI.fullPreviews.contains(id) ? currentTab.map { session.pool.obscuredTop(for: $0) } ?? 0 : 0
        if let image = picture, image.size.width > 0 {
            let imageView = UIImageView(image: image)
            imageView.frame = CGRect(x: 0, y: top, width: size.width, height: size.width * image.size.height / image.size.width)
            view.addSubview(imageView)
        }
        return view
    }

    /// Before `incoming` replaces `outgoing` on screen: a neighbour of the new tab keeps a 2x
    /// full-screen picture of itself, taken now while its page is still in the window.
    func keepPreview(of outgoing: Tab, beside incoming: Tab) {
        // An empty tab's picture is its start screen, still on screen now: its card and its
        // neighbour preview both (the web view under it is blank).
        if session.tabs.isEmpty(outgoing.id) {
            // At rest it is its mode's picture, the card of every empty tab of that look; under the
            // open field the resting one stays (`+StartPicture`).
            startScreenPicture()
            tabsUI.previews[outgoing.id] = nil
            tabsUI.fullPreviews.remove(outgoing.id)
            return
        }
        let neighbours = session.tabs.neighbours(of: incoming.id)
        guard outgoing.id == neighbours.previous || outgoing.id == neighbours.next else { return }
        let id = outgoing.id
        session.pool.snapshot(of: outgoing, width: webContainer.bounds.width) { [weak self] image in
            guard let self, let image, let current = currentTab else { return }
            let now = session.tabs.neighbours(of: current.id)
            guard id == now.previous || id == now.next else { return }
            tabsUI.previews[id] = image
            tabsUI.fullPreviews.insert(id)
        }
    }

    /// Keeps pictures for the new tab's two neighbours only, and fetches a thumbnail for one
    /// without any (it has no web view and was not on screen this session).
    func refreshNeighbourPreviews() {
        guard let current = currentTab else {
            tabsUI.previews = [:]
            tabsUI.fullPreviews = []
            return
        }
        let neighbours = session.tabs.neighbours(of: current.id)
        let keep = Set([neighbours.previous, neighbours.next].compactMap { $0 })
        tabsUI.previews = tabsUI.previews.filter { keep.contains($0.key) }
        tabsUI.fullPreviews.formIntersection(keep)
        for id in keep where tabsUI.previews[id] == nil {
            Task { [weak self] in
                guard let image = await self?.session.pool.thumbnails.thumbnail(for: id), let self,
                      self.tabsUI.previews[id] == nil, let current = self.currentTab else { return }
                let now = self.session.tabs.neighbours(of: current.id)
                guard id == now.previous || id == now.next else { return }
                self.tabsUI.previews[id] = image
            }
        }
    }

    // MARK: Archive

    /// Moves idle tabs to the archive, at launch once the saved tabs and the settings are in, and
    /// on each return to the foreground (`settings.archiveAfter`, Settings > Archive Tabs).
    func archiveIdleTabs() {
        guard !tabsUI.isArchiving, session.tabs.isSessionLoaded, let setting = data.archiveAfter else { return }
        tabsUI.isArchiving = true
        Task { [weak self, session] in
            await session.tabs.archiveIdleTabs(after: setting)
            guard let self else { return }
            tabsUI.isArchiving = false
            // This window's switcher; other windows' hear of it through `tabsDidChange`.
            offerArchiveNotice()
        }
    }

    /// The switcher, up and at rest, says what archive passes moved since it last did (any
    /// window's pass: the count is the app's `TabStore`'s). Called when a pass ends, when the
    /// tabs change from elsewhere, when a sheet over it closes and when its open motion ends;
    /// otherwise it says so as it next opens. The count is taken only where the notice shows: a
    /// window in the background leaves it for one on screen (its own return runs a pass, which
    /// offers it again).
    func offerArchiveNotice() {
        guard let gallery = tabsUI.gallery, tabsUI.galleryTransition == nil, presentedViewController == nil,
              view.window?.windowScene?.activationState == .foregroundActive else { return }
        gallery.showArchiveNotice(animated: true)
    }

    /// The window became active (back from the background, Control Center or another window):
    /// a notice held while it was not is offered now.
    public func sceneDidBecomeActive() {
        // A start is no return: its own layout has just run, and it is checked after the first frame.
        if isPastFirstFrame { relayOutOnReturn() } else { relaysOutAfterFirstFrame = true }
        noteActiveForAppLinks()
        offerArchiveNotice()
        // Packages other devices saved meanwhile (iCloud) reach More's row and the chat strips.
        sheets.refreshPackages()
    }

    /// The Archive screen, from the gallery's menu, the tabs menu, More or the start screen.
    /// Restoring a tab closes it and opens the tab (from the gallery when it is up); a swipe
    /// deletes one for good.
    /// - Parameter profile: whose archive (the switcher showing another profile's list); nil is
    ///   the window's.
    func showArchive(of profile: ProfileID? = nil) {
        if isEditingAddress { endAddressEditing() }
        let footer = (data.archiveAfter ?? FixedChoices.defaultArchiveAfter).archiveFooter
        let archive = sheets.archive(
            of: profile,
            footer: footer,
            onRestore: { [weak self] archived in
                guard let self else { return }
                let restore = session.tabs.restoreArchived(archived)
                guard case .here(let tab) = restore else {
                    // Another window restored it first and shows it there; or it left the archive
                    // meanwhile: its row went, nothing opens.
                    if case .elsewhere = restore { closeSheet() } else { Haptic.nothingThere.play() }
                    return
                }
                tabsUI.galleryTabs?.setShowingPrivateTabs(false)
                closeSheet { [weak self] in
                    guard let self else { return }
                    if isShowingGallery {
                        tabsUI.gallery?.reloadTabs(animated: false)
                        galleryOpenTab(tab.id)
                    } else {
                        showPicked(tab)
                    }
                }
            },
            onDelete: { [weak self] ids in
                self?.session.tabs.deleteArchived(ids)
                // Another profile's archive may have just emptied: the switcher counts it again.
                if let profile { self?.session.tabs.refreshArchiveState(of: profile) }
            },
            onDone: { [weak self] in self?.closeSheet() }
        )
        present(archive, signpost: Signposts.archiveShow)
    }

    // MARK: Toast

    /// Offers Reopen after a close outside the gallery, or one that left it (the gallery has its
    /// own toast). Reopen brings back exactly `batch`, the close it was made for, and follows the
    /// user: it shows over the page or the search field.
    func offerReopen(_ batch: UUID, message: String = String(localized: "Tab closed"), button: String = String(localized: "Reopen")) {
        // Shake, the three-finger swipe and ⌘Z undo the same close (`+KeyCommands`).
        registerUndoClose(batch)
        // A close made in the switcher's list of another profile (its last card) is not offered
        // over this profile's page: its Reopen would move the window to that profile unasked
        // (F14). It stays in that profile's Reopen Closed Tab.
        guard session.tabs.isWindowProfiles(closedBatch: batch) else { return }
        tabsUI.toast.show(message, button: button) { [weak self] in
            guard let self else { return }
            Signposts.signposter.emitEvent(Signposts.tabReopen, "toast")
            // Tab undo is off in private (`ControlRules.offersTabUndo`): the window went private
            // since this regular close.
            guard !showsPrivateMode else { return Haptic.nothingThere.play() }
            fillingFallback {
                guard !session.tabs.reopenClosed(batch).isEmpty, let tab = session.tabs.selected else {
                    return Haptic.nothingThere.play()
                }
                // The toast's button has no other answer than the page coming back (haptics plan, §4.7).
                Haptic.tap.play(in: view)
                endAddressEditing()
                showPicked(tab)
            }
        }
    }
}

// MARK: - Link menu

extension BrowserViewController {
    /// Where a split can show (the Duo's inner screen): it opens one, or uses the other pane.
    public func canOpenInOtherPane(from tab: Tab) -> Bool { canSplit }

    /// Open in New Tab shows the link at once; Open in Background loads it behind the page and
    /// says so with a toast that can show it.
    public func tab(_ tab: Tab, open url: URL, placement: LinkOpenPlacement) {
        if placement == .privateTab, unlocksFirst(then: { [weak self] in self?.tab(tab, open: url, placement: placement) }) { return }
        // A page that comes to the front in this window (a link's menu in the post viewer over a
        // chat): Messages over the page gives it back. Open in Background and a new window keep
        // Messages where it is.
        let comesToFront = placement != .backgroundTab && !(placement == .newWindow && canOpenNewWindow)
        if comesToFront { givePageItsRoom(for: .outside, cause: .user) }
        switch placement {
        case .otherPane where canSplit:
            openInOtherPane(url, opener: tab, cause: .user)
        case .newWindow where canOpenNewWindow:
            openNewWindow(url, isPrivate: tab.isPrivate)
        case .newTab, .otherPane, .newWindow:
            let new = session.tabs.newTab(opener: tab)
            new.load(url)
            show(new)
            switcherHint.personOpenedTab(.inFront)
        case .privateTab:
            // Private before the load, so nothing of it reaches history or the regular store; no
            // opener, since its Back and its close stay in private (a dismissal or a close never
            // changes the mode by itself).
            let new = session.tabs.newTab(isPrivate: true)
            new.load(url)
            show(new)
            switcherHint.personOpenedTab(.inFront)
        case .backgroundTab:
            let new = session.tabs.newTab(opener: tab, inBackground: true)
            new.load(url)
            tabsUI.toast.show(String(localized: "Opened in background"), button: String(localized: "Show"), haptic: .tap) { [weak self, weak new] in
                guard let self, let new, session.tabs.entry(new.id) != nil else { return }
                givePageItsRoom(for: .outside, cause: .user)
                show(new)
            }
            // The person put a tab behind the page: the taught swipe up's one moment.
            switcherHint.personOpenedTab(.behind)
        }
    }

    /// The page's link menu is one of the menus things that start on their own wait for.
    public func tab(_ tab: Tab, linkMenuShown shown: Bool) {
        // It has Open in Private Tab.
        if shown, !tab.isPrivate { modeFillUI.haptics.prepare(in: view) }
        if shown { MenuPresence.opened(tab) } else { MenuPresence.ended(tab) }
    }

    public func tab(_ tab: Tab, didComplete action: LinkMenuItem, succeeded: Bool) {
        guard succeeded else { return Haptic.nothingThere.play() }
        switch action {
        case .copyLink, .copyImage, .saveImage: Haptic.success.play()
        default: break
        }
    }
}

#if DEBUG
extension BrowserViewController {
    /// Debug builds only (`-PlainPrivateWalk <seconds>`): after `delay`, walks into private and
    /// out again the ways a person does, with pauses, for frame strips of the mode change
    /// (docs/state-rules.md, "Leave Private"): New Private Tab from a page, its field closed,
    /// Leave Private from the private start screen; a private page opened, then Leave Private
    /// from it. `page` is the address the private page loads (`-PlainPrivateWalkPage`).
    public func debugPrivateWalk(after delay: Double, page: URL?) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            if let speed = Self.debugAnimationSpeed { self?.view.window?.layer.speed = speed }
            let logger = Logger(subsystem: Signposts.subsystem, category: "measure")
            // Each step's time on the main thread, and how late the pause after it woke (a hang
            // shows there), as `[plain-walk]` lines.
            func settle(_ name: String, from start: CFTimeInterval, pause seconds: Double = 1.8) async {
                let ran = CACurrentMediaTime() - start
                try? await Task.sleep(for: .seconds(seconds))
                let late = CACurrentMediaTime() - start - ran - seconds
                logger.log("[plain-walk] \(name, privacy: .public) ran \(Int(ran * 1000)) ms, pause late \(Int(late * 1000)) ms")
            }
            guard let self else { return }
            var start = CACurrentMediaTime()
            openNewTab(private: true)
            await settle("enter", from: start)
            start = CACurrentMediaTime()
            endAddressEditing()
            await settle("close field", from: start)
            start = CACurrentMediaTime()
            leavePrivate()
            await settle("leave from start", from: start)
            start = CACurrentMediaTime()
            endAddressEditing()
            await settle("close field", from: start)
            guard let page else { return }
            start = CACurrentMediaTime()
            let tab = session.tabs.newTab(isPrivate: true)
            tab.load(page)
            show(tab)
            await settle("private page", from: start, pause: 3)
            start = CACurrentMediaTime()
            leavePrivate()
            await settle("leave from page", from: start)
            start = CACurrentMediaTime()
            endAddressEditing()
            await settle("close field", from: start)
        }
    }
}
#endif
#endif
