import Foundation

/// Who reacted with what (reaction-who; docs/state-rules.md, "Messages: who reacted").
extension Signposts {
    /// A message's reactions were tapped: the reactions' card opens (event, with how many people).
    public static let messagesReactionsCard: StaticString = "messages.reactions.card"
}
