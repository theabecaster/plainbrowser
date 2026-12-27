#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import PerfSignposts
import UIKit

// MARK: - Find an open tab from the address bar ("Switch to Tab")

/// Typing in the address bar offers the open tabs that match as "Switch to Tab" rows
/// (docs/decisions.md, "Find an open tab"; docs/state-rules.md, "Search field").
extension BrowserViewController {
    /// The open tabs the field may offer: private tabs of this window in a private field;
    /// otherwise the regular tabs of this window's profile, in every window of that profile. Never
    /// another profile's (its history is its own, and the window's profile changes only by a pick
    /// in the switcher), never an empty tab, never a tab on screen in this window.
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

    /// Folds, off the main thread, the words of the open tabs that have none or out-of-date ones:
    /// as the field takes focus (500 tabs in about 10 ms on a Mac in Debug), and whenever a tab
    /// opens, closes or changes its title or address in any window while the field is up. When
    /// the words land and the field's typed text now matches other tabs, its rows follow at
    /// once: a keystroke never folds (`OpenTabSearch.Index.matches(foldsMissing: false)`).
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

    /// The typed text's rows again when the open tabs that match it are no longer the ones shown
    /// (a tab closed, opened, renamed, or its words just folded), comparing folded words only.
    private func refreshShownTabRows() {
        guard isEditingAddress, let shown = focusUI.shownTabMatches else { return }
        let now = focusUI.openTabs.matches(
            OpenTabSearch.Query(pill.textField.text ?? ""), in: openTabCandidates(isPrivate: pill.isPrivateTint),
            limit: FixedChoices.maxTabSuggestions, foldsMissing: false
        ).map(\.candidate)
        if now != shown { queryChanged() }
    }

    /// A tab opened, closed or changed its page in this window or another: the field's rows follow
    /// at once for what is already folded, the rest folds off the main thread; Search Tabs too.
    func openTabsChanged() {
        if isEditingAddress {
            refreshShownTabRows()
            warmOpenTabSearch()
        }
        tabsUI.tabSearch?.tabsChanged()
    }

    /// The open tabs matching `query`, best first, at most `FixedChoices.maxTabSuggestions`. Only
    /// compares words already folded; tabs without current words are folded off the main thread
    /// now (`warmOpenTabSearch`) and the rows follow when they land.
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

    /// The sheet's rows while typing: the open tabs first, then the suggestions left once the
    /// tabs took their places (`OpenTabSuggestions`). `leading`: the address key of the field's
    /// inline completion, whose row (a page or a tab) goes nearest the field.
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

    /// A "Switch to Tab" row picked: the tab shows, in this window (as a strip or sidebar tap
    /// would show it) or in its own window, which comes forward. Checked again first: a tab that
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
            // As Safari, a switch that started from an untouched New Tab closes it; a tab with
            // content stays as it was. A split's empty half stays with its split (TabStore keeps
            // the split as a pair off screen, or replaces the empty half itself).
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

    /// Another window picked one of this window's tabs ("Switch to Tab"): whatever is up here
    /// (the field, the switcher, a sheet) gives way and the tab shows as a strip tap shows it.
    /// The store's guard still applies: a tab of another profile than this window's is refused.
    func showRequestedTab(_ id: TabID, cause: PaneCause) -> Bool {
        let store = session.tabs.store
        guard let entry = store.tabs[id], !entry.isPrivate, store.windowID(of: id) == session.tabs.windowID,
              entry.profileID == store.profileID(of: session.tabs.windowID)
        else { return false }
        if isEditingAddress { endAddressEditing() }
        if presentedViewController != nil { closeSheet() }
        if isShowingGallery { dismissGalleryFading() }
        sideTabsSelect(id)
        // A page asked for from outside this window: Messages over it gives way, as for a link
        // from another app (second round 9), once the tab has its pane (a split's covered half
        // closes the side pane; second round 11).
        guard store.selectedTabID(in: session.tabs.windowID) == id else { return false }
        givePageItsRoom(for: .requestedTab, cause: cause)
        return true
    }
}

// MARK: - Search Tabs over the switcher

extension BrowserViewController {
    var galleryCanSearchTabs: Bool { sheets.isReady }

    /// The switcher's list as Search Tabs reads it: `profile`'s regular tabs of this window, or
    /// its private ones; only tabs with a page (an empty tab has nothing to find).
    func switcherSearchCandidates(private isPrivate: Bool, profile: ProfileID) -> [OpenTabSearch.Candidate] {
        session.tabs.entries(private: isPrivate, profile: isPrivate ? nil : profile).compactMap { entry in
            guard let url = entry.url else { return nil }
            return OpenTabSearch.Candidate(id: entry.id, url: url, title: entry.title, lastActiveAt: entry.lastActiveAt)
        }
    }

    /// More → Search Tabs or ⌘F in the switcher: a sheet over it for the list it shows. A pick
    /// closes the sheet, then the card zooms into its page as a tap on it would (the pick of that
    /// list's profile); an archived tab comes back into the list first, as from Archived Tabs.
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
                // The sheet slides away at once (the tap's answer), then the card zooms into its
                // page the moment the sheet is gone: the two never overlap, as the switcher's
                // and the page's bars hand over apart (docs/decisions.md, "Motion that answers
                // at once").
                afterSheetLeaves { [weak self] in
                    guard let self, session.tabs.entry(id) != nil else { return }
                    galleryOpenTab(id)
                }
            },
            onRestore: { [weak self] archived in
                guard let self else { return }
                let restore = session.tabs.restoreArchived(archived)
                guard case .here(let tab) = restore else {
                    // Another window restored it first and shows it there; or it left the archive
                    // meanwhile: its row went, nothing opens.
                    if case .elsewhere = restore { closeSheet() } else { Haptic.nothingThere.play() }
                    return
                }
                // Back in the list at once, then the same zoom as an open tab's once the sheet is gone.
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

    /// Dismisses the sheet and runs `then` as the sheet clears the screen
    /// (`Motion.sheetToZoomHandoff`), so the next motion follows the sheet without a pause and
    /// without overlapping it. Under Reduce Motion the sheet's crossfade is shorter still.
    /// The pick lapses when the switcher it was made in is gone or another sheet came up
    /// meanwhile: it never opens a tab over what the user did since.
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
