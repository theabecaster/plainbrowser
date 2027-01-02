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
    /// The bar's gestures (swipe between tabs, swipe up to the gallery) apply.
    var acceptsBarGestures: Bool { !isChromeCollapsed && isBarFree }

    var isBarFree: Bool {
        // Not while the search sheet still holds the pill (the last frames of its close).
        !isEditingAddress && !sheetUI.isLaidOutOpen && !isShowingGallery && presentedViewController == nil
            && currentRules().acceptsBarGestures
    }

    /// The gallery whenever it has a card. Pressed while the gallery is up, it goes back to the page.
    func tabsButtonTapped() {
        // With side tabs, the button shows and hides the sidebar; the gallery stays in the menu.
        if !isShowingGallery, toggleSidebar() { return }
        if isShowingGallery {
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

    /// The tabs button's menu (a long press). Every bar gesture has its item here, and the item names
    /// the gesture (docs/ui-reference.md).
    func tabsMenu() -> UIMenu {
        UIMenu(identifier: Self.tabsMenuIdentifier, children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                completion(self?.tabsMenuElements() ?? [])
            },
        ])
    }

    /// A tab switch started, or the slide and its queue finished: the controls and every holder of the
    /// tabs menu follow, so Previous/Next Tab agree with the keyboard shortcuts.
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

    /// Updates a visible tabs menu in place; when none shows, runs `reassign` so the next opening
    /// builds a fresh menu.
    private func refreshTabsMenu(_ key: BarItemGate.Key, interactions: [UIContextMenuInteraction], reassign: @escaping () -> Void) {
        var visible = false
        for interaction in interactions {
            interaction.updateVisibleMenu { menu in
                guard menu.identifier == Self.tabsMenuIdentifier else { return menu }
                visible = true
                return menu.replacingChildren(tabsMenuElements(recordingOpen: false))
            }
        }
        // Never under a press or an open menu (`BarItemGate`).
        if !visible { barGate.apply(key, reassign) }
    }

    /// For the system's vertical toolbar, whose `UIBarButtonItem` owns its button view internally.
    private static func contextMenuInteractions(in view: UIView?) -> [UIContextMenuInteraction] {
        guard let view else { return [] }
        var found = view.interactions.compactMap { $0 as? UIContextMenuInteraction }
        for subview in view.subviews {
            found += contextMenuInteractions(in: subview)
        }
        return found
    }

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
        let windows = windowMenuItems()
        var sections = [opening, moves, windows, later].filter { !$0.isEmpty }.map {
            UIMenu(options: .displayInline, children: $0) as UIMenuElement
        }
        sections.append(otherDevicesMenuElement())
        var closes: [UIMenuElement] = []
        if rules.menuCloseTab, let tab = currentTab {
            let close = UIAction(title: String(localized: "Close Tab"), image: UIImage(systemName: "xmark"), attributes: .destructive) { [weak self] _ in
                Motion.afterDebugCloseDelay { [weak self] in self?.closeTab(tab, offer: .toast) }
            }
            close.accessibilityIdentifier = "menu.closeTab"
            closes.append(close)
        }
        if rules.menuCloseOtherTabs, let others = closeOtherTabsAction(rules) { closes.append(others) }
        if let closeAll = closeAllTabsAction(rules) { closes.append(closeAll) }
        if !closes.isEmpty { sections.append(UIMenu(options: .displayInline, children: closes)) }
        return sections
    }

    /// Leave Private, in the page sheet on every private tab.
    func leavePrivateAction() -> UIAction {
        modeFillUI.haptics.prepare(in: view)
        let action = UIAction(title: String(localized: "Leave Private"), image: UIImage(glyph: .leavePrivate)) { [weak self] _ in
            self?.leavePrivate()
        }
        action.accessibilityIdentifier = "more.leavePrivate"
        return action
    }

    /// New Tab, first among the page sheet's places, where the bar has no "+".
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

    /// Show All Tabs beside New Tab in the page sheet, where the tabs slot is the phone bar's grabber:
    /// the way to the switcher that needs neither the swipe nor the grabber's band.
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

    /// The last closed batch, on screen. ⌘⇧T comes here inside `Haptic.withoutFeedback`: silent.
    func reopenLastClosed(source: StaticString) {
        fillingFallback {
            let ids = session.tabs.reopenLastClosed()
            guard !ids.isEmpty, let tab = session.tabs.selected else { return Haptic.nothingThere.play() }
            Haptic.tap.play(in: view)
            endAddressEditing()
            showPicked(tab)
        }
    }

    /// A new empty tab, straight to the search field, from an empty tab too.
    /// `cause`: the door's own (a command from outside comes with its gate's ticket).
    func openNewTab(private isPrivate: Bool, keepingSwipeQueue: Bool = false, cause: PaneCause = .user) {
        // From outside the app private comes up locked, as on a launch.
        if isPrivate, cause.isUser, unlocksFirst(then: { [weak self] in self?.openNewTab(private: true) }) { return }
        OpenIntervals.begin(Signposts.newTabReady, until: UIResponder.keyboardDidShowNotification)
        OpenIntervals.begin(Signposts.newTabKeyboardStart, until: UIResponder.keyboardWillShowNotification)
        if isShowingGallery { dismissGalleryFading() }
        // The window's fallback on screen stands for "nothing open": a New Tab of its mode is that
        // tab, now the user's; one of the other mode takes its place, and the fallback goes.
        let fallback = currentTab.flatMap { session.tabs.isFallback($0.id) ? $0 : nil }
        switch NewTabRule.newTab(isPrivate: isPrivate, fallbackOnScreenIsPrivate: fallback?.isPrivate) {
        case .takeFallback:
            guard let fallback else { return }
            if !keepingSwipeQueue { tabsUI.swipe.cancel() }
            session.tabs.takeFallback(fallback.id)
            tabsDidChange()
            givePageItsRoom(for: .requestedTab, cause: cause)
            beginAddressEditing()
        case .addTab(let dropsFallback):
            // The new tab stays when its field closes untouched. A list with no tab but its fallback,
            // off screen, gets that one, so no empty tab is left beside it.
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
            switcherHint.personOpenedTab(.inFront)
        }
    }

    /// The regular tab seen last shows when it is empty, whoever opened it, else a new empty one, with
    /// the field open. An empty private tab left behind goes with no trace; a private page stays in the
    /// private list as it was.
    func leavePrivate() {
        Signposts.signposter.emitEvent(Signposts.privateMode, "leave")
        let left = currentTab.flatMap { $0.isPrivate && session.tabs.isEmpty($0.id) ? $0 : nil }
        if let id = regularTabSeenLast, session.tabs.isEmpty(id), !isShownInOtherPane(id) {
            if isShowingGallery { dismissGalleryFading() }
            showPicked(session.tabs.tab(id))
            openField(on: .newTab)
        } else {
            openNewTab(private: false)
        }
        if let left { dropEmptyTab(left) }
    }

    /// Of a split, whose halves leave the screen together, the half focused last.
    private var regularTabSeenLast: TabID? {
        guard let id = session.tabs.mostRecent(private: false) else { return nil }
        return session.tabs.split(of: id).map { $0.tabs[$0.focused] } ?? id
    }

    /// A tab of the kind on screen, so a private page's "+" stays private.
    func newTabButtonTapped() {
        Signposts.signposter.emitEvent(Signposts.barNewTab, "tap")
        openNewTab(private: showsPrivateMode)
    }

    /// The other kind, the one a tap does not open.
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

    func openNewTabFromSwipe() {
        openNewTab(private: showsPrivateMode, keepingSwipeQueue: true)
    }

    /// `cover`, the picture that stood in for a tab without a web view, stays over the page until the
    /// restored page has loaded.
    func completeTabSwipe(to tab: Tab, cover: UIView?) {
        showPicked(tab, keepingSwipeQueue: true)
        guard let cover else { return }
        holdCover(cover, over: tab)
    }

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

    /// A picture of a tab without a web view, pinned to the top; the paper where there is none. An
    /// empty tab shows its start screen, so a bar swipe onto it lands on what moved in.
    func tabPicture(for id: TabID, size: CGSize) -> UIView {
        let view = UIView(frame: CGRect(origin: .zero, size: size))
        let isPrivate = session.tabs.entry(id)?.isPrivate ?? false
        if isPrivate { view.setPrivateLook(true) }
        Paper.apply(to: view, private: isPrivate)
        let empty = session.tabs.isEmpty(id)
        let picture = empty ? tabsUI.previews[id] ?? startPicture(for: id)
            : tabsUI.previews[id] ?? session.pool.thumbnails.cachedThumbnail(for: id)
        // A start screen picture leaves out the strip a floating bar covers, as a thumbnail does.
        // Only a full-screen preview starts at the top.
        let top = empty && !tabsUI.fullPreviews.contains(id) ? currentTab.map { session.pool.obscuredTop(for: $0) } ?? 0 : 0
        if let image = picture, image.size.width > 0 {
            let imageView = UIImageView(image: image)
            imageView.frame = CGRect(x: 0, y: top, width: size.width, height: size.width * image.size.height / image.size.width)
            view.addSubview(imageView)
        }
        return view
    }

    /// Taken now, while the page is still in the window.
    func keepPreview(of outgoing: Tab, beside incoming: Tab) {
        // An empty tab's web view is blank: its picture is its start screen, still on screen now.
        if session.tabs.isEmpty(outgoing.id) {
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

    /// Keeps pictures for the new tab's two neighbours only, and fetches a thumbnail for one without.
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

    /// At launch once the saved tabs and the settings are in, and on each return to the foreground.
    func archiveIdleTabs() {
        guard !tabsUI.isArchiving, session.tabs.isSessionLoaded, let setting = data.archiveAfter else { return }
        tabsUI.isArchiving = true
        Task { [weak self, session] in
            await session.tabs.archiveIdleTabs(after: setting)
            guard let self else { return }
            tabsUI.isArchiving = false
            offerArchiveNotice()
        }
    }

    /// The switcher, up and at rest, says what archive passes in any window moved since it last did.
    /// The count is taken only where the notice shows: a window in the background leaves it for one on
    /// screen.
    func offerArchiveNotice() {
        guard let gallery = tabsUI.gallery, tabsUI.galleryTransition == nil, presentedViewController == nil,
              view.window?.windowScene?.activationState == .foregroundActive else { return }
        gallery.showArchiveNotice(animated: true)
    }

    public func sceneDidBecomeActive() {
        // Before the first frame the launch's own layout has just run.
        if isPastFirstFrame { relayOutOnReturn() } else { relaysOutAfterFirstFrame = true }
        noteActiveForAppLinks()
        offerArchiveNotice()
        // Packages other devices saved meanwhile (iCloud) reach More's row and the chat strips.
        sheets.refreshPackages()
    }

    /// - Parameter profile: whose archive; nil is the window's.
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
                    // Another window restored it first and shows it there; or it left the archive meanwhile.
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
                if let profile { self?.session.tabs.refreshArchiveState(of: profile) }
            },
            onDone: { [weak self] in self?.closeSheet() }
        )
        present(archive, signpost: Signposts.archiveShow)
    }

    // MARK: Toast

    /// Offers Reopen after a close outside the gallery, or one that left it (the gallery has its own
    /// toast). It brings back exactly `batch`.
    func offerReopen(_ batch: UUID, message: String = String(localized: "Tab closed"), button: String = String(localized: "Reopen")) {
        registerUndoClose(batch)
        // A close made in the switcher's list of another profile is not offered here: its Reopen
        // would move the window to that profile unasked.
        guard session.tabs.isWindowProfiles(closedBatch: batch) else { return }
        tabsUI.toast.show(message, button: button) { [weak self] in
            guard let self else { return }
            Signposts.signposter.emitEvent(Signposts.tabReopen, "toast")
            // Tab undo is off in private: the window went private since this regular close.
            guard !showsPrivateMode else { return Haptic.nothingThere.play() }
            fillingFallback {
                guard !session.tabs.reopenClosed(batch).isEmpty, let tab = session.tabs.selected else {
                    return Haptic.nothingThere.play()
                }
                Haptic.tap.play(in: view)
                endAddressEditing()
                showPicked(tab)
            }
        }
    }
}

