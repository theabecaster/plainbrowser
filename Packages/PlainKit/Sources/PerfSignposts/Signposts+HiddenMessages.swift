import Foundation

/// Hidden messages (docs/state-rules.md, "Messages: hidden messages").
extension Signposts {
    /// Hide on a message (event).
    public static let messagesHiddenHide: StaticString = "messages.hidden.hide"
    /// Unhide on a message (event).
    public static let messagesHiddenUnhide: StaticString = "messages.hidden.unhide"
    /// A cover's tap showed its message (event).
    public static let messagesHiddenShow: StaticString = "messages.hidden.show"
    /// Show All (event).
    public static let messagesHiddenShowAll: StaticString = "messages.hidden.showAll"
    /// Everything covered again: Hide Again, leaving, the background (event, with why).
    public static let messagesHiddenCover: StaticString = "messages.hidden.cover"
    /// Hide Media turned on or off (event).
    public static let messagesHiddenMedia: StaticString = "messages.hidden.media"
    /// A cover opening off its message (or several, Show All), from the layout to rest (interval).
    public static let messagesHiddenRevealMove: StaticString = "messages.hidden.revealMove"
    /// A cover closing over its message (Hide, Hide Again), from the layout to rest (interval).
    public static let messagesHiddenCoverMove: StaticString = "messages.hidden.coverMove"
    /// The device owner's ask, from the tap to the answer (interval, with the answer).
    public static let messagesHiddenAsk: StaticString = "messages.hidden.ask"
}
