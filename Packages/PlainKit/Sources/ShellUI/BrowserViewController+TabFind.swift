#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import PerfSignposts
import UIKit

// MARK: - Find an open tab from the address bar ("Switch to Tab")

/// The address bar's "Switch to Tab" rows (docs/decisions.md, "Find an open tab").
extension BrowserViewController {
    /// Private tabs of this window in a private field; otherwise the regular tabs of this window's
    /// profile, in every window. Never another profile's, an empty tab or a tab on screen here.
    func openTabCandidates(isPrivate: Bool) -> [OpenTabSearch.Candidate] {
        let store = session.tabs.store
        let here = session.tabs.windowID
        let onScreen = Set(store.window(here)?.panes.compactMap { $0 } ?? [])
        func candidates(_ entries: [TabEntry], otherWindow: Bool) -> [OpenTabSearch.Candidate] {
            entries.compactMap { entry in
                guard let url = entry.url, !onScreen.contains(entry.id) else { return nil }
                return OpenTabSearch.Candidate(
                    id: entry.id, url: url, title: entry.title, lastActiveAt: entry.lastActiveAt, isInOtherWindow: otherWindow
                )
            }
        }
        if isPrivate { return candidates(store.tabs(in: here, private: true), otherWindow: false) }
        let profile = store.profileID(of: here)
        var result = candidates(store.tabs(in: here, profile: profile), otherWindow: false)
        for window in store.windows where window.id != here && store.profileID(of: window.id) == profile {
            result += candidates(store.tabs(in: window.id, profile: profile), otherWindow: true)
        }
        return result
    }

    /// Folds, off the main thread, the words of the open tabs that have none or out-of-date ones. The
    /// rows follow when they land: a keystroke never folds.
    func warmOpenTabSearch(stale known: [OpenTabSearch.Candidate]? = nil) {
        // One fold at a time; a change during it is folded right after.
        guard !focusUI.isFoldingOpenTabs else {
            focusUI.foldsOpenTabsAgain = true
            return
        }
        let stale = known ?? focusUI.openTabs.stale(in: openTabCandidates(isPrivate: pill.isPrivateTint))
        guard !stale.isEmpty else { return }
        focusUI.isFoldingOpenTabs = true
        Task { [weak self] in
            let warmed = await OpenTabSearch.Index.warmed(stale)
            guard let self else { return }
            focusUI.isFoldingOpenTabs = false
            focusUI.openTabs.adopt(warmed, current: openTabCandidates(isPrivate: pill.isPrivateTint))
            refreshShownTabRows()
            if focusUI.foldsOpenTabsAgain {
                focusUI.foldsOpenTabsAgain = false
                warmOpenTabSearch()
            }
        }
    }

    /// Redraws the rows only when the tabs that match are not the ones shown.
    private func refreshShownTabRows() {
        guard isEditingAddress, let shown = focusUI.shownTabMatches else { return }
        let now = focusUI.openTabs.matches(
            OpenTabSearch.Query(pill.textField.text ?? ""), in: openTabCandidates(isPrivate: pill.isPrivateTint),
            limit: FixedChoices.maxTabSuggestions, foldsMissing: false
        ).map(\.candidate)
        if now != shown { queryChanged() }
    }

    /// Called for a change in this window or another.
    func openTabsChanged() {
        if isEditingAddress {
            refreshShownTabRows()
            warmOpenTabSearch()
        }
        tabsUI.tabSearch?.tabsChanged()
    }