// MARK: - Link menu

extension BrowserViewController {
    public func canOpenInOtherPane(from tab: Tab) -> Bool { canSplit }

    public func tab(_ tab: Tab, open url: URL, placement: LinkOpenPlacement) {
        if placement == .privateTab, unlocksFirst(then: { [weak self] in self?.tab(tab, open: url, placement: placement) }) { return }
        // A page that comes to the front in this window: Messages over it gives way.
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
            // Private before the load, so nothing of it reaches history. No opener: a close never
            // changes the mode by itself.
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
            switcherHint.personOpenedTab(.behind)
        }
    }

    /// The page's link menu is one of the menus things that start on their own wait for.
    public func tab(_ tab: Tab, linkMenuShown shown: Bool) {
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
    /// `-PlainPrivateWalk <seconds>` (Debug builds): after `delay`, walks into private and out again
    /// the ways a person does, with pauses, for frame strips. `page` is the address the private page
    /// loads (`-PlainPrivateWalkPage`).
    public func debugPrivateWalk(after delay: Double, page: URL?) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            if let speed = Self.debugAnimationSpeed { self?.view.window?.layer.speed = speed }
            let logger = Logger(subsystem: Signposts.subsystem, category: "measure")
            // Logs each step's time on the main thread, and how late the pause after it woke (a hang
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
