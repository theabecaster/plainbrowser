#if canImport(UIKit)
import BrowserCore
import Foundation
import TabGalleryUI
import WebEngine

/// The sidebar's data source over `EngineTabs` (and so `TabStore`, the one owner of tabs). It
/// keeps no tab state; actions that move what is on screen go to the browser.
final class SideTabs: SideTabsDataSource {
    private let engineTabs: EngineTabs
    weak var host: BrowserViewController?

    init(tabs: EngineTabs) {
        engineTabs = tabs
    }

    var showsPrivate: Bool { host?.showsPrivateMode ?? false }
    var tabs: [TabGalleryItem] { engineTabs.galleryItems(private: showsPrivate) }
    var focusedTabID: UUID? { engineTabs.selectedID }
    var otherPaneTabID: UUID? { host?.otherShownPaneTabID }
    var canOpenInOtherPane: Bool { host?.canSplit ?? false }

    /// The shown mode's splits, where a split can show: elsewhere (the outer screen, a compact
    /// window) the two list as normal tabs.
    var splits: [TabListSplit] {
        guard let host, host.canSplit else { return [] }
        let shown = engineTabs.shownSplit?.id
        return engineTabs.splits(private: showsPrivate).map { split in
            TabListSplit(
                id: split.id, left: split.tabs[0], right: split.tabs[1], focused: split.focused, isOnScreen: split.id == shown
            )
        }
    }

    func cachedIcon(for item: TabGalleryItem, pixelSize: Int) -> SiteIcon? {
        guard let site = FaviconService.site(of: item.url) else { return nil }
        return engineTabs.pool.favicons.cachedIcon(site: site, scope: engineTabs.iconScope(of: item.id), pixelSize: pixelSize)
    }

    func icon(for item: TabGalleryItem, pixelSize: Int) async -> SiteIcon? {
        guard let site = FaviconService.site(of: item.url) else { return nil }
        return await engineTabs.pool.favicons.icon(site: site, scope: engineTabs.iconScope(of: item.id), pixelSize: pixelSize)
    }

    func selectTab(_ id: UUID) {
        host?.sideTabsSelect(id)
    }

    func closeTab(_ id: UUID) {
        host?.sideTabsClose(id)
    }

    func closeOthersTargets(keeping id: UUID) -> [UUID] {
        engineTabs.closeOthersTargets(keeping: id)
    }

    func closeOtherTabs(keeping id: UUID, targets: [UUID]) {
        guard let host, engineTabs.entry(id) != nil else { return }
        host.closeOtherTabs(besides: engineTabs.tab(id), confirmed: targets, offer: .toast, source: "list")
    }

    func moveTab(_ id: UUID, to index: Int) {
        engineTabs.move(id, to: index)
    }

    func moveEntry(_ id: UUID, to index: Int) {
        let entries = self.entries
        let tabIndex = TabListEntries.tabIndex(forEntry: id, movedTo: index, in: entries, tabs: tabs.map(\.id))
        if entries.contains(where: { $0.id == id && $0.tabs.count == 2 }) {
            engineTabs.moveSplit(id, to: tabIndex)
        } else {
            engineTabs.move(id, to: tabIndex)
        }
        host?.tabDraggedInList()
    }

    func separateSplit(_ id: UUID) {
        host?.separateSplit(id)
    }

    func swapSplit(_ id: UUID) {
        host?.swapSplit(id)
    }

    /// A tab dragged onto another's row: the two show as one split; a drawer closes to show it.
    func combine(_ tab: UUID, onto target: UUID) -> Bool {
        guard let host, host.combineTabs(tab, onto: target) else { return false }
        SplitDragTip.splitByDrag()
        host.collapseFloatingSidebar()
        return true
    }

    func combineCandidates(for tab: UUID) -> [UUID] {
        host?.combineCandidates(for: tab) ?? []
    }

    /// Close Split from the entry's menu: both tabs as one close, with the Reopen toast (the
    /// strip's and the sidebar's close is ⌘W's).
    func closeSplit(_ id: UUID) {
        host?.closeSplit(id, offer: .toast)
    }

    func newTab(private isPrivate: Bool) {
        host?.openNewTab(private: isPrivate)
    }

    /// The row's or the strip tab's menu: undoable when it starts a split.
    func openInOtherPane(_ id: UUID) {
        host?.openInOtherPaneFromMenu(id, cause: .user)
    }

    /// A regular tab dropped at an iPad's screen edge opens its page in a new window.
    func newWindowActivity(for id: UUID) -> NSUserActivity? {
        guard let entry = engineTabs.store.tabs[id], !entry.isPrivate, let url = entry.url else { return nil }
        return Windows.activity(opening: url, isPrivate: false)
    }

    var dropsOpenPrivate: Bool { host?.currentTab?.isPrivate ?? false }

    func paneTicket() -> IntentGate.Ticket {
        host?.sidePaneTicket() ?? IntentGate().ticket()
    }

    func notePageAskedForDrop() {
        host?.notePageAsked()
    }

    func openDropped(_ urls: [URL], private isPrivate: Bool, ticket: IntentGate.Ticket) {
        host?.openDroppedLinks(urls, private: isPrivate, cause: .late(ticket, door: "drop"))
    }
}

extension EngineTabs {
    /// Whose icon a tab's row shows: its profile's, or the private tabs' (memory only).
    func iconScope(of id: TabID) -> SiteIconScope {
        guard let entry = entry(id) else { return .profile(activeProfile) }
        return entry.isPrivate ? .privateTabs : .profile(entry.profileID)
    }

    /// The window's tabs as the gallery and the sidebar show them.
    func galleryItems(private isPrivate: Bool, profile: ProfileID? = nil) -> [TabGalleryItem] {
        // Every tab is a card and a row, an empty one too (docs/state-rules.md, principle 7). A
        // list holding only its fallback has none: it has no tab of the user's (principle 1).
        guard loneFallback(private: isPrivate, profile: profile) == nil else { return [] }
        let favicons = pool.favicons
        return entries(private: isPrivate, profile: profile).map { entry in
            let tab = existingTab(entry.id)
            let url = tab?.url ?? entry.url
            let scope: SiteIconScope = entry.isPrivate ? .privateTabs : .profile(entry.profileID)
            return TabGalleryItem(
                id: entry.id,
                title: tab?.title ?? entry.title ?? "",
                url: url,
                isPrivate: entry.isPrivate,
                thumbnailRevision: entry.thumbnail?.revision ?? 0,
                // Bumps when the site's icon arrives, so the row and the card show it.
                faviconRevision: FaviconService.site(of: url).map { favicons.revision(site: $0, scope: scope) } ?? 0,
                isPinned: entry.isPinned
            )
        }
    }
}
#endif
