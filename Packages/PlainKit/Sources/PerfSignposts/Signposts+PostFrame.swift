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
    /// Event: Post View took the place of a post's page in a tab (message: the platform, and
    /// "over" a page the link was tapped on or "new" in an empty tab).
    public static let postViewShow: StaticString = "postView.show"
    /// Interval: Post View decided (a tab's answer, a card's tap) until its embed shows the post,
    /// so it can be played with one tap, or the real page takes its place (message at the end:
    /// "shown", "unavailable", "left"). The tap-to-playable time.
    public static let postViewPlayable: StaticString = "postView.playable"
    /// Event: a link tapped inside the embed went to the very post on screen; Post View stayed
    /// and its Show Website drew the eye.
    public static let postViewSamePost: StaticString = "postView.samePost"
    /// Event: Open in <platform> handed the post to the platform's app.
    public static let postFrameOpenInApp: StaticString = "postFrame.openInApp"
    /// Interval: Post View reads a Facebook video's or a Threads post's embed document, to learn
    /// whether it shows the post (message: the platform; at the end "shows" or "refused").
    public static let postViewDocument: StaticString = "postView.document"
}
