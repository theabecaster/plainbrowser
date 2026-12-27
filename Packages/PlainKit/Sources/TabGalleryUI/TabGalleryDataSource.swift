import Foundation

/// One tab as the gallery shows it. A value: the gallery keeps the last list it read and diffs the
/// next one against it.
public struct TabGalleryItem: Hashable, Sendable, Identifiable {
    public let id: UUID
    /// The page title; empty while a page has none.
    public var title: String
    /// The page's address, for Copy Link and Share. `nil` for a new tab with no page yet.
    public var url: URL?
    public var isPrivate: Bool
    /// Bumps when the tab has a newer thumbnail, so the gallery drops its decoded copy.
    public var thumbnailRevision: Int
    /// Bumps when the tab's site icon arrives or changes.
    public var faviconRevision: Int
    /// Pinned tabs stay through Close All Tabs.
    public var isPinned: Bool

    public init(
        id: UUID, title: String, url: URL?, isPrivate: Bool = false, thumbnailRevision: Int = 0, faviconRevision: Int = 0,
        isPinned: Bool = false
    ) {
        self.id = id
        self.isPinned = isPinned
        self.title = title
        self.url = url
        self.isPrivate = isPrivate
        self.thumbnailRevision = thumbnailRevision
        self.faviconRevision = faviconRevision
    }

