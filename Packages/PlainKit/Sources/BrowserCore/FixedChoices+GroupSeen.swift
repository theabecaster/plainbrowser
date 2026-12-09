import Foundation

/// What a group's "who has read it" decides (docs/decisions.md, "Messages: who has read a group
/// message"; docs/research/group-seen.md; lane `group-seen`).
extension FixedChoices {
    /// Faces under one message, before "+N": four read at a glance at 16 pt and leave the row's
    /// other half free on the SE; Instagram and Messenger cap their face pile the same way.
    public static let messagesSeenFaces = 4
    /// A face's side at the default text size, in points: a third smaller than a sender's 28 pt
    /// avatar, so it reads as a mark about the message, not a message from that person; big
    /// enough for an initial. It grows with the text, as every glyph beside messages does: never
    /// smaller than a line of the footer ("+3" beside it).
    public static let messagesSeenFaceSide = 16.0
    /// How far each face overlaps the one before it, as a share of a face: a quarter, so a pile
    /// of four still shows every initial.
    public static let messagesSeenFaceOverlap = 0.25
    /// No new setting: a group's faces follow Read Receipts. Off sends no position and shows
    /// nobody's, as DMs' Read and typing already do (docs/decisions.md).
    public static let messagesSeenFollowsReadReceipts = true
}
