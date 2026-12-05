import os

/// The post frame's signposts (docs/research/messages.md §4, "Opening a shared post").
extension Signposts {
    /// Interval: a post frame's embed asked for, until it shows the post or the fallback takes
    /// its place (message at the end: the phase).
    public static let postFrameLoad: StaticString = "postFrame.load"
    /// Event: the embed loaded again (message: "reload", "tap" for Tap to reload, "retry").
    public static let postFrameReload: StaticString = "postFrame.reload"
    /// Event: the tab went from the frame to a page (message: "open" for Open in <platform>,
    /// "link" for a link tapped in the embed, "navigation" for anything else).
    public static let postFrameLeave: StaticString = "postFrame.leave"
    /// Event: Back on the full site's first page showed the frame again.
    public static let postFrameReturn: StaticString = "postFrame.return"
    /// Event: Open in <platform> handed the post to the platform's app.
    public static let postFrameOpenInApp: StaticString = "postFrame.openInApp"
}
