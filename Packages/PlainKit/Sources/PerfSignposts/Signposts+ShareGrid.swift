/// The people grid of Send in Plain and the Share extension (docs/decisions.md, "Send in Plain: a
/// grid of people").
extension Signposts {
    /// Event: a tap on a person or group in the grid picked or unpicked them ("pick", "unpick").
    public static let messagesSharePick: StaticString = "messages.share.pick"
    /// Event: the grid's search field changed what it shows.
    public static let messagesShareSearch: StaticString = "messages.share.search"
}
