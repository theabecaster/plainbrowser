import Foundation

/// Group mentions (docs/research/group-mentions-design.md; docs/state-rules.md, "Messages:
/// mentions").
extension Signposts {
    /// The suggestions above the composer: from the keystroke that opened them to their first
    /// frame at rest (interval, with how many people show).
    public static let messagesMentionSuggest: StaticString = "messages.mention.suggest"
    /// A person picked from the suggestions (event: "tap" or "key").
    public static let messagesMentionPick: StaticString = "messages.mention.pick"
    /// A mention in a bubble tapped: their card, or one's own Passport (event).
    public static let messagesMentionOpen: StaticString = "messages.mention.open"
}
