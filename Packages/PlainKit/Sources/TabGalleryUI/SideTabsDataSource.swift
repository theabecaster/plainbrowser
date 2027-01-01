#if canImport(UIKit)
import BrowserCore
import Foundation
import WebEngine

/// What the side tabs sidebar and the strip need from the tabs; neither owns tab state. After an
/// action they read the list again, so an action updates it before it returns; changes that start
/// elsewhere reach them through `reloadTabs()`.
///
/// Private is a mode (docs/decisions.md, "Private as a clear mode on wide screens"): the lists show
/// the tabs of the mode of the tab on screen, never the two mixed.
@MainActor
public protocol SideTabsDataSource: AnyObject {
    /// The tab on screen (or, on an empty pane, the split's other one) is private.
    var showsPrivate: Bool { get }
    /// The shown mode's tabs in order (regular: pinned first; private: the private list).
    var tabs: [TabGalleryItem] { get }
    /// The tab in the focused pane, marked as selected.
    var focusedTabID: UUID? { get }
    /// The tab in a split's other pane, marked as on screen.
    var otherPaneTabID: UUID? { get }
    var canOpenInOtherPane: Bool { get }
    /// The shown mode's splits, on screen or not: each is one entry in the list. Empty where a
    /// split can't show: the tabs list as two.
    var splits: [TabListSplit] { get }

    /// Only if it is decoded in memory now: assigned at once, so a row never shows its letter
    /// first.
    func cachedIcon(for item: TabGalleryItem, pixelSize: Int) -> SiteIcon?
    /// Read and decoded off the main thread; nil when the site has none.
    func icon(for item: TabGalleryItem, pixelSize: Int) async -> SiteIcon?

    func selectTab(_ id: UUID)
    func closeTab(_ id: UUID)
    /// The rest of the list; a split's partner and pinned tabs stay. Empty: the menu has no Close
    /// Other Tabs.
    func closeOthersTargets(keeping id: UUID) -> [UUID]
    /// Already confirmed (`CloseOthersPrompt`): only `targets`, the tabs the menu counted, never
    /// one opened since.
    func closeOtherTabs(keeping id: UUID, targets: [UUID])
    /// Moves a tab to `index` within the shown list.
    func moveTab(_ id: UUID, to index: Int)
    func newTab(private isPrivate: Bool)
    func openInOtherPane(_ id: UUID)
    /// `id`: a tab's, or a split's (both its tabs together). `index` counts the list's entries.
    func moveEntry(_ id: UUID, to index: Int)
    /// Separate Tabs: the split's two tabs are tabs of their own again.
    func separateSplit(_ id: UUID)
    func swapSplit(_ id: UUID)
    /// `target` keeps its place as the left pane, `tab` joins it as the right one, focused, and the
    /// split shows. False when the two can't be one split.
    func combine(_ tab: UUID, onto target: UUID) -> Bool
    /// The tabs `tab` could become one split with now, in list order (VoiceOver's Split With).
    func combineCandidates(for tab: UUID) -> [UUID]
    /// Close Split: both tabs as one close, the same close as the switcher's split card.
    func closeSplit(_ id: UUID)
    /// What a tab dragged out of the list asks for where it lands outside a window (an iPad's
    /// screen edge). Nil: the drag carries only the link.
    func newWindowActivity(for id: UUID) -> NSUserActivity?
    /// Read when the drop lands, before its links load, so a switch of tab meanwhile never moves
    /// them out of (or into) private browsing.
    var dropsOpenPrivate: Bool { get }
    /// The window's side-pane ticket, taken when a drop is accepted, before its item providers
    /// load.
    func paneTicket() -> IntentGate.Ticket
    /// Links dropped from another app or another window: each opens in a new tab here. `ticket`
    /// gates only any side-pane change.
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
    var entries: [TabListEntry] { TabListEntries.make(tabs: tabs, splits: splits) }
    func newWindowActivity(for id: UUID) -> NSUserActivity? { nil }
    var dropsOpenPrivate: Bool { false }
    func paneTicket() -> IntentGate.Ticket { IntentGate().ticket() }
    func openDropped(_ urls: [URL], private isPrivate: Bool, ticket: IntentGate.Ticket) {}
}
#endif
