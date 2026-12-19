import Foundation

/// Package tracking codes (docs/research/tracking-codes.md).
extension Signposts {
    /// Interval: Plain's rules over one message's text, in the measurer (off the main thread).
    public static let packageRecognize: StaticString = "package.recognize"
    /// Interval: Apple's detector asked about the texts that need its agreement (weak codes).
    public static let packageAgreement: StaticString = "package.agreement"
    /// A code tapped, or Track from a menu, the strip or the detail (event; where).
    public static let packageTrack: StaticString = "package.track"
    /// The strip's save glyph tapped, to the naming card on screen (interval).
    public static let packageSaveCard: StaticString = "package.saveCard"
    /// Interval: a save written and the list read again.
    public static let packageSave: StaticString = "package.save"
    /// Copy Code (event; where).
    public static let packageCopy: StaticString = "package.copy"
    /// A package renamed, marked received or not, deleted (events).
    public static let packageRename: StaticString = "package.rename"
    public static let packageReceived: StaticString = "package.received"
    public static let packageDelete: StaticString = "package.delete"
    /// Interval: Packages opened, to its list on screen.
    public static let packagesShow: StaticString = "packages.show"
    /// A package's detail opened (event; from where).
    public static let packageDetail: StaticString = "package.detail"
    /// Event: "+N more" under a message's strips opened its menu of the other codes.
    public static let packageMoreMenu: StaticString = "package.moreMenu"
    /// Interval: the mentions of one key read for the detail.
    public static let packageMentions: StaticString = "package.mentions"
    /// A mention tapped: the chat opens at its message (event).
    public static let packageMentionOpen: StaticString = "package.mentionOpen"
    /// Interval: one status request to Plain's server.
    public static let packageStatus: StaticString = "package.status"
}
