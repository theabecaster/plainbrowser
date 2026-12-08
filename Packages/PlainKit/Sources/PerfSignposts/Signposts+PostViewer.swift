import os

/// The post viewer's signposts (docs/research/post-viewing.md): a card's post over the chat.
extension Signposts {
    /// Interval: a card tapped, until the viewer rests over the chat (the zoom from the card, or
    /// the fade beside the side pane). Message at the start: "load", "warm" (the page kept from
    /// the last close) or "replace".
    public static let postViewerOpen: StaticString = "postViewer.open"
    /// Interval: the tap on a card, until the moving viewer first moves (dead time).
    public static let postViewerOpenFirstFrame: StaticString = "postViewer.open.firstFrame"
    /// Interval: a card tapped, until its post can be watched: the page's load ended, or the
    /// platform's embed shows the post. Message at the end: "page", "frame", "warm", "failed",
    /// or "left" (closed or opened as a tab first). The tap-to-ready time.
    public static let postViewerReady: StaticString = "postViewer.ready"
    /// Interval: Close or a swipe down, until the viewer rests in its card.
    public static let postViewerClose: StaticString = "postViewer.close"
    /// Interval: Close, until the viewer first moves.
    public static let postViewerCloseFirstFrame: StaticString = "postViewer.close.firstFrame"
    /// Interval: "Open as Tab", until the same page is a tab's on screen (no load in it).
    public static let postViewerPromote: StaticString = "postViewer.promote"
    /// Event: the warm page was released (message: "expired", "memory", "replaced", "window").
    public static let postViewerWarmDrop: StaticString = "postViewer.warmDrop"
    /// Event: the viewer's menu acted (message: "share", "copy").
    public static let postViewerMenu: StaticString = "postViewer.menu"
}