    /// Best first, at most `FixedChoices.maxTabSuggestions`. Compares only words already folded.
    func openTabMatches(for query: String, isPrivate: Bool) -> [OpenTabSearch.Match] {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabSearchMatch)
        let candidates = openTabCandidates(isPrivate: isPrivate)
        let matches = focusUI.openTabs.matches(
            OpenTabSearch.Query(query), in: candidates, limit: FixedChoices.maxTabSuggestions, foldsMissing: false
        )
        focusUI.shownTabMatches = matches.map(\.candidate)
        signposter.endInterval(Signposts.tabSearchMatch, interval, "\(matches.count)")
        if !focusUI.isFoldingOpenTabs {
            let stale = focusUI.openTabs.stale(in: candidates)
            if !stale.isEmpty { warmOpenTabSearch(stale: stale) }
        }
        return matches
    }

    /// The open tabs first, then the suggestions. `leading`: the address key of the field's inline
    /// completion, whose row goes nearest the field.
    static func rows(tabs: [OpenTabSearch.Match], suggestions: [AddressBarSuggestion], leading: String? = nil) -> [SheetItem] {
        let merged = OpenTabSuggestions.merge(tabs: tabs, suggestions: suggestions)
        var items = merged.tabs.map { match in
            SheetItem.openTab(
                id: match.candidate.id, url: match.candidate.url, title: match.candidate.title,
                isInOtherWindow: match.candidate.isInOtherWindow
            )
        } + merged.rest.map(SheetItem.suggestion)
        if let leading, let index = items.firstIndex(where: { $0.pageKey == leading }), index > 0 {
            items.insert(items.remove(at: index), at: 0)
        }
        return items
    }

    /// Shows the tab here or in its own window, which comes forward. Checked again first: a tab that
    /// closed, moved or changed list since the row showed bumps and the field stays.
    func switchToOpenTab(_ id: TabID) {
        let signposter = Signposts.signposter
        let isPrivate = pill.isPrivateTint
        guard let candidate = openTabCandidates(isPrivate: isPrivate).first(where: { $0.id == id }) else {
            signposter.emitEvent(Signposts.tabSearchSwitch, "gone")
            return Haptic.nothingThere.play()
        }
        let store = session.tabs.store
        guard candidate.isInOtherWindow else {
            signposter.emitEvent(Signposts.tabSearchSwitch, "here")
            let windowID = session.tabs.windowID
            let window = store.window(windowID)
            // A switch that started from an untouched New Tab closes it. A split's empty half stays
            // with its split.
            let left = currentTab.flatMap { tab in
                session.tabs.isEmpty(tab.id)
                    && window != nil
                    && window?.split(of: tab.id) == nil
                    && !store.emptyHalfTabIDs.contains(tab.id)
                    ? tab
                    : nil
            }
            endAddressEditing()
            sideTabsSelect(id)
            if store.selectedTabID(in: windowID) == id,
               let left,
               left.id != id,
               store.window(windowID)?.panes.contains(left.id) == false {
                dropEmptyTab(left)
            }
            return
        }
        guard let window = store.windowID(of: id) else { return Haptic.nothingThere.play() }
        signposter.emitEvent(Signposts.tabSearchSwitch, "window")
        endAddressEditing()
        let shown = session.tabs.app.requestShow(id)
        guard shown, let target = Windows.others(than: session.tabs.windowID).first(where: { $0.window == window }) else {
            Haptic.nothingThere.play()
            tabsUI.toast.show(String(localized: "That window was closed"))
            return
        }
        Windows.activate(target.session) { [weak self] in
            Haptic.nothingThere.play()
            self?.tabsUI.toast.show(String(localized: "That window was closed"))
        }
    }

    /// Another window picked one of this window's tabs: whatever is up here gives way. The store
    /// refuses a tab of another profile than this window's.
    func showRequestedTab(_ id: TabID, cause: PaneCause) -> Bool {
        let store = session.tabs.store
        guard let entry = store.tabs[id], !entry.isPrivate, store.windowID(of: id) == session.tabs.windowID,
              entry.profileID == store.profileID(of: session.tabs.windowID)
        else { return false }
        if isEditingAddress { endAddressEditing() }
        if presentedViewController != nil { closeSheet() }
        if isShowingGallery { dismissGalleryFading() }
        sideTabsSelect(id)
        // Messages over the page gives way only once the tab has its pane: a split's covered half
        // closes the side pane.
        guard store.selectedTabID(in: session.tabs.windowID) == id else { return false }
        givePageItsRoom(for: .requestedTab, cause: cause)
        return true
    }
}

// MARK: - Search Tabs over the switcher

extension BrowserViewController {
    var galleryCanSearchTabs: Bool { sheets.isReady }

    /// Only tabs with a page: an empty tab has nothing to find.
    func switcherSearchCandidates(private isPrivate: Bool, profile: ProfileID) -> [OpenTabSearch.Candidate] {
        session.tabs.entries(private: isPrivate, profile: isPrivate ? nil : profile).compactMap { entry in
            guard let url = entry.url else { return nil }
            return OpenTabSearch.Candidate(id: entry.id, url: url, title: entry.title, lastActiveAt: entry.lastActiveAt)
        }
    }

    /// Search Tabs, a sheet over the switcher for the list it shows. An archived tab comes back into
    /// the list first.
    func galleryShowTabSearch(private isPrivate: Bool, profile: ProfileID) {
        guard isShowingGallery else { return }
        let built = sheets.tabSearch(
            private: isPrivate, of: profile,
            openTabs: { [weak self] in self?.switcherSearchCandidates(private: isPrivate, profile: profile) ?? [] },
            onOpen: { [weak self] id in
                guard let self else { return }
                // Still a card of that list (another window may have closed or moved it).
                guard switcherSearchCandidates(private: isPrivate, profile: profile).contains(where: { $0.id == id }) else {
                    Signposts.signposter.emitEvent(Signposts.tabSearchSwitch, "gone")
                    tabsUI.tabSearch?.tabsChanged()
                    return Haptic.nothingThere.play()
                }
                // The card zooms into its page the moment the sheet is gone: the two never overlap.
                afterSheetLeaves { [weak self] in
                    guard let self, session.tabs.entry(id) != nil else { return }
                    galleryOpenTab(id)
                }
            },
            onRestore: { [weak self] archived in
                guard let self else { return }
                let restore = session.tabs.restoreArchived(archived)
                guard case .here(let tab) = restore else {
                    // Another window restored it first and shows it there; or it left the archive meanwhile.
                    if case .elsewhere = restore { closeSheet() } else { Haptic.nothingThere.play() }
                    return
                }
                if isShowingGallery { tabsUI.gallery?.reloadTabs(animated: false) }
                afterSheetLeaves { [weak self] in
                    guard let self, session.tabs.entry(tab.id) != nil else { return }
                    galleryOpenTab(tab.id)
                }
            },
            onDone: { [weak self] in self?.closeSheet() }
        )
        guard let (controller, model) = built else { return }
        tabsUI.tabSearch = model
        present(controller, signpost: Signposts.tabSearchOpen)
    }

    /// Dismisses the sheet and runs `then` as it clears the screen (`Motion.sheetToZoomHandoff`). The
    /// pick lapses when the switcher is gone or another sheet came up meanwhile: it never opens a tab
    /// over what the user did since.
    private func afterSheetLeaves(_ then: @escaping () -> Void) {
        let gallery = tabsUI.gallery.map(ObjectIdentifier.init)
        closeSheet()
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.sheetToZoomHandoff) { [weak self] in
            guard let self, gallery != nil, tabsUI.gallery.map(ObjectIdentifier.init) == gallery,
                  presentedViewController == nil || presentedViewController?.isBeingDismissed == true
            else { return }
            then()
        }
    }
}
#endif