    /// The host without a leading "www.", for the card and VoiceOver.
    public var host: String? {
        guard let host = url?.host(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// What the card's title row shows: the title, else the host, else "New Tab".
    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return host ?? String(localized: "New Tab")
    }

    /// The title for a narrow tab (the strip, the sidebar): without the site's name when the title
    /// ends with it ("Web browser - Wikipedia" on wikipedia.org reads "Web browser"), since the
    /// tile already shows the site and the words that tell tabs apart come first.
    public var compactTitle: String {
        let full = displayTitle
        guard let site = Self.siteName(of: host) else { return full }
        for separator in [" - ", " – ", " — ", " | ", " · ", " : "] {
            guard let range = full.range(of: separator, options: .backwards) else { continue }
            let head = full[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            let tail = full[range.upperBound...].lowercased().filter { $0.isLetter || $0.isNumber }
            if !head.isEmpty, tail == site { return head }
        }
        return full
    }

    /// The site's name from its host, lowercased: "wikipedia" for en.wikipedia.org, "bbc" for
    /// bbc.co.uk. Nil when the host has no name before its suffix.
    static func siteName(of host: String?) -> String? {
        guard let host else { return nil }
        var labels = host.lowercased().split(separator: ".").map(String.init)
        guard labels.count > 1 else { return nil }
        labels.removeLast()
        // A short second level under a country code (co.uk, com.au) is not the site's name.
        if labels.count > 1, let last = labels.last, ["co", "com", "org", "net", "ac", "gov", "edu"].contains(last) {
            labels.removeLast()
        }
        guard let name = labels.last, name.count > 1 else { return nil }
        return name
    }
}

#if canImport(UIKit)
import UIKit
import WebEngine

/// Where the space around the cards leads while the tab on screen has no card in the list.
public enum GalleryEmptySpaceExit: Equatable {
    /// Back to the tab on screen, as it is: the list is of its mode (another profile's).
    case screen
    /// The list is of the other mode: its own tab, the one seen last.
    case tab(UUID)
    case nothing
}

/// What the gallery needs from the tabs. The shell implements it over `TabStore`; tests and
/// previews use `TabGalleryDemoData`. The gallery never owns tab state: it reads it from here and
/// sends every change back here (AGENTS.md, one owner per piece of state).
///
/// After calling an action the gallery reads `tabs` again, so an action must update the list
/// before it returns. Changes that start elsewhere (a page title, a new thumbnail) reach the
/// gallery through `TabGalleryViewController.reloadTabs(animated:)`.
@MainActor
public protocol TabGalleryDataSource: AnyObject {
    /// Open tabs, in order.
    var tabs: [TabGalleryItem] { get }
    /// The tab the page shows, if any.
    var selectedTabID: UUID? { get }
    /// Whether "Open in Other Pane" applies (a split is possible). The menu hides it otherwise.
    var canOpenInOtherPane: Bool { get }
    /// Whether a closed tab can come back (the gallery menu's "Reopen Closed Tab").
    var canReopenClosedTab: Bool { get }

    /// The tab's page thumbnail, full size. The gallery downsamples and decodes it off the main
    /// thread. Return `nil` when there is none yet.
    func thumbnail(for id: UUID) async -> UIImage?
    /// The tab's site icon, if known.
    func favicon(for id: UUID) async -> UIImage?
    /// The tab's site icon read for `pixelSize` pixels square (a card's site icon, larger than a
    /// title row's). Defaults to `favicon(for:)`.
    func favicon(for id: UUID, pixelSize: Int) async -> UIImage?
    /// The tab's site icon at `pixelSize` with how it sits on its ground (`SiteIconView` gives a
    /// one-tone mark a contrast plate only where it would vanish). Defaults to
    /// `favicon(for:pixelSize:)` as a colored shape (no plate).
    func siteIcon(for id: UUID, pixelSize: Int) async -> SiteIcon?

    /// The user opened `id` from the gallery. The shell runs the open transition.
    func selectTab(_ id: UUID)
    func closeTab(_ id: UUID)
    func closeAllTabs()
    /// The tabs Close Other Tabs on `id` would close now (the rest of its list; a split's partner
    /// and pinned tabs stay). Empty: the card's menu has no Close Other Tabs.
    func closeOthersTargets(keeping id: UUID) -> [UUID]
    /// Close Other Tabs on `id`, already confirmed (`CloseOthersPrompt`): only `targets`, the tabs
    /// the menu counted. Returns the tabs the Reopen offer brings back (0: nothing to offer).
    @discardableResult func closeOtherTabs(keeping id: UUID, targets: [UUID]) -> Int
    /// Moves `id` so it sits at `index` in `tabs` after the move.
    func moveTab(_ id: UUID, to index: Int)
    /// Opens a new tab at once and returns its id. The shell shows the search field for it.
    @discardableResult func newTab() -> UUID
    /// Reopens the most recently closed tab, if any, and returns its id.
    @discardableResult func reopenClosedTab() -> UUID?
    func openInOtherPane(_ id: UUID)

    /// Whether the gallery offers private browsing (its private toggle shows).
    var supportsPrivateTabs: Bool { get }
    /// The gallery lists private tabs instead of regular ones; New Tab then opens a private one.
    var isShowingPrivateTabs: Bool { get }
    /// The private toggle. The gallery reads `tabs` again after it.
    func setShowingPrivateTabs(_ isPrivate: Bool)
    /// The private side is locked: the shell has the system ask, and runs `act` after a yes. False: it is
    /// open, and nothing was asked.
    func unlocksFirst(then act: @escaping @MainActor () -> Void) -> Bool
    /// The switcher turns between the private and a regular list: the shell runs `change`, which puts the
    /// other list on screen, under its own motion over the whole window. False: it does not and changed
    /// nothing; the gallery crossfades.
    func pourList(toPrivate: Bool, _ change: () -> Void) -> Bool
    /// Cards in the regular list (of the shown profile) or the private one, for the switcher's
    /// "Private | Tabs" control. Cheap: called on every reload.
    func cardCount(private isPrivate: Bool) -> Int

    /// Whether the gallery menu offers the archive.
    var canShowArchive: Bool { get }
    /// "Archived Tabs" from the gallery menu: the shell presents the archive.
    func showArchive()
    /// Whether the shell can search the shown list's tabs (and its archive): Search Tabs.
    var canSearchTabs: Bool { get }
    /// "Search Tabs" from the gallery menu or ⌘F: the shell presents the Search Tabs sheet over
    /// the switcher, for the shown list.
    func searchTabs()
    /// How many tabs of the shown list the archive passes moved since the switcher last said so,
    /// clearing it (the "3 tabs archived · Show" notice shows once per pass). 0: nothing to say.
    func takeArchiveNotice() -> Int
    /// Done with no card of the tab on screen in the list (its list has no tabs), or the empty space
    /// of another profile's list: the shell goes back to that tab as it is.
    func returnToPage()
    /// Where the empty space leads while the tab on screen has no card in the list.
    var emptySpaceExit: GalleryEmptySpaceExit { get }
    /// The Reopen toast after a close: brings back exactly that close, if it still can.
    @discardableResult func reopenOfferedTab() -> UUID?

    /// Profiles there are (0: the data source has none). With one, the More menu offers New
    /// Profile; with two or more, the switcher shows over the cards.
    var profileCount: Int { get }
    /// The name of the profile whose tabs the gallery lists.
    var profileTitle: String? { get }
    /// The switcher's menu: the profiles, New Profile, and Rename and Delete for the shown one.
    func profileMenuElements() -> [UIMenuElement]
    /// New Profile from the More menu.
    func newProfile()
    /// Tabs on the user's other devices (iCloud sync): a section for the More menu, or nothing.
    func otherDevicesMenuElements() -> [UIMenuElement]
    /// Whether that section has something to list, as last read: More shows for it alone.
    var hasOtherDevices: Bool { get }
    /// The empty regular list's sentence (a profile with no tabs yet); nil for the default.
    var emptyListText: String? { get }
    /// After a close: the shown list holds only the empty tab Plain made where its last tab
    /// closed (the fallback, docs/state-rules.md principle 1). The gallery leaves as it does for
    /// an empty list.
    var listHoldsOnlyFallback: Bool { get }
    /// The tab on screen is the shown list's fallback, all that list holds: the list has no
    /// card, but Done still goes back to that screen (owner, 2026-12-07: "no tabs").
    var selectedIsListFallback: Bool { get }
    /// The list shown is another profile's than the window's (picked in the switcher's capsule):
    /// when it empties, the gallery stays on it, with its empty state and its own Reopen, instead
    /// of leaving for the page (owner, 2026-12-01; F14 of the tab model).
    var staysOnEmptyList: Bool { get }

    /// The shown list's splits where a split can show (the wide grid; docs/research/
    /// tab-model-2026-11-30.md, section 6.1): each is one card, two units wide. Empty elsewhere:
    /// a phone lists a split's two tabs as two cards.
    var splits: [TabListSplit] { get }
    /// The split card's ×, its swipe and its menu's Close Split: both tabs go, as one close.
    func closeSplit(_ id: UUID)
    /// The split card's menu: Separate Tabs, Swap Sides.
    func separateSplit(_ id: UUID)
    func swapSplit(_ id: UUID)
    /// A split card dragged to a new place: its two tabs move together, left then right, so the
    /// left one sits at `index` among the other tabs (the list without the split's two).
    func moveSplit(_ id: UUID, to index: Int)
}

public extension TabGalleryDataSource {
    var listHoldsOnlyFallback: Bool { false }
    var selectedIsListFallback: Bool { false }
    var staysOnEmptyList: Bool { false }
    var splits: [TabListSplit] { [] }
    func closeSplit(_ id: UUID) {}
    func separateSplit(_ id: UUID) {}
    func swapSplit(_ id: UUID) {}
    func moveSplit(_ id: UUID, to index: Int) {}
}

extension TabGalleryDataSource {
    public func favicon(for id: UUID, pixelSize: Int) async -> UIImage? { await favicon(for: id) }
    public func siteIcon(for id: UUID, pixelSize: Int) async -> SiteIcon? {
        await favicon(for: id, pixelSize: pixelSize).map { SiteIcon(image: $0, style: .glyph) }
    }
    public var canOpenInOtherPane: Bool { false }
    public func openInOtherPane(_ id: UUID) {}
    public func closeOthersTargets(keeping id: UUID) -> [UUID] { [] }
    @discardableResult public func closeOtherTabs(keeping id: UUID, targets: [UUID]) -> Int { 0 }
    public var supportsPrivateTabs: Bool { false }
    public var isShowingPrivateTabs: Bool { false }
    public func setShowingPrivateTabs(_ isPrivate: Bool) {}
    public func unlocksFirst(then act: @escaping @MainActor () -> Void) -> Bool { false }
    public func pourList(toPrivate: Bool, _ change: () -> Void) -> Bool { false }
    public func cardCount(private isPrivate: Bool) -> Int { isPrivate == isShowingPrivateTabs ? tabs.count : 0 }
    public var canShowArchive: Bool { false }
    public func showArchive() {}
    public var canSearchTabs: Bool { false }
    public func searchTabs() {}
    public func takeArchiveNotice() -> Int { 0 }
    public func returnToPage() {}
    public var emptySpaceExit: GalleryEmptySpaceExit { .screen }
    @discardableResult public func reopenOfferedTab() -> UUID? { reopenClosedTab() }
    public var profileCount: Int { 0 }
    public var profileTitle: String? { nil }
    public func profileMenuElements() -> [UIMenuElement] { [] }
    public func newProfile() {}
    public func otherDevicesMenuElements() -> [UIMenuElement] { [] }
    public var hasOtherDevices: Bool { false }
    public var emptyListText: String? { nil }
}
#endif
