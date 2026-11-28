#if canImport(UIKit)
import Foundation
import WebEngine

/// What the side tabs sidebar needs from the tabs. The shell implements it over `TabStore`; the
/// sidebar never owns tab state (AGENTS.md, one owner per piece of state). After an action the
/// sidebar reads the lists again, so an action updates them before it returns; changes that start
/// elsewhere reach it through `SideTabsViewController.reloadTabs()`.
@MainActor
public protocol SideTabsDataSource: AnyObject {
    /// The window's regular tabs in order, pinned first.
    var regularTabs: [TabGalleryItem] { get }
    /// The window's private tabs in order; the sidebar shows them in their own section.
    var privateTabs: [TabGalleryItem] { get }
    /// The tab in the focused pane, marked as selected.
    var focusedTabID: UUID? { get }
    /// The tab in a split's other pane, marked as on screen.
    var otherPaneTabID: UUID? { get }
    /// A split can show (the Duo's inner screen): rows offer Open in Other Pane.
    var canOpenInOtherPane: Bool { get }

    /// The tab's site icon at `pixelSize` square if it is decoded in memory now: assigned at once,
    /// so a row never shows its letter first.
    func cachedIcon(for item: TabGalleryItem, pixelSize: Int) -> SiteIcon?
    /// The tab's site icon, read and decoded off the main thread; nil when the site has none.
    func icon(for item: TabGalleryItem, pixelSize: Int) async -> SiteIcon?

    func selectTab(_ id: UUID)
    func closeTab(_ id: UUID)
    /// Moves a tab to `index` within its own list (regular or private).
    func moveTab(_ id: UUID, to index: Int)
    func newTab(private isPrivate: Bool)
    func openInOtherPane(_ id: UUID)
    /// The window a tab dragged out of the list asks for where it lands outside a window (an
    /// iPad's screen edge): a new window showing its page. Nil: the drag carries only the link.
    func newWindowActivity(for id: UUID) -> NSUserActivity?
    /// Whether links dropped now open private: read when the drop lands, before its links load,
    /// so a switch of tab meanwhile never moves them out of (or into) private browsing.
    var dropsOpenPrivate: Bool { get }
    /// Links dropped on the list from another app or another window: each opens in a new tab here,
    /// private as `dropsOpenPrivate` said when the drop landed.
    func openDropped(_ urls: [URL], private isPrivate: Bool)
}

public extension SideTabsDataSource {
    func newWindowActivity(for id: UUID) -> NSUserActivity? { nil }
    var dropsOpenPrivate: Bool { false }
    func openDropped(_ urls: [URL], private isPrivate: Bool) {}
}
#endif
