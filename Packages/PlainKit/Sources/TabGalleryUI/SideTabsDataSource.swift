#if canImport(UIKit)
import BrowserCore
import Foundation
import WebEngine

/// What the side tabs sidebar and the strip need from the tabs. The shell implements it over
/// `TabStore`; neither owns tab state (AGENTS.md, one owner per piece of state). After an action
/// they read the list again, so an action updates it before it returns; changes that start
/// elsewhere reach them through `reloadTabs()`.
///
/// Private is a mode, as on the phone (docs/decisions.md, "Private as a clear mode on wide
/// screens"): the window shows one list at a time, the one of the tab on screen, never the two
/// mixed. The mode changes elsewhere (the tab switcher's Private | Tabs, the menus); the lists
/// follow it.
@MainActor
public protocol SideTabsDataSource: AnyObject {
    /// The window is in private mode: the tab on screen (or, on an empty pane, the split's other
    /// one) is private. The list, New Tab and the look follow it.
    var showsPrivate: Bool { get }
    /// The shown mode's tabs in order (regular: pinned first; private: the private list).
    var tabs: [TabGalleryItem] { get }
    /// The tab in the focused pane, marked as selected.
    var focusedTabID: UUID? { get }
    /// The tab in a split's other pane, marked as on screen.
    var otherPaneTabID: UUID? { get }
    /// A split can show (the Duo's inner screen): rows offer Open in Other Pane.
    var canOpenInOtherPane: Bool { get }
    /// The shown mode's splits, on screen or not: each is one entry in the list
    /// (docs/research/split-tab-entry.md). Empty where a split can't show: the tabs list as two.
    var splits: [TabListSplit] { get }

    /// The tab's site icon at `pixelSize` square if it is decoded in memory now: assigned at once,
    /// so a row never shows its letter first.
    func cachedIcon(for item: TabGalleryItem, pixelSize: Int) -> SiteIcon?
    /// The tab's site icon, read and decoded off the main thread; nil when the site has none.
    func icon(for item: TabGalleryItem, pixelSize: Int) async -> SiteIcon?

    func selectTab(_ id: UUID)
    func closeTab(_ id: UUID)
    /// The tabs Close Other Tabs on `id` would close now (the rest of its list; a split's partner
    /// and pinned tabs stay). Empty: the menu has no Close Other Tabs.
    func closeOthersTargets(keeping id: UUID) -> [UUID]
    /// Close Other Tabs on `id`, already confirmed (`CloseOthersPrompt`): only `targets`, the tabs
    /// the menu counted, never one opened since.
    func closeOtherTabs(keeping id: UUID, targets: [UUID])
    /// Moves a tab to `index` within the shown list.
    func moveTab(_ id: UUID, to index: Int)
    func newTab(private isPrivate: Bool)
    func openInOtherPane(_ id: UUID)
    /// Moves an entry (a tab's id, or a split's: both its tabs together) to `index` among the
    /// list's entries.
    func moveEntry(_ id: UUID, to index: Int)
    /// Separate Tabs: the split's two tabs are tabs of their own again.
    func separateSplit(_ id: UUID)
    /// Swap Sides.
    func swapSplit(_ id: UUID)
    /// A tab dragged onto another's row (owner, 2026-12-02: "hover a tab over another one and
    /// make them one split"): `target` keeps its place as the left pane, `tab` joins it as the
    /// right one, focused, and the split shows. False when the two can't be one split.
    func combine(_ tab: UUID, onto target: UUID) -> Bool
    /// The tabs `tab` could become one split with now, in list order (VoiceOver's Split With).
    func combineCandidates(for tab: UUID) -> [UUID]
    /// Close Split: both tabs as one close, the same close as the switcher's split card.
    func closeSplit(_ id: UUID)
    /// The window a tab dragged out of the list asks for where it lands outside a window (an
    /// iPad's screen edge): a new window showing its page. Nil: the drag carries only the link.
    func newWindowActivity(for id: UUID) -> NSUserActivity?
    /// Whether links dropped now open private: read when the drop lands, before its links load,
    /// so a switch of tab meanwhile never moves them out of (or into) private browsing.
    var dropsOpenPrivate: Bool { get }
    /// Captures the window's side-pane ticket synchronously when a drop is accepted, before its
    /// item providers load asynchronously (F2).
    func paneTicket() -> IntentGate.Ticket
    /// Records synchronously that a drop was accepted (bumps the window's page-asked counter at
    /// drop acceptance, never when async item-provider loading completes; F4).
    func notePageAskedForDrop()
    /// Links dropped on the list from another app or another window: each opens in a new tab here,
    /// private as `dropsOpenPrivate` said when the drop landed, with `ticket` gating only any
    /// side-pane change (F2).
    func openDropped(_ urls: [URL], private isPrivate: Bool, ticket: IntentGate.Ticket)
}

public extension SideTabsDataSource {
    var splits: [TabListSplit] { [] }
    func moveEntry(_ id: UUID, to index: Int) { moveTab(id, to: index) }
    func separateSplit(_ id: UUID) {}
    func closeOthersTargets(keeping id: UUID) -> [UUID] { [] }
    func closeOtherTabs(keeping id: UUID, targets: [UUID]) {}
    func swapSplit(_ id: UUID) {}
    func combine(_ tab: UUID, onto target: UUID) -> Bool { false }
    func combineCandidates(for tab: UUID) -> [UUID] { [] }
    func closeSplit(_ id: UUID) {}
    /// The list's entries: tabs, with each split's two as one.
    var entries: [TabListEntry] { TabListEntries.make(tabs: tabs, splits: splits) }
    func newWindowActivity(for id: UUID) -> NSUserActivity? { nil }
    var dropsOpenPrivate: Bool { false }
    func paneTicket() -> IntentGate.Ticket { IntentGate().ticket() }
    func notePageAskedForDrop() {}
    func openDropped(_ urls: [URL], private isPrivate: Bool, ticket: IntentGate.Ticket) {}
}
#endif
