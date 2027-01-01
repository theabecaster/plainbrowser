import Foundation

/// What a group's "who has read it" decides (docs/decisions.md, "Messages: who has read a group
/// message").
extension FixedChoices {
    /// Faces under one message, before "+N": four read at a glance and leave the row's other half
    /// free on the SE.
    public static let messagesSeenFaces = 4
    /// A face's side at the default text size, in points: smaller than a sender's 28 pt avatar, so
    /// it reads as a mark about the message, but big enough for an initial. It grows with the text.
    public static let messagesSeenFaceSide = 16.0
    /// How far each face overlaps the one before it, as a share of a face: a quarter, so a pile
    /// of four still shows every initial.
    public static let messagesSeenFaceOverlap = 0.25
    /// No new setting: a group's faces follow Read Receipts, as DMs' Read and typing do.
    public static let messagesSeenFollowsReadReceipts = true
}
