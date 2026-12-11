#if canImport(UIKit)
import PerfSignposts
import UIKit

/// Dragging a tab out of the strip or the sidebar, and dropping links on them (iPad, and the Duo's
/// inner screen: docs/decisions.md, "iPad: the Duo's inner screen"). Within its own list a drag
/// moves the tab, as before. Out of the list it carries the page's link, so another app takes it as
/// a link, another of Plain's windows opens it in a new tab, and the screen's edge opens it in a new
/// window. A private tab's page never leaves the app: its drag carries only the move.
public enum TabDrag {
    static func item(id: UUID, tab: TabGalleryItem?, newWindow: NSUserActivity?) -> UIDragItem {
        let provider = NSItemProvider()
        let carriesLink = tab.map { !$0.isPrivate && $0.url != nil } ?? false
        Signposts.signposter.emitEvent(Signposts.tabDragOut, "\(carriesLink ? "link" : "move")")
        if let tab, !tab.isPrivate, let url = tab.url {
            provider.registerObject(url as NSURL, visibility: .all)
            provider.suggestedName = tab.displayTitle
            if let newWindow { provider.registerObject(newWindow, visibility: .all) }
        }
        let item = UIDragItem(itemProvider: provider)
        item.localObject = id
        // The page area arms its drop target for this drag (a split by drop, `PaneDropTarget`),
        // and lets go when the drag is over: the list says so as its session ends
        // (`sessionDidEnd`). The mark is the fallback: UIKit keeps the item for the session and
        // releases it a moment after its end, wherever the drag ended (dropped, cancelled, in
        // another app), and the mark goes with it. A second end for the same drag does nothing.
        let drag = UUID()
        NotificationCenter.default.post(name: didBegin, object: nil, userInfo: [tabKey: id, dragKey: drag])
        objc_setAssociatedObject(item, &endMarkKey, EndMark(drag: drag), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return item
    }

    /// A tab's drag began in a strip or a sidebar (`item(id:tab:newWindow:)`); `tabKey` holds its id.
    public static let didBegin = Notification.Name("plain.tabDrag.didBegin")
    /// That drag is over (posted on the main queue). `dragKey` holds the same token as its
    /// `didBegin`, so a late end never ends a newer drag.
    public static let didEnd = Notification.Name("plain.tabDrag.didEnd")
    public static let tabKey = "tab"
    public static let dragKey = "drag"

    private nonisolated(unsafe) static var endMarkKey: UInt8 = 0

    /// Lives as long as its drag item; says so when the item goes.
    private final class EndMark: Sendable {
        let drag: UUID
        init(drag: UUID) { self.drag = drag }
        deinit {
            let drag = drag
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: TabDrag.didEnd, object: nil, userInfo: [TabDrag.dragKey: drag])
            }
        }
    }

    /// A list's drag session ended (`dragSessionDidEnd`): its drags are over now, not when UIKit
    /// lets go of their items a moment later.
    @MainActor static func sessionDidEnd(_ session: any UIDragSession) {
        for item in session.items {
            guard let mark = objc_getAssociatedObject(item, &endMarkKey) as? EndMark else { continue }
            NotificationCenter.default.post(name: didEnd, object: nil, userInfo: [dragKey: mark.drag])
        }
    }

    /// The dragged tab of a drag that began in this app, nil for another app's drag.
    public static func localTab(_ session: any UIDropSession) -> UUID? {
        session.localDragSession?.items.first?.localObject as? UUID
    }

    /// A drop this list takes as links: from another app, or a tab of another of Plain's windows.
    static func isLinkDrop(_ session: any UIDropSession, ownTab: (UUID) -> Bool) -> Bool {
        if let id = session.localDragSession?.items.first?.localObject as? UUID, ownTab(id) { return false }
        return session.canLoadObjects(ofClass: NSURL.self)
    }

    /// Loads the dropped links (web pages only) and hands them over on the main actor.
    static func loadLinks(_ session: any UIDropSession, then open: @escaping @MainActor ([URL]) -> Void) {
        _ = session.loadObjects(ofClass: NSURL.self) { objects in
            let urls = objects.compactMap { $0 as? URL }.filter { ["http", "https"].contains($0.scheme?.lowercased()) }
            guard !urls.isEmpty else { return }
            Task { @MainActor in
                Signposts.signposter.emitEvent(Signposts.linkDrop, "\(urls.count)")
                open(urls)
            }
        }
    }
}

extension TabStripViewController {
    /// The drag is over: the page area's drop target lets go now (`TabDrag.didEnd`), and the
    /// held tab's pictures go.
    public func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: any UIDragSession) {
        TabDrag.sessionDidEnd(session)
        heldLanding = nil
    }
}

extension SideTabsViewController {
    /// The drag is over: the page area's drop target lets go now (`TabDrag.didEnd`).
    public func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: any UIDragSession) {
        TabDrag.sessionDidEnd(session)
    }
}
#endif
