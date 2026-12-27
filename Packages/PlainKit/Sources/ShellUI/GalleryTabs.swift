#if canImport(UIKit)
import BrowserCore
import Foundation
import TabGalleryUI
import UIKit
import WebEngine

/// What the gallery's actions need from the browser screen: they move what is on screen, so the
/// browser runs them (transitions, the search field, the archive sheet).
@MainActor
protocol GalleryHost: AnyObject {
    func galleryOpenTab(_ id: TabID)
    /// Private is locked: the system asks, and `act` runs after a yes (`unlocksFirst`). False: it is open.
    func unlocksFirst(then act: @escaping @MainActor () -> Void) -> Bool
    /// Private's ink over the switcher, `change` under it; false where none pours.
    func galleryPours(toPrivate: Bool, _ change: () -> Void) -> Bool
    func galleryCloseTab(_ id: TabID)
    /// A split card's ×, swipe or Close Split: both tabs as one close.
    func galleryCloseSplit(_ id: UUID)
    func separateSplit(_ id: UUID)
    func swapSplit(_ id: UUID)
    func galleryCloseAll(private isPrivate: Bool, profile: ProfileID)
    /// Close Other Tabs from a card's menu (`closeOtherTabs(besides:offer:source:)`).
    func galleryCloseOthers(keeping id: TabID, confirmed: [TabID])
    func galleryNewTab(private isPrivate: Bool, profile: ProfileID) -> TabID
    func galleryReopen(batch: UUID?) -> TabID?
    var galleryLastClosedBatch: UUID? { get }
    /// An empty tab's card picture: its mode's resting start screen.
    func startPictureOnceDrawn(for id: TabID) async -> UIImage?
    /// The revision of that picture, which moves when the look it shows changes.
    func startPictureRevision(for id: TabID) -> Int
    /// Presents `profile`'s archive (the list the gallery shows).
    func galleryShowArchive(of profile: ProfileID)
    /// Whether the Search Tabs sheet can open (the sheets are ready).
    var galleryCanSearchTabs: Bool { get }
    /// Presents Search Tabs for the list the gallery shows: `profile`'s tabs and archive, or the
    /// private tabs.
    func galleryShowTabSearch(private isPrivate: Bool, profile: ProfileID)
    /// Whether `profile`'s archive holds anything and can be shown.
    func galleryCanShowArchive(of profile: ProfileID) -> Bool
    var galleryCanOpenInOtherPane: Bool { get }
    /// The window is in private mode (`BrowserViewController.showsPrivateMode`).
    var showsPrivateMode: Bool { get }
    func galleryOpenInOtherPane(_ id: TabID)
    func galleryReturnToPage()
    func galleryProfileMenu() -> [UIMenuElement]
    /// The other devices' tabs of `profile` (iCloud sync), as a deferred menu section.
    func galleryOtherDevicesMenu(profile: ProfileID) -> UIMenuElement
    /// Whether another device sent tabs of `profile`, as last read (`refreshOtherDevices`).
    func galleryHasOtherDevices(profile: ProfileID) -> Bool
    func galleryNewProfile()
}

/// The tab gallery's data source over `EngineTabs` (and so BrowserCore's `TabStore`, the one owner
/// of tabs): the list in order, the selected tab, thumbnails from the pool's `ThumbnailService`.
/// It holds no tab state of its own besides which list the gallery shows: a profile's regular
/// tabs, or the private ones.
final class GalleryTabs: TabGalleryDataSource {
    private let engineTabs: EngineTabs
    weak var host: (any GalleryHost)?
    /// The gallery lists private tabs instead of regular ones.
    private(set) var isShowingPrivateTabs = false
    /// The profile whose regular tabs the gallery lists. Showing another profile's list changes
    /// nothing else: opening one of its cards (or a new tab there) makes it the window's.
    private(set) var shownProfile = Profile.defaultID

    init(tabs: EngineTabs) {
        engineTabs = tabs
    }

    /// The shown list's cards: every tab, an empty one as a New Tab card (docs/state-rules.md,
    /// principle 7).
    var tabs: [TabGalleryItem] {
        let items = engineTabs.galleryItems(private: isShowingPrivateTabs, profile: shownProfile)
        guard let host else { return items }
        // An empty tab's card is its look's start picture: it reloads when that look changes.
        return items.map { item in
            guard engineTabs.isEmpty(item.id) else { return item }
            var item = item
            item.thumbnailRevision = host.startPictureRevision(for: item.id)
            return item
        }
    }

    var selectedTabID: UUID? { engineTabs.selectedID }
    var canReopenClosedTab: Bool { !isShowingPrivateTabs && engineTabs.store.lastClosedBatch(in: shownProfile) != nil }
    var supportsPrivateTabs: Bool { true }
    /// Only for the window's own mode: a split shows one mode (docs/decisions.md, "Private as a
    /// clear mode on wide screens"), so the other list's cards open in the focused pane instead.
    /// And only for the window's own profile: a split pairs one profile's tabs (D9).
    var canOpenInOtherPane: Bool {
        guard let host else { return false }
        return host.galleryCanOpenInOtherPane && isShowingPrivateTabs == host.showsPrivateMode
            && (isShowingPrivateTabs || shownProfile == engineTabs.activeProfile)
    }

