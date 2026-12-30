#if canImport(UIKit)
import BrowserCore
import Foundation
import TabGalleryUI
import UIKit
import WebEngine

/// What the gallery's actions need from the browser screen.
@MainActor
protocol GalleryHost: AnyObject {
    func galleryOpenTab(_ id: TabID)
    /// Private is locked: the system asks, and `act` runs after a yes. False: it is open.
    func unlocksFirst(then act: @escaping @MainActor () -> Void) -> Bool
    func galleryPours(toPrivate: Bool, _ change: () -> Void) -> Bool
    func galleryCloseTab(_ id: TabID)
    /// Both tabs as one close.
    func galleryCloseSplit(_ id: UUID)
    func separateSplit(_ id: UUID)
    func swapSplit(_ id: UUID)
    func galleryCloseAll(private isPrivate: Bool, profile: ProfileID)
    func galleryCloseOthers(keeping id: TabID, confirmed: [TabID])
    func galleryNewTab(private isPrivate: Bool, profile: ProfileID) -> TabID
    func galleryReopen(batch: UUID?) -> TabID?
    var galleryLastClosedBatch: UUID? { get }
    /// Its mode's resting start screen.
    func startPictureOnceDrawn(for id: TabID) async -> UIImage?
    /// Moves when the look that picture shows changes.
    func startPictureRevision(for id: TabID) -> Int
    func galleryShowArchive(of profile: ProfileID)
    var galleryCanSearchTabs: Bool { get }
    func galleryShowTabSearch(private isPrivate: Bool, profile: ProfileID)
    /// It holds something and can be shown.
    func galleryCanShowArchive(of profile: ProfileID) -> Bool
    var galleryCanOpenInOtherPane: Bool { get }
    var showsPrivateMode: Bool { get }
    func galleryOpenInOtherPane(_ id: TabID)
    func galleryReturnToPage()
    func galleryProfileMenu() -> [UIMenuElement]
    func galleryOtherDevicesMenu(profile: ProfileID) -> UIMenuElement
    /// As last read (`refreshOtherDevices`).
    func galleryHasOtherDevices(profile: ProfileID) -> Bool
    func galleryNewProfile()
}

/// The tab gallery's data source over `EngineTabs`. It holds no tab state of its own besides which list the gallery shows.
final class GalleryTabs: TabGalleryDataSource {
    private let engineTabs: EngineTabs
    weak var host: (any GalleryHost)?
    private(set) var isShowingPrivateTabs = false
    /// Showing another profile's list changes nothing else: opening one of its cards (or a new tab there) makes it the window's.
    private(set) var shownProfile = Profile.defaultID

    init(tabs: EngineTabs) {
        engineTabs = tabs
    }

    /// docs/state-rules.md, principle 7.
    var tabs: [TabGalleryItem] {
        let items = engineTabs.galleryItems(private: isShowingPrivateTabs, profile: shownProfile)
        guard let host else { return items }
        // An empty tab's card reloads when its look changes.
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
    /// Only for the window's own mode and profile: a split shows one mode and pairs one profile's tabs (docs/decisions.md, "Private as a clear mode
    /// on wide screens").
    var canOpenInOtherPane: Bool {
        guard let host else { return false }
        return host.galleryCanOpenInOtherPane && isShowingPrivateTabs == host.showsPrivateMode
            && (isShowingPrivateTabs || shownProfile == engineTabs.activeProfile)
    }

    func openInOtherPane(_ id: UUID) {
        host?.galleryOpenInOtherPane(id)
    }

    /// One card each, where a split can show. Elsewhere a split's two tabs are two cards.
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
    /// Each profile's archive on its own. Private tabs are never archived.
    var canShowArchive: Bool {
        !isShowingPrivateTabs && (host?.galleryCanShowArchive(of: shownProfile) ?? false)
    }

    func thumbnail(for id: UUID) async -> UIImage? {
        if engineTabs.isEmpty(id) { return await host?.startPictureOnceDrawn(for: id) }
        return await engineTabs.pool.thumbnails.thumbnail(for: id)
    }

    /// Nil until the site has one.
    func favicon(for id: UUID) async -> UIImage? {
        await favicon(for: id, pixelSize: FixedChoices.faviconPixelSize)
    }

    /// A card with no picture yet shows the icon larger.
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

    /// The batch of the gallery's last close.
    private var offeredBatch: UUID?

    func closeTab(_ id: UUID) {
        host?.galleryCloseTab(id)
        offeredBatch = isShowingPrivateTabs ? nil : host?.galleryLastClosedBatch
    }

    func closeOthersTargets(keeping id: UUID) -> [UUID] {
        engineTabs.closeOthersTargets(keeping: id)
    }

    /// For exactly this batch.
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

    func reopenOfferedTab() -> UUID? {
        guard let batch = offeredBatch else { return nil }
        offeredBatch = nil
        return host?.galleryReopen(batch: batch)
    }

    /// The shell moved the offer here after switching lists.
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

    /// The shown profile's last close.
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

    var onListModeChange: (() -> Void)?

    /// Makes no engine tabs or gallery items. A split that shows as one card counts one.
    func cardCount(private isPrivate: Bool) -> Int {
        // A list holding only its fallback has no tab (principle 1).
        if engineTabs.loneFallback(private: isPrivate, profile: shownProfile) != nil { return 0 }
        guard host?.galleryCanOpenInOtherPane == true else {
            return engineTabs.entries(private: isPrivate, profile: shownProfile).count
        }
        return engineTabs.store.entries(in: engineTabs.windowID, private: isPrivate, profile: shownProfile).count
    }

    func setShowingProfile(_ profile: ProfileID) {
        isShowingPrivateTabs = false
        shownProfile = profile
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

    /// Only for the window's own profile: a tab opened from it opens there.
    func otherDevicesMenuElements() -> [UIMenuElement] {
        guard showsOtherDevices, let host else { return [] }
        return [host.galleryOtherDevicesMenu(profile: shownProfile)]
    }

    var hasOtherDevices: Bool {
        showsOtherDevices && (host?.galleryHasOtherDevices(profile: shownProfile) ?? false)
    }

    private var showsOtherDevices: Bool { !isShowingPrivateTabs && shownProfile == engineTabs.activeProfile }

    /// With a second profile, it says whose list is empty.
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

    /// Archived since the switcher last said so. The count waits while the private list shows.
    func takeArchiveNotice() -> Int {
        isShowingPrivateTabs ? 0 : engineTabs.store.takeArchiveNotice(for: shownProfile)
    }

    func returnToPage() {
        host?.galleryReturnToPage()
    }

    /// Never to the page of the other mode.
    var emptySpaceExit: GalleryEmptySpaceExit {
        guard let host, isShowingPrivateTabs != host.showsPrivateMode else { return .screen }
        let list = engineTabs.entries(private: isShowingPrivateTabs, profile: shownProfile)
        guard let last = list.max(by: { $0.lastActiveAt < $1.lastActiveAt })?.id else { return .nothing }
        // A split left the screen as one: back with the half that had the focus.
        return .tab(engineTabs.split(of: last).map { $0.tabs[$0.focused] } ?? last)
    }
}
#endif
