import Foundation

/// Who reacted with what (reaction-who; docs/state-rules.md, "Messages: who reacted").
extension Signposts {
    /// A message's reactions were tapped: the reactions' card opens (event, with how many people).
    public static let messagesReactionsCard: StaticString = "messages.reactions.card"
    /// From the tap on the reactions to the card's first frame, its people read (interval).
    public static let messagesReactionsOpen: StaticString = "messages.reactions.open"
    /// A filter of the reactions' card was picked: All or one emoji (event, with the count it
    /// shows; reaction-details).
    public static let messagesReactionsFilter: StaticString = "messages.reactions.filter"
}