    func openInOtherPane(_ id: UUID) {
        host?.galleryOpenInOtherPane(id)
    }

    /// The shown list's splits where a split can show (a wide window): one card each. Elsewhere
    /// none, and a split's two tabs are two cards (docs/research/tab-model-2026-11-30.md,
    /// principle 6).
    var splits: [TabListSplit] {
        guard let host, host.galleryCanOpenInOtherPane else { return [] }
        let shown = engineTabs.shownSplit?.id
        let listed = Set(engineTabs.entries(private: isShowingPrivateTabs, profile: shownProfile).map(\.id))
        return engineTabs.splits(private: isShowingPrivateTabs).compactMap { split in
            guard split.tabs.allSatisfy(listed.contains) else { return nil }
            return TabListSplit(
                id: split.id, left: split.tabs[0], right: split.tabs[1], focused: split.focused, isOnScreen: split.id == shown
            )
        }
    }

    func closeSplit(_ id: UUID) {
        host?.galleryCloseSplit(id)
        offeredBatch = isShowingPrivateTabs ? nil : host?.galleryLastClosedBatch
    }

    func separateSplit(_ id: UUID) {
        host?.separateSplit(id)
    }

    func swapSplit(_ id: UUID) {
        host?.swapSplit(id)
    }

    func moveSplit(_ id: UUID, to index: Int) {
        engineTabs.moveSplit(id, to: index)
    }
    /// The archive of the list shown: each profile's is counted, and Archived Tabs presents the
    /// shown one's. Private tabs are never archived.
    var canShowArchive: Bool {
        !isShowingPrivateTabs && (host?.galleryCanShowArchive(of: shownProfile) ?? false)
    }

    func thumbnail(for id: UUID) async -> UIImage? {
        // An empty tab: its mode's resting start screen, the same one its card grows from.
        if engineTabs.isEmpty(id) { return await host?.startPictureOnceDrawn(for: id) }
        return await engineTabs.pool.thumbnails.thumbnail(for: id)
    }

    /// The site's icon in its own shape (the card's `SiteIconView` decides any plate); nil until
    /// the site has one, and the card shows its letter.
    func favicon(for id: UUID) async -> UIImage? {
        await favicon(for: id, pixelSize: FixedChoices.faviconPixelSize)
    }

    /// At `pixelSize`: a card's site icon (a tab with no picture yet) shows it larger.
    func favicon(for id: UUID, pixelSize: Int) async -> UIImage? {
        await siteIcon(for: id, pixelSize: pixelSize)?.image
    }

    func siteIcon(for id: UUID, pixelSize: Int) async -> SiteIcon? {
        guard let site = FaviconService.site(of: engineTabs.existingTab(id)?.url ?? engineTabs.entry(id)?.url) else { return nil }
        return await engineTabs.pool.favicons.icon(site: site, scope: engineTabs.iconScope(of: id), pixelSize: pixelSize)
    }

    func selectTab(_ id: UUID) {
        host?.galleryOpenTab(id)
    }

    /// The batch the gallery's Reopen toast brings back: the one its last close made.
    private var offeredBatch: UUID?

    func closeTab(_ id: UUID) {
        host?.galleryCloseTab(id)
        offeredBatch = isShowingPrivateTabs ? nil : host?.galleryLastClosedBatch
    }

    func closeOthersTargets(keeping id: UUID) -> [UUID] {
        engineTabs.closeOthersTargets(keeping: id)
    }

    /// The Reopen offer is for exactly this batch, and names its count.
    @discardableResult
    func closeOtherTabs(keeping id: UUID, targets: [UUID]) -> Int {
        let before = engineTabs.lastClosedBatchID
        host?.galleryCloseOthers(keeping: id, confirmed: targets)
        guard !isShowingPrivateTabs, let batch = engineTabs.lastClosedBatchID, batch != before else {
            offeredBatch = nil
            return 0
        }
        offeredBatch = batch
        return engineTabs.store.recentlyClosed.last { $0.id == batch }?.tabs.count ?? 0
    }

    func closeAllTabs() {
        host?.galleryCloseAll(private: isShowingPrivateTabs, profile: shownProfile)
        offeredBatch = isShowingPrivateTabs ? nil : host?.galleryLastClosedBatch
    }

    var staysOnEmptyList: Bool {
        !isShowingPrivateTabs && shownProfile != engineTabs.activeProfile
    }

    var selectedIsListFallback: Bool {
        guard let selected = engineTabs.selectedID else { return false }
        return engineTabs.loneFallback(private: isShowingPrivateTabs, profile: shownProfile) == selected
    }

    var listHoldsOnlyFallback: Bool {
        let entries = engineTabs.entries(private: isShowingPrivateTabs, profile: shownProfile)
        return entries.count == 1 && engineTabs.isFallback(entries[0].id)
    }

    /// The Reopen toast: exactly the close it was offered for.
    func reopenOfferedTab() -> UUID? {
        guard let batch = offeredBatch else { return nil }
        offeredBatch = nil
        return host?.galleryReopen(batch: batch)
    }

    /// The shell moved the offer here after switching lists (the last card of the other list).
    func offerReopen(_ batch: UUID) {
        offeredBatch = batch
    }

    func moveTab(_ id: UUID, to index: Int) {
        engineTabs.move(id, to: index)
    }

    @discardableResult
    func newTab() -> UUID {
        host?.galleryNewTab(private: isShowingPrivateTabs, profile: shownProfile) ?? UUID()
    }

    /// The gallery menu's Reopen Closed Tab: the shown profile's last close.
    @discardableResult
    func reopenClosedTab() -> UUID? {
        guard let batch = engineTabs.store.lastClosedBatch(in: shownProfile) else { return nil }
        return host?.galleryReopen(batch: batch.id)
    }

    func setShowingPrivateTabs(_ isPrivate: Bool) {
        guard isShowingPrivateTabs != isPrivate else { return }
        isShowingPrivateTabs = isPrivate
        onListModeChange?()
    }

    func unlocksFirst(then act: @escaping @MainActor () -> Void) -> Bool { host?.unlocksFirst(then: act) ?? false }

    func pourList(toPrivate: Bool, _ change: () -> Void) -> Bool { host?.galleryPours(toPrivate: toPrivate, change) ?? false }

    /// The list turned private or regular.
    var onListModeChange: (() -> Void)?

    /// The store's entries, without making engine tabs or gallery items.
    /// Counts cards: where a split shows as one (a wide window), a split counts one, as it is one
    /// card, one tab in the strip and one row in the sidebar (owner, 2026-12-01); elsewhere each
    /// tab is a card.
    func cardCount(private isPrivate: Bool) -> Int {
        // A list holding only its fallback has no tab (principle 1): its side reads none.
        if engineTabs.loneFallback(private: isPrivate, profile: shownProfile) != nil { return 0 }
        guard host?.galleryCanOpenInOtherPane == true else {
            return engineTabs.entries(private: isPrivate, profile: shownProfile).count
        }
        return engineTabs.store.entries(in: engineTabs.windowID, private: isPrivate, profile: shownProfile).count
    }

    /// Lists `profile`'s regular tabs (the switcher, or the window's profile when the gallery
    /// opens).
    func setShowingProfile(_ profile: ProfileID) {
        isShowingPrivateTabs = false
        shownProfile = profile
        // Another profile's archive is counted when its list shows (the window's is kept current).
        engineTabs.refreshArchiveState(of: profile)
    }

    var profileCount: Int { engineTabs.profiles.count }

    var profileTitle: String? { engineTabs.store.profile(shownProfile)?.name }

    func profileMenuElements() -> [UIMenuElement] {
        host?.galleryProfileMenu() ?? []
    }

    func newProfile() {
        host?.galleryNewProfile()
    }

    /// Only for the window's own profile's list: a tab opened from it opens in that profile, and
    /// the switcher's list of another profile changes nothing until a pick.
    func otherDevicesMenuElements() -> [UIMenuElement] {
        guard showsOtherDevices, let host else { return [] }
        return [host.galleryOtherDevicesMenu(profile: shownProfile)]
    }

    var hasOtherDevices: Bool {
        showsOtherDevices && (host?.galleryHasOtherDevices(profile: shownProfile) ?? false)
    }

    private var showsOtherDevices: Bool { !isShowingPrivateTabs && shownProfile == engineTabs.activeProfile }

    /// With a second profile, an empty list says whose it is and what that means.
    var emptyListText: String? {
        guard profileCount > 1, let name = profileTitle else { return nil }
        return String(localized: "Tabs in \(name) show up here, with \(name)'s own logins and history.")
    }

    func showArchive() {
        host?.galleryShowArchive(of: shownProfile)
    }

    var canSearchTabs: Bool { host?.galleryCanSearchTabs ?? false }

    func searchTabs() {
        host?.galleryShowTabSearch(private: isShowingPrivateTabs, profile: shownProfile)
    }

    /// The shown profile's tabs archived since the switcher last said so; private tabs are never
    /// archived, so the private list has nothing to say (and the count waits for the regular one).
    func takeArchiveNotice() -> Int {
        isShowingPrivateTabs ? 0 : engineTabs.store.takeArchiveNotice(for: shownProfile)
    }

    func returnToPage() {
        host?.galleryReturnToPage()
    }

    /// The other mode's list goes to its own tab, never to the page of the mode on screen.
    var emptySpaceExit: GalleryEmptySpaceExit {
        guard let host, isShowingPrivateTabs != host.showsPrivateMode else { return .screen }
        let list = engineTabs.entries(private: isShowingPrivateTabs, profile: shownProfile)
        guard let last = list.max(by: { $0.lastActiveAt < $1.lastActiveAt })?.id else { return .nothing }
        // A split left the screen as one: it comes back with the half that had the focus.
        return .tab(engineTabs.split(of: last).map { $0.tabs[$0.focused] } ?? last)
    }
}
#endif
